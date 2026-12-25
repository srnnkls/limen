# Review threads between Emacs and agents

Decided 2026-12-17: D1–D13 as recommended.

## Summary

A review in Emacs today ends at the send. scholia-herdr and limen's composer render the threads in scope to text and type them into an agent's terminal; every send repeats every earlier turn, nothing records whether the agent got it, and the agent's answer stays in the terminal.

This study makes a review a conversation that lives in scholia's threads, and gives the agent the same interface the user has: every review action in Emacs has a `limen` command over the same operation. A payload carries the thread's reference and the new turn, nothing more; the agent fetches any thread or comment by its id, which also covers context lost to compaction or a rewind, and limen names the agent's open threads whenever its context is rebuilt. The annotation id, written as `[id]`, is the reference the agent sees, the handle it fetches by and the key delivery is checked against. Agent replies come back as limen `Stop` events, or through `limen annotations reply`, and are stored as turns of the thread. The thread is read in three views that open from point: an elided pane beside the line, the full pane in place, and a reading view that is either an ephemeral slide-over or a real popup narrowed to the thread's turns in the agent's transcript.

No store is added. scholia's session database holds threads and send records; the harness transcripts limen already locates hold the acknowledgements.

## Question

What review interface, built on scholia threads, cera fields and panes, lectio rendering, herdr.el agents and limen's operations and hooks, lets a user open a review session by command, discuss each inline thread with an agent, read a thread both at a glance and in full, and send each message exactly once, with threads persisted by reference instead of re-sent or duplicated?

| # | Goal | Metric |
|---|---|---|
| G1 | Each message reaches its agent exactly once | duplicate and lost deliveries per message, across re-sends, Emacs restarts, agent restarts and session reloads (target 0 / 0) |
| G2 | A thread exists once, wherever it is referenced | stored records per logical thread (target 1); thread text repeated in agent-bound payloads after its first delivery (target 0) |
| G3 | Context comes from where you stand, and the UI expands from it | commands and manual steps from point to a message carrying the code, thread and prior turns (target 0 manual); views that need a separate navigation step (target 0) |
| G4 | Discussion happens in the thread | agent replies attributed to the right thread; turns lost or misattributed (target 0) |
| G5 | Glimpse and read are two views of one thread | stores per thread (target 1); a glimpse with long replies elided by an ellipsis; a full reading view with markdown rendered |
| G6 | Fewest moving parts | new stores, components and rules; reuse of scholia, cera, lectio, herdr.el, memex.el and limen |

## Prior art

