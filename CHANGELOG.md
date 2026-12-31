# Changelog

All notable changes to Cybokron Limit Guard are documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/),
and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [Unreleased]

## [0.2.2] - 2026-12-31

### Fixed

- The loop guard and the runaway brake no longer start over while a continued turn is still running, or
  because it wrote more than 512 KB of output. This affected Terminal sessions and ChatGPT desktop chats.

## [0.2.1] - 2026-12-31

### Changed

- ChatGPT desktop chats that share a project folder (including nested folders) with another busy session
  wait for it. Until now only the very same folder counted. A session in a wide folder, such as your home
  folder, holds back every chat inside it; chats without a project share a folder with nobody.

### Fixed

- **Cancel** while **Continue now** is still reading the limits now really stops it, in Terminal and in
  ChatGPT desktop chats. It was logged as cancelled, but the message went out.
- **Cancel** on an old countdown notification no longer ends a later stop of the same session.
- Every **Cancel** leaves exactly one entry in the activity log, also when ChatGPT had already taken the
  message or adding it had failed.

## [0.2.0] - 2026-12-30

ChatGPT Desktop support is **experimental**: it relies on a Codex queue API that can change with
any ChatGPT or Codex update.

### Added

- Codex chats of the ChatGPT desktop app: list and tick the chats to guard (popover and **All
  chats…**), with **Open chat** in the chat menu.
- Auto-continue for guarded desktop chats through Codex's experimental thread queue: the message is
  added only after Codex says usage is allowed, ChatGPT is woken with a background link if it does
  not pick it up in 20 s, and it is withdrawn after 120 s.
- Chats that share a project folder with another busy session continue one at a time; the loop guard
  applies to desktop chats too.
- **Settings → Continue → ChatGPT Desktop → Codex tab chats → Continue mode**: Continue automatically,
  Only notify me or Off, and an optional "guard new chats automatically" (off). A closed ChatGPT is
  never launched.
- ChatGPT desktop rows in Diagnostics. English and Turkish strings.

### Changed

- **Settings → Continue** now labels which rules apply to Codex CLI in Terminal and which to ChatGPT
  Desktop Codex tab chats; normal ChatGPT chats are not supported.
- ChatGPT desktop continue is automatic by default, but no chat is guarded until you tick it.
- **Cancel** on a countdown notification or in the menu now applies to that session only and ends
  its current stop whatever it is waiting for (Terminal sessions included).
- Automatic reset spending does not count ChatGPT desktop activity as Codex being in use.

### Known limitations

- The queue API is experimental; if ChatGPT does not support it, you are only notified. End-to-end
  auto-continue after a real usage-limit stop has not yet been observed live; live queue checks (open
  chat, non-loaded chat with wake, withdrawal) and the automated tests passed.
- A chat whose message was withdrawn by quitting, updating or restarting does not continue by
  itself; continue it by hand.
- Before going back to v0.1.1, quit the app normally; otherwise a queued message is no longer
  watched.

## [0.1.1] - 2026-10-30

### Security

- Updates are held to the signing team recorded in the app at release time, so the team check no
  longer depends on reading the running app's signature.
- A downloaded update whose Developer ID requirement can't be evaluated is now refused instead of
  being accepted on the strength of its signature description.

## [0.1.0] - 2026-10-29

First release (Phase 1: Codex CLI).

### Added

- Menu bar item with a gauge icon and an optional percentage of the more critical limit window.
- Popover with the 5-hour and weekly limits, reset times, a next-action row with Cancel, and the
  reset credits panel (expiry dates, **Use Reset** with confirmation).
- Auto-continue: after a usage-limit stop, wait until usage is allowed again and send a "continue"
  message to that conversation through the Codex app-server, in the conversation's language, with a
  cancellable countdown and delivery confirmation. Subagent threads are not continued directly.
- Loop guard (max continues, minimum gap) and a runaway brake.
- Optional auto-use of one reset credit when the weekly limit is almost used up (off by default;
  at most one per account every 7 days; ledger with idempotency key written before the call).
- Burn-rate forecast, usage chart (daily tokens and limit history), "Limit is back" and expiry
  notifications, keep-awake while waiting, Activity log, Pause/Resume, launch at login.
- First-run legal notice, Diagnostics, About, Settings, automatic updates with Other Versions…
  and a changelog window.
- English and Turkish interface.
- Project documentation: README, SECURITY, CONTRIBUTING, AGENTS.
- Project scaffold: SwiftPM and XcodeGen builds, string tables and CI.

[0.2.2]: https://github.com/ercanatay/cybokron-limit-guard/compare/v0.2.1...v0.2.2
[0.2.1]: https://github.com/ercanatay/cybokron-limit-guard/compare/v0.2.0...v0.2.1
[0.2.0]: https://github.com/ercanatay/cybokron-limit-guard/compare/v0.1.1...v0.2.0
[0.1.1]: https://github.com/ercanatay/cybokron-limit-guard/compare/v0.1.0...v0.1.1
[0.1.0]: https://github.com/ercanatay/cybokron-limit-guard/releases/tag/v0.1.0
