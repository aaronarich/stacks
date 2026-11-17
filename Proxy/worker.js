// Stacks privacy proxy.
//
// The Stacks mail app calls this so that senders see Cloudflare's network instead of your IP
// address, and never get cookies or your real User-Agent.
//
//   GET /image?url=…    Fetches a remote image and returns its bytes. Images only, size-capped.
//   GET /resolve?url=…  If the link is a click-tracking redirect, follows it and returns where it
//                       ends up: {"url": "…", "unwrapped": true}. Other links come back untouched.
//
// Every request needs `Authorization: Bearer <PROXY_TOKEN>`. Without that this would be an open
// proxy anyone could use. Set the secret with: wrangler secret put PROXY_TOKEN

const MAX_IMAGE_BYTES = 5_000_000;
const MAX_HOPS = 5;
const UPSTREAM_HEADERS = {
  "User-Agent": "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko)",
  "Accept-Language": "en",
};

export default {
  async fetch(request, env) {
    if (request.method !== "GET") return text("Method not allowed", 405);
    if (!env.PROXY_TOKEN) return text("PROXY_TOKEN is not set", 500);
    if (!(await authorized(request, env.PROXY_TOKEN))) return text("Unauthorized", 401);

    const { pathname, searchParams } = new URL(request.url);
    const target = parseTarget(searchParams.get("url"));
    if (pathname === "/health") return json({ ok: true });
    if (!target) return text("Missing or disallowed url", 400);

    try {
      if (pathname === "/image") return await image(target);
      if (pathname === "/resolve") return await resolve(target);
    } catch (error) {
      return text("Upstream request failed", 502);
    }
    return text("Not found", 404);
  },
};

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

// Compare hashes so the check takes the same time whether or not the token is close.
async function authorized(request, token) {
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

function json(value) {
  return new Response(JSON.stringify(value), { headers: { "Content-Type": "application/json" } });
}
