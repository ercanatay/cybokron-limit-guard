# Cybokron Limit Guard — Phase 1 spike results (2026-10-29, codex-cli 0.165.0-alpha.1.2)

Environment: Terminal.app, a fresh Codex TUI in a scratch directory, 5-hour limit reached
(`ordinaryUsageAllowed = false`), so every test turn ended immediately with
`usage_limit_exceeded` and consumed no model tokens. No reset credit was touched.

## S5 — delivery via app-server: **WORKS → primary (and only) Phase 1 delivery path**

- The Terminal TUI is a client of the shared app-server daemon
  (`codex app-server --listen unix://`, control socket `~/.codex/app-server-control/app-server-control.sock`).
- `codex app-server proxy` relays raw bytes between stdio and that socket. The socket speaks
  **WebSocket**: plain JSON lines fail with "Broken pipe". Sending an HTTP/1.1 upgrade request
  (`GET / HTTP/1.1`, `Upgrade: websocket`, `Sec-WebSocket-Key`, version 13) through the proxy's
  stdin returns `HTTP/1.1 101 Switching Protocols`; afterwards each JSON-RPC message is one
  masked text frame (client → server) / unmasked text frame (server → client). Same
  `initialize` / `initialized` handshake as the stdio server.
- `thread/loaded/list {}` → `{"data": [threadId…], "nextCursor": null}` — the threads currently
  loaded by TUI clients (here: the long-running session and the new scratch session).
- `thread/read {"threadId", "includeTurns": false}` → `thread.cwd`, `thread.status.type`
  (`idle` | `active` | `systemError` — the session stopped on the usage limit reported
  `systemError`), `name`, `preview`, `source`.
- `turn/start {"threadId", "input":[{"type":"text","text":…}], "clientUserMessageId": <uuid>}`
  → `{"turn": {"id", "status": "inProgress", …}}`, followed by notifications
  `thread/status/changed` (active → systemError on the limit). **The message appears in the
  Terminal TUI exactly like a typed message** (`› Reply with the single word PONG`) and the TUI
  then shows the limit message. No model/approval overrides were passed.
- **Delivery confirmation:** the rollout records the user message with
  `"client_id": "<our clientUserMessageId>"` — exact match. `SessionState.seenClientMessageIds`
  (Task 6) can confirm delivery.
- Side effect seen once: a `thread/started` notification for an extra internal thread
  (`ephemeral`, no preview) right after `turn/start`. It is not a TUI thread; scanners must keep
  filtering by `originator == codex-tui` and non-subagent.

## S1 — typing into Terminal: **does not submit → dropped for Phase 1**

- `do script "<text>" in tab 1 of window id <w>` inserts the text into the Codex composer but
  does **not** submit it (the newline is not treated as Enter; the text arrives as a paste).
- A Return key event via System Events did not submit either (no Accessibility grant for the
  sender). A keystroke path would need Accessibility, focus stealing and draft-safety logic.
- Decision: Phase 1 ships **without** keystroke typing. Delivery is app-server only. If the
  daemon is unreachable, the app does not type; it notifies ("Continue it by hand").

## S3 — Terminal scripting reads: **works** (only needed for display)

- `tty of tab` (`/dev/ttys009`), `busy`, `processes` (`login, -zsh, codex`), `custom title`
  (Codex sets it to the working folder name, with a spinner prefix while busy) and `contents`
  are all readable. Reading them needs Automation consent for Terminal.
- Not required for Phase 1: tty + cwd + thread come from `ps`/`lsof` and app-server. Tab titles
  are optional cosmetics.

## S2 — tab ↔ thread: **solved via cwd**

- Codex TUI processes: `ps -t <tty>` (comm `codex`, CodexCLI binary); their cwd via
  `lsof -a -p <pid> -d cwd`. Loaded threads and their `cwd` via `thread/loaded/list` +
  `thread/read`. Match on cwd; two TUIs in the same cwd remain ambiguous (D18 applies: notify,
  no auto-continue for those).

