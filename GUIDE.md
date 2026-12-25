# The Limen guide

Every command, option and CLI flag is listed in [REFERENCE.md](REFERENCE.md). What each harness
supports is in [docs/integrations.md](docs/integrations.md).

## Contents

- [How Limen works](#how-limen-works)
- [Choosing what to load](#choosing-what-to-load)
- [Your first session](#your-first-session)
- [The command line](#the-command-line)
- [What an agent can see](#what-an-agent-can-see)
- [Buffers](#buffers)
- [Context in one call](#context-in-one-call)
- [The buffer trail](#the-buffer-trail)
- [Diagnostics and compilations](#diagnostics-and-compilations)
- [Annotations](#annotations)
- [Diffs](#diffs)
- [MCP](#mcp)
- [Agents under Herdr](#agents-under-herdr)
- [Sending context](#sending-context)
- [Prompt hooks](#prompt-hooks)
- [Edit review](#edit-review)
- [The question inbox](#the-question-inbox)
- [Herd notices](#herd-notices)
- [Working on something](#working-on-something)
- [Model, context and updated columns](#model-context-and-updated-columns)
- [Live memex transcripts](#live-memex-transcripts)
- [The message field](#the-message-field)
- [Completion in the field](#completion-in-the-field)
- [Review threads](#review-threads)
- [Pi and Oh My Pi](#pi-and-oh-my-pi)
- [Extending Limen](#extending-limen)
- [When something looks wrong](#when-something-looks-wrong)
- [Where to look next](#where-to-look-next)

## How Limen works

Limen sits between Emacs and the agents that work beside it. A few terms carry the model:

- An *operation* is one thing an agent can ask of Emacs, named with dots: `buffer.read`,
  `focus.get`, `diff.open`. Each declares its parameters, whether it reads or writes, and the
  *interfaces* it is offered on: the CLI, or MCP for the diff operations. An operation can be
  disabled, in which case it is hidden and refuses calls.
- A *request* is one call of an operation. It carries the *project root* every path is checked
  against, and the window the call is about.
- A *session* is one agent's standing connection. It owns a project root and the diffs the agent
  opened. Closing it releases all of that.
- A *hook* is a harness running `limen hook <provider>` at a point in its turn: session start,
  prompt submission, a tool call, the end of a turn. A *subscription* is a feature's claim on
  some of those hook events, and the union of subscriptions is what Limen installs.

The command line needs no session: each call names the working directory, and its project is the
root. A session exists when something opens one — the Herdr bridge does for every agent it
launches or adopts, and a Lisp caller can for an MCP client of its own.

## Choosing what to load

Every module is a separate `require`. Load the ones whose features you want:

| Module | Needs | Gives |
| --- | --- | --- |
| `limen` | nothing further | the registry, the built-in operations, the CLI |
| `limen-editor` | nothing further | interactive diffs |
| `limen-compile` | nothing further | `compile.list`, `compile.read` |
| `limen-trail` | nothing further | the buffer trail, once `limen-trail-mode` is on |
| `limen-mcp` | nothing further | the loopback MCP server for the diff operations |
| `limen-scholia` | scholia | `annotation.*` operations |
| `limen-review` | scholia, herdr.el, `rg`; memex.el, cera and lectio optional | review threads; loaded by `limen-scholia` |
| `limen-herdr` | herdr.el | launch wiring for agents under Herdr, context sends |
| `limen-herdr-claude` | herdr.el | adopting Claude Code agents |
| `limen-herdr-transient` | herdr.el | the `limen-herdr-transient` menu |
| `limen-hooks` | herdr.el | context on every prompt, edit review |
| `limen-inbox` | herdr.el | the question inbox in `herdr-status` |
| `limen-herd` | herdr.el | herd notices |
| `limen-workon` | herdr.el | `W` on the dashboard: start an agent on what providers offer |
| `limen-model`, `limen-usage` | herdr.el | the dashboard's model and context columns |
| `limen-memex` | memex.el | live transcript views |
| `limen-message` | cera, memex.el | context, recap and status around the message field |
| `limen-complete` | cera | `@`, `#` and `/` completion in the message field |

`limen-herdr` loads `limen-editor`, `limen-compile`, `limen-trail` and `limen-mcp` itself, and
`limen-herdr-mode` turns on the message-field extension of `limen-message`. The CLI loads
`limen-compile`, `limen-trail` and, when present, `limen-scholia` on demand, so `limen context`
and `limen compile` work in any Emacs that has Limen on `load-path`.

A full Herdr setup:

```elisp
(require 'limen-herdr)
(require 'limen-herdr-transient)
(require 'limen-hooks)
(require 'limen-inbox)
(require 'limen-herd)
(require 'limen-model)
(require 'limen-usage)
(limen-trail-mode 1)
(limen-herdr-mode 1)
(limen-hooks-mode 1)
(limen-inbox-mode 1)
(limen-herd-mode 1)
(limen-model-mode 1)
(limen-usage-mode 1)
(limen-activity-mode 1)
```

Each hook-based mode asks for the hook events it needs. Modes turned on by the same command, or
during startup, share one question per harness.

## Your first session

Start with the command line. Load the core and the trail:

```elisp
(require 'limen)
(require 'limen-trail)
(limen-trail-mode 1)
```

Visit a file in a project, move around, select a region, then run this from a shell in the same
project:

```sh
limen context
```

The answer is one JSON object. Its `result` holds a section per name: `project` with the root,
`focus` with the buffer, point and selection, `windows`, `buffers`, `compilations`, and `trail`
with the buffers you visited. Ask for one piece with `--section`:

```sh
limen context --section focus
```

`limen skill` prints the same list of operations an agent is given, as Markdown. Run it and read
it once; it is the whole agent-facing surface.

Now hand the agent Emacs through Herdr. With herdr.el installed and configured:

```elisp
(require 'limen-herdr)
(require 'limen-hooks)
(limen-herdr-mode 1)
(limen-hooks-mode 1)
```

Answer `y` when Limen asks to install its hooks into `~/.claude/settings.json` and
`~/.codex/hooks.json`. Start a Claude Code agent from `M-x herdr-transient`. Go back to your file,
select a few lines and send a message with `M-x herdr-message-send`. Before the model sees your
prompt, the `UserPromptSubmit` hook adds a block like this one:

~~~text
Emacs context
sent from: src/app.py:40:0-41:15
trace: src/app.py:40,12 · src/models.py:118 · README.md:3 (newest first)
live: `limen context`; `limen --help` lists every command

```
def handler(event):
    return evnt
```
~~~

The next prompt without a change of place carries a single line saying the context stands. The
agent can always ask for more with `limen context` and the other commands, which run against the
same Emacs.

## The command line

`bin/limen` is a POSIX shell script. It encodes the request, sends it to Emacs with
`emacsclient --eval`, and prints the answer. `EMACSCLIENT` names another client binary.

Every call runs against the project of the working directory: Projectile's root when Projectile
is installed, otherwise `project.el`'s, otherwise the directory itself. An agent working in a
project therefore sees that project and nothing else.

Every answer is one JSON envelope:

```json
{"version": 1, "ok": true, "operation": "buffer.read", "result": {...}}
{"version": 1, "ok": false, "operation": "buffer.save", "error": {"code": "conflict", "message": "..."}}
```

The exit status tells the error class apart, so a script can branch on it; the table is in
[Exit status](REFERENCE.md#exit-status). `limen help COMMAND` prints the arguments of any
command, and `limen` alone prints the index.

`limen skill` generates agent instructions from the live registry: each enabled CLI operation,
its command line, whether it reads or writes, and what it does. A disabled operation, such as
`trail.list` while `limen-trail-mode` is off, is left out. While `annotation.show` is enabled, the
instructions add a section on [review threads](#review-threads).

A call made in an hc terminal carries `LIMEN_SESSION`, `HC_TERMINAL_SOCKET` and `HC_TERMINAL_ID`,
and Emacs names the Herdr agent running in that pane the *calling agent*. A call without them, or
from a pane no agent runs in, acts as the user. `annotations reply`, `annotations add`,
`annotations list --mine` and `review start` read it.

`limen eval` evaluates Emacs Lisp, and refuses unless `limen-enable-elisp-eval` is non-nil. It is
never offered over MCP, and `limen skill` lists it only while it is enabled. The switch guards against accidental use: any process that
can reach your Emacs server can evaluate Lisp regardless.

## What an agent can see

Every operation that names a file resolves it to a canonical local path and refuses it unless it
lies below the request's project root. Symlinks are followed before the check, and remote paths
are refused. `limen-project-path-deny-regexps` hides more: each regexp is matched against the
project-relative path, and a match makes the file invisible to every operation, to focus, and to
context sends.

A *virtual buffer* is one that visits no file, such as `*compilation*` or a Magit status. Its
name and mode are listed, but its text and positions stay hidden unless
`limen-readable-virtual-buffer-condition` allows it. The condition takes the forms
`buffer-match-p` understands: a regexp on the name, `(major-mode . MODE)`,
`(derived-mode . MODE)`, a predicate, and `and`, `or` and `not` over those. `t` allows every
virtual buffer of the project. An invalid condition denies access. Emacs's internal buffers, those
whose name starts with a space, are never shown.

`limen-confine-to-project`, on by default, keeps focus, the window list and the trail inside the
requested project: a buffer of another project answers as if nothing were there. Turn it off and
each buffer answers against its own project, which its record names in a `project` field, under
that project's deny patterns.

Focus is the selected window, with one exception. When you type into an agent's terminal, the
selected window shows the terminal, and the place you mean is the buffer you came from. A window
whose major mode derives from one of `limen-focus-terminal-modes` is therefore skipped in favour
of the window used most recently before it.

## Buffers

`limen buffer list` lists the project's file buffers; `--virtual` lists the virtual ones and
`--all` both. Each record carries the name, file, kind, major mode, modified flag, modification
tick and narrowing.

`limen buffer read` returns the live text, including unsaved edits, by path or by `--name`.
`--line` and `--end-line` cut a range, and `--widen` reads past narrowing. The answer carries the
buffer's modification tick; pass it back as `--expected-tick` on a later read and a changed buffer
answers with a conflict instead of text.

`limen buffer save PATH --expected-tick TICK` saves a buffer only when its tick still matches and
the file on disk has not changed underneath it. Anything else is a `conflict` (exit status 6):
Limen never prompts and never overwrites silently.

`limen buffer open PATH` visits a file and shows it in the window already showing it, or in the
selected one. `--line`, `--column` and `--end-line`, or `--start-text` and `--end-text`, place
point and the region.

## Context in one call

`context.get`, which is `limen context`, gathers the sections an agent usually wants:

| Section | From | Holds |
| --- | --- | --- |
| `project` | `limen` | the root |
| `focus` | `limen` | the focused buffer, point, selection, viewport and invisible spans |
| `windows` | `limen` | the file windows of the selected frame |
| `buffers` | `limen` | file and virtual buffers |
| `compilations` | `limen-compile` | compilation buffers and their status |
| `trail` | `limen-trail` | the buffer trail, while `limen-trail-mode` is on |
| `annotations` | `limen-scholia` | the visible annotation sessions, while any is visible |

A section with nothing to say is left out. `--section NAME`, repeated, selects a subset; an
unknown name is an error. Focus reads cached window state and never forces a redisplay. A
virtual buffer that is not readable answers with its name and `redacted: true`.

## The buffer trail

`limen-trail-mode` keeps a list of the buffers you visited, newest first, at most
`limen-trail-buffer-limit` of them. For each it records the places you settled: after
`limen-trail-idle-delay` seconds of idle time point is sampled, and a move of fewer than
`limen-trail-point-distance` lines updates the latest place instead of adding one. An entry keeps
at most `limen-trail-point-limit` places.

Killing a file buffer keeps its entry, frozen to line and column and marked `live: false`, and
visiting the file again resumes it. Virtual entries go with their buffer. Turning the mode off
clears the trail, and so does `M-x limen-trail-clear`.

The trail feeds `limen trail`, the `trail` section of `limen context`, and the `trace:` line of a
[context block](#prompt-hooks). The mode costs no work per command.

## Diagnostics and compilations

`limen diagnostics` merges the Flymake diagnostics already computed with Flycheck's, when
Flycheck is loaded. It never starts a check. `--uri` narrows the list to one file. Lines are
one-based and columns zero-based.

`limen compile list` reports the project's existing `compilation-mode` buffers: name, directory,
status (`running`, `succeeded`, `failed`, `stopped` or `unknown`), exit code, and error, warning
and info counts. A buffer that finished before `limen-compile` loaded reports `unknown`.
`limen compile read BUFFER` returns the last 64 KiB of its output without text properties. Limen
never starts, waits for, or feeds a compilation.

## Annotations

With [scholia](https://github.com/srnnkls/scholia) installed, `limen-scholia` exposes annotation
sessions to agents:

```elisp
(require 'limen-scholia)
```

`limen annotations sessions` lists the sessions, whether each is active, whether it is the global
or project write target, and how many of its files lie in the project. `limen annotations list`
lists the annotations of the sessions visible in the current buffer, or of `--session NAME`,
narrowed by `--path` and capped by `--limit`. `limen annotations export --session NAME` renders a
session through scholia's own formatters, `rustc` by default, or `diff`, `integrate`, `compact` or
`yaml` with `--format`.

Each listed annotation names its `thread`, the root's id, and its review `status`. Three more
commands work on threads by id, a thread's root id or any turn's:

| Command | Does |
| --- | --- |
| `limen annotations show ID [--since ID]` | print the thread in reference form, the named turn marked; `--since` prints only the turns after the one it names |
| `limen annotations reply ID TEXT` | answer the thread or turn; from an agent the turn is the agent's |
| `limen annotations add FILE:LINE[-LINE] TEXT` | root a thread on whole lines of a project file, in `--session`, else the session bound to the calling agent, else the project's; `--agent NAME` names the agent the thread talks to |

`limen annotations list --open` keeps the threads whose last turn is not an agent's, and `--mine`
those bound or sent to the calling agent. In Emacs, `M-x limen-annotation-add` roots a thread on
the region's lines or the current line, reading the session and agent with `C-u`, and
`M-x limen-annotation-reply` answers the turn at point; while `limen-review-mode` is on, the
answer in a thread with an agent is queued for that agent. [Review threads](#review-threads) puts
these together.

While a session is visible, `limen context` gains an `annotations` section, and a context sent to
an agent carries a line such as ``annotations: review (3), perf — `limen annotations list` ``, so
the agent learns the annotations exist without receiving them.

## Diffs

An agent with an MCP route can propose an edit as an Ediff session instead of writing the file.
This is off by default; turn it on, and give launched agents a route, with:

```elisp
(require 'limen-editor)
(setq limen-editor-enable-diffs t
      limen-herdr-mcp t)
```

`diff.open` opens Ediff between the file's buffer and a buffer holding the proposed text, and the
agent's tool call stays open until you finish. Take the hunks you want into the file's buffer with
Ediff; quitting Ediff or killing the proposal buffer ends the call with the outcome `closed`. With
`expected_tick`, the diff opens only while the file's buffer still has that modification tick. `diff.close` and `diff.close-all` let the agent
withdraw its diffs. A diff keeps the agent waiting on Emacs, which is why the operations stay
hidden until you enable them; [edit review](#edit-review) shows edits after they land instead.

## MCP

`limen-mcp` serves sessions over MCP Streamable HTTP on `127.0.0.1`, on a port the system picks.
Each session gets its own route, `http://127.0.0.1:PORT/mcp/ROUTE`, and a bearer token.

Tools are the operations offered on MCP, with dots turned into underscores. The built-in ones are
the [diff operations](#diffs): `diff_open`, `diff_close` and `diff_close-all`; every other
operation is served by the CLI alone. A disabled operation is not listed, and the client is told
when the list changes.

Under Herdr, with `limen-herdr-mcp` set, Codex, Pi and Oh My Pi get their route when they launch;
see [docs/integrations.md](docs/integrations.md#transports). Any other MCP client can be served
from Lisp:

```elisp
(require 'limen-editor)
(require 'limen-compile)
(require 'limen-mcp)

(let* ((session (limen-open-session :provider 'my-client
                                    :project-root "~/src/app"))
       (route (limen-mcp-register-session session)))
  (list (limen-mcp-endpoint route) (limen-mcp-route-token route)))
```

`limen-mcp-unregister-session` closes the route and the session. The server stops when its last
route goes. Request bodies are capped at `limen-mcp-max-request-bytes`.

The loopback address, the unguessable route and token, and project confinement keep one session
out of another's way. They are not a sandbox: any process running as you can reach your Emacs
server already.

## Agents under Herdr

[herdr.el](https://github.com/srnnkls/herdr.el) runs agents in persistent terminal workspaces.
`limen-herdr-mode` plugs Limen into its agent lifecycle for Claude Code, Codex, Pi and Oh My Pi:

```elisp
(require 'limen-herdr)
(limen-herdr-mode 1)
```

When Herdr starts an agent, Limen opens a session rooted at the agent's project and bound to its
terminal, and puts `LIMEN_SESSION` and `LIMEN_PROVIDER` into the terminal's environment. With
`limen-herdr-mcp` set, Codex, Pi and Oh My Pi also get an MCP route for the diff operations:
Codex through `-c mcp_servers.limen...` arguments, Pi and Oh My Pi through `LIMEN_MCP_URL`,
`LIMEN_MCP_TOKEN` and `LIMEN_MCP_SESSION`. Nothing in your global harness configuration changes.
Detaching or stopping the agent closes the session.

`M-x limen-herdr-transient` is the menu for this:

```text
Integration   p push context   s status   h install hooks
Claude Code   a adopt          m auto-adopt
```

`s` shows an agent's integration status: provider, `connected`, `disconnected` or `cli-only`, the
transport and, with an MCP route, its endpoint.

### Adoption and attachment

An agent Herdr runs but Emacs did not launch, such as one started before Emacs or from Herdr's own
terminal, has no session and gets no context. *Adoption* gives it one. `M-x
limen-herdr-claude-adopt`, or `a` in the menu, adopts a Claude Code agent you pick.
`limen-herdr-claude-auto-adopt-mode`, `m` in the menu, adopts every Claude Code agent an hc
terminal runs in a known project, both those running now and those that appear later. `limen-herdr-claude-auto-adopt-predicate` replaces that test.

Automatic adoptions happen one at a time, in idle moments `limen-herdr-claude-adopt-interval`
seconds apart, and open no terminal; `limen-herdr-claude-adopt-quietly` and
`limen-herdr-claude-adopt-attach` change that.

*Attachment* is Emacs showing an adopted agent's terminal. An adopted agent answers its hooks
either way, but two features act only for attached agents by default, because they concern the
agent you are looking at: the context block (`limen-hooks-context-attached-only`) and edit review
(`limen-hooks-review-attached-only`). Set one to nil to cover every agent with a session. The
question inbox draws its line one step further out: `limen-inbox-attached-only` keeps it to
agents Emacs holds a session for, attached or not.

## Sending context

`M-x limen-herdr-push-context`, `p` in the menu, sends the place you are at to an agent on
purpose: the region, or the current line without one, or the marked files in Dired. Herdr's own
message and send commands take the same snapshot when the target agent has a Limen session.

The rendered context of a Herdr message looks like this. A region you selected leads with
`selection:`; the current line taken without one leads with `file:`, or `buffer:` where no file
is visited. Herdr quotes a selected region in the message itself, so a prompt hook carrying the
context names the selection without repeating its text.

~~~text
Emacs context
selection: src/app.py:40:0-41:15
mode: python-mode
defun: handler
symbol: evnt
diagnostics: error at 41:11 undefined name 'evnt'
live: `limen context`

```
   ╭─ app.py:41:15 ─
36 │
37 │ @app.route("/")
38 │ def index():
39 │     return render()
40 ┃ def handler(event):
41 ┃     return evnt▏
42 │
43 │ def other():
44 │     pass
45 │
   ╰─
```
~~~

The header names the file and the range, then what only the editor knows: the mode, the enclosing
definition, the symbol at point, and the diagnostics on the sent lines. The excerpt runs from
`limen-herdr-context-lines-before` lines above to `limen-herdr-context-lines-after` lines below,
numbered, with the sent lines marked `┃` and `limen-herdr-context-point-marker` standing where
point is. Set both line counts to 0 and the sent text goes alone in a fenced block.

A file outside the agent's project is sent with its absolute path, since sending it is your
choice; a file the project's deny patterns match is refused. A buffer that visits no file sends
its name, mode and text. Dired sends a `files:` list of at most `limen-herdr-context-item-limit`
files, and a directory, symlink, unreadable or out-of-project file among the marks refuses the
whole send. Paths inside the project are relative to the agent's working directory.

Where the context goes depends on the agent. A harness with Limen's hooks installed receives it
on its next prompt, when `limen-hooks-mode` is on. Otherwise a function on
`limen-herdr-push-functions` may carry it, and failing that the text is typed into the agent's
terminal. A plain Herdr
message to an agent with hooks carries only your text; the context rides on the hook.

## Prompt hooks

`limen-hooks-mode` makes every prompt you type into an agent's terminal carry Emacs context,
without touching the prompt text:

```elisp
(require 'limen-hooks)
(limen-hooks-mode 1)
```

The hooks live in the harness's own settings: `$CLAUDE_CONFIG_DIR/settings.json` (default
`~/.claude/settings.json`) for Claude Code and `$CODEX_HOME/hooks.json` (default
`~/.codex/hooks.json`) for Codex. Enabling the mode asks once per harness whose settings lack an
event it needs, and installs `limen hook claude` or `limen hook codex` beside your other handlers.
`M-x limen-hooks-install` and `M-x limen-hooks-uninstall` do the same by hand; uninstalling removes
Limen's entries alone. The command installed is `limen-hooks-command` when set, otherwise the
`limen` on `exec-path`, otherwise the package's `bin/limen`.

`limen hook` does nothing unless it runs in an hc terminal (`HC_TERMINAL_ID`) or an agent launched
by Limen (`LIMEN_SESSION`). It gives up after `LIMEN_HOOK_TIMEOUT` seconds, 3 by default, when Emacs is
busy or absent, and it exits 0 without output on any failure, so a prompt is never blocked.

Two events carry context:

- `SessionStart` adds the output of `limen skill`, so the agent learns the commands on every
  start, `/clear` and compaction. After compaction, `/clear` or a resume, `limen-review-mode`
  follows it with the agent's open [review threads](#review-threads).
- `UserPromptSubmit` adds the context block: a `sent from:` line, the extra header lines of other
  modules, a `trace:` line with up to `limen-hooks-recent-limit` trail entries and the lines each
  settled on, the `live:` pointer, and a selected region the message does not quote already, cut
  at `limen-hooks-selection-limit` characters. A message sent from a buffer names where point
  stood when it was sent, or the region it carries; a prompt typed into a terminal names the
  terminal, `(this agent)` when it is the agent's own. Text from subscribed features, such as
  held [herd notices](#herd-notices), follows the block.

The block shrinks when little changed. A prompt whose block equals the last one carries a single
line saying so. One whose block differs only in some header lines carries those lines, names
the ones gone, and names the ones that stand. After `limen-hooks-context-repeat` shortened prompts the whole block goes
again, and a context you sent always goes whole.

The hook finds its session by `LIMEN_SESSION`, then by the hc core and terminal it ran in. A terminal
Emacs never adopted gets nothing, unless `limen-hooks-answer-unattached` is set: then the open
session rooted at the hook's working directory answers for it.

## Edit review

With `limen-hooks-review-edits` on, an agent's edit to a project file opens its diff in Emacs as
soon as the edit lands:

```elisp
(setopt limen-hooks-review-edits t)
```

Set it with `setopt` or Customize: its setter subscribes the review event while
`limen-hooks-mode` is on. A plain `setq` takes effect only when the mode is next enabled.

Limen subscribes `PostToolUse` for the edit tools of every harness: `Edit`, `Write` and
`MultiEdit` for Claude Code, `edit` and `write` for Pi and Oh My Pi. The diff is
`limen-hooks-review-function`, by default a Magit diff of the repository's unstaged changes, so an
agent's edits add up in one buffer; without Magit it is `vc-diff`. It opens per
`limen-hooks-review-display-action`, in a left side window by default, and never takes the
selection. The agent does not wait for it. Codex names no edit tool yet, so its edits are not
reviewed.

## The question inbox

`limen-inbox-mode` lists the questions agents are waiting on in an `Inbox` section at the top of
`herdr-status`:

```elisp
(require 'limen-inbox)
(limen-inbox-mode 1)
```

Claude Code's `AskUserQuestion` enters through `PreToolUse` and leaves through the matching
`PostToolUse`, the agent's next prompt, the end of its turn or session, or the agent's terminal
closing. Codex asks through `request_user_input_async`, which fires no tool hook, so the inbox reads
the question from the transcript when the turn ends; the next prompt clears it, and an entry older
than `limen-inbox-settle-seconds` goes once Herdr no longer reports the agent as blocked.

Each asking agent is a dashboard row, so the dashboard's agent keys act on it, and below it come
its questions, flags and options. By default the inbox only shows them, and you answer in the
agent's terminal. With `limen-inbox-answer` set, the options become lines you answer from the
dashboard:

| Key | On | Does |
| --- | --- | --- |
| `1` … `9` | a question | toggle that option |
| `RET` | an option | toggle it |
| `RET` | a question | open the agent without answering |
| `C-c C-c` | a question | commit its answer and move to the next question |
| `C-c C-d`, `C-c C-k` | a question | choose "Chat about this" and open the agent |
| `n` | a question with previews | edit a note for the option at point |

Answers stay local until you commit, and submitting the whole set asks for confirmation. Keys go
to the terminal one at a time, `limen-inbox-key-delay` seconds apart. With
`limen-inbox-answer-submit-eagerly`, any commit offers to submit once every question has a
committed answer. `limen-inbox-inline-notes` edits notes in a cera field instead of the
minibuffer. `M-x limen-inbox-clear` forgets every pending question.

## Herd notices

A *herd* in herdr.el is a named group of agents that know about each other. `limen-herd-mode`
tells each member what the others do:

```elisp
(require 'limen-herd)
(limen-herd-mode 1)
```

There are four kinds of notice: `online` (a member came up), `prompt` (it started a turn),
`finished` (it ended one) and `exited`. A member receives nothing until it subscribes. Press `N`
in Herdr's herd menu on an agent in `herdr-status` to open `limen-herd-dispatch`: `o`, `p`,
`f` and `x` toggle a kind for the agents at point or in the region; `a`, `n` and `d` set all,
none, or `limen-herd-default-events`; `A`, `N` and `D` do the same for the whole herd at point.
The choice is stored as the label `notify=KIND,...` on the agent's hc terminal, next to
`herd=NAME`, so it lasts as long as the terminal, and an agent can read or change its own with
`hc get $HC_TERMINAL_ID` and `hc label $HC_TERMINAL_ID notify=KIND,...`.

Notices come from Herdr's agent states, so every harness Herdr detects takes part. A member whose
hooks reach Emacs reports the same turns with more detail: a `prompt` notice repeats the first
`limen-herd-prompt-length` characters of the prompt, and a `finished` notice the first
`limen-herd-excerpt-length` characters of the answer. A state change waits
`limen-herd-fallback-delay` seconds for such a hook before it becomes the notice itself.

Notices are never typed into a terminal. They wait and reach the member with its next prompt or tool
call, as hook context the user does not see. Notices never answer notices: a turn started by a prompt that opens with one of
`limen-herd-quiet-prefixes` ends without a `finished` notice.

### Aware workspaces

With `limen-herd-workspace-awareness` set, the agents of every editor workspace know each other
without joining a herd. An agent belongs to the workspace its hc terminal's `ws` label names, or,
without one, the workspace `herdr-workspace-label` gives its directory. Each is told once who else is there, which
other workspaces have agents, and how to reach them; an agent
arriving later gets the same, and the others learn it arrived. `A` in `herdr-status` flips this for
the dashboard's scope: on a project dashboard for that project's workspace alone, on the global one
for every workspace without a setting of its own.

```text
[workspace] Agents here:
  t2       memex-index (claude)
Other workspaces: dotfiles (2 agents), herdr (1 agent).
Reach one: hc send <terminal> "<msg>" (`hc get <terminal>' shows whether
it is busy). Others: limen agents list [--workspace <label>].
Arrivals are announced like this; do not reply.
```

None of this is typed into a terminal. It travels as hook context: a Claude Code agent at work
reads it after its next tool call, any other with its next prompt. The user never sees it, and an
agent without Limen's hooks hears nothing. A notice is handed over only to a hook whose answer
carries it, and once. The workspace and the
herd are two of `limen-herd-audiences`, and the hook and the typed prompt two of
`limen-herd-transports`; a new audience or transport is one more function in either list.

## Working on something

`limen-workon-mode` binds `W` on `herdr-status` to `limen-workon` and `C-w` to
`limen-herdr-project-dispatch`:

```elisp
(setq limen-workon-providers (list my-issues-provider my-scopes-provider))
(limen-workon-mode 1)
```

`W` offers what `limen-workon-providers` list for the project in one completion, grouped by
provider. Limen ships no providers: each is a plist whose `:candidates` answers with items, and an
item says how to get its branch, its prompt and, optionally, what to prepare in its worktree. The
docstring of `limen-workon-providers` has the contract. Candidates are kept per project and
refreshed in the background, so only a project's first `W` waits for them.

The choice gets its branch, a worktree under `limen-workon-worktree-directory` of the main
worktree, and a new agent started there on its prompt through Herdr's launch path, so it has its
Limen session, hooks and name like any other. A new worktree with a mise config is trusted and
`mise install`ed before the agent starts. `C-u W` first opens a menu for the branch base and name,
the harness, model and reasoning effort, and an extra prompt; what it leaves unset comes from the
project settings. Its `s` sends the choice's prompt to the agent at point instead.

`C-w` sets the harness, model and reasoning effort every agent of the dashboard's project starts
with, from `W` or not; `limen-herdr-project-settings` keeps them, and `savehist-mode` keeps that
across sessions. Each harness spells model and effort its own way, which `limen-provider` records.

## Model, context and updated columns

`limen-model-mode` and `limen-usage-mode` fill the model and context columns of `herdr-status`:

```elisp
(require 'limen-model)
(require 'limen-usage)
(limen-model-mode 1)
(limen-usage-mode 1)
```

The model arrives on the session start and on model switches, and the end of a turn reads it and
the reasoning effort from the transcript. `limen-model-prefer` picks the display name or the
identifier. The context figure is what the next request re-sends against the model's window;
`limen-usage-limits` maps model names to windows, `limen-usage-limit` covers the rest, and a count
beyond the window read from the model moves it to the next of `limen-usage-windows`. A window the
harness names, as Claude Code's status line does through linea, stands over all of these; Limen
remembers it per session, and after Emacs restarts it reads it back from the figure the hc
terminal still carries.

`limen-activity-mode` fills the updated column with when each agent last worked: the later of its
last hook and the last record of its transcript. An agent no hook has reached yet is read from the
transcript its harness keeps, so one started earlier still has a time.

```elisp
(require 'limen-activity)
(limen-activity-mode 1)
```

Both answer `herdr-usage-functions`, so the dashboard and the message field's status line read the
same figures, and report them as hc terminal labels for readers outside Emacs, under whatever
`herdr-usage-model-token` and `herdr-usage-context-token` say. Agents that
started before the mode was on get their figures with `M-x limen-model-backfill` and
`M-x limen-usage-backfill`.

## Live memex transcripts

`limen-memex-live-mode` keeps a [memex.el](https://github.com/srnnkls/memex.el) transcript
current while its agent works:

```elisp
(require 'limen-memex)
(limen-memex-live-mode 1)
```

After each prompt, tool call, finished turn and session end, every `memex-session-mode` buffer
showing that conversation is redrawn once the events pause for `limen-memex-live-delay` seconds,
keeping its filters and each window's place. With `limen-memex-live-visible-only`, only views in
a visible window are redrawn. `limen-memex-live-events` picks the events.

## The message field

herdr.el can write a message to an agent in a cera field directly under the region or line it is
about (`herdr-message-read-function` set to `herdr-message-read-field`). `limen-herdr-mode` adds
optional panes around that field, all off by default:

```elisp
(setq limen-message-context t   ; the agent's latest reply above the field
      limen-message-status t    ; model, effort and context window below it
      limen-message-summary t)  ; a one-line recap of the conversation
```

`limen-message-context` shows the agent's latest message, read from its memex session and drawn
as Markdown when lectio is installed. `limen-message-status` adds a line with the model, effort
and context window Herdr reads for the agent, the same the dashboard draws, and the agent's
workspace when it is not yours. `limen-message-summary` asks
a CLI for a recap of up to five recent turns: the commands in `limen-message-backends` are tried
in order, Codex with `limen-message-codex-model` and Claude with `limen-message-claude-model`. The
recap sends conversation text to that model, and may cost API usage; tools, reasoning and your
draft are not sent.

While the field is open:

| Key | Does |
| --- | --- |
| `M-p`, `M-n` | show the agent's previous or next message |
| `C-c C-n` | show more messages at once, cycling `limen-message-message-counts` |
| `C-c C-u` | show your prompts beside the agent's answers |
| `C-c C-v` | show the whole message, or its preview |
| `C-p`, `up` / `C-n`, `down` | on the first or last input line, walk back through messages you sent |
| `C-c C-t` | open the agent's memex transcript beside the buffer |
| `C-c RET` | switch the agent's model |
| `C-c C-e` | set the agent's reasoning effort |
| `C-c C-a` | carry no scholia annotations, or those under point, in the selection, in the buffer or in the session |

With `limen-scholia` loaded and `scholia-mode` on where the field opens, the status line shows
scholia's annotation glyph, drawn like the model and effort glyphs, the session's name unless it
is the default, and the annotations the message carries. They go just above the message and under any quoted
selection, each quoted the way a selection is: the text it marks fenced under an `@` mention of its
file and lines, its note and replies below. Text marked in the agent's own conversation is a
blockquote instead. A message carrying annotations may be left empty:

````text
@src/app.typ:16
```
#set par(justify: false)
```

Too narrow here?

Fixed in the template.
````

The scope you pick carries over to every field after it. `limen-message-annotations` sets the one
a field starts with until you pick one; the default carries none.

The model and effort pickers read their choices from `limen-message-models`, one entry per
provider:

```elisp
(setq limen-message-models
      '((claude :models ("opus" "sonnet" "haiku") :command "/model %s"
                :efforts ("low" "medium" "high") :effort "/effort %s")))
```

`:command` and `:effort` are a format string for the prompt that makes the change, or a function
called with the agent's target and the choice. For Codex, which takes no model by name, set
`:command` to `limen-message-codex-model`: it drives Codex's `/model` menu and asks for the
reasoning level the menu offers. Opening a field while another is open puts the first away and
keeps its draft for the next time you write to that agent.

## Completion in the field

`limen-complete-mode` completes inside a cera field: the message field, and the inbox note field.

```elisp
(require 'limen-complete)
(limen-complete-mode 1)
```

- `@` completes a project file.
- `#` completes an annotation of the visible scholia sessions, as `file:line`.
- `/` completes a skill of the harness the message goes to, with its description. Codex lists its
  own skills through `codex debug prompt-input`; for Claude Code, Pi and Oh My Pi the skill
  directories under the configuration directory and the project are read, the project's skill
  winning a shared name. A skill for Codex lands as `$name` and one for Pi as `/skill:name`.

Text that opens none of the three completes on what the field offers, for a message the messages
sent before. Skills are asked for once Emacs is first idle, so the first completion does not wait;
`M-x limen-complete-forget` drops the cached files and skills. `limen-complete-sources` maps the
opening characters to their functions.

In a Herdr agent terminal, `@` stays the harness's own picker. Behind it, `C-SPC` completes the
reference in the buffer, through Corfu where Corfu is on, and `C-;` in the minibuffer, both offering
what `@` completes in a field: a project file, or a path written from `~`, `/` or `.`. The pick
replaces what was typed behind the `@`; a directory stays open for the next step. Elsewhere in the
terminal both keys keep their usual binding.

In a field and in the terminal, `C-c C-f` reads any file from the home directory on and inserts its
absolute name; in the terminal it is pasted, so the agent's own prompt receives it.
`limen-complete-read-file` also offers the files of one directory, newest first, so a picker over
a folder of your own is a short command bound in `limen-complete-insert-mode-map`:

```elisp
(defun my-insert-download (file)
  (interactive (list (limen-complete-read-file "Download: " "~/Downloads/" "\\.pdf\\'")))
  (limen-complete-insert-file file))
(keymap-set limen-complete-insert-mode-map "C-c C-d" #'my-insert-download)
```

## Review threads

A review thread is a scholia thread held as a conversation with one Herdr agent. Each of your
turns reaches the agent once, typed into its terminal as a reference it can fetch by id, and the
agent's answers come back into the thread.

```elisp
(require 'limen-herdr)
(require 'limen-hooks)
(require 'limen-scholia)
(limen-herdr-mode 1)
(limen-review-mode 1)
```

It needs scholia, herdr.el and [ripgrep](https://github.com/BurntSushi/ripgrep): `rg` on
`exec-path`, or `limen-review-rg-program`, searches the agent's transcript to confirm what was
typed. The transcript popup needs memex.el, the thread composer cera, and lectio renders Markdown
in both where it is installed. `limen-review-mode` subscribes `SessionStart`, `UserPromptSubmit` and
`Stop` and asks to install them for a harness that lacks them.

### Review sessions

`M-x limen-review-start` binds a scholia session, the project's by default, to an agent: a running
one whose harness has Limen's hooks, or a new one it starts. An agent binds itself with
`limen review start`, or names another with `--agent NAME` or a new one with `--harness KIND`.
Binding types nothing. The session stores the agent's herdr name, so an agent restarted under the
same name in another terminal keeps its threads. A root added with `--agent NAME` talks to that
agent instead of the session's.

From then on every send of the session goes to review: scholia's herdr sends, the dashboard's, and
`C-c C-a` in the message field, which then carries none of the annotations itself. A send queues
each user turn not yet queued or typed to the agent and leaves the rest; replying in the thread
composer queues the new turn at once. A queued turn is typed once the agent is idle or done, or has
no status, and Limen knows the agent session in its pane, one turn per prompt. A queued turn
survives a restart of Emacs and is typed once after it.

### The reference form

A turn is typed as references. The first turn of a thread an agent session receives carries the
thread line, the quoted anchor, a line naming the review session, and the turn as `[ID] text`:

```text
[thread 1b4e28ba-2fa1-11d2-883f-0016d3cca427] @src/app.py:40-41
> def load(path):
>     return json.load(open(path))
Review session review; `limen annotations show 1b4e28ba-2fa1-11d2-883f-0016d3cca427` prints the thread.
[1b4e28ba-2fa1-11d2-883f-0016d3cca427] Who closes this file?
```

Later turns carry the thread line, `in reply to [ID]` when they answer a turn other than the
thread's last, and `[ID] text`. `[ID] ` and the turn's first non-blank line form its header, which
the agent's transcript is searched for. The skill tells the agent to quote turns by `[ID]`, fetch a
thread with `limen annotations show ID` and answer with `limen annotations reply ID TEXT`.

### Turn status

| Status | Glyph | Means |
| --- | --- | --- |
| queued | `◷` | waiting to be typed |
| typing | `✎` | being typed |
| typed | `✓` | typed, the transcript not searched since |
| unconfirmed | `?` | the last search missed it, or Emacs stopped while it was typed |
| delivered | `✓✓` | the transcript holds its header in a user prompt |
| working | `⋯` | delivered, and the agent is working on that prompt |
| answered | `↩` | an agent's turn follows it |

The glimpse, `limen annotations show` and the scholia dashboard show these; the glyphs are
scholia's `scholia-thread-status-glyphs`. The transcript is searched on each prompt and turn end of
the agent session, and when a glimpse draws after the transcript changed. A header found only in
tool output, such as the agent's own `annotations show`, does not count.

A typed turn is never typed again on its own. `M-x limen-review-resend` in a thread offers its typed
and unconfirmed turns; it searches every transcript the turn went to once more and queues it again
only when none holds it. A turn typed to an agent is read-only in scholia; a correction is a new
turn.

### Answers

The agent answers with `limen annotations reply ID TEXT`; the turn is the agent's, recorded as
delivered to its session, so it is never typed back. Without a reply, the agent's final answer to a
prompt that carried exactly one turn joins that turn's thread. Turns the agent writes, and roots it
adds with `limen annotations add`, appear in buffers visiting the file without a revert. After
compaction, `/clear` or a resume, the agent's `SessionStart` context lists the reference line of
each of its open threads, those whose last turn is not the agent's.

### Views, popup and composer

scholia draws a thread as its glimpse, steps it out with `C-c C-o` to the thread in place and then a
reading view, and back with `C-c C-b`; its guide describes them. Under `limen-review-mode`:

- Stepping out opens the transcript popup where the reading view cannot slide over the window, and
  `p` in the reading view trades it for the popup: memex's view of the newest agent session the thread reached, narrowed to the prompts that
  carried its turns, with the answers and tool calls after each. `]` steps to the older sessions.
  `limen-review-popup-action` is the `display-buffer` action it is shown with.
- `C-c C-r`, or `r` in the reading view, opens the thread composer: a message field under the
  thread's root with its last `limen-message-thread-turns` turns above it, the agent's ruled orange
  and yours blue. The thread's note is hidden while it is open. Accepting writes the turn and queues
  it; cancelling keeps what you wrote as the thread's draft for the next time.

## Pi and Oh My Pi

Pi and Oh My Pi load extensions, not settings-file hooks. Each release carries both of Limen's
with their package manifest, and each harness's settings name the release
([Installation](README.md#installation)):

- `limen-hooks` translates the harness's events into Limen's hook events and runs `limen hook`,
  so context, the herd, the dashboard columns and edit review work as they do for Claude Code.
- `limen-mcp` connects to the MCP route in `LIMEN_MCP_URL`, when `limen-herdr-mcp` gave the terminal
  one, and mirrors its diff tools as `limen_diff_open`, `limen_diff_close` and
  `limen_diff_close-all`.

An adopted Pi agent has hooks but no MCP route, since the route exists only for a terminal Limen
launched. [docs/integrations.md](docs/integrations.md#pi-and-oh-my-pi) has the details.

## Extending Limen

An operation is a function of its arguments and the request:

```elisp
(limen-register-operation
 "note.count" (lambda (_arguments request)
                (length (directory-files (limen-request-project-root request) nil "\\.org\\'")))
 :description "Count the Org files at the project root."
 :effect 'read
 :interfaces '(mcp))
```

`:parameters` declares arguments as plists with `:name`, `:type`, `:required`, `:description`,
`:enum`, `:items` and `:properties`; calls are validated against them and MCP clients see them as
the tool's input schema. `:enabled-p` hides the operation while it returns nil, and `:deferred`
marks one that answers later through `limen-request-resolve` or `limen-request-reject`.
`bin/limen` has subcommands for the built-in CLI operations only, so an operation of your own
reaches agents with an MCP route through MCP; `:command` names its CLI form in `limen skill` for
when a subcommand exists.

`limen-context-sections` maps section names to functions of the request, and adding an entry
adds a section to `context.get`. `limen-herdr-context-fields-functions` adds header lines to sent
context and context blocks. `limen-herdr-buffer-label-functions` names a buffer in them by what an
agent can look it up as; `limen-memex` names a transcript view `memex session ID`. A feature that reacts to hook events subscribes with
`limen-hooks-subscribe`; [docs/hook-payload.md](docs/hook-payload.md) describes the events and
the call.

## When something looks wrong

Start at the command line and work outwards:

1. `limen focus` from the project: does Emacs answer at all? Exit status 4 means `emacsclient`
   could not reach the server.
2. `limen context`: is the file inside the project root the answer names, and not matched by
   `limen-project-path-deny-regexps`? A virtual buffer answers with `redacted: true` unless
   `limen-readable-virtual-buffer-condition` allows it.
3. `limen skill`: is the operation you expect listed? A missing one is disabled — `trail.list`
   needs `limen-trail-mode`, the diff operations need `limen-editor-enable-diffs`, `annotation.*`
   needs scholia, `elisp.eval` needs `limen-enable-elisp-eval`.
4. `s` in `M-x limen-herdr-transient`: does the agent have a session? `unavailable` means
   it was neither launched with `limen-herdr-mode` on nor adopted; `cli-only` means it was adopted
   without a session.
5. The harness settings: does `settings.json` or `hooks.json` hold `limen hook`? Run
   `M-x limen-hooks-install` for that harness.
6. The hook itself: pipe a payload into it from the agent's terminal,
   `echo '{"hook_event_name":"UserPromptSubmit","prompt":"x"}' | limen hook claude`, and see
   whether a context block comes back. No output means the terminal lacks `LIMEN_SESSION` and
   `HC_TERMINAL_ID`, Emacs took longer than `LIMEN_HOOK_TIMEOUT`, or no session answers for the
   terminal.
7. An attached-only option: the context block and edit review skip agents whose terminal Emacs
   does not show, and the inbox skips agents Emacs holds no session for.
8. A review turn: one left `queued` waits for an agent herdr knows by the bound name, idle or done,
   with an agent session Limen has seen in its pane; one left `typed` or `unconfirmed` was not found
   in the transcript, which needs `rg` on `exec-path`. `M-x limen-review-resend` searches again.

## Where to look next

- [REFERENCE.md](REFERENCE.md) lists every command, option, face, hook, MCP tool and CLI flag.
- [docs/integrations.md](docs/integrations.md) compares the harnesses and describes each
  transport.
- [docs/hook-payload.md](docs/hook-payload.md) specifies the hook events for feature authors.
- The ERT suites (`limen*-tests.el`) show every operation's behaviour, one test per case.
