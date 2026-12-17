# limen

*līmen • a threshold*

> From Latin *līmen* ("threshold, doorway"), the sill a house is entered over
>
> Pronunciation: /ˈliː.men/

## About

Limen lets a coding agent read and act on the Emacs session you work in. It keeps a registry of
operations — read a live buffer, save it, read the focus and the windows, list diagnostics and
compilation output, open a diff — and serves them to Claude Code, Codex, Pi and Oh My Pi. Every
harness gets the `limen` command line and its own prompt hooks; Claude Code gets nothing else.
With `limen-herdr-mcp` set, Codex, Pi and Oh My Pi, when Herdr launches them, also get a
per-launch loopback MCP route that serves only the Emacs diff operations, which Pi and Oh My Pi
reach through an extension. No MCP server runs until such a launch asks for one.
Every file an operation reads or writes lies inside the agent's project.

Limen also carries context the other way. With [herdr.el](https://github.com/srnnkls/herdr.el)
running the agents, each prompt you type into an agent's terminal arrives with what Emacs knows:
the file and line you are on, the region you selected, the buffers you visited last. The same
hooks feed an inbox of the questions agents are waiting on, notices between the members of a
herd, the model and context columns of the Herdr dashboard, edit review in Magit, and live
[memex.el](https://github.com/srnnkls/memex.el) transcripts.

With [scholia](https://github.com/srnnkls/scholia), a review session holds annotation threads as
conversations with one agent: each turn you write is typed to the agent once, as a reference it
fetches by id, confirmed from the agent's transcript, and the agent's answers return into the
thread.

Reach for it when agents work on the code you have open and should ask Emacs instead of guessing
from the disk, or when you run several agents under Herdr and want to steer them from Emacs.

## Installation

Limen needs Emacs 29.1 or newer. On Emacs 30 or newer, install it with `use-package`:

```elisp
(use-package limen
  :vc (:url "https://github.com/srnnkls/limen" :rev :newest))
```

On Emacs 29, run `M-x package-vc-install RET https://github.com/srnnkls/limen RET`. On Doom Emacs,
add this to `packages.el`:

```elisp
(package! limen :recipe (:host github :repo "srnnkls/limen"))
```

Agents run the `limen` command, which starts `limen-io` for hooks. Each release carries both for
Linux and macOS; install them with mise:

```sh
mise use -g github:srnnkls/limen
```

The command reaches Emacs through `emacsclient`, so Emacs must run a server: `M-x server-start`,
or `(server-start)` in your init file.

Pi and Oh My Pi load Limen through the two extensions in `extensions/`, which each release carries
with their package manifest. Name the installed release in Pi's `~/.pi/agent/settings.json`:

```json
{ "packages": ["~/.local/share/mise/installs/github-srnnkls-limen/latest"] }
```

and in Oh My Pi's `~/.omp/agent/config.yml`:

```yaml
extensions:
  - ~/.local/share/mise/installs/github-srnnkls-limen/latest
```

`mise where github:srnnkls/limen` prints the release directory when mise installs elsewhere.

The integrations load only when you ask for them: herdr.el for agents in hc terminals,
[cera](https://github.com/srnnkls/cera) for the message field,
[scholia](https://github.com/srnnkls/scholia) for annotations and review threads, memex.el for
transcripts, Magit for edit review, and [ripgrep](https://github.com/BurntSushi/ripgrep) (`rg` on
`exec-path`) for confirming review turns. [Choosing what to load](GUIDE.md#choosing-what-to-load) lists which module
needs which.

## Getting started

The smallest setup gives agents the command line:

```elisp
(require 'limen)
(require 'limen-trail)
(limen-trail-mode 1)
```

Open a file of some project in Emacs, then ask from a shell inside that project:

```console
$ limen focus
{"version":1,"ok":true,"operation":"focus.get","result":{"name":"app.py","kind":"file",...,"point":{"line":40,...}}}

$ limen context --section focus --section trail
{"version":1,"ok":true,"operation":"context.get","result":{"focus":{...},"trail":[...]}}

$ limen buffer read app.py --line 1 --end-line 20
```

Every answer is one JSON envelope, and the project is the one the shell's working directory lies
in. `limen skill` prints a Markdown reference of the operations enabled right now; hand it to an
agent as instructions, or let the prompt hooks do it.

With herdr.el installed, let Limen wire the agents Herdr starts and carry context on every prompt:

```elisp
(require 'limen-herdr)
(require 'limen-hooks)
(limen-herdr-mode 1)
(limen-hooks-mode 1)
```

Enabling `limen-hooks-mode` asks once per harness whether to add `limen hook` to its settings.
Start an agent from `M-x herdr-transient`, select a region in a project file, and type a prompt
into the agent's terminal: the agent receives an `Emacs context` block with the file, the
selected range and the text. [Your first session](GUIDE.md#your-first-session) walks through the
rest.

## Commands

Limen binds no global key. These commands are the entry points:

| Command | Does |
| --- | --- |
| [`limen-herdr-transient`](REFERENCE.md#limen-herdr-transientel) | menu: push context, integration status, install hooks, adopt Claude Code agents |
| [`limen-herdr-push-context`](REFERENCE.md#limen-herdrel) | send the region, point or marked Dired files to an agent |
| [`limen-hooks-install`](REFERENCE.md#limen-hooksel) | add Limen's hooks to a harness's settings |
| [`limen-hooks-uninstall`](REFERENCE.md#limen-hooksel) | remove them |
| [`limen-herdr-claude-adopt`](REFERENCE.md#limen-herdr-claudeel) | take up a Claude Code agent Herdr already runs |
| [`limen-herd-dispatch`](REFERENCE.md#limen-herdel) | choose the herd notices agents receive; `N` in Herdr's herd menu |
| [`limen-trail-clear`](REFERENCE.md#limen-trailel) | forget the buffer trail |
| [`limen-inbox-clear`](REFERENCE.md#limen-inboxel) | forget every pending question |
| [`limen-review-start`](REFERENCE.md#limen-reviewel) | bind a scholia session to a Herdr agent for review |
| [`limen-review-resend`](REFERENCE.md#limen-reviewel) | search for an unconfirmed review turn again and retype it only when absent |
| [`limen-annotation-add`](REFERENCE.md#limen-scholiael), [`limen-annotation-reply`](REFERENCE.md#limen-scholiael) | root a thread on the current lines, or answer the turn at point |
| [`limen-model-backfill`](REFERENCE.md#limen-modelel), [`limen-usage-backfill`](REFERENCE.md#limen-usageel) | fill the dashboard's model and context columns for agents started earlier |

Each feature is a global minor mode: `limen-trail-mode`, `limen-herdr-mode`, `limen-hooks-mode`,
`limen-inbox-mode`, `limen-herd-mode`, `limen-model-mode`, `limen-usage-mode`,
`limen-activity-mode`, `limen-memex-live-mode`, `limen-review-mode`, `limen-complete-mode` and
`limen-herdr-claude-auto-adopt-mode`.

The `limen` command line:

| Command | Does |
| --- | --- |
| [`limen context`](REFERENCE.md#limen-context) | project, focus, windows, buffers, compilations, trail and annotations in one call |
| [`limen focus`](REFERENCE.md#limen-focus) | the buffer, point and selection you are on |
| [`limen buffer`](REFERENCE.md#limen-buffer) | list, read, save and open buffers |
| [`limen trail`](REFERENCE.md#limen-trail) | recently visited buffers |
| [`limen windows`](REFERENCE.md#limen-windows) | the file windows of the selected frame |
| [`limen diagnostics`](REFERENCE.md#limen-diagnostics) | Flymake and Flycheck diagnostics |
| [`limen compile`](REFERENCE.md#limen-compile) | existing compilation buffers |
| [`limen annotations`](REFERENCE.md#limen-annotations) | scholia sessions, annotations and threads: list, show, reply, add, export |
| [`limen review`](REFERENCE.md#limen-review) | bind a scholia session to an agent for review |
| [`limen projects`](REFERENCE.md#limen-projects) | known projects |
| [`limen agents`](REFERENCE.md#limen-agents) | live Herdr agents by workspace, and their herds |
| [`limen skill`](REFERENCE.md#limen-skill) | agent instructions for the enabled operations |
| [`limen hook`](REFERENCE.md#limen-hook) | answer a harness hook from standard input |
| [`limen eval`](REFERENCE.md#limen-eval) | evaluate Emacs Lisp, when enabled |

## Concepts

| Term | Meaning |
| --- | --- |
| *operation* | a named request an agent can make, such as `buffer.read`, served over the CLI, or over MCP for the diff operations |
| *session* | one agent's connection to Emacs, bound to a project root and, under hc, to a terminal |
| *project confinement* | every path an operation reads or writes must lie inside the session's project |
| *focus* | the buffer, point and selection of the selected window, or of the window used before an agent's terminal |
| *trail* | the buffers you visited last, with the lines you settled on |
| *context block* | the `Emacs context` text a prompt hook adds to a prompt |
| *adoption* | Emacs taking up an agent Herdr already runs, which gives it a session |
| *attachment* | Emacs showing the terminal of an adopted agent |
| *subscription* | a feature's claim on hook events, which decides what Limen installs |
| *calling agent* | the Herdr agent whose terminal a `limen` call came from; a call from elsewhere acts as the user |
| *review thread* | a scholia thread whose turns are typed to one Herdr agent and whose answers return into it |
| *turn* | a thread's root or one of its replies, quoted as `[ID] text` |

## Documentation

- [GUIDE.md](GUIDE.md) explains how Limen works and how to set up each feature, starting at
  [How Limen works](GUIDE.md#how-limen-works).
- [REFERENCE.md](REFERENCE.md) lists every command, key, user option, face, hook, MCP tool, CLI
  command, environment variable and exit status.
- [docs/integrations.md](docs/integrations.md) describes what each harness supports and how Limen
  reaches it.
- [docs/hook-payload.md](docs/hook-payload.md) specifies the hook events and how a feature
  subscribes to them.

## Development

```sh
mise install                     # tools, and git hooks through hk
mise run loqui:check             # every check: compile, lint, ERT, extensions, limen-io
mise run test                    # the ERT suites and the extension tests
eask run script test             # the ERT suites
eask run script test-extensions  # the extension tests, under Node
```

`hk.pkl` holds the checks, on top of the [loqui](https://github.com/srnnkls/loqui) Emacs Lisp and
Rust blueprints. A commit runs the fast ones, a push runs all of them, and CI runs
`mise run loqui:check` on Emacs 29.1 and 30.1 on Linux and macOS. The suites in `integration/` exercise
Limen against herdr.el, cera and scholia; they need those packages and their test helpers on
`load-path` and stay out of `mise run test`.

Where the code lives:

- `limen.el`: the operation registry, sessions, project confinement, the built-in
  operations, the CLI dispatcher and the agent skill.
- `limen-editor.el`, `limen-compile.el`, `limen-trail.el`, `limen-scholia.el`: interactive
  diffs, compilation buffers, the buffer trail, annotations.
- `limen-review.el`: review threads: bindings, the typing queue, transcript confirmation and
  answers.
- `limen-mcp.el`: the loopback MCP server that serves the diff operations to Herdr-launched Codex,
  Pi and Oh My Pi agents.
- `limen-provider.el`: what Limen knows about each harness.
- `limen-herdr.el`, `limen-herdr-claude.el`, `limen-herdr-transient.el`: the Herdr bridge,
  Claude Code adoption, the menu.
- `limen-hooks.el`: hook answers, subscriptions, installation, context blocks and edit review.
- `limen-inbox.el`, `limen-herd.el`, `limen-model.el`, `limen-usage.el`, `limen-memex.el`: the
  features built on hook events.
- `limen-message.el`, `limen-complete.el`: the Herdr message field.
- `limen-transcript.el`: reading harness transcripts.
- `bin/limen`: the POSIX shell client.
- `skills/limen`: the agent skill for the `limen` command, imported by
  [Tropos](https://github.com/srnnkls/tropos).
- `extensions/limen-hooks`, `extensions/limen-mcp`: the Pi and Oh My Pi extensions.

## License

GPL-3.0-or-later; see [license](license).
