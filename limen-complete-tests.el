;;; limen-complete-tests.el --- Field completion tests -*- lexical-binding: t; -*-

(require 'cl-lib)
(require 'ert)
(require 'limen-complete)
(declare-function corfu--in-region "ext:corfu" (&rest args))

(defvar herdr-message--pending)
(defvar ghostel-inhibit-input-forwarding-functions)
(defvar ghostel-inhibit-redraw-functions)

(defmacro limen-complete-tests--in-field (text &rest body)
  "Run BODY in a buffer holding TEXT as the whole of a field."
  (declare (indent 1) (debug t))
  `(with-temp-buffer
     (insert ,text)
     (let ((bounds (cons (point-min) (point-max))))
       (ignore bounds)
       ,@body)))

(defun limen-complete-tests--capf (&optional bounds)
  "Return what the field offers at point, with BOUNDS or the whole buffer.
Text that opens no source answers `fallback', standing in for the
field's own table."
  (cl-letf (((symbol-function 'cera-complete-with-table)
             (lambda (_bounds _table) 'fallback)))
    (limen-complete-in-field (or bounds (cons (point-min) (point-max))) nil)))

(ert-deftest limen-complete-routes-on-the-character-opening-the-word ()
  (let ((limen-complete-sources '((?@ . (lambda (begin end) (list 'files begin end)))
                                  (?# . (lambda (begin end) (list 'notes begin end))))))
    (limen-complete-tests--in-field "@lim"
      (should (equal (limen-complete-tests--capf) '(files 1 5))))
    (limen-complete-tests--in-field "look at @lim"
      (should (equal (limen-complete-tests--capf) '(files 9 13))))
    (limen-complete-tests--in-field "see #anno"
      (should (equal (limen-complete-tests--capf) '(notes 5 10))))
    (limen-complete-tests--in-field "@"
      (should (equal (limen-complete-tests--capf) '(files 1 2))))
    (cl-letf (((symbol-function 'cera-complete-with-table)
               (lambda (_bounds table) (list 'history table))))
      (dolist (text '("mail@example" "@done " "plain"))
        (limen-complete-tests--in-field text
          (should (equal (limen-complete-in-field (cons (point-min) (point-max))
                                                  '("earlier"))
                         '(history ("earlier")))))))))

(ert-deftest limen-complete-offers-project-files-relative-to-the-root ()
  (let ((root "/tmp/project/"))
    (clrhash limen-complete--files)
    (cl-letf (((symbol-function 'limen--project-root) (lambda (_directory) root))
              ((symbol-function 'project-current) (lambda (&rest _) 'project))
              ((symbol-function 'project-files)
               (lambda (_project) '("/tmp/project/limen.el" "/tmp/project/bin/limen"))))
      (limen-complete-tests--in-field "@li"
        (let ((capf (limen-complete-tests--capf)))
          (should (equal (seq-take capf 3) '(1 4 ("@limen.el" "@bin/limen"))))
          (should (equal (funcall (plist-get (nthcdr 3 capf) :annotation-function)
                                  "@limen.el")
                         " file")))))
    (cl-letf (((symbol-function 'limen--project-root) (lambda (_directory) root))
              ((symbol-function 'project-files)
               (lambda (_project) (ert-fail "A recent listing is reused"))))
      (limen-complete-tests--in-field "@li"
        (should (limen-complete-tests--capf))))))

(defmacro limen-complete-tests--with-tree (&rest body)
  "Run BODY with `root' bound to a fresh directory holding a small tree.
The tree is a file `here.txt' and a directory `sub' holding `deep.txt',
inside a parent directory holding `above.txt' beside it."
  (declare (indent 0) (debug t))
  `(let* ((parent (make-temp-file "limen-complete-" t))
          (root (file-name-as-directory (expand-file-name "tree" parent))))
     (unwind-protect
         (progn
           (make-directory (expand-file-name "sub" root) t)
           (dolist (file '("../above.txt" "here.txt" "sub/deep.txt"))
             (with-temp-file (expand-file-name file root) (insert "x")))
           ,@body)
       (delete-directory parent t))))

(defun limen-complete-tests--all (capf)
  "Return every candidate CAPF offers for the text between its bounds."
  (sort (all-completions (buffer-substring (nth 0 capf) (nth 1 capf))
                         (nth 2 capf))
        #'string<))

(ert-deftest limen-complete-completes-a-written-path-against-the-file-system ()
  "A path from a directory is read from the file system, from the root.
Reading the project is not needed for it, and `..' climbs out of the
root the way it would in a shell."
  (clrhash limen-complete--files)
  (limen-complete-tests--with-tree
    (cl-letf (((symbol-function 'limen--project-root) (lambda (_directory) root))
              ((symbol-function 'project-files)
               (lambda (_project) (ert-fail "A written path leaves the project"))))
      (dolist (text '("@../other/file" "@./here" "@/etc/hosts" "@~/notes"))
        (limen-complete-tests--in-field text
          (let ((capf (limen-complete-tests--capf)))
            (should (equal (seq-take capf 2) (list 2 (point-max))))
            (should (functionp (nth 2 capf)))
            (should (equal (funcall (plist-get (nthcdr 3 capf) :annotation-function)
                                    "file")
                           " path")))))
      (limen-complete-tests--in-field "@./"
        (should (equal (limen-complete-tests--all (limen-complete-tests--capf))
                       '("../" "./" "here.txt" "sub/"))))
      (limen-complete-tests--in-field "@../"
        (should (member "above.txt"
                        (limen-complete-tests--all (limen-complete-tests--capf)))))
      (limen-complete-tests--in-field "@../.."
        (should (equal (limen-complete-tests--all (limen-complete-tests--capf))
                       '("../")))))))

(ert-deftest limen-complete-offers-the-file-system-outside-a-project ()
  "Without a project a name completes from the field's directory, stepwise."
  (clrhash limen-complete--files)
  (limen-complete-tests--with-tree
    (cl-letf (((symbol-function 'limen--project-root) (lambda (_directory) root))
              ((symbol-function 'project-current) (lambda (&rest _) nil)))
      (limen-complete-tests--in-field "@h"
        (let ((capf (limen-complete-tests--capf)))
          (should (equal (seq-take capf 2) (list 2 (point-max))))
          (should (equal (limen-complete-tests--all capf) '("here.txt")))
          (should (equal (funcall (plist-get (nthcdr 3 capf) :annotation-function)
                                  "here.txt")
                         " path"))))
      (limen-complete-tests--in-field "@sub/"
        (should (equal (limen-complete-tests--all (limen-complete-tests--capf))
                       '("../" "./" "deep.txt")))))))

(ert-deftest limen-complete-offers-annotations-of-the-visible-sessions ()
  (clrhash limen-complete--files)
  (cl-letf (((symbol-function 'limen--project-root) (lambda (_directory) "/tmp/p/"))
            ((symbol-function 'limen-scholia-annotation-references)
             (lambda (_root) '(("limen.el:12" . "needs a test\nsecond line")))))
    (limen-complete-tests--in-field "#lim"
      (let ((capf (limen-complete-tests--capf)))
        (should (equal (seq-take capf 3) '(1 5 ("#limen.el:12"))))
        (should (equal (funcall (plist-get (nthcdr 3 capf) :annotation-function)
                                "#limen.el:12")
                       " needs a test")))))
  (cl-letf (((symbol-function 'limen--project-root) (lambda (_directory) "/tmp/p/"))
            ((symbol-function 'limen-scholia-annotation-references)
             (lambda (_root) nil)))
    (limen-complete-tests--in-field "#lim"
      (should (eq (limen-complete-tests--capf) 'fallback)))))

(ert-deftest limen-complete-offers-slash-commands-beside-skills ()
  (let ((herdr-message--pending '(("/servers/a.sock" . "shared") . "ctx"))
        (limen-complete--skills nil))
    (cl-letf (((symbol-function 'limen--project-root) (lambda (_directory) "/tmp/p/"))
              ((symbol-function 'herdr-message--target-harness) (lambda (_target) "codex"))
              ((symbol-function 'limen-provider-skills)
               (lambda (_provider _root) '(("review-code" . "Review code"))))
              ((symbol-function 'limen-provider-commands)
               (lambda (_provider _root) '(("review" . "Review the changes") ("model" . nil)))))
      (limen-complete-tests--in-field "/re"
        (let* ((capf (limen-complete-tests--capf))
               (exit (plist-get (nthcdr 3 capf) :exit-function)))
          (should (equal (nth 2 capf) '("/review-code" "/review" "/model")))
          (should (equal (funcall (plist-get (nthcdr 3 capf) :annotation-function) "/model")
                         " codex command"))
          (goto-char (point-max))
          (insert "view")
          (funcall exit "/review" 'finished)
          (should (equal (buffer-string) "/review")))))))

(ert-deftest limen-provider-commands-read-builtins-and-command-files ()
  (let* ((home (make-temp-file "limen-commands" t))
         (process-environment (cons (concat "CLAUDE_CONFIG_DIR=" home) process-environment)))
    (unwind-protect
        (progn
          (make-directory (expand-file-name "commands" home))
          (with-temp-file (expand-file-name "commands/emacs.md" home)
            (insert "---\ndescription: Open files in Emacs\n---\nbody\n"))
          (let ((commands (limen-provider-commands (limen-provider 'claude) nil)))
            (should (equal (assoc "emacs" commands) '("emacs" . "Open files in Emacs")))
            (should (assoc "compact" commands))))
      (delete-directory home t))))

(ert-deftest limen-complete-offers-the-skills-of-the-harness-written-to ()
  (let ((herdr-message--pending '(("/servers/a.sock" . "shared") . "ctx"))
        (limen-complete--skills nil))
    (cl-letf (((symbol-function 'limen--project-root) (lambda (_directory) "/tmp/p/"))
              ((symbol-function 'herdr-message--target-harness) (lambda (_target) "claude"))
              ((symbol-function 'limen-provider-commands) #'ignore)
              ((symbol-function 'limen-provider-skills)
               (lambda (_provider _root)
                 '(("git" . "Modern git workflows. Use when branching.")
                   ("review" . nil)))))
      (limen-complete-tests--in-field "/re"
        (let ((capf (limen-complete-tests--capf)))
          (should (equal (seq-take capf 3) '(1 4 ("/git" "/review"))))
          (should-not (plist-get (nthcdr 3 capf) :exit-function))
          (should (equal (funcall (plist-get (nthcdr 3 capf) :annotation-function) "/git")
                         " Modern git workflows"))
          (should (equal (funcall (plist-get (nthcdr 3 capf) :annotation-function) "/review")
                         " claude skill")))))
    (setq limen-complete--skills nil)
    (cl-letf (((symbol-function 'limen--project-root) (lambda (_directory) "/tmp/p/"))
              ((symbol-function 'herdr-message--target-harness) (lambda (_target) "codex"))
              ((symbol-function 'limen-provider-commands) #'ignore)
              ((symbol-function 'limen-provider-skills)
               (lambda (_provider _root) '(("bash" . "Bash patterns")))))
      (limen-complete-tests--in-field "/ba"
        (let ((exit (plist-get (nthcdr 3 (limen-complete-tests--capf)) :exit-function)))
          (should exit)
          (goto-char (point-max))
          (insert "sh")
          (funcall exit "/bash" 'finished)
          (should (equal (buffer-string) "$bash")))))))

(ert-deftest limen-complete-offers-no-skills-without-an-agent-to-send-to ()
  (let ((herdr-message--pending nil))
    (cl-letf (((symbol-function 'limen--project-root) (lambda (_directory) "/tmp/p/")))
      (limen-complete-tests--in-field "/re"
        (should (eq (limen-complete-tests--capf) 'fallback))))))

(ert-deftest limen-complete-reads-skills-as-directories-holding-a-skill-file ()
  (let ((home (make-temp-file "limen-skills" t)))
    (unwind-protect
        (let ((root (expand-file-name "project" home))
              (configuration (expand-file-name ".claude" home)))
          (make-directory (expand-file-name ".claude/skills/git" home) t)
          (with-temp-file (expand-file-name ".claude/skills/git/SKILL.md" home)
            (insert "---\nname: git\ndescription: Personal git\n---\n"))
          (make-directory (expand-file-name ".claude/skills/review" home) t)
          (with-temp-file (expand-file-name ".claude/skills/review/SKILL.md" home)
            (insert "# review\n"))
          (make-directory (expand-file-name ".claude/skills/draft" home) t)
          (make-directory (expand-file-name ".claude/skills/git" root) t)
          (with-temp-file (expand-file-name ".claude/skills/git/SKILL.md" root)
            (insert "---\ndescription: The project's own\n---\n"))
          (make-directory (expand-file-name ".claude/skills/deploy" root) t)
          (with-temp-file (expand-file-name ".claude/skills/deploy/SKILL.md" root)
            (insert "---\ndescription: \"Ship it\"\n---\n"))
          (let ((provider (limen-provider--make
                           :name 'claude
                           :skill-source
                           (lambda (project)
                             (limen-provider--directory-skills configuration project))
                           :skill-reference (lambda (skill) (concat "/" skill)))))
            (should (equal (limen-provider-skills provider root)
                           '(("deploy" . "Ship it")
                             ("git" . "The project's own")
                             ("review" . nil))))
            (should (equal (limen-provider-skills provider nil)
                           '(("git" . "Personal git") ("review" . nil))))
            (should (equal (limen-provider-skill-call provider "git") "/git"))))
      (delete-directory home t))))

(ert-deftest limen-complete-reads-the-skills-codex-lists-for-itself ()
  (let ((dump (json-serialize
               (vector
                `((type . "message") (role . "developer")
                  (content . [((type . "input_text")
                               (text . ,(string-join
                                         '("<skills_instructions>"
                                           "### Skill roots"
                                           "- `r0` = `/home/.codex/skills`"
                                           "### Available skills"
                                           "- bash: Ultra-concise bash patterns. (file: r0/bash/SKILL.md)"
                                           "- git: Modern git workflows (file: r0/git/SKILL.md)"
                                           "</skills_instructions>")
                                         "\n")))]))))))
    (cl-letf (((symbol-function 'call-process)
               (lambda (program _infile _buffer _display &rest arguments)
                 (should (equal program "codex"))
                 (should (equal arguments '("debug" "prompt-input")))
                 (insert dump)
                 0)))
      (should (equal (limen-provider--codex-skills nil)
                     '(("bash" . "Ultra-concise bash patterns.")
                       ("git" . "Modern git workflows")))))
    (cl-letf (((symbol-function 'call-process) (lambda (&rest _) 1)))
      (should-not (limen-provider--codex-skills nil)))))

(ert-deftest limen-complete-mode-takes-and-gives-back-the-field-completion ()
  (cl-progv '(cera-completion-function) '(original)
    (cl-letf (((symbol-function 'limen-complete-warm) #'ignore))
      (limen-complete-mode 1))
    (should (eq (symbol-value 'cera-completion-function) #'limen-complete-in-field))
    (limen-complete-mode -1)
    (should (eq (symbol-value 'cera-completion-function) 'original))))

(ert-deftest limen-complete-reference-table-offers-project-files-then-paths ()
  (let ((root "/tmp/project/"))
    (clrhash limen-complete--files)
    (cl-letf (((symbol-function 'project-current) (lambda (&rest _) 'project))
              ((symbol-function 'project-files)
               (lambda (_project) '("/tmp/project/limen.el" "/tmp/project/a b.el"))))
      (let ((table (limen-complete--reference-table root "li")))
        (should (equal (all-completions "li" table) '("limen.el")))
        (should (equal (completion-metadata-get (completion-metadata "" table nil)
                                                'category)
                       'project-file)))
      (should (member "tmp/" (all-completions
                              "/" (limen-complete--reference-table root "/")))))))

(ert-deftest limen-complete-reference-table-keeps-paths-for-a-whole-match ()
  (let ((root (file-name-as-directory (make-temp-file "limen-ref" t))))
    (unwind-protect
        (progn
          (write-region "" nil (expand-file-name ".hidden" root))
          (clrhash limen-complete--files)
          (cl-letf (((symbol-function 'project-try-vc) #'ignore)
                    ((symbol-function 'project-current) (lambda (&rest _) 'project))
                    ((symbol-function 'project-files)
                     (lambda (_project) (list (expand-file-name "limen.el" root)))))
            (should (member ".hidden"
                            (all-completions
                             "" (limen-complete--reference-table root ".hi"))))))
      (delete-directory root t))))

(defmacro limen-complete-tests--in-terminal (text &rest body)
  "Run BODY in a stand-in agent terminal showing TEXT, its cursor at the end.
Keys and text the terminal receives are collected in `sent', newest first."
  (declare (indent 1) (debug t))
  `(with-temp-buffer
     (insert ,text)
     (let ((sent nil)
           (cursor (point-max)))
       (ignore cursor)
       (cl-letf (((symbol-function 'derived-mode-p)
                  (lambda (&rest modes) (memq 'ghostel-mode modes)))
                 ((symbol-function 'ghostel-cursor-point) (lambda () cursor))
                 ((symbol-function 'ghostel-send-key)
                  (lambda (key &rest _) (push (list 'key key) sent)))
                 ((symbol-function 'ghostel-send-string)
                  (lambda (text) (push (list 'type text) sent)))
                 ((symbol-function 'ghostel-force-redraw)
                  (lambda () (push 'redraw sent)))
                 ((symbol-function 'limen--project-root) (lambda (_) "/tmp/project/"))
                 ((symbol-function 'limen-complete--terminal-await-erasure) #'ignore))
         ,@body))))

(ert-deftest limen-complete-finds-the-at-behind-the-terminal-cursor ()
  (limen-complete-tests--in-terminal "│ > look at @li"
    (should (equal (limen-complete--terminal-start) 14)))
  (limen-complete-tests--in-terminal "│ > @"
    (should (equal (limen-complete--terminal-start) 6)))
  (limen-complete-tests--in-terminal "❯\u00a0@lim"
    (should (equal (limen-complete--terminal-start) 4)))
  (dolist (text '("│ > look at li" "│ > mail@example" "│ > @done "))
    (limen-complete-tests--in-terminal text
      (should-not (limen-complete--terminal-start)))))

(ert-deftest limen-complete-types-the-pick-as-the-reference ()
  (dolist (case '(("limen.el" . "@limen.el ")
                  ("a b.el" . "@a\\ b.el ")
                  ("/var/Shot 1.png" . "@/var/Shot\\ 1.png ")
                  ("~/notes/" . nil)))
    (limen-complete-tests--in-terminal "│ > @li"
      (setq limen-complete--terminal-session "li")
      (funcall (plist-get (nthcdr 3 (limen-complete--terminal-capf)) :exit-function)
               (car case) 'finished)
      (should (equal (reverse sent)
                     `((type ,(or (cdr case)
                                  (concat "@" (expand-file-name "~/notes/"))))
                       redraw)))
      (should-not limen-complete--terminal-session))))

(ert-deftest limen-complete-reads-the-terminal-reference-in-the-minibuffer ()
  (limen-complete-tests--in-terminal "│ > @li"
    (cl-letf (((symbol-function 'completing-read)
               (lambda (prompt _table _predicate _require initial)
                 (should (equal (list prompt initial) '("@ " "li")))
                 "limen.el")))
      (limen-complete-terminal-read))
    (should (equal (reverse sent)
                   '((key "backspace") (key "backspace") (key "backspace")
                     (type "@limen.el "))))
    (setq sent nil)
    (cl-letf (((symbol-function 'completing-read)
               (lambda (&rest _) (signal 'quit nil))))
      (should (eq (condition-case nil (limen-complete-terminal-read) (quit 'quit))
                  'quit)))
    (should (equal (reverse sent)
                   '((key "backspace") (key "backspace") (key "backspace")
                     (type "@li"))))))

(ert-deftest limen-complete-terminal-completion-runs-through-corfu ()
  (limen-complete-tests--in-terminal "│ > @li"
    (let (used)
      (cl-letf (((symbol-function 'require)
                 (lambda (feature &rest _) (eq feature 'corfu)))
                ((symbol-function 'completion-at-point)
                 (lambda () (setq used completion-in-region-function))))
        (limen-complete-terminal-at-point))
      (should (eq used #'corfu--in-region))
      (setq limen-complete--terminal-session nil))))

(ert-deftest limen-complete-settling-works-out-evil-s-keys-again-in-the-terminal ()
  (let (normalized)
    (limen-complete-tests--in-terminal "│ > @li"
      (cl-letf (((symbol-function 'evil-normalize-keymaps)
                 (lambda (&rest _) (push (current-buffer) normalized)))
                ((symbol-function 'completion-at-point) #'ignore))
        (let ((terminal (current-buffer)))
          (limen-complete-terminal-at-point)
          (setq limen-complete--terminal-session nil)
          (with-temp-buffer (limen-complete--terminal-settle))
          (should (equal normalized (list terminal))))))))

(ert-deftest limen-complete-terminal-completion-keys-come-before-the-terminal-s ()
  (limen-complete-tests--in-terminal "│ > @li"
    (let ((emulation-mode-map-alists '(limen-complete--session-maps))
          (completion-map (define-keymap "C-n" #'next-line-or-history-element))
          (terminal-map (define-keymap "C-n" #'ignore)))
      (use-local-map terminal-map)
      (cl-letf (((symbol-function 'completion-at-point)
                 (lambda ()
                   (setq-local minor-mode-overriding-map-alist
                               `((completion-in-region-mode . ,completion-map))))))
        (limen-complete-terminal-at-point))
      (should (eq (key-binding (kbd "C-n")) #'next-line-or-history-element))
      (setq limen-complete--terminal-session nil)
      (should (eq (key-binding (kbd "C-n")) #'ignore)))))

(ert-deftest limen-complete-keeps-the-reference-in-the-buffer-alone ()
  (limen-complete-tests--in-terminal "│ > @li"
    (cl-letf (((symbol-function 'limen-complete--terminal-await-erasure)
               (lambda ()
                 (delete-region (- (point-max) 3) (point-max))
                 (setq cursor (point-max))
                 t))
              ((symbol-function 'completion-at-point)
               (lambda ()
                 (should (equal (buffer-string) "│ > @li"))
                 (should (= (point) (point-max)))
                 (should (equal (seq-take (limen-complete--terminal-capf) 2)
                                (list (- (point) 2) (point)))))))
      (limen-complete-terminal-at-point))
    (should limen-complete--terminal-held)
    (should (limen-complete--terminal-held-p (current-buffer)))
    (limen-complete--terminal-end)
    (should-not limen-complete--terminal-held)))

(ert-deftest limen-complete-terminal-keys-act-only-behind-an-at ()
  (limen-complete-tests--in-terminal "│ > @li"
    (setq-local herdr-agent-terminal-mode t)
    (limen-complete-insert-mode 1)
    (should (eq (key-binding (kbd "C-SPC")) #'limen-complete-terminal-at-point))
    (should (eq (key-binding (kbd "C-;")) #'limen-complete-terminal-read))
    (should-not (minor-mode-key-binding (kbd "DEL")))
    (setq limen-complete--terminal-session t)
    (should (eq (key-binding (kbd "DEL")) #'delete-backward-char))
    (should (eq (command-remapping 'ghostel--self-insert) #'self-insert-command))
    (setq limen-complete--terminal-session nil)
    (should-not (command-remapping 'ghostel--self-insert))
    (insert " ")
    (setq cursor (point-max))
    (should-not (eq (key-binding (kbd "C-SPC")) #'limen-complete-terminal-at-point))
    (limen-complete-insert-mode -1)))

(ert-deftest limen-complete-keeps-a-terminal-completion-out-of-the-terminal ()
  (limen-complete-tests--in-terminal "│ > @li"
    (let ((limen-complete-mode t))
      (cl-letf (((symbol-function 'completion-at-point)
                 (lambda ()
                   (should (equal limen-complete--terminal-session "li"))
                   (should (run-hook-with-args-until-success
                            'ghostel-inhibit-input-forwarding-functions))
                   (should (run-hook-with-args-until-success
                            'ghostel-inhibit-redraw-functions (current-buffer))))))
        (let ((ghostel-inhibit-input-forwarding-functions
               '(limen-complete--terminal-session-p))
              (ghostel-inhibit-redraw-functions
               '(limen-complete--terminal-held-p)))
          (limen-complete-terminal-at-point)))
      (should (equal (reverse sent)
                     '((key "backspace") (key "backspace") (key "backspace"))))
      (should (memq #'limen-complete--terminal-settle post-command-hook))
      (setq sent nil)
      (limen-complete--terminal-settle)
      (should-not limen-complete--terminal-session)
      (should (equal (reverse sent) '((type "@li") redraw)))
      (should-not limen-complete--terminals)
      (should-not (memq #'limen-complete--terminal-settle post-command-hook)))))

(provide 'limen-complete-tests)

(ert-deftest limen-complete-reads-a-directory-newest-first ()
  (let ((directory (make-temp-file "limen-pick" t)))
    (unwind-protect
        (progn
          (dolist (entry '(("Shot b.png" . 200) ("Shot a.png" . 300)
                           ("notes.txt" . 400) ("Shot c.png" . 100)))
            (let ((file (expand-file-name (car entry) directory)))
              (write-region "" nil file)
              (set-file-times file (seconds-to-time (cdr entry)))))
          (make-directory (expand-file-name "Shot dir.png" directory))
          (should (equal (limen-complete--newest-files directory "\\`Shot")
                         '("Shot a.png" "Shot b.png" "Shot c.png")))
          (let (offered)
            (cl-letf (((symbol-function 'completing-read)
                       (lambda (_prompt table &rest _)
                         (setq offered table)
                         "Shot b.png")))
              (should (equal (limen-complete-read-file "Pick: " directory "\\`Shot")
                             (expand-file-name "Shot b.png" directory))))
            (let ((metadata (cdr (funcall offered "" nil 'metadata))))
              (should (eq (alist-get 'category metadata) 'file))
              (should (equal (funcall (alist-get 'display-sort-function metadata)
                                      '("x" "y"))
                             '("x" "y")))
              (should (equal (funcall (alist-get 'annotation-function metadata)
                                      "Shot a.png")
                             (format-time-string " %F %R" (seconds-to-time 300)))))))
      (delete-directory directory t))))

(ert-deftest limen-complete-inserts-any-file-by-its-escaped-absolute-name ()
  (let (inserted)
    (cl-letf (((symbol-function 'read-file-name)
               (lambda (_prompt directory &rest _)
                 (should (equal directory "~/"))
                 "~/shots/Shot 1.png"))
              ((symbol-function 'limen-complete-insert)
               (lambda (text) (setq inserted text))))
      (call-interactively #'limen-complete-insert-file)
      (should (equal inserted
                     (concat (expand-file-name "~/shots/Shot") "\\ 1.png"))))))

(ert-deftest limen-complete-inserts-set-off-by-spaces-or-pastes-into-a-terminal ()
  (with-temp-buffer
    (insert "look at")
    (limen-complete-insert "@a.el")
    (should (equal (buffer-string) "look at @a.el ")))
  (with-temp-buffer
    (limen-complete-insert "@a.el")
    (should (equal (buffer-string) "@a.el ")))
  (let (pasted)
    (with-temp-buffer
      (setq-local major-mode 'ghostel-mode)
      (cl-letf (((symbol-function 'derived-mode-p)
                 (lambda (&rest modes) (memq 'ghostel-mode modes)))
                ((symbol-function 'ghostel-paste-string)
                 (lambda (text) (setq pasted text))))
        (limen-complete-insert "/var/Shot\\ 1.png")
        (should (equal pasted "/var/Shot\\ 1.png"))
        (should (equal (buffer-string) ""))))))

(ert-deftest limen-complete-insert-mode-follows-fields-and-agent-terminals ()
  (let ((limen-complete-mode nil))
    (with-temp-buffer
      (setq-local herdr-agent-terminal-mode t)
      (limen-complete--insert-here)
      (should limen-complete-insert-mode)
      (should (eq (key-binding (kbd "C-c C-f")) #'limen-complete-insert-file))
      (setq-local herdr-agent-terminal-mode nil)
      (limen-complete--insert-here)
      (should-not limen-complete-insert-mode))))

;;; limen-complete-tests.el ends here
