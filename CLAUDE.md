# Stacks

A personal Mac + iPhone mail client for Resend Inboxes, laid out as a board of lanes. SwiftUI,
one target, macOS 27 / iOS 27. **Read `README.md` first**: it describes every feature and where
its code lives. This file covers what the README doesn't: how to work in the repo.

## Build

```sh
# Compile check, both platforms (no signing needed). Run both after any change.
xcodebuild -scheme Stacks -destination 'platform=macOS' -configuration Debug build CODE_SIGNING_ALLOWED=NO
xcodebuild -scheme Stacks -destination 'generic/platform=iOS Simulator' -configuration Debug build CODE_SIGNING_ALLOWED=NO

# Signed Mac build, as Xcode does it (catches entitlement and provisioning problems).
xcodebuild -scheme Stacks -destination 'platform=macOS' -configuration Debug -allowProvisioningUpdates build

# Opt-in build with the iCloud Mail archive enabled (off by default in `App/FeatureFlags.swift`).
xcodebuild -scheme Stacks -destination 'platform=macOS' -configuration Debug build CODE_SIGNING_ALLOWED=NO SWIFT_ACTIVE_COMPILATION_CONDITIONS='DEBUG ICLOUD_ARCHIVE'
```

There are no tests. The app can't be driven from the command line, so UI changes are verified by
the owner running it in Xcode; say plainly when something is compiled but not run.

## Conventions

- **New files need no project edits.** `Stacks/` is a file-system-synchronized group; a `.swift`
  file dropped in a folder is in the build. `Config/` and `Proxy/` are outside it on purpose.
- **Swift 6, default actor isolation is `MainActor`.** Models, API clients, and stores that are
  used off the main actor are marked `nonisolated` and `Sendable`. Follow the neighbours.
- **`AppModel` owns all state and actions** (`@Observable`, injected with `.environment`). Views
  call it; they don't talk to `ResendClient` or the stores directly. `ActionsModel` (reminders and
  calendar) is the one separate model.
- **Platform differences use `#if os(macOS)` / `#if os(iOS)`** inside shared files, not separate
  files. iPhone uses `CompactBoard`; Mac and iPad use `LaneColumn`s.
- **Comments say why, not what**, and user-facing strings are plain sentences. Keep both.
- **Sans-serif only** (the owner tried a serif and rejected it). Mail text is plain San
  Francisco; rounded (`design: .rounded`) is for what Stacks says about it: lane names, counts,
  chips. Board text goes through `Font.scaled(_:_:weight:design:)`.
- **The look is "Lane Light"** (the owner picked it from three mocked-up directions, Nov 2026,
  after trying and rejecting a flat, color-blocked one called Signal): everything takes its
  light from its lane's color, never the system accent. Unread mail carries a glowing dot
  (`GlowDot`), a lane's color pools at the top of its column (`LanePool`), and hover, selection
  and the open email are a rim and halo of the lane's color. Lanes scrolled out of view with
  unread mail show as beacons on that edge (`Board/LaneBeacons.swift`), which replaced the plain
  blue edge glow the owner found dull. The pieces are in `Support/LaneLight.swift` and
  `Support/Glow.swift`; use them rather than inventing new effects. The board, the
  beacons, the New tab and the folder lists have it (the two lists share `MailRow` and
  `LaneChips` in `Board/MailList.swift`); To-Dos, Notes, the palette and the reader still glow
  in the accent color.
