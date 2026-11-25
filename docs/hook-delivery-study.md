# Hook delivery to a single-threaded Emacs

Decided 2026-11-25: D1–D6 as recommended.

## Summary

Every hook event today makes a blocking `emacsclient --eval` round trip into the Emacs main thread. When that thread stalls, on garbage collection, on swap-in, or on synchronous herdr requests made by Limen's own subscribers, the hook's 3 s watchdog kills the client, the prompt loses its context, and Emacs later writes the reply into a dead socket. The `Process server <N> not running: connection broken by remote peer` lines in `*Messages*` and the closed clients left in `server-clients` are that late reply.

The proposed design takes Emacs off the agent's path and the agent off Emacs's path. Hooks append each event to a per-session log and read a per-session answer that Emacs published ahead of time; Emacs drains the logs at its own pace and republishes when its state changes. Subscribers stop making synchronous calls to herdr and memex, which is where most of the observed freezing comes from. No new process is added.

## Question

How should hook events from Claude Code, Codex, Pi and Oh My Pi reach Emacs, a single-threaded target that stalls, so that agents never wait on it, injected context stays fresh, and notifications are neither lost nor reordered?

| # | Goal | Metric |
|---|---|---|
| G1 | The agent never waits on a stalled Emacs | p99 hook wall time; hook timeout rate |
| G2 | The Emacs main thread carries minimal hook load | main-thread work per event; leaked `server-clients` |
| G3 | Injected context is fresh | age of the context when the prompt is submitted |
| G4 | Notifications are never lost or reordered | delivery rate; order violations per session |
| G5 | One transport for all harnesses | transport paths |
| G6 | Fewest moving parts | components and rules |

## Where Limen stands

- `bin/limen hook` is the one entry point every harness reaches, through Claude Code and Codex settings and through the Pi extension. It kills `emacsclient` after `LIMEN_HOOK_TIMEOUT` (3 s) and exits 0 with no output on any failure.
- The request has already reached Emacs when the watchdog fires. In Emacs 31's `server.el`, a client killed while its request waits in `server--process-filter-pending` is never removed from `server-clients`: `server-return-error` runs under `ignore-errors` and never deletes the process. On 2026-11-25, 54 of 56 entries were such dead clients. Each failure burst also sits 2 s on the main thread (`server--message-sit-for`).
- Every event runs all seven subscriber functions inside the server filter. Only three answers go back to the harness: the context block and skill text on `SessionStart`/`UserPromptSubmit`, herd's held notices, and the `StatusLine` receipt. Everything else is a side effect inside Emacs.
- A stall captured on 2026-11-25 showed the main thread four herdr requests deep, each allowed 5 s: `limen-herd--drain` pinged every herdr server through `herdr-sessions`; while it waited, a filter or sentinel let timers run `limen-usage--report` and `limen-model--report-transcript`, each making its own synchronous `pane.report_metadata` request. Auto-name makes two synchronous `call-process memex` calls on `Stop`.
- Garbage collection: 2184 collections in 2 d 7 h, mean 158 ms, with `gcmh` at 64 MB; 240 MB of Emacs's memory swapped out and system swap at 6.5 of 7 GB. A collection marks the whole heap, so swapped pages turn one collection into thousands of page faults. Emacs 31 ships without the incremental collector.

## Prior art

- Claude Code's IDE integration and claude-code.nvim (issue #27) attach editor state the editor pushed earlier; nothing round-trips at submit. The VS Code and JetBrains integration runs an MCP server inside the editor, found through a lockfile.
- claude-code.el makes the same blocking `emacsclient --eval` per hook that Limen does; no Emacs package found handles a stalled host.
- lsp-bridge and emacs-lsp-booster keep work out of the Emacs main thread to avoid stalls "due to delays or large data triggering garbage collection"; jsonrpc.el drops late replies by request id.
- i3 queues output per IPC client and drops clients that stop reading; tmux pauses control clients that fall behind; Neovim distinguishes notifications nobody waits on from requests.
- Log shippers (Filebeat) tail append-only files and save a byte offset after processing: at-least-once delivery, a duplicate after a crash. The transactional outbox makes a local durable write the commit point. POSIX `rename` gives readers the old or the new file, never a partial one.
- Dean and Barroso: hedging works only when variability does not hit every replica at once. Emacs is one replica, so the only second source is state it published earlier.
- Claude Code and Codex fail open on hook timeouts. `async: true` command hooks run in the background with no ordering guarantee; Codex background hooks "can finish in a different order than they started" and are dropped at session end. Synchronous hooks are serialized per tool call and per turn.

