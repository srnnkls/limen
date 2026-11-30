# Hook delivery through a holder process

Decided 2026-11-29: D7–D12, with D9 amended to a key-value store behind a Cozo-style interface. Supersedes D1, D2, D3 and D5 of `hook-delivery-study.md`; keeps D4 and D6.

## Summary

The file transport decided in `hook-delivery-study.md` took the agent off Emacs's path but put the hook work on Emacs's main thread. In live use with 24 sessions, a command that changed nothing cost 147 ms, a window switch republished every session's answer for about 1.65 s, and every file write printed "Wrote …" into the echo area. It was reverted the same day.

The store was never the cost. Emacs paid for resolving and rendering every session on every command, and for writing the bookkeeping files itself. This study moves all per-session and per-event bookkeeping into one lean Rust process that Emacs starts as its child, and lets Emacs render context only when an agent submits a prompt, at a moment Emacs is waiting for input. Hooks append events to per-session logs as before and ask the holder over a unix socket; they never talk to Emacs.

## Question

Which process and store architecture lets agent hooks deliver events and read Emacs-derived context without waiting on Emacs, while a single-threaded Emacs does no hook work except draining events and rendering context when it has the resources?

| # | Goal | Metric |
|---|---|---|
| G1 | The agent never waits on a stalled Emacs | p50 and p99 hook wall time; hook timeout rate |
| G2 | The Emacs main thread carries minimal hook load | main-thread ms per command with no hook-relevant change (target 0); per prompt; per drained event; synchronous file I/O for hooks |
| G3 | Injected context is fresh | age of the context when the prompt is submitted |
| G4 | Notifications are never lost or reordered | delivery rate; order violations per session |
| G5 | One transport for all harnesses | transport paths |
| G6 | Fewest moving parts | components and rules |

## Prior art

