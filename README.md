# Cybokron Limit Guard

A free, open-source macOS menu bar app that watches your Codex usage limits, continues
interrupted Codex sessions (in the CLI and in the ChatGPT desktop app) once the limit resets, and —
only if you allow it — uses a reset credit before the weekly limit runs out.

> Status: in development. Codex CLI and ChatGPT Desktop (Codex tab) are supported; English and
> Turkish.

## Screenshots

<p align="center">
  <img src="docs/screenshots/popover-light.png" alt="The menu bar popover in light mode: 5-hour and weekly limits, the next continue counting down, two reset credits and two Codex sessions" width="380">
  &nbsp;
  <img src="docs/screenshots/popover-dark.png" alt="The same popover in dark mode" width="380">
</p>

<table>
  <tr>
    <td width="50%"><img src="docs/screenshots/settings-resets-light.png" alt="Settings, Resets: automatic reset spending and expiry reminders"></td>
    <td width="50%"><img src="docs/screenshots/activity-light.png" alt="The Activity window: limit, continue and reset credit events"></td>
  </tr>
  <tr>
    <td align="center">Settings → Resets</td>
    <td align="center">Activity</td>
  </tr>
  <tr>
    <td width="50%"><img src="docs/screenshots/chart-light.png" alt="The Usage Chart: daily tokens for 30 days and the 5-hour and weekly limit history"></td>
    <td width="50%"><img src="docs/screenshots/about-light.png" alt="The About window"></td>
  </tr>
  <tr>
    <td align="center">Usage chart</td>
    <td align="center">About</td>
  </tr>
</table>

The data in the screenshots is made up. All screenshots, in light and dark mode, are in
[docs/screenshots](docs/screenshots/README.md).

## Features

- **Usage at a glance**: the 5-hour and weekly limits as bars with their reset times, in the popover
  and (optionally) as a percentage next to the menu bar icon. The icon is a gauge; the figure shown
  is the more critical of the two windows, orange from 80 % and red from 95 % or when the limit is
  reached.
- **Reset credits panel**: every unused usage-limit reset credit with its expiry date and a
  **Use Reset** button. A manual reset always asks first and is never done twice by accident.
  Credits that expire within 24 hours are sorted first and can trigger a reminder.
- **Auto-continue**: when a Codex turn was cut off by the usage limit, Limit Guard waits until
  usage is allowed again and sends a short "continue" message to that very conversation — in the
  conversation's language (`continue`, `devam et`; editable). A countdown (default 10 s) lets you
  cancel, and a task that finished normally is never continued.
- **ChatGPT Desktop (Codex tab)**: lists the Codex chats of the ChatGPT app so you can tick the
  ones to guard (none is guarded by default). When a guarded chat was cut off by the limit, Limit
  Guard waits for the reset *and* for Codex to say usage is allowed, then adds `continue` /
  `devam et` to ChatGPT's own message queue for that chat.
  - This uses an **experimental** Codex queue API that may change with any ChatGPT or Codex update.
    If this ChatGPT version doesn't support it, Limit Guard only notifies you.
  - A message not picked up within 20 seconds gets a background wake link for that chat; after 120
    seconds it is withdrawn.
  - Guarded chats that share a project folder (including nested folders) with another busy session
    wait their turn.
  - If ChatGPT is closed, Limit Guard does not open it; it tells you and waits.
  - **Settings → Continue → ChatGPT Desktop → Codex tab chats → Continue mode**:
    `Continue automatically` (default), `Only notify me` or `Off`. A chat's menu has **Open chat**.
    Normal ChatGPT chats aren't supported.
- **Loop guard**: at most 3 continues in a row (editable), a minimum gap between them, and a
  runaway brake that stops after three auto-continued turns that each ended within a minute.
- **Reset credit auto-use (off by default)**: when enabled, spends one reset credit when the weekly
  limit is almost used up (default 97 % used) so a long task is not interrupted — at most one
  automatic use per account every 7 days, only while Codex is in use, and never when the weekly
  window resets by itself within 12 hours.
- **Forecast**: from recent samples, "at this pace the weekly limit runs out around Fri 14:00".
- **Usage chart**: daily token use for the last 7, 30 or 90 days and the history of both limit
  windows.
- **"Limit is back"** notification, expiry reminders, a keep-awake option while a continue is
  pending, an Activity log, Pause/Resume for everything automatic, launch at login.
- **Diagnostics**: Settings → General → Run Diagnostics checks Codex, sign-in, the app-server, the
  protocol, notifications and your approval policy, and copies a report without secrets.