Each mechanism below is published on its own; their combination at a single hook entry point was not found.

## Design

Principle: nothing waits across the Emacs main-thread boundary. Agents never wait on Emacs; Emacs never waits on another process.

### Session directory

`<runtime>/sessions/<key>/`, keyed by herdr server key and pane id when the agent runs in Herdr, otherwise by `LIMEN_SESSION`. Emacs creates the directory, an empty `events.log` and the first published answer when it opens or adopts a session, and deletes the directory when the Limen session closes, never on a harness `SessionEnd`, which `/clear`, `/resume` and Codex idle-end follow with a new `SessionStart` in the same pane.

### Hook

1. Build `{v, ts, payload}` in the existing temporary file and append it to `events.log` with one `cat`, a single `O_APPEND` write. Shell `printf >>` tears lines above about 1 KiB under concurrent writers; one write did not tear up to 256 KiB.
2. Stay synchronous. The harness's own serialization of `PreToolUse` → tool → `PostToolUse` and `UserPromptSubmit` → `Stop` becomes log order.
3. For `SessionStart` and `UserPromptSubmit`, select and print one of the answer files Emacs published, by the rules below; for `StatusLine`, answer `{"received": true}` after the append. Parse no JSON.
4. Answer nothing when the directory is missing or Emacs's pid and start time in `meta` no longer match a live process.

### Published answer

5. Emacs writes pre-encoded answers by write-to-temp and rename: the whole block, the diff against `base`, the unchanged line, the skill text, and `meta` with `pid`, `start`, `version`, `base` and `published_at`.
6. The hook keeps a cursor of `pid version shortened`. It prints the whole block when the cursor's pid or version does not match `base`, when an explicit send is pending, or when `shortened` reaches `limen-hooks-context-repeat`; the unchanged line when its version equals `version`; the diff otherwise. It reports the snapshot's age with the answer.
7. Held notices are published one file each and claimed with `mv`, on `UserPromptSubmit` and Claude `PostToolBatch` only, so parallel tool calls cannot claim one twice.
8. Emacs republishes synchronously where `--pending` or held notices change, and from `post-command-hook` when a fingerprint changes: selected window and buffer, trail head, name and modification tick of each buffer in `trace:`, and the context fields. Changes made outside commands publish at the next command or the end of the next drain.

### Drain

9. One `file-notify` watch per `events.log`; kqueue reports appends only on the file, not its directory. A slow fallback timer covers missed notifications.
10. Read from the saved offset to the end; for each line run `limen-hooks-event-functions`, then save the offset. A guard keeps a timer from re-entering a running drain. Times come from the line's `ts`.
11. Events stamped before Emacs started are replays: subscribers update their state and skip outward effects such as herd broadcasts and auto-naming.
12. A drained `UserPromptSubmit` records what the hook injected, so Emacs sets `--last`, clears `--pending` and republishes.

### Subscribers

13. No subscriber makes a synchronous call to another process: `herdr-request-async` for metadata reports and session discovery, `make-process` with a sentinel for memex. `herdr--session-entries` stops pinging every server on each call.

### Freshness

Every input to the context block changes on the Emacs main thread, and rule 8 publishes it in the same command. A prompt typed into a Herdr terminal inside Emacs reaches the pty in its own, later command (ghostel writes `RET` synchronously), so the answer it reads holds every change typed before it, including changes typed ahead during a stall. For prompts typed outside Emacs, the answer is Emacs's state as of its last command or drain.

