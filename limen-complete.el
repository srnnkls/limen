;;; limen-complete.el --- Complete files, annotations and skills in a field -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Sören Nikolaus

;; Author: Sören Nikolaus <soeren@code17.io>
;; Version: 0.1.0
;; Keywords: tools, processes
;; URL: https://github.com/srnnkls/limen
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:

;; Offers three completion sources inside a Cera field, each behind the
;; character that opens it: `@' project files, `#' scholia annotations of
;; the visible sessions, and `/' the skills and slash commands of the
;; harness the message is going to.  A message written to Codex takes its
;; skills in Codex's own form, so the field rewrites the `/' into a `$' as
;; a skill lands; a command keeps its slash.
;;
;; Any file is also picked through the minibuffer and inserted by its
;; absolute name, into a field or, pasted, into an agent's terminal.
;; `limen-complete-read-file' also offers the files of one directory
;; newest first, so a picker over a folder of one's own is a short
;; command around it.

;;; Code:

(require 'cl-lib)
(require 'project)
(require 'seq)
(require 'subr-x)
(require 'limen)
(require 'limen-provider)

(declare-function limen-scholia-annotation-references "limen-scholia" (root))
(declare-function cera-complete-with-table "ext:cera" (bounds table))
(declare-function herdr-message--target-harness "ext:herdr-agent" (target))
(declare-function cera-input-bounds "ext:cera" ())
(declare-function ghostel-paste-string "ext:ghostel" (string))
(declare-function ghostel-send-string "ext:ghostel" (string))
(declare-function ghostel-send-key "ext:ghostel" (key-name &optional mods))
(declare-function ghostel-cursor-point "ext:ghostel" ())
(declare-function ghostel-force-redraw "ext:ghostel" ())
(defvar ghostel-inhibit-input-forwarding-functions)
(defvar ghostel-inhibit-redraw-functions)
(declare-function evil-normalize-keymaps "ext:evil-core" (&optional state))
(defvar herdr-message--pending)
(defvar cera-completion-function)
(defvar cera-mode)
(defvar herdr-agent-terminal-mode)

(defgroup limen-complete nil
  "Completion sources offered inside a Limen or Herdr field."
  :group 'limen
  :prefix "limen-complete-")

(defcustom limen-complete-file-seconds 5
  "Seconds a project's file list is reused before it is read again.
Listing a repository costs a subprocess, and a field is completed on
every keystroke."
  :type 'number
  :group 'limen-complete)

(defcustom limen-complete-sources
  '((?@ . limen-complete-files)
    (?# . limen-complete-annotations)
    (?/ . limen-complete-skills))
  "Completion sources keyed by the character that opens them.
Each function is called with the position of that character and the end
of the field, and returns a `completion-at-point' list, or nil to offer
nothing.  The character belongs to what is completed, so a field that
has just taken it already has a prefix to offer candidates for."
  :type '(alist :key-type character :value-type function)
  :group 'limen-complete)

