;;; limen-model.el --- Report the model an agent answers with -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Sören Nikolaus

;; Author: Sören Nikolaus <soeren@code17.io>
;; Version: 0.1.0
;; Keywords: tools, processes
;; URL: https://github.com/srnnkls/limen
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:

;; Answers which model, at which effort, an agent answers with wherever
;; Herdr reads an agent's usage, and reports the same to the agent's pane
;; as its metadata token.  The model arrives on the provider's own
;; session-start and model-switch hooks, which `limen-model-mode' asks to
;; have installed.

;;; Code:

(require 'cl-lib)
(require 'seq)
(require 'limen-hooks)
(require 'limen-transcript)
(require 'limen-herdr)

(declare-function herdr-api-terminal-label "ext:herdr-api" (labels terminal))

(defvar herdr-socket-path)
(defvar herdr-usage-model-token)
(defvar herdr-usage-functions)
(declare-function herdr-status-request-refresh "ext:herdr-status" ())

(defgroup limen-model nil
  "Report the model an agent answers with to its hc terminal."
  :group 'limen
  :prefix "limen-model-")

(defcustom limen-model-token nil
  "Terminal label the model is reported under.
Nil takes the name from Herdr, which reads it,
`herdr-usage-model-token', so the two cannot drift apart; a string
names the token outright, for a reader of Limen's own."
  :type '(choice (const :tag "Whatever reads it" nil) string)
  :group 'limen-model)

(defun limen-model-token ()
  "Return the terminal label the model is reported under."
  (or limen-model-token
      (bound-and-true-p herdr-usage-model-token)
      "model"))

(defcustom limen-model-prefer 'display-name
  "Which spelling of the model is reported.
A provider that names the model twice offers a display name fit for a
column and an identifier fit for a machine; one that names it once is
reported as it stands either way."
  :type '(choice (const :tag "Display name" display-name)
                 (const :tag "Identifier" id))
  :group 'limen-model)

(defcustom limen-model-provider-events '((claude ("PostModelSwitch") ("Stop"))
                                         (pi ("PostModelSwitch") ("Stop"))
                                         (omp ("PostModelSwitch") ("Stop")))
  "Hook events a model is read from, keyed by the provider that emits them.
A provider's session start already runs Limen's hook, and sometimes says
which model the agent opened on; these are the further events that say
which model it moved to, and the end of a turn, which says nothing and
has the transcript read instead."
  :type '(alist :key-type symbol
                :value-type (repeat (list string)))
  :group 'limen-model)