- Emacs helpers: lsp-bridge, emacs-lsp-booster, telega-server, mu server and emacs-zmq all run a helper process that Emacs spawns and drain framed messages in a process filter. None uses a standalone daemon or a module thread. jsonrpc.el's filter only frames and dispatches through zero-delay timers; telega coalesces repeated updates per object; mu passes large results through files the server writes.
- Process filters run only while Emacs waits: idle, `sit-for`, `accept-process-output`, or a send to a full pipe. Keyboard input is served first, each read takes at most 65536 bytes, and quitting is inhibited inside filters and `post-command-hook`. A child writing to a busy Emacs blocks after 64 KiB (the macOS pipe), and `send_process` loops in 20 ms waits on a full pipe, so a helper needs its own reader and writer threads, as emacs-lsp-booster has.
- Dynamic modules: a module thread may not touch `emacs_env`; `open_channel` is a duplicated pipe drained by a Lisp filter, so it costs what a child process on stdout costs. vterm and emacs-zmq use modules for speed or library access, not to escape the main thread.
- Every surveyed package keeps `post-command-hook` to a constant-time check plus one re-armed timer (claude-code-ide 50 ms, telega 0.1 s, eglot, eldoc and flymake 0.5 s idle). explain-pause-mode calls 40 ms slow.
- Editor state to agents: Claude Code's IDE protocol pushes a debounced `selection_changed` and answers pull tools on demand; ACP and Cursor pull at request time. claude-code-context.el writes one shared JSON file on an idle timer for a `UserPromptSubmit` hook. None renders context for every session on every command.
- Incremental computation (Adapton, Salsa, Jane Street Incremental, spreadsheets, memcache's delete-not-update): writers mark, readers compute on demand. Build Systems à la Carte calls a recorded input hash a verifying trace, meant to be checked once per read.
- A single replica cannot hedge itself (Dean and Barroso, "The Tail at Scale"); the fallback is earlier output, as in RFC 5861 stale-while-revalidate. gRPC drops requests whose deadline passed when they are dequeued. Consul's stale reads promise no bound and return the last contact, leader and index instead.
- Logs and offsets: Filebeat, Vector and Fluent Bit tail append-only files with a consumer-owned offset per file identity and deliver at least once; notifications are wake-up hints behind a periodic rescan. Kafka keeps events whole and acknowledges by offset.
- Ownership by socket: tmux and Emacs `server.el` treat a refused connect on an existing socket as stale and replace it; tmux takes a `flock` beside the socket first, because two starters race between connect and unlink.

## Where Limen stands

Main is the pre-transport design again (98b7884 reverts 8d3bdce): every hook is a blocking `emacsclient --eval`, killed after the hook timeout. D4's asynchronous herdr and memex calls stay in place.

What 8d3bdce measured live with 24 sessions over 14 project roots:

- A no-change refresh on `post-command-hook`: 147 ms, 120 ms of it 1620 `file-truename` calls resolving 24 sessions against 25 directories.
- One publish: 69 ms; one file write through a temporary file and rename: 6.5–25 ms; a shared change republished all 24 directories. A drain tick with nothing to drain: 26.8 ms. 925 of 1000 lines in `*Messages*` were "Wrote …".
- The shell hook: about 25 process executions under bash 3.2, p50 107–193 ms, p99 226–370 ms, 728 ms for a 100 KiB payload. The transport had 65 rules in about 2300 lines.

What the context block needs: the trail entries disclosed under the session's root (at most 5 of 12), the selected buffer's label, the session's attached flag and terminal identity, pending sends (the selected region, at most 2000 characters, the only unsaved text), the skill and settings. It reads no file contents and no herdr or memex state. Disclosure is the cost: 8.7 ms over 12 entries for one root, 122 ms over 14 roots; line numbers cost 0.2 µs. Only `UserPromptSubmit` carries the block; `SessionStart` carries the skill; turn events carry held notices.

Spawning any executable outside the system volume shows a p90 of 10–20 ms and a p99 of about 0.5 s on this machine (a Rust binary in `~/.cargo/bin`: p99 510 ms; a byte copy of `/usr/bin/true`: p99 483 ms). The installed `limen` chain of two shell wrappers measures p50 17 ms, p90 531 ms and p99 1.29 s before doing any work, which exceeds `SessionEnd`'s 1 s timeout.

## Design

### Processes

- `limen-io hook <harness>`: a native one-shot shim, the same Rust binary as the holder. Hooks stay registered as `limen hook <harness>`, and `bin/limen` execs `limen-io` from `PATH`, else from the build tree. Outside a session Limen or Herdr knows it exits at once. Otherwise it sends the hook's frame (harness, session, Herdr server and pane, working directory, payload) to the holder over the socket, prints the answer, acknowledges after printing, and exits 0. It fails open in every case.
- `limen-io serve`: the holder, a child Emacs starts with `make-process`. It reads stdin, writes stdout and serves the socket on separate threads, and exits on stdin EOF. It journals every event and holds late answers in a key-value store.
- Emacs: serves the holder's requests through `limen-server-dispatch`, the same entry the blocking `emacsclient` path used, so subscribers, rendering and delivery accounting stay as they are. It writes no hook files.

### Store

The holder's state sits behind a storage interface in the shape of Cozo's `Storage` and `StoreTx`: an ordered map of byte keys to byte values with read and write transactions, point reads, writes, deletes, range scans and range deletes. SQLite in WAL mode is the first engine, with an in-memory engine for tests; sira can take the interface later. On it the journal keeps the latest 10 000 events in Limen's hook payload shape, an index of the events Emacs has not taken yet, and the texts held per session.

### Prompt context

Every hook's event is forwarded to Emacs. For `UserPromptSubmit` and `SessionStart` the hook waits up to a deadline d (default 50 ms) for Emacs's answer. Emacs takes requests off the pipe only between commands, a waited-for request ahead of the others, and stops dispatching when input is pending. An answer within d goes to the hook; a later one, and the context Emacs returns for any other event (herd's notices), is held for the session's next hook that can carry context, and delivered there with whatever else is held. A status line gets its receipt from the holder.

### Rules

Hook shim

1. Runtime root with a mode-700 check; the socket at a short path under it (macOS `sun_path` is 104 bytes, silently truncated).
2. Hook gate as today: only inside a session Limen or Herdr knows.
3. Session key: `LIMEN_SESSION` when set, else Herdr's server and pane; a frame without either is no event.
4. Send the frame, print the answer within 2 s, then acknowledge; on a refused connect to an existing socket, spool the frame as one file under `spool/`; with no socket, do nothing.

Holder

5. Ownership: `flock` on a lock file for the holder's lifetime, bind under a temporary name and rename it over the socket; a holder that cannot take the lock exits "not owner".
6. Journal every event before forwarding it.
7. Wait up to d for Emacs on `UserPromptSubmit` and `SessionStart`; answer every other event at once.
8. Hold what Emacs answers late or for an unwaited event, per session; deliver held texts on the next hook whose event can carry context, after the fresh answer.
9. Release held texts only on the shim's acknowledgement; an unacknowledged answer is offered again.
10. Forward the events Emacs has not taken on every hello, so a restarted Emacs catches up.
11. Journal spooled frames at start as replay, never forwarded.
12. Exit on stdin EOF; unlink the socket on a graceful exit.

Emacs

13. Start the holder with `limen-hooks-mode`; restart it from the sentinel; after a "not owner" exit, retry every 30 s.
14. Send a hello first: the deadline and, per harness, the events whose hook can carry context.
15. The filter only frames and queues; a timer serves waited-for requests first and stops when input is pending.
16. Serve each request through `limen-server-dispatch` and reply with its answer.

## Gains

- G1: hook p50 becomes a native spawn plus a socket round trip (0.06 ms unloaded, 2.6 ms under 25 concurrent hooks), plus Emacs's answer for prompts while it is idle. No hook waits longer than d on Emacs.
- G2: no hook work on any command, no file I/O for hooks, no per-session or per-change render. Per prompt one render, only when Emacs waits for input; per event the subscribers, yielding to input.
- G3: the block is exact whenever Emacs answers within d, for prompts typed anywhere; a later render reaches the agent with its next hook that carries context.
- G4: an event is durable once the holder journals it, and spooled while the holder is down; held texts commit only on acknowledgement.
- G5: `limen hook` stays the entry point; it hands off to the binary.
- G6: 16 rules against 65, two processes in one binary.

## Costs

- A Rust binary built per machine; the straight recipe has no build step. Three versions run together, the Elisp Emacs loaded, the holder it started and the shim on disk.
- `UserPromptSubmit` waits up to d when Emacs is busy; a stalled Emacs's context arrives one hook later.
- A prompt-triggered render of about 9 ms runs on the main thread, though only while Emacs is waiting for input.
- The subscribers' own work per event (transcript reads, magit and memex redraws) is unchanged; it moves to a timer that yields to input.
- G1's p99 is set by the exec tail of binaries outside the system volume, not by the transport.

## Positioning

| | Hook wait on Emacs | Main thread per command / per change / per prompt | Hook file I/O in Emacs | Rules |
|---|---|---|---|---|
| Blocking `emacsclient` (main) | every event, up to the timeout | 0 / 0 / one render inside the server filter | none | 8 |
| File transport (8d3bdce) | none | 147 ms / 69 ms × sessions / 0 | several writes per second | 65 |
| Facts pushed per change, holder selects | none | µs / disclosure per dirty root / 0 | none | ≈32 |
| Hooks write SQLite directly | none | as this design | none | ≈32 + busy and checkpoint handling |
| This design | up to d on `UserPromptSubmit` and `SessionStart` | 0 / 0 / ≈9 ms when idle | none | 16 |

## Decisions

| # | Decision | Recommendation | Rejected alternative | Goals |
|---|---|---|---|---|
| D7 | Where hook bookkeeping runs | A lean Rust child of Emacs, `limen io`, in the same binary as the hook | A standalone daemon: launchd lifecycle and outlives Emacs, with no context to serve without it. A dynamic module: results still return through a pipe, a crash kills Emacs. A worker Emacs: single-threaded too | G2, G6 |
| D8 | How prompt context is produced | Rendered by Emacs on `UserPromptSubmit` with deadline d and the last block as fallback | Facts pushed per change with the holder selecting per session: never waits, but costs disclosure per dirty root on every navigation, needs every change site marked, and its memoized cost is unmeasured | G2, G3 over G1 |
| D9 | Store | A key-value store behind a Cozo-style storage interface, SQLite first, opened only by the holder; hooks reach it through the socket and spool files while it is down | SQLite written by hooks: busy waits at p99 0.3–1.0 s under 25 writers. sira: its exclusive root lock admits one process, so it could only be the holder's private store, which needs no engine; a cross-process reader would change its root lock, version retirement, log visibility and error mapping | G1, G4, G6 |
| D10 | Hook shim | Native Rust, reached through `limen hook` | The shell shim: about 25 executions per event, p50 107–193 ms | G1, G5 |
| D11 | Ownership | `flock` plus socket, the holder lives and dies with the owning Emacs | Owner symlink and `draining`/`alive` files | G4, G6 |
| D12 | `limen context` and CLI reads | Keep `emacsclient` for now; a holder route for CLI reads comes once hooks run through it | Route them through the holder at once: CLI reads are interactive and rare, unlike hooks | G1 |

## Open questions

- d: 50 ms against the observed render (about 9 ms) and garbage-collection pauses (mean 158 ms).
- The exec tail: `limen hook` p90/p99 through the launcher on an unloaded machine, and whether `syspolicyd` causes it.
- Subscriber cost per event, measured on its own.
- One event vocabulary for Limen and anax: anax's normal form parses Claude only and lives in a private repository, so Limen keeps its own payload shape; sharing one needs a vocabulary that covers all four harnesses, published where Limen can depend on it.

## Sources

- Emacs 31 sources: `src/process.c`, `src/fileio.c`, `src/emacs-module.c`, `lisp/jsonrpc.el`, `lisp/server.el`; Elisp manual, Idle Timers and Window Hooks.
- lsp-bridge, emacs-lsp-booster, telega.el, mu4e, emacs-zmq, vterm, claude-code-ide.el, claude-code-context.el (https://github.com/lukehoersten/claude-code-context), switchboard.el (https://github.com/sumisonic/switchboard.el), emacs-mcp (https://github.com/dangerzig/emacs-mcp).
- LSP 3.17: https://microsoft.github.io/language-server-protocol/specifications/lsp/3.17/specification/
- Adapton: http://matthewhammer.org/adapton/adapton-pldi2014.pdf; Salsa: https://salsa-rs.github.io/salsa/reference/algorithm.html; Jane Street Incremental: https://blog.janestreet.com/introducing-incremental/; Build Systems à la Carte: https://www.microsoft.com/en-us/research/uploads/prod/2018/03/build-systems.pdf
- The Tail at Scale: https://www.barroso.org/publications/TheTailAtScale.pdf; RFC 5861: https://www.rfc-editor.org/rfc/rfc5861.html; gRPC deadlines: https://grpc.io/docs/guides/deadlines/; Consul consistency: https://developer.hashicorp.com/consul/api-docs/features/consistency
- Kafka design: https://kafka.apache.org/42/design/design/; Filebeat: https://www.elastic.co/guide/en/beats/filebeat/current/how-filebeat-works.html; Vector file source: https://vector.dev/docs/reference/configuration/sources/file/; Fluent Bit tail: https://docs.fluentbit.io/manual/pipeline/inputs/tail
- SQLite WAL: https://www.sqlite.org/wal.html; locking: https://www.sqlite.org/lockingv3.html; LMDB: http://www.lmdb.tech/doc/; redb: https://docs.rs/redb/latest/redb/struct.Database.html; RocksDB secondaries: https://github.com/facebook/rocksdb/wiki/Read-only-and-Secondary-instances
- tmux `client.c`: https://raw.githubusercontent.com/tmux/tmux/master/client.c; tmux control mode: https://github.com/tmux/tmux/wiki/Control-Mode
- POSIX `write`: https://pubs.opengroup.org/onlinepubs/9799919799/functions/write.html
- Sibling repositories: anax (`src/event.rs`, `src/wire.rs`, `src/harness.rs`, `design.md`, `progress.md`); sira (`design.md`, `sira/src/backend/mod.rs`, `sira/src/backend/dios.rs`, `scopes/active/sira-commitlog`).
