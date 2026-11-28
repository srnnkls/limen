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
(require 'filenotify)
(require 'json)
(require 'seq)
(require 'limen)
(require 'limen-provider)
(require 'limen-herdr)
(require 'limen-hooks-domain)
(require 'limen-hooks-wire)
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
Nil resolves `limen' on variable `exec-path', then the package's bin/limen."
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
  "Whether a prompt from a pane Emacs holds no session for still gets context.
A hook names the pane it ran in, and the context goes to the session
launched or adopted for that pane.  A pane Emacs never took up - a
harness running under Herdr on its own - gets nothing, unless this is
set, in which case its context is that of the project its working
directory lies in."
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

(defvar limen-hooks-event-functions nil
  "Functions run once per drained hook event.
A feature joins through `limen-hooks-subscribe' rather than directly,
so the events it reads are installed along with it.  Each receives the
provider name, the decoded payload extended with the `server' and `pane'
of the Herdr pane, the line's epoch seconds `ts' and `replay', non-nil
for a line from before this Emacs owned the root, the resolved Limen
session or nil, and the request context.  The payload's `context' is
non-nil for a `UserPromptSubmit' event, or one of the provider's
`turn-context-events', of an agent Limen answers, whether or not the
hook printed context.  What a function returns is ignored.")

(defvar limen-hooks--drafts (make-hash-table :test #'eq)
  "Rendered text and context of the latest Herdr context per session.")

(defvar limen-hooks--pending (make-hash-table :test #'eq)
  "Context alist waiting for the next prompt hook per session.")

(defvar limen-hooks--last (make-hash-table :test #'eq)
  "Block injected by the previous prompt hook per session.")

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
       (expand-file-name
        "bin/limen"
        (file-name-directory (or (locate-library "limen-hooks") load-file-name))))))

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
  (limen-hooks--tick)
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
             (message "Limen hooks: %s" (error-message-string err)))))))
    (unless limen-hooks--subscriptions
      (limen-hooks--release))))

;;; Hook transport

(defcustom limen-hooks-runtime-directory nil
  "Runtime root the hooks append their events to and read answers from.
Nil derives it at call time as `limen hook' does: $LIMEN_RUNTIME_DIR,
else $XDG_RUNTIME_DIR/limen, else ${TMPDIR:-/tmp}/limen-$USER."
  :type '(choice (const :tag "Derive" nil) directory)
  :group 'limen-hooks)

(defcustom limen-hooks-log-cap 16777216
  "Bytes from which a hook appends no more to a session's current log."
  :type '(integer 1)
  :group 'limen-hooks)

(defconst limen-hooks--draining-file "draining"
  "Root file the owner keeps while any subscription exists.
It records the log cap; a hook appends only while it exists.")

(defconst limen-hooks--alive-file "alive"
  "Root file holding the epoch seconds of the owner's last fallback tick.")

(defconst limen-hooks--directory-files
  '((log . "events.log")
    (rotated-log . "events.log.1")
    (offset . "offset")
    (cursor . "cursor")
    (answers . "answers")
    (notices . "notices")
    (claimed . "claimed")
    (payloads . "payloads"))
  "The file names of a session directory, by the name each seam uses.")

(defun limen-hooks--directory-file (directory name)
  "Return the absolute file name NAME has in DIRECTORY.
NAME is a key of `limen-hooks--directory-files'."
  (expand-file-name (alist-get name limen-hooks--directory-files)
                    (limen-hooks-directory-path directory)))

(defconst limen-hooks--spill-cap 65536
  "Most bytes a generation publishes as the spill threshold.
The hook appends an inline line in one write only up to this size, so
concurrent hooks never interleave their lines.")

(defcustom limen-hooks-spill-bytes 65536
  "Bytes from which a hook writes its payload to a file beside its log line.
A generation publishes at most `limen-hooks--spill-cap', which keeps an
inline log line one write."
  :type '(integer 1)
  :group 'limen-hooks)

(defcustom limen-hooks-drain-interval 2
  "Seconds between the fallback ticks that keep the runtime root owned."
  :type 'number
  :group 'limen-hooks)

(defcustom limen-hooks-drain-batch 200
  "Lines one drain callback hands to the subscribers before it yields.
The lines left over drain from a zero-delay timer."
  :type '(integer 1)
  :group 'limen-hooks)

(defcustom limen-hooks-idle-directory-age 86400
  "Seconds a drained session directory without answers stays before it retires."
  :type 'natnum
  :group 'limen-hooks)

(defconst limen-hooks--owner-file "owner"
  "Root symlink whose target is the instance id of the Emacs owning the root.")

(defconst limen-hooks--generation-linger 10
  "Seconds a generation stays on disk after it stopped being current.")

(defvar limen-hooks--runtime nil
  "The `limen-hooks-runtime' of the root this Emacs last used, or nil.")

(defvar limen-hooks--self nil
  "This Emacs's `limen-hooks-instance', once read.")

(defvar limen-hooks--notice-counter 0
  "Notices this instance has held.")

(defvar limen-hooks--tick-timer nil
  "Fallback timer running while any subscription exists.")

(defvar limen-hooks--draining nil
  "Non-nil while a drain runs, so that nothing it calls re-enters one.")

(defvar limen-hooks--refresh-timer nil
  "Idle timer republishing what moved only a traced buffer's tick, or nil.")

(defvar limen-hooks--drain-timer nil
  "Zero-delay timer resuming a drain that stopped at its batch.")

(defvar limen-hooks--sessions-watch nil
  "The watch on the root's `sessions/', as (FILE . DESCRIPTOR), or nil.")

(defvar limen-hooks--log-watches (make-hash-table :test #'equal)
  "The watch on each directory's `events.log', as (FILE . DESCRIPTOR) by name.")

(defun limen-hooks--environment (variable)
  "Return the environment VARIABLE, or nil when it is unset or empty."
  (when-let* ((value (getenv variable))
              ((not (string-empty-p value))))
    value))

(defun limen-hooks--runtime-root-name ()
  "Return the runtime root's file name as configured or derived."
  (or limen-hooks-runtime-directory
      (limen-hooks--environment "LIMEN_RUNTIME_DIR")
      (when-let* ((runtime (limen-hooks--environment "XDG_RUNTIME_DIR")))
        (concat (file-name-as-directory runtime) "limen"))
      (concat (file-name-as-directory (or (limen-hooks--environment "TMPDIR") "/tmp"))
              "limen-" (or (limen-hooks--environment "USER") (user-login-name)))))

(defun limen-hooks--runtime-root ()
  "Return the runtime root, or nil when it is unusable.
The root comes from `limen-hooks-runtime-directory' and must be
absolute, owned by the user and closed to group and others."
  (let* ((name (limen-hooks--runtime-root-name))
         (attributes (file-attributes name 'integer)))
    (when (and (eq (file-attribute-type attributes) t)
               (not (limen-hooks-domain-root-problem name attributes nil (user-uid))))
      (file-name-as-directory (expand-file-name name)))))

(defun limen-hooks--make-root ()
  "Create the runtime root when it is missing and return it, or nil."
  (let ((name (limen-hooks--runtime-root-name)))
    (when (and (file-name-absolute-p name) (not (file-exists-p name)))
      (with-file-modes #o700
        (make-directory name t)))
    (limen-hooks--runtime-root)))

(defun limen-hooks--current-runtime ()
  "Return the runtime of the usable root, or nil without one.
A root other than the one held starts a new runtime."
  (when-let* ((root (limen-hooks--runtime-root)))
    (unless (and limen-hooks--runtime
                 (equal (limen-hooks-runtime-root limen-hooks--runtime) root))
      (setq limen-hooks--runtime
            (limen-hooks-runtime-create :root root :cap limen-hooks-log-cap
                                        :instance (limen-hooks--instance))))
    limen-hooks--runtime))

(defun limen-hooks--key (session server pane)
  "Return the key of the directory a hook line names, or nil.
SESSION is the Limen session id, SERVER the Herdr socket path and PANE
the Herdr pane id, as the line carries them.  The socket's directory is
resolved as the hook resolves it."
  (limen-hooks-domain-key
   session
   (when (and (stringp server) (not (string-empty-p server)))
     (let ((socket (expand-file-name server)))
       (expand-file-name (file-name-nondirectory socket)
                         (file-truename (file-name-directory socket)))))
   pane))

(defun limen-hooks--directory-key (session server pane)
  "Return the directory name of the pane a hook line names, or nil.
SESSION, SERVER and PANE are as `limen-hooks--key' takes them."
  (when-let* ((key (limen-hooks--key session server pane)))
    (limen-hooks-wire-print-key key)))

(defun limen-hooks--session-key (session)
  "Return the directory key of the agent Limen SESSION integrates.
An agent Limen launched carries SESSION's id as `LIMEN_SESSION' and keys
by it; an agent adopted in a Herdr pane keys by that pane."
  (pcase-let ((`(,server . ,pane) (limen-session-location session)))
    (if (and pane (not (limen-herdr-launched-p session)))
        (limen-hooks--key nil server pane)
      (limen-hooks--key (limen-session-id session) nil nil))))

(defun limen-hooks--directory-session (directory)
  "Return the open session DIRECTORY answers for, or nil.
That is the session keyed by DIRECTORY, else the one it is bound to."
  (let ((name (and limen-hooks--runtime
                   (gethash (limen-hooks-directory-name directory)
                            (limen-hooks-runtime-bindings limen-hooks--runtime))))
        bound)
    (or (catch 'found
          (maphash (lambda (session _)
                     (unless (limen-session-closed-p session)
                       (let ((key (limen-hooks--session-key session)))
                         (cond
                          ((equal key (limen-hooks-directory-key directory))
                           (throw 'found session))
                          ((and name key (not bound)
                                (equal (limen-hooks-wire-print-key key) name))
                           (setq bound session))))))
                   limen--sessions)
          nil)
        bound)))

(defun limen-hooks--session-name (session)
  "Return the name of SESSION's own directory, or nil."
  (when-let* ((key (limen-hooks--session-key session)))
    (limen-hooks-wire-print-key key)))

(defun limen-hooks--bound-names (session)
  "Return the names of the directories bound to SESSION.
A directory that is an open session's own answers for that session."
  (when-let* ((runtime limen-hooks--runtime)
              (name (limen-hooks--session-name session)))
    (let (owned)
      (maphash (lambda (open _)
                 (unless (limen-session-closed-p open)
                   (push (limen-hooks--session-name open) owned)))
               limen--sessions)
      (seq-remove (lambda (bound) (member bound owned))
                  (limen-hooks-domain-bound runtime name)))))

(defun limen-hooks--session-directories (session)
  "Return every directory answering for SESSION, its own first.
Return nil without a usable root."
  (when-let* ((own (limen-hooks--session-directory session)))
    (cons own (delq nil (mapcar (lambda (name)
                                  (gethash name (limen-hooks-runtime-directories
                                                 limen-hooks--runtime)))
                                (limen-hooks--bound-names session))))))

(defun limen-hooks--heard-p (session)
  "Return non-nil when a hook is known to read a directory answering for SESSION.
Only an agent started with SESSION's id writes the directory keyed by
it; a directory keyed by a pane is known once a line drained from it,
and a bound one is bound by a drained line."
  (when-let* ((key (limen-hooks--session-key session)))
    (or (limen-hooks-session-key-p key)
        (and limen-hooks--runtime
             (or (limen-hooks-domain-heard-p limen-hooks--runtime
                                             (limen-hooks-wire-print-key key))
                 (limen-hooks--bound-names session))))))

(defun limen-hooks--hear (directory session)
  "Record that a line resolving to SESSION, or nil, drained from DIRECTORY.
A directory under `retired/' answers for no session."
  (unless (limen-hooks--tombstone-p directory)
    (limen-hooks-domain-hear limen-hooks--runtime (limen-hooks-directory-name directory)
                             (and session (limen-hooks--session-name session)))))

(defun limen-hooks--session-directory (session)
  "Return the session directory answering for SESSION, or nil without a root.
A directory taken up for the first time loses every generation its
`answers' does not point to."
  (when-let* ((runtime (limen-hooks--current-runtime))
              (key (limen-hooks--session-key session)))
    (let* ((name (limen-hooks-wire-print-key key))
           (found (gethash name (limen-hooks-runtime-directories runtime))))
      (if (and found (limen-hooks-directory-key found))
          found
        (limen-hooks--take-up
         runtime key
         (expand-file-name name (expand-file-name "sessions" (limen-hooks-runtime-root runtime)))
         (and found (limen-hooks-directory-position found)))))))

(defun limen-hooks--own-answers-p (runtime path)
  "Return non-nil when the directory at PATH answers with RUNTIME's generation.
That is when its `answers' names a generation of RUNTIME's instance."
  (when-let* ((target (file-symlink-p
                       (expand-file-name (alist-get 'answers limen-hooks--directory-files) path)))
              (generation (condition-case nil
                              (limen-hooks-wire-parse-generation target)
                            (limen-hooks-invalid nil))))
    (limen-hooks-domain-same-instance-p (car generation) (limen-hooks-runtime-instance runtime))))

(defun limen-hooks--take-up (runtime key path &optional position)
  "Add the directory at PATH, keyed by KEY or nil, to RUNTIME and return it.
Its drain stands at POSITION, else where its `offset' file says, and it
loses every generation its `answers' does not point to, and `answers'
itself when that names another instance's generation."
  (let ((directory (limen-hooks-domain-adopt-directory
                    runtime key path (or position (limen-hooks--saved-position path)))))
    (when (file-directory-p path)
      (if (limen-hooks--own-answers-p runtime path)
          (limen-hooks--sweep-generations directory)
        (limen-hooks--remove-answers path)))
    directory))

;;; Ownership

(defun limen-hooks--emacs-start ()
  "Return the time this Emacs process started."
  (or (alist-get 'start (process-attributes (emacs-pid))) before-init-time))

(defun limen-hooks--started ()
  "Return this Emacs's start time as `ps -o lstart=' prints it under LC_ALL=C."
  (or (condition-case nil
          (let ((process-environment (cons "LC_ALL=C" process-environment)))
            (string-trim
             (car (process-lines "ps" "-o" "lstart=" "-p"
                                 (number-to-string (emacs-pid))))))
        (error nil))
      (let ((system-time-locale "C"))
        (format-time-string "%a %b %e %T %Y" (limen-hooks--emacs-start)))))

(defun limen-hooks--instance ()
  "Return this Emacs's instance."
  (or limen-hooks--self
      (setq limen-hooks--self
            (limen-hooks-instance-create
             :pid (emacs-pid) :start (floor (float-time (limen-hooks--emacs-start)))
             :started (limen-hooks--started)))))

(defun limen-hooks--instance-live-p (instance)
  "Return non-nil when INSTANCE names a running Emacs."
  (when-let* ((attributes (process-attributes (limen-hooks-instance-pid instance))))
    (let ((start (alist-get 'start attributes)))
      (or (null start)
          (= (floor (float-time start)) (limen-hooks-instance-start instance))))))

(defun limen-hooks--owner-link (runtime)
  "Return RUNTIME's owner symlink."
  (expand-file-name limen-hooks--owner-file (limen-hooks-runtime-root runtime)))

(defun limen-hooks--read-owner (runtime)
  "Set RUNTIME's ownership from the instance its owner symlink names."
  (let* ((target (file-symlink-p (limen-hooks--owner-link runtime)))
         (owner (and target
                     (condition-case nil
                         (limen-hooks-wire-parse-instance target)
                       (limen-hooks-invalid nil)))))
    (limen-hooks-domain-claim
     runtime owner
     (and owner
          (not (limen-hooks-domain-same-instance-p owner (limen-hooks-runtime-instance runtime)))
          (limen-hooks--instance-live-p owner))
     (floor (float-time)))))

(defun limen-hooks--owning-p ()
  "Return non-nil when this Emacs last found itself owning the root."
  (and limen-hooks--runtime
       (limen-hooks-owner-p (limen-hooks-runtime-ownership limen-hooks--runtime))))

(defun limen-hooks--step-down ()
  "Forget that this Emacs owns the root."
  (when limen-hooks--runtime
    (limen-hooks-domain-claim limen-hooks--runtime nil nil (floor (float-time)))))

(defun limen-hooks--owner-p ()
  "Return non-nil when the owner symlink names this Emacs.
Reading it otherwise steps this Emacs down at once."
  (if-let* ((runtime (limen-hooks--current-runtime)))
      (limen-hooks-owner-p (limen-hooks--read-owner runtime))
    (limen-hooks--step-down)
    nil))

(defun limen-hooks--break-lock (owner)
  "Rename the stale OWNER symlink aside and delete it."
  (let ((aside (make-temp-name (expand-file-name ".owner-" (file-name-directory owner)))))
    (condition-case nil
        (progn (rename-file owner aside)
               (delete-file aside))
      (file-error nil))))

(defun limen-hooks--claim ()
  "Make this Emacs own the runtime root unless a live instance does.
Return non-nil when it owns the root; becoming owner publishes every
open session."
  (when (limen-hooks--make-root)
    (or (limen-hooks--owner-p)
        (let* ((runtime limen-hooks--runtime)
               (owner (limen-hooks--owner-link runtime)))
          (when (and (file-symlink-p owner)
                     (not (limen-hooks-yielding-p (limen-hooks-runtime-ownership runtime))))
            (limen-hooks--break-lock owner))
          (when (and (condition-case nil
                         (progn (make-symbolic-link
                                 (limen-hooks-wire-print-instance (limen-hooks--instance))
                                 owner)
                                t)
                       (file-already-exists nil))
                     (limen-hooks--owner-p))
            (limen-hooks--reload runtime)
            (limen-hooks--refresh)
            t)))))

(defun limen-hooks--reload (runtime)
  "Stand each directory of RUNTIME where its `offset' file says.
Another owner may have drained, rotated or retired it since this Emacs
last owned the root; a directory gone from its path is forgotten."
  (dolist (directory (limen-hooks--directories runtime))
    (let ((path (limen-hooks-directory-path directory))
          (name (limen-hooks-directory-name directory)))
      (if (file-directory-p path)
          (setf (limen-hooks-directory-position directory)
                (or (limen-hooks--saved-position path)
                    (limen-hooks-log-active-create :offset 0)))
        (limen-hooks--unwatch-log name)
        (limen-hooks-domain-forget-directory runtime name)))))

(defun limen-hooks--tick ()
  "Keep the root owned while any subscription exists.
The owner re-reads `owner' and steps down when it names another
instance; a non-owner retries ownership."
  (condition-case err
      (cond
       ((null limen-hooks--subscriptions)
        (when limen-hooks--tick-timer
          (cancel-timer limen-hooks--tick-timer)
          (setq limen-hooks--tick-timer nil)))
       (t
        (unless limen-hooks--tick-timer
          (setq limen-hooks--tick-timer
                (run-with-timer limen-hooks-drain-interval limen-hooks-drain-interval
                                #'limen-hooks--tick)))
        (when (or (limen-hooks--owner-p) (limen-hooks--claim))
          (limen-hooks--keep-root limen-hooks--runtime)
          (unless limen-hooks--draining
            (limen-hooks--discover)
            (limen-hooks--drain-all)
            (limen-hooks--tidy limen-hooks--runtime)))))
    (error (message "Limen hooks: %s" (error-message-string err)))))

(defun limen-hooks--remove-answers (path)
  "Remove the `answers' symlink and every generation of session directory PATH."
  (let ((answers (expand-file-name (alist-get 'answers limen-hooks--directory-files) path)))
    (when (file-symlink-p answers)
      (delete-file answers)))
  (dolist (generation (directory-files path t limen-hooks-wire-generation-regexp))
    (delete-directory generation t)))

(defun limen-hooks--release ()
  "Give up the root once no subscription is left.
The owner removes `draining', every `answers' and `owner', so hooks
neither append nor answer; a non-owner removes nothing."
  (condition-case err
      (when (limen-hooks--owner-p)
        (let ((root (limen-hooks--runtime-root)))
          (dolist (path (file-expand-wildcards (expand-file-name "sessions/*" root)))
            (when (file-directory-p path)
              (limen-hooks--remove-answers path)))
          (let ((draining (expand-file-name limen-hooks--draining-file root)))
            (when (file-exists-p draining)
              (delete-file draining)))
          (delete-file (expand-file-name limen-hooks--owner-file root)))
        (limen-hooks--step-down))
    (error (message "Limen hooks: %s" (error-message-string err))))
  (limen-hooks--stop-draining)
  (limen-hooks--tick))

;;; Publishing answers

(defun limen-hooks--write-file (file text)
  "Write TEXT to FILE through a temporary file renamed over it."
  (let* ((coding-system-for-write 'utf-8-unix)
         (temporary (make-temp-file (expand-file-name ".limen-" (file-name-directory file))
                                    nil nil text)))
    (unwind-protect
        (rename-file temporary file t)
      (when (file-exists-p temporary)
        (delete-file temporary)))))

(defun limen-hooks--sweep-generations (directory)
  "Delete every generation of DIRECTORY that `answers' does not point to."
  (let ((current (file-symlink-p (limen-hooks--directory-file directory 'answers)))
        (path (limen-hooks-directory-path directory)))
    (dolist (generation (directory-files path nil limen-hooks-wire-generation-regexp))
      (unless (equal generation current)
        (delete-directory (expand-file-name generation path) t)))))

(defun limen-hooks--remove-generation (path)
  "Delete the generation at PATH unless `answers' points to it again."
  (condition-case err
      (when (and (limen-hooks--owner-p)
                 (file-directory-p path)
                 (not (equal (file-symlink-p
                              (expand-file-name (alist-get 'answers limen-hooks--directory-files)
                                                (file-name-directory path)))
                             (file-name-nondirectory path))))
        (delete-directory path t))
    (file-error (message "Limen hooks: %s" (error-message-string err)))))

(defun limen-hooks--trail-fingerprint ()
  "Return each traced buffer's name."
  (when limen-trail-mode
    (mapcar (lambda (entry)
              (let ((buffer (limen-trail-entry-buffer entry)))
                (and (buffer-live-p buffer) (buffer-name buffer))))
            limen-trail--entries)))

(defun limen-hooks--trail-edits ()
  "Return the trail head's points and each traced buffer's modification tick."
  (when limen-trail-mode
    (cons (when-let* ((head (car limen-trail--entries)))
            (mapcar (lambda (point) (if (markerp point) (marker-position point) point))
                    (limen-trail-entry-points head)))
          (mapcar (lambda (entry)
                    (let ((buffer (limen-trail-entry-buffer entry)))
                      (and (buffer-live-p buffer) (buffer-modified-tick buffer))))
                  limen-trail--entries))))

(defun limen-hooks--withheld (session)
  "Return why SESSION's published generation carries no context, or nil."
  (cond
   ((not limen-hooks-mode) 'mode-off)
   ((not (limen-hooks--context-wanted-p session)) 'detached)))

(defun limen-hooks--held-context (directory)
  "Return the context DIRECTORY holds for the next prompt, or nil."
  (when-let* ((pending (limen-hooks-directory-pending directory)))
    (limen-hooks-pending-context pending)))

(defun limen-hooks--session-fingerprint (directory session context)
  "Return what DIRECTORY's published context for SESSION depends on.
CONTEXT is the pending context the block is rendered with.  The car
holds the trail head's points and the traced buffers' modification ticks."
  (list (limen-hooks--trail-edits)
        (selected-window) (window-buffer (selected-window))
        (limen-hooks--trail-fingerprint)
        (mapcan (lambda (function)
                  (copy-sequence
                   (funcall function context (limen-session-project-root session))))
                limen-herdr-context-fields-functions)
        context
        (limen-hooks-directory-base directory)
        (limen-hooks--withheld session)))

(defun limen-hooks--fingerprint (directory)
  "Return what DIRECTORY's published context depends on."
  (when-let* ((session (limen-hooks--directory-session directory)))
    (limen-hooks--session-fingerprint directory session
                                      (limen-hooks--held-context directory))))

(defun limen-hooks--settings ()
  "Return the settings the hook reads from a generation."
  (limen-hooks-settings-create
   :repeat limen-hooks-context-repeat
   :spill (min limen-hooks-spill-bytes limen-hooks--spill-cap)
   :turns (mapcar (lambda (entry)
                    (cons (limen-provider-name entry)
                          (limen-provider-turn-context-events entry)))
                  (limen-providers))))

(defun limen-hooks--write-generation (directory generation)
  "Write GENERATION into DIRECTORY and switch `answers' to it by rename.
The generation it replaces is removed `limen-hooks--generation-linger'
seconds later."
  (let* ((path (limen-hooks-directory-path directory))
         (name (limen-hooks-wire-print-generation (limen-hooks-generation-instance generation)
                                                  (limen-hooks-generation-seq generation)))
         (target (expand-file-name name path))
         (answers (limen-hooks--directory-file directory 'answers))
         (previous (file-symlink-p answers))
         (link (make-temp-name (expand-file-name ".answers-" path))))
    (make-directory target t)
    (pcase-dolist (`(,file . ,text)
                   `(("context" . ,(limen-hooks-generation-block generation))
                     ("diff" . ,(limen-hooks-generation-diff generation))
                     ("unchanged" . ,(limen-hooks-generation-unchanged generation))
                     ("skill" . ,(limen-hooks-generation-skill generation))))
      (when text
        (limen-hooks--write-file (expand-file-name file target)
                                 (limen-hooks-wire-print-text text))))
    (limen-hooks--write-file (expand-file-name "meta" target)
                             (limen-hooks-wire-print-meta generation))
    (make-symbolic-link name link)
    (unwind-protect
        (rename-file link answers t)
      (when (file-symlink-p link)
        (delete-file link)))
    (when (and previous (not (equal previous name)))
      (run-at-time limen-hooks--generation-linger nil
                   #'limen-hooks--remove-generation (expand-file-name previous path)))))

(defun limen-hooks--publish-context (directory session context)
  "Publish DIRECTORY's next generation for SESSION and make it current.
A non-nil CONTEXT is held as the pending context from this generation on."
  (let* ((pending (or context (limen-hooks--held-context directory)))
         (generation
          (limen-hooks-domain-render
           limen-hooks--runtime directory
           (limen-hooks--render pending session (limen-session-project-root session))
           (limen-hooks--session-fingerprint directory session pending)
           context (limen-hooks--withheld session) (limen-hooks--settings)
           (limen-skill (limen-make-request :interface 'cli :source 'hook
                                            :session session
                                            :frame (selected-frame)
                                            :window (selected-window)))
           (floor (float-time)))))
    (make-directory (limen-hooks-directory-path directory) t)
    (limen-hooks--write-generation directory generation)
    generation))

(defun limen-hooks--publish (directory)
  "Publish a new answer generation for DIRECTORY and make it current."
  (when-let* (((limen-hooks--owner-p))
              (session (limen-hooks--directory-session directory)))
    (limen-hooks--publish-context directory session nil)))

(defun limen-hooks--publish-session (session)
  "Publish every directory of SESSION when this Emacs owns the root.
A failure is logged rather than signaled."
  (condition-case err
      (when (limen-hooks--owner-p)
        (mapc #'limen-hooks--publish (limen-hooks--session-directories session)))
    (error (message "Limen hooks: %s" (error-message-string err)) nil)))

(defun limen-hooks--refresh (&optional idle)
  "Republish every answered directory whose fingerprint changed.
A change that only moves the trail head's points or a traced buffer's
modification tick waits for one idle timer, which calls this with IDLE
non-nil (AD-12)."
  (when idle
    (setq limen-hooks--refresh-timer nil))
  (when (limen-hooks--owning-p)
    (let (sessions)
      (maphash (lambda (session _)
                 (unless (limen-session-closed-p session)
                   (push session sessions)))
               limen--sessions)
      (dolist (session sessions)
        (condition-case err
            (dolist (directory (limen-hooks--session-directories session))
              (limen-hooks--refresh-directory directory idle))
          (error (message "Limen hooks: %s" (error-message-string err))))))))

(defun limen-hooks--refresh-directory (directory idle)
  "Republish DIRECTORY when its fingerprint changed.
Unless IDLE, a change of the trail head's points and the modification
ticks alone schedules the idle refresh instead; an idle refresh whose
block is the published one only records the fingerprint."
  (let ((fingerprint (limen-hooks--fingerprint directory))
        (published (limen-hooks-directory-fingerprint directory)))
    (cond
     ((equal fingerprint published))
     ((not (equal (cdr fingerprint) (cdr published)))
      (limen-hooks--publish directory))
     ((not idle)
      (unless limen-hooks--refresh-timer
        (setq limen-hooks--refresh-timer
              (run-with-idle-timer limen-trail-idle-delay nil #'limen-hooks--refresh t))))
     ((let ((session (limen-hooks--directory-session directory)))
        (limen-hooks-domain-record-fingerprint
         directory
         (limen-hooks--render (limen-hooks--held-context directory) session
                              (limen-session-project-root session))
         fingerprint)))
     (t (limen-hooks--publish directory)))))

(defun limen-hooks--publish-pending (session context)
  "Publish CONTEXT as SESSION's pending context in each of its directories.
Nothing is published unless this Emacs owns the root."
  (condition-case err
      (when (limen-hooks--owner-p)
        (dolist (directory (limen-hooks--session-directories session))
          (when-let* ((open (limen-hooks--directory-session directory)))
            (limen-hooks--publish-context directory open context))))
    (error (message "Limen hooks: %s" (error-message-string err)) nil)))

;;; Draining the logs

(defun limen-hooks--file-bytes (file)
  "Return FILE's bytes as a unibyte string, or nil when it does not exist."
  (when (file-exists-p file)
    (with-temp-buffer
      (set-buffer-multibyte nil)
      (insert-file-contents-literally file)
      (buffer-string))))

(defun limen-hooks--mtime (attributes)
  "Return the modification time in ATTRIBUTES as epoch seconds, or nil."
  (and attributes (floor (float-time (file-attribute-modification-time attributes)))))

(defun limen-hooks--saved-position (path)
  "Return the log position the `offset' file of directory PATH saves, or nil."
  (when-let* ((text (limen-hooks--file-bytes
                     (expand-file-name (alist-get 'offset limen-hooks--directory-files) path))))
    (condition-case nil
        (limen-hooks-wire-parse-log-position text)
      (limen-hooks-invalid nil))))

(defun limen-hooks--keep-root (runtime)
  "Keep RUNTIME's root marked as drained by this Emacs.
`draining' holds the log cap, `alive' the time, and `sessions/' is
watched for directories hooks create."
  (let* ((root (limen-hooks-runtime-root runtime))
         (draining (expand-file-name limen-hooks--draining-file root))
         (cap (limen-hooks-wire-print-cap (limen-hooks-runtime-cap runtime)))
         (sessions (expand-file-name "sessions" root)))
    (unless (equal (limen-hooks--file-bytes draining) cap)
      (limen-hooks--write-file draining cap))
    (limen-hooks--write-file (expand-file-name limen-hooks--alive-file root)
                             (limen-hooks-wire-print-epoch (floor (float-time))))
    (make-directory sessions t)
    (unless (limen-hooks--watching-p limen-hooks--sessions-watch sessions)
      (setq limen-hooks--sessions-watch
            (limen-hooks--watch sessions #'limen-hooks--on-sessions-change)))))

(defun limen-hooks--watching-p (watch file)
  "Return non-nil when WATCH, as (FILE . DESCRIPTOR), still watches FILE."
  (and watch (equal (car watch) file) (file-notify-valid-p (cdr watch))))

(defun limen-hooks--watch (file callback)
  "Watch FILE for changes with CALLBACK and return (FILE . DESCRIPTOR), or nil.
Without a notification library the fallback tick drains alone."
  (condition-case nil
      (cons file (file-notify-add-watch file '(change) callback))
    (file-error nil)))

(defun limen-hooks--unwatch (watch)
  "Remove WATCH, as (FILE . DESCRIPTOR), if any."
  (when watch
    (file-notify-rm-watch (cdr watch))))

(defun limen-hooks--watch-log (directory)
  "Watch DIRECTORY's `events.log', once it exists, unless it is watched."
  (let ((name (limen-hooks-directory-name directory))
        (log (limen-hooks--directory-file directory 'log)))
    (when (and (file-exists-p log)
               (not (limen-hooks--watching-p (gethash name limen-hooks--log-watches) log)))
      (limen-hooks--unwatch (gethash name limen-hooks--log-watches))
      (if-let* ((watch (limen-hooks--watch log #'limen-hooks--on-log-change)))
          (puthash name watch limen-hooks--log-watches)
        (remhash name limen-hooks--log-watches)))))

(defun limen-hooks--unwatch-log (name)
  "Remove the watch on the `events.log' of the directory NAME, if any."
  (limen-hooks--unwatch (gethash name limen-hooks--log-watches))
  (remhash name limen-hooks--log-watches))

(defun limen-hooks--stop-draining ()
  "Remove every watch and the pending drain timer."
  (limen-hooks--unwatch limen-hooks--sessions-watch)
  (setq limen-hooks--sessions-watch nil)
  (maphash (lambda (_name watch) (limen-hooks--unwatch watch)) limen-hooks--log-watches)
  (clrhash limen-hooks--log-watches)
  (when limen-hooks--drain-timer
    (cancel-timer limen-hooks--drain-timer)
    (setq limen-hooks--drain-timer nil)))

(defun limen-hooks--on-sessions-change (_event)
  "Take up a directory a hook created under `sessions/' and drain it."
  (condition-case err
      (when (and (limen-hooks--owning-p) (not limen-hooks--draining))
        (limen-hooks--discover)
        (limen-hooks--drain-all))
    (error (message "Limen hooks: %s" (error-message-string err)))))

(defun limen-hooks--on-log-change (_event)
  "Drain what a hook appended to a watched `events.log'."
  (condition-case err
      (limen-hooks--drain-all)
    (error (message "Limen hooks: %s" (error-message-string err)))))

(defun limen-hooks--resume-drain ()
  "Drain on from where a drain stopped at its batch."
  (setq limen-hooks--drain-timer nil)
  (limen-hooks--on-log-change nil))

(defun limen-hooks--directories (runtime)
  "Return RUNTIME's directories."
  (let (directories)
    (maphash (lambda (_name directory) (push directory directories))
             (limen-hooks-runtime-directories runtime))
    (nreverse directories)))

(defun limen-hooks--tombstone-p (directory)
  "Return non-nil when DIRECTORY lies under `retired/' rather than `sessions/'."
  (equal (file-name-nondirectory
          (directory-file-name (file-name-directory
                                (directory-file-name (limen-hooks-directory-path directory)))))
         "retired"))

(defun limen-hooks--discover ()
  "Take up every session directory under the root not yet watched.
Retired directories are taken up too, to be drained to their end."
  (when-let* ((runtime limen-hooks--runtime))
    (let ((directories (limen-hooks-runtime-directories runtime)))
      (dolist (parent '("sessions" "retired"))
        (let ((parent (expand-file-name parent (limen-hooks-runtime-root runtime))))
          (when (file-directory-p parent)
            (dolist (path (directory-files parent t "\\`[^.]"))
              (when (and (file-directory-p path)
                         (not (gethash (file-name-nondirectory path) directories)))
                (limen-hooks--take-up runtime nil path))))))
      (dolist (directory (limen-hooks--directories runtime))
        (unless (limen-hooks--tombstone-p directory)
          (limen-hooks--watch-log directory))))))

(defun limen-hooks--drain-all ()
  "Drain the first directory with undrained lines, at most a batch of them.
Once a directory drained anything, the rest follows from a zero-delay
timer, so no callback hands over more than `limen-hooks-drain-batch'
lines.  A drain already running is not re-entered."
  (unless limen-hooks--draining
    (let ((limen-hooks--draining t))
      (when (limen-hooks--owner-p)
        (when (seq-some (lambda (directory) (> (limen-hooks--drain directory) 0))
                        (limen-hooks--directories limen-hooks--runtime))
          (unless limen-hooks--drain-timer
            (setq limen-hooks--drain-timer
                  (run-with-timer 0 nil #'limen-hooks--resume-drain))))))))

(defun limen-hooks--size (directory name)
  "Return the size of DIRECTORY's file NAME in bytes, or nil when it is absent.
NAME is a key of `limen-hooks--directory-files'."
  (file-attribute-size (file-attributes (limen-hooks--directory-file directory name))))

(defun limen-hooks--read-lines (file offset limit)
  "Return up to LIMIT whole lines of FILE from byte OFFSET, newlines kept.
A line still without its newline is left for a later drain."
  (let ((size (file-attribute-size (file-attributes file)))
        (chunk 1048576)
        lines)
    (when (and size (> size offset))
      (with-temp-buffer
        (set-buffer-multibyte nil)
        (while (progn
                 (erase-buffer)
                 (insert-file-contents-literally file nil offset (min size (+ offset chunk)))
                 (goto-char (point-min))
                 (let ((count 0))
                   (while (and (< count limit) (search-forward "\n" nil t))
                     (push (buffer-substring-no-properties (line-beginning-position 0) (point))
                           lines)
                     (cl-incf count)))
                 (and (null lines) (< (+ offset chunk) size)))
          (setq chunk (* 2 chunk)))))
    (nreverse lines)))

(defun limen-hooks--advance (directory source drained)
  "Move DIRECTORY's position past DRAINED bytes read from SOURCE and save it.
SOURCE is the key of the file read in `limen-hooks--directory-files'.
Rotating `events.log' or deleting a retired `events.log.1' follows only
once the position reading past it is saved."
  (let* ((offset (limen-hooks--directory-file directory 'offset))
         (rotated (limen-hooks--directory-file directory 'rotated-log))
         (log-attributes (file-attributes (limen-hooks--directory-file directory 'log)))
         (rotated-attributes (file-attributes rotated))
         (before (limen-hooks-wire-print-log-position (limen-hooks-directory-position directory)))
         (next (limen-hooks-domain-advance
                directory source drained
                (file-attribute-size log-attributes) (limen-hooks--mtime log-attributes)
                (file-attribute-size rotated-attributes) (limen-hooks--mtime rotated-attributes)
                (floor (float-time)) limen-hooks--timeout))
         (after (limen-hooks-wire-print-log-position (limen-hooks-directory-position directory))))
    (unless (equal before after)
      (limen-hooks--write-file offset (concat after "\n")))
    (pcase next
      ('rotate (limen-hooks--rotate directory))
      ('retire (delete-file rotated)))))

(defun limen-hooks--drain (directory)
  "Run the subscribers on the next batch of DIRECTORY's undrained lines.
The offset is saved after each line.  Once the logs are read to their
end, a drained `events.log' rotates and a drained `.1' retires.  Return
how many lines were drained."
  (let ((count 0)
        (lines t)
        source)
    (while (and lines (< count limen-hooks-drain-batch))
      (pcase-let ((`(,file . ,offset)
                   (limen-hooks-domain-log-source (limen-hooks-directory-position directory)
                                                  (limen-hooks--size directory 'rotated-log))))
        (setq source file
              lines (limen-hooks--read-lines (limen-hooks--directory-file directory file)
                                             offset (- limen-hooks-drain-batch count)))
        (dolist (line lines)
          (limen-hooks--drain-line directory line)
          (limen-hooks--advance directory source (length line))
          (cl-incf count))))
    (when (< count limen-hooks-drain-batch)
      (limen-hooks--advance directory source 0))
    (when (> count 0)
      (condition-case err
          (limen-hooks--republish directory)
        (error (message "Limen hooks: %s" (error-message-string err)))))
    count))

(defun limen-hooks--republish (directory)
  "Publish DIRECTORY anew when what its context depends on changed."
  (unless (equal (limen-hooks--fingerprint directory)
                 (limen-hooks-directory-fingerprint directory))
    (limen-hooks--publish directory)))

(defun limen-hooks--read-spill (file)
  "Return the payload spilled to FILE as Base64."
  (with-temp-buffer
    (set-buffer-multibyte nil)
    (insert-file-contents-literally file)
    (base64-encode-string (buffer-string) t)))

(defun limen-hooks--line-context (request)
  "Return the invocation context of the drained REQUEST.
Its working directory may be gone since the hook ran, a removed
worktree, so the context then has no project root."
  (let ((directory (decode-coding-string
                    (base64-decode-string (alist-get 'cwd_base64 request)) 'utf-8)))
    (limen-make-request
     :interface 'cli :source 'cli
     :project-root (and (file-directory-p directory) (limen--project-root directory))
     :frame (selected-frame) :window (selected-window))))

(defun limen-hooks--drain-line (directory line)
  "Run the subscribers on LINE drained from DIRECTORY.
The line first binds DIRECTORY to the session it resolves to when that
session is keyed otherwise, and a `UserPromptSubmit' line records what
its prompt carried.  A line that does not parse, a payload file gone
missing and a subscriber that signals are logged and passed over.  A
spilled payload's file goes once its line drained."
  (let (spilled)
    (condition-case err
        (let* ((event (limen-hooks-wire-parse-event
                       line (limen-hooks-directory-key directory)
                       (limen-hooks-runtime-ownership limen-hooks--runtime)
                       (lambda (name)
                         (setq spilled (expand-file-name
                                        name (limen-hooks-directory-path directory)))
                         (limen-hooks--read-spill spilled))))
               (request (limen-hooks-event-request event))
               (context (limen-hooks--line-context request)))
          (limen-hooks--hear directory (limen-hooks--request-session request context))
          (when (equal (limen-hooks-event-kind event) "UserPromptSubmit")
            (limen-hooks--deliver directory (limen-hooks-event-delivery event)))
          (limen-hooks--output request context
                               (limen-hooks-event-ts event)
                               (eq (limen-hooks-event-timing event) 'replay)))
      (error (message "Limen hooks: skipped a line of %s: %s"
                      (limen-hooks-directory-name directory)
                      (truncate-string-to-width (error-message-string err) 200))))
    (when (and spilled (file-exists-p spilled))
      (delete-file spilled))))

(defun limen-hooks--deliver (directory delivery)
  "Record that a prompt of DIRECTORY carried DELIVERY (AD-17).
Its session's `limen-hooks--last' takes the block of DELIVERY's version,
and its pending context goes with the one DIRECTORY held."
  (let ((instance (limen-hooks-runtime-instance limen-hooks--runtime))
        (held (limen-hooks-directory-pending directory))
        (session (limen-hooks--directory-session directory)))
    (when-let* ((session)
                (delivery)
                ((limen-hooks-domain-same-instance-p
                  (limen-hooks-delivery-instance delivery) instance))
                (block (alist-get (limen-hooks-delivery-version delivery)
                                  (limen-hooks-directory-blocks directory))))
      (puthash session block limen-hooks--last))
    (limen-hooks-domain-apply-delivery directory delivery instance)
    (when (and session held (null (limen-hooks-directory-pending directory)))
      (remhash session limen-hooks--pending))))

(defun limen-hooks--rotate (directory)
  "Rotate DIRECTORY's drained `events.log' to `events.log.1'.
A new `events.log' is created unless a hook's append created it first,
and watched in the old one's place, since a watch may follow the
renamed file."
  (let ((log (limen-hooks--directory-file directory 'log)))
    (rename-file log (limen-hooks--directory-file directory 'rotated-log))
    (condition-case nil
        (write-region "" nil log nil 'silent nil 'excl)
      (file-already-exists nil))
    (limen-hooks--unwatch-log (limen-hooks-directory-name directory))
    (limen-hooks--watch-log directory)))

(defun limen-hooks-hold-notice (target text)
  "Hold TEXT for the next prompt or turn-context hook of TARGET.
TARGET is the Herdr agent entry herd holds, with its `server_key' and
`pane_id': the notice goes to every directory of the session open at
that pane, else to the pane's own.  Return non-nil when the notice was
written, nil in a non-owner."
  (when-let* (((limen-hooks--owner-p))
              (root (limen-hooks--runtime-root))
              (server (alist-get 'server_key target))
              (pane (alist-get 'pane_id target))
              (names (if-let* ((session (limen-find-session-at
                                         (cons (limen-server-key server) pane))))
                         (when-let* ((own (limen-hooks--session-name session)))
                           (cons own (limen-hooks--bound-names session)))
                       (when-let* ((key (limen-hooks--key nil server pane)))
                         (list (limen-hooks-wire-print-key key))))))
    (let ((notice (format "%d.%010d" (floor (float-time))
                          (cl-incf limen-hooks--notice-counter))))
      (dolist (name names)
        (let ((notices (expand-file-name
                        (alist-get 'notices limen-hooks--directory-files)
                        (expand-file-name name (expand-file-name "sessions" root)))))
          (make-directory notices t)
          (limen-hooks--write-file (expand-file-name notice notices)
                                   (limen-hooks-wire-print-text text)))))
    t))

(defun limen-hooks--reclaim-notices (directory)
  "Return DIRECTORY's stale claimed notices to its `notices/'.
A claim older than the hook timeout belongs to a hook that printed
nothing, so a later hook prints the notice under its own name."
  (let ((claimed (limen-hooks--directory-file directory 'claimed))
        (now (floor (float-time))))
    (when (file-directory-p claimed)
      (dolist (name (directory-files claimed nil "\\`[^.]"))
        (when-let* ((claim (condition-case nil
                               (limen-hooks-wire-parse-claim name)
                             (limen-hooks-invalid nil)))
                    ((limen-hooks-domain-settled-p (limen-hooks-claim-epoch claim) now
                                                   limen-hooks--timeout)))
          (let ((notices (limen-hooks--directory-file directory 'notices)))
            (make-directory notices t)
            (rename-file (expand-file-name name claimed)
                         (expand-file-name (limen-hooks-claim-notice claim) notices)
                         t)))))))

(defun limen-hooks--drained-p (directory)
  "Return non-nil when DIRECTORY's drain stands at the end of its only log."
  (limen-hooks-domain-drained-p (limen-hooks-directory-position directory)
                                (limen-hooks--size directory 'log)
                                (limen-hooks--size directory 'rotated-log)))

(defun limen-hooks--retire (runtime directory)
  "Rename DIRECTORY of RUNTIME to `retired/' once it is drained and idle.
A directory whose `answers' names a generation of RUNTIME's instance
stays; one idle past `limen-hooks-idle-directory-age' becomes the
tombstone `KEY.EPOCH'."
  (let ((now (floor (float-time)))
        (path (limen-hooks-directory-path directory)))
    (when (and (limen-hooks--drained-p directory)
               (limen-hooks-domain-retire-p
                (limen-hooks--mtime (file-attributes path))
                (limen-hooks--own-answers-p runtime path)
                now limen-hooks-idle-directory-age))
      (let ((retired (expand-file-name "retired" (limen-hooks-runtime-root runtime)))
            (name (limen-hooks-directory-name directory)))
        (make-directory retired t)
        (limen-hooks--unwatch-log name)
        (rename-file path (expand-file-name (limen-hooks-wire-print-retired name now) retired))
        (limen-hooks-domain-forget-directory runtime name)))))

(defun limen-hooks--bury (runtime tombstone)
  "Delete the drained TOMBSTONE of RUNTIME once no hook can append to it.
That is the hook timeout past the later of its rename and its last append."
  (when-let* ((retired (condition-case nil
                           (limen-hooks-wire-parse-retired
                            (limen-hooks-directory-name tombstone))
                         (limen-hooks-invalid nil)))
              ((limen-hooks--drained-p tombstone))
              (path (limen-hooks-directory-path tombstone))
              (written (limen-hooks--mtime
                        (or (file-attributes (limen-hooks--directory-file tombstone 'log))
                            (file-attributes path))))
              ((limen-hooks-domain-settled-p (max (cdr retired) written)
                                             (floor (float-time)) limen-hooks--timeout)))
    (delete-directory path t)
    (limen-hooks-domain-forget-directory runtime (limen-hooks-directory-name tombstone))))

(defun limen-hooks--tidy (runtime)
  "Return RUNTIME's stale claims, retire its idle directories, bury tombstones."
  (dolist (directory (limen-hooks--directories runtime))
    (condition-case err
        (if (limen-hooks--tombstone-p directory)
            (limen-hooks--bury runtime directory)
          (limen-hooks--reclaim-notices directory)
          (limen-hooks--retire runtime directory))
      (error (message "Limen hooks: %s" (error-message-string err))))))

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
                      (and (equal (alist-get 'pane_id agent) pane)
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
  "Drop every record kept for SESSION, its directories' pending context too.
The directories bound to SESSION are unbound.  The owner removes each
directory's answers and keeps draining it."
  (remhash session limen-hooks--drafts)
  (remhash session limen-hooks--pending)
  (when-let* ((runtime limen-hooks--runtime)
              (name (limen-hooks--session-name session)))
    (dolist (name (cons name (limen-hooks-domain-unbind runtime name)))
      (when-let* ((directory (gethash name (limen-hooks-runtime-directories runtime))))
        (limen-hooks-domain-drop-pending directory)
        (condition-case err
            (let ((path (limen-hooks-directory-path directory)))
              (when (and (limen-hooks--owner-p) (file-directory-p path))
                (limen-hooks--remove-answers path)))
          (error (message "Limen hooks: %s" (error-message-string err)))))))
  (remhash session limen-hooks--last))

(defun limen-hooks--draft (session context _root text)
  "Remember CONTEXT and its rendered TEXT as SESSION's latest draft."
  (puthash session (cons text context) limen-hooks--drafts))

(defun limen-hooks--compose (target text context)
  "Return TEXT alone when CONTEXT will reach TARGET through its prompt hook.
The hook carries the draft recorded for TARGET's session when CONTEXT is
its rendering, and a snapshot taken here when it is not.  Return nil,
letting Herdr append CONTEXT to the message, when this Emacs does not
own the runtime root, TARGET's provider has no hook installed, no session
answers for its pane, no hook is known to read the session's directories
per `limen-hooks--heard-p', or the buffer sent from gives no snapshot."
  (when (and limen-hooks-mode context (limen-hooks--owner-p))
    (when-let* ((agent-session (condition-case nil
                                   (herdr-agent-resolve-session target)
                                 (error nil)))
                (session (limen-herdr-session-for agent-session))
                ((limen-hooks--heard-p session))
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
          (let ((pending (if (alist-get 'selected pending)
                             (cons '(quoted . t) pending)
                           pending)))
            (puthash session pending limen-hooks--pending)
            (limen-hooks--publish-pending session pending))
          text)))))

(defun limen-hooks--queue-push (session context _root)
  "Carry CONTEXT on SESSION's next prompt when its provider has hooks installed.
An Emacs not owning the runtime root, or a session no hook is known to
read for per `limen-hooks--heard-p', leaves it to Herdr to type."
  (when (and limen-hooks-mode
             (limen-hooks--owner-p)
             (not (limen-session-closed-p session))
             (limen-hooks--heard-p session)
             (limen-hooks-installed-p (limen-session-provider session)
                                      limen-hooks--context-events))
    (puthash session context limen-hooks--pending)
    (limen-hooks--publish-pending session context)
    t))

(defun limen-hooks--request-session (request context)
  "Return the session the hook REQUEST in CONTEXT came from, or nil."
  (limen-hooks--session
   (limen-hooks--decode (alist-get 'session_base64 request))
   (limen-hooks--decode (alist-get 'server_base64 request))
   (limen-hooks--decode (alist-get 'pane_base64 request))
   context))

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
                          (list limen-herdr--live-line))
                  "\n")
     (or (limen-hooks--selection-block context) ""))))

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
REQUEST stands in.  A replayed edit opens nothing.  Runs after the hook
has answered, so the agent never waits on it."
  (when (and limen-hooks-review-edits
             (or session limen-hooks-answer-unattached)
             (or (not limen-hooks-review-attached-only)
                 (and session (limen-herdr-attached-p session)))
             (equal (alist-get 'hook_event_name payload) "PostToolUse")
             (not (alist-get 'replay payload)))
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

(defun limen-hooks-output (request context)
  "Run the hook subscribers on the CLI REQUEST in CONTEXT."
  (limen-hooks--output request context nil nil))

(defun limen-hooks--output (request context ts replay)
  "Run `limen-hooks-event-functions' on REQUEST in CONTEXT.
The subscribers' payload carries the line's TS and REPLAY, non-nil for a
line from before this Emacs owned the root."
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
           (session (limen-hooks--request-session request context))
           (answered (or session limen-hooks-answer-unattached))
           (turn-p (member event (limen-hooks--turn-context-events provider)))
           (payload (append payload
                            `((server . ,server) (pane . ,pane) (ts . ,ts) (replay . ,replay)
                              (context . ,(and answered
                                               (or turn-p
                                                   (equal event "UserPromptSubmit"))
                                               t))))))
      (run-hook-with-args 'limen-hooks-event-functions
                          provider payload session context))))

(defun limen-hooks--subscribe-review ()
  "Subscribe edit review while it is asked for, and drop it once it is not."
  (if limen-hooks-review-edits
      (limen-hooks-subscribe "review" :events (limen-hooks--review-events)
                             :function #'limen-hooks--review-edit)
    (limen-hooks-unsubscribe "review")))

(add-hook 'limen-session-open-hook #'limen-hooks--publish-session)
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
provider with installed hooks then carry only their text.  Disabling
unsubscribes them again.  While it is on, the published answers carry
context and every command that changes it republishes them."
  :global t
  :group 'limen-hooks
  (cond
   (limen-hooks-mode
    (limen-hooks-subscribe "context" :events limen-hooks--context-events)
    (limen-hooks--subscribe-review)
    (add-hook 'post-command-hook #'limen-hooks--refresh))
   (t
    (remove-hook 'post-command-hook #'limen-hooks--refresh)
    (when limen-hooks--refresh-timer
      (cancel-timer limen-hooks--refresh-timer)
      (setq limen-hooks--refresh-timer nil))
    (limen-hooks-unsubscribe "review")
    (limen-hooks-unsubscribe "context")))
  (limen-hooks--refresh))

(provide 'limen-hooks)
;;; limen-hooks.el ends here