## S4 — app-server lifetime

- `codex app-server proxy` requires the shared daemon (it is started by Codex itself and was
  running for days). If `proxy` fails to connect, the app reports "Codex daemon not running" and
  stays read-only for delivery (reads still work via a private `codex app-server` stdio child).
- Reads (rateLimits/usage) keep using the private stdio `codex app-server` (Task 3 transport,
  proven); delivery uses a separate WebSocket-over-proxy transport.

## Limit-stop screen (Step 6)

Plain text, no picker: `■ Usage limit reached. You've reached your usage limit. Increase your
limits to continue using codex.` followed by the normal composer `› Ask Codex to do anything`.
With app-server delivery the screen content no longer matters for safety.

---

# Phase 3 spikes: Codex chats in the ChatGPT desktop app (2026-12-29)

Environment: ChatGPT.app 26.1215.41732, bundled `codex-cli 0.179.0-alpha.5.1`. Plan:
`docs/superpowers/plans/2026-12-29-desktop-codex-auto-continue.md`. The probe was a throwaway
script outside the repo that allowed only `initialize`, `thread/queue/list`, `thread/read`,
`thread/turns/list` and `thread/loaded/list`; for S7 also `thread/queue/add` and
`thread/queue/delete`, locked to one thread id and its scratch folder. Messages went only to that
throwaway chat.

| Spike | Result |
|---|---|
| S6 read-only queue access | **Passed** for stored threads and an open desktop chat. A closed desktop chat is checked with S8 |
| S7 queue add, chat open | **Passed, 5 of 5** (plus 2 later runs, and 1 on codex 0.180), without the wake link. On-screen appearance not confirmed yet |
| S8 queue add, chat not loaded, wake link | **Passed, 2 of 2**; needed the wake link both times, focus unchanged |
| S9 withdraw, ChatGPT closed, owner types | **S9a passed, 2 of 2.** (b) dropped, D39 rules it out. (c) not run |
| S11 compressed rollouts | **Mostly passed**; a compressed thread that ended on the limit was not available |

## S6 — read-only access to the thread queue

Targets: leftover `codex exec` threads in temporary folders, then the throwaway desktop chat.

- A private stdio `codex app-server` from the ChatGPT bundle answers `thread/queue/list` once
  `initialize` sends `capabilities.experimentalApi: true`. Without it the call fails with
  "requires experimentalApi capability", so an unsupported setup can be recognised.
- An existing thread returned an empty list in 1–2 ms. An unknown thread id returned an error.
- The calls did not load the thread: `thread/read` reported `notLoaded` and `thread/loaded/list`
  was empty. After 12 s (past the 10 s queue poll) our process held no `thread-writer-locks` file.
- The probed rollouts (size, mtime) and `threads` rows were unchanged. The queue stayed at 0 items,
  both ChatGPT processes kept their pids and the frontmost app did not change.
- Our process exited with status 0 when its stdin was closed.
- Noted: ChatGPT also runs a second app-server, a child of its bundled `Spot.app`. S7 must check
  that a queued item starts exactly one turn with both running.

- Open desktop chat, idle (12:41): the queue list was empty (1 ms) and the thread was not loaded in
  our process. ChatGPT's own app-server held the writer lock before and after; ours held none.
- A new chat created in Codex mode has `originator` `Codex Desktop`, `source` `vscode`,
  `thread_source` `user`. That value is current, not only legacy: scanners must accept both it and
  `codex_work_desktop`.

## S7 — queue a message into an open, idle desktop chat

`thread/queue/add {threadId, input, clientUserMessageId}` from a private app-server, 12:41–12:43.
The wake link was not used. Times are seconds after the add.

