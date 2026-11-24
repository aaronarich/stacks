# Stacks

A personal Mac + iPhone mail client for Resend Inboxes, laid out as a board of lanes.

## Running

1. Open `Stacks.xcodeproj` in Xcode 27.
2. Pick the **My Mac** or an iPhone destination and Run. Signing uses your Personal Team.
3. Paste a **Full access** Resend API key (sending-only keys can't read inboxes).

Requires macOS 27 / iOS 27 (Foundation Models' server-model API and Claude for Foundation Models).

## How it fits together

| Folder | What's there |
| --- | --- |
| `App/` | `AppModel` (all state and actions), app entry, refresh polling |
| `Resend/` | `ResendClient` (Inbox API over URLSession) and response models |
| `Storage/` | Keychain for API keys; lane descriptions/order; `LocalStore` (on-disk mail cache and triage memory) |
| `Board/` | Board columns (Mac/iPad), one-lane-at-a-time pager (iPhone), cards, lane beacons, the New tab, lane editor, ⌘K palette |
| `Triage/` | `TriageEngine` (on-device model, then Claude) and `TriageMemory` (what you've filed where) |
| `Annotations/` | Merged threads and notes: the model, on-device storage, attachment files |
| `Archive/` | Optional iCloud Mail archive (off by default, behind `ICLOUD_ARCHIVE`): IMAP reader, MIME parser, importer, local SQLite store, reader view |
| `Reader/` | Thread view (overlay drawer or its own window on the Mac), the locked-down `EmailWebView`, image loading, `PrivacyProxy` (native HTTP/HTTPS/SOCKS5 or optional Worker) |
| `Proxy/` | Optional Cloudflare Worker for IP-hiding image fetches and redirect unwrapping (not required, and not part of the app build) |

**Lanes are Resend labels.** Inbox has no label: a thread with no lane label is in Inbox. Moving a
card swaps its lane label (`PUT …/threads/{id}/labels`), so Mac and iPhone stay in sync through
Resend. Labels starting with `stacks/` are reserved for bookkeeping and never shown as lanes.
Deleting a lane deletes its label, and Resend drops it from every thread (they fall back to Inbox).

**The board's look.** Everything takes its light from its lane's color (`Support/LaneLight.swift`).
Unread mail has a glowing dot and a brighter card; the lane's color pools at the top of its column;
hovering, picking or opening a card rims it in that color. Filing mail (the sorter, a menu, ⌘K,
undo) sends it across the board as a point of light that blooms where it lands; a card you drag
just lands. Lanes with unread mail that are scrolled out of view show as beacons on that edge of the
window (`Board/LaneBeacons.swift`): the lane's name and count over a halo of its color, which ripples
when more arrives. Click one to scroll to its lane. On iPhone the lane chips carry the dot and count.

**The top bar** (Mac, `Board/TopBar.swift`). On the left, the open inbox: a monogram and its
email address, cut to about fifteen characters (the whole address is in the tooltip); with more
than one inbox it's a menu for switching. In the centre, the tabs you work in, in a floating glass
capsule: Board, New (with its count), Notes, To-Dos, Analytics. On the right, Archive, Spam and
Trash as a strip of their own, then a ⌘K button. The highlight slides to the tab you pick. There
are no action buttons: *Sort Inbox* (⇧⌘S, Inbox menu), *New Lane…* (⇧⌘N, File menu) and *Refresh*
(⌘R, View menu) are in the menu bar, and all three are in ⌘K. While the sorter runs, its progress
shows on the right. iPhone and iPad keep the system toolbar, with the tabs in a menu.

**New tab.** Next to Board; its title carries the count. Every unread email on the board in one
list, newest first, each with the lane it's in and, where the sorter put it there, who decided
(*Known sender*, *On-device AI*, *Claude*, or *Left for you* for mail it read and left in Inbox).
The chips above the list count new mail by lane; click one to see only that lane's mail, and
*Mark All as Read* clears what's showing (⌘Z brings it back). Mail you open stays in the list,
dimmed, until you leave the tab, and J/K step through the list (`Board/NewMailList.swift`). The
"who decided" note comes from `MailStats`, so it's only there for mail sorted on this device.

**Email rendering.** JavaScript off, non-persistent data store, an injected Content-Security-Policy
(no remote loads until you tap *Load*, no frames/forms), every navigation cancelled, links open in
your browser. Emails that declare dark-mode support render adaptively; others render on a light card.

**Caching.** The board (lanes and thread list) and each opened thread's messages are saved on
disk. Launch shows the saved board immediately, then refreshes from Resend. A thread's messages
are reused until the thread changes. Disconnecting deletes all of it.

**Sorting.** After every refresh, Inbox threads that haven't been looked at yet are sorted:

1. *Known sender.* If you've filed this sender by hand and your last few filings agree, it goes to
   that lane with no model. Failing that, if two or more of their threads on the board all sit in
   one lane, it joins them.
2. *On-device model*, shown the lane descriptions and your most relevant past filing.
3. *Claude*, only if the on-device model is unsure or unavailable and a key is set.

Only confident picks move. Moving a thread yourself is what teaches it; moving one back to Inbox
cancels that sender's rule. **Sort Inbox** (⇧⌘S) re-sorts everything in Inbox, including the backlog
that was there before auto-sort was first enabled. Turn auto-sort off in Settings.

**Reminders & Calendar** (`Actions/`). After each refresh, mail from the last 14 days is read for
one dated action: a bill due, an event, or a deadline. A date detector screens first so most mail
never reaches a model. The on-device model gets a calendar to look dates up in, and must quote
the words that give the date; Stacks checks the quote is really in the email (Claude gets a turn if
it isn't). Cards show a chip with a one-click **Remind Me** / **Add to Calendar**; the open email
has an action bar to edit, dismiss, or add a reminder by hand. Lanes can be set to add
automatically. Bills and deadlines go to a **Stacks** list in Reminders (bills alert two days early
and on the day); events go to your default calendar with write-only access. Each item links back
with `stacks://thread/<inboxID>/<threadID>`, which opens the email in its own window on the Mac.

**Images and optional privacy proxies.** No server or proxy is required. Images load automatically
(turn off in Settings → Privacy to load per email); Stacks downloads them itself in an ephemeral
session (no cookies, no cache, no referrer), skips likely tracking pixels, and strips common
tracking query parameters (`utm_*`, `fbclid`, `gclid`, etc.) from links you click locally.

To hide your IP address from senders too, Settings → Privacy supports two optional proxy modes:

- **HTTP / HTTPS / SOCKS5 proxy (native):** point Stacks at any proxy you already run (a VPN's
  local SOCKS5 endpoint, Tailscale exit node, Tor, Squid, etc.). Image downloads route natively
  through Apple's `Network.ProxyConfiguration` with failover disabled so traffic never leaks around
  an unreachable proxy.
- **Cloudflare Worker (`Proxy/worker.js`, optional):** self-host the Worker in `Proxy/` if you also
  want click-tracking redirect URLs unwrapped by the proxy alongside IP-hiding image fetches. A
  tracked click is still recorded by the sender (the link is unique to you); it just isn't tied to
  your IP or browser.

  Stacks expects three `GET` routes authenticated with `Authorization: Bearer <token>` and a
  `Stacks/` User-Agent header:
  - `GET /health` → `200` JSON `{"ok": true}` (used by Settings → Test)
  - `GET /image?url=<encoded-url>` → fetches a public `image/*` resource (≤ 5 MB) and returns its bytes
  - `GET /resolve?url=<encoded-url>` → unwraps known click-tracking redirects (without fetching the final destination) and returns `{"url": "...", "unwrapped": true|false}`

  To deploy from `Proxy/`, update the custom domain in `Proxy/wrangler.jsonc`, then run:

```sh
cd Proxy
wrangler deploy
openssl rand -hex 32 | tee /dev/tty | wrangler secret put PROXY_TOKEN   # prints the token; paste it into Settings
```

If you deploy the Worker on your own domain, add a Cloudflare WAF custom rule on that zone that
blocks requests without a `Stacks/` User-Agent and a 71-character bearer token header (`Bearer ` +
64 hex chars; the Worker verifies the token itself with constant-time hash comparison):

```
(http.host eq "your-proxy.example.com" and not (starts_with(http.user_agent, "Stacks/") and len(http.request.headers["authorization"][0]) eq 71))
```

<details>
<summary>Example Cloudflare Worker setup (<code>Proxy/wrangler.jsonc</code> and <code>Proxy/worker.js</code>)</summary>

`Proxy/wrangler.jsonc`:

```jsonc
{
  "name": "stacks-proxy",
  "main": "worker.js",
  "compatibility_date": "2026-11-01",
  // Keep workers.dev and preview URLs off so all traffic goes through your custom domain & WAF rule.
  "workers_dev": false,
  "preview_urls": false,
  "routes": [{ "pattern": "your-proxy.example.com", "custom_domain": true }],
  "observability": { "enabled": false }
}
```

`Proxy/worker.js`:

```js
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
    } catch {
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

// Follows redirects only while the link still looks like a tracker, never requesting the destination.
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
  const labels = host.split(".").slice(0, -2);
  if (labels.some((label) => TRACKER_LABELS.has(label) || /^(click|track|link|email)\d+$/.test(label))) return true;
  return TRACKER_PATHS.some((pattern) => pattern.test(url.pathname));
}

function parseTarget(raw) {
  let url;
  try { url = new URL(raw); } catch { return null; }
  if (url.protocol !== "http:" && url.protocol !== "https:") return null;
  const host = url.hostname.toLowerCase();
  if (!host.includes(".") || host.endsWith(".local") || host.endsWith(".internal") || host === "localhost") return null;
  if (/^[\d.]+$/.test(host) || host.includes(":") || host.startsWith("[")) return null;
  url.username = "";
  url.password = "";
  return url;
}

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
  let diff = 0;
  for (let i = 0; i < left.length; i++) diff |= left[i] ^ right[i];
  return diff === 0;
}

function text(message, status) {
  return new Response(message, { status, headers: { "Content-Type": "text/plain" } });
}

function json(value) {
  return new Response(JSON.stringify(value), { headers: { "Content-Type": "application/json" } });
}
```

</details>

**Selecting several cards.** ⌘-click picks cards without opening them; ⇧-click picks everything from
the last-clicked card (or the open email) to the one you click, within a lane. On iPhone and iPad,
right-click or long-press → *Select*. ⌘A picks every card in the lane you're working in, and the whole board if pressed again. While anything is picked, plain clicks keep picking, and a bar
at the bottom offers *Move to*, *Mark as Read/Unread*, *Archive*, *Mark as Spam*, *Move to Trash*, and
*Merge*. Right-clicking a picked card shows the same actions, dragging one drags them all into a
lane, and E, ! and Delete act on the picked cards. Esc clears the selection. Bulk actions are the
single-card actions run a few at a time (`AppModel` "Bulk actions"), so merged groups, rollback on
failure, and sorting memory work the same.

**Merged threads.** Resend has no merge, so it lives in Stacks (`Annotations`). Pick the cards (above),
then *Merge*. The group shows as one card and one conversation,
with every thread's emails in date order; moving, archiving, and read state apply to all of them.
Merging pulls the threads into the most recent one's lane. In Resend they stay separate threads.
*Unmerge* is in the card menu, the reader, and ⌘K.

**Suggested lane descriptions.** *Edit Lane → Suggest from This Lane's Mail* has Claude (the
on-device model if there's no key) read what you've filed in the lane, and how your other lanes are
described, and write a description that will get similar mail sorted there (`Triage/LaneDescriber`).
It fills in the field; nothing is kept until you save, and *Undo* brings your own text back.

**Lane clean-up.** A lane can clear itself out: *Edit Lane → Clean Up → Delete mail older than*
3 to 90 days, optionally only mail you never opened. After each refresh, mail past the limit moves
to Trash (Resend keeps it 30 days). Age counts from the newest email in the thread; mail with a note
is never cleared. The rule is kept in `LaneSettings.expiry`; the work is `AppModel.expireOldMail`.

**Notes and To-Dos tabs.** After New in the toolbar. *Notes* (`Board/NotesList.swift`) lists every
note in the inbox, newest first; click one to open its email. *To-Dos* (`Board/TodoBoard.swift`) lays
out mail with something to do as four stacks: *Suggested* (found, not added), *To-Dos* (in Reminders,
open), *Events* (in Calendar, still ahead) and *Completed*. Reminders decide what's done: tick one off
in the Reminders app and it moves to Completed here; tick it here and it's completed there
(`ActionsModel.syncReminders`, which runs on refresh, when the tab opens, and when Reminders reports
a change). A reminder deleted in Reminders drops out of the tab. Calendar access is add-only, so an
event counts as completed once its date has passed.

**Undo (⌘Z) and Redo (⇧⌘Z).** Edit → Undo takes back your last action, and the menu names it
("Undo Archive"): moving cards (one, a selection, or a drag), Mark as Read/Unread, Archive, Trash,
Spam and Not Spam, Move to Inbox, Merge and Unmerge, adding or deleting a note, moving a lane left
or right, saving a lane's edits (including mail its new clean-up rule cleared), and a whole
*Sort Inbox* run. Undoing a filing also takes it out of the sorting memory, and undoing Mark as
Spam forgets the sender. While a text field has focus, ⌘Z undoes your typing instead. What's not
undoable: what the sorter and lane clean-up do by themselves, marking an email read by opening
it, creating or deleting a lane, unsubscribing, and reminders and calendar events. The history is
per inbox and lasts until you quit (`App/UndoHistory.swift`; each action in `AppModel` hands it
the step that reverses it). A deleted note's files wait in `StacksUserData/files-deleted` until
the next launch, so undoing the delete can bring them back.

**Analytics tab.** Next to To-Dos. How much new mail came in, how much the sorter moved into lanes or
Spam, how much it left for you, and who made each call: *Known sender* (no model: the sender's
mail already has a home), the *On-device AI*, or *Claude*. The chart shows each day (each week past
two months): bars for mail sorted, split by who sorted it, and a line for new mail. Hover or drag
over it for the numbers. Counting starts the first time a device opens the inbox, so there's no
history before that, and each device counts on its own (`Triage/MailStats.swift`, saved in
Application Support). New mail counts conversations, not each reply. Mail you file yourself isn't
counted as sorted. Undoing a *Sort Inbox* takes its moves back out of the counts.

**Notes.** Private notes on a thread, with file attachments (up to 50 MB each), from the note
button in the reader or ⌘K → *Add Note*. Note text and merges are saved on the device and mirrored
through iCloud key-value storage; attachment files go in the app's iCloud Drive container when
there is one, otherwise they stay on the device (`NoteFiles`). Both need the iCloud entitlements
described below. Disconnecting Resend does not delete notes.

**iCloud Mail archive (opt-in feature flag).** Off by default in public builds (`App/FeatureFlags.swift`).
To enable it, add `ICLOUD_ARCHIVE` to *Active Compilation Conditions* (`SWIFT_ACTIVE_COMPILATION_CONDITIONS`)
in Xcode or pass `SWIFT_ACTIVE_COMPILATION_CONDITIONS='DEBUG ICLOUD_ARCHIVE'` to `xcodebuild`. When
enabled, *Settings → iCloud Mail Archive* copies old iCloud mail onto the device over read-only IMAP
(`EXAMINE` and `BODY.PEEK`, skipping Junk, Trash and Drafts), parses each message (`MIMEParser`),
and stores it in a local SQLite database with a full-text index (`ArchiveStore`, in Application
Support) so ⌘K searches it alongside live mail. The archive is read-only and stays on the device
that imported it; imports resume per folder and skip messages already stored.

**Archive, Spam, Trash.** The top bar switches between the board and a list of each folder
(`Board/FolderList.swift`) in the same light as the New tab: each email carries its lane's color,
and chips above the list narrow it to one lane. There's a filter by sender or subject and a way
back to the board on every row. ⌘K searches Spam as well as Inbox and Archive. *Mark as Spam* (**!**, the card menu, ⌘K)
moves a thread to Resend's spam folder and remembers the sender, whose later mail goes straight to
Spam; *Not Spam* brings it back and marks the sender as trusted for good. With "Catch spam while
sorting" on (Settings), the sorter can also answer "spam": only a high-confidence verdict moves
mail (confirmed by Claude when a key is set); anything less stays in Inbox with a "Spam?" mark.

**Search (⌘K).** Three layers, each adding to the list: board threads matched instantly by subject
and sender; Resend's full-text search over Inbox and Archive (every word typed must be in the
email); and AI search, where a model (`SearchPlanner`) turns a description into a few keyword
searches plus an optional sender and dates. AI search runs when chosen, or by itself when the
words as typed match nothing. Archived results show their lane and an "Archived" chip, with
*Move to Inbox* on the row, in the reader, and in the thread menu.

**Shortcuts.** ⌘K command palette (search mail, move/archive the open thread, switch inbox…),
⇧⌘O open the current email in its own window (Mac), ⇧⌘S Sort Inbox, ⇧⌘N New Lane, ⌘R refresh. Gmail-style
single keys act on the open email: **E** archives, **Delete** moves it to Resend's trash (deleted for
good after 30 days); either one then opens the next email in the lane, **J/→/↓** and **K/←/↑** open the next and previous email in the same lane. On
iPhone, swipe left or right on an open email to do the same. The keys are ignored while a text
field has focus (`Board/MailShortcuts.swift`).

**iCloud.** Lane descriptions, lane order, the filing memory, merges, and notes sync between your devices through
iCloud key-value storage (`CloudStore`). **Not switched on yet:** it needs a paid developer team. Once the
project's team is a paid one, set the target's *Code Signing Entitlements* build setting to
`Config/Stacks.entitlements` (or add the iCloud → Key-value storage capability in Xcode). Until then
each device keeps its own copy. Both devices must use the same iCloud account. Lane settings: the most recently edited copy wins. Filing memory: the two are combined.

## Known gaps / next steps

- **Inline (`cid:`) images** aren't resolved yet; Resend's attachment API for inbox emails needs testing.
- **Background refresh on iPhone** (BGAppRefreshTask) isn't wired up; the app refreshes on open and
  on the chosen interval while running.
- Loads the 300 most recent Inbox-folder threads.
