// Stacks zero-knowledge push relay (Cloudflare Worker).
//
// Translates Resend `inbox.email.received` webhooks into silent, opaque Apple Push Notifications
// (`content-available: 1`) so Stacks can wake in the background, fetch the email directly from
// Resend using the user's local Keychain API key, run triage, and only fire a local notification
// if the email is an OTP code or lands in a notification-enabled stack.
//
// Privacy guarantees:
//   - NEVER receives, sees, or stores any user's Resend API key.
//   - NEVER stores email addresses, subjects, senders, bodies, inbox IDs, or user identities.
//   - Immediately discards any metadata Resend includes beyond `{ inbox_id, thread_id, email_id }`.
//   - Encrypts the stored routing blob (`webhookSecret` + APNs device tokens) at rest with
//     AES-256-GCM using `env.ENCRYPTION_KEY`.
//   - Auto-expires every KV record after 90 days of inactivity (`TTL_SECONDS`).
//   - Zero payload/identifier logging: the Worker never calls console.*. Cloudflare's own
//     invocation logs (method, URL, status) are on in wrangler.jsonc for 3-day debugging.
//
// Anti-abuse & Cloudflare limit protections:
//   - Proof-of-APNs-Token: before writing to KV on registration/device-add, sends a silent
//     `apns-expiration: 0` probe to Apple APNs. Forged or foreign-app tokens fail immediately
//     with HTTP 403 and perform ZERO KV writes.
//   - 1 active hook per device token (`dev:<sha256(token)>`), max 6 devices per hook.
//   - Cloudflare native `ratelimits` bindings (0 KV writes): caps registrations per IP and
//     pushes per hook. Exceeded webhook limits return 202 so Svix never retry-storms.
//   - Mandatory Svix HMAC-SHA256 signature verification + ±5-minute timestamp window +
//     in-memory `svix-id` dedup + 8 KB max body size.
//   - Zero KV writes on normal email delivery (1 KV read, 0 KV writes). Only writes to KV
//     when auto-pruning dead APNs tokens (`410 Unregistered` / `400 BadDeviceToken`).
//   - Optional `env.PUSH_INVITE_CODE` kill-switch to lock registrations at any time.
//
// Endpoints:
//   GET    /health                        Liveness check (no storage access).
//   POST   /v1/hooks                      Register a new hook with a verified APNs device token.
//   PUT    /v1/hooks/:hookId/secret       Attach or rotate the Resend `whsec_...` signing secret.
//   PUT    /v1/hooks/:hookId/devices      Add or refresh a verified APNs device token on a hook.
//   DELETE /v1/hooks/:hookId/devices      Remove a device token (deletes hook if last device).
//   DELETE /v1/hooks/:hookId              Delete an entire hook immediately.
//   POST   /v1/hook/:hookId               Receive Resend `inbox.email.received` Svix webhook.

const MAX_BODY_BYTES = 8 * 1024;
const MAX_DEVICES_PER_HOOK = 6;
const TTL_SECONDS = 90 * 24 * 60 * 60; // 90 days
const SVIX_TOLERANCE_SECONDS = 5 * 60; // ±5 minutes
const APNS_JWT_TTL_MS = 50 * 60 * 1000; // Apple allows 60m; refresh at 50m
const DEDUP_MAX_ENTRIES = 2000;
const DEDUP_TTL_MS = 10 * 60 * 1000;

const APNS_TOPIC = "com.aaronrich.Stacks";
const APNS_PROD_HOST = "https://api.push.apple.com";
const APNS_SANDBOX_HOST = "https://api.sandbox.push.apple.com";

const HOOK_ID_RE = /^[A-Za-z0-9_-]{32,64}$/;
const DEVICE_TOKEN_RE = /^[0-9a-fA-F]{64,200}$/;
const WHSEC_RE = /^whsec_[A-Za-z0-9+/=]{16,128}$/;
const RESEND_ID_RE = /^[A-Za-z0-9_-]{1,128}$/;