(defconst limen-model--payload-keys
  `(("SessionStart" . model) ("PostModelSwitch" . to_model)
    (,limen-hooks-status-line-event . model))
  "The key each event carries its model under, keyed by event.
A status line that sees the model or effort change sends it through
Limen's hook as `limen-hooks-status-line-event', effort and all.")

(defun limen-model--name (value)
  "Return the model VALUE names, or nil.
A provider reports either the name itself or an object naming it twice,
of which `limen-model-prefer' picks one and the other stands in."
  (cond
   ((stringp value) (and (not (string-empty-p value)) value))
   ((consp value)
    (let ((display (alist-get 'display_name value))
          (id (alist-get 'id value)))
      (limen-model--name (if (eq limen-model-prefer 'id)
                             (or id display)
                           (or display id)))))))

(defun limen-model-of (payload)
  "Return the model PAYLOAD reports, or nil when it reports none.
A hook event that carries no model is not a mistake: Claude documents
the session start as sometimes leaving it out."
  (when-let* ((event (alist-get 'hook_event_name payload))
              (key (cdr (assoc event limen-model--payload-keys))))
    (limen-model--name (alist-get key payload))))

(defvar limen-model--panes (make-hash-table :test #'equal)
  "The model and effort each pane last answered with.
Keyed by `limen-herdr-pane-key', each an alist as `herdr-usage-functions'
answer one.")

(defun limen-model-report (server pane model &optional effort)
  "Report MODEL, answered at EFFORT, as terminal PANE's model on SERVER.
SERVER is the hc core socket and PANE the terminal id.  Herdr asks Limen
for it from then on, and the terminal carries it as a label for a reader
outside Emacs.  Returns the label reported
on success, and has a live dashboard redraw it.  A server that cannot be
reached is not worth interrupting a hook over, so the report is dropped
instead."
  (when (and server pane model)
    (condition-case nil
        (let ((herdr-socket-path server)
              (effort (and (stringp effort) (not (string-empty-p effort)) effort))
              (label (limen-model-label model effort)))
          (puthash (limen-herdr-pane-key server pane)
                   (cons (cons 'model model) (and effort (list (cons 'effort effort))))
                   limen-model--panes)
          (herdr-api-terminal-label
           (list (cons (intern (limen-model-token)) label)) pane)
          (when (fboundp 'herdr-status-request-refresh)
            (herdr-status-request-refresh))
          label)
      (error nil))))

(defun limen-model--answer (entry)
  "Return the model and effort Herdr agent ENTRY last answered with, or nil.
Answers `herdr-usage-functions'."
  (gethash (limen-herdr-entry-pane-key entry) limen-model--panes))

(defun limen-model-of-transcript (file &optional provider)
  "Return the model the last answer in FILE was given, or nil.
PROVIDER says whose terms the file is written on.
Claude names a model on the session start it sometimes leaves out, and
on nothing else until the model changes; the transcript names it on
every answer."
  (when-let* ((model (alist-get 'model (limen-transcript-answer file provider)))
              ((stringp model))
              ((not (string-empty-p model))))
    (limen-model--name model)))

(defun limen-model--default-effort (provider &optional model)
  "Return the effort level PROVIDER's settings start a session on, or nil.
MODEL's own entry under `modelSettings' stands over the general one."
  (when-let* ((entry (limen-provider provider))
              (settings (limen-provider-hook-settings entry))
              (file (funcall settings))
              ((file-readable-p file)))
    (condition-case nil
        (let* ((json (with-temp-buffer
                       (insert-file-contents file)
                       (json-parse-buffer :object-type 'alist)))
               (level (or (and model
                               (alist-get 'effortLevel
                                          (alist-get (intern model)
                                                     (alist-get 'modelSettings json))))
                          (alist-get 'effortLevel json))))
          (and (stringp level) (not (string-empty-p level)) level))
      (error nil))))

(defun limen-model-effort (file &optional provider model)
  "Return the effort the session PROVIDER writes to FILE runs at, or nil.
The level last set in the session stands; a session that set none runs
at the one its provider's settings start MODEL on."
  (or (limen-transcript-effort file provider)
      (limen-model--default-effort (or provider 'claude) model)))

(defun limen-model-label (model effort)
  "Return MODEL as it is reported, followed by EFFORT when there is one."
  (if (and (stringp effort) (not (string-empty-p effort)))
      (format "%s/%s" model effort)
    model))

(defun limen-model--report-with-effort (server pane model transcript provider
                                               &optional effort)
  "Report MODEL with its EFFORT to PANE on SERVER.
Without EFFORT, the one PROVIDER's TRANSCRIPT runs at is reported."
  (limen-model-report server pane model
                      (or effort
                          (and transcript (limen-model-effort transcript provider model)))))

(defun limen-model--report-transcript (server pane transcript provider)
  "Report the model PROVIDER's TRANSCRIPT last answered with to PANE on SERVER."
  (when-let* ((model (limen-model-of-transcript transcript provider)))
    (limen-model--report-with-effort server pane model transcript provider)))

(defun limen-model--asked-for-p (provider payload)
  "Return non-nil when PROVIDER's event in PAYLOAD is one Limen reads on."
  (when-let* ((event (alist-get 'hook_event_name payload)))
    (assoc event (alist-get (intern provider) limen-model-provider-events))))

(defun limen-model--report-event (provider payload _session _context)
  "Report the model PAYLOAD names, or the one its transcript last answered with.
PROVIDER says which events carry a model and whose terms the transcript
is written on.  Runs for every answered hook event and answers nil,
adding nothing to the context a prompt carries.

A hook is answered inside the Emacs server's process filter, and Herdr's
request waits on `accept-process-output', which runs that filter again
and lets the next hook in.  The report is made once the filter has
returned, where waiting on a socket reaches nothing but itself."
  (when-let* ((server (alist-get 'server payload))
              (pane (alist-get 'pane payload)))
    (if-let* ((model (limen-model-of payload)))
        (run-at-time 0 nil #'limen-model--report-with-effort server pane model
                     (alist-get 'transcript_path payload) (intern provider)
                     (let ((effort (alist-get 'effort payload)))
                       (and (stringp effort) (not (string-empty-p effort)) effort)))
      (when-let* (((limen-model--asked-for-p provider payload))
                  (transcript (alist-get 'transcript_path payload)))
        (run-at-time 0 nil #'limen-model--report-transcript
                     server pane transcript (intern provider)))))
  nil)

(declare-function limen-herdr-agents "limen-herdr" ())
(declare-function herdr-entry-directory "ext:herdr" (entry))
(declare-function herdr--entry-server "ext:herdr" (entry))
(declare-function herdr-status-cached-agents "ext:herdr-status" ())
(defvar herdr-status-refresh-hook)

(defun limen-model--agent-answer (entry)
  "Return the provider, pane, last answer and transcript of agent ENTRY, or nil.
An agent Herdr names no session for is looked up by the directory it
runs in, which is all a harness without a Herdr integration leaves."
  (when-let* ((provider (intern (or (alist-get 'agent entry) "")))
              (pane (alist-get 'terminal_id entry))
              (file (limen-transcript-file
                     provider
                     (alist-get 'value (alist-get 'agent_session entry))
                     (or (herdr-entry-directory entry) default-directory)))
              (answer (limen-transcript-answer file provider)))
    (list provider pane answer file)))

(defun limen-model--reported-p (entry)
  "Return non-nil when ENTRY already carries the model Limen would report."
  (let ((model (alist-get (intern (limen-model-token)) (alist-get 'tokens entry))))
    (and (stringp model) (not (string-empty-p model)))))

;;;###autoload
(defun limen-model-backfill (&optional agents)
  "Report the model every agent Herdr knows last answered with.
AGENTS is a list of (SERVER . ENTRY) pairs, every agent Herdr knows by
default.  A hook reports a model when a session starts or moves; this
reports the ones that started before Limen was listening, and passes
over an agent already carrying one."
  (interactive)
  (let ((reported 0))
    (pcase-dolist (`(,server . ,entry) (or agents (limen-herdr-agents)))
      (unless (limen-model--reported-p entry)
        (when-let* ((found (limen-model--agent-answer entry))
                    (model (limen-model--name (alist-get 'model (nth 2 found)))))
          (when (limen-model--report-with-effort server (nth 1 found) model
                                                 (nth 3 found) (nth 0 found))
            (cl-incf reported)))))
    (when (called-interactively-p 'any)
      (message "Limen reported the model of %d agent%s" reported
               (if (= reported 1) "" "s")))
    reported))

(defun limen-model--on-status-refresh ()
  "Report the model of every agent a drawn dashboard still lacks one for."
  (when-let* ((wanting (seq-remove #'limen-model--reported-p
                                   (herdr-status-cached-agents))))
    (run-at-time 0 nil #'limen-model-backfill
                 (mapcar (lambda (entry) (cons (herdr--entry-server entry) entry))
                         wanting))))
;;;###autoload
(define-minor-mode limen-model-mode
  "Answer Herdr with the model and effort each agent answers with.
Enabling asks for the hook events the model arrives on, the way
`limen-hooks-mode' asks for its own, and answers `herdr-usage-functions';
disabling takes both back out."
  :global t
  :group 'limen-model
  (if limen-model-mode
      (progn
        (add-hook 'herdr-usage-functions #'limen-model--answer)
        (add-hook 'herdr-status-refresh-hook #'limen-model--on-status-refresh)
        (limen-hooks-subscribe "model" :provider-events limen-model-provider-events
                               :function #'limen-model--report-event))
    (remove-hook 'herdr-usage-functions #'limen-model--answer)
    (remove-hook 'herdr-status-refresh-hook #'limen-model--on-status-refresh)
    (limen-hooks-unsubscribe "model")))

(provide 'limen-model)
;;; limen-model.el ends here