- Exactly once is at-least-once delivery plus a duplicate check at the end point (Saltzer, Reed and Clark; Kafka's idempotent producer). Review platforms reach it by lifecycle: a draft is published once and a repeat publish finds nothing pending (Gerrit `draft_ids_to_publish`, GitHub pending reviews). Delivery state belongs to the pair of message and receiver session (Matrix per-device delivery, Kafka producer sessions).
- Sending only what the receiver lacks is Bayou's anti-entropy ("sends the receiving server each write not covered by that vector") and git's have/want negotiation. One id as storage key, duplicate key, acknowledgement key and pull handle is NNTP's message-id. Claude Code and Hermes both shipped dedup keyed on a session id that kept treating content as held after compaction removed it (anthropics/claude-code#46749).
- Typing into agent terminals: remux tracks typed delivery as submitted, read or unknown, never retries on its own, and probes the input line before pressing Enter. A tmux orchestration gist uses `UserPromptSubmit` and `Stop` as received and idle signals without ids.
- Agents in review threads: VS Code's `CommentReply {thread, text}` binds every reply to its thread; Diff Review with AI Agent, Review Relay and CodeRabbit let an agent answer in a code thread through a tool call. None takes the reply passively from a harness hook.
- Two views of one store: VS Code's inline widget and Comments panel, Gerrit's collapsed and expanded comment, Matrix's thread summary and thread timeline. Gerrit collapses long comments to one line with an ellipsis; VS Code collapses threads by default.

## Where the project stands

- scholia stores each session in one SQLite file. Annotation ids are v1 UUIDs that survive save, export and import and merge by id; replies link by `reply_to`. Each annotation carries a `:sends` list (time, kind, target, format, scope) written after scholia-herdr's send returns and read only by the dashboard marks. `scholia-db-add-reply` appends one row under WAL and is called only by forge. Sessions have a key-value table.
- scholia's default export format renders a root as `--> name:L:C [ID]` and only replies as `[ID] text`. limen's composer renders threads with no ids at all.
- scholia-forge clips long comments to "… N more lines" and keeps the last replies under "… N earlier replies"; native threads are drawn in full. `scholia-forge-show-thread` is the only thread buffer, raw text.
- limen's composer is a `cera-read-stack` scoped to an agent terminal; its drafts and history are keyed by terminal. Its annotation scope (point, region, file, session) is sticky across fields. `cera-update-pane` refuses once the field is closed.
- Features consume limen events, not harness hooks: `limen-hooks-subscribe` delivers one payload shape for every harness (Claude Code's names; Codex native; Pi and Oh My Pi translated by `extensions/limen-hooks`), with `server` and `pane` added and the Limen session resolved (`docs/hook-payload.md`). `UserPromptSubmit.prompt` is the submitted text and `Stop.last_assistant_message` the reply. The shape has no turn id: Claude's `prompt_id` and Codex's `turn_id` arrive only as unlisted raw keys, and Pi and Oh My Pi `Stop` events carry no reply text. Events raised while Emacs is down are journaled by the holder and not forwarded.
- limen locates the transcript of Claude, Codex, Pi and Oh My Pi sessions, and reads usage, model and effort from them, not text. Pi and Oh My Pi hooks name no transcript.
- In Claude transcripts, long pastes appear expanded; non-ASCII is raw UTF-8 and only `"`, `\` and control characters are escaped. Compaction writes a `compact_boundary` record naming the preserved messages, which precede it, then a summary that quotes user messages. Codex writes a `compacted` line. A forked Claude session copies the history into its new file. Text typed while a turn runs becomes a queued command under that turn's `promptId`.
- herdr.el's typing goes through a synchronous request with a 5 s timeout, while herdr-core's `terminal.send` waits for 3 s of quiet and up to 60 s behind a person's draft.
- `rg -n -o -F -f` over a 47 MB Claude transcript with 300 needles takes 150–220 ms; one needle over a 315 MB Codex rollout 50–67 ms.

## Design

### What an agent holds

A receiver is one agent session. Two questions are kept apart:

- Did a turn reach the session? This is checked: the session's transcript shows the turn's header, `[ID] ` followed by its first non-blank line, JSON-escaped once to match the transcript's encoding. A turn found anywhere in the transcript was delivered.
- Is the turn still in the session's context? This cannot be checked from outside. Compaction summarises turns away, a rewind abandons them while they stay in the file, and harnesses mark neither uniformly. So nothing assumes it: the agent fetches a thread whenever it lacks it.

A send therefore carries references, not context:

- the thread's reference line, `[thread ROOT] @file:lines`;
- the turn it replies to, as `[ID]`, when that is not the thread's last;
- the new turn, as `[ID] text`.

The agent fetches everything else by id. `limen annotations show ID` takes a thread id or any turn id: a thread id prints the thread; a turn id prints its thread with that turn marked, so a reference to one comment is enough to reach its whole context. On a limen `SessionStart` event with source `compact`, `clear` or `resume`, the context block lists the agent's open threads, one reference line each, so an agent whose context was rebuilt knows which ids to fetch.

This gives:

- no turn is ever typed twice, to any session: each payload carries one new turn;
- no thread text repeats, because earlier turns travel as ids;
- a new session, another agent, compaction and rewind need no special case: whatever the agent lacks, it fetches by the id in front of it;
- a bare id quoted elsewhere does not count as delivered, because the needle includes the text.

### The reference is the key

Every turn in an agent-bound payload, root included, is written as `[ID] text`, whatever `scholia-export-format` is set to, through a public scholia function for rendering a turn as a reference; so is the output of `limen annotations show`. The header is what the agent reads and refers to, what it fetches by, and what the delivery scan matches.

### Delivery

1. Accepting a thread reply appends the user turn with `scholia-db-add-reply` and a `:sends` entry naming the agent, in one transaction. The turn is queued.
2. A queued turn is typed through `herdr-request-async` when herdr reports the agent `idle` or `done`, or at once on a terminal that reports no status. One thread per prompt. The entry records `:typed` and the session label.
3. On a limen `UserPromptSubmit` or `Stop` event from a session with typed, undelivered turns, an async `rg` process scans that transcript and marks matches delivered. An in-memory index of typed, undelivered turns per session, rebuilt from `:sends` when a scholia session loads, makes every other event a hash lookup. The transcript can lag the hook, so a miss is retried on the next event or the next draw of the glimpse.
4. Nothing is retyped automatically. A typed turn the transcript does not show is drawn unconfirmed; resending is a user action that rescans first.
5. The limen `Stop` event of a turn opened by a prompt carrying exactly one thread's new turn becomes an agent turn under it (author kind `agent`, agent name, `session_id`, `prompt_id`), unless that thread already has an agent turn with the same `session_id` and `prompt_id`. The event shape gains `prompt_id` for every event of a turn: Claude's `prompt_id`, Codex's `turn_id`, and for Pi and Oh My Pi an id the extension mints when it translates the prompt. The match is `Stop.prompt_id` against the user record that opened the turn, which a queued mid-turn message never is. A prompt carrying several threads, or a turn in which the agent called `annotation.reply`, is not ingested.
6. Sent turns are read-only; a correction is a new turn.

The delivery filter sits in `scholia-herdr-annotations`, which both existing send paths call, so limen's composer with a sticky `point` scope and the dashboard's send key obey it too.

### Agent interface

Every review action is a limen operation, and the Emacs command and the `limen` command both call it, so the agent can do what the user can, on the same data, under the same rules.

| In Emacs | For the agent | Operation |
|---|---|---|
| `limen-review-start` | `limen review start [--session NAME]` | `review.start` |
| dashboard, margin marks | `limen annotations list [--session NAME] [--open] [--mine]` | `annotation.list` |
| glimpse, thread, reading view | `limen annotations show ID [--since ID]` | `annotation.show` |
| reply field | `limen annotations reply ID TEXT` | `annotation.reply` |
| new annotation on a region | `limen annotations add FILE:LINE[-LINE] TEXT` | `annotation.add` |
| status glyphs, dashboard counts | the `status` of each turn in `list` and `show` | — |

`show` takes a thread id or any turn id and prints the thread in the payload's own form: the reference line, the quoted anchor, every turn as `[ID] text` with author and status. `--since ID` prints only the turns after one the agent already has. A reply written through `reply` is stored for the calling session, so it is never sent back to it, and the `Stop` event of that turn is not ingested a second time. Writes are confined to the agent's project, as every limen operation is.

### Views

One key steps outward from point; its inverse steps back.

1. Glimpse. The thread's scholia pane, elided: the root and the last turn, each capped at a set number of lines with "… N more lines"; earlier turns folded into "… N earlier replies"; a status glyph for queued, typed, delivered, agent working and answered. Clipping runs on the raw text before rendering and never cuts inside a code fence.
2. Thread in place. The same pane unelided, offered while it fits the window; past that, the key goes on to 3.
3. Reading view, in two hosts:
   - Slide-over: a cera child frame over the right part of the selected window, full height, with the anchor line left visible. One section per turn, rendered by lectio, the anchor's stored text on top. Its buffer is rebuilt from scholia on open and killed on close; `q`, `C-g` or focus returning to the code closes it.
   - Popup: as `t` on an agent in herdr's dashboard shows its transcript, through `display-buffer` under an option that defaults to nil so Doom's popup rules or `display-buffer-alist` place it, but narrowed to the current thread: the bound session's memex transcript view showing only the turns this thread opened, with the agent's tool calls between prompt and reply. Widening shows the whole transcript. A thread delivered to several sessions opens on the newest, with a key to step to the others. The slide-over promotes to the popup with one key; on a terminal frame the popup is the reading view.

Replying is a direct action from every view: a thread-scoped field with the thread's last turns as panes, which hides that thread's scholia pane while open. When it closes, the turn is written to scholia and the thread redraws; agent replies arrive the same way.

The margin mark and the scholia dashboard stay entry points; the dashboard counts queued, unconfirmed and unanswered turns.

### Review sessions

`limen-review-start` asks for a scholia session, new or existing (existing threads join as they are), and an agent: an existing herdr agent or a new one of a chosen harness in the project root. It refuses harnesses without limen hooks, stores the agent's name and session label in the session table, and types nothing. The first delivery of each thread carries limen's context header and the quoted anchor; the limen skill the agent loads documents the `[id]` convention, `annotation show` and `annotation reply`. A thread root may name another agent.

### Ownership

- scholia: threads, pane elision, the reading view's content, the delivery filter as a function variable, a public function rendering a turn as a reference, agent author fields, read-only sent turns.
- cera: the slide-over child frame, beside its field frames, reusing their frame parameters, background and fringes.
- memex.el: a record filter for the transcript view.
- limen: the review operations and their Emacs and `limen` commands (`review.start`, `annotation.show`, `annotation.reply`, `annotation.add`), the thread-scoped composer, the transcript scan and its index, reply ingest, the open-thread list in the `SessionStart` context, async typing, and `prompt_id` in the event shape (normalised in `limen-hooks-output` and the Pi extension, documented in `docs/hook-payload.md`). The review feature subscribes to limen's `UserPromptSubmit` and `Stop` events as `review-threads` and never reads a harness payload directly.

## Gains

- G1: no automatic duplicate; no silent loss, since a turn the transcript lacks is drawn unconfirmed. Delivery stays right when Emacs was down and when events were spooled.
- G2: one record per thread; no turn typed twice; earlier turns travel as ids and are fetched, never re-sent.
- G3: a reply from point carries the thread and anchor reference and the new turn with no manual step; the agent reaches the quoted code and every earlier turn with one fetch by id; every view opens from point, and every view has an agent command.
- G4: agent replies land in their thread on every harness whose limen events carry `prompt_id` and reply text (Claude and Codex now, Pi and Oh My Pi once the extension fills them), idempotently; batch reviews through `annotation.reply`.
- G5: one store, a bounded glimpse and a full reading view.
- G6: no new store; one delivery rule replaces a cursor, gap detection, a first-send rule, no-echo and acknowledgement bookkeeping; no per-harness compaction logic; one operation per action serves both Emacs and the agent.

## Costs

- About 20 components and 9 rules (6 delivery, 3 view) across four packages.
- Context after compaction or a rewind depends on the agent fetching the threads it is told about.
- Delivery checks depend on transcript formats the harnesses call internal; a format change reads delivered turns as unconfirmed, which asks the user rather than losing or duplicating.
- A scan per relevant limen event: tens to hundreds of milliseconds in a subprocess, none on the main thread beyond reading the matches.
- Pi and Oh My Pi need their extension to fill `prompt_id`, `transcript_path` and reply text before they get delivery checks and reply ingest.
- A paste that lands in the agent's draft without being submitted reads as never received; a manual resend doubles the draft.

## Positioning

Every part has published precedent: NNTP for one id as storage key, duplicate key, acknowledgement key and fetch handle (`ARTICLE message-id`), git and Bayou for a receiver that asks for what it lacks, remux for typed delivery without automatic retry, VS Code, Gerrit and Matrix for one store in two views, Diff Review with AI Agent and CodeRabbit for agents answering in code threads. What no surveyed system does is check delivery to an LLM agent session against the transcript its own harness writes, send it nothing but references it fetches by, and take the agent's reply from the agent's turn-end event into the thread by its turn id.

## Decisions

| # | Decision | Goals | Recommendation | Rejected alternative |
|---|---|---|---|---|
| D1 | Delivery evidence | G1, G2 | The receiver's transcript shows the turn's header | Acknowledgements from `UserPromptSubmit`: lost while Emacs is down or events are spooled |
| D2 | Payload form | G2, G3 | References only: the thread's reference line, the replied-to `[ID]`, the new turn as `[ID] text` through a public scholia renderer; the agent fetches the rest by thread or turn id | Inlining the turns the session's transcript never showed: repeats what the agent can fetch, and needs a case for every way a session loses context |
| D3 | Delivery lifecycle | G1 | Write before type, type at idle through `herdr-request-async`, never retype automatically, resend only after a rescan | Automatic retry: duplicates whatever the transcript has not yet shown |
| D4 | Reply ingest | G4, G6 | The limen `Stop` event of a single-thread prompt becomes the agent turn, idempotent per `session_id` and `prompt_id`; batches through `annotation.reply` | The agent writes every reply through `annotation.reply`: G4 then depends on the agent remembering to |
| D5 | Pi and Oh My Pi | G4, G6 | The extension fills the event shape where it translates: `prompt_id`, `transcript_path` and `Stop.last_assistant_message` from the harness's own events; until then replies through `limen annotations reply` only and delivery checks require a session id | A transcript text reader in Emacs, a second path beside the event shape |
| D6 | Context after compaction, rewind | G3 | Assume nothing: the agent fetches threads on demand, and the `SessionStart` context lists its open threads after `compact`, `clear` and `resume` | Per-harness context windows from compaction markers: unknowable for rewind and for harnesses without markers |
| D7 | Views | G3, G5 | Glimpse, thread in place while it fits, reading view; reply as a direct action from each | A six-step gradient with the composer as a step: three keystrokes to reply |
| D8 | Reading view hosts | G3, G5 | Both: a cera slide-over of the scholia thread, and a `display-buffer` popup of the memex transcript narrowed to the thread | A single dedicated side buffer: no glimpse-to-read continuity, no agent tool calls |
| D9 | Glimpse elision | G5 | Move forge's clipping into native panes: root and last turn capped with "… N more lines", "… N earlier replies" | cera's per-row ellipsis: no line cap, no folding |
| D10 | Ownership | G6 | scholia threads and views, cera child frame, memex record filter, limen events, transcripts, composer and command | A `limen-review` package holding the views: duplicates scholia's thread rendering |
| D11 | Sent turns | G1, G4 | Read-only after send; corrections are new turns | Editable sent turns: an edit never reaches an agent that already received the turn |
| D12 | Thread composer | G3, G6 | limen's message field with a thread scope, its draft keyed by thread root | A second composer beside limen's |
| D13 | Agent interface | G3, G4, G6 | Every review action is one limen operation behind both an Emacs command and a `limen` command: `review start`, `annotations list`, `show`, `reply`, `add` | Agent access as read-only exports plus typed payloads: the agent cannot fetch, answer or annotate as the user can |

## Open questions

- A paste stuck in the agent's draft: checking the input line before resend, as remux does, needs a herdr-core probe.
- Whether Codex's `UserPromptSubmit` carries `turn_id`; whether a prompt blocked by another hook reaches Claude's transcript.
- How a thread delivered to several sessions orders its turns in the narrowed popup when sessions overlap in time.

## Sources

- Petersen et al., "Flexible Update Propagation for Weakly Consistent Replication", SOSP 1997.
- git, gitprotocol-v2 and gitprotocol-pack.
- RFC 3977 (NNTP), RFC 4644 (NNTP streaming), RFC 5322 (Message-ID, References).
- XEP-0198, XMPP Stream Management.
- Saltzer, Reed and Clark, "End-to-End Arguments in System Design", 1984; Apache Kafka KIP-98; Stripe idempotent requests; Matrix client-server specification, transaction ids and threads.
- Gerrit REST API, draft comments and ported comments; GitHub pull request reviews; Phabricator inline comments.
- VS Code Comments API; Gerrit comment collapsing.
- remux PR #2, agent-to-agent messaging; qrtt1, tmux orchestration gist.
- Diff Review with AI Agent; Review Relay; CodeRabbit chat.
- anthropics/claude-code#46749; Hermes Agent #90949.
- Claude Code documentation: hooks, sessions, CLI reference.
- Agent Client Protocol, prompt turn; agent-shell; gptel; claude-code-ide.el.
- Org manual, global and local cycling.
- Local code: scholia (`scholia-db.el`, `scholia-store.el`, `scholia-herdr.el`, `scholia-export.el`, `scholia-render.el`, `scholia-forge.el`), cera (`cera.el`, `cera-frame.el`), lectio, memex.el (`memex-view.el`, `memex-herdr.el`), herdr.el (`herdr-agent.el`), herdr-core (`api.rs`, `input.rs`), limen (`limen-scholia.el`, `limen-message.el`, `limen-hooks.el`, `limen-transcript.el`, `io/src/holder`).
- Local transcripts under `~/.claude/projects` and `~/.codex/sessions`, measured December 2026.