(defvar limen-complete--files (make-hash-table :test #'equal)
  "Cached project file lists, keyed by root, with the time they were read.")

(defvar limen-complete--skills nil
  "Skills of each provider, keyed by provider name and project root.")

(defun limen-complete--root ()
  "Return the project root the field's sources are confined to."
  (ignore-errors (limen--project-root default-directory)))

(defun limen-complete--target ()
  "Return the agent the message being written goes to, or nil."
  (and (boundp 'herdr-message--pending) (car-safe herdr-message--pending)))

(defun limen-complete--provider ()
  "Return the provider of the agent the message goes to, or nil."
  (when-let* ((target (limen-complete--target))
              ((fboundp 'herdr-message--target-harness))
              (harness (herdr-message--target-harness target)))
    (limen-provider harness)))


;;;; Sources

(defun limen-complete--project-files (root)
  "Return the files below ROOT, reusing a recent listing."
  (let ((cached (gethash root limen-complete--files)))
    (if (and cached (< (float-time (time-since (car cached)))
                       limen-complete-file-seconds))
        (cdr cached)
      (let ((files (when-let* ((project (or (project-try-vc root)
                                            (project-current nil root))))
                     (mapcar (lambda (file) (file-relative-name file root))
                             (project-files project)))))
        (puthash root (cons (current-time) files) limen-complete--files)
        files))))

(defun limen-complete--opened (begin)
  "Return the character opening a source at BEGIN, as a string."
  (char-to-string (char-after begin)))

(defun limen-complete--written (begin end)
  "Return the text written behind the character at BEGIN, up to END."
  (buffer-substring-no-properties (min (1+ begin) end) end))

(defun limen-complete--carrying (begin candidates)
  "Return CANDIDATES behind the character opening a source at BEGIN.
The character stays inside what is completed, so a field that has just
taken it has a prefix to offer candidates for rather than none."
  (let ((opened (limen-complete--opened begin)))
    (mapcar (lambda (candidate) (concat opened candidate)) candidates)))

(defun limen-complete--path-table (directory)
  "Return a table completing a path as written from DIRECTORY.
One directory is read per step, so a path is as cheap to complete far
from DIRECTORY as next to it."
  (lambda (string predicate action)
    (let ((default-directory directory))
      (completion-file-name-table string predicate action))))

(defun limen-complete-files (begin end)
  "Complete a file between BEGIN and END.
Inside a project, a name completes against the project's files, listed
once and reused.  A path written from a directory -- `~', `/', `.' or
`..' -- completes against the file system from the root, so a file
outside the project is reached the way it is written; outside any
project every name does, from the directory the field belongs to."
  (let* ((root (or (limen-complete--root) default-directory))
         (files (and (not (string-match-p "\\`[~/.]"
                                          (limen-complete--written begin end)))
                     (limen-complete--project-files root))))
    (if files
        (list begin end (limen-complete--carrying begin files)
              :exclusive 'no :company-prefix-length t
              :annotation-function (lambda (_file) " file"))
      (list (1+ begin) end (limen-complete--path-table root)
            :exclusive 'no :company-prefix-length t
            :annotation-function (lambda (_file) " path")))))