let cachedApnsJwt = null; // { token: string, issuedAt: number, keyId: string }
const recentSvixIds = new Map(); // svixId -> timestampMs

export default {
  async fetch(request, env) {
    try {
      return await route(request, env);
    } catch {
      return json({ error: "Internal error" }, 500);
    }
  },
};

async function route(request, env) {
  const url = new URL(request.url);
  const { pathname } = url;

  if (pathname === "/health") {
    if (request.method !== "GET") return json({ error: "Method not allowed" }, 405);
    return json({ ok: true });
  }

  // Incoming Resend webhook: POST /v1/hook/:hookId
  const webhookMatch = pathname.match(/^\/v1\/hook\/([A-Za-z0-9_-]+)$/);
  if (webhookMatch) {
    if (request.method !== "POST") return json({ error: "Method not allowed" }, 405);
    return handleWebhook(request, env, webhookMatch[1]);
  }

  // Client management endpoints: /v1/hooks...
  if (pathname === "/v1/hooks") {
    if (request.method !== "POST") return json({ error: "Method not allowed" }, 405);
    return handleCreateHook(request, env);
  }

  const secretMatch = pathname.match(/^\/v1\/hooks\/([A-Za-z0-9_-]+)\/secret$/);
  if (secretMatch) {
    if (request.method !== "PUT") return json({ error: "Method not allowed" }, 405);
    return handleSetSecret(request, env, secretMatch[1]);
  }

  const devicesMatch = pathname.match(/^\/v1\/hooks\/([A-Za-z0-9_-]+)\/devices$/);
  if (devicesMatch) {
    if (request.method === "PUT") return handleUpsertDevice(request, env, devicesMatch[1]);
    if (request.method === "DELETE") return handleRemoveDevice(request, env, devicesMatch[1]);
    return json({ error: "Method not allowed" }, 405);
  }

  const hookMgmtMatch = pathname.match(/^\/v1\/hooks\/([A-Za-z0-9_-]+)$/);
  if (hookMgmtMatch) {
    if (request.method !== "DELETE") return json({ error: "Method not allowed" }, 405);
    return handleDeleteHook(request, env, hookMgmtMatch[1]);
  }

  return json({ error: "Not found" }, 404);
}

// MARK: - Client Management Endpoints

async function handleCreateHook(request, env) {
  const rateError = await enforceRateLimit(env.REGISTER_LIMITER, clientIpKey(request));
  if (rateError) return rateError;

  const inviteError = await checkInviteGate(request, env);
  if (inviteError) return inviteError;

  const body = await readJsonBody(request);
  if (body.error) return body.error;

  const device = parseDeviceInput(body.data);
  if (device.error) return json({ error: device.error }, 400);

  // Proof-of-APNs-Token: verify Apple recognizes this token for our exact bundle ID
  // BEFORE performing any KV reads or writes.
  const apnsCheck = await probeApnsToken(env, device.token, device.env);
  if (!apnsCheck.ok) {
    return json({ error: "Device token rejected by APNs", reason: apnsCheck.reason }, 403);
  }

  // Enforce 1 active hook per device token to prevent storage flooding from a single device.
  const tokenHash = await sha256Hex(device.token);
  const existingHookId = await env.PUSH_STORE.get(deviceIndexKey(tokenHash));
  if (existingHookId && HOOK_ID_RE.test(existingHookId)) {
    const existingRecord = await loadHookRecord(env, existingHookId);
    if (existingRecord) {
      // Remove this device from its previous orphaned hook so it can cleanly re-register.
      const remaining = existingRecord.payload.devices.filter((d) => d.tokenHash !== tokenHash);
      if (remaining.length === 0) {
        await env.PUSH_STORE.delete(hookKey(existingHookId));
      } else {
        existingRecord.payload.devices = remaining;
        await saveHookRecord(env, existingHookId, existingRecord.manageTokenHash, existingRecord.payload);
      }
    }
  }

  const hookId = randomBase64Url(24); // 192 bits
  const manageToken = randomBase64Url(32); // 256 bits
  const manageTokenHash = await sha256Hex(manageToken);

  const payload = {
    webhookSecret: null,
    devices: [
      {
        tokenHash,
        token: device.token,
        env: device.env,
        platform: device.platform,
        updatedAt: Date.now(),
      },
    ],
  };

  await saveHookRecord(env, hookId, manageTokenHash, payload);
  await env.PUSH_STORE.put(deviceIndexKey(tokenHash), hookId, { expirationTtl: TTL_SECONDS });

  const origin = new URL(request.url).origin;
  return json(
    {
      hookId,
      manageToken,
      webhookUrl: `${origin}/v1/hook/${hookId}`,
    },
    201
  );
}