## Gains

- G1: hook wall time is a shell spawn, one append and one read, independent of Emacs; no hook can time out on a stall.
- G2: no `emacsclient` per event, no reply, no `server-clients` entry, no 2 s failure sit; events reach Lisp in batches. With rule 13, the nested herdr waits that froze Emacs disappear.
- G3: a stall no longer drops the context; the prompt carries Emacs's committed state, with its age recorded.
- G4: an event is durable once appended, survives an Emacs restart, and keeps the harness's order.
- G5: `bin/limen hook` stays the only entry point; Pi and Oh My Pi keep calling it.

## Costs

- G6: about 17 rules against today's 8: directory lifecycle, key derivation, one-write append, answer selection, notice claims, publish sites, fingerprint, per-file watches, drain guard and offsets, replay marking, fail-open, async subscribers.
- Renders move from one per prompt to one per fingerprint change per live session (about ten).
- Delivery is at-least-once: a crash between an event and its offset save repeats that event.
- The subscriber contract changes: a string returned for `UserPromptSubmit` no longer reaches the prompt; prompt text goes through the published answer.
- Async subscriber effects finish after the offset save, so they are at-most-once across a crash and can land out of order.

## Positioning

| | Agent wait | Lost or reordered | Extra process | Rules |
|---|---|---|---|---|
| Today | up to 3 s, then no context | lost when killed before Emacs reads | none | 8 |
| Async hooks + published answer | spawn only | lost while Emacs is down; unordered even when healthy | none | ≈13 |
| Emacs-hosted socket | none for notifications; context waits on Emacs | lost when Emacs is down or the backlog fills | none | ≈9 |
| Published answer + capped synchronous read | up to the cap | as the design | none | ≈18; the cap's kill brings back the leak |
| Herdr as broker | herdr round trip | herdr's stream skips events for a subscriber that falls behind | none, new herdr API | n/a |
| External broker | ms | as the design | a daemon | as the design + lifecycle |
| This design | ms | none after append | none | ≈17 |

## Decisions

| # | Decision | Recommendation | Rejected alternative | Goals |
|---|---|---|---|---|
| D1 | Notification transport | Synchronous append to a per-session log, drained by Emacs | `async: true` hooks into `emacsclient`: unordered even while Emacs is healthy, lost while it is down | G4 over G6 |
| D2 | Where the queue lives | Files under a runtime directory | Herdr as broker: its subscription stream skips events for a subscriber that falls behind, which is exactly a stalled Emacs; agents outside Herdr have no broker | G4, G6 |
| D3 | Context path | Answers published by Emacs and read by the hook | A synchronous read capped near 200 ms with the published answer as fallback: the cap's kill reproduces the `server-clients` leak and the `*Messages*` spam | G1, G2 |
| D4 | Subscribers' calls to herdr and memex | Asynchronous, now, independent of D1–D3 | Shorter synchronous timeouts: still nest through filters and sentinels | G2 |
| D5 | `limen context` and other CLI reads | `limen context` prints the published whole block; other reads keep `emacsclient` | Leave all reads on `emacsclient`: every injected block sends agents to a path that blocks and leaks | G1, G2 |
| D6 | Events logged while Emacs was down | Replay into state, skip outward effects | Replay everything: stale herd notices and auto-names; discard: breaks "never lost" | G4 |

## Open questions

- Lines above about 1 MiB (large tool responses): split, or cap with a marker.
- Measured main-thread cost of fingerprint-gated renders for ten sessions, against one render per prompt.
- Which subscribers need idempotent handling of the one duplicate a crash can cause.
- Whether a prompt queued mid-turn fires `UserPromptSubmit` while that turn's `PostToolUse` hooks still run.
- Log rotation once drained, and cleanup of claimed notices.
- Published answers for sessions Limen does not attach (`limen-hooks-answer-unattached`).
- Baseline numbers before the change: hook timeouts and leaked clients per day, main-thread time per event.
- Ordering and crash semantics of asynchronous subscriber effects: per-key latest-wins, or one connection per pane.
- Upstream: the `server.el` leak of clients killed while queued; `herdr--await`'s claim that nothing else runs, while filters and sentinels it triggers can run timers.
- Stall reduction: a lower `gcmh-high-cons-threshold`, system memory pressure, App Nap. None bounds a stall.

