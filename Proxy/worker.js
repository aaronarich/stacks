// Stacks privacy proxy.
//
// The Stacks mail app calls this so that senders see Cloudflare's network instead of your IP
// address, and never get cookies or your real User-Agent.
//
//   GET /auth/app?state=…  After Cloudflare Access sign-in, hands the Access JWT back to the
//                          Stacks app via stacks://proxy-auth#token=…&state=…
//   GET /health            Returns {"ok": true, "email": "…", "exp": …} when authorized.
//   GET /image?url=…       Fetches a remote image and returns its bytes. Images only, size-capped.
//   GET /resolve?url=…     If the link is a click-tracking redirect, follows it and returns where it
//                          ends up: {"url": "…", "unwrapped": true}. Other links come back untouched.
//
// Authentication:
//   - Preferred: Cloudflare Access in front of this custom domain, with ACCESS_TEAM_DOMAIN and
//     ACCESS_AUD set in wrangler.jsonc. Cloudflare blocks unauthenticated requests at the edge,
//     and this Worker also verifies the RS256 Access JWT signature, issuer, audience, and expiry.
//   - Fallback (no Access): set PROXY_TOKEN via `wrangler secret put PROXY_TOKEN` and send
//     `Authorization: Bearer <PROXY_TOKEN>`.

const MAX_IMAGE_BYTES = 5_000_000;
const MAX_HOPS = 5;
const JWKS_CACHE_MS = 10 * 60 * 1000;
const UPSTREAM_HEADERS = {
  "User-Agent": "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko)",
  "Accept-Language": "en",
};

const jwksCache = new Map();

export default {
  async fetch(request, env) {
    if (request.method !== "GET") return text("Method not allowed", 405);

    const auth = await authorize(request, env);
    if (auth.error) return text(auth.error, auth.status);

    const { pathname, searchParams } = new URL(request.url);
    if (pathname === "/auth/app") return appAuthCallback(searchParams, auth);
    if (pathname === "/health") {
      return json({ ok: true, email: auth.email ?? null, exp: auth.exp ?? null }, { "Cache-Control": "no-store" });
    }

    const target = parseTarget(searchParams.get("url"));
    if (!target) return text("Missing or disallowed url", 400);

    try {
      if (pathname === "/image") return await image(target);
      if (pathname === "/resolve") return await resolve(target);
    } catch {
      return text("Upstream request failed", 502);
    }
    return text("Not found", 404);
  },
};

function appAuthCallback(searchParams, auth) {
  if (!auth.token) return text("Cloudflare Access token not present", 401);
  const state = searchParams.get("state") || "";
  if (!/^[A-Za-z0-9_-]{16,128}$/.test(state)) return text("Invalid state", 400);

  const params = new URLSearchParams({ token: auth.token, state });
  if (auth.email) params.set("email", auth.email);
  if (auth.exp) params.set("exp", String(auth.exp));

  return new Response(null, {
    status: 302,
    headers: {
      Location: `stacks://proxy-auth#${params.toString()}`,
      "Cache-Control": "no-store",
    },
  });
}

async function image(target) {
  const upstream = await fetch(target, {
    headers: { ...UPSTREAM_HEADERS, Accept: "image/*" },
    redirect: "follow",
    signal: AbortSignal.timeout(15_000),
  });
  if (!upstream.ok) return text("Upstream error", 502);

  const type = (upstream.headers.get("content-type") || "").split(";")[0].trim().toLowerCase();
  if (!type.startsWith("image/")) return text("Not an image", 415);
  if (Number(upstream.headers.get("content-length") || 0) > MAX_IMAGE_BYTES) return text("Too large", 413);

  const body = await upstream.arrayBuffer();
  if (body.byteLength > MAX_IMAGE_BYTES) return text("Too large", 413);
  return new Response(body, { headers: { "Content-Type": type, "Cache-Control": "private, max-age=86400" } });
}