async function handleSetSecret(request, env, hookId) {
  if (!HOOK_ID_RE.test(hookId)) return json({ error: "Invalid hookId" }, 400);

  const rateError = await enforceRateLimit(env.REGISTER_LIMITER, clientIpKey(request));
  if (rateError) return rateError;

  const auth = await authenticateHook(request, env, hookId);
  if (auth.error) return auth.error;

  const body = await readJsonBody(request);
  if (body.error) return body.error;

  const secret = typeof body.data?.signingSecret === "string" ? body.data.signingSecret.trim() : "";
  if (!WHSEC_RE.test(secret)) {
    return json({ error: "Invalid Resend signing secret format" }, 400);
  }

  auth.record.payload.webhookSecret = secret;
  await saveHookRecord(env, hookId, auth.record.manageTokenHash, auth.record.payload);
  return json({ ok: true });
}

async function handleUpsertDevice(request, env, hookId) {
  if (!HOOK_ID_RE.test(hookId)) return json({ error: "Invalid hookId" }, 400);

  const rateError = await enforceRateLimit(env.REGISTER_LIMITER, clientIpKey(request));
  if (rateError) return rateError;

  const auth = await authenticateHook(request, env, hookId);
  if (auth.error) return auth.error;

  const body = await readJsonBody(request);
  if (body.error) return body.error;

  const device = parseDeviceInput(body.data);
  if (device.error) return json({ error: device.error }, 400);

  const tokenHash = await sha256Hex(device.token);
  const devices = auth.record.payload.devices;
  const existingIndex = devices.findIndex((d) => d.tokenHash === tokenHash);

  // Only probe APNs for brand-new device tokens (or env changes) to avoid unnecessary Apple calls.
  const needsProbe = existingIndex === -1 || devices[existingIndex].env !== device.env;
  if (needsProbe) {
    const apnsCheck = await probeApnsToken(env, device.token, device.env);
    if (!apnsCheck.ok) {
      return json({ error: "Device token rejected by APNs", reason: apnsCheck.reason }, 403);
    }
  }

  if (existingIndex === -1 && devices.length >= MAX_DEVICES_PER_HOOK) {
    // Evict the stalest device slot if the user has more than MAX_DEVICES_PER_HOOK devices.
    devices.sort((a, b) => (a.updatedAt || 0) - (b.updatedAt || 0));
    const evicted = devices.shift();
    if (evicted?.tokenHash) {
      await env.PUSH_STORE.delete(deviceIndexKey(evicted.tokenHash));
    }
  }

  const entry = {
    tokenHash,
    token: device.token,
    env: device.env,
    platform: device.platform,
    updatedAt: Date.now(),
  };

  if (existingIndex >= 0) {
    devices[existingIndex] = entry;
  } else {
    devices.push(entry);
  }

  await saveHookRecord(env, hookId, auth.record.manageTokenHash, auth.record.payload);
  await env.PUSH_STORE.put(deviceIndexKey(tokenHash), hookId, { expirationTtl: TTL_SECONDS });

  return json({ ok: true, deviceCount: devices.length });
}