| # | Turn started | Turn ended | New turns | `client_id` matches |
|---|---|---|---|---|
| 1 | 3.0 | 5.1 | 1 | 1 |
| 2 | 6.4 | 10.1 | 1 | 1 |
| 3 | 9.6 | 11.0 | 1 | 1 |
| 4 | 9.0 | 10.1 | 1 | 1 |
| 5 | 4.3 | 10.0 | 1 | 1 |

- Every start was within 10 s, which fits the 10 s queue poll read from the source.
- Totals in the rollout: 6 turns (the owner's plus 5), 6 user messages with distinct ids, no errors.
  Each repetition was watched for 13 s after its turn; no second turn appeared although two ChatGPT
  app-servers were running.
- `model`, `effort`, `approval_policy`, `sandbox_policy` and `cwd` were identical in every turn.
- Our process never held the writer lock, and the queue was empty after each run. No other thread was
  updated.
- **Focus, mostly settled:** the frontmost app changed during repetitions 2 and 3, but the probe did not
  record which app it was. Two more runs at 13:00 logged it over time (turns started after 1.2 and
  2.1 s, one turn each, ids matched). ChatGPT did not come to the front when either turn started or
  ended. It did once, 8 s after the second turn had ended, while the owner was switching between
  other apps, so that is probably the owner, not proven.
- **Not settled:** whether the messages look normal on screen; only the owner can confirm that.

## S8 — chat not loaded: two attempts without the precondition (12:57 and 14:20)

The owner was asked to leave the chat and wait 2 minutes. That was not enough, so nothing was queued
for S8 and the wake link was not opened.

- ChatGPT's app-server still held the writer lock of the throwaway chat 17 minutes after its creation,
  and again after another 75 s.
- From the app bundle: ChatGPT unsubscribes from a chat that is not on screen only after **3 hours**
  (`ttlMs: 108e5`), or earlier for the oldest ones when more than 10 such chats are loaded. The
  server's 60 s unload delay starts only after that. The 2-minute wait in the plan was wrong.
- Consequence: a chat the owner left recently should still be loaded and take the S7 path. The wake
  link matters after 3 hours, which a 5-hour or weekly wait can exceed, and after a ChatGPT restart.
- For the spike, a chat is reliably unloaded only by quitting and reopening ChatGPT without opening
  it. Each run loads the chat again, so 5 runs would need 5 restarts; 2 are proposed, together with S9.

**Second attempt (14:20).** The owner quit and reopened ChatGPT. Again nothing was queued:

- The app exited at 14:20:27 and started at 14:20:37. Within 6 s it had loaded the throwaway chat again
  by itself: it restores the last screen, so the chat must not be on screen when ChatGPT quits.
- The queue was empty throughout, because no item had been added before the quit. The restart therefore
  says nothing about S9a.
- **ChatGPT updated itself during the restart** to 26.1218.102019 with `codex-cli 0.180.0-alpha.5.1`. S6
  and S7 were measured on 0.179.0-alpha.5.1 and need one repeat. In the 0.180 source the 10 s poll and
  the statuses that block dispatch are the same, the queue request handler is unchanged, and the app
  bundle still has the wake route and the 3-hour limit.
- To prepare the next try, `codex://threads/new?mode=codex` was opened with `activates = false`. The new
  chat screen appeared, but **ChatGPT came to the front after about 1 s**. This is the navigation link,
  not the wake link; still, `activates = false` alone does not protect the owner's focus, so S8 must
  check the wake link for the same effect.

## S9a and S8 — measured on 0.180.0-alpha.5.1 (14:46–14:49 and 17:11–17:13)

The probe waited for the owner to quit and reopen ChatGPT, with the new chat screen as its last screen.

**S9a, withdrawing while ChatGPT is closed**
- 14:46:33: item added (queue length 1), then `thread/queue/delete` returned `deleted: true` (length 0).
  ChatGPT was still closed.
- ChatGPT was reopened 31 s later. No turn had started 45 s after that, and the withdrawn message id
  never appeared in the rollout.
- Not measured: withdrawing while ChatGPT is open, where it can race with the pick-up.

**S8, repetition 1**
- No process held the chat's writer lock before the add, so the chat was not loaded.
- The item was not picked up within 20 s. The wake link was opened once with `activates = false`; the
  turn started 0.8 s later (21.0 s after the add) and ended at 24.0 s.
- One new turn, one matching `client_id`, and the same model, effort, approval policy, sandbox and folder.
- **Focus did not change.** Terminal was in front from 14:47:06 until after the turn, according to both
  the probe and the macOS log. Unlike the `threads/new` link, the wake link stayed in the background.
- The chat was loaded in ChatGPT afterwards, so the second repetition needed another restart.

**S9a and S8, repetition 2** (17:11, same version)
- S9a: queued (length 1), withdrawn with `deleted: true` while ChatGPT was closed. It was reopened after
  24 s; no turn had started 45 s later.
- S8: the chat was not loaded and the item was not picked up within 20 s. The turn started 0.8 s after
  the wake link (21.0 s after the add) and ended at 24.7 s: one new turn, one matching `client_id`,
  settings unchanged.
- Focus did not change: another app (not ChatGPT, this time not Terminal either) stayed in front from
  13 s before the add until after the turn.

**S7 repeated on 0.180** (14:49, chat loaded): turn started after 6.7 s, one turn, id matched, settings
unchanged, Terminal stayed in front.

Totals after both rounds: 11 turns and 11 user messages with distinct ids (1 from the owner, 10 from the
probe), two withdrawn items, no errors. No other thread was updated during the S9a and S8 runs.

## S11 — reading the last turn without the rollout file

- `thread/turns/list {threadId, limit: 1, sortDirection: "desc"}` returns the last turn with
  `status` and `error`. A usage-limit stop is `status: "failed"`,
  `error.codexErrorInfo: "usageLimitExceeded"` (camelCase, unlike the rollout).
- Compared with the last `task_complete` in the rollout of 176 threads: 59 usage-limit stops and 117
  normal ends, no disagreement.
- 9 of 9 threads that exist only as `.jsonl.zst` were readable. None had ended on the limit, so that
  exact combination is still unobserved. Reading did not decompress the file on disk.

## Decision gate: **A** (closed 2026-12-29)

S6, S7, S8 (2 of 2) and S9a (2 of 2) passed: queue the continue and, if it is not picked up within 20 s,
open the wake link once. S8 was planned with 5 repetitions and reduced to 2, because each one needs a
ChatGPT restart.

- Queue delivery (M2: T7–T9) may start, including the wake step.
- Still required before a release: S10 (a real usage limit).
- The chat was unloaded by restarting ChatGPT, not by its 3-hour limit. That case is expected to behave
  the same and was not measured.
- Not gating, still open: how the messages look on screen, S9c (the owner types while an item is
  queued) and withdrawing while ChatGPT is open. T9 covers the last two with fake-server tests.
- These are results for two alpha builds of an experimental API. Repeat S7 after ChatGPT updates.

**How the throwaway chat is made.** No existing desktop chat was recognisable as one. Creating one needs
either a prompt sent by the owner or `thread/start` + `turn/start`, which this spike may not use.
The `codex://threads/new` link accepts `path`, `prompt` and `mode` (`chat`, `work` or `codex`; read
from the app bundle); no option that sends the prompt was found.

**First attempt (2026-12-29, 12:31).** The owner sent the test prompt after a link without `mode`, and
it did not become a Codex chat. No `threads` row or rollout with the scratch folder existed three
minutes later, the app logs show no `turn/start` that day, and the new composer was bound to a
`local-chatgpt:` conversation. Nothing was queued. The retry with `mode=codex` at 12:39 created the
Codex chat used above.

Consequence for M1: `local-chatgpt:` conversations are not in Codex's thread index, so the app can
neither list nor continue them.
