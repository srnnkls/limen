;;; limen-scholia.el --- Expose scholia annotation sessions -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Sören Nikolaus

;; Author: Sören Nikolaus <soeren@code17.io>
;; Version: 0.1.0
;; Keywords: tools, processes
;; URL: https://github.com/srnnkls/limen
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:

;; Registers `annotation.*' operations over scholia's sessions, which
;; read annotations and threads, answer a thread and root a new one,
;; with Emacs commands for the last two; adds an `annotations' section
;; to `context.get', names the visible sessions in the header of a Herdr
;; message, and lets the message field carry annotations above the
;; message.  Requires scholia.

;;; Code:

(require 'cl-lib)
(require 'limen)
(require 'limen-herdr)
(require 'limen-review)

(declare-function scholia-session-list "ext:scholia-session" ())
(declare-function scholia-session-name-p "ext:scholia-core" (name))
(declare-function scholia-session-file "ext:scholia-core" (&optional name))
(declare-function scholia-session-default-name "ext:scholia-core" ())
(declare-function scholia-effective-sessions "ext:scholia-core" ())
(declare-function scholia-project-session "ext:scholia-core" (root))
(declare-function scholia-db-files "ext:scholia-db" (session-file))
(declare-function scholia-db-record "ext:scholia-db" (session-file file))
(declare-function scholia-db-record-file "ext:scholia-db" (record))
(declare-function scholia-db-record-annotations "ext:scholia-db" (record))
(declare-function scholia-db-annotation-id "ext:scholia-db" (annotation))
(declare-function scholia-db-annotation-line "ext:scholia-db" (annotation))
(declare-function scholia-db-annotation-column "ext:scholia-db" (annotation))
(declare-function scholia-db-annotation-end-column "ext:scholia-db" (annotation))
(declare-function scholia-db-annotation-text "ext:scholia-db" (annotation))
(declare-function scholia-db-annotation-annotated-text "ext:scholia-db"
                  (annotation))
(declare-function scholia-db-annotation-reply-to "ext:scholia-db" (annotation))
(declare-function scholia-db-annotation-author "ext:scholia-db" (annotation))
(declare-function scholia-db-annotation-author-kind "ext:scholia-db" (annotation))
(declare-function scholia-db-annotation-review-agent "ext:scholia-db" (annotation))
(declare-function scholia-db-annotation-sends "ext:scholia-db" (annotation))
(declare-function scholia-db-session-review-agent "ext:scholia-db" (session-file))
(declare-function scholia-db-send-session-id "ext:scholia-db" (send))
(declare-function scholia-db-make-id "ext:scholia-db" ())
(declare-function scholia-db-make-annotation "ext:scholia-db"
                  (id text beg end annotated-text &optional color position reply-to))
(declare-function scholia-db-annotation-set-agent "ext:scholia-db"
                  (annotation agent session-id &optional prompt-id))
(declare-function scholia-db-add-reply "ext:scholia-db" (session-file file reply))
(declare-function scholia-db-add-reply-with-send "ext:scholia-db"
                  (session-file file reply send))
(declare-function scholia-db-add-root "ext:scholia-db"
                  (session-file file start-line end-line text &rest fields))
(declare-function scholia-reload-annotations "ext:scholia-core"
                  (file &optional session))
(declare-function scholia-chain-at-point "ext:scholia-core" ())
(declare-function scholia-export-turn-reference "ext:scholia-export" (turn))
(declare-function scholia-export-thread-reference "ext:scholia-export" (root file))
(declare-function scholia-export-thread-payload "ext:scholia-export"
                  (session file thread &optional marked))
(declare-function scholia-export-session "ext:scholia-export"
                  (sessions &optional target format))
(declare-function scholia-export--session-record "ext:scholia-export"
                  (record cache format))
(declare-function scholia-session-name "ext:scholia-core" ())
(declare-function scholia-edit-glyph "ext:scholia-edit" (name fallback &optional color))
(defvar scholia-edit-icon)
(defvar scholia-edit-icon-fallback)
(declare-function scholia-herdr-annotations "ext:scholia-herdr"
                  (scope &optional beg end))
(declare-function scholia-export--threads "ext:scholia-export" (annotations))
(declare-function herdr-message-quote "ext:herdr-agent"
                  (text &optional place conversation))
(declare-function herdr-message--conversation-p "ext:herdr-agent" (target))
(defvar scholia-visible-sessions)
(defvar scholia-mode)
(defvar scholia-export-directory)
(defvar scholia-thread-status-function)
(defvar scholia-review-send-function)

(defconst limen-scholia-available-p
  (and (require 'scholia-vars nil t)
       (require 'scholia-core nil t)
       (require 'scholia-db nil t)
       (require 'scholia-session nil t)
       (require 'scholia-export nil t)
       t)
  "Non-nil when scholia loaded; the operations stay disabled otherwise.")

(defconst limen-scholia--formats '("rustc" "diff" "integrate" "compact" "yaml")
  "Export formats accepted by `annotation.export'.")