async function handleRemoveDevice(request, env, hookId) {
  if (!HOOK_ID_RE.test(hookId)) return json({ error: "Invalid hookId" }, 400);

  const rateError = await enforceRateLimit(env.REGISTER_LIMITER, clientIpKey(request));
  if (rateError) return rateError;

  const auth = await authenticateHook(request, env, hookId);
  if (auth.error) return auth.error;

  const body = await readJsonBody(request);
  if (body.error) return body.error;

  const token = typeof body.data?.deviceToken === "string" ? body.data.deviceToken.trim().toLowerCase() : "";
  if (!DEVICE_TOKEN_RE.test(token)) return json({ error: "Invalid deviceToken" }, 400);

  const tokenHash = await sha256Hex(token);
  const remaining = auth.record.payload.devices.filter((d) => d.tokenHash !== tokenHash);
  await env.PUSH_STORE.delete(deviceIndexKey(tokenHash));

  if (remaining.length === 0) {
    await env.PUSH_STORE.delete(hookKey(hookId));
    return json({ ok: true, deletedHook: true, deviceCount: 0 });
  }

  auth.record.payload.devices = remaining;
  await saveHookRecord(env, hookId, auth.record.manageTokenHash, auth.record.payload);
  return json({ ok: true, deletedHook: false, deviceCount: remaining.length });
}

async function handleDeleteHook(request, env, hookId) {
  if (!HOOK_ID_RE.test(hookId)) return json({ error: "Invalid hookId" }, 400);

  const rateError = await enforceRateLimit(env.REGISTER_LIMITER, clientIpKey(request));
  if (rateError) return rateError;

  const auth = await authenticateHook(request, env, hookId);
  if (auth.error) return auth.error;

  await Promise.all([
    env.PUSH_STORE.delete(hookKey(hookId)),
    ...auth.record.payload.devices.map((d) => env.PUSH_STORE.delete(deviceIndexKey(d.tokenHash))),
  ]);

  return json({ ok: true, deletedHook: true });
}

// MARK: - Incoming Resend Webhook Endpoint

