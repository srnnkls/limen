;;; limen-hooks.el --- Inject Emacs context through agent prompt hooks -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Sören Nikolaus

;; Author: Sören Nikolaus <soeren@code17.io>
;; Version: 0.1.0
;; Keywords: tools, processes
;; URL: https://github.com/srnnkls/limen
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:

;; Answers Claude Code and Codex prompt hooks with live Emacs context, so
;; every prompt typed into an agent pane carries the recent buffer trail
;; and a pending Herdr message context without altering the prompt text.
;; The hooks are installed into the providers' user settings on request.

;;; Code:

(require 'cl-lib)
(require 'json)
(require 'seq)
(require 'limen)
(require 'limen-provider)
(require 'limen-herdr)
(require 'limen-trail)

(declare-function herdr-agent-resolve-session "ext:herdr-agent" (&optional target))
(declare-function magit-diff-unstaged "ext:magit-diff" (&optional args files))
(declare-function magit-file-tracked-p "ext:magit-git" (file))
(declare-function magit-file-relative-name "ext:magit-git" (&optional file tracked))
(defvar magit-display-buffer-noselect)
(defvar magit-display-buffer-function)
(defvar herdr-message-compose-functions)

(defgroup limen-hooks nil
  "Inject Emacs context through agent prompt hooks."
  :group 'limen
  :prefix "limen-hooks-")

(defvar limen-hooks-mode)

(defcustom limen-hooks-command nil
  "Command the installed hooks run, without the `hook PROVIDER' arguments.
Nil runs the built holder binary, else `limen' on variable `exec-path',
else the package's bin/limen."
  :type '(choice (const nil) string)
  :group 'limen-hooks)

(defcustom limen-hooks-recent-limit 5
  "Maximum number of trail entries named in the injected context."
  :type '(integer 0)
  :group 'limen-hooks)

(defcustom limen-hooks-context-repeat 5
  "Shortened prompts a session takes before its context is repeated whole.
A prompt whose context has not changed carries a line saying so, and one
whose context differs carries the fields that differ.  Zero repeats
nothing on its own."
  :type 'natnum
  :group 'limen-hooks)

(defcustom limen-hooks-answer-unattached nil
  "Whether a prompt from a terminal Emacs holds no session for gets context.
A hook names the hc terminal it ran in, and the context goes to the
session launched or adopted for that terminal.  A terminal Emacs never
took up - a harness running under hc on its own - gets nothing, unless
this is set, in which case its context is that of the project its
working directory lies in."
  :type 'boolean
  :group 'limen-hooks)

(defcustom limen-hooks-selection-limit 2000
  "Characters of the selected text a prompt carries.
A longer selection is cut there and the prompt says how much is left."
  :type '(integer 0)
  :group 'limen-hooks)

(defcustom limen-hooks-review-edits nil
  "Whether an agent's edit to a project file opens its diff in Emacs.
The diff opens once the edit has landed and holds nothing up; the agent
is never waiting on it.  Turning this on while `limen-hooks-mode' is
active requests the tool-use hook it needs."
  :type 'boolean
  :set (lambda (symbol value)
         (set-default symbol value)
         (when (bound-and-true-p limen-hooks-mode)
           (limen-hooks--subscribe-review)))
  :group 'limen-hooks)

(defcustom limen-hooks-review-attached-only t
  "Whether only an agent whose terminal Emacs shows has its edits reviewed.
An agent adopted quietly has a session, so its prompts carry context,
but a diff opening for an agent the user is not looking at is noise:
attach its terminal to review it.  Nil reviews every agent with a session."
  :type 'boolean
  :group 'limen-hooks)

(defcustom limen-hooks-context-attached-only t
  "Whether only an agent whose terminal Emacs shows has its prompts carry context.
Adoption is Emacs taking a handle on an agent, and an agent adopted
quietly has one without a terminal: what Emacs is looking at would
otherwise reach a pane the user is not.  Nil sends the context to every
agent Emacs holds a session for, attached or not.  The herd notices
queued for an agent reach it either way, and so does the session start,
which fires before any terminal can be attached."
  :type 'boolean
  :group 'limen-hooks)

(defcustom limen-hooks-review-function #'limen-hooks-review-with-magit
  "Function shown the absolute path of a project file an agent edited."
  :type 'function
  :group 'limen-hooks)

(defcustom limen-hooks-review-display-action
  '((display-buffer-reuse-window display-buffer-in-side-window)
    (side . left) (window-width . 0.45) (inhibit-same-window . t))
  "How the diff of an agent's edit is shown, as a `display-buffer' action.
The window is never selected: the review appears beside what the user
is doing and does not interrupt it.  It opens on the left, since the
agent's own terminal takes the right."
  :type 'sexp
  :group 'limen-hooks)

(defun limen-hooks-providers ()
  "Return the providers whose prompt hooks Limen can answer.
A harness whose extension answers the hooks counts as much as one whose
settings file Limen writes them into: what differs is who installs them,
not who answers them."
  (mapcar #'limen-provider-name
          (limen-providers-with #'limen-provider-hook-transport)))

(defun limen-hooks-installing-providers ()
  "Return the providers whose own settings file Limen installs hooks into."
  (mapcar #'limen-provider-name
          (limen-providers-with #'limen-provider-hook-settings)))

(defun limen-hooks-extension-provider-p (provider)
  "Return non-nil when PROVIDER's extension answers its hooks."
  (when-let* ((entry (limen-provider provider)))
    (eq (limen-provider-hook-transport entry) 'extension)))

(defconst limen-hooks-event-names
  '("SessionStart" "UserPromptSubmit" "PreToolUse" "PostToolUse" "Stop"
    "PostModelSwitch" "SessionEnd")
  "Every hook event Limen answers, by the name its payload carries.
A harness that names them otherwise is translated into these at its own
edge, so a subscriber reads one set of names whichever harness it hears.")

(defconst limen-hooks-status-line-event "StatusLine"
  "The event a status line sends through the hook, which no harness emits.
It is answered with an object holding `received', so the sender can
tell a payload Emacs took from one that never reached it.")

(defconst limen-hooks--context-events '(("UserPromptSubmit") ("SessionStart"))
  "Hook events context injection needs.")

(defun limen-hooks--edit-tools ()
  "Return every tool name that edits files, across providers.
Harnesses that share a lineage share tool names, and one name belongs in
the matcher once."
  (delete-dups
   (mapcan (lambda (entry) (copy-sequence (limen-provider-edit-tools entry)))
           (limen-providers))))

(defun limen-hooks--review-events ()
  "Return the (EVENT . MATCHER) spec reviewing edits needs, if any."
  (when-let* ((tools (limen-hooks--edit-tools)))
    (list (cons "PostToolUse" (string-join tools "|")))))

(defvar limen-hooks--subscriptions nil
  "Features subscribed to hook events, as (FEATURE . PLIST), oldest first.
PLIST holds the `:events' every provider installs, the `:provider-events'
only some do, and the `:function' the events are handed to.")

(defun limen-hooks--subscription-events (subscription &optional provider)
  "Return the (EVENT . MATCHER) specs SUBSCRIPTION's plist asks for.
With PROVIDER, only the provider-specific specs of that provider are
included; without one, those of every provider are."
  (let ((by-provider (plist-get subscription :provider-events)))
    (append (plist-get subscription :events)
            (if provider
                (alist-get provider by-provider)
              (apply #'append (mapcar #'cdr by-provider)))
            nil)))

(defun limen-hooks-events (&optional provider)
  "Return every (EVENT . MATCHER) spec the installed hooks must cover.
With PROVIDER, the specs that provider alone understands are included
and the other providers' left out; without one, every spec is returned,
which is what asking whether an event is still needed wants."
  (delete-dups
   (mapcan (lambda (entry)
             (limen-hooks--subscription-events (cdr entry) provider))
           limen-hooks--subscriptions)))

(defconst limen-hooks--timeout 5
  "Seconds a provider waits for the hook before continuing without it.")

(defconst limen-hooks--session-end-timeout 1
  "Seconds a provider waits for the SessionEnd hook.
Claude shares 1.5 s among every SessionEnd hook and Codex clamps them to 3 s.")

(defconst limen-hooks--live-line
  "live: `limen context`; `limen --help` lists every command"
  "Header line pointing at the CLI.")

(defvar limen-hooks-event-functions nil
  "Functions run for every answered hook event.
A feature joins through `limen-hooks-subscribe' rather than directly,
so the events it reads are installed along with it.  Each receives the
provider name, the decoded payload extended with the `server' socket
and the `pane', the hc terminal id the hook ran in, the resolved Limen
session or nil, and the request context.  The payload's `context' is
non-nil when the answer carries context: on a `UserPromptSubmit' or
`SessionStart' event, or mid-turn on one of the provider's
`turn-context-events', for an agent the hook answers.  A string a
function returns then joins that context, after the skill on
`SessionStart'; otherwise it is dropped, so a function hands over text
only when `context' says so.")

(defvar limen-hooks--drafts (make-hash-table :test #'eq)
  "Rendered text and context of the latest Herdr context per session.")

(defvar limen-hooks--pending (make-hash-table :test #'eq)
  "Context alist waiting for the next prompt hook per session.")

(defvar limen-hooks--last (make-hash-table :test #'eq)
  "Block injected by the previous prompt hook per session.")

(defvar limen-hooks--shortened (make-hash-table :test #'eq)
  "Prompts a session has taken shortened context for since its last whole one.")

;;; Settings files

(defun limen-hooks-settings-file (provider)
  "Return the settings file holding PROVIDER's hooks."
  (if-let* ((entry (limen-provider provider))
            (settings (limen-provider-hook-settings entry)))
      (funcall settings)
    (signal 'limen-invalid-arguments
            (list (format "Unsupported hook provider %s" provider)))))

(defun limen-hooks--default-command ()
  "Return the absolute `limen' launcher for installed hooks."
  (shell-quote-argument
   (or (executable-find "limen")
       (expand-file-name "bin/limen" (limen-hooks--tree)))))

(defun limen-hooks-command-line (provider)
  "Return the shell command installed for PROVIDER."
  (format "%s hook %s" (or limen-hooks-command (limen-hooks--default-command))
          provider))

(defun limen-hooks--handler (provider event)
  "Return the hook handler record installed for PROVIDER's EVENT."
  `((type . "command")
    (command . ,(limen-hooks-command-line provider))
    (timeout . ,(if (equal event "SessionEnd")
                    limen-hooks--session-end-timeout
                  limen-hooks--timeout))))

(defun limen-hooks--handler-p (handler provider)
  "Return non-nil when HANDLER is Limen's hook for PROVIDER."
  (let ((command (alist-get 'command handler)))
    (and (stringp command)
         (string-match-p (format "limen['\"]? hook %s\\'" provider) command))))

(defun limen-hooks--read-settings (file)
  "Return the parsed JSON object in FILE, or nil when it is missing or empty."
  (when (file-exists-p file)
    (with-temp-buffer
      (insert-file-contents file)
      (goto-char (point-min))
      (skip-chars-forward " \t\n")
      (unless (eobp)
        (json-parse-buffer :object-type 'alist)))))

(defun limen-hooks--write-settings (file settings)
  "Write SETTINGS to FILE as pretty-printed JSON."
  (make-directory (file-name-directory file) t)
  (with-temp-file file
    (insert (json-serialize settings))
    (json-pretty-print-buffer)
    (goto-char (point-max))
    (unless (bolp)
      (insert "\n"))))

(defun limen-hooks--event-groups (settings event)
  "Return the handler groups registered for EVENT in SETTINGS."
  (alist-get (intern event) (alist-get 'hooks settings)))

(defun limen-hooks--event-installed-p (settings event provider)
  "Return non-nil when Limen's PROVIDER hook is registered for EVENT in SETTINGS."
  (seq-some (lambda (group)
              (seq-some (lambda (handler)
                          (limen-hooks--handler-p handler provider))
                        (alist-get 'hooks group)))
            (limen-hooks--event-groups settings event)))

(defun limen-hooks--group-matcher (group)
  "Return the tool matcher of handler GROUP, or nil when it has none."
  (let ((matcher (alist-get 'matcher group)))
    (and (stringp matcher) (not (string-empty-p matcher)) matcher)))

(defun limen-hooks--spec-installed-p (settings spec provider)
  "Return non-nil when Limen's PROVIDER hook is registered for SPEC in SETTINGS.
SPEC is (EVENT . MATCHER); one event can carry a group per matcher, and
a group without one runs for every tool, so it covers any MATCHER."
  (seq-some (lambda (group)
              (and (member (limen-hooks--group-matcher group) (list nil (cdr spec)))
                   (seq-some (lambda (handler)
                               (limen-hooks--handler-p handler provider))
                             (alist-get 'hooks group))))
            (limen-hooks--event-groups settings (car spec))))

(defun limen-hooks-installed-p (provider &optional specs)
  "Return non-nil when PROVIDER runs Limen's hooks for every spec.
SPECS limits the check to those (EVENT . MATCHER) specs.  An
extension answers whatever Limen asks of it as soon as it is loaded,
so there is nothing to install and nothing to find missing."
  (if (limen-hooks-extension-provider-p provider)
      t
    (let ((settings (limen-hooks--read-settings
                     (limen-hooks-settings-file provider))))
      (seq-every-p (lambda (spec)
                     (limen-hooks--spec-installed-p settings spec provider))
                   (or specs (limen-hooks-events provider))))))

(defun limen-hooks--settings-events (settings)
  "Return the names of every event SETTINGS registers handlers for."
  (mapcar (lambda (entry) (symbol-name (car entry)))
          (alist-get 'hooks settings)))

(defun limen-hooks-any-installed-p (provider)
  "Return non-nil when PROVIDER's settings run Limen's hook for some event."
  (let ((settings (limen-hooks--read-settings
                   (limen-hooks-settings-file provider))))
    (seq-some (lambda (event)
                (limen-hooks--event-installed-p settings event provider))
              (limen-hooks--settings-events settings))))

(defun limen-hooks--read-provider ()
  "Read a hook provider from the minibuffer."
  (list (intern (completing-read "Provider: "
                                 (mapcar #'symbol-name
                                         (limen-hooks-installing-providers))
                                 nil t))))

;;;###autoload
(defun limen-hooks-install (provider)
  "Install Limen's prompt hooks into PROVIDER's settings."
  (interactive (limen-hooks--read-provider))
  (let* ((file (limen-hooks-settings-file provider))
         (settings (limen-hooks--read-settings file))
         (hooks (alist-get 'hooks settings))
         changed)
    (pcase-dolist (`(,event . ,matcher) (limen-hooks-events provider))
      (unless (limen-hooks--spec-installed-p settings (cons event matcher) provider)
        (setf (alist-get (intern event) hooks)
              (vconcat (limen-hooks--event-groups settings event)
                       (vector
                        (append (and matcher `((matcher . ,matcher)))
                                `((hooks . ,(vector (limen-hooks--handler provider event)))))))
              changed t)
        (setf (alist-get 'hooks settings) hooks)))
    (when changed
      (limen-hooks--write-settings file settings))
    (when (called-interactively-p 'any)
      (message "Limen %s hooks %s in %s" provider
               (if changed "installed" "already present") file))
    changed))

(defun limen-hooks--remove-groups (provider predicate)
  "Remove Limen's handlers from PROVIDER's handler groups PREDICATE selects.
PREDICATE is called with a group's event name and tool matcher.  A group
left without handlers goes, and so does an event left without groups.
Return non-nil when the settings changed."
  (let* ((file (limen-hooks-settings-file provider))
         (settings (limen-hooks--read-settings file))
         (hooks (alist-get 'hooks settings))
         changed)
    (dolist (event (limen-hooks--settings-events settings))
      (let* ((touched nil)
             (groups
              (seq-remove
               (lambda (group) (zerop (length (alist-get 'hooks group))))
               (mapcar
                (lambda (group)
                  (let* ((handlers (alist-get 'hooks group))
                         (kept (seq-remove (lambda (handler)
                                             (limen-hooks--handler-p handler provider))
                                           handlers)))
                    (if (and (/= (length kept) (length handlers))
                             (funcall predicate event (limen-hooks--group-matcher group)))
                        (progn
                          (setq touched t)
                          (mapcar (lambda (entry)
                                    (if (eq (car entry) 'hooks)
                                        (cons 'hooks (vconcat kept))
                                      entry))
                                  group))
                      group)))
                (limen-hooks--event-groups settings event)))))
        (when touched
          (if groups
              (setf (alist-get (intern event) hooks) (vconcat groups))
            (setq hooks (assq-delete-all (intern event) hooks)))
          (setq changed t))))
    (when changed
      (if hooks
          (setf (alist-get 'hooks settings) hooks)
        (setq settings (assq-delete-all 'hooks settings)))
      (limen-hooks--write-settings file settings))
    changed))

;;;###autoload
(defun limen-hooks-uninstall (provider)
  "Remove Limen's prompt hooks from PROVIDER's settings."
  (interactive (limen-hooks--read-provider))
  (let ((changed (limen-hooks--remove-groups provider #'always)))
    (when (called-interactively-p 'any)
      (message "Limen %s hooks %s in %s" provider
               (if changed "removed" "not present")
               (limen-hooks-settings-file provider)))
    changed))

(defun limen-hooks-install-all (&optional ask features)
  "Install the missing events for every provider.
With ASK in an interactive session, confirm each provider first, naming
FEATURES in the question.  Return the providers whose settings changed; a
provider whose settings cannot be written is reported and skipped."
  (seq-filter (lambda (provider)
                (condition-case err
                    (and (not (limen-hooks-installed-p provider))
                         (or (not ask) noninteractive
                             (y-or-n-p (format "Install Limen %shooks into %s? "
                                               (if features
                                                   (concat (string-join features " and ") " ")
                                                 "")
                                               (limen-hooks-settings-file provider))))
                         (limen-hooks-install provider))
                  (error
                   (message "Limen hooks: %s" (error-message-string err))
                   nil)))
              (limen-hooks-installing-providers)))

(defvar limen-hooks--requests nil
  "Features whose hooks wait for the next coalesced install.")

(defvar limen-hooks--request-timer nil
  "Timer running the coalesced install after the current command.")

(defun limen-hooks--run-requests ()
  "Install the hooks every pending feature asked for, prompting once per provider."
  (let ((features (nreverse limen-hooks--requests)))
    (setq limen-hooks--requests nil
          limen-hooks--request-timer nil)
    (when features
      (limen-hooks-install-all t features))))

(defun limen-hooks-request-install (feature)
  "Install the missing hooks FEATURE needs.
Requests made by the same command, or during startup, share one prompt
per provider; in batch they install at once."
  (cl-pushnew feature limen-hooks--requests :test #'equal)
  (cond
   (noninteractive (limen-hooks--run-requests))
   ((null limen-hooks--request-timer)
    (setq limen-hooks--request-timer
          (run-with-timer 0 nil #'limen-hooks--run-requests)))))

(cl-defun limen-hooks-subscribe (feature &key events provider-events function)
  "Subscribe FEATURE, a name the install prompt shows, to hook events.
EVENTS lists the (EVENT . MATCHER) specs every provider installs, and
PROVIDER-EVENTS maps a provider to the specs it alone installs, for an
event the others have no notion of.  MATCHER is nil or the provider's
tool matcher string.  FUNCTION joins `limen-hooks-event-functions'.
Subscribing again replaces what FEATURE asked for before.  The missing
hooks are requested as `limen-hooks-request-install' requests them."
  (dolist (spec (append events (apply #'append (mapcar #'cdr provider-events))))
    (unless (member (car spec) limen-hooks-event-names)
      (signal 'limen-invalid-arguments
              (list (format "Unknown hook event %s" (car spec))))))
  (let ((subscription (list :events events :provider-events provider-events
                            :function function))
        (entry (assoc feature limen-hooks--subscriptions)))
    (when-let* ((previous (plist-get (cdr entry) :function)))
      (remove-hook 'limen-hooks-event-functions previous))
    (if entry
        (setcdr entry subscription)
      (setq limen-hooks--subscriptions
            (append limen-hooks--subscriptions
                    (list (cons feature subscription))))))
  (when function
    (add-hook 'limen-hooks-event-functions function))
  (limen-hooks-request-install feature))

(defun limen-hooks-unsubscribe (feature)
  "Drop FEATURE's subscription and the hooks nothing else still needs.
Each provider loses the specs FEATURE asked of it that no remaining
subscription asks for; a provider whose settings cannot be written is
reported and skipped."
  (when-let* ((entry (assoc feature limen-hooks--subscriptions)))
    (setq limen-hooks--subscriptions (delq entry limen-hooks--subscriptions))
    (when-let* ((function (plist-get (cdr entry) :function)))
      (remove-hook 'limen-hooks-event-functions function))
    (dolist (provider (limen-hooks-installing-providers))
      (let* ((needed (limen-hooks-events provider))
             (dropped (seq-remove
                       (lambda (spec) (member spec needed))
                       (limen-hooks--subscription-events (cdr entry) provider))))
        (when dropped
          (condition-case err
              (limen-hooks--remove-groups
               provider
               (lambda (event matcher) (member (cons event matcher) dropped)))
            (error
             (message "Limen hooks: %s" (error-message-string err)))))))))

;;; Holder process

(defcustom limen-hooks-io-program nil
  "The `limen-io' binary that serves hooks.
Nil runs the one on the variable `exec-path', else the one built in
Limen's tree."
  :type '(choice (const nil) file)
  :group 'limen-hooks)

(defcustom limen-hooks-io-deadline 50
  "Milliseconds a prompt hook waits for Emacs to render its context.
A render that comes later reaches the agent with its next hook that can
carry context."
  :type 'natnum
  :group 'limen-hooks)

(defconst limen-hooks--io-not-owner 3
  "The exit status of a holder that found another one serving hooks.")

(defconst limen-hooks--io-retry 30
  "Seconds before a non-owning Emacs tries to start its holder again.")

(defvar limen-hooks--io nil
  "The holder process this Emacs runs, or nil.")

(defvar limen-hooks--io-frames nil
  "Frames from the holder waiting for dispatch, in order.")

(defvar limen-hooks--io-timer nil
  "The timer dispatching `limen-hooks--io-frames', or nil.")

(defvar limen-hooks--io-restart nil
  "The timer starting the holder again, or nil.")

(defun limen-hooks--tree ()
  "Return the directory of Limen's source tree."
  (file-name-directory
   (file-truename (or (locate-library "limen-hooks.el" t)
                      (locate-library "limen-hooks")
                      load-file-name))))

(defun limen-hooks--io-program ()
  "Return the holder binary to run."
  (or limen-hooks-io-program
      (executable-find "limen-io")
      (expand-file-name "target/release/limen-io" (limen-hooks--tree))))

(defun limen-hooks--io-context-events ()
  "Return, per provider, the events whose hook can carry context."
  (mapcar (lambda (provider)
            (cons provider
                  (vconcat (append (mapcar #'car limen-hooks--context-events)
                                   (limen-hooks--turn-context-events
                                    (symbol-name provider))))))
          (limen-hooks-providers)))

(defun limen-hooks--io-send (frame)
  "Send FRAME, an alist, to the holder as one line."
  (when (process-live-p limen-hooks--io)
    (process-send-string limen-hooks--io (concat (json-serialize frame) "\n"))))

(defun limen-hooks--io-serve (frame)
  "Dispatch the hook request in FRAME and send the holder its answer."
  (let ((response (condition-case err
                      (limen-server-dispatch (alist-get 'request frame))
                    (error (message "Limen hooks: %s" (error-message-string err))
                           "5:"))))
    (limen-hooks--io-send `((type . "reply")
                            (id . ,(alist-get 'id frame))
                            (response . ,response)))))

(defun limen-hooks--io-dispatch ()
  "Serve queued holder frames until input arrives, prompts first."
  (setq limen-hooks--io-timer nil)
  (while (and limen-hooks--io-frames (not (input-pending-p)))
    (limen-hooks--io-serve (pop limen-hooks--io-frames)))
  (when limen-hooks--io-frames
    (setq limen-hooks--io-timer
          (run-at-time 0.02 nil #'limen-hooks--io-dispatch))))

(defun limen-hooks--io-enqueue (frame)
  "Queue FRAME for dispatch; a frame its hook waits for goes ahead of the others."
  (setq limen-hooks--io-frames
        (if (eq (alist-get 'wait frame) t)
            (let ((waiting (seq-take-while (lambda (queued) (eq (alist-get 'wait queued) t))
                                           limen-hooks--io-frames)))
              (append waiting (list frame) (nthcdr (length waiting) limen-hooks--io-frames)))
          (append limen-hooks--io-frames (list frame))))
  (unless limen-hooks--io-timer
    (setq limen-hooks--io-timer (run-at-time 0 nil #'limen-hooks--io-dispatch))))

(defun limen-hooks--io-filter (process output)
  "Queue each complete line PROCESS wrote in OUTPUT."
  (let ((lines (split-string (concat (process-get process 'partial) output) "\n")))
    (process-put process 'partial (car (last lines)))
    (dolist (line (butlast lines))
      (unless (string-empty-p line)
        (condition-case nil
            (limen-hooks--io-enqueue
             (json-parse-string line :object-type 'alist :false-object nil))
          (json-error (message "Limen hooks: unreadable frame from limen-io")))))))

(defun limen-hooks--io-sentinel (process _event)
  "Start the holder again after PROCESS, the holder, ends while hooks are on."
  (unless (process-live-p process)
    (when (eq process limen-hooks--io)
      (setq limen-hooks--io nil))
    (when (and limen-hooks-mode (not limen-hooks--io-restart))
      (setq limen-hooks--io-restart
            (run-at-time (if (eql (process-exit-status process) limen-hooks--io-not-owner)
                             limen-hooks--io-retry
                           1)
                         nil #'limen-hooks--io-start)))))

(defun limen-hooks--io-start ()
  "Start the holder unless it runs or its binary is missing."
  (setq limen-hooks--io-restart nil)
  (let ((program (limen-hooks--io-program)))
    (when (and (not (process-live-p limen-hooks--io)) (file-executable-p program))
      (setq limen-hooks--io
            (make-process :name "limen-io"
                          :command (list program "serve")
                          :connection-type 'pipe
                          :coding 'utf-8-unix
                          :noquery t
                          :stderr (get-buffer-create " *limen-io*")
                          :filter #'limen-hooks--io-filter
                          :sentinel #'limen-hooks--io-sentinel))
      (process-put limen-hooks--io 'partial "")
      (limen-hooks--io-send `((type . "hello")
                              (version . 1)
                              (deadline_ms . ,limen-hooks-io-deadline)
                              (context_events . ,(limen-hooks--io-context-events)))))))

(defun limen-hooks--io-stop ()
  "Stop the holder and forget its queued frames."
  (dolist (timer (list limen-hooks--io-timer limen-hooks--io-restart))
    (when timer (cancel-timer timer)))
  (setq limen-hooks--io-timer nil
        limen-hooks--io-restart nil
        limen-hooks--io-frames nil)
  (when (process-live-p limen-hooks--io)
    (delete-process limen-hooks--io))
  (setq limen-hooks--io nil))

;;; Herdr panes

(defun limen-hooks-agent-for (payload agents)
  "Return the Herdr agent entry among AGENTS whose hook sent PAYLOAD, or nil.
The pane and server the hook ran in identify it; failing those, the
harness session id Herdr reports for the agent."
  (let ((pane (alist-get 'pane payload))
        (server (limen-server-key (alist-get 'server payload)))
        (session (alist-get 'session_id payload)))
    (or (when (and (stringp pane) (not (string-empty-p pane)))
          (seq-find (lambda (agent)
                      (and (equal (alist-get 'terminal_id agent) pane)
                           (equal (limen-server-key
                                   (alist-get 'server_key agent))
                                  server)))
                    agents))
        (when (and (stringp session) (not (string-empty-p session)))
          (seq-find (lambda (agent)
                      (equal (alist-get 'value (alist-get 'agent_session agent))
                             session))
                    agents)))))

;;; Prompt context

(defun limen-hooks--forget (session)
  "Drop every record kept for SESSION."
  (remhash session limen-hooks--drafts)
  (remhash session limen-hooks--pending)
  (remhash session limen-hooks--last)
  (remhash session limen-hooks--shortened))

(defun limen-hooks--draft (session context _root text)
  "Remember CONTEXT and its rendered TEXT as SESSION's latest draft."
  (puthash session (cons text context) limen-hooks--drafts))

(defun limen-hooks--compose (target text context)
  "Return TEXT alone when CONTEXT will reach TARGET through its prompt hook.
The hook carries the draft recorded for TARGET's session when CONTEXT is
its rendering, and a snapshot taken here when it is not.  Return nil,
letting Herdr append CONTEXT to the message, when TARGET's provider has
no hook installed, no session answers for its pane, or the buffer sent
from gives no snapshot."
  (when (and limen-hooks-mode context)
    (when-let* ((agent-session (condition-case nil
                                   (herdr-agent-resolve-session target)
                                 (error nil)))
                (session (limen-herdr-session-for agent-session))
                ((limen-hooks-installed-p (limen-session-provider session)
                                          limen-hooks--context-events)))
      (let ((draft (gethash session limen-hooks--drafts)))
        (remhash session limen-hooks--drafts)
        (when-let* ((pending (if (equal (car draft) context)
                                 (cdr draft)
                               (condition-case nil
                                   (limen-herdr--send-context-snapshot session)
                                 (error nil)))))
          ;; Herdr quotes a selected region in the message itself.
          (puthash session (if (alist-get 'selected pending)
                               (cons '(quoted . t) pending)
                             pending)
                   limen-hooks--pending)
          text)))))

(defun limen-hooks--queue-push (session context _root)
  "Carry CONTEXT on SESSION's next prompt when its provider has hooks installed."
  (when (and limen-hooks-mode
             (not (limen-session-closed-p session))
             (limen-hooks-installed-p (limen-session-provider session)
                                      limen-hooks--context-events))
    (puthash session context limen-hooks--pending)
    t))

(defun limen-hooks--session (id server pane context)
  "Return the session the hook came from, or nil.
ID names it outright; failing that the SERVER and PANE the hook ran in
name the session launched or adopted there.  With
`limen-hooks-answer-unattached', an open session rooted at CONTEXT's
project answers for a pane Emacs never took up."
  (or (and (stringp id) (not (string-empty-p id)) (limen-find-session id))
      (and server pane
           (limen-find-session-at (cons (limen-server-key server) pane)))
      (when-let* ((limen-hooks-answer-unattached)
                  (root (limen-request-project-root context)))
        (catch 'found
          (maphash (lambda (session _)
                     (when (and (not (limen-session-closed-p session))
                                (equal (limen-session-project-root session)
                                       (directory-file-name root)))
                       (throw 'found session)))
                   limen--sessions)
          nil))))

(defun limen-hooks--trace-entry (record root)
  "Return RECORD's trail entry relative to ROOT with its settled lines, or nil.
A redacted record and a terminal give nothing."
  (unless (or (alist-get 'redacted record)
              (when-let* ((mode (alist-get 'major_mode record)))
                (seq-some (lambda (terminal)
                            (provided-mode-derived-p (intern mode) terminal))
                          limen-focus-terminal-modes)))
    (let ((file (alist-get 'file record))
          (lines (seq-uniq (seq-filter #'integerp
                                       (mapcar (lambda (point) (alist-get 'line point))
                                               (alist-get 'points record))))))
      (concat (if file
                  (limen-herdr--context-path file root)
                (limen-herdr--buffer-label (alist-get 'name record)))
              (if lines (concat ":" (mapconcat #'number-to-string lines ",")) "")))))

(defun limen-hooks--trace-line (root)
  "Return the `trace:' header line for ROOT, or nil without a trail."
  (when (and limen-trail-mode (> limen-hooks-recent-limit 0))
    (let* ((request (limen-make-request :interface 'cli :source 'hook
                                        :project-root root
                                        :frame (selected-frame)
                                        :window (selected-window)))
           (entries (seq-take
                     (delq nil (mapcar (lambda (record)
                                         (limen-hooks--trace-entry record root))
                                       (limen-trail--list nil request)))
                     limen-hooks-recent-limit)))
      (when entries
        (format "trace: %s (newest first)" (string-join entries " · "))))))

(defun limen-hooks--origin (context session root)
  "Return where SESSION's prompt was sent from, relative to ROOT, or nil.
A message sent from a buffer, as CONTEXT records it, names the place
point stood, or the region it quotes.  A prompt typed into a terminal
names the terminal."
  (cond
   ((alist-get 'items context) nil)
   (context
    (when-let* ((where (or (limen-herdr--context-path (alist-get 'path context) root)
                           (limen-herdr--buffer-label (alist-get 'buffer context)))))
      (let ((position
             (limen-herdr--position-text
              (if (alist-get 'selected context)
                  context
                `((line . ,(or (alist-get 'point_line context) (alist-get 'line context)))
                  (column . ,(or (alist-get 'point_column context)
                                 (alist-get 'column context))))))))
        (concat where (if position (concat ":" position) "")))))
   ((limen--terminal-window-p (selected-window))
    (let ((buffer (window-buffer (selected-window))))
      (concat (limen-herdr--buffer-label (buffer-name buffer))
              (if (and session (eq buffer (limen-herdr-terminal-buffer session)))
                  " (this agent)"
                ""))))))

(defun limen-hooks--fence (text)
  "Return TEXT as a fenced block on its own paragraph."
  (format "\n\n```\n%s\n```" (string-trim-right text)))

(defun limen-hooks--selection-block (context)
  "Return the fenced region CONTEXT was sent with, or nil.
Nothing is returned without a selected region or when the message quotes
it already.  A selection longer than `limen-hooks-selection-limit' is
cut there."
  (when-let* (((alist-get 'selected context))
              ((not (alist-get 'quoted context)))
              (text (alist-get 'text context))
              ((not (string-blank-p text))))
    (let ((rest (- (length text) limen-hooks-selection-limit)))
      (concat (limen-hooks--fence
               (if (> rest 0) (substring text 0 limen-hooks-selection-limit) text))
              (if (> rest 0)
                  (format "\n(%d more characters selected)" rest)
                "")))))

(defun limen-hooks--render (context session root)
  "Return the context block for SESSION's prompt, sent with CONTEXT, below ROOT."
  (let* ((items (alist-get 'items context))
         (files (when (and (vectorp items) (> (length items) 0))
                  (cons "files:"
                        (mapcar (lambda (item)
                                  (limen-herdr--context-item-text item root))
                                items))))
         (origin (limen-hooks--origin context session root))
         (extra (mapcan (lambda (function)
                          (copy-sequence (funcall function context root)))
                        limen-herdr-context-fields-functions))
         (trace (limen-hooks--trace-line root)))
    (concat
     "Emacs context\n"
     (string-join (append files
                          (and origin (list (concat "sent from: " origin)))
                          extra
                          (and trace (list trace))
                          (list limen-hooks--live-line))
                  "\n")
     (or (limen-hooks--selection-block context) ""))))

(defun limen-hooks--block-parts (block)
  "Return BLOCK as its heading, its field lines, and the text below them."
  (let* ((fence (string-search "\n```" block))
         (head (if fence (substring block 0 fence) block))
         (body (if fence (substring block fence) ""))
         (lines (split-string head "\n")))
    (list (car lines) (cdr lines) body)))

(defun limen-hooks--field-name (line)
  "Return the name LINE gives its value, or LINE itself."
  (if (string-match "\\`\\([a-z_]+\\(?: [a-z_]+\\)*\\):" line)
      (match-string 1 line)
    line))

(defun limen-hooks--changed-fields (block last)
  "Return BLOCK with the fields LAST already carried left out, or nil.
Nothing comes back when a field the agent was told changed cannot be
told apart from one it was not: an unnamed line, or a changed body."
  (pcase-let ((`(,heading ,lines ,body) (limen-hooks--block-parts block))
              (`(,_ ,last-lines ,last-body) (limen-hooks--block-parts last)))
    (when (and (equal body last-body)
               (seq-every-p (lambda (line)
                              (not (equal line (limen-hooks--field-name line))))
                            (append lines last-lines)))
      (let* ((changed (seq-remove (lambda (line) (member line last-lines)) lines))
             (kept (seq-filter (lambda (line) (member line last-lines)) lines))
             (names (mapcar #'limen-hooks--field-name lines))
             (removed (seq-remove (lambda (name) (member name names))
                                  (mapcar #'limen-hooks--field-name last-lines))))
        (when (or changed removed)
          (string-join
           (append (list (concat heading " — changed since the last prompt"))
                   changed
                   (when removed
                     (list (format "removed: %s" (string-join removed ", "))))
                   (when kept
                     (list (format "unchanged: %s"
                                   (string-join
                                    (mapcar #'limen-hooks--field-name kept)
                                    ", ")))))
           "\n"))))))

(defun limen-hooks--prompt-context (session root)
  "Return the context injected into SESSION's next prompt below ROOT.
An explicit send, and every `limen-hooks-context-repeat' prompt,
carries the whole block; in between a prompt carries the fields that
changed, or one line saying the context stands as it was."
  (let ((pending (and session (gethash session limen-hooks--pending))))
    (when session
      (remhash session limen-hooks--pending))
    (let* ((block (limen-hooks--render pending session root))
           (last (and session (gethash session limen-hooks--last)))
           (shortened (and session (gethash session limen-hooks--shortened 0)))
           (whole (lambda ()
                    (puthash session block limen-hooks--last)
                    (puthash session 0 limen-hooks--shortened)
                    block))
           (short (lambda (text)
                    (puthash session block limen-hooks--last)
                    (puthash session (1+ shortened) limen-hooks--shortened)
                    text)))
      (cond
       ((null session) block)
       (pending (funcall whole))
       ((null last) (funcall whole))
       ((and (> limen-hooks-context-repeat 0)
             (>= shortened limen-hooks-context-repeat))
        (funcall whole))
       ((equal block last)
        (funcall short
                 "Emacs context: unchanged; `limen context` reads the live state."))
       ((limen-hooks--changed-fields block last)
        (funcall short (limen-hooks--changed-fields block last)))
       (t (funcall whole))))))

(defun limen-hooks--decode (value)
  "Decode the Base64 request field VALUE, or return nil."
  (when (and (stringp value) (not (string-empty-p value)))
    (condition-case nil
        (decode-coding-string (base64-decode-string value) 'utf-8)
      (error (signal 'limen-invalid-request '("Malformed hook request"))))))

(defun limen-hooks--display-review (buffer)
  "Show BUFFER per `limen-hooks-review-display-action' and return its window."
  (display-buffer buffer limen-hooks-review-display-action))

(defun limen-hooks--revert-visiting (file)
  "Bring an unmodified buffer visiting FILE up to date with the disk."
  (when-let* ((buffer (get-file-buffer file))
              ((not (buffer-modified-p buffer))))
    (with-current-buffer buffer
      (revert-buffer t t t))))

(defun limen-hooks-review-with-magit (file)
  "Show what changed in FILE's repository, without taking the window.
A Magit diff of the repository's unstaged changes, so an agent's edits
add up in one buffer per repository as they land.  A file git does not
track yet has no diff, so the file itself is shown instead.  Without
Magit, a VC diff of FILE.  An unmodified buffer visiting FILE is
reverted first, so the editor shows the edit too."
  (limen-hooks--revert-visiting file)
  (let ((default-directory (file-name-directory file)))
    (cond
     ((not (require 'magit nil t))
      (with-current-buffer (find-file-noselect file)
        (let ((display-buffer-overriding-action limen-hooks-review-display-action))
          (vc-diff))))
     ((magit-file-tracked-p (magit-file-relative-name file))
      (let ((magit-display-buffer-noselect t)
            (magit-display-buffer-function #'limen-hooks--display-review))
        (magit-diff-unstaged)))
     (t
      (limen-hooks--display-review (find-file-noselect file))))))

(defun limen-hooks--review-edit (provider payload session request)
  "Open the diff of the project file PROVIDER's edit tool changed, per PAYLOAD.
Only an agent Emacs holds a SESSION for is reviewed, within that
session's project, and with `limen-hooks-review-attached-only' one whose
terminal Emacs shows; with `limen-hooks-answer-unattached' the project of
REQUEST stands in.  Runs after the hook has answered, so the agent never
waits on it."
  (when (and limen-hooks-review-edits
             (or session limen-hooks-answer-unattached)
             (or (not limen-hooks-review-attached-only)
                 (and session (limen-herdr-attached-p session)))
             (equal (alist-get 'hook_event_name payload) "PostToolUse"))
    (when-let* ((entry (limen-provider provider))
                ((member (alist-get 'tool_name payload)
                         (limen-provider-edit-tools entry)))
                (file (alist-get 'file_path (alist-get 'tool_input payload)))
                ((stringp file))
                (root (if session
                          (limen-session-project-root session)
                        (limen-request-project-root request)))
                ((limen-project-file-p file root)))
      (run-at-time 0 nil limen-hooks-review-function (expand-file-name file))
      nil)))

(defun limen-hooks--context-wanted-p (session)
  "Return non-nil when SESSION's prompts are to carry Emacs context."
  (or (not limen-hooks-context-attached-only)
      (and session (limen-herdr-attached-p session))))

(defun limen-hooks--turn-context-events (provider)
  "Return the events PROVIDER, a name, reads context from mid-turn."
  (when-let* ((entry (limen-provider (intern provider))))
    (limen-provider-turn-context-events entry)))

(defun limen-hooks--prompt-id (provider payload)
  "Return the id PROVIDER's hook PAYLOAD gives the prompt it belongs to.
Every event of one turn gives the same id: Claude's `prompt_id', Codex's
`turn_id', the one the Pi extension mints.  Nil comes back for a
payload without one."
  (let ((id (alist-get (if (equal provider "codex") 'turn_id 'prompt_id) payload)))
    (and (stringp id) (not (string-empty-p id)) id)))

(defun limen-hooks-output (request context)
  "Return the hook output for the CLI REQUEST in CONTEXT, or an empty string."
  (let ((provider (alist-get 'provider request)))
    (unless (and (stringp provider)
                 (memq (intern provider) (limen-hooks-providers)))
      (signal 'limen-invalid-request '("Unsupported hook provider")))
    (let* ((payload (when-let* ((text (limen-hooks--decode
                                       (alist-get 'payload_base64 request))))
                      (condition-case nil
                          (json-parse-string text :object-type 'alist)
                        (error (signal 'limen-invalid-request
                                       '("Malformed hook payload"))))))
           (event (alist-get 'hook_event_name payload))
           (server (limen-hooks--decode (alist-get 'server_base64 request)))
           (pane (limen-hooks--decode (alist-get 'pane_base64 request)))
           (session (limen-hooks--session
                     (limen-hooks--decode (alist-get 'session_base64 request))
                     server pane context))
           (root (if session
                     (limen-session-project-root session)
                   (limen-request-project-root context)))
           (answered (or session limen-hooks-answer-unattached))
           (turn-p (member event (limen-hooks--turn-context-events provider)))
           (prompt-id (limen-hooks--prompt-id provider payload))
           (payload (append (assq-delete-all 'prompt_id payload)
                            (and prompt-id `((prompt_id . ,prompt-id)))
                            `((server . ,server) (pane . ,pane)
                              (context . ,(and answered
                                               (or turn-p
                                                   (member event '("UserPromptSubmit"
                                                                   "SessionStart")))
                                               t)))))
           (extra (delq nil
                        (mapcar (lambda (function)
                                  (let ((value (funcall function provider payload
                                                        session context)))
                                    (and (stringp value)
                                         (not (string-empty-p value))
                                         value)))
                                limen-hooks-event-functions)))
           (text (when answered
                   (pcase event
                     ((guard turn-p) (string-join extra "\n\n"))
                     ("SessionStart"
                      (string-join (cons (limen-skill context) extra) "\n\n"))
                     ("UserPromptSubmit"
                      (string-join
                       (delq nil
                             (cons (and (limen-hooks--context-wanted-p session)
                                        (limen-hooks--prompt-context session root))
                                   extra))
                       "\n\n"))
                     (_ nil)))))
      (cond
       ((equal event limen-hooks-status-line-event)
        (json-serialize '((received . t))))
       ((and text (not (string-empty-p text)))
        (json-serialize
         `((hookSpecificOutput . ((hookEventName . ,event)
                                  (additionalContext . ,text))))))
       (t "")))))

(defun limen-hooks--subscribe-review ()
  "Subscribe edit review while it is asked for, and drop it once it is not."
  (if limen-hooks-review-edits
      (limen-hooks-subscribe "review" :events (limen-hooks--review-events)
                             :function #'limen-hooks--review-edit)
    (limen-hooks-unsubscribe "review")))

(add-hook 'limen-session-close-hook #'limen-hooks--forget)
(add-hook 'limen-herdr-context-hook #'limen-hooks--draft)
(add-hook 'limen-herdr-push-functions #'limen-hooks--queue-push)
(add-hook 'herdr-message-compose-functions #'limen-hooks--compose)

;;;###autoload
(define-minor-mode limen-hooks-mode
  "Inject Emacs context through agent prompt hooks instead of the message body.
Enabling subscribes the context hook events, and the edit review ones
under `limen-hooks-review-edits', which asks once per provider whose
settings lack them after the current command; Herdr messages to a
provider with installed hooks then carry only their text.  Enabling
also starts `limen-io', which answers hooks so agents never wait on
Emacs; Emacs serves its requests when input leaves it time.  Disabling
unsubscribes them again and stops it."
  :global t
  :group 'limen-hooks
  (cond
   (limen-hooks-mode
    (limen-hooks-subscribe "context" :events limen-hooks--context-events)
    (limen-hooks--subscribe-review)
    (limen-hooks--io-start))
   (t
    (limen-hooks--io-stop)
    (limen-hooks-unsubscribe "review")
    (limen-hooks-unsubscribe "context"))))

(provide 'limen-hooks)
;;; limen-hooks.el ends here
