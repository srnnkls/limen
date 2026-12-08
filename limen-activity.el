;;; limen-activity.el --- When each Herdr agent last worked -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Sören Nikolaus

;; Author: Sören Nikolaus <soeren@code17.io>
;; Version: 0.1.0
;; Keywords: tools, processes
;; URL: https://github.com/srnnkls/limen
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:

;; Answers `herdr-status-updated-functions' with the time an agent last
;; worked: the later of its last hook and the last record of its
;; transcript.  An agent no hook has reached yet is read from the
;; transcript its harness keeps, so one started before Limen was
;; listening still has a time.

;;; Code:

(require 'limen)
(require 'limen-hooks)
(require 'limen-transcript)

(declare-function herdr-entry-directory "ext:herdr" (entry))
(declare-function herdr-status-request-refresh "ext:herdr-status" ())

(defvar herdr-status-updated-functions)

(defconst limen-activity-events '(("SessionStart") ("UserPromptSubmit") ("Stop"))
  "The hook events an agent's activity is heard on.
Each is an (EVENT . MATCHER) spec as `limen-hooks-subscribe' takes it.")

(defvar limen-activity--heard (make-hash-table :test #'equal)
  "The last hook of each agent, keyed by server and pane.
Each value is a cons of the time it ran and the transcript it named.")

(defvar limen-activity--written (make-hash-table :test #'equal)
  "The last record time read from each transcript, keyed by file.
Each value is a cons of the modification time it was read at and the
record time, so a transcript is read again only once it changes.")

(defvar limen-activity--transcripts (make-hash-table :test #'equal)
  "The transcript found for each agent, or nil for none.
Keyed by server, pane and harness session.")

(defun limen-activity--key (server pane)
  "Return the key SERVER's PANE is recorded under."
  (cons (limen-server-key server) pane))

(defun limen-activity--record (_provider payload _session _context)
  "Note the time PAYLOAD's agent ran a hook and the transcript it named.
Answers nil, adding nothing to the context a prompt carries."
  (when-let* ((server (alist-get 'server payload))
              (pane (alist-get 'pane payload))
              ((stringp pane))
              ((not (string-empty-p pane))))
    (let ((transcript (alist-get 'transcript_path payload)))
      (puthash (limen-activity--key server pane)
               (cons (current-time)
                     (and (stringp transcript) (not (string-empty-p transcript))
                          transcript))
               limen-activity--heard))
    (when (fboundp 'herdr-status-request-refresh)
      (run-at-time 0 nil #'herdr-status-request-refresh)))
  nil)

(defun limen-activity--transcript (entry)
  "Return the transcript agent ENTRY's harness keeps, or nil.
The lookup can walk a harness's whole session store, so its answer is
kept for as long as the pane runs the same session."
  (let* ((session (alist-get 'value (alist-get 'agent_session entry)))
         (key (list (limen-server-key (alist-get 'server_key entry))
                    (alist-get 'terminal_id entry) session))
         (found (gethash key limen-activity--transcripts 'unknown)))
    (if (not (eq found 'unknown))
        found
      (puthash key
               (ignore-errors
                 (limen-transcript-file
                  (intern (or (alist-get 'agent entry) ""))
                  session
                  (or (herdr-entry-directory entry) default-directory)))
               limen-activity--transcripts))))

(defun limen-activity--written (file)
  "Return when FILE's last record was written, or nil."
  (when-let* ((attributes (file-attributes file))
              (modified (file-attribute-modification-time attributes)))
    (let ((read (gethash file limen-activity--written)))
      (if (and read (time-equal-p (car read) modified))
          (cdr read)
        (cdr (puthash file (cons modified (limen-transcript-last-time file))
                      limen-activity--written))))))

(defun limen-activity-time (entry)
  "Return when agent ENTRY last worked, or nil when nothing says.
That is the later of its last hook and its transcript's last record."
  (let* ((heard (gethash (limen-activity--key (alist-get 'server_key entry)
                                              (alist-get 'terminal_id entry))
                         limen-activity--heard))
         (file (or (cdr heard) (limen-activity--transcript entry)))
         (written (and file (limen-activity--written file))))
    (cond ((and heard written)
           (if (time-less-p (car heard) written) written (car heard)))
          (heard (car heard))
          (t written))))

;;;###autoload
(define-minor-mode limen-activity-mode
  "Date each agent in `herdr-status' by when it last worked.
Enabling asks for the hook events activity is heard on, the way
`limen-hooks-mode' asks for its own; disabling takes them back out."
  :global t
  :group 'limen
  (if limen-activity-mode
      (progn
        (add-hook 'herdr-status-updated-functions #'limen-activity-time)
        (limen-hooks-subscribe "activity" :events limen-activity-events
                               :function #'limen-activity--record))
    (remove-hook 'herdr-status-updated-functions #'limen-activity-time)
    (limen-hooks-unsubscribe "activity")))

(provide 'limen-activity)
;;; limen-activity.el ends here