async function handleWebhook(request, env, hookId) {
  if (!HOOK_ID_RE.test(hookId)) return json({ error: "Not found" }, 404);

  // Per-hook rate limit (0 KV writes). Return 202 on limit hit so Svix doesn't retry-storm.
  if (env.HOOK_LIMITER) {
    const { success } = await env.HOOK_LIMITER.limit({ key: `hook:${hookId}` });
    if (!success) return json({ ok: true, throttled: true }, 202);
  }

  // Require Svix signature headers before touching KV.
  const svixId = request.headers.get("svix-id") || "";
  const svixTimestamp = request.headers.get("svix-timestamp") || "";
  const svixSignature = request.headers.get("svix-signature") || "";
  if (!svixId || !svixTimestamp || !svixSignature) {
    return json({ error: "Missing signature headers" }, 401);
  }

  // Validate timestamp replay window BEFORE reading KV.
  const ts = Number(svixTimestamp);
  const nowSec = Math.floor(Date.now() / 1000);
  if (!Number.isFinite(ts) || Math.abs(nowSec - ts) > SVIX_TOLERANCE_SECONDS) {
    return json({ error: "Stale or invalid timestamp" }, 401);
  }

  const rawResult = await readRawBody(request);
  if (rawResult.error) return rawResult.error;
  const rawBody = rawResult.text;

  // In-memory deduplication for duplicate Svix deliveries within the window.
  const dedupKey = `${hookId}:${svixId}`;
  if (isDuplicateSvixId(dedupKey)) {
    return json({ ok: true, duplicate: true }, 200);
  }

  // 1 KV read, 0 KV writes on normal email delivery.
  const record = await loadHookRecord(env, hookId);
  if (!record || !record.payload.webhookSecret) {
    // 410 tells Svix/Resend the endpoint is gone rather than retrying indefinitely.
    return json({ error: "Hook not active" }, 410);
  }

  const validSig = await verifySvixSignature({
    secret: record.payload.webhookSecret,
    svixId,
    svixTimestamp,
    svixSignature,
    rawBody,
  });
  if (!validSig) {
    return json({ error: "Invalid signature" }, 401);
  }

  recordSvixId(dedupKey);

  let event;
  try {
    event = JSON.parse(rawBody);
  } catch {
    return json({ error: "Invalid JSON" }, 400);
  }

  // Only forward inbound Resend Inbox email events; ignore everything else cleanly.
  if (event?.type !== "inbox.email.received") {
    return json({ ok: true, ignored: true }, 200);
  }
  const data = event?.data;
  if (!data) {
    return json({ ok: true, ignored: true }, 200);
  }
  // Resend sends `data.source = "system"` on inbox.email.received; direction lives on `data.email.direction`.
  if (data.email?.direction && data.email.direction !== "inbound") {
    return json({ ok: true, ignored: true }, 200);
  }

  // Extract ONLY opaque Resend IDs — discard any sender/recipient/subject metadata immediately.
  const inboxId = typeof data.inbox_id === "string" ? data.inbox_id : "";
  const threadId = typeof data.thread_id === "string" ? data.thread_id : "";
  const emailId = typeof data.email_id === "string" ? data.email_id : "";
  if (!RESEND_ID_RE.test(inboxId) || !RESEND_ID_RE.test(threadId) || !RESEND_ID_RE.test(emailId)) {
    return json({ ok: true, ignored: true }, 200);
  }

  // Fan out opaque wake-up pushes to all registered devices (max 6).
  const deadTokenHashes = [];
  await Promise.all(
    record.payload.devices.map(async (device) => {
      const result = await sendOpaqueMailPush(env, device, { inboxId, threadId, emailId });
      if (result.prune) {
        deadTokenHashes.push(device.tokenHash);
      }
    })
  );

  // Auto-prune permanently dead APNs tokens (410 Unregistered / 400 BadDeviceToken).
  if (deadTokenHashes.length > 0) {
    const deadSet = new Set(deadTokenHashes);
    const remaining = record.payload.devices.filter((d) => !deadSet.has(d.tokenHash));
    await Promise.all(deadTokenHashes.map((h) => env.PUSH_STORE.delete(deviceIndexKey(h))));
    if (remaining.length === 0) {
      await env.PUSH_STORE.delete(hookKey(hookId));
    } else {
      record.payload.devices = remaining;
      await saveHookRecord(env, hookId, record.manageTokenHash, record.payload);
    }
  }

  return json({ ok: true }, 200);
}

// MARK: - Apple APNs

async function probeApnsToken(env, deviceToken, apnsEnv) {
  if (env.__TEST_APNS_FETCH) {
    return sendApnsRequest(env, deviceToken, apnsEnv, {
      pushType: "background",
      priority: "5",
      expiration: "0",
      payload: { aps: { "content-available": 1 }, stacks_verify: true },
    });
  }
  return sendApnsRequest(env, deviceToken, apnsEnv, {
    pushType: "background",
    priority: "5",
    expiration: "0",
    payload: { aps: { "content-available": 1 }, stacks_verify: true },
  });
}

async function sendOpaqueMailPush(env, device, ids) {
  // Zero email content leaves this Worker or crosses Apple APNs.
  // Silent background push (`content-available: 1`) wakes Stacks on-device to fetch from Resend,
  // triage into the right stack, and only post a local notification if the destination stack
  // (or OTP detection) is enabled for notifications.
  const apnsPayload = {
    aps: {
      "content-available": 1,
    },
    inbox_id: ids.inboxId,
    thread_id: ids.threadId,
    email_id: ids.emailId,
  };

  return sendApnsRequest(env, device.token, device.env, {
    pushType: "background",
    priority: "5",
    expiration: String(Math.floor(Date.now() / 1000) + 24 * 60 * 60),
    collapseId: ids.emailId.slice(0, 64),
    payload: apnsPayload,
  });
}