- **The Mac's top bar is Stacks' own** (`Board/TopBar.swift`, "Floating Glass Stage"): the inbox's
  address on the left (cut to 15 characters, the owner's call), the five workspace tabs centred
  in a glass capsule with a sliding highlight, and on the right Archive, Spam and Trash as a
  strip of their own (the owner wanted them in plain sight, not behind a menu) and a ⌘K button.
  No action buttons (the owner had Sort Inbox, New Lane and Refresh taken out: they're
  menu-bar commands with shortcuts, and in ⌘K). They're ordinary toolbar items with
  `.sharedBackgroundVisibility(.hidden)`, so the system doesn't put its own backing behind them.
  iPhone and iPad keep the system toolbar and a menu for the tabs.
- **Motion answers an action** and stays soft (glows and blurs, springs rather than snaps; the
  owner asked for soft, then for less boring). Mail that's filed dissolves into light, crosses
  the board as a comet (`CometView`, launched in `BoardView.launchComets`), and unfolds and blooms
  where it lands while the lane's light flares; counts pop when they grow; a beacon ripples when
  its lane gets mail; the New tab's rows deal in. A card dragged by hand gets no comet
  (`BoardFlights.carried`). Continuous motion only runs while something is happening (sorting,
  a search out, a beacon's breathing halo), plus the empty Inbox's quiet breath. All of it must
  respect Reduce Motion.
- Optimistic updates: change local state, call Resend, roll back and set `errorMessage` on failure.

## Things that are easy to get wrong

- **Lanes are Resend labels**; Inbox is "no lane label". Labels starting with `stacks/` are
  reserved and hidden. Archive is Resend's `archive` folder, not a label.
- **Resend facts** (checked against the docs, Nov 2026): no thread merge or move-email API; search
  is `GET /inboxes/{id}/threads/search`, literal (every word must match), and its index can lag
  a minute; rate limit 10 req/s; requests need a `User-Agent`. API reference index:
  `https://resend.com/docs/llms.txt`.
- **The email web view is locked down** (JavaScript off, CSP injected, every navigation
  cancelled). Don't loosen it to make a feature easier; images are fetched by the app and inlined,
  and the app's own measuring script runs in a separate content world.
- **Merges and notes are Stacks-only** (`Annotations`). Any action on a thread must go through the
  `AppModel` methods so it applies to every member of a merged group.
- **Sorting memory**: only moves the user makes (`byUser: true`) are recorded as filing examples.
  Automatic moves must pass `byUser: false`.
- **Undo**: every user action in `AppModel` runs inside `history.perform` (or `history.add` for
  synchronous ones) and returns an `UndoStep` whose `reverse` undoes it and returns the redo step.
  The private pieces (`file`, `remove`/`putBack`, `markRead`, `setSpamStatus`) never record
  anything; the sorter, lane clean-up and undo/redo themselves call those, never the public
  actions, or they'd land in the history. A new user action needs its own step, or ⌘Z will skip it.
- **Analytics** (`MailStats`) is per thread, not running totals: the sorter records its latest call
  for each thread in `sort`, and arrivals are noted after each refresh. Keep it that way so
  re-sorting or undoing can't double count.
- **`async` runs on the caller's actor here** (approachable concurrency is on). A `nonisolated`
  async function called from a view or `AppModel` still runs on the main thread. Heavy work
  (parsing, image decoding, big string edits) must be marked `@concurrent`, as in
  `PrivateImageLoader` and `ArchiveImporter`; forgetting it froze scrolling while images loaded.
- **iPhone reader**: `ThreadPager` (in `BoardView.swift`) pages between a stack's emails and owns
  the floating action bar; `ThreadDetailView` scrolls as a whole there. Trash is the bar's tap,
  Archive its long-press. The pager ignores the keyboard on purpose.
- **Foundation Models / ClaudeForFoundationModels** are new APIs; copy the calling pattern in
  `TriageEngine` and `SearchPlanner` (dynamic schema with string properties) rather than guessing.

## State that isn't in this repo

Set these up on each machine; none of it is committed.

- **Resend API key** (Full access) and optional **Claude API key**: pasted into the app's Settings,
  stored in the Keychain.
- **Privacy proxy (optional)**: Settings → Privacy supports three modes (`PrivacyProxy.Mode`):
  `Off` (default; still downloads images in an ephemeral session, skips trackers, and strips
  tracking query params locally), `HTTP / SOCKS Proxy` (native `Network.ProxyConfiguration` with
  optional credentials in Keychain `.nativeProxyPassword`), or `Cloudflare Worker` (address + token
  in Keychain `.proxyToken`, guarded by a WAF rule in Cloudflare). Existing installs with a saved
  Worker URL automatically default to `.worker`.
- **iCloud Mail archive (feature-flagged)**: gated behind `FeatureFlags.icloudArchive`
  (`App/FeatureFlags.swift`), off by default so public builds omit the UI and search hooks. Enable
  locally with `ICLOUD_ARCHIVE` in `SWIFT_ACTIVE_COMPILATION_CONDITIONS`. When enabled, the address
  and app-specific password go in Settings → iCloud Mail Archive, and the imported archive stays per
  device.
- **Mail cache, sorting memory, merges, notes**: on each device (see `LocalStore`,
  `AnnotationStore`, `NoteFiles`). Nothing syncs between devices yet.

## Pending: first real runs

- **Privacy proxy** (`Proxy/worker.js`: images and link unwrapping). Deployed and in use since
  2026-11-18 at `stacks-proxy.aarich.dev`; no longer pending. Proxy requests must send the
  `Stacks/` User-Agent (`PrivacyProxy.userAgent`) or the WAF rule blocks them.
- **iCloud Mail archive** (`Archive/`). Entirely on-device: `IMAPClient` → `MIMEParser` →
  `ArchiveStore` (SQLite + FTS5 in Application Support). It deliberately does not use Cloudflare.
  First real import done on the Mac on 2026-11-18 (19,988 messages, 2.2 GB); no longer pending
  there, not yet run on the iPhone. iCloud quirk found then: list a folder with `UID FETCH`, not
  a combined `UID SEARCH` (iCloud answered that with no matches). To re-test the pieces without
  iCloud: `IMAPClient(host:port:tls: false)` talks plain TCP to a local stand-in server, and each
  file compiles standalone with `swiftc` alongside the model files it uses.

## iCloud sync, Push Relay & Releases

- **iCloud sync**: enabled via `Config/Stacks-iOS.entitlements`, `Config/Stacks-macOS-Debug.entitlements`,
  and `Config/Stacks-macOS-Release.entitlements` (iCloud KV store for lane settings, sorting memory,
  merges, note text; iCloud Drive container for `NoteFiles`; `keychain-access-groups` for iCloud Keychain
  syncing of API keys and sharing them with `StacksNotificationService`).
- **Zero-knowledge Push Relay** (`Push/worker.js`, deployed at `stacks-push.aarich.dev`): translates
  Resend `inbox.email.received` webhooks into opaque `mutable-content: 1` APNs pushes (`{ inbox_id,
  thread_id, email_id }`). `StacksNotificationService` fetches the email locally using the shared
  Keychain API key. Run `node Push/test.mjs` to test the Worker locally.
- **macOS Auto-Updates & Releases**: Sparkle 2 (`AppUpdater.swift`) checks
  `https://github.com/aaronarich/stacks/releases/latest/download/appcast.xml`. Run
  `./scripts/release.sh <version>` to archive, Developer ID export, package `.dmg`, notarize,
  staple, sign `appcast.xml`, and publish to GitHub Releases.

## Tooling notes

- `wrangler dev` exits with an IPC error in a non-interactive shell. Test the Worker by importing
  `Proxy/worker.js` in Node and calling `worker.fetch(new Request(...), { PROXY_TOKEN })`.
- To see how mail gets sorted, send test email to the inbox: Resend's send API from a verified
  domain, or the Customer.io CLI (`cio send email`, HTML body must have no line breaks).
