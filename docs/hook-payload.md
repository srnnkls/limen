# The hook payload

Every harness reaches Limen through one payload shape, and every feature built on hooks reads
that shape. This page specifies the events, how a feature subscribes to them, and what Limen
answers. [GUIDE.md](../GUIDE.md#prompt-hooks) covers the features themselves.

The names are Claude Code's. Claude Code and Codex send them natively; for Pi and Oh My Pi,
`extensions/limen-hooks` translates the harness's events before it runs `limen hook <provider>`.
The hook appends the payload to its pane's log and answers from files Emacs published ahead of
time; Emacs drains the log, adds the fields below, and hands the payload to every subscribed
feature.

## Fields of every event

| Field | Meaning |
| --- | --- |
| `hook_event_name` | which of the events below this is |
| `session_id` | the harness's own id for the conversation |
| `cwd` | the working directory the agent runs in |
| `transcript_path` | the conversation file, when the harness writes one |

Limen adds:

| Field | Meaning |
| --- | --- |
| `server`, `pane` | the Herdr server and pane the hook ran in |
| `ts` | the epoch seconds the hook appended the event at |
| `replay` | non-nil for an event appended before this Emacs took over the runtime root |
| `context` | non-nil for a `UserPromptSubmit` or turn-context event of an agent Limen answers, whether or not the hook printed context |

## The events

| Event | Further fields | Read by |
| --- | --- | --- |
| `SessionStart` | `source` (`startup`, `resume`, `clear`, `compact`, `fork`), `model`, `context_tokens`, `context_window` | skill injection, `limen-herd`, `limen-model`, `limen-usage` |
| `UserPromptSubmit` | `prompt` | the context block, `limen-herd`, `limen-inbox`, `limen-memex` |
| `PreToolUse` | `tool_name`, `tool_input`, `tool_use_id` | `limen-inbox` |
| `PostToolUse` | `tool_name`, `tool_input` (with `file_path` for an edit), `tool_use_id` | edit review, `limen-inbox`, `limen-memex` |
| `Stop` | `stop_hook_active`, `last_assistant_message`, `context_tokens`, `context_window` | `limen-usage`, `limen-model`, `limen-inbox`, `limen-herd`, `limen-memex` |
| `PostModelSwitch` | `to_model`, `context_tokens`, `context_window` | `limen-model`, `limen-usage` |
| `SessionEnd` | `reason` | `limen-inbox`, `limen-herd`, `limen-memex` |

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

`:function` joins `limen-hooks-event-functions`. It is called once per drained event, not only
the subscribed ones, with the provider name, the payload, the resolved Limen session or nil, and
the request. What it returns is ignored: the hook answered before Emacs read the event. A feature
with something to tell the agent holds it with `limen-hooks-hold-notice`, and the pane's next
prompt or turn-context hook prints it after the context block. A feature that acts on the world
skips an event marked `replay`.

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
| `model` | `limen-model-mode` | `limen-model-provider-events` |
| `context window` | `limen-usage-mode` | `limen-usage-provider-events` |
| `memex` | `limen-memex-live-mode` | `limen-memex-live-events` |
| `activity` | `limen-activity-mode` | `limen-activity-events` |

A tool matcher lists names joined by `|`. Claude Code reads it as exact names, Codex as a regexp.

## The answer

The hook answers from the generation Emacs published for its pane, read whole from one
directory, and only while that generation names a live Emacs:

- `SessionStart` with the skill text.
- `UserPromptSubmit` with the context block, its diff, or the unchanged line, as the pane's last
  prompt calls for, followed by the held notices it claims.
- An event the provider's `turn-context-events` name, such as Claude Code's `PostToolUse`, with
  the held notices it claims.
- `StatusLine`, which no harness emits, with `{"received":true}` once its line is appended.

Context is answered as

```json
{"hookSpecificOutput": {"hookEventName": "UserPromptSubmit", "additionalContext": "..."}}
```

and every other event with nothing. A harness that runs the hook natively injects the context
itself; the Pi extension injects it as a message.

## Delivery

The hook and Emacs share the runtime root, `limen-hooks-runtime-directory`: `$LIMEN_RUNTIME_DIR`,
else `$XDG_RUNTIME_DIR/limen`, else `${TMPDIR:-/tmp}/limen-$USER`, owned by the user with no group
or other permissions. Each agent pane has `sessions/<key>/` there, keyed by `LIMEN_SESSION` or by
the Herdr server and pane:

| File | Written by | Holds |
| --- | --- | --- |
| `events.log` | the hook | one line per event, the request plus `ts` and what the hook answered |
| `events.log.1` | Emacs, by renaming a drained `events.log` | the rotated log; a hook that opened it before the rename may still append to it, and Emacs drains it to its end before deleting it |
| `payloads/` | the hook | payloads of `limen-hooks-spill-bytes` or more, each named in the line that carries it; removed once drained |
| `cursor` | the hook | what the pane's last prompt carried |
| `answers` | Emacs | a link to the current generation: `context`, `diff`, `unchanged`, `skill` and `meta` |
| `notices/`, `claimed/` | Emacs, the hook | held notices, and those a hook claimed but has not yet printed |
| `offset` | Emacs | how far the drain has read |

The hook appends while the root holds `draining`, which the owning Emacs keeps while any
subscription exists, and while the log is under `limen-hooks-log-cap`. Emacs drains each log on a
file notification and every `limen-hooks-drain-interval` seconds, at most
`limen-hooks-drain-batch` lines at a time, and runs the subscribers once per line in the order the
pane's hooks ran. It republishes a generation whenever what the context block shows changes. One
Emacs owns the root, recorded by the `owner` link; only it drains, publishes and holds notices,
and the events appended before it took over reach the subscribers as `replay`.

`limen context` without `--section`, run in an agent pane, prints the published block as
`{"age":N,"context":"..."}`; with `--section`, or where nothing is published, it asks Emacs.

## Transports

`limen-provider-hook-transport` says which end installs a harness's hooks:

- `settings`: Limen writes `limen hook <provider>` into the harness's settings file, and the
  harness runs it. Claude Code and Codex.
- `extension`: the harness loads an extension that translates its events and runs
  `limen hook <provider>`. Pi and Oh My Pi, whose hooks are JavaScript modules, not commands.
  `extensions/limen-hooks` is that extension; `mise run install-extensions` links it where the
  harness discovers it, so an adopted pane answers hooks as a launched one does. The MCP diff
  tools come from a separate extension, `extensions/limen-mcp`.

Both append the same payload. `limen-hooks-providers` names every harness Limen answers;
`limen-hooks-installing-providers` names those whose settings Limen writes.

## Metadata tokens

`limen-model` and `limen-usage` answer `herdr-usage-functions` from what they last counted, which
every reader of an agent's usage in Emacs goes through, and report the same to Herdr as pane
metadata for readers outside it. Herdr owns the token names, `herdr-usage-model-token` and
`herdr-usage-context-token`, and Limen follows them: `limen-model-token` and `limen-usage-token`
are nil by default, which means whatever Herdr reads. Set a string only for a reader of your own.
