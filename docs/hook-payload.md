# The hook payload

Every harness reaches Limen through one payload shape, and every feature built on hooks reads
that shape. This page specifies the events, how a feature subscribes to them, and what Limen
answers. [GUIDE.md](../GUIDE.md#prompt-hooks) covers the features themselves.

The names are Claude Code's. Claude Code and Codex send them natively; for Pi and Oh My Pi,
`extensions/limen-hooks` translates the harness's events before it runs `limen hook <provider>`.
`limen-hooks-output` adds `server` and `pane`, the hc core socket and the terminal (`tN`) the hook
ran in, and
hands the payload to every subscribed feature.

## Fields of every event

| Field | Meaning |
| --- | --- |
| `hook_event_name` | which of the events below this is |
| `session_id` | the harness's own id for the conversation |
| `cwd` | the working directory the agent runs in |
| `transcript_path` | the conversation file, when the harness writes one; for Pi and Oh My Pi, the session file |
| `prompt_id` | the prompt the event's turn answers, the same on every event of that turn: Claude Code's `prompt_id`, Codex's `turn_id`, the id the Pi extension mints at `before_agent_start`; absent when the harness sends none |

## The events

| Event | Further fields | Read by |
| --- | --- | --- |
| `SessionStart` | `source` (`startup`, `resume`, `clear`, `compact`, `fork`), `model`, `context_tokens`, `context_window` | skill injection, `limen-herd`, `limen-model`, `limen-usage`, `limen-review` |
| `UserPromptSubmit` | `prompt` | the context block, `limen-herd`, `limen-inbox`, `limen-memex`, `limen-review` |
| `PreToolUse` | `tool_name`, `tool_input`, `tool_use_id` | `limen-inbox` |
| `PostToolUse` | `tool_name`, `tool_input` (with `file_path` for an edit), `tool_use_id` | edit review, `limen-inbox`, `limen-memex` |
| `Stop` | `stop_hook_active`, `last_assistant_message`, `context_tokens`, `context_window` | `limen-usage`, `limen-model`, `limen-inbox`, `limen-herd`, `limen-memex`, `limen-review` |
| `PostModelSwitch` | `to_model`, `context_tokens`, `context_window` | `limen-model`, `limen-usage` |
| `SessionEnd` | `reason` | `limen-inbox`, `limen-herd`, `limen-memex` |

Pi and Oh My Pi fill `last_assistant_message` from the run's final assistant message and leave
it out when that holds no text; [integrations.md](integrations.md#pi-and-oh-my-pi) gives the
translation.

`limen-hooks-event-names` holds these names, and a subscription naming any other is refused.

`context_tokens` is what the next request re-sends: the last main-thread answer's input, cache
reads, cache writes and output. `context_window` is the window it is sent against. A harness that
counts neither leaves both out, and `limen-usage` reads the transcript instead.

## Subscribing

A feature claims events with one call:

```elisp
(limen-hooks-subscribe "inbox"
                       :events '(("PreToolUse" . "AskUserQuestion") ("Stop"))
                       :provider-events '((claude ("PostModelSwitch")))
                       :function #'my-inbox-on-event)
```

`:events` are `(EVENT . MATCHER)` specs every harness installs, where `MATCHER` is nil or the
harness's tool matcher. `:provider-events` maps a harness to specs only it installs, for an event
the others lack. Subscribing the same feature again replaces its specs.

`:function` joins `limen-hooks-event-functions`. It is called for every answered event, not only
the subscribed ones, with the provider name, the payload, the resolved Limen session or nil, and
the request. The payload's `context` is non-nil when the answer carries context: on
`UserPromptSubmit` and `SessionStart`, and on a harness's mid-turn context events, for an agent the
hook answers. A string the function returns then joins the answer: on `UserPromptSubmit` after the
context block, on `SessionStart` after the skill. Any other return is dropped.

Subscribing requests the missing hooks through `limen-hooks-request-install`, under the
feature's name. Requests from the same command, or from startup, share one `y-or-n-p` per
harness that names every requesting feature; in batch they install without asking.

`limen-hooks-unsubscribe` drops the feature and removes, per harness, the specs it asked for that
no remaining subscription needs. Removal matches event and matcher, so one feature's
`PostToolUse` group goes while another's stays. `limen-hooks-events` returns the union of what
the subscriptions ask for.

The built-in subscriptions:

| Feature | Subscribed by | Events |
| --- | --- | --- |
| `context` | `limen-hooks-mode` | `UserPromptSubmit`, `SessionStart` |
| `review` | `limen-hooks-mode` with `limen-hooks-review-edits` | `PostToolUse` matching every harness's edit tools |
| `inbox` | `limen-inbox-mode` | `PreToolUse` and `PostToolUse` matching the question tools, `Stop`, `SessionEnd` |
| `herd` | `limen-herd-mode` | `Stop`, `SessionEnd` |
| `review-threads` | `limen-review-mode` | `SessionStart`, `UserPromptSubmit`, `Stop` |
| `model` | `limen-model-mode` | `limen-model-provider-events` |
| `context window` | `limen-usage-mode` | `limen-usage-provider-events` |
| `memex` | `limen-memex-live-mode` | `limen-memex-live-events` |
| `activity` | `limen-activity-mode` | `limen-activity-events` |

A tool matcher lists names joined by `|`. Claude Code reads it as exact names, Codex as a regexp.

## The answer

`SessionStart` and `UserPromptSubmit` are answered with

```json
{"hookSpecificOutput": {"hookEventName": "UserPromptSubmit", "additionalContext": "..."}}
```

when there is context to add, and every other event with nothing. `SessionStart` carries the skill
(`limen skill`), then each subscriber's string. `review-threads` adds one after `compact`, `clear`
and `resume`: the reference line `[thread ROOT] @file:lines` of every open thread of the pane's
agent, since the conversation that held them is gone or summarised. After `startup` and `fork` it
adds nothing. A harness that runs the hook natively injects the context itself; the Pi extension
injects it as a message.

## Transports

`limen-provider-hook-transport` says which end installs a harness's hooks:

- `settings`: Limen writes `limen hook <provider>` into the harness's settings file, and the
  harness runs it. Claude Code and Codex.
- `extension`: the harness loads an extension that translates its events and runs
  `limen hook <provider>`. Pi and Oh My Pi, whose hooks are JavaScript modules, not commands.
  `extensions/limen-hooks` is that extension; the harness loads it from the release its
  settings name, so an adopted terminal answers hooks as a launched one does. The MCP diff
  tools come from a separate extension, `extensions/limen-mcp`.

Both answer the same payload. `limen-hooks-providers` names every harness Limen answers;
`limen-hooks-installing-providers` names those whose settings Limen writes.

## Terminal labels

`limen-model` and `limen-usage` answer `herdr-usage-functions` from what they last counted, which
every reader of an agent's usage in Emacs goes through, and report the same as labels on the agent's
hc terminal for readers outside it. Herdr owns the label names, `herdr-usage-model-token` and
`herdr-usage-context-token`, and Limen follows them: `limen-model-token` and `limen-usage-token`
are nil by default, which means whatever Herdr reads. Set a string only for a reader of your own.

`limen-io hook` labels the agent's own hc terminal with the harness session it runs, since hc
knows the terminal and not the conversation in it. One `terminal.label` request sets four labels:

| Label | Value |
| --- | --- |
| `session.id` | the payload's `session_id` |
| `session.path` | its `transcript_path`, removed when the payload has none |
| `session.source` | the `SessionStart` `source`, removed on any other event |
| `session.agent` | the harness: `claude`, `codex`, `pi` or `omp` |

It labels on every `SessionStart`, since `/clear`, resume and fork start a new session, and on any
other event whose `session_id` differs from the one last written to that terminal. The terminal is
`HC_TERMINAL_ID` on the core at `HC_TERMINAL_SOCKET`. A Claude subagent's hook and a Codex thread
nested in the agent label nothing. A Claude background job (`CLAUDE_JOB_DIR`) inherits another
session's `HC_TERMINAL_ID` and `LIMEN_SESSION`; its hooks take the terminal showing it instead: one
running `claude attach` on it, else the Claude that moved the session to the background. They label
that terminal, clear the label on any other that still names the session, and do nothing else while
no terminal shows the job. An agent the job starts labels nothing. [linea](https://github.com/srnnkls/linea)
finds the terminal of a background session by its `session.id` label. Labelling needs neither
Emacs nor the holder, fails silently, and gives up after half a second; `bin/limen` without
`limen-io` does not label.