// Follows redirects only while the link still looks like a tracker, and never requests the
// destination itself. That matters for sign-in and confirmation links, which often work once:
// fetching them here would use them up before the browser gets there.
async function resolve(target) {
  let current = target;
  let unwrapped = false;
  for (let hop = 0; hop < MAX_HOPS && looksLikeTracker(current); hop++) {
    const response = await fetch(current, {
      headers: { ...UPSTREAM_HEADERS, Accept: "text/html,*/*" },
      redirect: "manual",
      signal: AbortSignal.timeout(6_000),
    });
    response.body?.cancel();
    const location = response.headers.get("location");
    if (response.status < 300 || response.status >= 400 || !location) break;
    const next = parseTarget(new URL(location, current).toString());
    if (!next) break;
    current = next;
    unwrapped = true;
  }
  return json({ url: current.toString(), unwrapped });
}

const TRACKER_LABELS = new Set([
  "click", "clicks", "clk", "track", "tracking", "trk", "link", "links", "lnk", "elink", "url",
  "redirect", "go", "email", "e", "t", "r", "ct", "cl", "mailer",
]);
const TRACKER_DOMAINS = [
  "list-manage.com", "sendgrid.net", "mailgun.org", "mandrillapp.com", "hubspotlinks.com",
  "hubspotemail.net", "awstrack.me", "mjt.lu", "klclick.com", "klclick1.com", "klclick2.com",
  "klclick3.com", "rs6.net", "createsend1.com", "cmail19.com", "cmail20.com", "exct.net",
  "sparkpostmail.com", "pstmrk.it", "customeriomail.com", "beehiiv.com", "convertkit-mail.com",
  "convertkit-mail2.com", "sailthru.com", "mkt.com", "t.co", "bit.ly", "lnkd.in",
];
const TRACKER_PATHS = [/\/ls\/click/i, /\/wf\/click/i, /\/track\/click/i, /\/CL0\//, /\/e\/c\//i, /\/c\/ey/i, /^\/redirect\b/i];

function looksLikeTracker(url) {
  const host = url.hostname.toLowerCase();
  if (TRACKER_DOMAINS.some((domain) => host === domain || host.endsWith("." + domain))) return true;
  // Subdomain labels only: "click.example.com" yes, "click.com" no.
  const labels = host.split(".").slice(0, -2);
  if (labels.some((label) => TRACKER_LABELS.has(label) || /^(click|track|link|email)\d+$/.test(label))) return true;
  return TRACKER_PATHS.some((pattern) => pattern.test(url.pathname));
}

// http(s) only, and never an IP address or local name: this proxy is for public websites.
function parseTarget(raw) {
  let url;
  try {
    url = new URL(raw);
  } catch {
    return null;
  }
  if (url.protocol !== "http:" && url.protocol !== "https:") return null;
  const host = url.hostname.toLowerCase();
  if (!host.includes(".") || host.endsWith(".local") || host.endsWith(".internal") || host === "localhost") return null;
  if (/^[\d.]+$/.test(host) || host.includes(":") || host.startsWith("[")) return null;
  url.username = "";
  url.password = "";
  return url;
}

// MARK: - Authorization

async function authorize(request, env) {
  const teamDomain = (env.ACCESS_TEAM_DOMAIN || "").replace(/\/+$/, "");
  const expectedAud = (env.ACCESS_AUD || "").trim();

  if (teamDomain && expectedAud) {
    const jwt = extractAccessJWT(request);
    if (!jwt) return { error: "Unauthorized", status: 401 };
    const payload = await verifyAccessJWT(jwt, teamDomain, expectedAud);
    if (!payload) return { error: "Unauthorized", status: 401 };
    return {
      token: jwt,
      email: typeof payload.email === "string" ? payload.email : null,
      exp: typeof payload.exp === "number" ? payload.exp : null,
    };
  }

  if (env.PROXY_TOKEN) {
    if (await bearerMatches(request, env.PROXY_TOKEN)) return { token: null, email: null, exp: null };
    return { error: "Unauthorized", status: 401 };
  }

  return { error: "Proxy authentication is not configured", status: 500 };
}

function extractAccessJWT(request) {
  const headerToken = request.headers.get("Cf-Access-Jwt-Assertion");
  if (headerToken && headerToken.trim()) return headerToken.trim();
  const cookieHeader = request.headers.get("Cookie") || "";
  for (const part of cookieHeader.split(";")) {
    const idx = part.indexOf("=");
    if (idx === -1) continue;
    const name = part.slice(0, idx).trim();
    if (name === "CF_Authorization") {
      const value = part.slice(idx + 1).trim();
      if (value) return value;
    }
  }
  return null;
}

async function verifyAccessJWT(jwt, teamDomain, expectedAud) {
  const parts = jwt.split(".");
  if (parts.length !== 3) return null;

  let header;
  let payload;
  try {
    header = JSON.parse(decodeBase64URLText(parts[0]));
    payload = JSON.parse(decodeBase64URLText(parts[1]));
  } catch {
    return null;
  }

  if (header.alg !== "RS256" || typeof header.kid !== "string" || !header.kid) return null;
  if (payload.iss !== teamDomain) return null;

  const aud = payload.aud;
  const audMatches = Array.isArray(aud) ? aud.includes(expectedAud) : aud === expectedAud;
  if (!audMatches) return null;

  const now = Math.floor(Date.now() / 1000);
  if (typeof payload.exp !== "number" || payload.exp <= now) return null;
  if (typeof payload.nbf === "number" && payload.nbf > now + 60) return null;

  let key = await signingKey(teamDomain, header.kid, false);
  if (!key) key = await signingKey(teamDomain, header.kid, true);
  if (!key) return null;

  const signingInput = new TextEncoder().encode(`${parts[0]}.${parts[1]}`);
  const signature = decodeBase64URLBytes(parts[2]);
  const valid = await crypto.subtle.verify("RSASSA-PKCS1-v1_5", key, signature, signingInput);
  return valid ? payload : null;
}

async function signingKey(teamDomain, kid, forceRefresh) {
  const now = Date.now();
  let entry = jwksCache.get(teamDomain);
  if (!entry || forceRefresh || now - entry.fetchedAt > JWKS_CACHE_MS) {
    const response = await fetch(`${teamDomain}/cdn-cgi/access/certs`, {
      signal: AbortSignal.timeout(5_000),
    });
    if (!response.ok) return null;
    const data = await response.json();
    const keys = new Map();
    for (const jwk of data.keys || []) {
      if (!jwk.kid || jwk.kty !== "RSA") continue;
      try {
        const cryptoKey = await crypto.subtle.importKey(
          "jwk",
          jwk,
          { name: "RSASSA-PKCS1-v1_5", hash: "SHA-256" },
          false,
          ["verify"],
        );
        keys.set(jwk.kid, cryptoKey);
      } catch {
        // Ignore non-RSA or unsupported keys in the JWKS response.
      }
    }
    entry = { keys, fetchedAt: now };
    jwksCache.set(teamDomain, entry);
  }
  return entry.keys.get(kid) || null;
}

function decodeBase64URLBytes(input) {
  const padded = input.replace(/-/g, "+").replace(/_/g, "/") + "=".repeat((4 - (input.length % 4)) % 4);
  const binary = atob(padded);
  const bytes = new Uint8Array(binary.length);
  for (let i = 0; i < binary.length; i++) bytes[i] = binary.charCodeAt(i);
  return bytes;
}

function decodeBase64URLText(input) {
  return new TextDecoder().decode(decodeBase64URLBytes(input));
}

// Compare hashes so the check takes the same time whether or not the token is close.
async function bearerMatches(request, token) {
  const header = request.headers.get("Authorization") || "";
  const given = header.startsWith("Bearer ") ? header.slice(7) : "";
  const encoder = new TextEncoder();
  const [a, b] = await Promise.all([
    crypto.subtle.digest("SHA-256", encoder.encode(given)),
    crypto.subtle.digest("SHA-256", encoder.encode(token)),
  ]);
  const left = new Uint8Array(a);
  const right = new Uint8Array(b);
  let difference = 0;
  for (let i = 0; i < left.length; i++) difference |= left[i] ^ right[i];
  return difference === 0;
}

function text(message, status) {
  return new Response(message, { status, headers: { "Content-Type": "text/plain" } });
}

function json(value, extraHeaders = {}) {
  return new Response(JSON.stringify(value), {
    headers: { "Content-Type": "application/json", ...extraHeaders },
  });
}
