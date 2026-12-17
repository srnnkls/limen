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
(require 'subr-x)
(require 'limen)
(require 'limen-hooks)
(require 'limen-memex)
(require 'limen-message)
(require 'limen-provider)
(require 'limen-transcript)

(declare-function herdr-agent-list-async "ext:herdr-agent"
                  (callback &optional errback server-key))
(declare-function herdr-server-key "ext:herdr-core" ())
(declare-function herdr-agent-list "ext:herdr-agent" (&optional server-key))
(declare-function herdr-agent-start "ext:herdr-agent"
                  (kind name &rest keys))
(declare-function herdr-agent-session-name "ext:herdr-agent" (session))
(declare-function herdr-agent-session-server "ext:herdr-agent" (session))
(declare-function herdr-agent-session-terminal "ext:herdr-agent" (session))
(declare-function limen-scholia-write-target "limen-scholia" (root))
(declare-function scholia-session-list "ext:scholia-session" ())
(declare-function scholia-session-name-p "ext:scholia-core" (name))
(declare-function scholia-db-set-session-value "ext:scholia-db"
                  (session-file key value))
(declare-function scholia-session-file "ext:scholia-core" (&optional name))
(declare-function scholia-db-files "ext:scholia-db" (session-file))
(declare-function scholia-db-record "ext:scholia-db" (session-file file))
(declare-function scholia-db-record-annotations "ext:scholia-db" (record))
(declare-function scholia-db-annotation-id "ext:scholia-db" (annotation))
(declare-function scholia-db-annotation-author-kind "ext:scholia-db" (annotation))
(declare-function scholia-db-annotation-sends "ext:scholia-db" (annotation))
(declare-function scholia-db-annotation-review-agent "ext:scholia-db" (annotation))
(declare-function scholia-db-session-review-agent "ext:scholia-db" (session-file))
(declare-function scholia-db-make-send "ext:scholia-db" (&rest fields))
(declare-function scholia-db-send-at "ext:scholia-db" (send))
(declare-function scholia-db-send-review-p "ext:scholia-db" (send))
(declare-function scholia-db-send-typing "ext:scholia-db" (send))
(declare-function scholia-db-send-typed "ext:scholia-db" (send))
(declare-function scholia-db-send-delivered "ext:scholia-db" (send))
(declare-function scholia-db-send-dropped "ext:scholia-db" (send))
(declare-function scholia-db-send-session-id "ext:scholia-db" (send))
(declare-function scholia-db-send-id "ext:scholia-db" (send))
(declare-function scholia-db-send-agent "ext:scholia-db" (send))
(declare-function scholia-db-send-transcript "ext:scholia-db" (send))
(declare-function scholia-db-annotation-text "ext:scholia-db" (annotation))
(declare-function scholia-db-add-send-batch "ext:scholia-db" (session-file ids send))
(declare-function scholia-db-add-reply-with-send "ext:scholia-db"
                  (session-file file reply send))
(declare-function scholia-export-turn-payload "ext:scholia-export"
                  (file thread turn &optional introduce))
(declare-function scholia-db-make-id "ext:scholia-db" ())
(declare-function scholia-export-thread-reference "ext:scholia-export" (root file))
(declare-function scholia-db-make-annotation "ext:scholia-db"
                  (id text beg end annotated-text &optional color position reply-to))
(declare-function scholia-db-add-reply "ext:scholia-db" (session-file file reply))
(declare-function scholia-db-update-send "ext:scholia-db"
                  (session-file id send-id &rest fields))
(declare-function scholia-session-default-name "ext:scholia-core" ())
(declare-function herdr-request-async "ext:herdr-core"
                  (method params callback &optional errback timeout))
(declare-function scholia-thread-walk "ext:scholia-thread" (annotations function))
(declare-function scholia-chain-at-point "ext:scholia-core" ())
(declare-function scholia-reload-annotations "ext:scholia-core" (file &optional session))
(declare-function scholia-chain-thread "ext:scholia-core" (chain))
(declare-function scholia-buffer-chains "ext:scholia-overlay" ())
(declare-function scholia-render-chain "ext:scholia-render" (chain))
(declare-function scholia-db-add-agent-turn "ext:scholia-db" (session-file file turn))
(declare-function scholia-db-annotation-set-agent "ext:scholia-db"
                  (annotation agent session-id &optional prompt-id))
(declare-function scholia-db-annotation-add-send "ext:scholia-db" (annotation send))
(declare-function scholia-db-annotation-beg "ext:scholia-db" (annotation))
(declare-function scholia-db-annotation-end "ext:scholia-db" (annotation))
(declare-function scholia-view-hide-thread "ext:scholia-view" (file root-id))
(declare-function scholia-view-show-thread "ext:scholia-view" (file root-id))
(defvar herdr-agent-event-functions)
(defvar herdr-socket-path)
(defvar scholia-session-switch-hook)
(defvar scholia-thread-status-function)
(defvar scholia-review-send-function)
(defvar scholia-thread-reply-function)
(defvar scholia-thread-popup-function)
(defvar limen-review-mode)

(defgroup limen-review nil
  "Review threads with agents."
  :group 'limen
  :prefix "limen-review-")

(defcustom limen-review-popup-action nil
  "How a transcript narrowed to a thread is shown, as a `display-buffer' action.
Nil leaves the choice to `display-buffer' and its user options."
  :type 'sexp
  :group 'limen-review)

(defcustom limen-review-rg-program "rg"
  "The ripgrep program a receiver's transcript is searched with.
Without it, typed turns are never confirmed delivered."
  :type 'string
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
from the store and the last scan, never recorded.  A queued send whose
turn reached its agent through another send records `:dropped' instead
and reads `dropped'.")

(defconst limen-review-binding-key "review-agent"
  "Session-table key holding the herdr agent name a session is bound to.")

(cl-defstruct (limen-review-agent (:constructor limen-review--make-agent))
  "A herdr agent as the agent cache last heard of it.
NAME is the durable herdr agent name threads and bindings store.
SERVER is the herdr server key and TERMINAL the terminal id it runs in
now, STATUS the agent status herdr last reported, or nil for a terminal
without one, and HARNESS the kind of agent it is, such as \"claude\"."
  (name nil :read-only t) server terminal status harness)

(cl-defstruct (limen-review-receiver (:constructor limen-review--make-receiver))
  "One harness conversation of an agent, the receiver of typed turns.
SESSION-ID is the harness session id and TRANSCRIPT the transcript file
it writes, PROVIDER the harness name its records are classified by."
  (session-id nil :read-only t)
  (transcript nil :read-only t)
  (provider nil :read-only t))

(cl-defstruct (limen-review-delivery
               (:constructor limen-review--make-delivery
                             (&key session file root turn text send-id
                                   session-id transcript agent
                                   &aux (header (limen-review--header turn text))
                                   (needle (limen-review--json-escape header)))))
  "A typing or typed turn awaiting its header in a receiver's transcript.
SESSION is the scholia session, FILE the annotated file, ROOT the
thread root id and TURN the turn id, SEND-ID the send the scan confirms
and SESSION-ID the receiver session it was typed to.
HEADER is the turn's header, made from its TEXT, and NEEDLE the header
as the transcript encodes it.  TRANSCRIPT is the file the typing mark
names and AGENT the herdr agent the turn was typed to."
  (session nil :read-only t)
  (file nil :read-only t)
  (root nil :read-only t)
  (turn nil :read-only t)
  (send-id nil :read-only t)
  (session-id nil :read-only t)
  (header nil :read-only t)
  (needle nil :read-only t)
  (transcript nil :read-only t)
  (agent nil :read-only t))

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
SESSION-ID and PROMPT-ID key it, SESSION is the scholia session, FILE
the annotated file, ROOT the thread root id, TURN the turn the prompt
carried and AGENT the herdr agent it was typed to.  REPLIED is non-nil
once the receiver session answered through `annotations reply' during
the prompt, which suppresses ingesting its `Stop'."
  (session-id nil :read-only t)
  (prompt-id nil :read-only t)
  (session nil :read-only t)
  (file nil :read-only t)
  (root nil :read-only t)
  (turn nil :read-only t)
  (agent nil :read-only t)
  replied)

(cl-defstruct (limen-review-scan (:constructor limen-review--make-scan))
  "The transcript scan state of one receiver session.
PROCESS is the scan in flight, or nil, and SIZE and MTIME the
transcript's size and modification time when the last scan began.
AGAIN is the `limen-review-receiver' to scan once more after the scan
in flight, asked for while it ran, and WAITING the functions to call
once the next scan to start ends."
  process size mtime again waiting)

;;; Runtime state

(defvar limen-review--agents (make-hash-table :test #'equal)
  "Agent cache keyed by herdr agent name, each a `limen-review-agent'.")

(defvar limen-review--panes (make-hash-table :test #'equal)
  "Agent name index from (SERVER . PANE) to the herdr agent name it runs.")

(defvar limen-review--receivers (make-hash-table :test #'equal)
  "Receiver map from (SERVER . PANE) to its latest `limen-review-receiver'.
Only hook events feed it; `limen-review--fallbacks' answers for the rest.")

(defvar limen-review--fallbacks (make-hash-table :test #'equal)
  "Receivers herdr reported, from (SERVER . PANE) to (DIRECTORY . RECEIVER).
DIRECTORY is where the agent runs, from which a missing transcript is
derived.")

(defvar limen-review--deliveries (make-hash-table :test #'equal)
  "Delivery index from receiver session id to `limen-review-delivery' lists.")

(defvar limen-review--indexed nil
  "Non-nil once every scholia session's sends went into the delivery index.")

(defvar limen-review--typing (make-hash-table :test #'equal)
  "Sends whose typing request is in flight, by send id.
A typing mark without one, after an errback or a restart, is unconfirmed.")

(defvar limen-review--missed (make-hash-table :test #'equal)
  "Typed sends the last scan of their transcript did not find, by send id.")

(defvar limen-review--scans (make-hash-table :test #'equal)
  "Scan state from receiver session id to its `limen-review-scan'.")

(defvar limen-review--queue (make-hash-table :test #'equal)
  "Typing queue from herdr agent name to its `limen-review-queued' list.")

(defvar limen-review--busy (make-hash-table :test #'equal)
  "Agents that may not be typed to now, from herdr agent name to a state.
`scanning' holds while a resend's receivers are scanned before typing,
`typing' while a typing request is in flight, `ready' once the
agent turned idle or done meanwhile, and `typed' after the request
until the agent turns idle or done again, so each prompt carries one
thread.")

(defvar limen-review--prompts (make-hash-table :test #'equal)
  "Open prompts from receiver session id to `limen-review-prompt's, newest first.")

(defvar limen-review--carried (make-hash-table :test #'equal)
  "Turns the running prompt of their receiver session carries, by send id.
Each is the `limen-review-delivery' a `UserPromptSubmit' carried, kept
until the `Stop' of that receiver session or its next prompt.")

;;; Agents and receivers

(defconst limen-review--events '(("SessionStart") ("UserPromptSubmit") ("Stop"))
  "The hook events whose payload names a pane's latest receiver session.")

(defconst limen-review--gone-events '("finished" "removed" "lost")
  "The herdr events after which a terminal runs no agent.")

(defun limen-review--string (value)
  "Return VALUE when it is a non-empty string, else nil."
  (and (stringp value) (not (string-empty-p value)) value))

(defun limen-review-agent-named (name)
  "Return the `limen-review-agent' the cache holds for NAME, or nil."
  (gethash name limen-review--agents))

(defun limen-review--cached-agent-name (server pane)
  "Return the herdr name of the agent PANE on SERVER runs, or nil.
This is the review feature's member of `limen-calling-agent-functions'."
  (gethash (cons server pane) limen-review--panes))

(defun limen-review--forget-name (name key)
  "Drop agent NAME from the cache when it still runs in the pane KEY names."
  (when-let* ((agent (gethash name limen-review--agents))
              ((equal (cons (limen-review-agent-server agent)
                            (limen-review-agent-terminal agent))
                      key)))
    (remhash name limen-review--agents)))

(defun limen-review--forget-pane (key)
  "Drop the agent and receivers the pane KEY names."
  (when-let* ((name (gethash key limen-review--panes)))
    (limen-review--forget-name name key))
  (dolist (table (list limen-review--panes limen-review--receivers
                       limen-review--fallbacks))
    (remhash key table)))

(defun limen-review--entry-agent (key name entry)
  "Return agent NAME, which herdr ENTRY reports, in the pane KEY names."
  (limen-review--make-agent
   :name name :server (car key) :terminal (cdr key)
   :status (alist-get 'agent_status entry)
   :harness (limen-review--string (alist-get 'agent entry))))

(defconst limen-review--ready-statuses '("idle" "done")
  "The herdr agent statuses in which an agent takes a typed turn.")

(defun limen-review--ready-p (agent)
  "Return non-nil when AGENT takes a typed turn now.
It does when herdr reports it idle or done, or reports no status for
its terminal."
  (let ((status (limen-review--string (limen-review-agent-status agent))))
    (or (null status) (member status limen-review--ready-statuses))))

(defun limen-review--ready-in-p (name key)
  "Return non-nil when the cache holds agent NAME ready in the pane KEY names."
  (when-let* ((agent (limen-review-agent-named name)))
    (and (equal (cons (limen-review-agent-server agent)
                      (limen-review-agent-terminal agent))
                key)
         (limen-review--ready-p agent))))

(defconst limen-review--working-status "working"
  "The herdr agent status of an agent at work on a prompt.")

(defun limen-review--agent-working-p (name)
  "Return non-nil when the agent cache holds agent NAME working."
  (when-let* ((agent (and name (limen-review-agent-named name))))
    (equal (limen-review-agent-status agent) limen-review--working-status)))

(defun limen-review--note-agent (key name entry)
  "Index agent NAME, which herdr ENTRY reports, in the pane KEY names."
  (when-let* ((previous (gethash key limen-review--panes))
              ((not (equal previous name))))
    (limen-review--forget-name previous key))
  (puthash key name limen-review--panes)
  (puthash name (limen-review--entry-agent key name entry) limen-review--agents))

(defun limen-review--entry-fallback (entry)
  "Return the fallback receiver herdr ENTRY's `agent_session' names, or nil.
It is a cons of the directory the agent runs in and a
`limen-review-receiver' whose transcript is the one herdr's labels
name, or nil until `limen-review-receiver' derives it."
  (let ((session (alist-get 'agent_session entry)))
    (when-let* (((listp session))
                (id (limen-review--string (alist-get 'value session)))
                (provider (limen-review--string (or (alist-get 'agent session)
                                                    (alist-get 'agent entry)))))
      (cons (alist-get 'cwd entry)
            (limen-review--make-receiver
             :session-id id :provider (intern provider)
             :transcript (limen-review--string (alist-get 'path session)))))))

(defun limen-review--note-fallback (key entry)
  "Record the receiver herdr ENTRY names as the pane KEY's fallback.
A fallback of the same session keeps its transcript unless ENTRY names one."
  (when-let* ((fallback (limen-review--entry-fallback entry)))
    (let ((receiver (cdr fallback))
          (previous (cdr (gethash key limen-review--fallbacks))))
      (unless (and previous
                   (equal (limen-review-receiver-session-id previous)
                          (limen-review-receiver-session-id receiver))
                   (null (limen-review-receiver-transcript receiver)))
        (puthash key fallback limen-review--fallbacks)))))

(defun limen-review--on-herdr-event (server-key type entry)
  "Update the agent cache and receiver map from herdr's TYPE event.
SERVER-KEY names the server and ENTRY the terminal after the event; a
terminal's `agent_session' seeds the receiver map where no hook event
did.  A restarted terminal drops what its hook events recorded."
  (when-let* ((pane (limen-review--string (alist-get 'terminal_id entry)))
              (key (cons (limen-server-key server-key) pane)))
    (let* ((names (delete-dups
                   (delq nil (list (gethash key limen-review--panes)
                                   (limen-review--string (alist-get 'name entry))))))
           (working (mapcar #'limen-review--agent-working-p names)))
      (if (or (member type limen-review--gone-events)
              (not (alist-get 'agent entry)))
          (limen-review--forget-pane key)
        (when (equal type "restarted")
          (remhash key limen-review--receivers))
        (let* ((name (limen-review--string (alist-get 'name entry)))
               (was-ready (and name (limen-review--ready-in-p name key))))
          (when name
            (limen-review--note-agent key name entry))
          (limen-review--note-fallback key entry)
          (when (and name (not was-ready))
            (limen-review--turned-ready name))))
      (cl-mapc (lambda (name was-working)
                 (unless (eq was-working (limen-review--agent-working-p name))
                   (limen-review--redraw-carried name)))
               names working))))

(defun limen-review--known-servers ()
  "Return the key of herdr's own server and of every open session's server."
  (let ((servers (when (fboundp 'herdr-server-key)
                   (list (limen-server-key (ignore-errors (herdr-server-key)))))))
    (maphash (lambda (session _)
               (unless (limen-session-closed-p session)
                 (push (car (limen-session-location session)) servers)))
             limen--sessions)
    (delete-dups (delq nil servers))))

(defun limen-review--seed-agents ()
  "Fill the agent cache with one asynchronous agent list per known server."
  (when (fboundp 'herdr-agent-list-async)
    (dolist (server (limen-review--known-servers))
      (herdr-agent-list-async
       (lambda (entries)
         (when limen-review-mode
           (dolist (entry entries)
             (limen-review--on-herdr-event server "snapshot" entry))))
       #'ignore server))))

(defun limen-review--note-receiver (server pane receiver)
  "Record RECEIVER as the latest receiver session of PANE on SERVER."
  (puthash (cons server pane) receiver limen-review--receivers))

(defun limen-review--event-receiver (provider payload)
  "Return the `limen-review-receiver' hook event PAYLOAD from PROVIDER names.
Nil comes back for a payload without a `session_id'."
  (when-let* ((id (limen-review--string (alist-get 'session_id payload))))
    (limen-review--make-receiver
     :session-id id :provider (intern provider)
     :transcript (limen-review--string (alist-get 'transcript_path payload)))))

(defun limen-review--fallback-receiver (key)
  "Return the receiver herdr reported for the pane KEY names, or nil.
A transcript missing from herdr's report is derived through
`limen-transcript-file' and kept once found."
  (when-let* ((fallback (gethash key limen-review--fallbacks)))
    (pcase-let ((`(,root . ,receiver) fallback))
      (if (limen-review-receiver-transcript receiver)
          receiver
        (let* ((transcript (limen-transcript-file
                            (limen-review-receiver-provider receiver)
                            (limen-review-receiver-session-id receiver)
                            root))
               (derived (limen-review--make-receiver
                         :session-id (limen-review-receiver-session-id receiver)
                         :provider (limen-review-receiver-provider receiver)
                         :transcript transcript)))
          (when transcript
            (puthash key (cons root derived) limen-review--fallbacks))
          derived)))))

(defun limen-review-receiver (server pane)
  "Return the latest `limen-review-receiver' of PANE on SERVER, or nil.
A pane only herdr reported on gets a receiver whose transcript
`limen-transcript-file' derives."
  (let ((key (cons (limen-server-key server) pane)))
    (or (gethash key limen-review--receivers)
        (limen-review--fallback-receiver key))))

(defun limen-review-agent-receiver (agent)
  "Return the current `limen-review-receiver' of calling AGENT, or nil.
AGENT is a `limen-calling-agent'; nil comes back when no receiver
session resolves for its pane."
  (limen-review-receiver (limen-calling-agent-server agent)
                         (limen-calling-agent-pane agent)))

(defun limen-review-resolve-agent (name)
  "Return the `limen-review-agent' herdr agent NAME runs as now, or nil.
Only the agent cache answers, so typing never waits on herdr; nil
leaves the turns waiting for NAME queued (AD-22)."
  (limen-review-agent-named name))

;;; Bindings

(defun limen-review-binding (session)
  "Return the herdr agent name scholia SESSION is bound to, or nil."
  (scholia-db-session-review-agent (scholia-session-file session)))

(defun limen-review-bind (session name)
  "Bind scholia SESSION to the herdr agent called NAME and return NAME."
  (scholia-db-set-session-value (scholia-session-file session)
                                limen-review-binding-key name))

(defun limen-review-thread-agent (root binding)
  "Return the herdr agent name the thread ROOT heads talks to, or nil.
ROOT's `:review-agent' overrides BINDING, the agent name its session is
bound to."
  (or (scholia-db-annotation-review-agent root) binding))

(defun limen-review--hooked-harness-p (kind)
  "Return non-nil when harness KIND answers the hooks review needs.
KIND is a harness name; one limen has no hook transport for answers none."
  (when-let* ((provider (limen-provider kind))
              ((limen-provider-hook-transport provider)))
    (limen-hooks-installed-p (limen-provider-name provider) limen-review--events)))

(defun limen-review--hooked-harnesses ()
  "Return the names of the harnesses answering the hooks review needs."
  (seq-filter #'limen-review--hooked-harness-p
              (mapcar (lambda (provider) (symbol-name (limen-provider-name provider)))
                      (limen-providers-with #'limen-provider-hook-transport))))

(defun limen-review--listed-agents ()
  "Return every agent the known herdr servers run, asking each at once.
Only a command or a `limen' call may wait on herdr like this."
  (when (progn (require 'herdr nil t) (fboundp 'herdr-agent-list))
    (mapcan (lambda (server)
              (delq nil
                    (mapcar (lambda (entry)
                              (when-let* ((name (limen-review--string
                                                 (alist-get 'name entry)))
                                          (pane (limen-review--string
                                                 (alist-get 'terminal_id entry))))
                                (limen-review--entry-agent (cons server pane)
                                                           name entry)))
                            (condition-case nil
                                (herdr-agent-list server)
                              (herdr-error nil)))))
            (limen-review--known-servers))))

(defun limen-review--find-agent (name)
  "Return the `limen-review-agent' herdr runs as NAME, or nil.
The agent cache answers first, else the known herdr servers are asked."
  (or (limen-review-agent-named name)
      (seq-find (lambda (agent) (equal (limen-review-agent-name agent) name))
                (limen-review--listed-agents))))

(defun limen-review--refuse-unhooked (harness)
  "Signal `limen-operation-failed' unless HARNESS answers limen hooks."
  (unless (and harness (limen-review--hooked-harness-p harness))
    (signal 'limen-operation-failed
            (list (format "Harness %s answers no limen hooks; install them first"
                          (or harness "unknown"))))))

(defun limen-review--new-agent-name (session)
  "Return the herdr name to ask for an agent reviewing SESSION."
  (let ((name (replace-regexp-in-string "[^a-z0-9_-]+" "-" (downcase session))))
    (string-trim-right
     (truncate-string-to-width (concat "review-" (string-trim name "-" "-")) 32)
     "-")))

(defun limen-review--start-agent (harness session root)
  "Start a new agent of HARNESS reviewing SESSION in ROOT and return it."
  (limen-review--refuse-unhooked harness)
  (unless (progn (require 'herdr nil t) (fboundp 'herdr-agent-start))
    (signal 'limen-operation-failed '("Starting an agent needs herdr.el")))
  (let ((started (condition-case condition
                     (herdr-agent-start harness (limen-review--new-agent-name session)
                                        :project-root root :wait nil)
                   (herdr-error
                    (signal 'limen-operation-failed
                            (list (format "Cannot start %s: %s" harness
                                          (error-message-string condition))))))))
    (limen-review--make-agent :name (herdr-agent-session-name started)
                              :server (herdr-agent-session-server started)
                              :terminal (herdr-agent-session-terminal started)
                              :harness harness)))

(defun limen-review--running-agent (name)
  "Return the running agent NAME, refusing one whose harness has no hooks."
  (let ((agent (or (limen-review--find-agent name)
                   (signal 'limen-invalid-arguments
                           (list (format "Unknown agent %s" name))))))
    (limen-review--refuse-unhooked (limen-review-agent-harness agent))
    agent))

(defun limen-review--start-operation (arguments context)
  "Bind the session ARGUMENTS name to an agent for CONTEXT's caller.
The agent is the one ARGUMENTS name, a new one of the harness they
name, or the calling agent; nothing is typed.  The session defaults to
the project's write target."
  (let* ((root (limen-request-project-root context))
         (name (alist-get 'agent arguments))
         (harness (alist-get 'harness arguments))
         (session (or (alist-get 'session arguments)
                      (limen-scholia-write-target root))))
    (when (and name harness)
      (signal 'limen-invalid-arguments '("Name an agent or a harness, not both")))
    (unless (scholia-session-name-p session)
      (signal 'limen-invalid-arguments (list (format "Invalid session %s" session))))
    (let ((agent (if harness
                     (limen-review--start-agent harness session root)
                   (limen-review--running-agent
                    (or name
                        (when-let* ((caller (limen-request-calling-agent context)))
                          (limen-calling-agent-name caller))
                        (signal 'limen-invalid-arguments
                                '("Name an agent or a harness, or call from an agent")))))))
      (limen-review-bind session (limen-review-agent-name agent))
      `((session . ,session)
        (agent (name . ,(limen-review-agent-name agent))
               (server . ,(limen-review-agent-server agent))
               (terminal . ,(limen-review-agent-terminal agent)))
        (created . ,(if harness t :json-false))))))

(defun limen-review--read-start ()
  "Read the session and the agent or harness `limen-review-start' binds."
  (require 'limen-scholia)
  (let* ((default (limen-scholia-write-target (limen--project-root default-directory)))
         (session (completing-read (format-prompt "Session" default)
                                   (scholia-session-list) nil nil nil nil default))
         (choices (append
                   (mapcar (lambda (agent)
                             (cons (limen-review-agent-name agent)
                                   (list (limen-review-agent-name agent) nil)))
                           (seq-filter (lambda (agent)
                                         (limen-review--hooked-harness-p
                                          (limen-review-agent-harness agent)))
                                       (limen-review--listed-agents)))
                   (mapcar (lambda (harness)
                             (cons (format "new %s agent" harness) (list nil harness)))
                           (limen-review--hooked-harnesses))))
         (choice (cdr (assoc (completing-read "Agent: " choices nil t) choices))))
    (cons session choice)))

;;;###autoload
(defun limen-review-start (session &optional agent harness)
  "Bind scholia SESSION to herdr AGENT, or to a new agent of HARNESS.
The binding is made through `review.start'; nothing is typed, and
`limen-review-mode' is turned on.  Interactively, the session defaults
to the project's, and the agent is one running a hooked harness or a
new one."
  (interactive (limen-review--read-start))
  (let ((result (limen-review--start-operation
                 `((session . ,session)
                   ,@(and agent `((agent . ,agent)))
                   ,@(and harness `((harness . ,harness))))
                 (limen-make-request
                  :project-root (limen--project-root default-directory)))))
    (unless limen-review-mode
      (limen-review-mode 1))
    (message "Session %s reviews with %s" session
             (alist-get 'name (alist-get 'agent result)))
    result))

;;; Turn status

(defun limen-review-threads (annotations)
  "Return the threads ANNOTATIONS form, each its turns with the root first.
The turns follow in the order `scholia-thread-walk' visits them."
  (let (threads)
    (scholia-thread-walk annotations
                         (lambda (turn depth)
                           (if (zerop depth)
                               (push (list turn) threads)
                             (push turn (car threads)))))
    (nreverse (mapcar #'reverse threads))))

(defun limen-review-send-state (send)
  "Return the last of `limen-review-send-states' SEND reached.
A send review did not queue returns `legacy', and a dropped one
`dropped'."
  (cond ((not (scholia-db-send-review-p send)) 'legacy)
        ((scholia-db-send-dropped send) 'dropped)
        ((scholia-db-send-delivered send) 'delivered)
        ((scholia-db-send-typed send) 'typed)
        ((scholia-db-send-typing send) 'typing)
        (t 'queued)))

(defun limen-review-delivered-send (name receiver)
  "Return a review send of a turn agent NAME wrote from RECEIVER.
The turn reached its own receiver session as it was written, so the
send holds every state at once and is never typed back."
  (let* ((send (scholia-db-make-send
                :kind 'agent :agent name
                :session-id (limen-review-receiver-session-id receiver)
                :transcript (limen-review-receiver-transcript receiver)))
         (at (scholia-db-send-at send)))
    (append send (list :queued at :typing at :typed at :delivered at))))

(defun limen-review--send-to-p (send receiver)
  "Return non-nil when SEND goes to the receiver session id RECEIVER.
Nil RECEIVER takes every send.  A send naming no receiver session goes
to any: a queued one types to whichever session its agent runs then."
  (or (null receiver)
      (member (scholia-db-send-session-id send) (list nil receiver))))

(defun limen-review--send-status (send)
  "Return the turn status SEND alone gives, a legacy send being delivered.
A typing mark is `typing' only while its request is in flight and a
typed send `typed' only until a scan misses it; either is
`unconfirmed' otherwise (FR-9, TR-3)."
  (let ((id (scholia-db-send-id send)))
    (pcase (limen-review-send-state send)
      ('legacy 'delivered)
      ('typing (if (gethash id limen-review--typing) 'typing 'unconfirmed))
      ('typed (if (gethash id limen-review--missed) 'unconfirmed 'typed))
      (state state))))

(defun limen-review--working-p (send)
  "Return non-nil when SEND's agent works on the prompt that carried it."
  (and (gethash (scholia-db-send-id send) limen-review--carried)
       (limen-review--agent-working-p (scholia-db-send-agent send))))

(defun limen-review--agent-turn-p (turn)
  "Return non-nil when an agent wrote TURN."
  (eq (scholia-db-annotation-author-kind turn) 'agent))

(defun limen-review-turn-status (turn receiver &optional later)
  "Return TURN's status towards RECEIVER, one of `limen-review-turn-statuses'.
RECEIVER is a receiver session id, or nil for every receiver, and LATER
the turns following TURN in its thread; an agent turn among them makes
TURN `answered'.  A delivered turn the running prompt of its receiver
session carries is `working' while the agent cache holds its agent
working.  Nil comes back for an agent's turn and for a turn with no send
to RECEIVER; a legacy send reads as delivered, a dropped one not at all,
and of several sends the furthest along counts."
  (unless (limen-review--agent-turn-p turn)
    (when-let* ((sends (seq-filter (lambda (send)
                                     (and (limen-review--send-to-p send receiver)
                                          (not (eq (limen-review-send-state send)
                                                   'dropped))))
                                   (scholia-db-annotation-sends turn)))
                (statuses (mapcar #'limen-review--send-status sends)))
      (cond ((seq-some #'limen-review--agent-turn-p later) 'answered)
            ((and (memq 'delivered statuses)
                  (seq-some #'limen-review--working-p sends))
             'working)
            (t (seq-find (lambda (status) (memq status statuses))
                         (reverse limen-review-turn-statuses)))))))

(defun limen-review--locate (session id)
  "Return the file, thread and turn of turn ID in scholia SESSION's store.
The value is a list (FILE THREAD TURN), THREAD the thread's turns with
the root first; nil comes back when SESSION stores no turn ID."
  (let ((session-file (scholia-session-file session)))
    (catch 'found
      (dolist (file (scholia-db-files session-file))
        (dolist (thread (limen-review-threads
                         (limen-review--stored-turns session-file file)))
          (when-let* ((turn (limen-review--turn-in thread id)))
            (throw 'found (list file thread turn)))))
      nil)))

(defun limen-review--later-turns (session id)
  "Return the turns after turn ID in its thread of scholia SESSION's store."
  (pcase-let ((`(,_file ,thread ,turn) (limen-review--locate session id)))
    (cdr (memq turn thread))))

(defun limen-review-thread-status (session turn)
  "Return TURN's status in scholia SESSION for scholia to draw, or nil.
This is the value of `scholia-thread-status-function' while
`limen-review-mode' is on; the status is towards every receiver, the
thread read from SESSION's store only for a user turn that was sent.  A
receiver awaiting the turn has its transcript scanned again when it
changed since the last scan (FR-8)."
  (when (and (scholia-db-annotation-sends turn)
             (not (limen-review--agent-turn-p turn)))
    (dolist (send (scholia-db-annotation-sends turn))
      (when-let* (((memq (limen-review-send-state send) '(typing typed)))
                  (receiver (scholia-db-send-session-id send)))
        (limen-review--rescan receiver)))
    (limen-review-turn-status
     turn nil (limen-review--later-turns
               session (scholia-db-annotation-id turn)))))

;;; Payload

(defun limen-review--header (turn-id text)
  "Return the header of turn TURN-ID carrying TEXT.
It is `[TURN-ID] ' and the first non-blank line of TEXT, the first line
of the turn's reference and so of every payload typing it (AD-1)."
  (string-trim-right
   (format "[%s] %s" turn-id
           (car (split-string (string-trim (or text "")) "\n")))))

(defun limen-review--json-escape (text)
  "Return TEXT as a JSON string holds it, without the quotes.
Only `\"', `\\' and control characters are escaped, as every harness
escapes them in its transcript; everything else stays raw (TR-4)."
  (mapconcat (lambda (char)
               (pcase char
                 (?\" "\\\"")
                 (?\\ "\\\\")
                 (?\b "\\b")
                 (?\f "\\f")
                 (?\n "\\n")
                 (?\r "\\r")
                 (?\t "\\t")
                 ((pred (> #x20)) (format "\\u%04x" char))
                 (_ (string char))))
             text ""))

(defun limen-review-needle (turn-id text)
  "Return the transcript needle of turn TURN-ID carrying TEXT.
It is `[TURN-ID] ' and the first non-blank line of TEXT, raw UTF-8 with
only `\"', `\\' and control characters escaped as JSON escapes them."
  (limen-review--json-escape (limen-review--header turn-id text)))

(defun limen-review--first-delivery-p (thread receiver &optional send-id)
  "Return non-nil when no turn of THREAD was sent to RECEIVER yet.
THREAD is the thread's turns and RECEIVER a `limen-review-receiver';
the send SEND-ID, the one being typed, does not count."
  (let ((id (limen-review-receiver-session-id receiver)))
    (not (seq-some (lambda (turn)
                     (seq-some (lambda (send)
                                 (and (equal (scholia-db-send-session-id send) id)
                                      (not (equal (scholia-db-send-id send) send-id))))
                               (scholia-db-annotation-sends turn)))
                   thread))))

(defun limen-review-payload (session file thread turn receiver &optional send-id)
  "Return the text typing TURN of THREAD in FILE of SESSION to RECEIVER sends.
THREAD is the thread's turns, the root first, and RECEIVER a
`limen-review-receiver'.  The text holds the thread reference line, the
replied-to id when it is not the thread's last turn, and TURN as a
reference; when no send of THREAD but SEND-ID reached RECEIVER, it adds
the quoted anchor and the line naming SESSION and `limen annotations
show'."
  (scholia-export-turn-payload
   file thread turn
   (and (limen-review--first-delivery-p thread receiver send-id) session)))

;;; Queue and typing

(defun limen-review--turn-in (thread id)
  "Return the turn of THREAD carrying ID, or nil."
  (seq-find (lambda (turn) (equal (scholia-db-annotation-id turn) id)) thread))

(defun limen-review--stored-turns (session-file file)
  "Return the turns SESSION-FILE stores for FILE."
  (when-let* ((record (scholia-db-record session-file file)))
    (scholia-db-record-annotations record)))

(defun limen-review--queued-send (name)
  "Return a review send queuing a turn for the herdr agent NAME."
  (let ((send (scholia-db-make-send :kind 'agent :agent name)))
    (append send (list :queued (scholia-db-send-at send)))))

(defun limen-review--agent-send (turn name)
  "Return the review send TURN holds for the herdr agent NAME, or nil."
  (seq-find (lambda (send)
              (and (scholia-db-send-review-p send)
                   (equal (scholia-db-send-agent send) name)))
            (scholia-db-annotation-sends turn)))

(defun limen-review--queue-turn (session file thread turn binding)
  "Write a queued send of TURN, of THREAD in FILE, for its thread's agent.
SESSION is the scholia session and BINDING the agent name it is bound
to.  TURN is written with its send when SESSION does not store it yet;
one already holding a review send for that agent keeps it.  Return the
`limen-review-queued' written, or nil."
  (let* ((session-file (scholia-session-file session))
         (root (car thread))
         (name (limen-review-thread-agent root binding))
         (id (scholia-db-annotation-id turn))
         (stored (limen-review--turn-in
                  (limen-review--stored-turns session-file file) id)))
    (when (and name (not (and stored (limen-review--agent-send stored name))))
      (let ((send (limen-review--queued-send name)))
        (if stored
            (scholia-db-add-send-batch session-file (list id) send)
          (scholia-db-add-reply-with-send session-file file turn send))
        (limen-review--make-queued :session session :file file
                                   :root (scholia-db-annotation-id root) :turn id
                                   :send-id (scholia-db-send-id send) :agent name)))))

(defun limen-review--entry-threads (session-file file turns)
  "Return the threads of FILE's turns in SESSION-FILE with TURNS among them.
A turn of TURNS the store does not hold yet joins the stored ones."
  (let* ((stored (limen-review--stored-turns session-file file))
         (ids (mapcar #'scholia-db-annotation-id stored)))
    (limen-review-threads
     (append stored (seq-remove (lambda (turn)
                                  (member (scholia-db-annotation-id turn) ids))
                                turns)))))

(defun limen-review-send (session entries)
  "Queue the turns ENTRIES select of scholia SESSION for their thread's agent.
This is the value of `scholia-review-send-function': ENTRIES are files
consed onto the user turns `scholia-thread-select-send' selected.  A
turn already holding a review send to its agent keeps it, so a turn
selected twice is queued once (AD-17).  The turns written join their
agent's queue and type once it takes them.  Return the
`limen-review-queued' turns written."
  (let ((session-file (scholia-session-file session))
        (binding (limen-review-binding session))
        queued)
    (pcase-dolist (`(,file . ,turns) entries)
      (when file
        (let ((threads (limen-review--entry-threads session-file file turns)))
          (dolist (turn turns)
            (let ((id (scholia-db-annotation-id turn)))
              (when-let* (((not (limen-review--agent-turn-p turn)))
                          (thread (seq-find (lambda (thread)
                                              (limen-review--turn-in thread id))
                                            threads))
                          (written (limen-review--queue-turn
                                    session file thread turn binding)))
                (push written queued)))))))
    (setq queued (nreverse queued))
    (limen-review--queue-all queued)
    queued))

(defconst limen-review--typing-timeout 90
  "Seconds a typing request waits for herdr.
It stays above the 60 s herdr-core holds a send while a person's draft
is unsent.")

(defun limen-review--timestamp ()
  "Return the moment this is called, as the ISO-8601 string sends record."
  (format-time-string "%FT%T%z"))

(defun limen-review--enqueue (queued)
  "Add QUEUED to its agent's queue unless its send waits there already."
  (let* ((name (limen-review-queued-agent queued))
         (waiting (gethash name limen-review--queue)))
    (unless (seq-find (lambda (other)
                        (equal (limen-review-queued-send-id other)
                               (limen-review-queued-send-id queued)))
                      waiting)
      (puthash name (append waiting (list queued)) limen-review--queue))))

(defun limen-review--queue-all (queued)
  "Add every QUEUED turn to its agent's queue and type where it may."
  (mapc #'limen-review--enqueue queued)
  (mapc #'limen-review--drain
        (delete-dups (mapcar #'limen-review-queued-agent queued))))

(defun limen-review--thread (session file root)
  "Return the turns of thread ROOT on FILE in SESSION's store, root first.
Signal `limen-invalid-arguments' when there is no such thread."
  (or (seq-find (lambda (thread)
                  (equal (scholia-db-annotation-id (car thread)) root))
                (limen-review-threads
                 (limen-review--stored-turns (scholia-session-file session) file)))
      (signal 'limen-invalid-arguments
              (list (format "Unknown thread %s" root)))))

(defun limen-review-accept (session file root text)
  "Write TEXT as the user's turn of thread ROOT on FILE in SESSION, queued.
ROOT is the thread root's id, and the turn answers the thread's last
turn.  The turn and its queued send for the thread's agent, the root's
`:review-agent' or else SESSION's binding, are written in one
transaction, and the turn is typed once the agent takes it (FR-7); a
thread without an agent stores the turn alone.  Return the turn as
stored."
  (let* ((session-file (scholia-session-file session))
         (thread (limen-review--thread session file root))
         (reply (scholia-db-make-annotation
                 (scholia-db-make-id) text nil nil nil nil nil
                 (scholia-db-annotation-id (car (last thread)))))
         (name (limen-review-thread-agent (car thread) (limen-review-binding session))))
    (if (not name)
        (progn (scholia-db-add-reply session-file file reply)
               reply)
      (let* ((send (limen-review--queued-send name))
             (stored (scholia-db-add-reply-with-send session-file file reply send)))
        (limen-review--queue-all
         (list (limen-review--make-queued
                :session session :file file :root root
                :turn (scholia-db-annotation-id stored)
                :send-id (scholia-db-send-id send) :agent name)))
        stored))))

(defun limen-review--drain (name)
  "Type the next queued turn of agent NAME when it takes one.
It does when no typing of NAME is in flight or awaiting its prompt, the
agent cache knows NAME idle, done or without status, and its pane has
a receiver session; otherwise the turns stay queued.  A turn whose send
is no longer queued in the store is passed over."
  (when-let* (((not (gethash name limen-review--busy)))
              ((fboundp 'herdr-request-async))
              (agent (limen-review-resolve-agent name))
              ((limen-review--ready-p agent))
              (receiver (limen-review-receiver (limen-review-agent-server agent)
                                               (limen-review-agent-terminal agent))))
    (while (and (gethash name limen-review--queue)
                (not (gethash name limen-review--busy)))
      (let ((queued (pop (gethash name limen-review--queue))))
        (with-demoted-errors "Cannot type a review turn: %S"
          (limen-review--type queued agent receiver))))))

(defun limen-review--turned-ready (name)
  "Let agent NAME, which just turned idle or done, type its next turn.
A typing request still in flight lets it type once the request ends,
and a resend's scan before typing once that scan ends."
  (when (limen-review--ready-p (limen-review-agent-named name))
    (pcase (gethash name limen-review--busy)
      ('typing (puthash name 'ready limen-review--busy))
      ((or 'ready 'scanning) nil)
      (_ (remhash name limen-review--busy)
         (limen-review--drain name)))))

(defun limen-review--settle (name typed)
  "End the typing request of agent NAME, TYPED when herdr took the text.
The next turn types at once when the agent turned idle or done during
the request, or after a TYPED turn when herdr reports no status for it;
a request that failed while the agent is idle or done frees it for the
next turn queued or rebuilt, without typing one at once; otherwise it
waits until the agent turns idle or done again, so the prompt the
request began carries one thread."
  (let ((agent (limen-review-resolve-agent name)))
    (cond ((eq (gethash name limen-review--busy) 'ready)
           (remhash name limen-review--busy)
           (limen-review--drain name))
          ((or (null agent)
               (null (limen-review--string (limen-review-agent-status agent))))
           (remhash name limen-review--busy)
           (when typed
             (limen-review--drain name)))
          ((and (not typed) (limen-review--ready-p agent))
           (remhash name limen-review--busy))
          (t (puthash name 'typed limen-review--busy)))))

(defun limen-review--stored-send (thread id send-id)
  "Return the send SEND-ID of the turn ID among THREAD's turns, or nil."
  (when-let* ((turn (limen-review--turn-in thread id)))
    (seq-find (lambda (send) (equal (scholia-db-send-id send) send-id))
              (scholia-db-annotation-sends turn))))

(defun limen-review--type (queued agent receiver &optional scanned)
  "Type QUEUED into AGENT, marked typing towards RECEIVER first.
AGENT is a `limen-review-agent' and RECEIVER the
`limen-review-receiver' of its pane.  The payload is rendered against
RECEIVER, the typing mark naming its session id and transcript is
written and the turn joins the delivery index, and only then is the
asynchronous request sent to AGENT's server (AD-3, AD-23).  Nothing is
typed for a send the store no longer holds queued, and a send whose
turn another send to AGENT delivered is dropped.  A resend, whose turn
holds another send to AGENT typing or typed, first has those sends'
receivers scanned again with AGENT held busy, and types only when
called back with SCANNED non-nil (FR-9).  Return non-nil when the
request was sent."
  (pcase-let* (((cl-struct limen-review-queued session file turn send-id
                           (agent name))
                queued)
               (session-file (scholia-session-file session))
               (thread (seq-find (lambda (thread) (limen-review--turn-in thread turn))
                                 (limen-review-threads
                                  (limen-review--stored-turns session-file file))))
               (send (limen-review--stored-send thread turn send-id))
               (states (mapcar #'limen-review-send-state
                               (seq-remove (lambda (other)
                                             (equal (scholia-db-send-id other) send-id))
                                           (limen-review--agent-sends
                                            (limen-review--turn-in thread turn) name)))))
    (cond ((not (and send (eq (limen-review-send-state send) 'queued))) nil)
          ((memq 'delivered states)
           (scholia-db-update-send session-file turn send-id
                                   :dropped (limen-review--timestamp))
           nil)
          ((and (not scanned) (or (memq 'typing states) (memq 'typed states)))
           (puthash name 'scanning limen-review--busy)
           (limen-review--scan-sent (limen-review--turn-in thread turn) name
                                    (lambda () (limen-review--scanned queued agent receiver)))
           nil)
          (t
           (let ((text (limen-review-payload session file thread
                                             (limen-review--turn-in thread turn)
                                             receiver send-id)))
             (when-let* ((marked (scholia-db-update-send
                                  session-file turn send-id
                                  :typing (limen-review--timestamp) :agent name
                                  :session-id (limen-review-receiver-session-id receiver)
                                  :transcript (limen-review-receiver-transcript receiver))))
               (when-let* ((delivery (limen-review--awaiting
                                      session file (car thread)
                                      (limen-review--turn-in thread turn) marked)))
                 (limen-review--index-add delivery))
               (puthash name 'typing limen-review--busy)
               (puthash send-id t limen-review--typing)
               (limen-review--redraw-threads
                (list (limen-review--queued-thread queued)))
               (let ((herdr-socket-path (limen-review-agent-server agent)))
                 (herdr-request-async
                  "terminal.send"
                  `((terminal . ,(limen-review-agent-terminal agent)) (text . ,text))
                  (lambda (_result) (limen-review--typed queued))
                  (lambda (condition) (limen-review--type-failed queued condition))
                  limen-review--typing-timeout))
               t))))))

(defun limen-review--scanned (queued agent receiver)
  "Type the resend QUEUED into AGENT towards RECEIVER once its scan ended.
Nothing is typed when the scan found its turn delivered, or when AGENT
is no longer held for the scan; the agent's next turn types otherwise."
  (let ((name (limen-review-queued-agent queued)))
    (when (eq (gethash name limen-review--busy) 'scanning)
      (remhash name limen-review--busy)
      (unless (with-demoted-errors "Cannot type a review turn: %S"
                (limen-review--type queued agent receiver t))
        (limen-review--drain name)))))

(defun limen-review--typed (queued)
  "Record QUEUED's send typed and let its agent type its next turn."
  (remhash (limen-review-queued-send-id queued) limen-review--typing)
  (scholia-db-update-send (scholia-session-file (limen-review-queued-session queued))
                          (limen-review-queued-turn queued)
                          (limen-review-queued-send-id queued)
                          :typed (limen-review--timestamp))
  (limen-review--redraw-threads (list (limen-review--queued-thread queued)))
  (limen-review--settle (limen-review-queued-agent queued) t))

(defun limen-review--type-failed (queued condition)
  "Leave QUEUED's send typing after its request failed with CONDITION.
The turn reads unconfirmed until a scan finds it or the user resends
it; it is never typed again on its own (AD-3)."
  (remhash (limen-review-queued-send-id queued) limen-review--typing)
  (message "Typing review turn %s to %s failed: %s"
           (limen-review-queued-turn queued) (limen-review-queued-agent queued)
           (error-message-string condition))
  (limen-review--redraw-threads (list (limen-review--queued-thread queued)))
  (limen-review--settle (limen-review-queued-agent queued) nil))

(defun limen-review--walk-sends (session function)
  "Call FUNCTION with every send of scholia SESSION's turns.
FUNCTION receives the annotated file, the thread's root, the turn and
the send."
  (let ((session-file (scholia-session-file session)))
    (dolist (file (scholia-db-files session-file))
      (dolist (thread (limen-review-threads
                       (limen-review--stored-turns session-file file)))
        (dolist (turn thread)
          (dolist (send (scholia-db-annotation-sends turn))
            (funcall function file (car thread) turn send)))))))

(defun limen-review--index-session (session)
  "Rebuild the delivery index entries of scholia SESSION from its sends.
A review send typing or typed towards a receiver session awaits its
delivery, a typing one whose request outlived Emacs included (TR-3)."
  (limen-review--index-drop
   (lambda (delivery) (equal (limen-review-delivery-session delivery) session)))
  (limen-review--walk-sends
   session
   (lambda (file root turn send)
     (when-let* ((delivery (limen-review--awaiting session file root turn send)))
       (limen-review--index-add delivery)))))

(defun limen-review--rebuild (session)
  "Rebuild the typing queue and delivery index of scholia SESSION.
Only a queued send without a typing mark joins the queue, for the
thread's agent; a send typing, typed or delivered, or one review did
not make, never does (TR-3).  The agents queued for type where they may."
  (let ((binding (limen-review-binding session))
        queued)
    (limen-review--index-session session)
    (limen-review--walk-sends
     session
     (lambda (file root turn send)
       (when-let* (((eq (limen-review-send-state send) 'queued))
                   (name (or (limen-review-thread-agent root binding)
                             (scholia-db-send-agent send))))
         (push (limen-review--make-queued
                :session session :file file
                :root (scholia-db-annotation-id root)
                :turn (scholia-db-annotation-id turn)
                :send-id (scholia-db-send-id send) :agent name)
               queued))))
    (limen-review--queue-all (nreverse queued))))

(defun limen-review--rebuild-current ()
  "Rebuild the typing queue and index of the session scholia switched to."
  (limen-review--rebuild (scholia-session-default-name)))

(defun limen-review--scholia-loaded-p ()
  "Return non-nil when scholia's sessions and store can be read."
  (and (featurep 'scholia-session) (featurep 'scholia-db)))

(defun limen-review--rebuild-all ()
  "Rebuild the typing queue and delivery index of every scholia session."
  (when (limen-review--scholia-loaded-p)
    (mapc #'limen-review--rebuild (scholia-session-list))
    (setq limen-review--indexed t)))

(defun limen-review--agent-sends (turn name)
  "Return the review sends TURN holds for the herdr agent NAME, none dropped."
  (seq-filter (lambda (send)
                (and (scholia-db-send-review-p send)
                     (equal (scholia-db-send-agent send) name)
                     (not (eq (limen-review-send-state send) 'dropped))))
              (scholia-db-annotation-sends turn)))

(defun limen-review--scan-sent (turn name then)
  "Scan every receiver TURN was typed to for agent NAME, then call THEN.
THEN, a function of no arguments, is called once every scan ended, or
at once when there is no receiver or nothing to scan."
  (let* ((receivers (delete-dups
                     (delq nil (mapcar #'scholia-db-send-session-id
                                       (limen-review--agent-sends turn name)))))
         (pending (length receivers))
         (scanned (lambda ()
                    (when (<= (cl-decf pending) 0)
                      (funcall then)))))
    (if receivers
        (dolist (receiver receivers)
          (limen-review--deliveries-of receiver)
          (if-let* ((scan (limen-review--scan-receiver receiver)))
              (limen-review-scan scan scanned)
            (funcall scanned)))
      (funcall then))))

(defun limen-review--retype (session id name)
  "Queue turn ID of SESSION for agent NAME again, unless it arrived meanwhile.
A new queued send is written beside the unconfirmed one, and the turn
types once the agent takes it."
  (pcase-let ((`(,file ,thread ,turn) (limen-review--locate session id)))
    (if (seq-some (lambda (send) (eq (limen-review--send-status send) 'delivered))
                  (limen-review--agent-sends turn name))
        (message "Review turn %s reached %s after all" id name)
      (let ((send (limen-review--queued-send name)))
        (scholia-db-add-send-batch (scholia-session-file session) (list id) send)
        (limen-review--queue-all
         (list (limen-review--make-queued
                :session session :file file
                :root (scholia-db-annotation-id (car thread)) :turn id
                :send-id (scholia-db-send-id send) :agent name)))))))

(defun limen-review--resendable-p (turn)
  "Return non-nil when TURN's status lets it be resent."
  (memq (limen-review-turn-status turn nil) '(typed unconfirmed)))

(defun limen-review--read-resend ()
  "Return the session and id of a turn to resend in the thread at point."
  (let* ((thread (or (and (fboundp 'scholia-chain-at-point) (scholia-chain-at-point))
                     (user-error "No annotation at point")))
         (session (plist-get thread :session))
         (located (limen-review--locate
                   session (scholia-db-annotation-id (plist-get thread :root))))
         (choices (mapcar (lambda (turn)
                            (cons (limen-review--header (scholia-db-annotation-id turn)
                                                        (scholia-db-annotation-text turn))
                                  (scholia-db-annotation-id turn)))
                          (seq-filter #'limen-review--resendable-p (nth 1 located)))))
    (list session
          (pcase choices
            ('() (user-error "No turn of this thread awaits its delivery"))
            (`(,choice) (cdr choice))
            (_ (cdr (assoc (completing-read "Resend: " choices nil t) choices)))))))

;;;###autoload
(defun limen-review-resend (session id)
  "Scan for turn ID of scholia SESSION again and type it only when still absent.
The transcript of every receiver the turn was typed to is scanned
first; a turn found there is marked delivered and nothing is typed,
otherwise it is queued for its thread's agent once more (FR-9, AD-3).
Interactively, the turn is the one awaiting delivery in the thread at
point."
  (interactive (limen-review--read-resend))
  (pcase-let* ((`(,_file ,thread ,turn)
                (or (limen-review--locate session id)
                    (user-error "Unknown turn %s" id)))
               (name (or (limen-review-thread-agent (car thread)
                                                    (limen-review-binding session))
                         (user-error "Thread of %s talks to no agent" id)))
               (statuses (mapcar #'limen-review--send-status
                                 (limen-review--agent-sends turn name))))
    (cond ((memq 'delivered statuses)
           (message "Review turn %s reached %s already" id name))
          ((seq-some (lambda (status) (memq status '(queued typing))) statuses)
           (user-error "Review turn %s is still on its way to %s" id name))
          ((not (seq-some (lambda (status) (memq status '(typed unconfirmed))) statuses))
           (user-error "Review turn %s was never typed to %s" id name))
          (t
           (limen-review--scan-sent turn name
                                    (lambda () (limen-review--retype session id name)))))))

;;; Delivery

(defun limen-review--awaiting (session file root turn send)
  "Return the `limen-review-delivery' TURN's SEND of scholia SESSION awaits.
TURN is a turn of the thread ROOT heads on FILE.  A review send typing
or typed, and naming its receiver session, awaits one; nil comes back
for any other send."
  (when-let* (((memq (limen-review-send-state send) '(typing typed)))
              (session-id (scholia-db-send-session-id send)))
    (limen-review--make-delivery
     :session session :file file :root (scholia-db-annotation-id root)
     :turn (scholia-db-annotation-id turn)
     :text (scholia-db-annotation-text turn) :send-id (scholia-db-send-id send)
     :session-id session-id :transcript (scholia-db-send-transcript send)
     :agent (scholia-db-send-agent send))))

(defun limen-review--same-send-p (one other)
  "Return non-nil when deliveries ONE and OTHER await the same send."
  (equal (limen-review-delivery-send-id one) (limen-review-delivery-send-id other)))

(defun limen-review--index-add (delivery)
  "Add DELIVERY to the delivery index unless its send waits there already."
  (let* ((id (limen-review-delivery-session-id delivery))
         (waiting (gethash id limen-review--deliveries)))
    (unless (seq-find (apply-partially #'limen-review--same-send-p delivery) waiting)
      (puthash id (append waiting (list delivery)) limen-review--deliveries))))

(defun limen-review--index-drop (predicate)
  "Drop every indexed delivery PREDICATE returns non-nil for."
  (dolist (id (hash-table-keys limen-review--deliveries))
    (if-let* ((kept (seq-remove predicate (gethash id limen-review--deliveries))))
        (puthash id kept limen-review--deliveries)
      (remhash id limen-review--deliveries))))

(defun limen-review--index-all ()
  "Index the deliveries every scholia session awaits, once scholia is loaded."
  (when (limen-review--scholia-loaded-p)
    (mapc #'limen-review--index-session (scholia-session-list))
    (setq limen-review--indexed t)))

(defun limen-review--deliveries-of (session-id)
  "Return the deliveries receiver SESSION-ID awaits.
The index is built from every session's sends first when it never was,
so once built this is one hash lookup."
  (unless limen-review--indexed
    (limen-review--index-all))
  (gethash session-id limen-review--deliveries))

(defun limen-review--scan-state (session-id)
  "Return the `limen-review-scan' of receiver SESSION-ID, made when missing."
  (or (gethash session-id limen-review--scans)
      (puthash session-id (limen-review--make-scan) limen-review--scans)))

(defun limen-review--scan-due-p (session-id transcript)
  "Return non-nil when TRANSCRIPT changed since receiver SESSION-ID's last scan.
A size or modification time other than when the last scan began counts,
and so does a receiver never scanned; an unreadable TRANSCRIPT never
does (AD-21)."
  (when-let* ((attributes (and (stringp transcript) (file-attributes transcript))))
    (let ((scan (gethash session-id limen-review--scans)))
      (or (null scan)
          (not (eql (limen-review-scan-size scan) (file-attribute-size attributes)))
          (not (and (limen-review-scan-mtime scan)
                    (time-equal-p (limen-review-scan-mtime scan)
                                  (file-attribute-modification-time attributes))))))))

(defun limen-review--matched-record (line)
  "Return the record of LINE, as rg prints a matching line with its number."
  (if (string-match "\\`[0-9]+:" line)
      (substring line (match-end 0))
    line))

(defun limen-review--found (deliveries lines provider)
  "Return the DELIVERIES whose header a user prompt among LINES holds.
LINES are the transcript lines the scan matched and PROVIDER the harness
that wrote them; only its user prompt records count (AD-19, AD-24)."
  (let ((prompts (delq nil (mapcar (lambda (line)
                                     (limen-transcript-prompt
                                      (limen-review--matched-record line) provider))
                                   lines))))
    (seq-filter (lambda (delivery)
                  (let ((header (limen-review-delivery-header delivery)))
                    (seq-some (apply-partially #'string-search header) prompts)))
                deliveries)))

(defun limen-review--mark-delivered (deliveries)
  "Record DELIVERIES delivered and drop them from the index."
  (let ((at (limen-review--timestamp)))
    (dolist (delivery deliveries)
      (scholia-db-update-send
       (scholia-session-file (limen-review-delivery-session delivery))
       (limen-review-delivery-turn delivery)
       (limen-review-delivery-send-id delivery)
       :delivered at)))
  (limen-review--index-drop
   (lambda (delivery)
     (seq-find (apply-partially #'limen-review--same-send-p delivery) deliveries))))

(defun limen-review--note-scanned (deliveries found)
  "Record which of DELIVERIES a finished scan FOUND and mark those delivered.
The rest the scan missed, which makes their turns unconfirmed.  The
threads of the turns delivered and of those missed for the first time
are drawn again (FR-19)."
  (let (missed)
    (dolist (delivery deliveries)
      (let ((id (limen-review-delivery-send-id delivery)))
        (cond ((memq delivery found) (remhash id limen-review--missed))
              ((not (gethash id limen-review--missed))
               (puthash id t limen-review--missed)
               (push delivery missed)))))
    (limen-review--mark-delivered found)
    (when-let* ((changed (append found (nreverse missed))))
      (limen-review--redraw-threads (limen-review--delivery-threads changed)))))

(defun limen-review--scan-finished (scan receiver deliveries process notify)
  "Mark what the ended scan PROCESS found of DELIVERIES delivered.
SCAN is RECEIVER's scan state.  rg exits zero with matches and one
without; any other exit leaves the turns as they were.  The functions
NOTIFY lists are called next, and a scan asked for meanwhile runs; when
it has nothing to scan, the functions waiting on it are called at once."
  (let ((output (process-buffer process))
        (status (and (eq (process-status process) 'exit)
                     (process-exit-status process))))
    (unwind-protect
        (when (memql status '(0 1))
          (with-demoted-errors "Cannot confirm review turns: %S"
            (limen-review--note-scanned
             deliveries
             (limen-review--found deliveries
                                  (with-current-buffer output
                                    (split-string (buffer-string) "\n" t))
                                  (limen-review-receiver-provider receiver)))))
      (kill-buffer output)
      (setf (limen-review-scan-process scan) nil)))
  (dolist (function notify)
    (with-demoted-errors "Review scan follow-up failed: %S"
      (funcall function)))
  (when-let* ((again (limen-review-scan-again scan)))
    (setf (limen-review-scan-again scan) nil)
    (unless (limen-review-scan again)
      (let ((waiting (reverse (limen-review-scan-waiting scan))))
        (setf (limen-review-scan-waiting scan) nil)
        (dolist (function waiting)
          (with-demoted-errors "Review scan follow-up failed: %S"
            (funcall function)))))))

(defun limen-review--start-scan (scan receiver transcript deliveries)
  "Search TRANSCRIPT for the needles of DELIVERIES and return the process.
SCAN is RECEIVER's scan state, which records the process and the
transcript's size and modification time now; the functions waiting on
it are called once this scan ends.  rg prints every whole line holding
a needle; the sentinel classifies them."
  (let* ((attributes (file-attributes transcript))
         (notify (reverse (limen-review-scan-waiting scan)))
         (process (make-process
                   :name "limen-review-scan"
                   :buffer (generate-new-buffer " *limen-review-scan*")
                   :command (list limen-review-rg-program "--no-config" "--no-messages"
                                  "--no-filename" "--color=never" "--text"
                                  "-n" "-F" "-f" "-" "--" transcript)
                   :connection-type 'pipe :coding 'utf-8-unix :noquery t
                   :sentinel (lambda (process _event)
                               (unless (process-live-p process)
                                 (limen-review--scan-finished
                                  scan receiver deliveries process notify))))))
    (setf (limen-review-scan-process scan) process
          (limen-review-scan-waiting scan) nil
          (limen-review-scan-size scan) (file-attribute-size attributes)
          (limen-review-scan-mtime scan) (file-attribute-modification-time attributes))
    (process-send-string process (mapconcat (lambda (delivery)
                                              (concat (limen-review-delivery-needle delivery)
                                                      "\n"))
                                            deliveries ""))
    (process-send-eof process)
    process))

(defun limen-review-scan (receiver &optional then)
  "Scan RECEIVER's transcript for the headers of its indexed turns.
RECEIVER is a `limen-review-receiver'.  The scan runs as a subprocess,
at most one per receiver session: asked for while one runs, it runs
again once that one ends.  The turns it finds in user prompt records
are marked delivered (FR-8), the others unconfirmed.  THEN, a function
of no arguments, is called once a scan started after this call ends, so
it never takes the result of a scan already running, or at once when
there is nothing to scan.  Return the process started, or nil."
  (let* ((id (limen-review-receiver-session-id receiver))
         (deliveries (gethash id limen-review--deliveries))
         (transcript (or (limen-review-receiver-transcript receiver)
                         (seq-some #'limen-review-delivery-transcript deliveries)))
         (scan (and deliveries (limen-review--scan-state id))))
    (cond ((and scan (process-live-p (limen-review-scan-process scan)))
           (setf (limen-review-scan-again scan) receiver)
           (when then
             (push then (limen-review-scan-waiting scan)))
           nil)
          ((and scan (stringp transcript) (file-readable-p transcript)
                (executable-find limen-review-rg-program))
           (when then
             (push then (limen-review-scan-waiting scan)))
           (limen-review--start-scan scan receiver transcript deliveries))
          (then (funcall then) nil))))

(defun limen-review--scan-receiver (session-id)
  "Return the receiver to scan for receiver SESSION-ID's indexed turns.
The receiver map's entry for it names the harness; without one, the
transcript comes from the typing mark and the harness from the agent
cache, or stays unknown."
  (or (seq-find (lambda (receiver)
                  (equal (limen-review-receiver-session-id receiver) session-id))
                (hash-table-values limen-review--receivers))
      (when-let* ((delivery (car (gethash session-id limen-review--deliveries))))
        (limen-review--make-receiver
         :session-id session-id
         :transcript (limen-review-delivery-transcript delivery)
         :provider (when-let* ((agent (limen-review-agent-named
                                       (limen-review-delivery-agent delivery)))
                               (harness (limen-review-agent-harness agent)))
                     (intern harness))))))

(defun limen-review--rescan (session-id)
  "Scan receiver SESSION-ID's transcript again when it changed since the last.
This is the rescan a draw asks for, so it costs a stat at most (AD-21)."
  (when-let* (((gethash session-id limen-review--deliveries))
              (receiver (limen-review--scan-receiver session-id))
              ((limen-review--scan-due-p session-id
                                         (limen-review-receiver-transcript receiver))))
    (limen-review-scan receiver)))

;;; Ingest

(defun limen-review--prompt-turns (name text)
  "Return a delivery of each indexed turn of agent NAME whose header TEXT holds."
  (let (found)
    (maphash (lambda (_session-id deliveries)
               (dolist (delivery deliveries)
                 (when (and (equal (limen-review-delivery-agent delivery) name)
                            (string-search (limen-review-delivery-header delivery) text)
                            (not (seq-find
                                  (lambda (other)
                                    (and (equal (limen-review-delivery-session other)
                                                (limen-review-delivery-session delivery))
                                         (equal (limen-review-delivery-turn other)
                                                (limen-review-delivery-turn delivery))))
                                  found)))
                   (push delivery found))))
             limen-review--deliveries)
    found))

(defun limen-review--carried-by (session-id)
  "Return the deliveries the running prompt of receiver SESSION-ID carries."
  (seq-filter (lambda (delivery)
                (equal (limen-review-delivery-session-id delivery) session-id))
              (hash-table-values limen-review--carried)))

(defun limen-review--carry (receiver text)
  "Record the turns RECEIVER's new prompt TEXT carries, in place of the last.
They are the turns RECEIVER awaits whose header TEXT holds."
  (let ((id (limen-review-receiver-session-id receiver)))
    (dolist (delivery (limen-review--carried-by id))
      (remhash (limen-review-delivery-send-id delivery) limen-review--carried))
    (when (stringp text)
      (dolist (delivery (gethash id limen-review--deliveries))
        (when (string-search (limen-review-delivery-header delivery) text)
          (puthash (limen-review-delivery-send-id delivery) delivery
                   limen-review--carried))))))

(defun limen-review--drop-carried (receiver)
  "Forget the turns RECEIVER's ended prompt carried.
Their threads are drawn again where the agent cache still holds their
agent working, since they no longer read `working'."
  (let ((ended (limen-review--carried-by (limen-review-receiver-session-id receiver))))
    (dolist (delivery ended)
      (remhash (limen-review-delivery-send-id delivery) limen-review--carried))
    (when-let* ((working (seq-filter (lambda (delivery)
                                       (limen-review--agent-working-p
                                        (limen-review-delivery-agent delivery)))
                                     ended)))
      (limen-review--redraw-threads (limen-review--delivery-threads working)))))

(defun limen-review--redraw-carried (name)
  "Draw again the threads of the turns agent NAME's running prompts carry."
  (when-let* ((carried (seq-filter (lambda (delivery)
                                     (equal (limen-review-delivery-agent delivery) name))
                                   (hash-table-values limen-review--carried))))
    (limen-review--redraw-threads (limen-review--delivery-threads carried))))

(defun limen-review--open-prompt (name receiver prompt-id text)
  "Open the prompt PROMPT-ID of RECEIVER when TEXT carries one turn of NAME.
NAME is the herdr agent behind the prompt's pane; the turn is one typed
to it and not yet confirmed.  A prompt without PROMPT-ID, or carrying
several turns, opens nothing, and the first prompt recorded under its
id wins (AD-4)."
  (when-let* ((name)
              (prompt-id)
              ((stringp text))
              (turns (limen-review--prompt-turns name text))
              ((null (cdr turns))))
    (let* ((id (limen-review-receiver-session-id receiver))
           (open (gethash id limen-review--prompts))
           (delivery (car turns)))
      (unless (seq-find (lambda (prompt)
                          (equal (limen-review-prompt-prompt-id prompt) prompt-id))
                        open)
        (puthash id (cons (limen-review--make-prompt
                           :session-id id :prompt-id prompt-id
                           :session (limen-review-delivery-session delivery)
                           :file (limen-review-delivery-file delivery)
                           :root (limen-review-delivery-root delivery)
                           :turn (limen-review-delivery-turn delivery)
                           :agent name)
                          open)
                 limen-review--prompts)))))

(defun limen-review-note-reply (session-id)
  "Mark the latest open prompt of receiver SESSION-ID replied.
The session answered through `annotations reply', so the `Stop' ending
that prompt adds no agent turn (AD-4)."
  (when-let* ((prompt (car (gethash session-id limen-review--prompts))))
    (setf (limen-review-prompt-replied prompt) t)))

(defun limen-review--ingest (receiver prompt-id answer)
  "Add ANSWER as an agent turn to the thread prompt PROMPT-ID opened.
RECEIVER's `Stop' ends every prompt it opened, so they are dropped.
Nothing is added for a replied prompt, an empty ANSWER, or a prompt
RECEIVER did not open; adding is idempotent per session and prompt,
and the thread reloads where it is visited (FR-10, FR-19)."
  (let* ((id (limen-review-receiver-session-id receiver))
         (prompt (and prompt-id
                      (seq-find (lambda (prompt)
                                  (equal (limen-review-prompt-prompt-id prompt) prompt-id))
                                (gethash id limen-review--prompts)))))
    (remhash id limen-review--prompts)
    (when-let* (((and prompt (not (limen-review-prompt-replied prompt))))
                (text (limen-review--string answer)))
      (let* ((session (limen-review-prompt-session prompt))
             (file (limen-review-prompt-file prompt))
             (name (limen-review-prompt-agent prompt))
             (turn (scholia-db-annotation-add-send
                    (scholia-db-annotation-set-agent
                     (scholia-db-make-annotation (scholia-db-make-id) text
                                                 nil nil nil nil nil
                                                 (limen-review-prompt-turn prompt))
                     name id prompt-id)
                    (limen-review-delivered-send name receiver))))
        (scholia-db-add-agent-turn (scholia-session-file session) file turn)
        (limen-review--redraw-threads
         (list (list session file (limen-review-prompt-root prompt))))))))

(defconst limen-review--rebuild-sources '("compact" "clear" "resume")
  "The `SessionStart' sources after which an agent no longer holds its threads.")

(defun limen-review--open-thread-lines (name)
  "Return the reference lines of agent NAME's open threads.
A thread is NAME's when its root's `:review-agent', or else its
session's binding, names NAME, and open while its last turn is not an
agent's (AD-15, AD-20)."
  (when (limen-review--scholia-loaded-p)
    (let (lines)
      (dolist (session (scholia-session-list))
        (let ((session-file (scholia-session-file session))
              (binding (limen-review-binding session)))
          (dolist (file (scholia-db-files session-file))
            (dolist (thread (limen-review-threads
                             (limen-review--stored-turns session-file file)))
              (when (and (equal (limen-review-thread-agent (car thread) binding) name)
                         (not (limen-review--agent-turn-p (car (last thread)))))
                (push (scholia-export-thread-reference (car thread) file) lines))))))
      (nreverse lines))))

(defun limen-review--open-threads-context (name)
  "Return the context listing agent NAME's open threads, or nil for none."
  (when-let* ((lines (with-demoted-errors "Cannot list review threads: %S"
                       (limen-review--open-thread-lines name))))
    (string-join (cons "Open review threads; `limen annotations show ID` prints one:"
                       lines)
                 "\n")))

(defun limen-review--on-event (provider payload _session _context)
  "Handle PROVIDER's hook PAYLOAD for the review feature.
`SessionStart', `UserPromptSubmit' and `Stop' record the session they
name as the latest receiver of their pane.  A `SessionStart' lets the
pane's agent type a turn that waited for a receiver.  A
`UserPromptSubmit' of a receiver awaiting deliveries carries the ones
its prompt holds and opens the prompt when it holds one of them, and a
`Stop' ends what the prompt carried and adds the answer to the thread
it opened; both scan the transcript of a receiver awaiting deliveries.
Other events return at once (TR-2).  Only a `SessionStart' after
compaction, clear or resume answers, with the reference lines of the
pane's agent's open threads (FR-11, AD-6)."
  (pcase (alist-get 'hook_event_name payload)
    ((and event (or "SessionStart" "UserPromptSubmit" "Stop"))
     (when-let* ((pane (limen-review--string (alist-get 'pane payload)))
                 (server (limen-server-key (alist-get 'server payload)))
                 (receiver (limen-review--event-receiver provider payload)))
       (limen-review--note-receiver server pane receiver)
       (let ((name (gethash (cons server pane) limen-review--panes)))
         (pcase event
           ("SessionStart"
            (when name
              (limen-review--drain name)
              (when (member (alist-get 'source payload) limen-review--rebuild-sources)
                (limen-review--open-threads-context name))))
           ("UserPromptSubmit"
            (let ((awaiting (limen-review--deliveries-of
                             (limen-review-receiver-session-id receiver))))
              (limen-review--carry receiver (alist-get 'prompt payload))
              (limen-review--open-prompt name receiver (alist-get 'prompt_id payload)
                                         (alist-get 'prompt payload))
              (when awaiting
                (limen-review-scan receiver))
              nil))
           ("Stop"
            (limen-review--drop-carried receiver)
            (limen-review--ingest receiver (alist-get 'prompt_id payload)
                                  (alist-get 'last_assistant_message payload))
            (when (limen-review--deliveries-of
                   (limen-review-receiver-session-id receiver))
              (limen-review-scan receiver))
            nil)))))))

;;; Views

(defun limen-review-popup-receivers (thread)
  "Return the receiver sessions THREAD's turns were sent to, newest first.
THREAD is the thread's turns, the root first.  Each is a
`limen-review-receiver' whose transcript is the one the latest send to
its session naming one records; a session sent to later in the thread
is newer."
  (let (receivers)
    (dolist (turn thread)
      (dolist (send (scholia-db-annotation-sends turn))
        (when-let* ((id (scholia-db-send-session-id send)))
          (let ((transcript (or (scholia-db-send-transcript send)
                                (cdr (assoc id receivers)))))
            (setq receivers (cons (cons id transcript)
                                  (assoc-delete-all id receivers)))))))
    (mapcar (pcase-lambda (`(,id . ,transcript))
              (limen-review--make-receiver :session-id id :transcript transcript))
            receivers)))

(defun limen-review-popup (session file root)
  "Show the transcript popup of the thread ROOT heads on FILE in SESSION.
This is the value of `scholia-thread-popup-function': ROOT is the root
annotation.  The newest receiver session's memex transcript shows,
narrowed to the prompts that carried the thread's turns, under
`limen-review-popup-action', and a key steps to the older ones (FR-16,
AD-8)."
  (let* ((id (scholia-db-annotation-id root))
         (thread (limen-review--thread session file id))
         (receivers (or (limen-review-popup-receivers thread)
                        (user-error "Thread %s reached no agent session yet" id))))
    (limen-memex-thread-popup
     (mapcar (lambda (receiver)
               (cons (limen-review-receiver-session-id receiver)
                     (limen-review-receiver-transcript receiver)))
             receivers)
     (mapcar (lambda (turn)
               (limen-review--header (scholia-db-annotation-id turn)
                                     (scholia-db-annotation-text turn)))
             (seq-remove #'limen-review--agent-turn-p thread))
     limen-review-popup-action)))

(defun limen-review-reply (session file root)
  "Open the thread composer for the thread ROOT heads on FILE in SESSION.
This is the value of `scholia-thread-reply-function': ROOT is the root
annotation, and the field opens under its range in the current buffer.
The thread's pane is hidden while the composer is open; what is written
goes through `limen-review-accept', and the thread is drawn again as the
store then holds it (FR-17, AD-12)."
  (let* ((id (scholia-db-annotation-id root))
         (turns (mapcar (lambda (turn)
                          (cons (if (limen-review--agent-turn-p turn) 'agent 'user)
                                (scholia-db-annotation-text turn)))
                        (limen-review--thread session file id)))
         (beg (scholia-db-annotation-beg root))
         (end (scholia-db-annotation-end root))
         (bounds (and (integerp beg) (integerp end)
                      (<= (point-min) beg end (point-max))
                      (cons beg end))))
    (scholia-view-hide-thread file id)
    (unwind-protect
        (let ((text (limen-message-read-thread id turns bounds)))
          (unless (string-blank-p text)
            (limen-review-accept session file id text)))
      (scholia-view-show-thread file id))))

(defun limen-review--queued-thread (queued)
  "Return the thread QUEUED belongs to, as a list (SESSION FILE ROOT)."
  (list (limen-review-queued-session queued) (limen-review-queued-file queued)
        (limen-review-queued-root queued)))

(defun limen-review--delivery-threads (deliveries)
  "Return the threads DELIVERIES belong to, each a list (SESSION FILE ROOT)."
  (delete-dups (mapcar (lambda (delivery)
                         (list (limen-review-delivery-session delivery)
                               (limen-review-delivery-file delivery)
                               (limen-review-delivery-root delivery)))
                       deliveries)))

(defun limen-review--draw-roots (file roots)
  "Draw the threads whose root ids ROOTS lists again where FILE is visited."
  (let ((file (expand-file-name file)))
    (dolist (buffer (buffer-list))
      (with-current-buffer buffer
        (when (and (bound-and-true-p scholia-mode)
                   buffer-file-name
                   (equal (expand-file-name buffer-file-name) file))
          (dolist (chain (scholia-buffer-chains))
            (when (member (scholia-db-annotation-id
                           (plist-get (scholia-chain-thread chain) :root))
                          roots)
              (scholia-render-chain chain))))))))

(defun limen-review--redraw-threads (threads)
  "Draw THREADS again in every buffer visiting their files (FR-19).
THREADS are lists (SESSION FILE ROOT), ROOT a thread root's id.  Each
file reloads what SESSION stores for it, which draws the threads whose
turns changed, and the threads named are drawn again for the status of
their roots and of the agent."
  (when (fboundp 'scholia-reload-annotations)
    (with-demoted-errors "Cannot redraw review threads: %S"
      (pcase-dolist (`(,session ,file) (delete-dups
                                        (mapcar (lambda (thread) (seq-take thread 2))
                                                threads)))
        (when file
          (scholia-reload-annotations file session)))
      (pcase-dolist (`(,file . ,roots)
                     (seq-group-by #'car (mapcar #'cdr threads)))
        (when file
          (limen-review--draw-roots file (mapcar #'cadr roots)))))))

;;; Activation

(defun limen-review--enable ()
  "Install the review feature's events, rebuild its queue, fill its cache."
  (add-hook 'herdr-agent-event-functions #'limen-review--on-herdr-event)
  (add-hook 'limen-calling-agent-functions #'limen-review--cached-agent-name)
  (limen-hooks-subscribe "review-threads" :events limen-review--events
                         :function #'limen-review--on-event)
  (add-hook 'scholia-session-switch-hook #'limen-review--rebuild-current)
  (setq scholia-thread-status-function #'limen-review-thread-status
        scholia-review-send-function #'limen-review-send
        scholia-thread-reply-function #'limen-review-reply
        scholia-thread-popup-function #'limen-review-popup)
  (limen-review--rebuild-all)
  (limen-review--seed-agents))

(defun limen-review--disable ()
  "Remove what `limen-review--enable' installed and clear the caches."
  (remove-hook 'herdr-agent-event-functions #'limen-review--on-herdr-event)
  (remove-hook 'limen-calling-agent-functions #'limen-review--cached-agent-name)
  (remove-hook 'scholia-session-switch-hook #'limen-review--rebuild-current)
  (limen-hooks-unsubscribe "review-threads")
  (when (and (boundp 'scholia-thread-status-function)
             (eq scholia-thread-status-function #'limen-review-thread-status))
    (setq scholia-thread-status-function nil))
  (when (and (boundp 'scholia-review-send-function)
             (eq scholia-review-send-function #'limen-review-send))
    (setq scholia-review-send-function nil))
  (dolist (scan (hash-table-values limen-review--scans))
    (when (process-live-p (limen-review-scan-process scan))
      (delete-process (limen-review-scan-process scan))))
  (when (and (boundp 'scholia-thread-reply-function)
             (eq scholia-thread-reply-function #'limen-review-reply))
    (setq scholia-thread-reply-function nil))
  (when (and (boundp 'scholia-thread-popup-function)
             (eq scholia-thread-popup-function #'limen-review-popup))
    (setq scholia-thread-popup-function nil))
  (dolist (table (list limen-review--agents limen-review--panes
                       limen-review--receivers limen-review--fallbacks
                       limen-review--queue limen-review--busy
                       limen-review--deliveries limen-review--scans
                       limen-review--typing limen-review--missed
                       limen-review--prompts limen-review--carried))
    (clrhash table))
  (setq limen-review--indexed nil))

;;;###autoload
(define-minor-mode limen-review-mode
  "Hold review conversations with herdr agents.
Enabling subscribes the session, prompt and stop hook events, which asks
once per provider where they are missing after the current command,
follows herdr's agent events, asks every known herdr server for its
agents, gives scholia each turn's status, the thread composer and the
transcript popup, takes over what a bound session sends and queues
every turn queued in a session for typing, again on each session
switch.  Disabling removes the events nothing else still needs, takes
the status, the composer, the popup and the sending back and forgets
the agents, their receiver sessions and the queue."
  :global t
  :group 'limen-review
  (if limen-review-mode
      (limen-review--enable)
    (limen-review--disable)))

(limen-register-operation
 "review.start" #'limen-review--start-operation
 :command "review start"
 :description "Bind a scholia session to a hooked herdr agent, running or new; types nothing."
 :effect 'write
 :parameters '((:name "session" :type string
                      :description "Session name; defaults to the project's.")
               (:name "agent" :type string
                      :description "Running herdr agent; defaults to the calling agent.")
               (:name "harness" :type string
                      :description "Harness of a new agent, such as claude."))
 :enabled-p (lambda (_context)
              (and (featurep 'limen-scholia)
                   (bound-and-true-p limen-scholia-available-p))))

(provide 'limen-review)
;;; limen-review.el ends here