(defun limen-complete-annotations (begin end)
  "Complete an annotation of a visible session between BEGIN and END."
  (when-let* (((or (fboundp 'limen-scholia-annotation-references)
                   (require 'limen-scholia nil t)))
              (root (limen-complete--root))
              (references (limen-scholia-annotation-references root)))
    (let ((opened (limen-complete--opened begin)))
      (list begin end (limen-complete--carrying begin (mapcar #'car references))
            :exclusive 'no :company-prefix-length t
            :annotation-function
            (lambda (candidate)
              (when-let* ((text (cdr (assoc (string-remove-prefix opened candidate)
                                            references))))
                (concat " " (car (split-string text "\n")))))))))

(defun limen-complete--skill-names (provider root)
  "Return PROVIDER's skills below ROOT, asking the harness once."
  (let ((key (cons (limen-provider-name provider) root)))
    (or (cdr (assoc key limen-complete--skills))
        (let ((skills (limen-provider-skills provider root)))
          (push (cons key skills) limen-complete--skills)
          skills))))

(defun limen-complete--command-names (provider root)
  "Return PROVIDER's slash commands below ROOT, reading them once."
  (let ((key (list (limen-provider-name provider) root 'commands)))
    (or (cdr (assoc key limen-complete--skills))
        (let ((commands (limen-provider-commands provider root)))
          (push (cons key commands) limen-complete--skills)
          commands))))

(defun limen-complete--skill-exit (provider position skills)
  "Return the function rewriting the character at POSITION for PROVIDER.
It rewrites only when the candidate is one of SKILLS.  Nothing is
returned for a harness that invokes a skill by the character the field
was opened with."
  (let ((reference (limen-provider-skill-call provider ""))
        (opened (char-to-string (char-after position))))
    (unless (equal reference opened)
      (lambda (candidate status)
        (when (and (memq status '(finished exact))
                   (assoc (string-remove-prefix opened candidate) skills))
          (save-excursion
            (goto-char position)
            (delete-char 1)
            (insert reference)))))))

(defun limen-complete-skills (begin end)
  "Complete a skill or slash command of the message's harness.
BEGIN and END bound the text to complete."
  (when-let* ((provider (limen-complete--provider)))
    (let* ((root (limen-complete--root))
           (skills (limen-complete--skill-names provider root))
           (commands (limen-complete--command-names provider root))
           (opened (limen-complete--opened begin)))
      (when (or skills commands)
        (append (list begin end (limen-complete--carrying
                                 begin (delete-dups (mapcar #'car (append skills commands))))
                      :exclusive 'no :company-prefix-length t
                      :annotation-function
                      (lambda (candidate)
                        (let* ((name (string-remove-prefix opened candidate))
                               (skill (assoc name skills))
                               (description (cdr (or skill (assoc name commands)))))
                          (if description
                              (concat " " (car (split-string description "\\. ")))
                            (format " %s %s" (limen-provider-name provider)
                                    (if skill "skill" "command"))))))
                (when-let* ((exit (limen-complete--skill-exit provider begin skills)))
                  (list :exit-function exit)))))))


;;;; Picking a file

(defun limen-complete--newest-files (directory match)
  "Return the files in DIRECTORY whose names match MATCH, newest first."
  (mapcar #'car
          (sort (seq-remove (lambda (file) (eq (file-attribute-type (cdr file)) t))
                            (directory-files-and-attributes directory nil match t))
                (lambda (a b)
                  (time-less-p (file-attribute-modification-time (cdr b))
                               (file-attribute-modification-time (cdr a)))))))

(defun limen-complete--file-table (files directory)
  "Return a table completing FILES in their order, named relative to DIRECTORY.
Each is shown with the time it was last modified."
  (lambda (string predicate action)
    (if (eq action 'metadata)
        `(metadata
          (category . file)
          (display-sort-function . identity)
          (cycle-sort-function . identity)
          (annotation-function
           . ,(lambda (file)
                (when-let* ((attributes (file-attributes
                                         (expand-file-name file directory))))
                  (format-time-string
                   " %F %R" (file-attribute-modification-time attributes))))))
      (complete-with-action action files string predicate))))

(defun limen-complete-read-file (prompt &optional directory match)
  "Read a file with PROMPT and return its absolute name.
Without DIRECTORY, any file is read, from the home directory on.  With
DIRECTORY, the files in it whose names match the regexp MATCH are
offered, newest first."
  (if (not directory)
      (expand-file-name (read-file-name prompt "~/" nil t))
    (let* ((default-directory (file-name-as-directory (expand-file-name directory)))
           (files (limen-complete--newest-files default-directory match)))
      (unless files
        (user-error "No files in %s" (abbreviate-file-name default-directory)))
      (expand-file-name
       (completing-read prompt (limen-complete--file-table files default-directory)
                        nil t)))))

(defun limen-complete--escape (name)
  "Return NAME with its whitespace and backslashes escaped by a backslash."
  (replace-regexp-in-string "[[:space:]\\]" "\\\\\\&" name))

(defun limen-complete-insert (text)
  "Insert TEXT where a message is being written.
In a field TEXT is set off by spaces, so a source opened before it stays
closed; in an agent's terminal it is pasted as it is, so a path to an
image arrives as the image."
  (if (and (derived-mode-p 'ghostel-mode)
           (not (bound-and-true-p cera-mode)))
      (ghostel-paste-string text)
    (unless (or (memq (char-before) '(nil ?\s ?\t ?\n))
                (and (bound-and-true-p cera-mode)
                     (eql (point) (car (cera-input-bounds)))))
      (insert " "))
    (insert text " ")))

(defun limen-complete-insert-file (file)
  "Insert the absolute name of FILE where a message is being written.
Interactively, FILE is read from anywhere; a project's own files are
what `@' completes."
  (interactive (list (limen-complete-read-file "Insert file: ")))
  (limen-complete-insert (limen-complete--escape (expand-file-name file))))

(defun limen-complete--reference-table (root written)
  "Return a table completing what `@' refers to from ROOT, as WRITTEN.
It is what `limen-complete-files' offers in a field: a project file, or
a path when WRITTEN starts from a directory."
  (let ((files (and (not (string-match-p "\\`[~/.]" written))
                    (limen-complete--project-files root))))
    (if files
        (lambda (string predicate action)
          (if (eq action 'metadata)
              '(metadata (category . project-file))
            (complete-with-action action files string predicate)))
      (limen-complete--path-table root))))

(defvar-local limen-complete--terminal-session nil
  "What was written behind the `@' completed in this terminal, while it is.
The reference leaves the terminal for the completion, so the harness
closes its own picker, and stays in the buffer alone: the completion
and the keys typed into it edit only the buffer.  The pick is typed
into the terminal, or what was written is typed back.")

(defvar-local limen-complete--terminal-held nil
  "Non-nil while the buffer keeps the completion instead of the terminal.")

(defun limen-complete--terminal-start (&optional position)
  "Return the position behind an `@' opening the word up to POSITION.
POSITION defaults to the terminal cursor."
  (when-let* (((derived-mode-p 'ghostel-mode))
              ((not (bound-and-true-p cera-mode)))
              (position (or position (ghostel-cursor-point))))
    (save-excursion
      (goto-char position)
      (skip-chars-backward "^ \t\n\u00a0" (line-beginning-position))
      (when (eq (char-after) ?@)
        (1+ (point))))))

(defun limen-complete--terminal-erase (count)
  "Erase COUNT characters before the terminal cursor."
  (dotimes (_ count)
    (ghostel-send-key "backspace")))

(defun limen-complete--terminal-type (text)
  "Type TEXT into the terminal."
  (ghostel-send-string (encode-coding-string text 'utf-8)))

(defun limen-complete--terminal-reference (root name)
  "Return the text typed behind an `@' for NAME, picked from ROOT.
A name written from a directory is made absolute.  A directory is left
open, so its files are completed next."
  (concat (limen-complete--escape (if (string-match-p "\\`[~/.]" name)
                                      (expand-file-name name root)
                                    name))
          (if (directory-name-p name) "" " ")))

(defun limen-complete--terminal-end (&optional text)
  "End this terminal's completion and type TEXT into the terminal."
  (setq limen-complete--terminal-session nil
        limen-complete--terminal-held nil)
  (kill-local-variable 'corfu-preview-current)
  (when text
    (limen-complete--terminal-type text))
  (ghostel-force-redraw))

(defun limen-complete--terminal-finish (buffer root name)
  "Type the reference to NAME, picked from ROOT, into BUFFER's terminal."
  (with-current-buffer buffer
    (limen-complete--terminal-end
     (concat "@" (limen-complete--terminal-reference root name)))))

(defun limen-complete--terminal-written ()
  "Return what is written behind the `@' at the terminal cursor, or nil."
  (when-let* ((start (limen-complete--terminal-start)))
    (buffer-substring-no-properties start (ghostel-cursor-point))))

(defun limen-complete--terminal-capf ()
  "Complete the `@' reference written up to point in a terminal."
  (when-let* ((start (limen-complete--terminal-start (point))))
    (let ((buffer (current-buffer))
          (root (or (limen-complete--root) default-directory)))
      (list start (point)
            (limen-complete--reference-table
             root (buffer-substring-no-properties start (point)))
            :exclusive 'no
            :exit-function
            (lambda (name _status)
              (limen-complete--terminal-finish buffer root name))))))

(defvar-local limen-complete--session-maps nil
  "The completion's keys, ahead of the terminal's own while it runs.
A terminal's input state forwards keys such as \\`C-n' to the program;
during a completion they belong to the completion.")

(defun limen-complete--terminal-session-p (&optional _buffer)
  "Return non-nil while this terminal's buffer holds a completion."
  limen-complete--terminal-session)

(defun limen-complete--terminal-held-p (buffer)
  "Return non-nil while BUFFER keeps a completion instead of the terminal."
  (buffer-local-value 'limen-complete--terminal-held buffer))

(defvar limen-complete--terminals nil
  "Terminals a completion ran in since the completions last settled.")

(defun limen-complete--completing-p ()
  "Return non-nil while a completion is open, in a buffer or the minibuffer."
  (or (active-minibuffer-window)
      (and completion-in-region-mode completion-in-region--data)))

(defun limen-complete--terminal-settle ()
  "Settle the terminals once their completions have ended.
What was written is typed back where nothing was picked.  Evil's keys
are worked out again in the terminal, as the completion's keys may
have been taken into them while it ran and its end left them there."
  (unless (limen-complete--completing-p)
    (remove-hook 'post-command-hook #'limen-complete--terminal-settle)
    (when completion-in-region-mode
      (completion-in-region-mode -1))
    (dolist (buffer (seq-filter #'buffer-live-p limen-complete--terminals))
      (with-current-buffer buffer
        (with-demoted-errors "Settling a terminal: %S"
          (when-let* ((written limen-complete--terminal-session))
            (limen-complete--terminal-end (concat "@" written)))
          (when (fboundp 'evil-normalize-keymaps)
            (evil-normalize-keymaps)))))
    (setq limen-complete--terminals nil)))

(defcustom limen-complete-terminal-wait 0.5
  "Seconds to wait for a terminal to show an erased reference."
  :type 'number
  :group 'limen-complete)

(defun limen-complete--terminal-await-erasure ()
  "Redraw until the terminal no longer shows an `@' reference at its cursor.
Return non-nil once it does."
  (let ((deadline (+ (float-time) limen-complete-terminal-wait)))
    (while (and (limen-complete--terminal-start) (< (float-time) deadline))
      (accept-process-output nil 0.02)
      (ghostel-force-redraw))
    (not (limen-complete--terminal-start))))

(declare-function corfu--in-region "ext:corfu" (&rest args))
(defvar corfu-preview-current)

(defun limen-complete-terminal-at-point ()
  "Complete the `@' reference at the terminal cursor in the buffer.
Corfu shows the completion where it is installed, even in a terminal
its mode leaves alone; the pick is typed into the terminal."
  (interactive)
  (when limen-complete--terminal-session
    (limen-complete--terminal-end))
  (let ((written (limen-complete--terminal-written)))
    (setq limen-complete--terminal-session written)
    (cl-pushnew (current-buffer) limen-complete--terminals)
    (add-hook 'post-command-hook #'limen-complete--terminal-settle)
    (limen-complete--terminal-erase (1+ (length written)))
    (goto-char (ghostel-cursor-point))
    (when (limen-complete--terminal-await-erasure)
      (goto-char (ghostel-cursor-point))
      (let ((inhibit-read-only t))
        (insert "@" written)))
    (setq limen-complete--terminal-held t))
  (let* ((corfu (require 'corfu nil t))
         (completion-at-point-functions '(limen-complete--terminal-capf))
         (completion-in-region-function
          (if corfu #'corfu--in-region completion-in-region-function)))
    (when corfu
      (setq-local corfu-preview-current nil))
    (completion-at-point))
  (setq limen-complete--session-maps
        `((limen-complete--terminal-session
           . ,(or (cdr (assq 'completion-in-region-mode minor-mode-overriding-map-alist))
                  completion-in-region-mode-map)))))

(defun limen-complete-terminal-read ()
  "Complete the `@' reference at the terminal cursor in the minibuffer.
The reference leaves the terminal while the minibuffer is open, so the
harness closes its own picker; quitting writes it back."
  (interactive)
  (let* ((written (limen-complete--terminal-written))
         (root (or (limen-complete--root) default-directory))
         (default-directory root))
    (limen-complete--terminal-erase (1+ (length written)))
    (let ((name (condition-case nil
                    (completing-read "@ " (limen-complete--reference-table root written)
                                     nil nil written)
                  (quit (limen-complete--terminal-type (concat "@" written))
                        (signal 'quit nil)))))
      (limen-complete--terminal-type
       (concat "@" (limen-complete--terminal-reference root name))))))

(defun limen-complete--in-session (command)
  "Return COMMAND while this terminal's buffer holds a completion, else nil."
  (and limen-complete--terminal-session command))

(defun limen-complete--after-at (command)
  "Return COMMAND where the terminal cursor ends an `@' reference, else nil."
  (and (limen-complete--terminal-start) command))

(defvar-keymap limen-complete-insert-mode-map
  :doc "Keys inserting into a field or an agent's terminal."
  "C-c C-f" #'limen-complete-insert-file
  "C-SPC" `(menu-item "" limen-complete-terminal-at-point
                      :filter limen-complete--after-at)
  "C-;" `(menu-item "" limen-complete-terminal-read
                    :filter limen-complete--after-at)
  "<remap> <ghostel--self-insert>" `(menu-item "" self-insert-command
                                               :filter limen-complete--in-session)
  "DEL" `(menu-item "" delete-backward-char :filter limen-complete--in-session)
  "<backspace>" `(menu-item "" delete-backward-char
                            :filter limen-complete--in-session))

(define-minor-mode limen-complete-insert-mode
  "Insert picked files into a field or an agent's terminal.
On wherever a field is open and in every Herdr agent terminal while
`limen-complete-mode' is.  Behind an `@' typed into the terminal,
\\[limen-complete-terminal-at-point] completes it in the buffer and \\[limen-complete-terminal-read] in the
minibuffer, offering what `@' offers in a field.  A command of one's
own reading another directory joins it by a key in
`limen-complete-insert-mode-map'.

\\{limen-complete-insert-mode-map}"
  :group 'limen-complete
  :keymap limen-complete-insert-mode-map)

(defun limen-complete--insert-here ()
  "Turn `limen-complete-insert-mode' on where a message is written here."
  (limen-complete-insert-mode
   (if (or (bound-and-true-p cera-mode)
           (bound-and-true-p herdr-agent-terminal-mode))
       1 -1)))


;;;; Routing

(defun limen-complete--opens-source-p (position field)
  "Return non-nil when the character at POSITION opens a source in FIELD.
A source opens the field itself or follows whitespace, so an address in
a path or a word carrying the character is left alone."
  (or (= position field)
      (memq (char-before position) '(?\s ?\t ?\n))))

(defun limen-complete--trigger (field end)
  "Return the source character opening the text written up to END in FIELD.
The answer is a cons of the character and the position it sits at.  The
text written behind it is one run without whitespace: a source stops
offering once the word it opened is finished."
  (save-excursion
    (goto-char end)
    (skip-chars-backward "^ \t\n" field)
    (let ((position (point)))
      (when (and (< position end)
                 (assq (char-after position) limen-complete-sources)
                 (limen-complete--opens-source-p position field))
        (cons (char-after position) position)))))

(defun limen-complete-in-field (bounds table)
  "Complete in the Cera field spanning BOUNDS, behind a source's character.
Each source answers for the text behind its own character, up to the
end of the word it sits in.  Text that opens none completes on TABLE,
which is what the field was given -- for a Herdr message, the messages
sent before it."
  (or (when-let* ((trigger (limen-complete--trigger (car bounds) (point)))
                  (source (alist-get (car trigger) limen-complete-sources)))
        (funcall source (cdr trigger)
                 (save-excursion
                   (skip-chars-forward "^ \t\n" (cdr bounds))
                   (point))))
      (cera-complete-with-table bounds table)))

(defun limen-complete-forget ()
  "Forget the cached project files and skills, asking for them again on demand."
  (interactive)
  (clrhash limen-complete--files)
  (setq limen-complete--skills nil))

(defun limen-complete-warm ()
  "Ask every harness for its skills now, so completing one does not wait.
A harness that answers through its own command takes about a second to
answer, which is a second the field would otherwise spend on the first
skill written in it."
  (interactive)
  (let ((root (limen-complete--root)))
    (dolist (provider (limen-providers))
      (when (limen-provider-skill-source provider)
        (limen-complete--skill-names provider root)))))

(defvar limen-complete--previous nil
  "Completion function the field had before the mode took it.")

(defvar limen-complete--warm-timer nil
  "Timer asking the harnesses for their skills once the editor falls idle.")

(defun limen-complete--insert-everywhere (on)
  "Turn `limen-complete-insert-mode' ON where it belongs, or off everywhere."
  (dolist (buffer (buffer-list))
    (with-current-buffer buffer
      (if on
          (limen-complete--insert-here)
        (limen-complete-insert-mode -1)))))

;;;###autoload
(define-minor-mode limen-complete-mode
  "Offer Limen's sources inside a Cera field.
`@' completes a project file, `#' an annotation of the visible scholia
sessions, and `/' a skill of the harness the message is going to, in
that harness's own form.  Skills are asked for once the editor falls
idle, so the first one written in a field does not wait for the harness
to answer.  In a field and in a Herdr agent terminal,
`limen-complete-insert-mode' inserts a picked file."
  :global t
  :group 'limen-complete
  (require 'cera nil t)
  (cond
   (limen-complete-mode
    (limen-complete-forget)
    (setq limen-complete--warm-timer
          (run-with-idle-timer 1 nil #'limen-complete-warm)
          limen-complete--previous
          (and (boundp 'cera-completion-function)
               (default-value 'cera-completion-function)))
    (set-default 'cera-completion-function #'limen-complete-in-field)
    (add-hook 'cera-mode-hook #'limen-complete--insert-here)
    (add-hook 'herdr-agent-terminal-mode-hook #'limen-complete--insert-here)
    (add-hook 'ghostel-inhibit-input-forwarding-functions
              #'limen-complete--terminal-session-p)
    (add-hook 'ghostel-inhibit-redraw-functions #'limen-complete--terminal-held-p)
    (setq emulation-mode-map-alists
          (cons 'limen-complete--session-maps
                (delq 'limen-complete--session-maps emulation-mode-map-alists))))
   (t
    (remove-hook 'cera-mode-hook #'limen-complete--insert-here)
    (remove-hook 'herdr-agent-terminal-mode-hook #'limen-complete--insert-here)
    (remove-hook 'ghostel-inhibit-input-forwarding-functions
                 #'limen-complete--terminal-session-p)
    (remove-hook 'ghostel-inhibit-redraw-functions #'limen-complete--terminal-held-p)
    (setq emulation-mode-map-alists
          (delq 'limen-complete--session-maps emulation-mode-map-alists))
    (when limen-complete--warm-timer
      (cancel-timer limen-complete--warm-timer)
      (setq limen-complete--warm-timer nil))
    (set-default 'cera-completion-function
                 (or limen-complete--previous #'cera-complete-with-table))))
  (limen-complete--insert-everywhere limen-complete-mode))

(provide 'limen-complete)
;;; limen-complete.el ends here
