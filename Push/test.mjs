// Standalone Node test suite for Push/worker.js.
// Run with: node Push/test.mjs

import assert from "node:assert/strict";
import crypto from "node:crypto";
import worker from "./worker.js";

// Generate a real ephemeral P-256 private key (PKCS#8 PEM) for testing ES256 APNs JWT signing.
const { privateKey } = crypto.generateKeyPairSync("ec", { namedCurve: "P-256" });
const APNS_PRIVATE_KEY = privateKey.export({ type: "pkcs8", format: "pem" });
const ENCRYPTION_KEY = crypto.randomBytes(32).toString("base64");

function makeMockKV() {
  const store = new Map();
  let writes = 0;
  let reads = 0;
  return {
    store,
    get writes() { return writes; },
    get reads() { return reads; },
    resetCounters() { writes = 0; reads = 0; },
    async get(k) { reads++; return store.get(k)?.value ?? null; },
    async put(k, value, opts) { writes++; store.set(k, { value, opts }); },
    async delete(k) { store.delete(k); },
  };
}

function makeLimiter(maxCalls) {
  const counts = new Map();
  return {
    async limit({ key }) {
      const next = (counts.get(key) || 0) + 1;
      counts.set(key, next);
      return { success: next <= maxCalls };
    },
  };
}

function signSvix(secret, svixId, svixTimestamp, rawBody) {
  const key = Buffer.from(secret.slice("whsec_".length), "base64");
  const sig = crypto
    .createHmac("sha256", key)
    .update(`${svixId}.${svixTimestamp}.${rawBody}`)
    .digest("base64");
  return `v1,${sig}`;
}

const VALID_TOKEN_1 = "a".repeat(64);
const VALID_TOKEN_2 = "b".repeat(64);
const FAKE_TOKEN = "f".repeat(64);
const WHSEC = "whsec_" + crypto.randomBytes(24).toString("base64");

