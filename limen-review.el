;;; limen-review.el --- Review threads with agents -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Sören Nikolaus

;; Author: Sören Nikolaus <soeren@code17.io>
;; Version: 0.1.0
;; Keywords: tools, processes
;; URL: https://github.com/srnnkls/limen
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:

;; Turns a scholia session into a conversation with one herdr agent.
;; A thread's turns reach the agent once each, as references it fetches
;; by id: a turn is queued, typed into the agent's terminal when the
;; agent is idle, and marked delivered once the agent's transcript shows
;; its header in a user prompt.  The agent's answer to a prompt that
;; carried a single thread returns into that thread as an agent turn.
;;
;; Threads and send records live in scholia's session database; this
;; module keeps only what it rebuilds from them and from herdr and hook
;; events: the agents by name, each agent pane's latest receiver session,
;; the turns awaiting delivery, the queue awaiting typing and the prompts
;; awaiting an answer.

;;; Code:

(require 'cl-lib)
(require 'limen)

(defgroup limen-review nil
  "Review threads with agents."
  :group 'limen
  :prefix "limen-review-")

(defcustom limen-review-popup-action nil
  "How a transcript narrowed to a thread is shown, as a `display-buffer' action.
Nil leaves the choice to `display-buffer' and its user options."
  :type 'sexp
  :group 'limen-review)

;;; Domain

(defconst limen-review-turn-statuses
  '(queued typing typed unconfirmed delivered working answered)
  "Every status a turn shows towards one receiver, in lifecycle order.
`queued' holds a review send without a typing mark, `typing' a typing
mark without a typed one, `typed' a typed send the transcript has not
yet been scanned for, `unconfirmed' a typed send the last scan missed or
a typing mark that outlived Emacs, `delivered' a send the transcript
shows, `working' a delivered turn whose agent is working, and `answered'
one an agent turn follows.")

(defun limen-review-turn-status-p (value)
  "Return non-nil when VALUE is one of `limen-review-turn-statuses'."
  (and (memq value limen-review-turn-statuses) t))

(defconst limen-review-send-states '(queued typing typed delivered)
  "The states a review send records, in the order it reaches them.
A send holds the plist field of each state it reached and never loses
one, so its state is the last of these it holds; `unconfirmed' is read
from the store and the last scan, never recorded.")

(defconst limen-review-binding-key "review-agent"
  "Session-table key holding the herdr agent name a session is bound to.")

(cl-defstruct (limen-review-agent (:constructor limen-review--make-agent))
  "A herdr agent as the agent cache last heard of it.
NAME is the durable herdr agent name threads and bindings store.
SERVER is the herdr server key and TERMINAL the terminal id it runs in
now, and STATUS the agent status herdr last reported, or nil for a
terminal without one."
  (name nil :read-only t) server terminal status)

(cl-defstruct (limen-review-receiver (:constructor limen-review--make-receiver))
  "One harness conversation of an agent, the receiver of typed turns.
SESSION-ID is the harness session id and TRANSCRIPT the transcript file
it writes, PROVIDER the harness name its records are classified by."
  (session-id nil :read-only t)
  (transcript nil :read-only t)
  (provider nil :read-only t))

(cl-defstruct (limen-review-delivery (:constructor limen-review--make-delivery))
  "A typing or typed turn awaiting its header in a receiver's transcript.
SESSION is the scholia session and TURN the turn id, SEND-ID the send
the scan confirms, NEEDLE the header as the transcript encodes it, and
TRANSCRIPT the file the typing mark names."
  (session nil :read-only t)
  (turn nil :read-only t)
  (send-id nil :read-only t)
  (needle nil :read-only t)
  (transcript nil :read-only t))

(cl-defstruct (limen-review-queued (:constructor limen-review--make-queued))
  "A turn written with a queued send and not yet typed.
SESSION is the scholia session, FILE the annotated file, ROOT the
thread root id, TURN the turn id, SEND-ID its queued send and AGENT the
herdr agent name it waits for."
  (session nil :read-only t)
  (file nil :read-only t)
  (root nil :read-only t)
  (turn nil :read-only t)
  (send-id nil :read-only t)
  (agent nil :read-only t))

(cl-defstruct (limen-review-prompt (:constructor limen-review--make-prompt))
  "A prompt that carried the header of a single thread's turn.
SESSION-ID and PROMPT-ID key it, SESSION is the scholia session, ROOT
the thread root id and TURN the turn the prompt carried.  REPLIED is
non-nil once the receiver session answered through `annotations reply'
during the prompt, which suppresses ingesting its `Stop'."
  (session-id nil :read-only t)
  (prompt-id nil :read-only t)
  (session nil :read-only t)
  (root nil :read-only t)
  (turn nil :read-only t)
  replied)

(cl-defstruct (limen-review-scan (:constructor limen-review--make-scan))
  "The transcript scan state of one receiver session.
PROCESS is the scan in flight, or nil, and SIZE and MTIME the
transcript's size and modification time when the last scan began."
  process size mtime)

;;; Runtime state

(defvar limen-review--agents (make-hash-table :test #'equal)
  "Agent cache keyed by herdr agent name, each a `limen-review-agent'.")

(defvar limen-review--receivers (make-hash-table :test #'equal)
  "Receiver map from (SERVER . PANE) to its latest `limen-review-receiver'.")

(defvar limen-review--deliveries (make-hash-table :test #'equal)
  "Delivery index from receiver session id to `limen-review-delivery' lists.")

(defvar limen-review--scans (make-hash-table :test #'equal)
  "Scan state from receiver session id to its `limen-review-scan'.")

(defvar limen-review--queue (make-hash-table :test #'equal)
  "Typing queue from herdr agent name to its `limen-review-queued' list.")

(defvar limen-review--prompts (make-hash-table :test #'equal)
  "Open prompts from (SESSION-ID . PROMPT-ID) to their `limen-review-prompt'.")

;;; Agents and receivers

(defun limen-review-agent-named (name)
  "Return the `limen-review-agent' the cache holds for NAME, or nil."
  (ignore name)
  (error "Not implemented"))

(defun limen-review--on-herdr-event (server-key type entry)
  "Update the agent cache and receiver map from herdr's TYPE event.
SERVER-KEY names the server and ENTRY the terminal after the event; a
terminal's `agent_session' seeds the receiver map where no hook event
did."
  (ignore server-key type entry)
  (error "Not implemented"))

(defun limen-review--seed-agents ()
  "Fill the agent cache with one asynchronous agent list per known server."
  (error "Not implemented"))

(defun limen-review--note-receiver (server pane receiver)
  "Record RECEIVER as the latest receiver session of PANE on SERVER."
  (ignore server pane receiver)
  (error "Not implemented"))

(defun limen-review--event-receiver (provider payload)
  "Return the `limen-review-receiver' hook event PAYLOAD from PROVIDER names.
Nil comes back for a payload without a `session_id'."
  (ignore provider payload)
  (error "Not implemented"))

(defun limen-review-receiver (server pane)
  "Return the latest `limen-review-receiver' of PANE on SERVER, or nil.
A pane only herdr reported on gets a receiver whose transcript
`limen-transcript-file' derives."
  (ignore server pane)
  (error "Not implemented"))

(defun limen-review-agent-receiver (agent)
  "Return the current `limen-review-receiver' of calling AGENT, or nil.
AGENT is a `limen-calling-agent'; nil comes back when no receiver
session resolves for its pane."
  (ignore agent)
  (error "Not implemented"))

(defun limen-review-resolve-agent (name)
  "Return the `limen-review-agent' herdr agent NAME runs as now, or nil.
Nil leaves the turns waiting for NAME queued."
  (ignore name)
  (error "Not implemented"))

;;; Bindings

(defun limen-review-binding (session)
  "Return the herdr agent name scholia SESSION is bound to, or nil."
  (ignore session)
  (error "Not implemented"))

(defun limen-review-bind (session name)
  "Bind scholia SESSION to the herdr agent called NAME and return NAME."
  (ignore session name)
  (error "Not implemented"))

(defun limen-review-thread-agent (session root)
  "Return the herdr agent name thread ROOT of SESSION talks to, or nil.
The root's `:review-agent' overrides SESSION's binding."
  (ignore session root)
  (error "Not implemented"))

(defun limen-review--hooked-harness-p (kind)
  "Return non-nil when harness KIND answers limen hooks."
  (ignore kind)
  (error "Not implemented"))

(defun limen-review--start-operation (arguments context)
  "Bind the session ARGUMENTS name to an agent for CONTEXT's caller.
The agent is the one ARGUMENTS name, a new one of the harness they
name, or the calling agent; nothing is typed."
  (ignore arguments context)
  (error "Not implemented"))

;;; Turn status

(defun limen-review-send-state (send)
  "Return the last of `limen-review-send-states' SEND reached.
A send review did not queue returns `legacy'."
  (ignore send)
  (error "Not implemented"))

(defun limen-review-turn-status (turn receiver)
  "Return TURN's status towards RECEIVER, one of `limen-review-turn-statuses'.
Nil comes back for a turn with no send to RECEIVER; a legacy send reads
as delivered."
  (ignore turn receiver)
  (error "Not implemented"))

(defun limen-review-thread-status (turn)
  "Return TURN's status for scholia to draw, or nil to draw none."
  (ignore turn)
  (error "Not implemented"))

;;; Payload

(defun limen-review-needle (turn-id text)
  "Return the transcript needle of turn TURN-ID carrying TEXT.
It is `[TURN-ID] ' and the first non-blank line of TEXT, raw UTF-8 with
only `\"', `\\' and control characters escaped as JSON escapes them."
  (ignore turn-id text)
  (error "Not implemented"))

(defun limen-review--first-delivery-p (session root receiver)
  "Return non-nil when no turn of thread ROOT in SESSION reached RECEIVER."
  (ignore session root receiver)
  (error "Not implemented"))

(defun limen-review-payload (session root turn receiver)
  "Return the text typing TURN of thread ROOT in SESSION to RECEIVER sends.
The thread reference line, the replied-to id when it is not the
thread's last turn, and TURN as a reference; a first delivery adds the
quoted anchor and the line naming SESSION and `limen annotations show'."
  (ignore session root turn receiver)
  (error "Not implemented"))

;;; Queue and typing

(defun limen-review-send (session turns)
  "Queue TURNS of scholia SESSION to their thread's agent.
This is the value of `scholia-review-send-function'.  A turn already
holding a queued send to that agent keeps it."
  (ignore session turns)
  (error "Not implemented"))

(defun limen-review-accept (session file root text)
  "Write TEXT as a turn of thread ROOT on FILE in SESSION, queued.
The turn and its queued send are written in one transaction, and the
turn returned."
  (ignore session file root text)
  (error "Not implemented"))

(defun limen-review--drain (name)
  "Type the queued turns of agent NAME once it is idle or done.
A turn types only while no other turn of NAME is typing."
  (ignore name)
  (error "Not implemented"))

(defun limen-review--type (queued agent receiver)
  "Mark QUEUED typing towards RECEIVER, then type it into AGENT.
The mark naming RECEIVER's session id and transcript is written before
the asynchronous request to AGENT's server."
  (ignore queued agent receiver)
  (error "Not implemented"))

(defun limen-review--typed (queued)
  "Record QUEUED's send as typed and index it for delivery."
  (ignore queued)
  (error "Not implemented"))

(defun limen-review--type-failed (queued condition)
  "Leave QUEUED's send unconfirmed after the typing request failed.
CONDITION is the error the request reported."
  (ignore queued condition)
  (error "Not implemented"))

(defun limen-review--rebuild (session)
  "Rebuild the queue and delivery index of scholia SESSION from its sends.
Only queued sends join the queue; a typing mark without a typed one
indexes as unconfirmed."
  (ignore session)
  (error "Not implemented"))

(defun limen-review-resend (session turn)
  "Scan for TURN of SESSION again and type it only when still absent."
  (ignore session turn)
  (error "Not implemented"))

;;; Delivery

(defun limen-review--user-prompt-line-p (provider line)
  "Return non-nil when transcript LINE of PROVIDER is a user prompt record.
Tool results and other records never count."
  (ignore provider line)
  (error "Not implemented"))

(defun limen-review--scan-due-p (receiver)
  "Return non-nil when RECEIVER's transcript changed since its last scan."
  (ignore receiver)
  (error "Not implemented"))

(defun limen-review-scan (receiver)
  "Scan RECEIVER's transcript for the headers of its indexed turns.
The scan runs as a subprocess, at most one per receiver, and marks
the turns it finds in user prompt records delivered."
  (ignore receiver)
  (error "Not implemented"))

(defun limen-review--mark-delivered (deliveries)
  "Record DELIVERIES delivered and drop them from the index."
  (ignore deliveries)
  (error "Not implemented"))

;;; Ingest

(defun limen-review--prompt-turns (session-id text)
  "Return the indexed turns of receiver SESSION-ID whose header TEXT holds."
  (ignore session-id text)
  (error "Not implemented"))

(defun limen-review--open-prompt (receiver prompt-id text)
  "Open the prompt PROMPT-ID of RECEIVER when TEXT carries one thread.
The first prompt recorded under its key wins."
  (ignore receiver prompt-id text)
  (error "Not implemented"))

(defun limen-review-note-reply (session-id)
  "Mark the latest open prompt of receiver SESSION-ID replied."
  (ignore session-id)
  (error "Not implemented"))

(defun limen-review--ingest (receiver prompt-id answer)
  "Add ANSWER as an agent turn to the thread prompt PROMPT-ID opened.
Nothing is added for a replied prompt, an empty ANSWER, or a prompt
RECEIVER did not open; adding is idempotent per session and prompt."
  (ignore receiver prompt-id answer)
  (error "Not implemented"))

(defun limen-review--open-thread-lines (name)
  "Return the reference lines of agent NAME's open threads."
  (ignore name)
  (error "Not implemented"))

(defun limen-review--on-event (provider payload session context)
  "Handle PROVIDER's hook PAYLOAD for the review feature.
SESSION is the resolved Limen session or nil and CONTEXT the request
context.  `SessionStart', `UserPromptSubmit' and `Stop' update the
receiver map; the last two scan and ingest, and a `SessionStart' after
a compaction, clear or resume returns the open thread lines."
  (ignore provider payload session context)
  (error "Not implemented"))

;;; Views

(defun limen-review-popup-receivers (session root)
  "Return the receivers thread ROOT of SESSION reached, newest first."
  (ignore session root)
  (error "Not implemented"))

(defun limen-review-reply (session root)
  "Open the thread composer for thread ROOT of SESSION.
This is the value of `scholia-thread-reply-function'."
  (ignore session root)
  (error "Not implemented"))

(defun limen-review--redraw (session roots)
  "Reload threads ROOTS of SESSION in every buffer visiting them."
  (ignore session roots)
  (error "Not implemented"))

;;; Activation

(defun limen-review--enable ()
  "Install the review feature's scholia functions, events and caches."
  (error "Not implemented"))

(defun limen-review--disable ()
  "Remove what `limen-review--enable' installed and clear the caches."
  (error "Not implemented"))

(provide 'limen-review)
;;; limen-review.el ends here