async function sendApnsRequest(env, deviceToken, apnsEnv, options) {
  const jwt = await getApnsJwt(env);
  const host = apnsEnv === "sandbox" ? APNS_SANDBOX_HOST : APNS_PROD_HOST;
  const endpoint = `${host}/3/device/${deviceToken}`;

  const headers = {
    authorization: `bearer ${jwt}`,
    "apns-topic": env.APNS_TOPIC || APNS_TOPIC,
    "apns-push-type": options.pushType,
    "apns-priority": options.priority,
    "apns-expiration": options.expiration,
    "content-type": "application/json",
  };
  if (options.collapseId) {
    headers["apns-collapse-id"] = options.collapseId;
  }

  const fetchImpl = env.__TEST_APNS_FETCH || fetch;
  const response = await fetchImpl(endpoint, {
    method: "POST",
    headers,
    body: JSON.stringify(options.payload),
  });

  if (response.ok) {
    return { ok: true, prune: false };
  }

  let reason = `HTTP_${response.status}`;
  try {
    const err = await response.json();
    if (err?.reason) reason = err.reason;
  } catch {
    // ignore non-JSON body
  }

  const prune =
    response.status === 410 ||
    reason === "Unregistered" ||
    reason === "BadDeviceToken" ||
    reason === "DeviceTokenNotForTopic";

  return { ok: false, status: response.status, reason, prune };
}

async function getApnsJwt(env) {
  const keyId = env.APNS_KEY_ID;
  const teamId = env.APNS_TEAM_ID;
  const privateKeyPem = env.APNS_PRIVATE_KEY;
  if (!keyId || !teamId || !privateKeyPem) {
    throw new Error("APNs secrets not configured");
  }

  const now = Date.now();
  if (cachedApnsJwt && cachedApnsJwt.keyId === keyId && now - cachedApnsJwt.issuedAt < APNS_JWT_TTL_MS) {
    return cachedApnsJwt.token;
  }

  const header = base64UrlEncodeBytes(new TextEncoder().encode(JSON.stringify({ alg: "ES256", kid: keyId })));
  const claims = base64UrlEncodeBytes(
    new TextEncoder().encode(JSON.stringify({ iss: teamId, iat: Math.floor(now / 1000) }))
  );
  const signingInput = `${header}.${claims}`;

  const keyData = pemToArrayBuffer(privateKeyPem);
  const cryptoKey = await crypto.subtle.importKey(
    "pkcs8",
    keyData,
    { name: "ECDSA", namedCurve: "P-256" },
    false,
    ["sign"]
  );

  // Web Crypto ECDSA returns IEEE P1363 raw (r || s) 64-byte signature, which is exactly what JWS ES256 requires.
  const sigBuffer = await crypto.subtle.sign(
    { name: "ECDSA", hash: "SHA-256" },
    cryptoKey,
    new TextEncoder().encode(signingInput)
  );
  const token = `${signingInput}.${base64UrlEncodeBytes(new Uint8Array(sigBuffer))}`;

  cachedApnsJwt = { token, issuedAt: now, keyId };
  return token;
}

// MARK: - Svix Webhook Signature Verification

export async function verifySvixSignature({ secret, svixId, svixTimestamp, svixSignature, rawBody }) {
  if (!WHSEC_RE.test(secret)) return false;

  const secretBytes = base64Decode(secret.slice("whsec_".length));
  const hmacKey = await crypto.subtle.importKey(
    "raw",
    secretBytes,
    { name: "HMAC", hash: "SHA-256" },
    false,
    ["sign"]
  );

  const signedContent = `${svixId}.${svixTimestamp}.${rawBody}`;
  const expectedMac = new Uint8Array(
    await crypto.subtle.sign("HMAC", hmacKey, new TextEncoder().encode(signedContent))
  );

  const signatures = svixSignature.split(" ");
  for (const entry of signatures) {
    const commaIdx = entry.indexOf(",");
    if (commaIdx === -1) continue;
    const version = entry.slice(0, commaIdx);
    const sigBase64 = entry.slice(commaIdx + 1);
    if (version !== "v1" || !sigBase64) continue;
    let candidateBytes;
    try {
      candidateBytes = base64Decode(sigBase64);
    } catch {
      continue;
    }
    if (timingSafeEqualBytes(expectedMac, candidateBytes)) {
      return true;
    }
  }
  return false;
}