## Sources

- Claude Code hooks: https://code.claude.com/docs/en/hooks
- Claude Code IDE integrations: https://code.claude.com/docs/en/ide-integrations
- Codex hooks: https://learn.chatgpt.com/docs/hooks
- claude-code.nvim issue 27: https://github.com/greggh/claude-code.nvim/issues/27
- claudecode.nvim protocol: https://github.com/coder/claudecode.nvim/blob/main/PROTOCOL.md
- claude-code.el: https://github.com/stevemolitor/claude-code.el
- claude-code-ide.el: https://github.com/manzaltu/claude-code-ide.el
- monet: https://github.com/stevemolitor/monet
- agent-shell: https://github.com/xenodium/agent-shell
- Agent Client Protocol: https://agentclientprotocol.com/overview/architecture
- lsp-bridge: https://github.com/manateelazycat/lsp-bridge
- emacs-lsp-booster: https://github.com/blahgeek/emacs-lsp-booster
- jsonrpc.el: https://raw.githubusercontent.com/emacs-mirror/emacs/master/lisp/jsonrpc.el
- server.el: https://raw.githubusercontent.com/emacs-mirror/emacs/master/lisp/server.el
- Neovim API: https://raw.githubusercontent.com/neovim/neovim/master/runtime/doc/api.txt
- Vim channels: https://raw.githubusercontent.com/vim/vim/master/runtime/doc/channel.txt
- VS Code extension host: https://code.visualstudio.com/api/advanced-topics/extension-host
- i3 IPC: https://i3wm.org/docs/ipc.html
- tmux: https://man7.org/linux/man-pages/man1/tmux.1.html
- Elisp threads: https://www.gnu.org/software/emacs/manual/html_node/elisp/Threads.html
- Elisp window hooks: https://www.gnu.org/software/emacs/manual/html_node/elisp/Window-Hooks.html
- gcmh: https://gitlab.com/koral/gcmh/-/raw/master/gcmh.el
- emacs-devel on the new collector: https://lists.gnu.org/archive/html/emacs-devel/2026-04/msg01089.html
- The Tail at Scale: https://www.barroso.org/publications/TheTailAtScale.pdf
- Load shedding: https://builder.aws.com/content/3Eun1EEyX6p2e3VYNyRLSJzLuMV/using-load-shedding-to-avoid-overload
- Transactional outbox: https://microservices.io/patterns/data/transactional-outbox.html
- Kafka design: https://kafka.apache.org/42/design/design/
- Filebeat deduplication: https://www.elastic.co/guide/en/beats/filebeat/current/filebeat-deduplication.html
- POSIX rename: https://pubs.opengroup.org/onlinepubs/9799919799/functions/rename.html
- Single-writer principle: https://mechanical-sympathy.blogspot.com/2011/09/single-writer-principle.html
- Seqlock: https://docs.kernel.org/locking/seqlock.html
- RCU: https://lwn.net/Articles/262464/
- Erlang message ordering: https://www.erlang.org/doc/system/ref_man_processes.html
- Stale-while-revalidate, RFC 5861: https://www.rfc-editor.org/rfc/rfc5861.html
- CQRS: https://martinfowler.com/bliki/CQRS.html
- Circuit breaker: https://martinfowler.com/bliki/CircuitBreaker.html
- Node.js event loop: https://nodejs.org/en/learn/asynchronous-work/dont-block-the-event-loop
- Redis latency: https://redis.io/docs/latest/operate/oss_and_stack/management/optimization/latency/
- Herdr API schema, protocol 22: `herdr api schema --json`
