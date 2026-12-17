;;; limen-hooks-tests.el --- Prompt hook tests -*- lexical-binding: t; -*-

(require 'cl-lib)
(require 'ert)
(require 'limen)
(require 'limen-hooks)

(defmacro limen-hooks-tests--with-settings (&rest body)
  "Run BODY with provider settings redirected into a temporary directory."
  (declare (indent 0) (debug t))
  `(let* ((directory (make-temp-file "limen-hooks-settings" t))
          (process-environment
           (append (list (concat "CLAUDE_CONFIG_DIR=" directory)
                         (concat "CODEX_HOME=" (expand-file-name "codex" directory)))
                   process-environment))
          (limen-hooks-command "limen")
          (limen-hooks-mode t)
          (limen-hooks-event-functions nil)
          (limen-hooks--subscriptions
           (list (cons "context" (list :events limen-hooks--context-events))
                 (cons "inbox"
                       (list :events
                             '(("PreToolUse" . "AskUserQuestion|request_user_input")
                               ("PostToolUse" . "AskUserQuestion|request_user_input")
                               ("Stop") ("SessionEnd")))))))
     (unwind-protect
         (progn ,@body)
       (delete-directory directory t))))

(defmacro limen-hooks-tests--with-trail (&rest body)
  "Run BODY with an isolated, enabled trail."
  (declare (indent 0) (debug t))
  `(let ((limen-trail--entries nil)
         (limen-trail--timer nil)
         (limen-trail-buffer-limit 32)
         (limen-trail-point-limit 8)
         (limen-trail-point-distance 5)
         (window-selection-change-functions nil)
         (window-buffer-change-functions nil)
         (kill-buffer-hook nil))
     (unwind-protect
         (progn (limen-trail-mode 1) ,@body)
       (limen-trail-mode -1))))

(defun limen-hooks-tests--read (file)
  (with-temp-buffer
    (insert-file-contents file)
    (json-parse-buffer :object-type 'alist)))

(defun limen-hooks-tests--commands (settings event)
  (mapcan (lambda (group)
            (mapcar (lambda (handler) (alist-get 'command handler))
                    (append (alist-get 'hooks group) nil)))
          (append (alist-get (intern event) (alist-get 'hooks settings)) nil)))

(defun limen-hooks-tests--request (root)
  (limen-make-request :interface 'cli :source 'cli :project-root root
                      :frame (selected-frame) :window (selected-window)))

(defun limen-hooks-tests--hook-request (provider event &optional session-id cwd)
  `((version . 1) (method . "hook") (provider . ,provider)
    (session_base64 . ,(base64-encode-string (or session-id "") t))
    (payload_base64
     . ,(base64-encode-string
         (encode-coding-string
          (json-serialize `((hook_event_name . ,event)
                            (session_id . "agent-1")
                            (cwd . ,(or cwd "/"))))
          'utf-8)
         t))))

(defun limen-hooks-tests--context (request root)
  (let ((output (limen-hooks-output request (limen-hooks-tests--request root))))
    (if (string-empty-p output)
        output
      (let ((parsed (json-parse-string output :object-type 'alist)))
        (cons (alist-get 'hookEventName (alist-get 'hookSpecificOutput parsed))
              (alist-get 'additionalContext
                         (alist-get 'hookSpecificOutput parsed)))))))

(defun limen-hooks-tests--visit (file line)
  (let ((buffer (find-file-noselect file)))
    (set-window-buffer (selected-window) buffer)
    (limen-trail--visit)
    (with-current-buffer buffer
      (goto-char (point-min))
      (forward-line (1- line))
      (limen-trail--settle))
    buffer))

(ert-deftest limen-hooks-install-adds-handlers-and-preserves-settings ()
  (limen-hooks-tests--with-settings
    (let ((file (limen-hooks-settings-file 'claude)))
      (with-temp-file file
        (insert "{\n  \"model\": \"opus\",\n  \"env\": {\"A\": \"1\", \"B\": null},\n"
                "  \"flag\": false,\n"
                "  \"hooks\": {\n    \"UserPromptSubmit\": [\n      {\"matcher\": \"\", \"hooks\": [{\"type\": \"command\", \"command\": \"fas eval\"}]}\n    ]\n  }\n}\n"))
      (should-not (limen-hooks-installed-p 'claude))
      (should (limen-hooks-install 'claude))
      (should (limen-hooks-installed-p 'claude))
      (let ((settings (limen-hooks-tests--read file)))
        (should (equal (alist-get 'model settings) "opus"))
        (should (equal (alist-get 'env settings) '((A . "1") (B . :null))))
        (should (eq (alist-get 'flag settings) :false))
        (should (equal (limen-hooks-tests--commands settings "UserPromptSubmit")
                       '("fas eval" "limen hook claude")))
        (should (equal (limen-hooks-tests--commands settings "SessionStart")
                       '("limen hook claude")))
        (dolist (event '("PreToolUse" "PostToolUse"))
          (let ((groups (alist-get (intern event) (alist-get 'hooks settings))))
            (should (= (length groups) 1))
            (should (equal (alist-get 'matcher (aref groups 0))
                           "AskUserQuestion|request_user_input"))))
        (dolist (event '("Stop" "SessionEnd"))
          (should (equal (limen-hooks-tests--commands settings event)
                         '("limen hook claude"))))
        (cl-flet ((timeout (event)
                    (alist-get 'timeout
                               (aref (alist-get 'hooks
                                                (aref (alist-get event (alist-get 'hooks settings)) 0))
                                     0))))
          (should (= (timeout 'SessionEnd) 1))
          (should (= (timeout 'Stop) 5)))
        (should (equal (mapcar #'car settings) '(model env flag hooks))))
      (should-not (limen-hooks-install 'claude))
      (should (limen-hooks-uninstall 'claude))
      (should-not (limen-hooks-installed-p 'claude))
      (let ((settings (limen-hooks-tests--read file)))
        (should (equal (limen-hooks-tests--commands settings "UserPromptSubmit")
                       '("fas eval")))
        (should (equal (mapcar #'car (aref (alist-get 'UserPromptSubmit
                                                      (alist-get 'hooks settings))
                                           0))
                       '(matcher hooks)))
        (should (equal (mapcar #'car (alist-get 'hooks settings))
                       '(UserPromptSubmit))))
      (should-not (limen-hooks-uninstall 'claude))
      (with-temp-file file
        (insert "{\"hooks\":{\"UserPromptSubmit\":[{\"hooks\":[{\"type\":\"command\",\"command\":\"limen hook claude\"}]}],"
                "\"SessionStart\":[{\"hooks\":[{\"type\":\"command\",\"command\":\"limen hook claude\"}]}]}}"))
      (should-not (limen-hooks-installed-p 'claude))
      (should (limen-hooks-install 'claude))
      (should (limen-hooks-installed-p 'claude))
      (should (= (length (limen-hooks-tests--commands (limen-hooks-tests--read file)
                                                      "UserPromptSubmit"))
                 1)))
    (let ((file (limen-hooks-settings-file 'codex)))
      (should-not (file-exists-p file))
      (should (limen-hooks-install 'codex))
      (should (limen-hooks-installed-p 'codex))
      (should (equal (limen-hooks-tests--commands (limen-hooks-tests--read file)
                                                  "SessionStart")
                     '("limen hook codex")))
      (should (equal (alist-get 'matcher
                                (aref (alist-get 'PreToolUse
                                                 (alist-get 'hooks (limen-hooks-tests--read file)))
                                      0))
                     "AskUserQuestion|request_user_input"))
      (should (limen-hooks-uninstall 'codex))
      (should-not (alist-get 'hooks (limen-hooks-tests--read file))))
    (should-error (limen-hooks-settings-file 'pi) :type 'limen-invalid-arguments)))

(ert-deftest limen-hooks-prompt-context-shortens-until-it-is-due-whole ()
  (let* ((session (limen-open-session :provider 'claude :project-root "/tmp/p"))
         (limen-hooks--pending (make-hash-table :test #'eq))
         (limen-hooks--last (make-hash-table :test #'eq))
         (limen-hooks--shortened (make-hash-table :test #'eq))
         (limen-hooks-context-repeat 2)
         (blocks (list (concat "Emacs context\nfile: a.el:1:0\nmode: fundamental-mode\n"
                               "live: `limen context`")
                       (concat "Emacs context\nfile: a.el:9:0\nmode: fundamental-mode\n"
                               "live: `limen context`")))
         (rendered (car blocks)))
    (unwind-protect
        (cl-letf (((symbol-function 'limen-hooks--render)
                   (lambda (&rest _) rendered)))
          (should (equal (limen-hooks--prompt-context session "/tmp/p") (car blocks)))
          (should (equal (limen-hooks--prompt-context session "/tmp/p")
                         "Emacs context: unchanged; `limen context` reads the live state."))
          (setq rendered (cadr blocks))
          (should (equal (limen-hooks--prompt-context session "/tmp/p")
                         (concat "Emacs context — changed since the last prompt\n"
                                 "file: a.el:9:0\n"
                                 "unchanged: mode, live")))
          (should (equal (limen-hooks--prompt-context session "/tmp/p") (cadr blocks)))
          (should (equal (limen-hooks--prompt-context session "/tmp/p")
                         "Emacs context: unchanged; `limen context` reads the live state."))
          (puthash session '((path . "/tmp/p/a.el") (line . 1) (column . 0))
                   limen-hooks--pending)
          (should (equal (limen-hooks--prompt-context session "/tmp/p") (cadr blocks)))
          (should (equal (gethash session limen-hooks--shortened) 0))
          (let ((limen-hooks-context-repeat 0))
            (setq rendered (car blocks))
            (should (equal (limen-hooks--prompt-context session "/tmp/p")
                           (concat "Emacs context — changed since the last prompt\n"
                                   "file: a.el:1:0\n"
                                   "unchanged: mode, live")))
            (dotimes (_ 3)
              (should (equal (limen-hooks--prompt-context session "/tmp/p")
                             "Emacs context: unchanged; `limen context` reads the live state.")))))
      (unless (limen-session-closed-p session)
        (limen-close-session session)))))

(ert-deftest limen-hooks-prompt-context-sends-whole-what-it-cannot-shorten ()
  (let* ((session (limen-open-session :provider 'claude :project-root "/tmp/p"))
         (limen-hooks--pending (make-hash-table :test #'eq))
         (limen-hooks--last (make-hash-table :test #'eq))
         (limen-hooks--shortened (make-hash-table :test #'eq))
         (with-text (concat "Emacs context\nfile: a.el:1:0\n"
                            "live: `limen context`\n\n```\nalpha\n```"))
         (changed-text (concat "Emacs context\nfile: a.el:1:0\n"
                               "live: `limen context`\n\n```\nbeta\n```"))
         (rendered with-text))
    (unwind-protect
        (cl-letf (((symbol-function 'limen-hooks--render)
                   (lambda (&rest _) rendered)))
          (should (equal (limen-hooks--prompt-context session "/tmp/p") with-text))
          (setq rendered changed-text)
          (should (equal (limen-hooks--prompt-context session "/tmp/p") changed-text))
          (should (equal (gethash session limen-hooks--shortened) 0)))
      (unless (limen-session-closed-p session)
        (limen-close-session session)))))

(ert-deftest limen-hooks-output-renders-the-origin-then-the-trace ()
  (limen-hooks-tests--with-trail
    (let* ((root (file-truename (make-temp-file "limen-hooks-root" t)))
           (files (mapcar (lambda (name)
                            (let ((file (expand-file-name name root)))
                              (with-temp-file file
                                (insert "line 1\nline 2\nline 3\n"))
                              file))
                          '("a.el" "b.el" "c.el")))
           (session (limen-open-session :provider 'claude :project-root root))
           (limen-herdr-context-fields-functions nil)
           (limen-hooks--pending (make-hash-table :test #'eq))
           (limen-hooks--last (make-hash-table :test #'eq))
           (limen-hooks-context-attached-only nil)
           (request (limen-hooks-tests--hook-request
                     "claude" "UserPromptSubmit" (limen-session-id session) root))
           buffers)
      (unwind-protect
          (progn
            (setq buffers (cl-loop for file in files
                                   for line from 1
                                   collect (limen-hooks-tests--visit file line)))
            (puthash session
                     `((path . ,(nth 2 files)) (line . 3) (column . 0)
                       (end_line . 3) (end_column . 6) (text . "line 3")
                       (major_mode . "emacs-lisp-mode"))
                     limen-hooks--pending)
            (should (equal (limen-hooks-tests--context request root)
                           (cons "UserPromptSubmit"
                                 (concat "Emacs context\n"
                                         "sent from: c.el:3:0\n"
                                         "trace: c.el:3 · b.el:2 · a.el:1 (newest first)\n"
                                         "live: `limen context`; `limen --help` lists every command"))))
            (should (zerop (hash-table-count limen-hooks--pending)))
            (should (equal (limen-hooks-tests--context request root)
                           (cons "UserPromptSubmit"
                                 (concat "Emacs context — changed since the last prompt\n"
                                         "removed: sent from\n"
                                         "unchanged: trace, live"))))
            (should (equal (limen-hooks-tests--context request root)
                           (cons "UserPromptSubmit"
                                 "Emacs context: unchanged; `limen context` reads the live state.")))
            (limen-hooks-tests--visit (nth 0 files) 1)
            (should (equal (limen-hooks-tests--context request root)
                           (cons "UserPromptSubmit"
                                 (concat "Emacs context — changed since the last prompt\n"
                                         "trace: a.el:1 · c.el:3 · b.el:2 (newest first)\n"
                                         "unchanged: live"))))
            (let ((limit (let ((limen-hooks-recent-limit 1))
                           (limen-hooks-tests--context request root))))
              (should (string-match-p "trace: a\\.el:1 (" (cdr limit))))
            (let ((start (limen-hooks-tests--context
                          (limen-hooks-tests--hook-request
                           "codex" "SessionStart" (limen-session-id session) root)
                          root)))
              (should (equal (car start) "SessionStart"))
              (should (string-prefix-p "# limen\n" (cdr start)))
              (should (string-match-p "`limen trail` (trail\\.list, read)" (cdr start))))
            (should (equal (limen-hooks-tests--context
                            (limen-hooks-tests--hook-request
                             "claude" "PreToolUse" (limen-session-id session) root)
                            root)
                           ""))
            (should (stringp
                     (limen-hooks-output
                      (limen-hooks-tests--hook-request "pi" "UserPromptSubmit"
                                                       nil root)
                      (limen-hooks-tests--request root))))
            (should-error (limen-hooks-output
                           (limen-hooks-tests--hook-request "cursor"
                                                            "UserPromptSubmit"
                                                            nil root)
                           (limen-hooks-tests--request root))
                          :type 'limen-invalid-request)
            (should-error (limen-hooks-output
                           `((method . "hook") (provider . "claude")
                             (payload_base64 . "not base64!"))
                           (limen-hooks-tests--request root))
                          :type 'limen-invalid-request))
        (dolist (buffer buffers)
          (when (buffer-live-p buffer) (kill-buffer buffer)))
        (limen-close-session session)
        (delete-directory root t)))))

(ert-deftest limen-hooks-output-runs-event-functions-with-pane-and-server ()
  (let* ((root (file-truename (make-temp-file "limen-hooks-events" t)))
         (limen-trail-mode nil)
         (limen-herdr-context-fields-functions nil)
         (limen-hooks--pending (make-hash-table :test #'eq))
         (limen-hooks--last (make-hash-table :test #'eq))
         seen)
    (unwind-protect
        (let ((limen-hooks-event-functions
               (list (lambda (provider payload session request)
                       (push (list provider
                                   (alist-get 'hook_event_name payload)
                                   (alist-get 'tool_name payload)
                                   (alist-get 'server payload)
                                   (alist-get 'pane payload)
                                   session
                                   (limen-request-project-root request))
                             seen)))))
          (should (equal (limen-hooks-output
                          (append (limen-hooks-tests--hook-request
                                   "claude" "PreToolUse" nil root)
                                  `((server_base64 . ,(base64-encode-string "/tmp/h.sock" t))
                                    (pane_base64 . ,(base64-encode-string "%7" t))))
                          (limen-hooks-tests--request root))
                         ""))
          (should (equal seen
                         `(("claude" "PreToolUse" nil "/tmp/h.sock" "%7" nil ,root))))
          (limen-hooks-output (limen-hooks-tests--hook-request "codex" "Stop" nil root)
                              (limen-hooks-tests--request root))
          (should (equal (car seen) `("codex" "Stop" nil nil nil nil ,root))))
      (delete-directory root t))))

(defconst limen-hooks-tests--turn-fixtures
  '(("claude"
     ((hook_event_name . "UserPromptSubmit") (session_id . "c-1")
      (transcript_path . "/tmp/c-1.jsonl") (cwd . "/") (permission_mode . "default")
      (prompt . "[a1] look here") (prompt_id . "p-7"))
     ((hook_event_name . "PreToolUse") (session_id . "c-1") (cwd . "/")
      (tool_name . "Read") (tool_input . ((file_path . "/x"))) (tool_use_id . "u-1")
      (prompt_id . "p-7"))
     ((hook_event_name . "Stop") (session_id . "c-1") (cwd . "/")
      (stop_hook_active . :false) (last_assistant_message . "done")
      (prompt_id . "p-7")))
    ("codex"
     ((hook_event_name . "UserPromptSubmit") (session_id . "x-1")
      (transcript_path . "/tmp/x-1.jsonl") (cwd . "/") (model . "gpt-5")
      (prompt . "[a1] look here") (turn_id . "turn-3"))
     ((hook_event_name . "PostToolUse") (session_id . "x-1") (cwd . "/")
      (tool_name . "apply_patch") (tool_input . ((command . "x"))) (turn_id . "turn-3"))
     ((hook_event_name . "Stop") (session_id . "x-1") (cwd . "/")
      (last_assistant_message . "done") (turn_id . "turn-3"))))
  "Hook payloads of one turn per harness, as the harness sends them.")

(ert-deftest limen-hooks-output-gives-every-event-of-a-turn-its-prompt-id ()
  (let* ((root (file-truename (make-temp-file "limen-hooks-prompt-id" t)))
         (limen-trail-mode nil)
         (limen-herdr-context-fields-functions nil)
         (limen-hooks--pending (make-hash-table :test #'eq))
         (limen-hooks--last (make-hash-table :test #'eq))
         seen)
    (unwind-protect
        (let ((limen-hooks-event-functions
               (list (lambda (_provider payload _session _request)
                       (push payload seen)
                       nil))))
          (cl-flet ((deliver (provider payload)
                      (setq seen nil)
                      (limen-hooks-output
                       `((version . 1) (method . "hook") (provider . ,provider)
                         (payload_base64
                          . ,(base64-encode-string
                              (encode-coding-string (json-serialize payload) 'utf-8)
                              t)))
                       (limen-hooks-tests--request root))
                      (car seen)))
            (pcase-dolist (`(,provider . ,payloads) limen-hooks-tests--turn-fixtures)
              (let ((ids (mapcar (lambda (payload)
                                   (alist-get 'prompt_id (deliver provider payload)))
                                 payloads)))
                (ert-info ((format "provider=%s" provider))
                  (should (stringp (car ids)))
                  (should (equal (seq-uniq ids) (list (car ids)))))))
            (should (equal (alist-get 'prompt_id
                                      (deliver "claude" (cadr (assoc "claude" limen-hooks-tests--turn-fixtures))))
                           "p-7"))
            (should (equal (alist-get 'prompt_id
                                      (deliver "codex" (cadr (assoc "codex" limen-hooks-tests--turn-fixtures))))
                           "turn-3"))
            (should (equal (alist-get 'prompt_id
                                      (deliver "pi" '((hook_event_name . "Stop")
                                                      (session_id . "pi-1")
                                                      (prompt_id . "pi-p-1"))))
                           "pi-p-1"))
            (let ((payload (deliver "codex" '((hook_event_name . "UserPromptSubmit")
                                              (session_id . "x-1") (cwd . "/")
                                              (prompt . "hi")))))
              (should (equal (alist-get 'session_id payload) "x-1"))
              (should-not (assq 'prompt_id payload)))
            (should-not (assq 'prompt_id
                              (deliver "codex" '((hook_event_name . "Stop")
                                                 (session_id . "x-1")
                                                 (prompt_id . "not-codex's")))))
            (should-not (assq 'prompt_id
                              (deliver "claude" '((hook_event_name . "Stop")
                                                  (session_id . "c-1")
                                                  (prompt_id . ""))))))
          (should (equal (limen-hooks--prompt-id
                          "codex" '((turn_id . "turn-3") (prompt_id . "x")))
                         "turn-3"))
          (should-not (limen-hooks--prompt-id "claude" '((turn_id . "turn-3")))))
      (delete-directory root t))))

(ert-deftest limen-hooks-output-tells-a-status-line-its-payload-arrived ()
  (let* ((root (file-truename (make-temp-file "limen-hooks-status-line" t)))
         (limen-trail-mode nil)
         (limen-herdr-context-fields-functions nil)
         (limen-hooks--pending (make-hash-table :test #'eq))
         (limen-hooks--last (make-hash-table :test #'eq))
         (limen-hooks-event-functions nil))
    (unwind-protect
        (progn
          (should (equal (limen-hooks-output
                          (limen-hooks-tests--hook-request "claude" "StatusLine" nil root)
                          (limen-hooks-tests--request root))
                         "{\"received\":true}"))
          (should (equal (limen-hooks-output
                          (limen-hooks-tests--hook-request "claude" "Stop" nil root)
                          (limen-hooks-tests--request root))
                         "")))
      (delete-directory root t))))

(ert-deftest limen-hooks-output-adds-what-event-functions-return-to-a-prompt ()
  (let* ((root (file-truename (make-temp-file "limen-hooks-extra" t)))
         (limen-trail-mode nil)
         (limen-herdr-context-fields-functions nil)
         (limen-hooks--pending (make-hash-table :test #'eq))
         (limen-hooks--last (make-hash-table :test #'eq))
         (limen-hooks-answer-unattached t)
         (limen-hooks-context-attached-only nil)
         (limen-hooks-event-functions
          (list (lambda (&rest _) "[herd limen] one finished. No reply needed.")
                (lambda (&rest _) nil)
                (lambda (&rest _) "")
                (lambda (&rest _) 42))))
    (unwind-protect
        (let ((context (alist-get
                        'additionalContext
                        (alist-get 'hookSpecificOutput
                                   (json-parse-string
                                    (limen-hooks-output
                                     (limen-hooks-tests--hook-request
                                      "claude" "UserPromptSubmit" nil root)
                                     (limen-hooks-tests--request root))
                                    :object-type 'alist)))))
          (should (string-suffix-p "\n\n[herd limen] one finished. No reply needed."
                                   context))
          (should (string-prefix-p "Emacs context" context))
          (should (equal (limen-hooks-output
                          (limen-hooks-tests--hook-request "claude" "Stop" nil root)
                          (limen-hooks-tests--request root))
                         "")))
      (delete-directory root t))))

(ert-deftest limen-hooks-output-carries-context-mid-turn-where-the-provider-reads-it ()
  (let* ((root (file-truename (make-temp-file "limen-hooks-turn" t)))
         (limen-hooks-answer-unattached nil)
         (marks nil)
         (limen-hooks-event-functions
          (list (lambda (_provider payload &rest _)
                  (push (alist-get 'context payload) marks)
                  "[workspace] b arrived."))))
    (unwind-protect
        (progn
          (should (equal (limen-hooks-tests--context
                          (limen-hooks-tests--hook-request "claude" "PostToolUse" nil root)
                          root)
                         ""))
          (should (equal marks '(nil)))
          (let ((limen-hooks-answer-unattached t))
            (should (equal (limen-hooks-tests--context
                            (limen-hooks-tests--hook-request "claude" "PostToolUse" nil root)
                            root)
                           '("PostToolUse" . "[workspace] b arrived.")))
            (should (eq (car marks) t))
            (should (equal (limen-hooks-tests--context
                            (limen-hooks-tests--hook-request "codex" "PostToolUse" nil root)
                            root)
                           ""))
            (should-not (car marks))))
      (delete-directory root t))))

(ert-deftest limen-hooks-agent-for-matches-pane-then-session ()
  (let* ((socket (make-temp-file "limen-hooks-socket"))
         (agents `(((terminal_id . "%1") (server_key . ,socket)
                    (agent_session . ((value . "s1"))))
                   ((terminal_id . "%2") (server_key . ,socket)
                    (agent_session . ((value . "s2")))))))
    (unwind-protect
        (progn
          (should (eq (limen-hooks-agent-for
                       `((pane . "%2") (server . ,socket) (session_id . "s1"))
                       agents)
                      (cadr agents)))
          (should (eq (limen-hooks-agent-for
                       `((pane . "") (server . "") (session_id . "s1")) agents)
                      (car agents)))
          (should (eq (limen-hooks-agent-for '((session_id . "s2")) agents)
                      (cadr agents)))
          (should-not (limen-hooks-agent-for
                       `((pane . "%9") (server . ,socket) (session_id . "s9"))
                       agents)))
      (delete-file socket))))

(ert-deftest limen-hooks-a-group-without-matcher-covers-every-tool ()
  (limen-hooks-tests--with-settings
    (setq limen-hooks--subscriptions
          (append limen-hooks--subscriptions
                  (list (cons "review"
                              (list :events '(("PostToolUse" . "Edit|Write")))))))
    (limen-hooks-install 'claude)
    (should (limen-hooks-installed-p 'claude))
    (let* ((file (limen-hooks-settings-file 'claude))
           (settings (limen-hooks-tests--read file))
           (hooks (alist-get 'hooks settings)))
      (setf (alist-get 'PostToolUse hooks)
            (vector `((hooks . ,(vector '((type . "command")
                                          (command . "limen hook claude")))))))
      (setf (alist-get 'hooks settings) hooks)
      (limen-hooks--write-settings file settings)
      (should (limen-hooks-installed-p 'claude)))))

(ert-deftest limen-hooks-context-needs-only-the-context-hooks ()
  (limen-hooks-tests--with-settings
    (with-temp-file (limen-hooks-settings-file 'claude)
      (insert "{\"hooks\":{\"UserPromptSubmit\":[{\"hooks\":[{\"type\":\"command\",\"command\":\"limen hook claude\"}]}],"
              "\"SessionStart\":[{\"hooks\":[{\"type\":\"command\",\"command\":\"limen hook claude\"}]}]}}"))
    (should-not (limen-hooks-installed-p 'claude))
    (should (limen-hooks-installed-p 'claude limen-hooks--context-events))))

(ert-deftest limen-hooks-unsubscribing-keeps-what-others-still-need ()
  (limen-hooks-tests--with-settings
    (limen-hooks-install 'claude)
    (setq limen-hooks--subscriptions
          (append limen-hooks--subscriptions
                  (list (cons "herd" (list :events '(("Stop")))))))
    (limen-hooks-unsubscribe "inbox")
    (let ((settings (limen-hooks--read-settings (limen-hooks-settings-file 'claude))))
      (should (limen-hooks--event-installed-p settings "Stop" 'claude))
      (should-not (limen-hooks--event-installed-p settings "SessionEnd" 'claude))
      (should-not (limen-hooks--event-installed-p settings "PreToolUse" 'claude))
      (should (limen-hooks--event-installed-p settings "UserPromptSubmit" 'claude)))
    (should-not (assoc "inbox" limen-hooks--subscriptions))
    (should-not (limen-hooks-unsubscribe "inbox"))))

(ert-deftest limen-hooks-subscribe-rejects-an-unknown-event ()
  (let ((limen-hooks--subscriptions nil)
        (limen-hooks-event-functions nil))
    (cl-letf (((symbol-function 'limen-hooks-request-install) #'ignore))
      (should-error (limen-hooks-subscribe "typo" :events '(("PostToolUsed")))
                    :type 'limen-invalid-arguments)
      (should-error (limen-hooks-subscribe
                     "typo" :provider-events '((claude ("ModelSwitch"))))
                    :type 'limen-invalid-arguments)
      (should-not limen-hooks--subscriptions))))

(ert-deftest limen-hooks-subscribing-again-replaces-the-earlier-subscription ()
  (let ((limen-hooks--subscriptions nil)
        (limen-hooks-event-functions nil)
        requested)
    (cl-letf (((symbol-function 'limen-hooks-request-install)
               (lambda (feature) (push feature requested))))
      (limen-hooks-subscribe "one" :events '(("Stop")) :function #'ignore)
      (limen-hooks-subscribe "two" :events '(("Stop") ("SessionEnd")))
      (limen-hooks-subscribe "one" :events '(("PreToolUse" . "Bash"))
                             :function #'identity)
      (should (equal requested '("one" "two" "one")))
      (should (equal (mapcar #'car limen-hooks--subscriptions) '("one" "two")))
      (should (equal (limen-hooks-events)
                     '(("PreToolUse" . "Bash") ("Stop") ("SessionEnd"))))
      (should (equal limen-hooks-event-functions (list #'identity))))))

(ert-deftest limen-hooks-events-joins-provider-specs-without-repeats ()
  (let ((limen-hooks--subscriptions
         (list (cons "model" (list :provider-events
                                   '((claude ("PostModelSwitch") ("Stop"))
                                     (pi ("PostModelSwitch")))))
               (cons "usage" (list :provider-events
                                   '((claude ("Stop") ("PostModelSwitch"))
                                     (codex ("Stop")))))
               (cons "herd" (list :events '(("Stop") ("SessionEnd")))))))
    (should (equal (limen-hooks-events 'claude)
                   '(("PostModelSwitch") ("Stop") ("SessionEnd"))))
    (should (equal (limen-hooks-events 'codex) '(("Stop") ("SessionEnd"))))
    (should (equal (limen-hooks-events)
                   '(("PostModelSwitch") ("Stop") ("SessionEnd"))))))

(ert-deftest limen-hooks-output-resolves-session-by-id-then-pane ()
  (let* ((root (file-truename (make-temp-file "limen-hooks-resolve" t)))
         (other (file-truename (make-temp-file "limen-hooks-other" t)))
         (session (limen-open-session :provider 'codex :project-root root
                                      :location (cons (limen-server-key "/tmp/h.sock") "%7")))
         (limen-herdr-context-fields-functions nil)
         (limen-trail-mode nil)
         (limen-hooks--pending (make-hash-table :test #'eq))
         (limen-hooks--last (make-hash-table :test #'eq))
         (limen-hooks-context-attached-only nil)
         (context '((buffer . "*scratch*") (major_mode . "lisp-interaction-mode")
                    (line . 1) (column . 0) (text . "hello"))))
    (unwind-protect
        (progn
          (puthash session context limen-hooks--pending)
          (should (string-match-p
                   "^sent from: \\*scratch\\*:1:0$"
                   (cdr (limen-hooks-tests--context
                         (limen-hooks-tests--hook-request
                          "codex" "UserPromptSubmit" (limen-session-id session) other)
                         other))))
          (puthash session context limen-hooks--pending)
          (should (string-match-p
                   "^sent from: \\*scratch\\*:1:0$"
                   (cdr (limen-hooks-tests--context
                         (append (limen-hooks-tests--hook-request
                                  "codex" "UserPromptSubmit" nil other)
                                 `((server_base64 . ,(base64-encode-string "/tmp/h.sock" t))
                                   (pane_base64 . ,(base64-encode-string "%7" t))))
                         other))))
          (puthash session context limen-hooks--pending)
          (dolist (request (list (limen-hooks-tests--hook-request
                                  "codex" "UserPromptSubmit" nil root)
                                 (append (limen-hooks-tests--hook-request
                                          "codex" "UserPromptSubmit" nil root)
                                         `((server_base64 . ,(base64-encode-string "/tmp/h.sock" t))
                                           (pane_base64 . ,(base64-encode-string "%8" t))))
                                 (limen-hooks-tests--hook-request
                                  "codex" "SessionStart" nil root)))
            (should (equal (limen-hooks-output request (limen-hooks-tests--request root))
                           "")))
          (should (= (hash-table-count limen-hooks--pending) 1))
          (let ((limen-hooks-answer-unattached t))
            (should (string-match-p
                     "^sent from: \\*scratch\\*:1:0$"
                     (cdr (limen-hooks-tests--context
                           (limen-hooks-tests--hook-request
                            "codex" "UserPromptSubmit" nil root)
                           root))))
            (should (equal (cdr (limen-hooks-tests--context
                                 (limen-hooks-tests--hook-request
                                  "codex" "UserPromptSubmit" nil other)
                                 other))
                           (concat "Emacs context\n"
                                   "live: `limen context`; `limen --help` lists every command")))
            (should (string-prefix-p
                     "# limen"
                     (cdr (limen-hooks-tests--context
                           (limen-hooks-tests--hook-request "codex" "SessionStart" nil other)
                           other)))))
          (should (zerop (hash-table-count limen-hooks--pending)))
          (puthash session context limen-hooks--pending)
          (limen-close-session session)
          (should (zerop (hash-table-count limen-hooks--pending))))
      (unless (limen-session-closed-p session)
        (limen-close-session session))
      (delete-directory root t)
      (delete-directory other t))))

(ert-deftest limen-hooks-compose-carries-context-through-the-hook-when-installed ()
  "A message to a provider with hooks installed goes without its context.
The hook carries the draft when the context is its rendering, and a
snapshot of the buffer sent from otherwise; the context is appended only
with hooks off, not installed, no session answering for the pane, or
nothing to snapshot."
  (let* ((root (file-truename (make-temp-file "limen-hooks-compose" t)))
         (session (limen-open-session :provider 'claude :project-root root))
         (state (make-limen-herdr-state :provider 'claude :session session))
         (context '((path . "/tmp/x.el") (line . 1) (column . 0)))
         (snapshot '((path . "/tmp/y.el") (line . 2) (column . 0)))
         (limen-hooks--drafts (make-hash-table :test #'eq))
         (limen-hooks--pending (make-hash-table :test #'eq))
         (installed t)
         (snapshots t)
         (resolved 'state))
    (unwind-protect
        (cl-letf (((symbol-function 'herdr-agent-resolve-session)
                   (lambda (_target) 'agent))
                  ((symbol-function 'limen-herdr-state)
                   (lambda (_agent) (and (eq resolved 'state) state)))
                  ((symbol-function 'herdr-agent-session-server)
                   (lambda (_agent) "/s"))
                  ((symbol-function 'herdr-agent-session-pane)
                   (lambda (_agent) "p1"))
                  ((symbol-function 'limen-hooks-installed-p)
                   (lambda (&rest _) installed))
                  ((symbol-function 'limen-herdr--send-context-snapshot)
                   (lambda (_session)
                     (if snapshots snapshot (user-error "No file")))))
          (let ((limen-hooks-mode nil))
            (limen-hooks--draft session context root "Emacs context\nfile: x.el:1:0")
            (should-not (limen-hooks--compose '("/s" . "t") "hi"
                                              "Emacs context\nfile: x.el:1:0")))
          (let ((limen-hooks-mode t))
            (setq installed nil)
            (should-not (limen-hooks--compose '("/s" . "t") "hi"
                                              "Emacs context\nfile: x.el:1:0"))
            (should (= (hash-table-count limen-hooks--drafts) 1))
            (setq installed t)
            (should (equal (limen-hooks--compose '("/s" . "t") "hi"
                                                 "Emacs context\nfile: x.el:1:0")
                           "hi"))
            (should (equal (gethash session limen-hooks--pending) context))
            (should (zerop (hash-table-count limen-hooks--drafts)))
            (should (equal (limen-hooks--compose '("/s" . "t") "again"
                                                 "Emacs context\nfile: x.el:1:0")
                           "again"))
            (should (equal (gethash session limen-hooks--pending) snapshot))
            (limen-hooks--draft session context root "Emacs context\nfile: x.el:1:0")
            (should (equal (limen-hooks--compose '("/s" . "t") "hi" "Emacs context\nother")
                           "hi"))
            (should (equal (gethash session limen-hooks--pending) snapshot))
            (should (zerop (hash-table-count limen-hooks--drafts)))
            (setq snapshots nil)
            (should-not (limen-hooks--compose '("/s" . "t") "hi" "Emacs context\nother"))
            (setq snapshots t)
            (should-not (limen-hooks--compose '("/s" . "t") "plain" nil))
            (setq resolved 'pane)
            (should-not (limen-hooks--compose '("/s" . "t") "hi" "Emacs context\nother"))
            (setf (limen-session-location session) (cons (limen-server-key "/s") "p1"))
            (should (equal (limen-hooks--compose '("/s" . "t") "hi" "Emacs context\nother")
                           "hi"))
            (should (equal (gethash session limen-hooks--pending) snapshot))
            ;; A selected region is quoted in the message, which the hook knows.
            (let ((selected (cons '(selected . t) context)))
              (limen-hooks--draft session selected root "Emacs context\nselection: x.el:1:0")
              (should (equal (limen-hooks--compose '("/s" . "t") "hi"
                                                   "Emacs context\nselection: x.el:1:0")
                             "hi"))
              (should (equal (gethash session limen-hooks--pending)
                             (cons '(quoted . t) selected))))))
      (limen-close-session session)
      (delete-directory root t))))

(ert-deftest limen-hooks-install-all-asks-per-provider-when-interactive ()
  (limen-hooks-tests--with-settings
    (let ((noninteractive nil)
          (answers (list nil t))
          prompts)
      (cl-letf (((symbol-function 'y-or-n-p)
                 (lambda (prompt) (push prompt prompts) (pop answers))))
        (should (equal (limen-hooks-install-all t '("context" "inbox")) '(codex)))
        (should-not (limen-hooks-installed-p 'claude))
        (should (limen-hooks-installed-p 'codex))
        (should (= (length prompts) 2))
        (should (string-match-p "Limen context and inbox hooks into .*settings\\.json"
                                (cadr prompts)))
        (should (string-match-p "Limen context and inbox hooks into .*hooks\\.json"
                                (car prompts)))
        (setq answers (list nil))
        (should-not (limen-hooks-install-all t))
        (should (= (length prompts) 3))
        (should (equal (limen-hooks-install-all) '(claude)))
        (should (= (length prompts) 3))
        (should-not (limen-hooks-install-all t))
        (should (= (length prompts) 3))))))

(ert-deftest limen-hooks-request-install-coalesces-into-one-prompt-round ()
  (limen-hooks-tests--with-settings
    (let ((noninteractive nil)
          (limen-hooks--requests nil)
          (limen-hooks--request-timer nil)
          prompts timers)
      (cl-letf (((symbol-function 'y-or-n-p)
                 (lambda (prompt) (push prompt prompts) t))
                ((symbol-function 'run-with-timer)
                 (lambda (&rest arguments) (push arguments timers) 'timer)))
        (limen-hooks-request-install "context")
        (limen-hooks-request-install "inbox")
        (limen-hooks-request-install "context")
        (should (= (length timers) 1))
        (should-not prompts)
        (limen-hooks--run-requests)
        (should (= (length prompts) 2))
        (should (seq-every-p (lambda (prompt)
                               (string-match-p "Limen context and inbox hooks" prompt))
                             prompts))
        (should (limen-hooks-installed-p 'claude))
        (should (limen-hooks-installed-p 'codex))
        (should-not limen-hooks--requests)
        (should-not limen-hooks--request-timer)
        (limen-hooks--run-requests)
        (should (= (length prompts) 2))))))

(ert-deftest limen-hooks-mode-installs-and-removes-the-context-events ()
  (limen-hooks-tests--with-settings
    (let ((limen-hooks--subscriptions (list (cons "herd" (list :events '(("Stop"))))))
          (limen-hooks-review-edits nil))
      (limen-hooks-mode -1)
      (should (equal (mapcar #'car (limen-hooks-events)) '("Stop")))
      (unwind-protect
          (progn
            (limen-hooks-mode 1)
            (should (equal (mapcar #'car (limen-hooks-events))
                           '("Stop" "UserPromptSubmit" "SessionStart")))
            (dolist (provider '(claude codex))
              (should (limen-hooks-installed-p provider)))
            (limen-hooks-mode -1)
            (dolist (provider '(claude codex))
              (let ((settings (limen-hooks--read-settings
                               (limen-hooks-settings-file provider))))
                (should (limen-hooks--event-installed-p settings "Stop" provider))
                (should-not (limen-hooks--event-installed-p
                             settings "UserPromptSubmit" provider))
                (should-not (limen-hooks--event-installed-p
                             settings "SessionStart" provider)))))
        (limen-hooks-mode -1)))))

(provide 'limen-hooks-tests)
;;; limen-hooks-tests.el ends here

(define-derived-mode limen-hooks-tests--terminal-mode special-mode "Term"
  "A stand-in for an agent's terminal.")

(ert-deftest limen-hooks-origin-names-where-point-stood-when-sent ()
  (limen-hooks-tests--with-trail
    (let* ((root (file-truename (make-temp-file "limen-hooks-origin" t)))
           (file (expand-file-name "a.el" root))
           (session (limen-open-session :provider 'claude :project-root root))
           (limen-herdr-context-fields-functions nil)
           (limen-hooks--pending (make-hash-table :test #'eq))
           (limen-hooks--last (make-hash-table :test #'eq))
           (limen-hooks-context-attached-only nil)
           (limen-focus-terminal-modes '(limen-hooks-tests--terminal-mode))
           (request (limen-hooks-tests--hook-request
                     "claude" "UserPromptSubmit" (limen-session-id session) root))
           (terminal (generate-new-buffer "*herdr: agent*"))
           (own nil)
           buffer)
      (unwind-protect
          (cl-letf (((symbol-function 'limen-herdr-terminal-buffer)
                     (lambda (_session) own)))
            (with-temp-file file (insert "line 1\nline 2\nline 3\n"))
            (setq buffer (limen-hooks-tests--visit file 1))
            (with-current-buffer terminal (limen-hooks-tests--terminal-mode))
            (cl-flet ((block (pending)
                        (puthash session pending limen-hooks--pending)
                        (cdr (limen-hooks-tests--context request root))))
              (let ((sent (block `((path . ,file) (line . 2) (column . 0)
                                   (end_line . 2) (end_column . 6) (text . "line 2")
                                   (point_line . 2) (point_column . 3)))))
                (should (string-match-p "^sent from: a\\.el:2:3$" sent))
                (should-not (string-search "```" sent)))
              (let ((sent (block '((selected . t) (path . "/elsewhere/b.el")
                                   (line . 1) (column . 0) (end_line . 2) (end_column . 6)
                                   (text . "line 1\nline 2")))))
                (should (string-match-p "^sent from: /elsewhere/b\\.el:1:0-2:6$" sent))
                (should (string-suffix-p "\n\n```\nline 1\nline 2\n```" sent)))
              (let ((limen-hooks-selection-limit 9))
                (should (string-suffix-p
                         "\n\n```\nline 1\nli\n```\n(4 more characters selected)"
                         (block '((selected . t) (path . "/elsewhere/b.el")
                                  (line . 1) (column . 0) (end_line . 2) (end_column . 6)
                                  (text . "line 1\nline 2"))))))
              ;; A region the message quotes itself is not repeated.
              (let ((sent (block '((quoted . t) (selected . t) (path . "/elsewhere/b.el")
                                   (line . 1) (column . 0) (end_line . 3) (end_column . 6)
                                   (text . "line 1\nline 2\nline 3")))))
                (should (string-match-p "^sent from: /elsewhere/b\\.el:1:0-3:6$" sent))
                (should-not (string-search "```" sent)))
              (let ((sent (block '((buffer . "*notes*") (line . 4) (column . 1)
                                   (point_line . 4) (point_column . 2)))))
                (should (string-match-p "^sent from: \\*notes\\*:4:2$" sent))))
            ;; Nothing sent, and no terminal selected: no origin to name.
            (should-not (string-search "sent from:"
                                       (cdr (limen-hooks-tests--context request root))))
            (set-window-buffer (selected-window) terminal)
            (limen-trail--visit)
            (let ((typed (cdr (limen-hooks-tests--context request root))))
              (should (string-match-p "^sent from: \\*herdr: agent\\*$" typed))
              (should-not (string-search "trace: *herdr" typed)))
            (setq own terminal)
            (should (string-match-p "^sent from: \\*herdr: agent\\* (this agent)$"
                                    (cdr (limen-hooks-tests--context request root)))))
        (when (buffer-live-p buffer)
          (with-current-buffer buffer (set-buffer-modified-p nil))
          (kill-buffer buffer))
        (kill-buffer terminal)
        (limen-close-session session)
        (delete-directory root t)))))

(ert-deftest limen-hooks-terminal-context-has-no-lines ()
  (let ((limen-focus-terminal-modes '(limen-hooks-tests--terminal-mode)))
    (with-temp-buffer
      (rename-buffer "*herdr: agent*" t)
      (insert "one\ntwo\nthree\n")
      (limen-hooks-tests--terminal-mode)
      (transient-mark-mode 1)
      (goto-char (point-min))
      (forward-line 1)
      (set-mark (point))
      (forward-line 1)
      (activate-mark)
      (let ((context (limen-herdr--send-context-snapshot nil)))
        (should (equal (alist-get 'text context) "two\n"))
        (should-not (seq-some (lambda (field)
                                (assq field context))
                              limen-herdr--position-fields))
        (should (equal (car (limen-herdr--context-fields context nil))
                       "selection: *herdr: agent*"))))))

(defun limen-hooks-tests--tool-request (provider event tool file root &optional pane)
  `((version . 1) (method . "hook") (provider . ,provider)
    (session_base64 . ,(base64-encode-string "" t))
    (server_base64 . ,(base64-encode-string (if pane "/tmp/h.sock" "") t))
    (pane_base64 . ,(base64-encode-string (or pane "") t))
    (payload_base64
     . ,(base64-encode-string
         (encode-coding-string
          (json-serialize `((hook_event_name . ,event)
                            (session_id . "agent-1")
                            (tool_name . ,tool)
                            (tool_input . ((file_path . ,file)))
                            (cwd . ,root)))
          'utf-8)
         t))))

(ert-deftest limen-hooks-review-opens-a-diff-after-a-project-edit ()
  (let* ((root (file-truename (make-temp-file "limen-hooks-review" t)))
         (outside (file-truename (make-temp-file "limen-hooks-outside" t)))
         (inside (expand-file-name "edited.el" root))
         (away (expand-file-name "away.el" outside))
         (limen-trail-mode nil)
         (limen-herdr-context-fields-functions nil)
         (limen-hooks--pending (make-hash-table :test #'eq))
         (limen-hooks--last (make-hash-table :test #'eq))
         (limen-hooks-event-functions (list #'limen-hooks--review-edit))
         (session (limen-open-session :provider 'claude :project-root root
                                      :location (cons (limen-server-key "/tmp/h.sock") "%7")))
         (reviewed nil)
         (attached t)
         (limen-hooks-review-function (lambda (file) (push file reviewed))))
    (unwind-protect
        (cl-letf (((symbol-function 'run-at-time)
                   (lambda (_time _repeat function &rest arguments)
                     (apply function arguments)))
                  ((symbol-function 'limen-herdr-attached-p)
                   (lambda (_session) attached)))
          (cl-flet ((fire (provider event tool file &optional pane)
                      (limen-hooks-output
                       (limen-hooks-tests--tool-request provider event tool file root pane)
                       (limen-hooks-tests--request root))))
            (with-temp-file inside (insert "x\n"))
            (with-temp-file away (insert "y\n"))
            (let ((limen-hooks-review-edits nil))
              (fire "claude" "PostToolUse" "Edit" inside "%7")
              (should-not reviewed))
            (let ((limen-hooks-review-edits t))
              (dolist (tool '("Edit" "Write" "MultiEdit"))
                (should (equal (fire "claude" "PostToolUse" tool inside "%7") "")))
              (should (equal reviewed (list inside inside inside)))
              (setq reviewed nil)
              (fire "claude" "PostToolUse" "Edit" inside)
              (fire "claude" "PostToolUse" "Edit" inside "%8")
              (fire "claude" "PostToolUse" "Bash" inside "%7")
              (fire "claude" "PreToolUse" "Edit" inside "%7")
              (fire "claude" "PostToolUse" "Edit" away "%7")
              (fire "codex" "PostToolUse" "Edit" inside "%7")
              (should-not reviewed)
              (let ((limen-hooks-answer-unattached t))
                (fire "claude" "PostToolUse" "Edit" inside)
                (should (equal reviewed (list inside))))
              (setq reviewed nil attached nil)
              (fire "claude" "PostToolUse" "Edit" inside "%7")
              (should-not reviewed)
              (let ((limen-hooks-review-attached-only nil))
                (fire "claude" "PostToolUse" "Edit" inside "%7")
                (should (equal reviewed (list inside)))))))
      (limen-close-session session)
      (delete-directory root t)
      (delete-directory outside t))))

(ert-deftest limen-hooks-review-installs-its-own-post-tool-use-group ()
  (limen-hooks-tests--with-settings
    (let ((limen-hooks-review-edits nil))
      (limen-hooks-install 'claude)
      (should (limen-hooks-installed-p 'claude)))
    (cl-flet ((matchers ()
                (let ((settings (limen-hooks-tests--read
                                 (limen-hooks-settings-file 'claude))))
                  (mapcar (lambda (group) (alist-get 'matcher group))
                          (append (alist-get 'PostToolUse (alist-get 'hooks settings))
                                  nil)))))
      (let ((limen-hooks-review-edits t))
        (limen-hooks--subscribe-review)
        (should (member '("PostToolUse" . "Edit|Write|MultiEdit|edit|write")
                        (limen-hooks-events)))
        (should (memq #'limen-hooks--review-edit limen-hooks-event-functions))
        (should (limen-hooks-installed-p 'claude))
        (should (equal (matchers) '("AskUserQuestion|request_user_input"
                                    "Edit|Write|MultiEdit|edit|write")))
        (should (equal (limen-hooks-tests--commands
                        (limen-hooks-tests--read (limen-hooks-settings-file 'claude))
                        "PostToolUse")
                       '("limen hook claude" "limen hook claude")))
        (should-not (limen-hooks-install 'claude)))
      (let ((limen-hooks-review-edits nil))
        (limen-hooks--subscribe-review)
        (should-not (memq #'limen-hooks--review-edit limen-hooks-event-functions))
        (should (equal (matchers) '("AskUserQuestion|request_user_input")))))))

(ert-deftest limen-hooks-unsubscribing-a-matcher-leaves-another-on-the-same-event ()
  (limen-hooks-tests--with-settings
    (let ((limen-hooks-review-edits t))
      (limen-hooks--subscribe-review)
      (limen-hooks-unsubscribe "inbox")
      (let ((settings (limen-hooks-tests--read (limen-hooks-settings-file 'claude))))
        (should (equal (mapcar (lambda (group) (alist-get 'matcher group))
                               (append (alist-get 'PostToolUse (alist-get 'hooks settings))
                                       nil))
                       '("Edit|Write|MultiEdit|edit|write")))
        (should-not (alist-get 'PreToolUse (alist-get 'hooks settings)))))))

(ert-deftest limen-hooks-answers-an-extension-provider-without-installing-it ()
  (should (member 'pi (limen-hooks-providers)))
  (should (member 'omp (limen-hooks-providers)))
  (should-not (member 'pi (limen-hooks-installing-providers)))
  (should-not (member 'omp (limen-hooks-installing-providers)))
  (should (limen-hooks-extension-provider-p 'omp))
  (should-not (limen-hooks-extension-provider-p 'claude))
  (should (limen-hooks-installed-p 'pi))
  (should-error (limen-hooks-settings-file 'pi)
                :type 'limen-invalid-arguments))

(ert-deftest limen-hooks-can-keep-context-to-the-agents-emacs-shows ()
  (let* ((root (file-name-as-directory (make-temp-file "limen-hooks-gate" t)))
         (session (limen-open-session :provider 'claude :project-root root))
         (limen-hooks-mode t)
         (limen-hooks--pending (make-hash-table :test #'eq))
         (limen-hooks--last (make-hash-table :test #'eq))
         (limen-hooks--shortened (make-hash-table :test #'eq))
         (limen-hooks-event-functions nil)
         (prompt (limen-hooks-tests--hook-request
                  "claude" "UserPromptSubmit" (limen-session-id session) root))
         (start (limen-hooks-tests--hook-request
                 "claude" "SessionStart" (limen-session-id session) root)))
    (unwind-protect
        (cl-letf (((symbol-function 'limen-herdr-attached-p) (lambda (_) nil)))
          (let ((limen-hooks-context-attached-only nil))
            (should (consp (limen-hooks-tests--context prompt root))))
          (let ((limen-hooks-context-attached-only t))
            (should (equal (limen-hooks-tests--context prompt root) ""))
            (should (consp (limen-hooks-tests--context start root)))
            (let ((limen-hooks-event-functions
                   (list (lambda (&rest _) "herd: peira asked for the plan"))))
              (should (equal (cdr (limen-hooks-tests--context prompt root))
                             "herd: peira asked for the plan"))))
          (cl-letf (((symbol-function 'limen-herdr-attached-p) (lambda (_) t)))
            (let ((limen-hooks-context-attached-only t))
              (should (consp (limen-hooks-tests--context prompt root))))))
      (limen-close-session session)
      (delete-directory root t))))

(ert-deftest limen-hooks-session-start-appends-subscriber-strings-after-the-skill ()
  "AC-10, INV-8: a feature's string follows the skill; without one it reads as before."
  (let* ((root (file-name-as-directory (make-temp-file "limen-hooks-start" t)))
         (session (limen-open-session :provider 'claude :project-root root))
         (limen-hooks-event-functions nil)
         (start (limen-hooks-tests--hook-request
                 "claude" "SessionStart" (limen-session-id session) root))
         (skill (limen-skill (limen-hooks-tests--request root)))
         (told nil))
    (unwind-protect
        (progn
          (should (equal (limen-hooks-tests--context start root)
                         (cons "SessionStart" skill)))
          (let ((limen-hooks-event-functions
                 (list (lambda (_provider payload &rest _)
                         (push (alist-get 'context payload) told)
                         "[thread r1] @code.el:1")
                       (lambda (&rest _) nil)
                       (lambda (&rest _) ""))))
            (should (equal (limen-hooks-tests--context start root)
                           (cons "SessionStart"
                                 (concat skill "\n\n[thread r1] @code.el:1"))))
            (should (equal told '(t)))))
      (limen-close-session session)
      (delete-directory root t))))

;;; Holder process

(ert-deftest limen-hooks-io-serves-frames-a-hook-waits-for-first ()
  (let ((limen-hooks--io-frames nil)
        (limen-hooks--io-timer t))
    (dolist (frame '(((id . 1) (wait . nil)) ((id . 2) (wait . t))
                     ((id . 3) (wait . nil)) ((id . 4) (wait . t))))
      (limen-hooks--io-enqueue frame))
    (should (equal (mapcar (lambda (frame) (alist-get 'id frame)) limen-hooks--io-frames)
                   '(2 4 1 3)))))

(ert-deftest limen-hooks-io-queues-only-complete-lines ()
  (let ((limen-hooks--io-frames nil)
        (limen-hooks--io-timer t)
        (process (make-pipe-process :name "limen-hooks-io-test" :noquery t)))
    (unwind-protect
        (progn
          (process-put process 'partial "")
          (limen-hooks--io-filter process "{\"id\":1,\"wait\":false}\n{\"id\"")
          (should (equal (mapcar (lambda (frame) (alist-get 'id frame)) limen-hooks--io-frames)
                         '(1)))
          (limen-hooks--io-filter process ":2,\"wait\":true}\n")
          (should (equal (mapcar (lambda (frame) (alist-get 'id frame)) limen-hooks--io-frames)
                         '(2 1))))
      (delete-process process))))

(ert-deftest limen-hooks-io-tells-the-holder-which-events-carry-context ()
  (let ((events (alist-get 'claude (limen-hooks--io-context-events))))
    (should (seq-contains-p events "UserPromptSubmit"))
    (should (seq-contains-p events "SessionStart"))))

(ert-deftest limen-hooks-io-answers-a-prompt-hook-through-the-holder ()
  (let ((program (limen-hooks--io-program)))
    (skip-unless (file-executable-p program))
    (let* ((runtime (make-temp-file "limen-io-test" t))
           (process-environment (cons (concat "LIMEN_RUNTIME_DIR=" runtime)
                                      process-environment))
           (limen-hooks--io nil)
           (limen-hooks--io-frames nil)
           (limen-hooks--io-timer nil)
           (limen-hooks--io-restart nil)
           (limen-hooks-mode nil)
           (limen-hooks-io-deadline 2000)
           (answer (json-serialize
                    '((hookSpecificOutput . ((hookEventName . "UserPromptSubmit")
                                             (additionalContext . "Emacs context")))))))
      (set-file-modes runtime #o700)
      (unwind-protect
          (cl-letf (((symbol-function 'limen-server-dispatch)
                     (lambda (_request)
                       (format "0:%s" (base64-encode-string answer t)))))
            (limen-hooks--io-start)
            (should (process-live-p limen-hooks--io))
            (with-timeout (5 (ert-fail "the holder never bound its socket"))
              (while (not (file-exists-p (expand-file-name "io.sock" runtime)))
                (accept-process-output limen-hooks--io 0.05)))
            (let* ((output (generate-new-buffer " *limen-io-hook*"))
                   (process-environment (cons "LIMEN_SESSION=limen-test" process-environment))
                   (hook (make-process
                          :name "limen-io-hook" :buffer output :noquery t
                          :connection-type 'pipe
                          :command (list program "hook" "claude"))))
              (process-send-string
               hook "{\"hook_event_name\":\"UserPromptSubmit\",\"prompt\":\"hi\"}")
              (process-send-eof hook)
              (with-timeout (5 (ert-fail "the hook never finished"))
                (while (process-live-p hook)
                  (accept-process-output nil 0.02)))
              (let ((printed (with-current-buffer output (buffer-string))))
                (kill-buffer output)
                (should (string-match-p "Emacs context" printed)))))
        (limen-hooks--io-stop)
        (delete-directory runtime t)))))