// MARK: - Encrypted KV Storage (AES-256-GCM)

function hookKey(hookId) {
  return `hook:${hookId}`;
}

function deviceIndexKey(tokenHash) {
  return `dev:${tokenHash}`;
}

async function loadHookRecord(env, hookId) {
  const raw = await env.PUSH_STORE.get(hookKey(hookId));
  if (!raw) return null;
  try {
    const envelope = JSON.parse(raw);
    const payload = await decryptJson(env.ENCRYPTION_KEY, envelope.iv, envelope.ct);
    return { manageTokenHash: envelope.m, payload };
  } catch {
    return null;
  }
}

async function saveHookRecord(env, hookId, manageTokenHash, payload) {
  const { iv, ct } = await encryptJson(env.ENCRYPTION_KEY, payload);
  const envelope = JSON.stringify({ v: 1, m: manageTokenHash, iv, ct });
  await env.PUSH_STORE.put(hookKey(hookId), envelope, { expirationTtl: TTL_SECONDS });
}

async function importAesKey(base64Key) {
  if (!base64Key) throw new Error("ENCRYPTION_KEY not configured");
  const raw = base64Decode(base64Key);
  if (raw.byteLength !== 32) throw new Error("ENCRYPTION_KEY must be 32 bytes (base64)");
  return crypto.subtle.importKey("raw", raw, { name: "AES-GCM" }, false, ["encrypt", "decrypt"]);
}

async function encryptJson(base64Key, obj) {
  const key = await importAesKey(base64Key);
  const iv = crypto.getRandomValues(new Uint8Array(12));
  const plaintext = new TextEncoder().encode(JSON.stringify(obj));
  const ciphertext = new Uint8Array(await crypto.subtle.encrypt({ name: "AES-GCM", iv }, key, plaintext));
  return { iv: base64Encode(iv), ct: base64Encode(ciphertext) };
}

async function decryptJson(base64Key, ivB64, ctB64) {
  const key = await importAesKey(base64Key);
  const iv = base64Decode(ivB64);
  const ct = base64Decode(ctB64);
  const plaintext = await crypto.subtle.decrypt({ name: "AES-GCM", iv }, key, ct);
  return JSON.parse(new TextDecoder().decode(plaintext));
}

// MARK: - Auth, Validation & Helpers

async function authenticateHook(request, env, hookId) {
  const authHeader = request.headers.get("authorization") || "";
  if (!authHeader.startsWith("Bearer ")) {
    return { error: json({ error: "Unauthorized" }, 401) };
  }
  const token = authHeader.slice(7).trim();
  if (token.length < 24 || token.length > 128) {
    return { error: json({ error: "Unauthorized" }, 401) };
  }

  const record = await loadHookRecord(env, hookId);
  if (!record) {
    return { error: json({ error: "Hook not found" }, 404) };
  }

  const providedHash = await sha256Hex(token);
  const expected = new TextEncoder().encode(record.manageTokenHash);
  const provided = new TextEncoder().encode(providedHash);
  if (!timingSafeEqualBytes(expected, provided)) {
    return { error: json({ error: "Unauthorized" }, 401) };
  }

  return { record };
}

async function checkInviteGate(request, env) {
  if (!env.PUSH_INVITE_CODE) return null;
  const supplied = request.headers.get("x-stacks-invite") || "";
  const a = new TextEncoder().encode(env.PUSH_INVITE_CODE);
  const b = new TextEncoder().encode(supplied);
  if (!timingSafeEqualBytes(a, b)) {
    return json({ error: "Registration requires an invite code" }, 403);
  }
  return null;
}

async function enforceRateLimit(limiter, key) {
  if (!limiter) return null;
  const { success } = await limiter.limit({ key });
  if (!success) return json({ error: "Too many requests" }, 429);
  return null;
}