async function runTests() {
  const kv = makeMockKV();
  const apnsCalls = [];
  let apnsResponder = async (url, init) => {
    apnsCalls.push({ url, headers: init.headers, body: JSON.parse(init.body) });
    if (url.endsWith(FAKE_TOKEN)) {
      return new Response(JSON.stringify({ reason: "BadDeviceToken" }), { status: 400 });
    }
    return new Response("", { status: 200 });
  };

  const env = {
    PUSH_STORE: kv,
    REGISTER_LIMITER: makeLimiter(50),
    HOOK_LIMITER: makeLimiter(3),
    APNS_KEY_ID: "TESTKEY123",
    APNS_TEAM_ID: "6ABA68FFVU",
    APNS_PRIVATE_KEY,
    ENCRYPTION_KEY,
    __TEST_APNS_FETCH: (url, init) => apnsResponder(url, init),
  };

  // 1. Forged APNs token is rejected with 403 and performs ZERO KV writes.
  {
    kv.resetCounters();
    const res = await worker.fetch(
      new Request("https://stacks-push.aarich.dev/v1/hooks", {
        method: "POST",
        headers: { "Content-Type": "application/json" },
        body: JSON.stringify({ deviceToken: FAKE_TOKEN, environment: "production", platform: "ios" }),
      }),
      env
    );
    assert.equal(res.status, 403);
    assert.equal(kv.writes, 0, "Forged token must never write to KV");
  }

  // 2. Genuine APNs token registers cleanly and encrypts secret + token in KV with 90d TTL.
  let hookId, manageToken, webhookUrl;
  {
    const res = await worker.fetch(
      new Request("https://stacks-push.aarich.dev/v1/hooks", {
        method: "POST",
        headers: { "Content-Type": "application/json" },
        body: JSON.stringify({ deviceToken: VALID_TOKEN_1, environment: "production", platform: "ios" }),
      }),
      env
    );
    assert.equal(res.status, 201);
    const data = await res.json();
    hookId = data.hookId;
    manageToken = data.manageToken;
    webhookUrl = data.webhookUrl;
    assert.ok(hookId.length >= 32);
    assert.ok(manageToken.length >= 32);

    const rawKv = kv.store.get(`hook:${hookId}`);
    assert.equal(rawKv.opts.expirationTtl, 90 * 24 * 60 * 60);
    assert.ok(!rawKv.value.includes(VALID_TOKEN_1), "APNs token must be encrypted at rest in KV");
    assert.ok(!rawKv.value.includes(manageToken), "manageToken must be hashed, never plaintext");
  }

  // 3. Wrong manageToken cannot set webhook secret.
  {
    const res = await worker.fetch(
      new Request(`https://stacks-push.aarich.dev/v1/hooks/${hookId}/secret`, {
        method: "PUT",
        headers: { Authorization: "Bearer " + "x".repeat(40), "Content-Type": "application/json" },
        body: JSON.stringify({ signingSecret: WHSEC }),
      }),
      env
    );
    assert.equal(res.status, 401);
  }

  // 4. Correct manageToken attaches webhook signing secret (encrypted at rest).
  {
    const res = await worker.fetch(
      new Request(`https://stacks-push.aarich.dev/v1/hooks/${hookId}/secret`, {
        method: "PUT",
        headers: { Authorization: `Bearer ${manageToken}`, "Content-Type": "application/json" },
        body: JSON.stringify({ signingSecret: WHSEC }),
      }),
      env
    );
    assert.equal(res.status, 200);
    assert.ok(!kv.store.get(`hook:${hookId}`).value.includes(WHSEC), "whsec must be encrypted at rest");
  }

  // 5. Add second device (Mac) to the same hook.
  {
    const res = await worker.fetch(
      new Request(`https://stacks-push.aarich.dev/v1/hooks/${hookId}/devices`, {
        method: "PUT",
        headers: { Authorization: `Bearer ${manageToken}`, "Content-Type": "application/json" },
        body: JSON.stringify({ deviceToken: VALID_TOKEN_2, environment: "sandbox", platform: "macos" }),
      }),
      env
    );
    assert.equal(res.status, 200);
    const data = await res.json();
    assert.equal(data.deviceCount, 2);
  }

  // 6. Webhook with invalid signature is rejected (401) and sends NO APNs pushes.
  {
    apnsCalls.length = 0;
    const rawBody = JSON.stringify({
      type: "inbox.email.received",
      data: { source: "inbound", inbox_id: "inb_1", thread_id: "thr_1", email_id: "msg_1" },
    });
    const ts = String(Math.floor(Date.now() / 1000));
    const res = await worker.fetch(
      new Request(webhookUrl, {
        method: "POST",
        headers: {
          "Content-Type": "application/json",
          "svix-id": "svix_bad",
          "svix-timestamp": ts,
          "svix-signature": "v1,AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=",
        },
        body: rawBody,
      }),
      env
    );
    assert.equal(res.status, 401);
    assert.equal(apnsCalls.length, 0);
  }

  // 7. Valid webhook delivers ONLY opaque IDs (strips sender/subject/body!) with ZERO KV writes.
  {
    apnsCalls.length = 0;
    kv.resetCounters();
    const rawBody = JSON.stringify({
      type: "inbox.email.received",
      data: {
        source: "system",
        inbox_id: "inb_abc",
        thread_id: "thr_xyz",
        email_id: "msg_123",
        email: {
          direction: "inbound",
          from: "secret-sender@example.com",
          subject: "Top Secret Subject",
        },
        text: "Private body text",
      },
    });
    const ts = String(Math.floor(Date.now() / 1000));
    const sig = signSvix(WHSEC, "svix_1", ts, rawBody);
    const res = await worker.fetch(
      new Request(webhookUrl, {
        method: "POST",
        headers: {
          "Content-Type": "application/json",
          "svix-id": "svix_1",
          "svix-timestamp": ts,
          "svix-signature": sig,
        },
        body: rawBody,
      }),
      env
    );
    assert.equal(res.status, 200);
    assert.equal(kv.writes, 0, "Normal webhook delivery must do ZERO KV writes");
    assert.equal(apnsCalls.length, 2, "Should fan out to both iPhone and Mac");

    for (const call of apnsCalls) {
      const serialized = JSON.stringify(call.body);
      assert.ok(!serialized.includes("secret-sender"), "Sender must NEVER cross APNs");
      assert.ok(!serialized.includes("Top Secret"), "Subject must NEVER cross APNs");
      assert.ok(!serialized.includes("Private body"), "Body must NEVER cross APNs");
      assert.equal(call.headers["apns-push-type"], "background");
      assert.equal(call.headers["apns-priority"], "5");
      assert.equal(call.body.aps["content-available"], 1);
      assert.equal(call.body.aps.alert, undefined);
      assert.equal(call.body.aps["mutable-content"], undefined);
      assert.equal(call.body.inbox_id, "inb_abc");
      assert.equal(call.body.thread_id, "thr_xyz");
      assert.equal(call.body.email_id, "msg_123");
      assert.equal(call.headers["apns-collapse-id"], "msg_123");
    }
    assert.ok(apnsCalls[0].url.startsWith("https://api.push.apple.com/"));
    assert.ok(apnsCalls[1].url.startsWith("https://api.sandbox.push.apple.com/"));
  }

  // 8. Replaying same svix-id is deduplicated (0 APNs pushes).
  {
    apnsCalls.length = 0;
    const rawBody = JSON.stringify({
      type: "inbox.email.received",
      data: { source: "inbound", inbox_id: "inb_abc", thread_id: "thr_xyz", email_id: "msg_123" },
    });
    const ts = String(Math.floor(Date.now() / 1000));
    const sig = signSvix(WHSEC, "svix_1", ts, rawBody);
    const res = await worker.fetch(
      new Request(webhookUrl, {
        method: "POST",
        headers: { "svix-id": "svix_1", "svix-timestamp": ts, "svix-signature": sig },
        body: rawBody,
      }),
      env
    );
    assert.equal(res.status, 200);
    assert.equal(apnsCalls.length, 0);
  }

  // 9. Per-hook rate limit returns 202 (coalesced, no Svix retry storm).
  {
    // HOOK_LIMITER had maxCalls=2, already used 2 above (valid + dup). Next call hits limit.
    const res = await worker.fetch(
      new Request(webhookUrl, {
        method: "POST",
        headers: { "svix-id": "svix_3", "svix-timestamp": String(Math.floor(Date.now() / 1000)), "svix-signature": "v1,x" },
        body: "{}",
      }),
      env
    );
    assert.equal(res.status, 202);
  }

  // 10. Dead APNs token (410 Unregistered) is auto-pruned from KV.
  {
    env.HOOK_LIMITER = makeLimiter(10);
    apnsResponder = async (url) => {
      if (url.endsWith(VALID_TOKEN_2)) {
        return new Response(JSON.stringify({ reason: "Unregistered" }), { status: 410 });
      }
      return new Response("", { status: 200 });
    };
    const rawBody = JSON.stringify({
      type: "inbox.email.received",
      data: { source: "inbound", inbox_id: "inb_abc", thread_id: "thr_xyz", email_id: "msg_456" },
    });
    const ts = String(Math.floor(Date.now() / 1000));
    const sig = signSvix(WHSEC, "svix_prune", ts, rawBody);
    const res = await worker.fetch(
      new Request(webhookUrl, {
        method: "POST",
        headers: { "svix-id": "svix_prune", "svix-timestamp": ts, "svix-signature": sig },
        body: rawBody,
      }),
      env
    );
    assert.equal(res.status, 200);

    // Removing the remaining device deletes the entire hook cleanly.
    const delRes = await worker.fetch(
      new Request(`https://stacks-push.aarich.dev/v1/hooks/${hookId}/devices`, {
        method: "DELETE",
        headers: { Authorization: `Bearer ${manageToken}`, "Content-Type": "application/json" },
        body: JSON.stringify({ deviceToken: VALID_TOKEN_1 }),
      }),
      env
    );
    assert.equal(delRes.status, 200);
    const delData = await delRes.json();
    assert.equal(delData.deletedHook, true);
    assert.equal(kv.store.has(`hook:${hookId}`), false);
  }

  // 11. Oversized payload (> 8 KB) is rejected with 413.
  {
    const res = await worker.fetch(
      new Request("https://stacks-push.aarich.dev/v1/hooks", {
        method: "POST",
        body: "x".repeat(9000),
      }),
      env
    );
    assert.equal(res.status, 413);
  }

  console.log("All 11 Push Worker privacy & anti-abuse tests passed!");
}

runTests().catch((err) => {
  console.error(err);
  process.exit(1);
});