(defconst limen-scholia--entrypoint "`limen annotations list`"
  "CLI entrypoint named in message headers.")

(defun limen-scholia--sessions ()
  "Return every session name scholia knows."
  (scholia-session-list))

(defun limen-scholia--visible-sessions (&optional buffer)
  "Return the sessions drawn in BUFFER that exist on disk."
  (with-current-buffer (or buffer (current-buffer))
    (seq-filter (lambda (name)
                  (and (scholia-session-name-p name)
                       (file-exists-p (scholia-session-file name))))
                (scholia-effective-sessions))))

(defun limen-scholia--project-session (root)
  "Return the session the project at ROOT is assigned to, or nil."
  (and root (scholia-project-session root)))

(defun limen-scholia--target-p (name root)
  "Return non-nil when NAME is the global or ROOT project write target."
  (or (equal name (scholia-session-default-name))
      (and root (equal name (limen-scholia--project-session root)))))

(defun limen-scholia-write-target (root)
  "Return the session the project at ROOT writes to."
  (or (limen-scholia--project-session root) (scholia-session-default-name)))

(defun limen-scholia--confined-files (name root)
  "Return the files of session NAME allowed below ROOT."
  (seq-filter (lambda (file) (limen-project-file-p file root))
              (scholia-db-files (scholia-session-file name))))

(defun limen-scholia--session-record (name root)
  "Return the JSON record for session NAME confined to ROOT."
  `((name . ,name)
    (active . ,(if (member name scholia-visible-sessions) t :json-false))
    (target . ,(if (limen-scholia--target-p name root) t :json-false))
    (files . ,(length (limen-scholia--confined-files name root)))))

(cl-defstruct (limen-scholia--thread (:constructor limen-scholia--make-thread))
  "A thread of a scholia session.
SESSION is the session name, FILE the file its root annotates and TURNS
its turns, the root first."
  (session nil :read-only t)
  (file nil :read-only t)
  (turns nil :read-only t))

(defun limen-scholia--later (turn turns)
  "Return the turns after TURN among TURNS."
  (cdr (memq turn turns)))

(defun limen-scholia--status (turn turns)
  "Return the name of TURN's status in its thread TURNS, or nil."
  (when-let* ((status (limen-review-turn-status
                       turn nil (limen-scholia--later turn turns))))
    (symbol-name status)))

(defun limen-scholia--annotation-record (session file annotation turns)
  "Return the JSON record for ANNOTATION of FILE in SESSION.
TURNS is the thread ANNOTATION is a turn of, its root first."
  `((id . ,(scholia-db-annotation-id annotation))
    (session . ,session)
    (file . ,file)
    (line . ,(scholia-db-annotation-line annotation))
    (column . ,(scholia-db-annotation-column annotation))
    (end_column . ,(scholia-db-annotation-end-column annotation))
    (text . ,(scholia-db-annotation-text annotation))
    (annotated_text . ,(scholia-db-annotation-annotated-text annotation))
    (reply_to . ,(scholia-db-annotation-reply-to annotation))
    (thread . ,(scholia-db-annotation-id (car turns)))
    (status . ,(limen-scholia--status annotation turns))))

