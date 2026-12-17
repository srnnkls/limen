;;; limen-memex.el --- Keep memex transcripts current as agents work -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Sören Nikolaus

;; Author: Sören Nikolaus <soeren@code17.io>
;; Version: 0.1.0
;; Keywords: tools, processes
;; URL: https://github.com/srnnkls/limen
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:

;; Redraws a memex transcript while the agent it records is working.  An
;; agent's hooks say when its conversation has moved - a prompt taken, a
;; tool answered, a turn finished - and `limen-memex-live-mode' redraws
;; the views of that conversation Emacs is showing.
;;
;; Shows a review thread's transcript popup: the conversation of a
;; receiver session the thread was typed into, narrowed to the prompts
;; that carried the thread's turns and what the agent did with them.

;;; Code:

(require 'cl-lib)
(require 'seq)
(require 'limen)
(require 'limen-hooks)

(declare-function memex-view-refresh "ext:memex-view" (&optional buffer))
(declare-function memex-view-session-filtered "ext:memex-view"
                  (session-id source-path filter &optional display))
(declare-function memex-api-sessions "ext:memex-api" (callback &rest keys))
(declare-function memex-entry-call "ext:memex-entry" (entry))
(declare-function memex-entry-kind "ext:memex-entry" (entry))
(declare-function herdr--entry-for-target "ext:herdr-agent" (target))
(defvar memex-view-session-id)
(defvar memex-view-source-path)

(defgroup limen-memex nil
  "Keep memex transcripts current as agents work."
  :group 'limen
  :prefix "limen-memex-")

(defcustom limen-memex-live-events
  '(("UserPromptSubmit") ("PostToolUse") ("Stop") ("SessionEnd"))
  "Hook events after which a view of the agent's conversation is redrawn.
Each is an (EVENT . MATCHER) spec as `limen-hooks-subscribe' takes it.
A tool use without a matcher runs the hook after every tool call, which
keeps a view moving through a long turn at the cost of a hook each.
Takes effect when `limen-memex-live-mode' is next enabled."
  :type '(repeat (cons string (choice (const nil) string)))
  :group 'limen-memex)

(defcustom limen-memex-live-delay 1.0
  "Seconds a view waits after its agent's last event before it is redrawn.
A turn runs tools in bursts, each firing a hook, and the harness writes
its transcript behind the hook: waiting lets both settle into one redraw."
  :type 'number
  :group 'limen-memex)

(defcustom limen-memex-live-visible-only t
  "Whether only a view shown in a visible window is redrawn.
A buried view stays as it was until it is refreshed or opened again."
  :type 'boolean
  :group 'limen-memex)

(defvar-local limen-memex--timer nil
  "The timer redrawing this view once its agent's events settle.")

(defun limen-memex-buffer-label (buffer)
  "Return the memex session BUFFER views, as an agent looks it up, or nil.
The viewer's name carries the transcript's path, which is how memex
keeps it rather than anything an agent asks memex for."
  (with-current-buffer buffer
    (when-let* ((id (bound-and-true-p memex-view-session-id)))
      (format "memex session %s" id))))

(add-hook 'limen-herdr-buffer-label-functions #'limen-memex-buffer-label)

(defun limen-memex--present (value)
  "Return VALUE when it is a non-empty string, or nil."
  (and (stringp value) (not (string-empty-p value)) value))

(defun limen-memex--view-p (buffer payload)
  "Return non-nil when BUFFER is a memex view of PAYLOAD's conversation.
The transcript file names the conversation when both sides know it,
since one session id can recur across files; the session id names it
where a harness reports no transcript."
  (and (eq (buffer-local-value 'major-mode buffer) 'memex-session-mode)
       (let ((id (limen-memex--present (alist-get 'session_id payload)))
             (transcript (limen-memex--present (alist-get 'transcript_path payload)))
             (shown (buffer-local-value 'memex-view-session-id buffer))
             (shown-path (limen-memex--present
                          (buffer-local-value 'memex-view-source-path buffer))))
         (if (and transcript shown-path)
             (limen--file-equivalent-p transcript shown-path)
           (and id (equal id shown))))))

(defun limen-memex--views (payload)
  "Return the live memex views of PAYLOAD's conversation to redraw."
  (seq-filter (lambda (buffer)
                (and (limen-memex--view-p buffer payload)
                     (or (not limen-memex-live-visible-only)
                         (get-buffer-window buffer 'visible))))
              (buffer-list)))

(defun limen-memex-shows-agent-p (target)
  "Return non-nil when this buffer is a memex view of TARGET's conversation.
TARGET is a herdr agent's (SERVER-KEY . TERMINAL-ID), and its
conversation is the session herdr reports the agent running, by id or
by transcript."
  (when-let* (((derived-mode-p 'memex-session-mode))
              ((fboundp 'herdr--entry-for-target))
              (reference (alist-get 'agent_session (herdr--entry-for-target target))))
    (limen-memex--view-p
     (current-buffer)
     (pcase (alist-get 'kind reference)
       ("id" `((session_id . ,(alist-get 'value reference))))
       ("path" `((transcript_path . ,(alist-get 'value reference))))))))

(defun limen-memex--refresh (buffer)
  "Redraw BUFFER's transcript, unless it was killed while waiting."
  (when (buffer-live-p buffer)
    (with-current-buffer buffer
      (setq limen-memex--timer nil))
    (memex-view-refresh buffer)))

(defun limen-memex--schedule (buffer)
  "Redraw BUFFER once `limen-memex-live-delay' passes without another event."
  (with-current-buffer buffer
    (when (timerp limen-memex--timer)
      (cancel-timer limen-memex--timer))
    (setq limen-memex--timer
          (run-with-timer limen-memex-live-delay nil
                          #'limen-memex--refresh buffer))))

(defun limen-memex--on-event (_provider payload _session _request)
  "Schedule a redraw of every view of the conversation hook PAYLOAD reports.
Answers nil, adding nothing to the context a prompt carries."
  (mapc #'limen-memex--schedule (limen-memex--views payload))
  nil)

(defun limen-memex--cancel-all ()
  "Cancel every redraw still waiting."
  (dolist (buffer (buffer-list))
    (with-current-buffer buffer
      (when (timerp limen-memex--timer)
        (cancel-timer limen-memex--timer)
        (setq limen-memex--timer nil)))))

;;;###autoload
(define-minor-mode limen-memex-live-mode
  "Redraw memex transcripts as the agents they record work.
Enabling subscribes `limen-memex-live-events', which asks once per
provider where they are missing after the current command.  Each event
redraws the views of its agent's conversation once the events pause for
`limen-memex-live-delay'.  Disabling unsubscribes them."
  :global t
  :group 'limen-memex
  (cond
   (limen-memex-live-mode
    (unless (and (require 'memex-view nil t) (fboundp 'memex-view-refresh))
      (setq limen-memex-live-mode nil)
      (user-error "Live memex views need `memex-view-refresh' from memex-view"))
    (limen-hooks-subscribe "memex" :events limen-memex-live-events
                           :function #'limen-memex--on-event))
   (t
    (limen-hooks-unsubscribe "memex")
    (limen-memex--cancel-all))))

;;; Thread popup

(cl-defstruct (limen-memex-popup (:constructor limen-memex--make-popup))
  "A transcript popup narrowed to the prompts of one review thread.
SESSIONS are the receiver sessions the thread reached, newest first,
each a cons of its session id and transcript file, and INDEX the one
shown.  HEADERS are the turn headers a prompt of the thread carries,
and ACTION the `display-buffer' action the first session is shown
under."
  (sessions nil :read-only t)
  (headers nil :read-only t)
  (action nil :read-only t)
  (index 0 :read-only t))

(defvar-local limen-memex--popup nil
  "The `limen-memex-popup' this filtered transcript shows.")
(put 'limen-memex--popup 'permanent-local t)

(defun limen-memex--thread-prompt-p (entry headers)
  "Return non-nil when ENTRY is a person's prompt carrying one of HEADERS."
  (and (eq (memex-entry-kind entry) 'human)
       (let ((text (alist-get 'text (memex-entry-call entry))))
         (and (stringp text)
              (seq-some (lambda (header) (string-search header text)) headers)))))

(defun limen-memex-thread-filter (headers)
  "Return a memex record filter keeping the prompts that carry HEADERS.
HEADERS are turn headers, `[ID] ' and a turn's first line.  The filter
takes a session's entries and keeps each prompt carrying one of them
with every entry after it up to the next prompt: the agent's answer and
its tool calls."
  (lambda (entries)
    (let (kept keep)
      (dolist (entry entries)
        (when (eq (memex-entry-kind entry) 'human)
          (setq keep (limen-memex--thread-prompt-p entry headers)))
        (when keep
          (push entry kept)))
      (nreverse kept))))

(defun limen-memex--indexed-source (sessions transcript)
  "Return the source path of the session among SESSIONS that TRANSCRIPT names.
SESSIONS are memex's sessions of one session id; without one whose
source is TRANSCRIPT, the first one's source answers."
  (alist-get 'source_path
             (or (seq-find (lambda (session)
                             (limen--file-equivalent-p
                              transcript (alist-get 'source_path session)))
                           sessions)
                 (car sessions))))

(defun limen-memex--show-popup (popup window)
  "Show POPUP's session at its index, in WINDOW when it is live.
Without WINDOW the transcript goes up under POPUP's action.  A session
memex has not indexed is only reported."
  (pcase-let ((`(,id . ,transcript) (nth (limen-memex-popup-index popup)
                                         (limen-memex-popup-sessions popup))))
    (memex-api-sessions
     (lambda (sessions)
       (if-let* ((source (limen-memex--indexed-source sessions transcript)))
           (memex-view-session-filtered
            id source (limen-memex-thread-filter (limen-memex-popup-headers popup))
            (lambda (buffer)
              (with-current-buffer buffer
                (setq limen-memex--popup popup)
                (limen-memex-popup-mode 1))
              (if (window-live-p window)
                  (set-window-buffer window buffer)
                (display-buffer buffer (limen-memex-popup-action popup)))))
         (message "memex has not indexed session %s yet" id)))
     :session-id id
     :errback (lambda (error)
                (message "memex cannot list session %s: %S" id error)))))

(defun limen-memex-thread-popup (sessions headers &optional action)
  "Show the newest of SESSIONS narrowed to the prompts carrying HEADERS.
SESSIONS are a thread's receiver sessions, newest first, each a cons of
its session id and transcript file, and HEADERS the headers of the
thread's turns.  The transcript is memex's filtered view of the
session, shown under the `display-buffer' ACTION; in it
\\<limen-memex-popup-mode-map>\\[limen-memex-popup-next] steps to the next
session (FR-16, AD-8)."
  (unless (progn (require 'memex-view nil t)
                 (and (fboundp 'memex-view-session-filtered)
                      (fboundp 'memex-api-sessions)))
    (user-error "The transcript popup needs memex-view"))
  (limen-memex--show-popup
   (limen-memex--make-popup :sessions sessions :headers headers :action action)
   nil))

(defun limen-memex-popup-next ()
  "Show the thread popup's next receiver session in this window.
After the oldest session the newest comes again."
  (interactive)
  (let* ((popup (or limen-memex--popup
                    (user-error "This transcript is no thread popup")))
         (count (length (limen-memex-popup-sessions popup))))
    (if (< count 2)
        (message "The thread reached this session only")
      (limen-memex--show-popup
       (limen-memex--make-popup
        :sessions (limen-memex-popup-sessions popup)
        :headers (limen-memex-popup-headers popup)
        :action (limen-memex-popup-action popup)
        :index (mod (1+ (limen-memex-popup-index popup)) count))
       (selected-window)))))

(defvar-keymap limen-memex-popup-mode-map
  :doc "Keymap for `limen-memex-popup-mode'."
  "]" #'limen-memex-popup-next)

(define-minor-mode limen-memex-popup-mode
  "Step through the receiver sessions of a thread's transcript popup.
\\{limen-memex-popup-mode-map}"
  :lighter nil
  :keymap limen-memex-popup-mode-map)
(put 'limen-memex-popup-mode 'permanent-local t)

(provide 'limen-memex)
;;; limen-memex.el ends here
