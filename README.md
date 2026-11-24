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
| `Archive/` | iCloud Mail archive: IMAP reader, MIME parser, importer, local SQLite store, reader view |
| `Reader/` | Thread view (inspector or its own window on the Mac), the locked-down `EmailWebView`, image loading, `PrivacyProxy` client |
| `Proxy/` | The Cloudflare Worker behind the privacy proxy (not part of the app build) |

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

**Images and the privacy proxy.** Images load automatically (Settings → Privacy to turn off).
Stacks downloads them itself and inlines them, so the email never touches the network, and likely
tracking pixels are skipped. `Proxy/worker.js` is an optional Cloudflare Worker: with its address
and token in Settings, images are fetched by the Worker and clicked links that look like tracking
redirects are unwrapped by it, so senders see Cloudflare's network, not your IP address. A tracked
click is still recorded by the sender (the link is unique to you); it just isn't tied to your IP
or browser. Deploy from `Proxy/`:

```sh
wrangler deploy
openssl rand -hex 32 | tee /dev/tty | wrangler secret put PROXY_TOKEN   # prints the token; paste it into Settings
```

It's served only from the custom domain in `Proxy/wrangler.jsonc` (`workers.dev` is off), behind a
WAF custom rule on that zone that blocks any request to the hostname that doesn't have a `Stacks/`
User-Agent and a bearer token of the right length; the Worker then checks the token itself. The rule
is not in this repo: it lives in the zone's custom firewall ruleset. To use your own domain, change
the route and create the same rule for your hostname:

```
(http.host eq "stacks-proxy.aarich.dev" and not (starts_with(http.user_agent, "Stacks/") and len(http.request.headers["authorization"][0]) eq 71))
```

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

**iCloud Mail archive.** Old iCloud mail, copied onto the device so Stacks can search it
(`Archive/`). *Settings → iCloud Mail Archive* takes an iCloud address and an app-specific
password; **Import Mail** then reads every folder over IMAP (read-only: `EXAMINE` and `BODY.PEEK`,
skipping Junk, Trash and Drafts), parses each message (`MIMEParser`), and stores it in a local
SQLite database with a full-text index, attachments as files beside it (`ArchiveStore`, in
Application Support). ⌘K searches the archive alongside live mail; results carry an "iCloud" chip
and open in the normal reader. The archive is read-only (no lanes, sorting, or read state) and
stays on the device that imported it. Imports resume per folder and skip messages already stored,
so stopping and re-running is safe.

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