(defun limen-scholia--require-session (name)
  "Return NAME when it is a known session, else signal invalid arguments."
  (unless (and (scholia-session-name-p name)
               (member name (limen-scholia--sessions)))
    (signal 'limen-invalid-arguments (list (format "Unknown session %s" name))))
  name)

(defun limen-scholia--selected-sessions (arguments &optional all)
  "Return the sessions ARGUMENTS select.
Without a named session, default to every session when ALL is non-nil,
else to the visible ones."
  (let ((name (alist-get 'session arguments)))
    (cond (name (list (limen-scholia--require-session name)))
          (all (limen-scholia--sessions))
          (t (limen-scholia--visible-sessions)))))

(defun limen-scholia--selected-file (arguments root)
  "Return the confined file ARGUMENTS name below ROOT, or nil."
  (when-let* ((value (alist-get 'path arguments)))
    (or (limen-project-path value root)
        (signal 'limen-operation-failed
                (list "Path is outside the project or denied")))))

(defun limen-scholia--session-records-for (name files)
  "Return records of session NAME for FILES, dropping absent ones."
  (let ((session-file (scholia-session-file name)))
    (delq nil (mapcar (lambda (file) (scholia-db-record session-file file))
                      files))))

(defun limen-scholia--sessions-operation (_arguments context)
  "List scholia sessions confined to CONTEXT's project root."
  (let ((root (limen-request-project-root context)))
    (vconcat (mapcar (lambda (name) (limen-scholia--session-record name root))
                     (limen-scholia--sessions)))))

(defun limen-scholia--calling-agent (context)
  "Return CONTEXT's `limen-calling-agent', or signal invalid arguments."
  (or (limen-request-calling-agent context)
      (signal 'limen-invalid-arguments
              '("The mine field needs a call from an agent"))))

(defun limen-scholia--list-operation (arguments context)
  "List annotations selected by ARGUMENTS below CONTEXT's project root.
ARGUMENTS' `open' keeps the threads awaiting an agent and `mine' those
of the calling agent; either keeps every turn of a thread it selects.
Without a named session, `mine' searches every session, others the
visible ones."
  (let* ((root (limen-request-project-root context))
         (limit (alist-get 'limit arguments))
         (file (limen-scholia--selected-file arguments root))
         (open (eq (alist-get 'open arguments) t))
         (agent (and (eq (alist-get 'mine arguments) t)
                     (limen-scholia--calling-agent context)))
         (receiver (and agent (limen-review-agent-receiver agent)))
         (records nil))
    (when (and (integerp limit) (< limit 0))
      (signal 'limen-invalid-arguments '("The limit field must not be negative")))
    (catch 'done
      (dolist (name (limen-scholia--selected-sessions arguments agent))
        (let ((binding (and agent (limen-review-binding name))))
          (dolist (record (limen-scholia--session-records-for
                           name (if file
                                    (list file)
                                  (limen-scholia--confined-files name root))))
            (let* ((annotations (scholia-db-record-annotations record))
                   (threads (limen-review-threads annotations)))
              (dolist (annotation annotations)
                (let ((turns (seq-find (lambda (turns) (memq annotation turns))
                                       threads)))
                  (when (and (or (not open) (limen-scholia--open-thread-p turns))
                             (or (not agent)
                                 (limen-scholia--mine-thread-p
                                  turns binding agent receiver)))
                    (when (and (integerp limit) (>= (length records) limit))
                      (throw 'done nil))
                    (push (limen-scholia--annotation-record
                           name (scholia-db-record-file record) annotation turns)
                          records)))))))))
    (vconcat (nreverse records))))

(defun limen-scholia--export-operation (arguments context)
  "Render annotations selected by ARGUMENTS below CONTEXT's project root."
  (let* ((root (limen-request-project-root context))
         (name (limen-scholia--require-session (alist-get 'session arguments)))
         (format (intern (or (alist-get 'format arguments) "rustc")))
         (file (limen-scholia--selected-file arguments root)))
    (condition-case nil
        (if file
            (let ((cache (make-hash-table :test #'equal)))
              (mapconcat (lambda (record)
                           (scholia-export--session-record record cache format))
                         (limen-scholia--session-records-for name (list file))
                         "\n\n"))
          (let ((files (limen-scholia--confined-files name root)))
            (cl-letf (((symbol-function 'scholia-export--session-records)
                       (lambda (session)
                         (limen-scholia--session-records-for
                          session (sort (copy-sequence files) #'string<)))))
              (scholia-export-session name nil format))))
      (scholia-export-unknown-format
       (signal 'limen-invalid-arguments
               (list (format "Unknown export format %s" format)))))))

(defun limen-scholia--open-thread-p (thread)
  "Return non-nil when THREAD's last turn is not an agent turn.
THREAD is its turns, the root first."
  (not (eq (scholia-db-annotation-author-kind (car (last thread))) 'agent)))

(defun limen-scholia--mine-thread-p (thread binding agent receiver)
  "Return non-nil when THREAD belongs to calling AGENT.
It does when its root's `:review-agent', else BINDING, its session's,
names AGENT, or when a turn of it was sent to RECEIVER, AGENT's
`limen-review-receiver' or nil.  AGENT is a `limen-calling-agent' and
THREAD its turns, the root first."
  (or (equal (limen-review-thread-agent (car thread) binding)
             (limen-calling-agent-name agent))
      (and receiver
           (let ((id (limen-review-receiver-session-id receiver)))
             (seq-some (lambda (turn)
                         (seq-some (lambda (send)
                                     (equal (scholia-db-send-session-id send) id))
                                   (scholia-db-annotation-sends turn)))
                       thread)))))

(defun limen-scholia--turn-p (id turn)
  "Return non-nil when TURN carries ID."
  (equal (scholia-db-annotation-id turn) id))

(defun limen-scholia--find-thread (id root)
  "Return the `limen-scholia--thread' holding the turn ID below ROOT.
Every session is searched, confined to ROOT; signal
`limen-invalid-arguments' when none holds ID."
  (or (catch 'found
        (dolist (name (limen-scholia--sessions))
          (dolist (record (limen-scholia--session-records-for
                           name (limen-scholia--confined-files name root)))
            (dolist (turns (limen-review-threads
                            (scholia-db-record-annotations record)))
              (when (seq-find (apply-partially #'limen-scholia--turn-p id) turns)
                (throw 'found (limen-scholia--make-thread
                               :session name :file (scholia-db-record-file record)
                               :turns turns)))))))
      (signal 'limen-invalid-arguments (list (format "Unknown annotation %s" id)))))

(defun limen-scholia--turn-record (turn turns marked)
  "Return the JSON record of TURN of the thread TURNS, MARKED or not."
  `((id . ,(scholia-db-annotation-id turn))
    (author . ,(scholia-db-annotation-author turn))
    (author_kind . ,(symbol-name (scholia-db-annotation-author-kind turn)))
    (status . ,(limen-scholia--status turn turns))
    (text . ,(scholia-db-annotation-text turn))
    (marked . ,(if marked t :json-false))))

(defun limen-scholia--show-operation (arguments context)
  "Return the thread of the turn ARGUMENTS name in reference form.
The thread is found among CONTEXT's sessions by a thread or turn id,
the named turn marked; ARGUMENTS' `since' keeps only the turns after
the one it names."
  (let* ((root (limen-request-project-root context))
         (id (alist-get 'id arguments))
         (since (alist-get 'since arguments))
         (thread (limen-scholia--find-thread id root))
         (file (limen-scholia--thread-file thread))
         (turns (limen-scholia--thread-turns thread))
         (head (car turns))
         (shown (if since
                    (cdr (or (seq-drop-while
                              (lambda (turn) (not (limen-scholia--turn-p since turn)))
                              turns)
                             (signal 'limen-invalid-arguments
                                     (list (format "No turn %s in thread %s" since
                                                   (scholia-db-annotation-id head))))))
                  turns))
         (scholia-export-directory root)
         (scholia-thread-status-function
          (lambda (_session turn)
            (limen-review-turn-status turn nil (limen-scholia--later turn turns))))
         (reference (scholia-export-thread-reference head file)))
    `((thread . ,(scholia-db-annotation-id head))
      (reference . ,reference)
      (anchor . ,(scholia-db-annotation-annotated-text head))
      (turns . ,(vconcat (mapcar (lambda (turn)
                                   (limen-scholia--turn-record
                                    turn turns (limen-scholia--turn-p id turn)))
                                 shown)))
      (text . ,(if since
                   (string-join (cons reference
                                      (mapcar #'scholia-export-turn-reference shown))
                                "\n\n")
                 (scholia-export-thread-payload
                  (limen-scholia--thread-session thread) file turns id))))))

(defun limen-scholia--text (arguments)
  "Return ARGUMENTS' text, or signal invalid arguments when it is blank."
  (let ((text (alist-get 'text arguments)))
    (when (string-blank-p text)
      (signal 'limen-invalid-arguments '("The text field must not be empty")))
    text))

(defun limen-scholia--reply-operation (arguments context)
  "Append ARGUMENTS' text as a turn under the thread of the id they name.
The turn is authored by CONTEXT's calling agent and recorded delivered
to its receiver session, or authored by the user without one; while
`limen-review-mode' is on, the user's turn in a thread with an agent
answers its last turn and is queued for that agent."
  (let* ((id (alist-get 'id arguments))
         (text (limen-scholia--text arguments))
         (thread (limen-scholia--find-thread id (limen-request-project-root context)))
         (session (limen-scholia--thread-session thread))
         (session-file (scholia-session-file session))
         (file (limen-scholia--thread-file thread))
         (agent (limen-request-calling-agent context))
         (receiver (and agent (limen-review-agent-receiver agent)))
         (root (car (limen-scholia--thread-turns thread)))
         (reply (scholia-db-make-annotation (scholia-db-make-id) text
                                            nil nil nil nil nil id)))
    (cond
     ((and (not agent) (bound-and-true-p limen-review-mode)
           (limen-review-thread-agent root (limen-review-binding session)))
      (setq reply (limen-review-accept session file
                                       (scholia-db-annotation-id root) text))
      (scholia-reload-annotations file session))
     (receiver
      (let ((name (limen-calling-agent-name agent))
            (session-id (limen-review-receiver-session-id receiver)))
        (scholia-db-add-reply-with-send
         session-file file (scholia-db-annotation-set-agent reply name session-id)
         (limen-review-delivered-send name receiver))
        (scholia-reload-annotations file session)
        (limen-review-note-reply session-id)))
     (t
      (scholia-db-add-reply
       session-file file
       (if agent
           (scholia-db-annotation-set-agent reply (limen-calling-agent-name agent) nil)
         reply))
      (scholia-reload-annotations file session)))
    `((id . ,(scholia-db-annotation-id reply))
      (thread . ,(scholia-db-annotation-id root)))))

(defun limen-scholia--parse-range (value)
  "Return the file and lines VALUE, a FILE:LINE[-LINE] string, names.
The result is a list (FILE LINE END-LINE); signal
`limen-invalid-arguments' when VALUE has another shape."
  (save-match-data
    (if (and (stringp value)
             (string-match "\\`\\(.+\\):\\([1-9][0-9]*\\)\\(?:-\\([1-9][0-9]*\\)\\)?\\'"
                           value))
        (let* ((file (match-string 1 value))
               (line (string-to-number (match-string 2 value)))
               (end (if (match-beginning 3)
                        (string-to-number (match-string 3 value))
                      line)))
          (if (< end line)
              (signal 'limen-invalid-arguments
                      (list (format "The range %s ends before it starts" value)))
            (list file line end)))
      (signal 'limen-invalid-arguments
              (list (format "Expected FILE:LINE[-LINE], got %s" value))))))

(defun limen-scholia--bound-session (agent)
  "Return the first session bound to calling AGENT, or nil."
  (let ((name (limen-calling-agent-name agent)))
    (seq-find (lambda (session) (equal (limen-review-binding session) name))
              (limen-scholia--sessions))))

(defun limen-scholia--add-file (path root)
  "Return the existing file PATH names below ROOT, or signal it failed."
  (let ((file (or (limen-project-path path root)
                  (signal 'limen-operation-failed
                          (list "Path is outside the project or denied")))))
    (unless (file-regular-p file)
      (signal 'limen-operation-failed (list (format "No file %s" path))))
    file))

(defun limen-scholia--add-operation (arguments context)
  "Create a thread root on the range ARGUMENTS name below CONTEXT's root.
The root goes to ARGUMENTS' session, else the session bound to the
calling agent, else the project's write target; ARGUMENTS' agent sets
the root's `:review-agent'."
  (pcase-let* ((root (limen-request-project-root context))
               (`(,path ,line ,end) (limen-scholia--parse-range
                                     (alist-get 'range arguments)))
               (file (limen-scholia--add-file path root))
               (text (limen-scholia--text arguments))
               (agent (limen-request-calling-agent context))
               (session (if-let* ((name (alist-get 'session arguments)))
                            (limen-scholia--require-session name)
                          (or (and agent (limen-scholia--bound-session agent))
                              (limen-scholia-write-target root))))
               (receiver (and agent (limen-review-agent-receiver agent)))
               (fields (append
                        (and agent
                             (scholia-db-annotation-set-agent
                              nil (limen-calling-agent-name agent)
                              (and receiver
                                   (limen-review-receiver-session-id receiver))))
                        (when-let* ((review-agent (alist-get 'agent arguments)))
                          (list :review-agent review-agent))))
               (stored (condition-case nil
                           (apply #'scholia-db-add-root (scholia-session-file session)
                                  file line end text fields)
                         (args-out-of-range
                          (signal 'limen-invalid-arguments
                                  (list (format "Lines %d-%d are outside %s"
                                                line end path)))))))
    (scholia-reload-annotations file session)
    `((id . ,(scholia-db-annotation-id stored))
      (session . ,session)
      (file . ,file)
      (line . ,line))))

(defun limen-scholia--user-request ()
  "Return a request acting as the user in the current buffer's project."
  (limen-make-request :project-root (limen--project-root default-directory)))

(defun limen-scholia--read-turn-id ()
  "Return the id of the turn point is on, or signal a user error."
  (if-let* ((thread (and (fboundp 'scholia-chain-at-point)
                         (scholia-chain-at-point))))
      (scholia-db-annotation-id (plist-get thread :turn))
    (user-error "No annotation at point")))

;;;###autoload
(defun limen-annotation-reply (id text)
  "Answer the turn ID with TEXT as the user, through `annotation.reply'.
Interactively, ID is the turn point is on."
  (interactive (list (limen-scholia--read-turn-id) (read-string "Reply: ")))
  (limen-scholia--reply-operation `((id . ,id) (text . ,text))
                                  (limen-scholia--user-request)))

(defun limen-scholia--read-range ()
  "Return the FILE:LINE[-LINE] range of the region or the current line."
  (let* ((file (or (buffer-file-name (buffer-base-buffer))
                   (user-error "Buffer visits no file")))
         (beg (if (use-region-p) (region-beginning) (point)))
         (end (if (use-region-p) (region-end) (point)))
         (first (line-number-at-pos beg t))
         (last (line-number-at-pos
                (if (and (> end beg) (save-excursion (goto-char end) (bolp)))
                    (1- end)
                  end)
                t)))
    (if (= first last)
        (format "%s:%d" file first)
      (format "%s:%d-%d" file first last))))

;;;###autoload
(defun limen-annotation-add (range text &optional session agent)
  "Root a thread saying TEXT on RANGE as the user, through `annotation.add'.
RANGE is FILE:LINE[-LINE].  SESSION names the session it goes to, else
the project's write target, and AGENT the herdr agent it talks to.
Interactively, RANGE is the region's lines or the current line, and a
prefix argument reads SESSION and AGENT."
  (interactive
   (list (limen-scholia--read-range)
         (read-string "Annotation: ")
         (and current-prefix-arg
              (completing-read "Session: " (limen-scholia--sessions) nil t))
         (and current-prefix-arg
              (let ((name (read-string "Agent (empty for none): ")))
                (and (not (string-empty-p name)) name)))))
  (limen-scholia--add-operation
   `((range . ,range) (text . ,text)
     ,@(and session `((session . ,session)))
     ,@(and agent `((agent . ,agent))))
   (limen-scholia--user-request)))

(defun limen-scholia--context-section (context)
  "Return the annotations section of `context.get' for CONTEXT, or nil."
  (when-let* ((limen-scholia-available-p)
              (visible (limen-scholia--visible-sessions))
              (root (limen-request-project-root context)))
    `((sessions . ,(vconcat
                    (mapcar (lambda (name)
                              (limen-scholia--session-record name root))
                            visible))))))

(defun limen-scholia--file-count (name file)
  "Return the number of annotations in session NAME for FILE."
  (if-let* ((record (scholia-db-record (scholia-session-file name) file)))
      (length (scholia-db-record-annotations record))
    0))

(defun limen-scholia-annotation-references (root)
  "Return the annotations of the visible sessions below ROOT.
Each is a cons of the reference naming it, project-relative FILE:LINE,
and the text it carries.  An annotation made in a buffer that visits no
file has no reference to give.  Nothing comes back without scholia,
without a visible session, or without a root."
  (when (and limen-scholia-available-p root)
    (let (references)
      (dolist (name (limen-scholia--visible-sessions))
        (dolist (record (limen-scholia--session-records-for
                         name (limen-scholia--confined-files name root)))
          (let ((file (scholia-db-record-file record)))
            (when (file-exists-p file)
              (dolist (annotation (scholia-db-record-annotations record))
                (push (cons (format "%s:%s" (file-relative-name file root)
                                    (scholia-db-annotation-line annotation))
                            (scholia-db-annotation-text annotation))
                      references))))))
      (nreverse references))))

(defun limen-scholia--context-field (_context _root)
  "Return the header line naming the sessions visible in the current buffer."
  (when-let* ((limen-scholia-available-p)
              (visible (limen-scholia--visible-sessions)))
    (let ((file (buffer-file-name (buffer-base-buffer))))
      (list
       (format "annotations: %s — %s"
               (mapconcat
                (lambda (name)
                  (let ((count (and file (limen-scholia--file-count name file))))
                    (if (and count (> count 0))
                        (format "%s (%d)" name count)
                      name)))
                visible ", ")
               limen-scholia--entrypoint)))))

(defconst limen-scholia-scopes
  '((point . "point") (region . "selection") (file . "buffer")
    (session . "session"))
  "Scopes a message can carry annotations from, with the names shown for them.")

(defun limen-scholia-composer-p (buffer)
  "Return non-nil when a message written from BUFFER can carry its annotations."
  (and limen-scholia-available-p
       (buffer-live-p buffer)
       (boundp 'scholia-mode)
       (buffer-local-value 'scholia-mode buffer)
       (require 'scholia-edit nil t)
       (require 'scholia-herdr nil t)))

(defun limen-scholia-composer-glyph ()
  "Return the glyph scholia's own field wears, bare, or nil for none."
  (when-let* ((glyph (scholia-edit-glyph scholia-edit-icon
                                         scholia-edit-icon-fallback)))
    (substring-no-properties glyph)))

(defun limen-scholia-composer-part (buffer scope)
  "Return the status text naming SCOPE of BUFFER's annotations.
The session BUFFER annotates into is named unless it is the default one."
  (with-current-buffer buffer
    (let ((session (scholia-session-name)))
      (concat (unless (equal session (scholia-session-default-name))
                (concat session " · "))
              (or (alist-get scope limen-scholia-scopes) "off")))))

(defun limen-scholia--lines (annotation)
  "Return the line, or the range of lines, the text ANNOTATION marks covers."
  (let* ((line (scholia-db-annotation-line annotation))
         (marked (or (scholia-db-annotation-annotated-text annotation) ""))
         (last (+ line (cl-count ?\n (string-remove-suffix "\n" marked)))))
    (if (= line last)
        (number-to-string line)
      (format "%d-%d" line last))))

(defun limen-scholia--thread-text (thread file root conversation)
  "Return THREAD as a message about its marked text carries it.
The text the thread's root marks in FILE is quoted as a selection would
be, FILE named relative to ROOT, and every note of the thread follows
as the message would.  Text marked in a buffer that visits no file is
named nowhere, and quoted as what was said where CONVERSATION holds."
  (let* ((head (caar thread))
         (line (scholia-db-annotation-line head))
         (place (and file
                     (concat (file-relative-name file root)
                             (if line (concat ":" (limen-scholia--lines head)) "")))))
    (string-join
     (delq nil
           (cons (herdr-message-quote
                  (or (and line (scholia-db-annotation-annotated-text head)) "")
                  place
                  (and (null file) conversation))
                 (mapcar (lambda (entry) (scholia-db-annotation-text (car entry)))
                         thread)))
     "\n\n")))

(defun limen-scholia--review-session ()
  "Return the current buffer's session when it sends through review.
It does when `scholia-review-send-function' is set and the session is
bound to an agent."
  (when-let* (((bound-and-true-p scholia-review-send-function))
              (session (scholia-session-name))
              ((scholia-db-session-review-agent (scholia-session-file session))))
    session))

(defun limen-scholia-composer-payload (buffer scope place &optional target)
  "Return BUFFER's annotations SCOPE takes as a message to TARGET carries them.
PLACE is the region the message was begun over, as a cons of its
positions, or point consed onto itself.  Each thread is quoted as a
selection of the text it marks, its notes below, files named relative to
BUFFER's project; a session's files outside that project are left out.
A session bound to an agent hands what SCOPE selects to
`scholia-review-send-function' instead, which types it to the thread's
agent on its own, and the message carries none of it.  Nil comes back
where SCOPE takes none."
  (with-current-buffer buffer
    (let* ((root (limen--project-root default-directory))
           (entries (seq-filter
                     (lambda (entry)
                       (or (null (car entry))
                           (and (file-name-absolute-p (car entry))
                                (limen-project-file-p (car entry) root))))
                     (save-excursion
                       (goto-char (car place))
                       (scholia-herdr-annotations scope (car place) (cdr place)))))
           (conversation (and target (herdr-message--conversation-p target))))
      (if-let* ((entries)
                (session (limen-scholia--review-session)))
          (ignore (funcall scholia-review-send-function session entries))
        (when entries
          (string-join
           (mapcan (pcase-lambda (`(,file . ,annotations))
                     (let ((threads (scholia-export--threads annotations)))
                       (mapcar (lambda (thread)
                                 (limen-scholia--thread-text
                                  thread file root conversation))
                               (append (car threads) (cdr threads)))))
                   entries)
           "\n\n"))))))

(limen-register-operation
 "annotation.sessions" #'limen-scholia--sessions-operation
 :command "annotations sessions"
 :description "List scholia annotation sessions with their project-confined file counts."
 :effect 'read :parameters nil
 :enabled-p (lambda (_context) limen-scholia-available-p))

(limen-register-operation
 "annotation.list" #'limen-scholia--list-operation
 :command "annotations list"
 :description "List scholia annotations from visible or named sessions, confined to the project."
 :effect 'read
 :parameters '((:name "session" :type string
                      :description "Session name; omit for the visible sessions.")
               (:name "path" :type string
                      :description "Project-relative or absolute file path.")
               (:name "limit" :type integer
                      :description "Maximum number of annotations to return.")
               (:name "open" :type boolean
                      :description "Only threads whose last turn is not an agent's.")
               (:name "mine" :type boolean
                      :description "Only threads bound or sent to the calling agent."))
 :enabled-p (lambda (_context) limen-scholia-available-p))

(limen-register-operation
 "annotation.show" #'limen-scholia--show-operation
 :command "annotations show"
 :description "Print the thread of a thread or turn id in reference form, that turn marked."
 :effect 'read
 :parameters '((:name "id" :type string :required t
                      :description "Thread or turn id.")
               (:name "since" :type string
                      :description "Print only the turns after this turn id."))
 :enabled-p (lambda (_context) limen-scholia-available-p))

(limen-register-operation
 "annotation.export" #'limen-scholia--export-operation
 :command "annotations export"
 :description "Render a scholia session's project-confined annotations in an export format."
 :effect 'read
 :parameters `((:name "session" :type string :required t
                      :description "Session name.")
               (:name "path" :type string
                      :description "Restrict the rendering to one file.")
               (:name "format" :type string :enum ,limen-scholia--formats
                      :description "Export format; defaults to rustc."))
 :enabled-p (lambda (_context) limen-scholia-available-p))

(limen-register-operation
 "annotation.reply" #'limen-scholia--reply-operation
 :command "annotations reply"
 :description "Answer a thread or turn id; an agent's turn is recorded as delivered to it."
 :effect 'write
 :parameters '((:name "id" :type string :required t
                      :description "Thread or turn id the turn answers.")
               (:name "text" :type string :required t
                      :description "Text of the turn."))
 :enabled-p (lambda (_context) limen-scholia-available-p))

(limen-register-operation
 "annotation.add" #'limen-scholia--add-operation
 :command "annotations add"
 :description "Root a thread on FILE:LINE[-LINE] of a project file."
 :effect 'write
 :parameters '((:name "range" :type string :required t
                      :description "FILE:LINE or FILE:LINE-LINE, the file below the project.")
               (:name "text" :type string :required t
                      :description "Text of the root.")
               (:name "session" :type string
                      :description "Session name; defaults to the one bound to the calling agent, else the project's.")
               (:name "agent" :type string
                      :description "Herdr agent the thread talks to, over the session's."))
 :enabled-p (lambda (_context) limen-scholia-available-p))

(setf (alist-get "annotations" limen-context-sections nil nil #'equal)
      #'limen-scholia--context-section)

(add-hook 'limen-herdr-context-fields-functions #'limen-scholia--context-field)

(provide 'limen-scholia)
;;; limen-scholia.el ends here
