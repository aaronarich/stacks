# Stacks Zero-Knowledge Push Relay (`stacks-push.aarich.dev`)

A minimal Cloudflare Worker that turns Resend `inbox.email.received` webhooks into opaque Apple Push Notifications (`mutable-content: 1`) so Stacks' on-device `StacksNotificationService` extension can fetch and display notifications locally.

## Privacy & Security Guarantees

- **Zero user credentials stored:** Users' Resend API keys never leave their devices.
- **Zero email content stored or forwarded:** The Worker only extracts `{ inbox_id, thread_id, email_id }`, immediately discards any other webhook fields, never writes its own logs, and sends only opaque IDs to APNs. Cloudflare Workers Logs is on (`observability` in `wrangler.jsonc`): it keeps one invocation log per request (method, URL with the hook ID, status, client IP) for 3 days, visible only in the Cloudflare account.
- **Encrypted at rest + auto-expiring:** Every KV routing entry (`whsec_...` + up to 6 APNs tokens) is encrypted with AES-256-GCM (`ENCRYPTION_KEY`) and automatically expires after 90 days of inactivity.
- **Proof-of-APNs-Token anti-abuse:** Before performing any KV write on registration, the Worker sends a silent `apns-expiration: 0` probe to Apple APNs. Forged or foreign-app tokens fail with `403` and perform zero KV writes.
- **Zero KV writes on normal email delivery:** Each incoming email uses 1 KV read and 0 KV writes. Per-hook and per-IP rate limits use Cloudflare's native `ratelimits` binding (0 KV writes). Dead tokens (`410 Unregistered`) are auto-pruned.
- **Emergency lock-down:** Setting `wrangler secret put PUSH_INVITE_CODE` immediately requires an `X-Stacks-Invite` header on new registrations.

## One-Time Setup & Deployment

1. **Create the Apple APNs Auth Key (`.p8`):**
   - Go to [developer.apple.com/account/resources/authkeys/add](https://developer.apple.com/account/resources/authkeys/add).
   - Name it `Stacks APNs`, check **Apple Push Notifications service (APNs)** (select Sandbox & Production), click **Continue → Register**, and download `AuthKey_<KEY_ID>.p8`. Note the 10-character **Key ID**.

2. **Create the Cloudflare KV Namespace:**
   ```sh
   cd Push
   wrangler kv namespace create PUSH_STORE
   ```
   Paste the returned `id` into `Push/wrangler.jsonc`.

3. **Set the 4 Worker Secrets:**
   ```sh
   wrangler secret put APNS_KEY_ID        # 10-char Apple Key ID
   wrangler secret put APNS_TEAM_ID       # 6ABA68FFVU
   wrangler secret put APNS_PRIVATE_KEY < /path/to/AuthKey_<KEY_ID>.p8
   openssl rand -base64 32 | wrangler secret put ENCRYPTION_KEY
   ```

4. **Deploy:**
   ```sh
   wrangler deploy
   ```

5. **Add Cloudflare WAF Edge Rate Limiting Rules (strongly recommended):**
   In the Cloudflare dashboard for `aarich.dev` → **Security → WAF → Rate limiting rules**:
   - **Rule 1 (`Stacks Push Registration`):** If Hostname equals `stacks-push.aarich.dev` AND URI Path starts with `/v1/hooks` → limit to **10 requests per 1 minute** per IP → **Block** (stops registration abuse at Cloudflare's edge with 0 Worker invocations).
   - **Rule 2 (`Stacks Push Webhook Flood`):** If Hostname equals `stacks-push.aarich.dev` AND URI Path starts with `/v1/hook/` → limit to **120 requests per 1 minute** per IP → **Block**.

## Local Tests

```sh
node Push/test.mjs
```