- Automatic updates from GitHub Releases (checksum-verified), an **Other Versions…** window to go
  back to an earlier release, and a changelog.

Everything Limit Guard knows about your account comes from Codex's own local app-server. A CLI
continue is delivered through that app-server; a ChatGPT desktop continue is added to the chat's
queue by the `codex app-server` bundled with ChatGPT. No screen reading, no typing into Terminal or
ChatGPT, no Automation or Accessibility permission.

## Important notice

Shown on first run; nothing automatic happens until you accept it.

> **Before you use Cybokron Limit Guard**
> This is an independent, open-source tool. It is not made, endorsed or supported by OpenAI or
> any other AI platform. It acts on your behalf: it can send messages into your Codex sessions
> and, only if you allow it, redeem your usage-limit reset credits. Automated use, or a fault in
> this tool, may conflict with the usage policies of your AI platform account, which may then
> apply restrictions, limits or suspensions to your account. You use this tool at your own
> risk; the software is provided "as is", without warranty of any kind (MIT License). Review
> your platform's terms before enabling automatic actions.

## Privacy

Everything stays on your Mac. The app reads Codex's local session files only to detect stops and
the conversation language; it never copies conversation text into its own files (the activity log
stores only the continue text it sent), never reads `auth.json`, never writes into `~/.codex`
itself, and sends nothing anywhere except Codex's own app-server and GitHub (update check and
changelog). ChatGPT chat names are only shown on screen. No analytics. See
[SECURITY.md](SECURITY.md).

## Download

Get the latest universal disk image (`Cybokron-Limit-Guard-<version>-universal.dmg`) from the
[releases page](https://github.com/ercanatay/cybokron-limit-guard/releases), open it and drag the
app to Applications. Releases are Developer ID signed and notarized.

## Requirements

- macOS 14 Sonoma or later (Apple silicon or Intel)
- [Codex CLI](https://github.com/openai/codex) signed in with ChatGPT (`codex login`)
- For ChatGPT Desktop auto-continue only: the ChatGPT app installed as `/Applications/ChatGPT.app`,
  with a version that supports the experimental queue API. CLI-only users are not affected.
- To build: Xcode 16 or later, or just the Command Line Tools

## Building

The Xcode project is generated with [XcodeGen](https://github.com/yonaskolb/XcodeGen) from
`project.yml`; the generated `CybokronLimitGuard.xcodeproj` is committed, so XcodeGen is only
needed after changing `project.yml` or adding/removing files.

```sh
git clone https://github.com/ercanatay/cybokron-limit-guard.git
cd cybokron-limit-guard

scripts/test.sh                              # unit tests (SwiftPM)
scripts/build-app.sh debug                   # build/debug/Cybokron Limit Guard.app
UNIVERSAL=1 scripts/build-app.sh release     # universal release build
```

Tests never call the real reset-credit endpoint; every spend path runs against a fake app-server.

## Roadmap

- **Phase 1 (v0.1.0)**: Codex CLI, delivery through the Codex app-server, English + Turkish.
- **Phase 2**: more terminals and editors (iTerm2, Ghostty, VS Code, Cursor), and a keystroke
  fallback when the app-server is not reachable.
- **Phase 3** (done): Codex chats in the ChatGPT desktop app.
- **Phase 4**: other agents (Claude Code, OpenCode).
- **Phase 5**: several accounts at once.

The full design is in [docs/design/limit-guard-spec.md](docs/design/limit-guard-spec.md).

## Project layout

| Path | Contents |
| --- | --- |
| `Sources/LimitGuardCore` | Logic with no UI: app-server client, limit and credit models, session scanning, policies, persistence, diagnostics, updates |
| `Sources/CybokronLimitGuard` | App: AppKit lifecycle, menu bar item, popover, SwiftUI windows, notifications |
| `Tests/LimitGuardCoreTests` | swift-testing unit tests for the core |
| `Resources` | `Info.plist`, asset catalog, string tables (`en.lproj`, `tr.lproj`) |
| `scripts` | Build, test, DMG, notarization and icon scripts |

The app icon is drawn by `scripts/generate-app-icon.swift` from plain shapes.

## Made by

Made by [Ercan ATAY](https://ercanatay.com) / [Cybokron](https://cybokron.com). See also
[Cybokron Dock Groups](https://github.com/ercanatay/cybokron-dock-groups). Questions and ideas:
[Discussions](https://github.com/ercanatay/cybokron-limit-guard/discussions); bugs:
[Issues](https://github.com/ercanatay/cybokron-limit-guard/issues).

## License

MIT — see [LICENSE](LICENSE).