function clientIpKey(request) {
  return `ip:${request.headers.get("cf-connecting-ip") || "local"}`;
}

function parseDeviceInput(data) {
  const token = typeof data?.deviceToken === "string" ? data.deviceToken.trim().toLowerCase() : "";
  if (!DEVICE_TOKEN_RE.test(token)) return { error: "Invalid APNs deviceToken" };

  const env = data?.environment === "sandbox" ? "sandbox" : data?.environment === "production" ? "production" : null;
  if (!env) return { error: "environment must be 'production' or 'sandbox'" };

  const platform = data?.platform === "ios" || data?.platform === "macos" ? data.platform : "ios";
  return { token, env, platform };
}

async function readRawBody(request) {
  const contentLength = Number(request.headers.get("content-length") || 0);
  if (contentLength > MAX_BODY_BYTES) {
    return { error: json({ error: "Payload too large" }, 413) };
  }
  const buf = await request.arrayBuffer();
  if (buf.byteLength > MAX_BODY_BYTES) {
    return { error: json({ error: "Payload too large" }, 413) };
  }
  return { text: new TextDecoder().decode(buf) };
}

async function readJsonBody(request) {
  const raw = await readRawBody(request);
  if (raw.error) return raw;
  try {
    return { data: JSON.parse(raw.text) };
  } catch {
    return { error: json({ error: "Invalid JSON" }, 400) };
  }
}

function isDuplicateSvixId(key) {
  const now = Date.now();
  const seenAt = recentSvixIds.get(key);
  if (seenAt && now - seenAt < DEDUP_TTL_MS) return true;
  return false;
}

function recordSvixId(key) {
  const now = Date.now();
  recentSvixIds.set(key, now);
  if (recentSvixIds.size > DEDUP_MAX_ENTRIES) {
    for (const [k, ts] of recentSvixIds) {
      if (now - ts >= DEDUP_TTL_MS || recentSvixIds.size > DEDUP_MAX_ENTRIES) {
        recentSvixIds.delete(k);
      }
      if (recentSvixIds.size <= DEDUP_MAX_ENTRIES / 2) break;
    }
  }
}

async function sha256Hex(text) {
  const hash = await crypto.subtle.digest("SHA-256", new TextEncoder().encode(text));
  return Array.from(new Uint8Array(hash))
    .map((b) => b.toString(16).padStart(2, "0"))
    .join("");
}

function randomBase64Url(numBytes) {
  return base64UrlEncodeBytes(crypto.getRandomValues(new Uint8Array(numBytes)));
}

function timingSafeEqualBytes(a, b) {
  if (a.byteLength !== b.byteLength) return false;
  if (typeof crypto.subtle.timingSafeEqual === "function") {
    return crypto.subtle.timingSafeEqual(a, b);
  }
  let diff = 0;
  for (let i = 0; i < a.byteLength; i++) diff |= a[i] ^ b[i];
  return diff === 0;
}

function pemToArrayBuffer(pem) {
  const clean = pem
    .replace(/-----BEGIN PRIVATE KEY-----/g, "")
    .replace(/-----END PRIVATE KEY-----/g, "")
    .replace(/\s+/g, "");
  return base64Decode(clean).buffer;
}

function base64Encode(bytes) {
  let binary = "";
  for (let i = 0; i < bytes.byteLength; i++) binary += String.fromCharCode(bytes[i]);
  return btoa(binary);
}

function base64Decode(str) {
  const binary = atob(str);
  const bytes = new Uint8Array(binary.length);
  for (let i = 0; i < binary.length; i++) bytes[i] = binary.charCodeAt(i);
  return bytes;
}

function base64UrlEncodeBytes(bytes) {
  return base64Encode(bytes).replace(/\+/g, "-").replace(/\//g, "_").replace(/=+$/g, "");
}

function json(data, status = 200) {
  return new Response(JSON.stringify(data), {
    status,
    headers: {
      "Content-Type": "application/json; charset=utf-8",
      "Cache-Control": "no-store",
    },
  });
}
