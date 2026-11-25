<p align="center">
  <img alt="Stacks" src="docs/stacks-header-dark.png" width="320">
</p>

<p align="center">
  A native macOS and iOS mail client for <a href="https://resend.com">Resend Inboxes</a>, organized as a board of self-sorting lanes instead of an endless chronological list.
</p>

<p align="center">
  <img alt="Stacks macOS app showing color-coded mail lanes and the floating email reader" src="docs/stacks-demo.png" width="960">
</p>

## Why Stacks

Most email clients dump bills, receipts, newsletters, shipping updates, and personal conversations into one flat feed — leaving you to manually triage the same senders every day, dig for due dates, and dodge tracking pixels.

Stacks treats your inbox like a physical post office sorting rack: incoming mail automatically lands in color-coded lanes you define, time-sensitive bills and events surface in a dedicated **To-Dos** board synced with Apple Reminders and Calendar, and every message opens in a fast, privacy-hardened reader.

## Core Features

- **Lanes & Unified Inbox** — Organize mail into custom color-coded lanes (synced via Resend labels across Mac and iPhone), view a single mailbox or combine everything in **All Inboxes**, and auto-expire clutter with per-lane cleanup rules.
- **Smart Auto-Sorting** — New mail is sorted automatically using your filing history first, then Apple's on-device Foundation Models, with optional Claude fallback when a message is ambiguous. Moving a card by hand teaches the sorter.
- **To-Dos, Reminders & Calendar Sync** — Automatically detects bills, deadlines, and events in recent mail. Add them in one click to Apple Reminders or Calendar with deep links back to the email, with full two-way completion sync and 30-day Completed cleanup.
- **Full Compose, Drafts & Apple Contacts** — Compose, reply, reply all, and forward with inline reply cards on Mac, full-screen compose on iPhone, Resend Drafts auto-save, attachments, and native Apple Contacts recipient autocomplete.
- **Privacy-First Reader** — Renders HTML with JavaScript disabled, strict Content-Security-Policy, automatic tracking-pixel filtering, local URL tracking-parameter stripping, 48-hour on-disk image caching, Quick Look attachment previews, and optional native HTTP/HTTPS/SOCKS5 or **Cloudflare Access**–protected Worker privacy proxies (easy to provision with an AI agent and Cloudflare's `cf` / `wrangler` CLIs).
- **Private Notes & Thread Merging** — Attach private notes (with auto-linked URLs and files) to any email, and merge related threads into a single conversation.
- **Fast Search & Keyboard-First Workflow** — `⌘K` command palette with instant local filtering, Resend full-text search, and AI-assisted search; Gmail-style shortcuts (`E`, `Delete`, `J`/`K`, `R`, `F`, `⌘Z` undo) on Mac and smooth edge-to-edge gestures on iPhone.
- **New & Analytics Views** — Scan every unread message across lanes in **New**, and see how much mail was sorted automatically (and by which layer) in **Analytics**.

## Getting Started

**Requirements:** macOS 27 / iOS 27 and Xcode 27.

1. Open `Stacks.xcodeproj` in Xcode.
2. Select **My Mac** or your iPhone and press **Run**.
3. Sign in with a **Full access** Resend API key in the onboarding prompt.

*(Optional: add an Anthropic API key in Settings for Claude sorting fallback, or under **Settings → Privacy** configure an HTTP/HTTPS/SOCKS5 proxy or sign in to a Cloudflare Access–protected Worker proxy — which can be set up end-to-end with an agent and Cloudflare's CLI.)*
