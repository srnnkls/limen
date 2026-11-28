;;; limen-hooks-tests.el --- Prompt hook tests -*- lexical-binding: t; -*-

(require 'cl-lib)
(require 'ert)
(require 'limen)
(require 'limen-hooks)
(require 'limen-test-helper)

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

(defun limen-hooks-tests--unchanged-line-p (text)
  "Return non-nil when TEXT is one unchanged line naming both reads.
The line names the snapshot read and the read that reaches Emacs (AD-14)."
  (and (stringp text)
       (string-prefix-p "Emacs context: unchanged" text)
       (not (string-search "\n" text))
       (string-search "`limen context`" text)
       (string-search "`limen context --section focus`" text)))

(ert-deftest limen-hooks-agent-for-matches-pane-then-session ()
  (let* ((socket (make-temp-file "limen-hooks-socket"))
         (agents `(((pane_id . "%1") (server_key . ,socket)
                    (agent_session . ((value . "s1"))))
                   ((pane_id . "%2") (server_key . ,socket)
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

(ert-deftest limen-hooks-compose-carries-context-through-the-hook-when-installed ()
  "A message to a provider with hooks installed goes without its context.
The hook carries the draft when the context is its rendering, and a
snapshot of the buffer sent from otherwise; the context is appended only
with hooks off, not installed, this Emacs not owning the runtime root, no
session answering for the pane, or nothing to snapshot."
  (let* ((root (file-truename (make-temp-file "limen-hooks-compose" t)))
         (limen-hooks-runtime-directory
          (file-name-as-directory (make-temp-file "limen-hooks-compose-runtime" t)))
         (limen-hooks-context-attached-only nil)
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
          (let ((limen-hooks-mode t))
            (should-not (limen-hooks--compose '("/s" . "t") "hi"
                                              "Emacs context\nfile: x.el:1:0"))
            (should-not (limen-hooks--queue-push session context root)))
          (should (limen-hooks--claim))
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
            ;; A pane's directory answers once a line drained from it.
            (should-not (limen-hooks--compose '("/s" . "t") "hi" "Emacs context\nother"))
            (limen-hooks--hear (limen-hooks--session-directory session) session)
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
      (limen-hooks--step-down)
      (delete-directory limen-hooks-runtime-directory t)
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

(ert-deftest limen-hooks-review-opens-nothing-for-a-replayed-edit ()
  "FR-6, AD-16, AC-6: an edit drained as replay opens no diff; the same
edit live does."
  (let* ((root (file-truename (make-temp-file "limen-hooks-review" t)))
         (inside (expand-file-name "edited.el" root))
         (limen-trail-mode nil)
         (limen-herdr-context-fields-functions nil)
         (limen-hooks--pending (make-hash-table :test #'eq))
         (limen-hooks--last (make-hash-table :test #'eq))
         (limen-hooks-review-edits t)
         (session (limen-open-session :provider 'claude :project-root root
                                      :location (cons (limen-server-key "/tmp/h.sock") "%7")))
         (reviewed nil)
         (limen-hooks-review-function (lambda (file) (push file reviewed))))
    (unwind-protect
        (cl-letf (((symbol-function 'run-at-time)
                   (lambda (_time _repeat function &rest arguments)
                     (apply function arguments)))
                  ((symbol-function 'limen-herdr-attached-p)
                   (lambda (_session) t)))
          (with-temp-file inside (insert "x\n"))
          (cl-flet ((edit (replay)
                      (limen-hooks--review-edit
                       "claude"
                       `((hook_event_name . "PostToolUse") (session_id . "agent-1")
                         (tool_name . "Edit") (tool_input . ((file_path . ,inside)))
                         (server . "/tmp/h.sock") (pane . "%7")
                         (ts . 1700000000) (replay . ,replay))
                       session (limen-hooks-tests--request root))))
            (edit t)
            (should-not reviewed)
            (edit nil)
            (should (equal reviewed (list inside)))))
      (limen-close-session session)
      (delete-directory root t))))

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

;;; No hook path waits on another process

(defvar herdr-agent--sessions)
(defvar herdr-socket-path)
(defvar herdr-session)
(defvar herdr-session-alist)
(defvar herdr-project-sessions)
(defvar herdr-state-file)
(defvar herdr--stored-assignments)
(defvar herdr--request-recording)
(defvar herdr-executable)
(defvar herdr-request-timeout)
(defvar herdr-status-refresh-delay)
(defvar herdr-status-input-settle)
(defvar memex-executable)
(defvar memex-rpc-timeout)
(defvar memex-view-session-id)
(defvar limen-herdr-name-timeout)
(defvar limen-herdr-auto-name-turns)
(defvar limen-inbox-attached-only)
(defvar limen-memex-live-delay)
(defvar limen-memex-live-visible-only)
(defvar native-comp-enable-subr-trampolines)
(defvar native-comp-eln-load-path)
(defvar native-compile-target-directory)
(declare-function herdr-socket-file "ext:herdr-core" ())
(declare-function herdr-status-mode "ext:herdr-status" ())
(declare-function memex-session-mode "ext:memex-view" ())

(defvar limen-hooks-tests--waits nil
  "Each waiting primitive reached, as (PRIMITIVE . CALLERS), newest first.")

(defun limen-hooks-tests--callers ()
  "Return the Limen, herdr and memex functions on the stack, innermost first."
  (let ((callers nil))
    (mapbacktrace
     (lambda (_evald function _args _flags)
       (when (and (symbolp function)
                  (string-match-p "\\`\\(?:limen\\|herdr\\|memex\\)-"
                                  (symbol-name function))
                  (not (string-prefix-p "limen-hooks-tests-" (symbol-name function))))
         (push function callers))))
    (nreverse callers)))

(defun limen-hooks-tests--record-wait (primitive)
  "Record that PRIMITIVE was reached, with its callers."
  (push (cons primitive (limen-hooks-tests--callers)) limen-hooks-tests--waits))

(defun limen-hooks-tests--install-trampolines (directory)
  "Route native-compiled callers of the stubbed primitives through their stubs.
Trampolines that have to be compiled are written under DIRECTORY."
  (when (native-comp-available-p)
    (let ((native-comp-enable-subr-trampolines t)
          (native-compile-target-directory nil)
          (native-comp-eln-load-path
           (list (file-name-as-directory directory)
                 (car (last native-comp-eln-load-path)))))
      (dolist (primitive '(call-process call-process-region accept-process-output))
        (funcall 'comp-subr-trampoline-install primitive)))))

(defun limen-hooks-tests--script (directory name body)
  "Write an executable shell script NAME in DIRECTORY running BODY."
  (let ((file (expand-file-name name directory)))
    (with-temp-file file (insert "#!/bin/sh\n" body "\n"))
    (set-file-modes file #o755)
    file))

(defconst limen-hooks-tests--pane "w1:p1"
  "The herdr pane the hooks run in.")

(defun limen-hooks-tests--agent (directory)
  "Return the agent herdr reports in the hook pane, working in DIRECTORY.
It goes by its harness's title, so auto-name takes it up."
  `((pane_id . ,limen-hooks-tests--pane) (terminal_id . "t1") (agent . "claude")
    (agent_status . "idle") (terminal_title_stripped . "Claude Code")
    (agent_session . ((agent . "claude") (kind . "id") (value . "agent-1")))
    (workspace_id . "w1") (tab_id . "tab1")
    (cwd . ,directory) (foreground_cwd . ,directory)))

(defun limen-hooks-tests--herdr-result (method agent)
  "Return what an answering herdr gives METHOD, with AGENT its only agent."
  (pcase method
    ("agent.list" `((agents . ,(vector agent))))
    ("agent.get" `((agent . ,agent)))
    ("pane.list" `((panes . [((pane_id . ,limen-hooks-tests--pane)
                              (workspace_id . "w1") (tab_id . "tab1"))])))
    ("session.snapshot"
     `((version . "1.2.3") (protocol . 21)
       (focused_pane_id . ,limen-hooks-tests--pane)
       (workspaces . [((workspace_id . "w1") (label . "proj"))])
       (tabs . [((tab_id . "tab1") (label . "main"))])
       (panes . [((pane_id . ,limen-hooks-tests--pane) (workspace_id . "w1"))])))
    ((or "agent.read" "pane.read")
     `((type . "pane_read")
       (read . ((pane_id . ,limen-hooks-tests--pane) (text . "❯")))))
    (_ '((ok . t)))))

(defun limen-hooks-tests--serve-herdr (socket agent methods)
  "Serve herdr's API on SOCKET with AGENT its only agent.
Every method asked is pushed onto the list in the car of METHODS.
An event subscription stays open and silent."
  (make-directory (file-name-directory socket) t)
  (make-network-process
   ;; Emacs's default listen backlog of 5 refuses a burst of subscribers.
   :name "limen-hooks-tests-herdr" :server 64 :family 'local :service socket
   :coding 'utf-8-unix :noquery t
   :sentinel (lambda (process _event)
               (unless (process-live-p process) (delete-process process)))
   :filter (lambda (client output)
             (dolist (line (split-string output "\n" t))
               (let* ((request (json-parse-string line :object-type 'alist))
                      (method (alist-get 'method request)))
                 (push method (car methods))
                 ;; A subscription is left unanswered: writing to one its
                 ;; owner already dropped would end a batch Emacs on SIGPIPE.
                 (unless (equal method "events.subscribe")
                   (process-send-string
                    client
                    (concat (json-serialize
                             `((id . ,(alist-get 'id request))
                               (result . ,(limen-hooks-tests--herdr-result method agent))))
                            "\n"))))))))

(defun limen-hooks-tests--event (event project pane fields)
  "Return the CLI request carrying hook EVENT from PANE, run in PROJECT.
FIELDS are the event's own payload fields."
  `((version . 1) (method . "hook") (provider . "claude")
    (session_base64 . "")
    (server_base64 . ,(base64-encode-string (herdr-socket-file) t))
    (pane_base64 . ,(base64-encode-string pane t))
    (payload_base64
     . ,(base64-encode-string
         (encode-coding-string
          (json-serialize `((hook_event_name . ,event) (session_id . "agent-1")
                            (cwd . ,project) ,@fields))
          'utf-8)
         t))))

(defun limen-hooks-tests--every-event (project)
  "Return a request for every event of docs/hook-payload.md, run in PROJECT."
  (let ((question '((questions . [((question . "Merge now?")
                                   (options . [((label . "yes")) ((label . "no"))]))])))
        (edit `((file_path . ,(expand-file-name "edited.el" project)))))
    (mapcar
     (pcase-lambda (`(,event . ,fields))
       (limen-hooks-tests--event event project limen-hooks-tests--pane fields))
     `(("SessionStart" (source . "startup") (model . "claude-opus-5")
        (context_tokens . 1200) (context_window . 200000))
       ("UserPromptSubmit" (prompt . "Fix the hook parser"))
       ("PreToolUse" (tool_name . "AskUserQuestion") (tool_input . ,question)
        (tool_use_id . "q1"))
       ("PostToolUse" (tool_name . "AskUserQuestion") (tool_input . ,question)
        (tool_use_id . "q1"))
       ("PostToolUse" (tool_name . "Edit") (tool_input . ,edit) (tool_use_id . "e1"))
       ("Stop" (stop_hook_active . :false) (last_assistant_message . "Fixed.")
        (context_tokens . 4800) (context_window . 200000))
       ("PostModelSwitch" (to_model . "claude-sonnet-5")
        (context_tokens . 4800) (context_window . 200000))
       ("SessionEnd" (reason . "exit"))))))

(defconst limen-hooks-tests--subscriber-modes
  '(limen-hooks-mode limen-inbox-mode limen-herd-mode limen-model-mode
                     limen-usage-mode limen-memex-live-mode limen-activity-mode
                     limen-herdr-auto-name-mode)
  "Every mode subscribing a feature to hook events.")

(defun limen-hooks-tests--require-subscribers ()
  "Load every subscriber and the live herdr and memex views.
Skip the calling test when one does not load, and fail it instead when
LIMEN_GUARDS_REQUIRED is set, as CI's guard run sets it."
  (let ((loaded (and (require 'herdr-status nil t)
                     (require 'herdr-herd nil t)
                     (require 'herdr-agent nil t)
                     (require 'memex-view nil t)
                     (require 'limen-inbox nil t)
                     (require 'limen-herd nil t)
                     (require 'limen-model nil t)
                     (require 'limen-usage nil t)
                     (require 'limen-memex nil t)
                     (require 'limen-activity nil t)
                     (require 'limen-herdr nil t))))
    (cond ((getenv "LIMEN_GUARDS_REQUIRED") (should loaded))
          ((not loaded) (ert-skip "herdr.el or memex.el is not on the load path")))))

(defun limen-hooks-tests--drive (pump seconds &optional done)
  "Run timers and process output through PUMP for SECONDS.
When DONE is non-nil, stop as soon as calling it returns non-nil."
  (let ((deadline (+ (float-time) seconds)))
    (while (and (< (float-time) deadline)
                (not (and done (funcall done))))
      (funcall pump nil 0.02))))

(defun limen-hooks-tests--patience (&rest behaviors)
  "Return the timeout in seconds for fakes that BEHAVIORS describe.
A fake that answers is waited on long enough to answer under load, any
other one long enough to have started."
  (if (memq 'answering behaviors) 5 2))

(defun limen-hooks-tests--run-subscribers (world done check)
  "Dispatch every hook event to every subscriber in WORLD, then call CHECK.
WORLD is a plist: :herdr is `answering' or `unreachable', :memex and
:claude are `answering', `silent' or `missing'.  The waiting primitives
record their callers in `limen-hooks-tests--waits' instead of running,
Magit's review is stubbed, and timers and process output run after the
events until DONE, called with what CHECK gets, returns non-nil, or for
at most 30 seconds.  CHECK is called with a plist of what the run left:
:messages, the text logged to *Messages*; :processes, :buffers and
:timers that outlived it; :herdr-methods, :memex-calls and :claude-calls,
what the fakes were asked; :reviews, the files given to review."
  (let* ((native-comp-enable-subr-trampolines nil)
         (temporary-file-directory "/tmp/")
         (home (file-name-as-directory (file-truename (make-temp-file "limen-guard" t))))
         (project (file-name-as-directory (expand-file-name "project" home)))
         (bin (expand-file-name "bin" home))
         (log (expand-file-name "calls.log" home))
         (git (file-name-directory (executable-find "git")))
         (process-environment
          (append (list (concat "XDG_CONFIG_HOME=" (expand-file-name "config" home))
                        (concat "CLAUDE_CONFIG_DIR=" (expand-file-name "claude" home))
                        (concat "CODEX_HOME=" (expand-file-name "codex" home))
                        (concat "PATH=" bin ":" git ":/usr/bin:/bin"))
                  process-environment))
         (exec-path (list bin git "/usr/bin" "/bin" exec-directory))
         (herdr-session 'shared)
         (herdr-socket-path nil)
         (herdr-session-alist nil)
         (herdr-project-sessions nil)
         (herdr-state-file (expand-file-name "absent.eld" home))
         (herdr--stored-assignments nil)
         (herdr-executable "herdr")
         (herdr-request-timeout (limen-hooks-tests--patience (plist-get world :herdr)))
         (herdr-status-refresh-delay 0)
         (herdr-status-input-settle 0)
         (memex-executable "memex")
         (memex-rpc-timeout (limen-hooks-tests--patience (plist-get world :memex)))
         (limen-herdr-name-timeout
          (limen-hooks-tests--patience (plist-get world :memex) (plist-get world :claude)))
         (limen-herdr-auto-name-turns 1)
         (limen-inbox-attached-only nil)
         (limen-memex-live-delay 0)
         (limen-memex-live-visible-only nil)
         (limen-hooks-review-edits t)
         (limen-hooks-review-attached-only nil)
         (limen-hooks-answer-unattached t)
         (limen-hooks-command "limen")
         (limen-hooks-event-functions nil)
         (limen-hooks--subscriptions nil)
         (limen-hooks--pending (make-hash-table :test #'eq))
         (limen-hooks--last (make-hash-table :test #'eq))
         (methods (list nil))
         (reviews nil)
         (agent (limen-hooks-tests--agent project))
         (limen-hooks-tests--waits nil)
         (idle (append timer-list timer-idle-list))
         (pump (symbol-function 'accept-process-output))
         (herdr-request (symbol-function 'herdr-request))
         (herdr-available (symbol-function 'herdr-available-p))
         (limen-hooks-review-function (lambda (file) (push file reviews)))
         server dashboard view)
    (make-directory project t)
    (make-directory bin t)
    (write-region "" nil (expand-file-name "edited.el" project) nil 'silent)
    (pcase-dolist (`(,name . ,behavior) `((memex . ,(plist-get world :memex))
                                          (claude . ,(plist-get world :claude))))
      (pcase behavior
        ('silent (limen-hooks-tests--script
                  bin (symbol-name name)
                  (format "echo %s \"$@\" >> %s\nexec /bin/sleep 600" name log)))
        ('answering
         (limen-hooks-tests--script
          bin (symbol-name name)
          (format "echo %s \"$@\" >> %s\ncat > /dev/null\n%s" name log
                  (if (eq name 'claude)
                      "echo '{\"structured_output\":{\"name\":\"Hook Parser\"}}'"
                    (concat
                     "case \"$1\" in\n"
                     "  rpc) echo '{\"protocol\":1,\"response\":{\"kind\":\"error\",\"message\":\"no such session\"}}' ;;\n"
                     "  *) echo '{\"total\":1}'\n"
                     "     echo '{\"record\":{\"role\":\"user\",\"text\":\"Fix the hook parser\",\"turn_id\":\"t1\"}}' ;;\n"
                     "esac")))))))
    (when (eq (plist-get world :herdr) 'answering)
      (limen-hooks-tests--script bin "herdr" "echo '{\"sessions\":[]}'")
      (setq server (limen-hooks-tests--serve-herdr (herdr-socket-file) agent methods)))
    (limen-hooks-tests--install-trampolines (expand-file-name "eln" home))
    (unwind-protect
        (cl-letf (((symbol-function 'accept-process-output)
                   (lambda (&rest _) (limen-hooks-tests--record-wait 'accept-process-output) nil))
                  ((symbol-function 'herdr--send-request)
                   (lambda (&rest _)
                     (limen-hooks-tests--record-wait 'herdr--send-request)
                     (signal 'herdr-error (list "herdr is not asked synchronously"))))
                  ((symbol-function 'herdr--read-line)
                   (lambda (&rest _) (limen-hooks-tests--record-wait 'herdr--read-line) nil))
                  ((symbol-function 'herdr--await)
                   (lambda (&rest _) (limen-hooks-tests--record-wait 'herdr--await) nil))
                  ((symbol-function 'call-process)
                   (lambda (&rest _) (limen-hooks-tests--record-wait 'call-process) 1))
                  ((symbol-function 'call-process-region)
                   (lambda (&rest _) (limen-hooks-tests--record-wait 'call-process-region) 1))
                  ((symbol-function 'process-file)
                   (lambda (&rest _) (limen-hooks-tests--record-wait 'process-file) 1))
                  ((symbol-function 'process-lines)
                   (lambda (&rest _) (limen-hooks-tests--record-wait 'process-lines) nil))
                  ((symbol-function 'shell-command-to-string)
                   (lambda (&rest _)
                     (limen-hooks-tests--record-wait 'shell-command-to-string) ""))
                  ((symbol-function 'herdr-request)
                   (lambda (&rest arguments)
                     (if herdr--request-recording
                         (apply herdr-request arguments)
                       (limen-hooks-tests--record-wait 'herdr-request)
                       (signal 'herdr-error (list "herdr is not asked synchronously")))))
                  ((symbol-function 'herdr-available-p)
                   (lambda ()
                     (if herdr--request-recording
                         (funcall herdr-available)
                       (limen-hooks-tests--record-wait 'herdr-available-p)
                       nil)))
                  ((symbol-function 'current-idle-time) (lambda () '(0 10 0 0))))
          (setq dashboard (generate-new-buffer "*herdr-status guard*"))
          (with-current-buffer dashboard (herdr-status-mode))
          (set-window-buffer (selected-window) dashboard)
          (setq view (generate-new-buffer "*memex guard*"))
          (with-current-buffer view
            (memex-session-mode)
            (setq-local memex-view-session-id "agent-1"))
          (dolist (mode limen-hooks-tests--subscriber-modes) (funcall mode 1))
          ;; Setup has settled once every timer it scheduled has run, but
          ;; the fallback tick, which repeats while subscriptions exist.
          (limen-hooks-tests--drive
           pump 30 (lambda ()
                     (seq-every-p (lambda (timer)
                                    (or (memq timer idle)
                                        (eq timer limen-hooks--tick-timer)))
                                  (append timer-list timer-idle-list))))
          (let ((processes (process-list))
                (buffers (buffer-list))
                (timers (append timer-list timer-idle-list))
                (logged (with-current-buffer (messages-buffer) (point-max)))
                (context (limen-make-request :interface 'cli :source 'cli
                                             :project-root project
                                             :frame (selected-frame)
                                             :window (selected-window))))
            (dolist (request (limen-hooks-tests--every-event project))
              (limen-hooks-output request context))
            (let ((left
                   (lambda ()
                     (list :messages (with-current-buffer (messages-buffer)
                                       (buffer-substring-no-properties logged (point-max)))
                           :processes (seq-remove
                                       (lambda (process)
                                         (or (memq process processes)
                                             (string-prefix-p "limen-hooks-tests-herdr"
                                                              (process-name process))))
                                       (process-list))
                           :buffers (seq-remove (lambda (buffer) (memq buffer buffers))
                                                (buffer-list))
                           :timers (seq-remove (lambda (timer) (memq timer timers))
                                               (append timer-list timer-idle-list))
                           :herdr-methods (car methods)
                           :memex-calls (limen-hooks-tests--logged log "memex")
                           :claude-calls (limen-hooks-tests--logged log "claude")
                           :reviews reviews))))
              (limen-hooks-tests--drive
               pump 30 (lambda () (funcall done (funcall left))))
              (funcall check (funcall left)))))
      (dolist (mode (reverse limen-hooks-tests--subscriber-modes))
        (ignore-errors (funcall mode -1)))
      (dolist (buffer (list dashboard view))
        (when (buffer-live-p buffer) (kill-buffer buffer)))
      (when server (delete-process server))
      (delete-directory home t))))

(defun limen-hooks-tests--logged (log program)
  "Return the argument lines PROGRAM wrote to LOG, oldest first."
  (when (file-exists-p log)
    (with-temp-buffer
      (insert-file-contents log)
      (seq-keep (lambda (line)
                  (when (string-prefix-p (concat program " ") line)
                    (substring line (1+ (length program)))))
                (split-string (buffer-string) "\n" t)))))

(defun limen-hooks-tests--unreached (left)
  "Return what the subscribers have not yet asked of an answering world.
LEFT is the plist `limen-hooks-tests--run-subscribers' checks."
  (let ((methods (plist-get left :herdr-methods))
        (memex (plist-get left :memex-calls)))
    (seq-keep
     (pcase-lambda (`(,what . ,reached)) (unless reached what))
     `((pane.report_metadata . ,(member "pane.report_metadata" methods))
       (agent.rename . ,(member "agent.rename" methods))
       (memex-rpc . ,(seq-some (lambda (call) (string-prefix-p "rpc" call)) memex))
       (memex-session
        . ,(seq-some (lambda (call) (string-prefix-p "session agent-1" call)) memex))
       (claude . ,(plist-get left :claude-calls))
       (review . ,(plist-get left :reviews))))))

(defun limen-hooks-tests--unsettled (world left)
  "Return what keeps a run in WORLD unsettled, as (WHAT . DETAIL) pairs.
LEFT is the plist `limen-hooks-tests--run-subscribers' checks.  A run
has settled once nothing it started is live and each silent fake was
called."
  (seq-filter #'cdr
              `((processes . ,(plist-get left :processes))
                (buffers . ,(plist-get left :buffers))
                (timers . ,(plist-get left :timers))
                (uncalled-memex . ,(and (eq (plist-get world :memex) 'silent)
                                        (null (plist-get left :memex-calls))))
                (uncalled-claude . ,(and (eq (plist-get world :claude) 'silent)
                                         (null (plist-get left :claude-calls)))))))

(ert-deftest limen-hooks-no-subscriber-waits-on-an-answering-world ()
  "Every hook event reaches every subscriber, and none waits on another process."
  (limen-hooks-tests--require-subscribers)
  (limen-hooks-tests--run-subscribers
   '(:herdr answering :memex answering :claude answering)
   (lambda (left) (null (limen-hooks-tests--unreached left)))
   (lambda (left)
     (should (equal (sort (delete-dups
                           (mapcar (lambda (request)
                                     (alist-get 'hook_event_name
                                                (json-parse-string
                                                 (decode-coding-string
                                                  (base64-decode-string
                                                   (alist-get 'payload_base64 request))
                                                  'utf-8)
                                                 :object-type 'alist)))
                                   (limen-hooks-tests--every-event "/tmp/")))
                          #'string<)
                    (sort (copy-sequence limen-hooks-event-names) #'string<)))
     (should (equal limen-hooks-tests--waits nil))
     (should (equal (limen-hooks-tests--unreached left) nil)))))

(ert-deftest limen-hooks-no-subscriber-waits-or-lingers-when-nothing-answers ()
  "Unreachable herdr, missing memex and silent memex or Claude are dropped quietly."
  (limen-hooks-tests--require-subscribers)
  (dolist (world '((:herdr unreachable :memex missing :claude missing)
                   (:herdr answering :memex silent :claude missing)
                   (:herdr answering :memex answering :claude silent)))
    (ert-info ((format "%S" world))
      (limen-hooks-tests--run-subscribers
       world
       (lambda (left) (null (limen-hooks-tests--unsettled world left)))
       (lambda (left)
         (should (equal limen-hooks-tests--waits nil))
         (should (equal (plist-get left :messages) ""))
         (should (equal (limen-hooks-tests--unsettled world left) nil)))))))

(ert-deftest limen-hooks-transport-declares-its-domain-signatures ()
  (should (custom-variable-p 'limen-hooks-runtime-directory))
  (should (equal (eval (car (get 'limen-hooks-runtime-directory 'standard-value)) t)
                 nil))
  (dolist (retired '(limen-hooks--directory limen-hooks--line limen-hooks--cursor
                                            limen-hooks--answered limen-hooks--generation
                                            limen-hooks--meta))
    (should-not (cl-find-class retired)))
  (pcase-dolist (`(,type ,constructor . ,slots)
                 '((limen-hooks-directory limen-hooks--make-directory
                                          name key path position version base blocks
                                          pending fingerprint)
                   (limen-hooks-event limen-hooks-event-create
                                      kind provider key ts delivery timing request)
                   (limen-hooks-cursor limen-hooks-cursor-create
                                       instance version shortened)))
    (should (fboundp constructor))
    (should (equal (seq-intersection
                    slots
                    (and (cl-find-class type)
                         (mapcar #'car (cl-struct-slot-info type))))
                   slots)))
  (should-not (seq-intersection
               (mapcar #'car (cl-struct-slot-info 'limen-hooks-cursor))
               '(form)))
  (let ((directory (limen-hooks--make-directory :path "/run/limen/sessions/s-a")))
    (should (equal (mapcar (lambda (name)
                             (limen-hooks--directory-file directory name))
                           '(log rotated-log offset cursor answers
                                 notices claimed payloads))
                   (mapcar (lambda (file)
                             (concat "/run/limen/sessions/s-a/" file))
                           '("events.log" "events.log.1" "offset" "cursor"
                             "answers" "notices" "claimed" "payloads")))))
  (should (equal (mapcar (lambda (name)
                           (cons name (and (fboundp name) (func-arity name))))
                         '(limen-hooks--runtime-root
                           limen-hooks--directory-key
                           limen-hooks--publish
                           limen-hooks--fingerprint
                           limen-hooks--drain
                           limen-hooks--drain-line
                           limen-hooks--rotate
                           limen-hooks-hold-notice
                           limen-hooks--reclaim-notices
                           limen-hooks--discover))
                 '((limen-hooks--runtime-root 0 . 0)
                   (limen-hooks--directory-key 3 . 3)
                   (limen-hooks--publish 1 . 1)
                   (limen-hooks--fingerprint 1 . 1)
                   (limen-hooks--drain 1 . 1)
                   (limen-hooks--drain-line 2 . 2)
                   (limen-hooks--rotate 1 . 1)
                   (limen-hooks-hold-notice 2 . 2)
                   (limen-hooks--reclaim-notices 1 . 1)
                   (limen-hooks--discover 0 . 0)))))

;;; Publishing answers

(defmacro limen-hooks-tests--with-runtime (&rest body)
  "Run BODY as the owner of a temporary runtime root bound to `root'.
Provider settings are redirected, `limen-hooks-mode' is on and the
inbox subscription keeps the root owned once the mode is off again."
  (declare (indent 0) (debug t))
  `(let ((root (file-name-as-directory
                (file-truename (make-temp-file "limen-hooks-runtime" t)))))
     (limen-hooks-tests--with-settings
       (let ((limen-hooks-runtime-directory root)
             (limen-hooks-review-edits nil)
             (limen-hooks-context-attached-only nil)
             (limen-hooks-context-repeat 3)
             (limen-herdr-context-fields-functions nil)
             (limen-trail-mode nil)
             (limen-hooks--pending (make-hash-table :test #'eq))
             (limen-hooks--last (make-hash-table :test #'eq))
             (limen-hooks--drafts (make-hash-table :test #'eq)))
         (unwind-protect
             (progn (limen-hooks-mode 1) ,@body)
           (limen-hooks-mode -1)
           (limen-hooks-unsubscribe "inbox")
           (delete-directory root t))))))

(defun limen-hooks-tests--answers (root)
  "Return the `answers' links under ROOT's session directories."
  (file-expand-wildcards (expand-file-name "sessions/*/answers" root)))

(defun limen-hooks-tests--generation (answers)
  "Return the name of the generation directory ANSWERS links to, or nil."
  (when-let* ((target (file-symlink-p answers)))
    (file-name-nondirectory (directory-file-name target))))

(defun limen-hooks-tests--meta (answers)
  "Return the `meta' lines of the generation behind ANSWERS as an alist."
  (with-temp-buffer
    (insert-file-contents (expand-file-name "meta" (file-truename answers)))
    (mapcar (lambda (line)
              (let ((at (string-search "=" line)))
                (cons (substring line 0 at)
                      (string-trim (substring line (1+ at)) "['\"]" "['\"]"))))
            (split-string (buffer-string) "\n" t))))

(defun limen-hooks-tests--body (answers name)
  "Return the JSON string body file NAME of the generation behind ANSWERS."
  (with-temp-buffer
    (insert-file-contents (expand-file-name name (file-truename answers)))
    (json-parse-string (concat "\"" (buffer-string) "\""))))

(defun limen-hooks-tests--files (root)
  "Return every file under ROOT with its modification time and size."
  (mapcar (lambda (file)
            (let ((attributes (file-attributes file)))
              (list file
                    (file-attribute-modification-time attributes)
                    (file-attribute-size attributes))))
          (directory-files-recursively root "" t)))

(ert-deftest limen-hooks-a-session-opens-with-a-published-generation ()
  "Opening a session publishes `answers.INSTANCE.SEQ/' behind `answers'.
Its `meta' names this Emacs and the hook's settings, its bodies carry
the block and the skill, and turning the mode off republishes it
without context."
  (limen-hooks-tests--with-runtime
    (let* ((project (file-truename (make-temp-file "limen-hooks-project" t)))
           (before (floor (float-time)))
           (session (limen-open-session :provider 'claude :project-root project)))
      (unwind-protect
          (let* ((links (limen-hooks-tests--answers root))
                 (answers (car links))
                 (generation (and answers (limen-hooks-tests--generation answers))))
            (should (= (length links) 1))
            (should generation)
            (let ((meta (limen-hooks-tests--meta answers))
                  (pid (number-to-string (emacs-pid))))
              (should (equal (assoc-default "pid" meta) pid))
              (should (string-prefix-p (concat pid "-") (assoc-default "instance" meta)))
              (should (string-match-p
                       (concat "\\`answers\\."
                               (regexp-quote (assoc-default "instance" meta))
                               "\\.[0-9]+\\'")
                       generation))
              (should (equal (file-symlink-p
                              (expand-file-name "owner" root))
                             (assoc-default "instance" meta)))
              (dolist (key '("start" "version" "base" "pending" "spill"))
                (should (assoc key meta)))
              (should (<= before
                          (string-to-number (assoc-default "published_at" meta))
                          (float-time)))
              (should (equal (assoc-default "context" meta) "yes"))
              (should (equal (assoc-default "repeat" meta) "3"))
              (should (equal (assoc-default "turn_claude" meta) "PostToolUse")))
            (should (string-prefix-p "Emacs context\n"
                                     (limen-hooks-tests--body answers "context")))
            (should (string-prefix-p "Emacs context: unchanged"
                                     (limen-hooks-tests--body answers "unchanged")))
            (should (string-prefix-p "# limen"
                                     (limen-hooks-tests--body answers "skill")))
            (limen-hooks-mode -1)
            (should-not (equal (limen-hooks-tests--generation answers) generation))
            (should (equal (assoc-default "context" (limen-hooks-tests--meta answers))
                           "no")))
        (limen-close-session session)
        (delete-directory project t)))))

(ert-deftest limen-hooks-republishes-in-the-command-that-changes-the-context ()
  "A buffer switch publishes a new generation when the command ends, at
the same version while the block stands; a pending context republishes
at once with a new version; a command changing nothing writes no file."
  (limen-hooks-tests--with-runtime
    (let* ((project (file-truename (make-temp-file "limen-hooks-project" t)))
           (session (limen-open-session :provider 'claude :project-root project))
           (other (get-buffer-create " *limen-hooks-tests-other*"))
           (shown (window-buffer (selected-window))))
      (unwind-protect
          (let* ((answers (car (limen-hooks-tests--answers root)))
                 (first (and answers (limen-hooks-tests--generation answers)))
                 (version (and first (assoc-default
                                      "version" (limen-hooks-tests--meta answers)))))
            (should first)
            (set-window-buffer (selected-window) other)
            (run-hooks 'post-command-hook)
            (let ((second (limen-hooks-tests--generation answers)))
              (should-not (equal second first))
              (should (equal (assoc-default "version" (limen-hooks-tests--meta answers))
                             version))
              (let ((files (limen-hooks-tests--files root)))
                (run-hooks 'post-command-hook)
                (should (equal (limen-hooks-tests--generation answers) second))
                (should (equal (limen-hooks-tests--files root) files)))
              (let ((meta (limen-hooks-tests--meta answers)))
                (should (limen-hooks--queue-push
                         session '((buffer . "*scratch*") (major_mode . "lisp-interaction-mode")
                                   (line . 1) (column . 0) (text . "hello"))
                         project))
                (should-not (equal (limen-hooks-tests--generation answers) second))
                (let ((pushed (limen-hooks-tests--meta answers)))
                  (should (> (string-to-number (assoc-default "version" pushed))
                             (string-to-number (assoc-default "version" meta))))
                  (should-not (equal (assoc-default "pending" pushed)
                                     (assoc-default "pending" meta))))
                (should (string-match-p
                         "^sent from: \\*scratch\\*:1:0$"
                         (limen-hooks-tests--body answers "context"))))))
        (set-window-buffer (selected-window) shown)
        (kill-buffer other)
        (limen-close-session session)
        (delete-directory project t)))))

(ert-deftest limen-hooks-typing-republishes-when-idle-and-a-switch-at-once ()
  "Typing in a traced buffer, which moves only its modification tick,
writes nothing while it lasts and leaves one idle timer pending; that
timer publishes the block the typing changed.  An idle render of an
unchanged block writes no file, and a buffer switch still publishes in
its command."
  (limen-hooks-tests--with-runtime
    (limen-hooks-tests--with-trail
      (let* ((project (file-truename (make-temp-file "limen-hooks-project" t)))
             (file (expand-file-name "a.txt" project))
             (other (expand-file-name "b.txt" project))
             (shown (window-buffer (selected-window)))
             (session (limen-open-session :provider 'claude :project-root project))
             (answers (car (limen-hooks-tests--answers root)))
             first buffers)
        (with-temp-file file (insert "hello world\nfoo\nbar\n"))
        (with-temp-file other (insert "other\n"))
        (unwind-protect
            (cl-flet* ((timers ()
                         ;; Copied, since a new timer is spliced into the live list.
                         (seq-filter (lambda (timer)
                                       (and (symbolp (timer--function timer))
                                            (string-prefix-p
                                             "limen-hooks-"
                                             (symbol-name (timer--function timer)))))
                                     (append timer-list timer-idle-list)))
                       (type (edit)
                         (with-current-buffer (car buffers) (funcall edit))
                         (run-hooks 'post-command-hook))
                       (append-text ()
                         (goto-char (point-max))
                         (insert "x")))
              (push (limen-hooks-tests--visit file 2) buffers)
              (run-hooks 'post-command-hook)
              (setq first (limen-hooks-tests--generation answers))
              (should (string-match-p "^trace: a\\.txt:2 "
                                      (limen-hooks-tests--body answers "context")))
              (let ((files (limen-hooks-tests--files root))
                    (before (timers)))
                (dotimes (_ 5) (type #'append-text))
                ;; The space before the traced line becomes a newline: the
                ;; trail's marker keeps its position and moves to line 3.
                (type (lambda () (goto-char 6) (delete-char 1) (insert "\n")))
                (dotimes (_ 5) (type #'append-text))
                (should (equal (limen-hooks-tests--generation answers) first))
                (should (equal (limen-hooks-tests--files root) files))
                (let ((scheduled (cl-set-difference (timers) before :test #'eq)))
                  (should (= (length scheduled) 1))
                  (should (memq (car scheduled) timer-idle-list))
                  (timer-event-handler (car scheduled))))
              (let ((second (limen-hooks-tests--generation answers)))
                (should-not (equal second first))
                (should (string-match-p "^trace: a\\.txt:3 "
                                        (limen-hooks-tests--body answers "context")))
                (let ((files (limen-hooks-tests--files root))
                      (before (timers)))
                  (type #'append-text)
                  (let ((scheduled (cl-set-difference (timers) before :test #'eq)))
                    (should (= (length scheduled) 1))
                    (timer-event-handler (car scheduled)))
                  (should (equal (limen-hooks-tests--generation answers) second))
                  (should (equal (limen-hooks-tests--files root) files))
                  (should-not (cl-set-difference (timers) before :test #'eq)))
                (push (limen-hooks-tests--visit other 1) buffers)
                (run-hooks 'post-command-hook)
                (should-not (equal (limen-hooks-tests--generation answers) second))
                (should (string-match-p "^trace: b\\.txt:1 "
                                        (limen-hooks-tests--body answers "context")))))
          (set-window-buffer (selected-window) shown)
          (dolist (buffer buffers)
            (with-current-buffer buffer (set-buffer-modified-p nil))
            (kill-buffer buffer))
          (limen-close-session session)
          (delete-directory project t))))))

(ert-deftest limen-hooks-typing-above-a-later-settled-point-waits-for-idle ()
  "Typing above a settled point further down a traced buffer shifts that
point's position on each keystroke, not its line: the keystrokes write
no generation and leave at most one limen-hooks timer pending."
  (limen-hooks-tests--with-runtime
    (limen-hooks-tests--with-trail
      (let* ((project (file-truename (make-temp-file "limen-hooks-project" t)))
             (file (expand-file-name "a.txt" project))
             (shown (window-buffer (selected-window)))
             (session (limen-open-session :provider 'claude :project-root project))
             (answers (car (limen-hooks-tests--answers root)))
             buffer)
        (with-temp-file file (dotimes (i 30) (insert (format "line %d\n" i))))
        (unwind-protect
            (cl-flet ((timers ()
                        ;; Copied, since a new timer is spliced into the live list.
                        (seq-filter (lambda (timer)
                                      (and (symbolp (timer--function timer))
                                           (string-prefix-p
                                            "limen-hooks-"
                                            (symbol-name (timer--function timer)))))
                                    (append timer-list timer-idle-list))))
              (setq buffer (limen-hooks-tests--visit file 20))
              (with-current-buffer buffer
                (goto-char (point-min))
                (forward-line 1)
                (limen-trail--settle))
              (run-hooks 'post-command-hook)
              (let ((first (limen-hooks-tests--generation answers))
                    (files (limen-hooks-tests--files root))
                    (before (timers)))
                (should first)
                (dotimes (_ 5)
                  (with-current-buffer buffer (insert "x"))
                  (run-hooks 'post-command-hook)
                  (should (equal (limen-hooks-tests--generation answers) first)))
                (should (equal (limen-hooks-tests--files root) files))
                (should (<= (length (cl-set-difference (timers) before :test #'eq))
                            1))))
          (set-window-buffer (selected-window) shown)
          (when buffer
            (with-current-buffer buffer (set-buffer-modified-p nil))
            (kill-buffer buffer))
          (limen-close-session session)
          (delete-directory project t))))))

(ert-deftest limen-hooks-the-published-spill-threshold-is-capped ()
  "A generation publishes `limen-hooks-spill-bytes' as its spill
threshold up to the cap of 64 KiB, which keeps an inline log line one
write."
  (limen-hooks-tests--with-runtime
    (let* ((project (file-truename (make-temp-file "limen-hooks-project" t)))
           (small (let ((limen-hooks-spill-bytes 4096))
                    (limen-open-session :provider 'claude :project-root project)))
           (large (let ((limen-hooks-spill-bytes 1048576))
                    (limen-open-session :provider 'claude :project-root project))))
      (unwind-protect
          (cl-flet ((spill (session)
                      (string-to-number
                       (assoc-default
                        "spill"
                        (limen-hooks-tests--meta
                         (limen-hooks--directory-file
                          (limen-hooks--session-directory session) 'answers))))))
            (should (= (spill small) 4096))
            (should (<= 1 (spill large) 65536)))
        (limen-close-session small)
        (limen-close-session large)
        (delete-directory project t)))))

(ert-deftest limen-hooks-a-later-session-in-the-pane-continues-its-versions ()
  "Closing a session keeps its pane directory's versions, so the next
session there publishes above the closed session's last version."
  (limen-hooks-tests--with-runtime
    (let* ((project (file-truename (make-temp-file "limen-hooks-project" t)))
           (location (cons (limen-server-key "/tmp/h.sock") "%7"))
           (first (limen-open-session :provider 'claude :project-root project
                                      :location location))
           second)
      (unwind-protect
          (let ((answers (car (limen-hooks-tests--answers root))))
            (should answers)
            (limen-hooks-tests--prompt-context
             root "HERDR_ENV=1" "HERDR_SOCKET_PATH=/tmp/h.sock" "HERDR_PANE_ID=%7")
            (limen-hooks--tick)
            (should (limen-hooks--queue-push
                     first '((buffer . "*scratch*") (major_mode . "lisp-interaction-mode")
                             (line . 1) (column . 0) (text . "hello"))
                     project))
            (let ((closed (string-to-number
                           (assoc-default "version" (limen-hooks-tests--meta answers)))))
              (limen-close-session first)
              (setq second (limen-open-session :provider 'claude :project-root project
                                               :location location))
              (should (> (string-to-number
                          (assoc-default "version" (limen-hooks-tests--meta answers)))
                         closed))))
        (limen-close-session first)
        (when second (limen-close-session second))
        (delete-directory project t)))))

(ert-deftest limen-hooks-only-the-owner-publishes-and-holds-notices ()
  "The owner holds notices in hold order beside its answers; once `owner'
names another instance, publishing, holding and queueing fall back, and
unsubscribing removes nothing."
  (limen-hooks-tests--with-runtime
    (let* ((project (file-truename (make-temp-file "limen-hooks-project" t)))
           (socket (expand-file-name "herdr.sock" project))
           (location (cons (limen-server-key socket) "%7"))
           (session (limen-open-session :provider 'claude :project-root project
                                        :location location))
           (target `((server_key . ,(car location)) (pane_id . "%7")
                     (agent_session . ((value . "agent-1")))))
           (owner (expand-file-name "owner" root))
           (late nil))
      (unwind-protect
          (let* ((answers (car (limen-hooks-tests--answers root)))
                 (directory (and answers (file-name-directory answers)))
                 (notices (lambda ()
                            (and directory
                                 (directory-files
                                  (expand-file-name "notices" directory) nil
                                  "\\`[^.]")))))
            (should answers)
            (should (limen-hooks-hold-notice target "herd: peira asked\nfor the plan"))
            (should (limen-hooks-hold-notice target "herd: gaia is done"))
            (let ((names (funcall notices)))
              (should (= (length names) 2))
              (dolist (name names)
                (should (string-match-p "\\`[0-9]+\\.[0-9]\\{10\\}\\'" name)))
              (should (equal (mapcar (lambda (name)
                                       (with-temp-buffer
                                         (insert-file-contents
                                          (expand-file-name name (expand-file-name
                                                                  "notices" directory)))
                                         (buffer-string)))
                                     (sort (copy-sequence names) #'string<))
                             '("herd: peira asked\\nfor the plan" "herd: gaia is done"))))
            (rename-file owner (concat owner ".aside"))
            (make-symbolic-link "99999-1" owner)
            (setq late (limen-open-session :provider 'claude :project-root project))
            (should (= (length (limen-hooks-tests--answers root)) 1))
            (should-not (limen-hooks-hold-notice target "herd: lost"))
            (should (= (length (funcall notices)) 2))
            (should-not (limen-hooks--queue-push session '((buffer . "*scratch*")) project))
            (limen-hooks-mode -1)
            (limen-hooks-unsubscribe "inbox")
            (should (equal (file-symlink-p owner) "99999-1"))
            (should (file-symlink-p answers))
            (should (= (length (funcall notices)) 2)))
        (when late (limen-close-session late))
        (limen-close-session session)
        (delete-directory project t)))))

(ert-deftest limen-hooks-a-notice-for-a-launched-agent-lands-in-its-session-directory ()
  "A launched agent keys its directory by its session even once Herdr
reports its pane, so a notice held for that pane reaches the directory
the session published."
  (limen-hooks-tests--with-runtime
    (let* ((project (file-truename (make-temp-file "limen-hooks-project" t)))
           (socket (expand-file-name "herdr.sock" project))
           (agent (list 'agent))
           (herdr-agent--sessions (make-hash-table :test #'eq))
           (limen-herdr-mcp nil)
           state pane session)
      (puthash agent agent herdr-agent--sessions)
      (cl-letf (((symbol-function 'herdr-agent-session-adapter-state)
                 (lambda (_agent) state))
                ((symbol-function 'herdr-agent-set-adapter-state)
                 (lambda (_agent value) (setq state value)))
                ((symbol-function 'herdr-agent-session-kind) (lambda (_agent) "claude"))
                ((symbol-function 'herdr-agent-session-project) (lambda (_agent) project))
                ((symbol-function 'herdr-agent-session-server) (lambda (_agent) socket))
                ((symbol-function 'herdr-agent-session-pane) (lambda (_agent) pane)))
        (unwind-protect
            (progn
              (limen-herdr--adapter agent :prepare)
              (setq session (limen-herdr-state-session state))
              (let ((directory (expand-file-name
                                (concat "sessions/"
                                        (limen-hooks--directory-key
                                         (limen-session-id session) nil nil))
                                root)))
                (should (file-symlink-p (expand-file-name "answers" directory)))
                (setq pane "%7")
                (limen-herdr--adapter agent :attached)
                (should (eq (limen-find-session-at (cons (limen-server-key socket) "%7"))
                            session))
                (should (limen-hooks-hold-notice
                         `((server_key . ,(limen-server-key socket)) (pane_id . "%7"))
                         "herd: gaia is done"))
                (should (= (length (directory-files (expand-file-name "notices" directory)
                                                    nil "\\`[^.]"))
                           1))
                (should (= (length (limen-hooks-tests--answers root)) 1))))
          (when session (limen-close-session session))
          (delete-directory project t))))))

(ert-deftest limen-hooks-the-published-context-names-the-origin-then-the-trace ()
  "The published `context' names where the sent context came from, then
the trail newest first within `limen-hooks-recent-limit', then the live
reads, and follows the trail as it moves; the `unchanged' body is one
line naming both reads (AD-14)."
  (limen-hooks-tests--with-runtime
    (limen-hooks-tests--with-trail
      (let* ((project (file-truename (make-temp-file "limen-hooks-project" t)))
             (files (mapcar (lambda (name)
                              (let ((file (expand-file-name name project)))
                                (with-temp-file file
                                  (insert "line 1\nline 2\nline 3\n"))
                                file))
                            '("a.el" "b.el" "c.el")))
             (session (limen-open-session :provider 'claude :project-root project))
             (answers (car (limen-hooks-tests--answers root)))
             buffers)
        (unwind-protect
            (progn
              (should answers)
              (setq buffers (cl-loop for file in files
                                     for line from 1
                                     collect (limen-hooks-tests--visit file line)))
              (should (limen-hooks--queue-push
                       session
                       `((path . ,(nth 2 files)) (line . 3) (column . 0)
                         (end_line . 3) (end_column . 6) (text . "line 3")
                         (major_mode . "emacs-lisp-mode"))
                       project))
              (should (equal (limen-hooks-tests--body answers "context")
                             (concat "Emacs context\n"
                                     "sent from: c.el:3:0\n"
                                     "trace: c.el:3 · b.el:2 · a.el:1 (newest first)\n"
                                     "live: `limen context` (snapshot), `limen context --section focus` (reaches Emacs)")))
              (should (limen-hooks-tests--unchanged-line-p
                       (limen-hooks-tests--body answers "unchanged")))
              (limen-hooks-tests--visit (nth 0 files) 1)
              (run-hooks 'post-command-hook)
              (should (equal (limen-hooks-tests--body answers "context")
                             (concat "Emacs context\n"
                                     "sent from: c.el:3:0\n"
                                     "trace: a.el:1 · c.el:3 · b.el:2 (newest first)\n"
                                     "live: `limen context` (snapshot), `limen context --section focus` (reaches Emacs)")))
              (let ((limen-hooks-recent-limit 1))
                (limen-hooks-tests--visit (nth 1 files) 2)
                (run-hooks 'post-command-hook)
                (should (string-match-p "^trace: b\\.el:2 (newest first)$"
                                        (limen-hooks-tests--body answers "context")))))
          (dolist (buffer buffers)
            (when (buffer-live-p buffer) (kill-buffer buffer)))
          (limen-close-session session)
          (delete-directory project t))))))

(ert-deftest limen-hooks-the-published-origin-names-where-point-stood-when-sent ()
  "A context sent from a buffer names where point stood, or the region it
quotes, fenced unless the message quotes it already.  Without one, a
selected terminal is named, this agent's own as such, and else nothing."
  (limen-hooks-tests--with-runtime
    (limen-hooks-tests--with-trail
      (let* ((project (file-truename (make-temp-file "limen-hooks-origin" t)))
             (file (expand-file-name "a.el" project))
             (limen-focus-terminal-modes '(limen-hooks-tests--terminal-mode))
             (terminal (generate-new-buffer "*herdr: agent*"))
             (own nil)
             (session (limen-open-session :provider 'claude :project-root project))
             (answers (car (limen-hooks-tests--answers root)))
             buffer)
        (unwind-protect
            (cl-letf (((symbol-function 'limen-herdr-terminal-buffer)
                       (lambda (_session) own)))
              (with-temp-file file (insert "line 1\nline 2\nline 3\n"))
              (with-current-buffer terminal (limen-hooks-tests--terminal-mode))
              (cl-flet ((published ()
                          (limen-hooks-tests--body answers "context"))
                        (show (shown)
                          (set-window-buffer (selected-window) shown)
                          (limen-trail--visit)
                          (run-hooks 'post-command-hook)
                          (limen-hooks-tests--body answers "context"))
                        (send (pending)
                          (should (limen-hooks--queue-push session pending project))
                          (limen-hooks-tests--body answers "context")))
                (setq buffer (limen-hooks-tests--visit file 1))
                (run-hooks 'post-command-hook)
                (should-not (string-search "sent from:" (published)))
                (let ((typed (show terminal)))
                  (should (string-match-p "^sent from: \\*herdr: agent\\*$" typed))
                  (should-not (string-search "trace: *herdr" typed)))
                (show buffer)
                (setq own terminal)
                (should (string-match-p "^sent from: \\*herdr: agent\\* (this agent)$"
                                        (show terminal)))
                (show buffer)
                (let ((sent (send `((path . ,file) (line . 2) (column . 0)
                                    (end_line . 2) (end_column . 6) (text . "line 2")
                                    (point_line . 2) (point_column . 3)))))
                  (should (string-match-p "^sent from: a\\.el:2:3$" sent))
                  (should-not (string-search "```" sent)))
                (let ((sent (send '((selected . t) (path . "/elsewhere/b.el")
                                    (line . 1) (column . 0) (end_line . 2) (end_column . 6)
                                    (text . "line 1\nline 2")))))
                  (should (string-match-p "^sent from: /elsewhere/b\\.el:1:0-2:6$" sent))
                  (should (string-suffix-p "\n\n```\nline 1\nline 2\n```" sent)))
                (let ((limen-hooks-selection-limit 9))
                  (should (string-suffix-p
                           "\n\n```\nline 1\nli\n```\n(4 more characters selected)"
                           (send '((selected . t) (path . "/elsewhere/b.el")
                                   (line . 1) (column . 0) (end_line . 2) (end_column . 6)
                                   (text . "line 1\nline 2"))))))
                (let ((sent (send '((quoted . t) (selected . t) (path . "/elsewhere/b.el")
                                    (line . 1) (column . 0) (end_line . 3) (end_column . 6)
                                    (text . "line 1\nline 2\nline 3")))))
                  (should (string-match-p "^sent from: /elsewhere/b\\.el:1:0-3:6$" sent))
                  (should-not (string-search "```" sent)))
                (should (string-match-p "^sent from: \\*notes\\*:4:2$"
                                        (send '((buffer . "*notes*") (line . 4) (column . 1)
                                                (point_line . 4) (point_column . 2)))))))
          (when (buffer-live-p buffer)
            (with-current-buffer buffer (set-buffer-modified-p nil))
            (kill-buffer buffer))
          (kill-buffer terminal)
          (limen-close-session session)
          (delete-directory project t))))))

(ert-deftest limen-hooks-an-adopted-agent-publishes-into-its-pane-directory ()
  "A session adopted in a Herdr pane publishes under that pane, where its
hook reads, and once a line from that pane drains, a context sent to it
lands there alone."
  (limen-hooks-tests--with-runtime
    (let* ((project (file-truename (make-temp-file "limen-hooks-project" t)))
           (session (limen-open-session :provider 'codex :project-root project
                                        :location (cons (limen-server-key "/tmp/h.sock")
                                                        "%7")))
           (answers (expand-file-name
                     "answers"
                     (limen-hooks-tests--session-path
                      root (limen-hooks--directory-key nil "/tmp/h.sock" "%7")))))
      (unwind-protect
          (progn
            (should (equal (limen-hooks-tests--answers root) (list answers)))
            (limen-hooks-tests--prompt-context
             root "HERDR_ENV=1" "HERDR_SOCKET_PATH=/tmp/h.sock" "HERDR_PANE_ID=%7")
            (limen-hooks--tick)
            (should (limen-hooks--queue-push
                     session '((buffer . "*scratch*") (major_mode . "lisp-interaction-mode")
                               (line . 1) (column . 0) (text . "hello"))
                     project))
            (should (string-match-p "^sent from: \\*scratch\\*:1:0$"
                                    (limen-hooks-tests--body answers "context")))
            (should (equal (limen-hooks-tests--answers root) (list answers))))
        (limen-close-session session)
        (delete-directory project t)))))

(ert-deftest limen-hooks-can-keep-context-to-the-agents-emacs-shows ()
  "Under `limen-hooks-context-attached-only' the generation of an agent
whose terminal Emacs does not show says context=no and still carries
the skill; once Emacs shows it, context=yes again."
  (limen-hooks-tests--with-runtime
    (let ((project (file-truename (make-temp-file "limen-hooks-gate" t)))
          (attached nil)
          session)
      (cl-letf (((symbol-function 'limen-herdr-attached-p) (lambda (_) attached)))
        (setq session (limen-open-session :provider 'claude :project-root project))
        (unwind-protect
            (let ((answers (car (limen-hooks-tests--answers root))))
              (cl-flet ((context ()
                          (run-hooks 'post-command-hook)
                          (assoc-default "context" (limen-hooks-tests--meta answers))))
                (should (equal (context) "yes"))
                (let ((limen-hooks-context-attached-only t))
                  (should (equal (context) "no"))
                  (should (string-prefix-p "# limen"
                                           (limen-hooks-tests--body answers "skill")))
                  (setq attached t)
                  (should (equal (context) "yes")))))
          (limen-close-session session)
          (delete-directory project t))))))

;;; Draining the logs

(defconst limen-hooks-tests--directory-name "s-bGltZW4tMQ.."
  "The directory of session `limen-1', per the shared vector.")

(defvar limen-hooks-tests--drained nil
  "Payloads the recording subscriber received, latest first.")

(defvar limen-hooks-tests--callbacks nil
  "How many events each timer callback drained, latest first.")

(defvar limen-hooks-tests--logged nil
  "Messages logged while they are recorded, latest first.")

(defun limen-hooks-tests--record (_provider payload _session _context)
  "Record PAYLOAD as drained."
  (push payload limen-hooks-tests--drained)
  nil)

(defun limen-hooks-tests--drained-numbers ()
  "Return the number `n' of each drained payload, in drain order."
  (mapcar (lambda (payload) (alist-get 'n payload))
          (reverse limen-hooks-tests--drained)))

(defun limen-hooks-tests--subscribe (&optional function)
  "Subscribe FUNCTION, else the recorder, making this Emacs own the root."
  (limen-hooks-subscribe "drain-test"
                         :events '(("UserPromptSubmit") ("Stop") ("SessionEnd"))
                         :function (or function #'limen-hooks-tests--record)))

(defmacro limen-hooks-tests--with-drain (&rest body)
  "Run BODY against a private runtime root bound to `root'.
Provider settings are redirected, nothing is subscribed and
`limen-hooks-mode' is off; the `drain-test' subscription is dropped
afterwards."
  (declare (indent 0) (debug t))
  `(let ((root (file-name-as-directory
                (file-truename (make-temp-file "limen-hooks-drain" t)))))
     (limen-hooks-tests--with-settings
       (let ((limen-hooks-runtime-directory root)
             (limen-hooks-mode nil)
             (limen-hooks--subscriptions nil)
             (limen-hooks--runtime nil)
             (limen-hooks-review-edits nil)
             (limen-hooks-answer-unattached nil)
             (limen-hooks-tests--drained nil))
         (unwind-protect
             (progn ,@body)
           (limen-hooks-unsubscribe "drain-test")
           (delete-directory root t))))))

(defun limen-hooks-tests--session-path (root &optional name)
  "Return the session directory NAME under ROOT, that of `limen-1' by default."
  (expand-file-name (or name limen-hooks-tests--directory-name)
                    (expand-file-name "sessions" root)))

(defun limen-hooks-tests--line (n ts)
  "Return the line `limen hook claude' appends for a Stop numbered N at TS.
The line names session `limen-1'."
  (concat (json-serialize
           `((version . 1) (method . "hook") (provider . "claude")
             (session_base64 . ,(base64-encode-string "limen-1" t))
             (server_base64 . "") (pane_base64 . "")
             (payload_base64
              . ,(base64-encode-string
                  (format "{\"hook_event_name\":\"Stop\",\"n\":%d}" n) t))
             (cwd_base64 . ,(base64-encode-string "/" t))
             (ts . ,ts) (answered . "- 0 none 0")))
          "\n"))

(defun limen-hooks-tests--append (file &rest lines)
  "Append LINES to FILE, creating it and its directory as a hook does."
  (make-directory (file-name-directory file) t)
  (let ((coding-system-for-write 'no-conversion))
    (write-region (apply #'concat lines) nil file t 'silent)))

(defun limen-hooks-tests--drain-requests (root cwd &rest requests)
  "Append REQUESTS, run in CWD now, to ROOT's `limen-1' log and drain it."
  (apply #'limen-hooks-tests--append
         (expand-file-name "events.log" (limen-hooks-tests--session-path root))
         (mapcar (lambda (request)
                   (concat (json-serialize
                            (append request
                                    `((cwd_base64 . ,(base64-encode-string cwd t))
                                      (ts . ,(floor (float-time)))
                                      (answered . "- 0 none 0"))))
                           "\n"))
                 requests))
  (limen-hooks--tick))

(defun limen-hooks-tests--text (file)
  "Return FILE's contents, or nil when it does not exist."
  (when (file-exists-p file)
    (with-temp-buffer
      (insert-file-contents-literally file)
      (buffer-string))))

(defun limen-hooks-tests--offset (directory)
  "Return DIRECTORY's `offset' line without its newline, or nil."
  (when-let* ((text (limen-hooks-tests--text (expand-file-name "offset" directory))))
    (string-trim-right text "\n")))

(defun limen-hooks-tests--size (file)
  "Return FILE's size in bytes, or nil when it does not exist."
  (file-attribute-size (file-attributes file)))

(defun limen-hooks-tests--age (seconds &rest files)
  "Set the modification time of FILES SECONDS into the past."
  (dolist (file files)
    (set-file-times file (time-subtract nil seconds))))

(defun limen-hooks-tests--hook (root payload &rest environment)
  "Run `limen hook claude' against ROOT on PAYLOAD with ENVIRONMENT added.
Return what it printed; it exits 0."
  (let ((input (make-temp-file "limen-hooks-payload" nil nil payload)))
    (unwind-protect
        (let ((process-environment
               (append environment
                       (list (concat "LIMEN_RUNTIME_DIR=" root)
                             "LIMEN_SESSION" "HERDR_ENV" "HERDR_SOCKET_PATH"
                             "HERDR_PANE_ID")
                       process-environment)))
          (with-temp-buffer
            (should (= (process-file
                        (expand-file-name "bin/limen"
                                          (file-name-directory
                                           (locate-library "limen-hooks")))
                        input t nil "hook" "claude")
                       0))
            (buffer-string)))
      (delete-file input))))

(defun limen-hooks-tests--await (count)
  "Run timers until COUNT events have drained or five seconds passed."
  (limen-hooks-tests--drive
   #'accept-process-output 5
   (lambda () (>= (length limen-hooks-tests--drained) count))))

(defun limen-hooks-tests--count-callback (handler timer)
  "Run HANDLER on TIMER and record how many events it drained."
  (let ((before (length limen-hooks-tests--drained)))
    (unwind-protect
        (funcall handler timer)
      (push (- (length limen-hooks-tests--drained) before)
            limen-hooks-tests--callbacks))))

(defun limen-hooks-tests--log (format &rest arguments)
  "Record the message FORMAT and ARGUMENTS make."
  (when format
    (push (apply #'format-message format arguments) limen-hooks-tests--logged)))

(ert-deftest limen-hooks-the-owner-keeps-draining-and-alive-while-subscribed ()
  "A subscription makes this Emacs own the root and write `draining' with
the log cap; each fallback tick rewrites `alive' with the time, and the
last unsubscription removes `draining', so hooks stop appending."
  (limen-hooks-tests--with-drain
    (let ((limen-hooks-log-cap 4096)
          (draining (expand-file-name "draining" root))
          (alive (expand-file-name "alive" root)))
      (limen-hooks-tests--subscribe)
      (should (equal (limen-hooks-tests--text draining) "4096\n"))
      (with-temp-file alive (insert "1700000000\n"))
      (let ((before (floor (float-time))))
        (limen-hooks--tick)
        (let ((text (limen-hooks-tests--text alive)))
          (should (string-match-p "\\`[0-9]+\n\\'" text))
          (should (<= before (string-to-number text) (float-time)))))
      (limen-hooks-unsubscribe "drain-test")
      (should-not (file-exists-p draining)))))

(ert-deftest limen-hooks-the-fallback-tick-drains-what-no-watch-reported ()
  "Lines hooks appended while nothing drained reach the subscriber once,
in log order, on the next fallback tick: with the pane's `server' and
`pane', the line's `ts' and the decoded payload, live since they came
after ownership; the offset then names `events.log' at its end."
  (limen-hooks-tests--with-drain
    (let ((socket "/tmp/limen-hooks-tests.sock")
          (directory (limen-hooks-tests--session-path root)))
      (limen-hooks-tests--subscribe)
      (let ((before (floor (float-time))))
        (dolist (n '(1 2 3))
          (limen-hooks-tests--hook
           root (format "{\"hook_event_name\":\"Stop\",\"n\":%d}" n)
           "LIMEN_SESSION=limen-1" "HERDR_ENV=1"
           (concat "HERDR_SOCKET_PATH=" socket) "HERDR_PANE_ID=%7"))
        (limen-hooks--tick)
        (should (equal (limen-hooks-tests--drained-numbers) '(1 2 3)))
        (dolist (payload limen-hooks-tests--drained)
          (should (equal (alist-get 'hook_event_name payload) "Stop"))
          (should (equal (alist-get 'server payload) socket))
          (should (equal (alist-get 'pane payload) "%7"))
          (should (integerp (alist-get 'ts payload)))
          (should (<= before (alist-get 'ts payload) (float-time)))
          (should-not (alist-get 'replay payload)))
        (should (equal (limen-hooks-tests--offset directory)
                       (format "events.log %d"
                               (limen-hooks-tests--size
                                (expand-file-name "events.log" directory)))))
        (limen-hooks--tick)
        (should (equal (limen-hooks-tests--drained-numbers) '(1 2 3)))))))

(ert-deftest limen-hooks-the-drain-saves-its-offset-after-each-line ()
  "Each subscriber call sees the offset saved past every earlier line, so
a drain cut short resumes at the line it was running."
  (limen-hooks-tests--with-drain
    (let* ((directory (limen-hooks-tests--session-path root))
           (now (floor (float-time)))
           (lines (mapcar (lambda (n) (limen-hooks-tests--line n now)) '(1 2 3)))
           (seen nil))
      (limen-hooks-tests--subscribe
       (lambda (_provider payload _session _context)
         (push (cons (alist-get 'n payload) (limen-hooks-tests--offset directory)) seen)
         nil))
      (apply #'limen-hooks-tests--append (expand-file-name "events.log" directory) lines)
      (limen-hooks--tick)
      (should (equal (mapcar #'car (reverse seen)) '(1 2 3)))
      (should (equal (cdr (assq 2 seen))
                     (format "events.log %d" (string-bytes (nth 0 lines)))))
      (should (equal (cdr (assq 3 seen))
                     (format "events.log %d" (+ (string-bytes (nth 0 lines))
                                                (string-bytes (nth 1 lines))))))
      (should (equal (limen-hooks-tests--offset directory)
                     (format "events.log %d" (apply #'+ (mapcar #'string-bytes lines))))))))

(ert-deftest limen-hooks-a-backlog-from-before-ownership-drains-as-replay-in-batches ()
  "Lines stamped before this Emacs became owner reach the subscriber with
`replay' set; no callback drains more than `limen-hooks-drain-batch'
lines, the rest following on zero-delay timers, and the offset ends at
the log's end."
  (limen-hooks-tests--with-drain
    (let* ((limen-hooks-drain-batch 3)
           (limen-hooks-drain-interval 60)
           (directory (limen-hooks-tests--session-path root))
           (log (expand-file-name "events.log" directory))
           (limen-hooks-tests--callbacks nil))
      (apply #'limen-hooks-tests--append log
             (mapcar (lambda (n) (limen-hooks-tests--line n 1700000000))
                     (number-sequence 1 7)))
      (limen-hooks-tests--subscribe)
      (push (length limen-hooks-tests--drained) limen-hooks-tests--callbacks)
      (advice-add 'timer-event-handler :around #'limen-hooks-tests--count-callback)
      (unwind-protect
          (limen-hooks-tests--await 7)
        (advice-remove 'timer-event-handler #'limen-hooks-tests--count-callback))
      (should (equal (limen-hooks-tests--drained-numbers) (number-sequence 1 7)))
      (dolist (payload limen-hooks-tests--drained)
        (should (eq (alist-get 'replay payload) t)))
      (should (<= (apply #'max limen-hooks-tests--callbacks) 3))
      (should (equal (limen-hooks-tests--offset directory)
                     (format "events.log %d" (limen-hooks-tests--size log)))))))

(ert-deftest limen-hooks-the-fallback-tick-takes-up-a-pane-started-after-ownership ()
  "A pane no session answers, started after this Emacs became owner and
missed by the `sessions/' watch, drains live on the next fallback tick,
and no answers are published for it."
  (limen-hooks-tests--with-runtime
    (let* ((limen-hooks-tests--drained nil)
           (herdr (file-name-as-directory
                   (file-truename (make-temp-file "limen-hooks-herdr" t))))
           (socket (expand-file-name "h.sock" herdr))
           (directory (limen-hooks-tests--session-path
                       root (limen-hooks--directory-key nil socket "%7"))))
      (unwind-protect
          (progn
            (limen-hooks-tests--subscribe)
            (limen-hooks-tests--hook
             root "{\"hook_event_name\":\"UserPromptSubmit\",\"prompt\":\"hi\",\"n\":1}"
             "HERDR_ENV=1" (concat "HERDR_SOCKET_PATH=" socket) "HERDR_PANE_ID=%7")
            (limen-hooks--tick)
            (should (equal (limen-hooks-tests--drained-numbers) '(1)))
            (let ((payload (car limen-hooks-tests--drained)))
              (should (equal (alist-get 'server payload) socket))
              (should (equal (alist-get 'pane payload) "%7"))
              (should-not (alist-get 'replay payload)))
            (should-not (file-symlink-p (expand-file-name "answers" directory)))
            (should-not (directory-files directory nil limen-hooks-wire-generation-regexp)))
        (limen-hooks-unsubscribe "drain-test")
        (delete-directory herdr t)))))

(ert-deftest limen-hooks-the-watches-drain-a-new-directory-and-each-append ()
  "The owner watches `sessions/' and each current `events.log': a
directory the first watch reports is taken up, and an append the second
reports drains without waiting for the fallback tick."
  (limen-hooks-tests--with-drain
    (let* ((limen-hooks-drain-interval 60)
           (sessions (expand-file-name "sessions" root))
           (directory (limen-hooks-tests--session-path root))
           (log (expand-file-name "events.log" directory))
           (watches nil))
      (cl-letf (((symbol-function 'file-notify-add-watch)
                 (lambda (file _flags callback)
                   (let ((descriptor (list 'watch file)))
                     (push (list (directory-file-name (expand-file-name file))
                                 descriptor callback)
                           watches)
                     descriptor)))
                ((symbol-function 'file-notify-rm-watch) #'ignore)
                ((symbol-function 'file-notify-valid-p) (lambda (_descriptor) t)))
        (cl-flet ((fire (watched action file)
                    (pcase-let ((`(,_ ,descriptor ,callback) (assoc watched watches)))
                      (should callback)
                      (funcall callback (list descriptor action file)))))
          (limen-hooks-tests--subscribe)
          (should (assoc sessions watches))
          (limen-hooks-tests--hook root "{\"hook_event_name\":\"Stop\",\"n\":1}"
                                   "LIMEN_SESSION=limen-1")
          (fire sessions 'created directory)
          (should (assoc log watches))
          (fire log 'changed log)
          (should (equal (limen-hooks-tests--drained-numbers) '(1)))
          (limen-hooks-tests--hook root "{\"hook_event_name\":\"Stop\",\"n\":2}"
                                   "LIMEN_SESSION=limen-1")
          (fire log 'changed log)
          (should (equal (limen-hooks-tests--drained-numbers) '(1 2))))))))

(ert-deftest limen-hooks-a-drain-never-reenters ()
  "A subscriber that runs the fallback tick from inside the drain sees no
line twice and none out of order."
  (limen-hooks-tests--with-drain
    (let ((directory (limen-hooks-tests--session-path root))
          (now (floor (float-time)))
          (seen nil))
      (limen-hooks-tests--subscribe
       (lambda (_provider payload _session _context)
         (push (alist-get 'n payload) seen)
         (when (= (length seen) 1)
           (limen-hooks--tick))
         nil))
      (limen-hooks-tests--append (expand-file-name "events.log" directory)
                                 (limen-hooks-tests--line 1 now)
                                 (limen-hooks-tests--line 2 now)
                                 (limen-hooks-tests--line 3 now))
      (limen-hooks--tick)
      (limen-hooks-tests--drive #'accept-process-output 0.5)
      (should (equal (reverse seen) '(1 2 3))))))

(ert-deftest limen-hooks-the-drain-logs-and-skips-what-it-cannot-deliver ()
  "A line that is no JSON object, one whose payload file is gone, one
whose `ts' is no integer and one the subscriber signals on are each
logged once and passed, and the lines after them drain."
  (limen-hooks-tests--with-drain
    (let* ((directory (limen-hooks-tests--session-path root))
           (log (expand-file-name "events.log" directory))
           (now (floor (float-time)))
           (attempts 0)
           (limen-hooks-tests--logged nil))
      (limen-hooks-tests--subscribe
       (lambda (provider payload session context)
         (when (eql (alist-get 'n payload) 2)
           (cl-incf attempts)
           (error "Subscriber failed on purpose"))
         (limen-hooks-tests--record provider payload session context)))
      (limen-hooks-tests--append
       log
       (limen-hooks-tests--line 1 now)
       "{\"version\":1,\"method\":\"hook\",\"provider\":\"claude\"\n"
       (format (concat "{\"version\":1,\"method\":\"hook\",\"provider\":\"claude\","
                       "\"session_base64\":\"bGltZW4tMQ==\",\"server_base64\":\"\","
                       "\"pane_base64\":\"\",\"payload_file\":\"payloads/missing\","
                       "\"cwd_base64\":\"Lw==\",\"ts\":%d,\"answered\":\"- 0 none 0\"}\n")
               now)
       (replace-regexp-in-string "\"ts\":[0-9]+" "\"ts\":\"soon\""
                                 (limen-hooks-tests--line 4 now))
       (limen-hooks-tests--line 2 now)
       (limen-hooks-tests--line 3 now))
      (advice-add 'message :before #'limen-hooks-tests--log)
      (unwind-protect
          (progn
            (limen-hooks--tick)
            (should (equal (limen-hooks-tests--drained-numbers) '(1 3)))
            (should (= attempts 1))
            (should (= (length limen-hooks-tests--logged) 4))
            (limen-hooks--tick))
        (advice-remove 'message #'limen-hooks-tests--log))
      (should (equal (limen-hooks-tests--drained-numbers) '(1 3)))
      (should (= attempts 1))
      (should (= (length limen-hooks-tests--logged) 4))
      (should (equal (limen-hooks-tests--offset directory)
                     (format "events.log %d" (limen-hooks-tests--size log)))))))

(ert-deftest limen-hooks-a-spilled-payload-reaches-the-subscriber-and-goes ()
  "A payload the hook spilled to `payloads/' reaches the subscriber
decoded as if the line carried it, and its file is deleted."
  (limen-hooks-tests--with-drain
    (let* ((directory (limen-hooks-tests--session-path root))
           (payloads (expand-file-name "payloads" directory))
           (blob (make-string 70000 ?a)))
      (limen-hooks-tests--subscribe)
      (limen-hooks-tests--hook
       root (format "{\"hook_event_name\":\"Stop\",\"n\":1,\"blob\":\"%s\"}" blob)
       "LIMEN_SESSION=limen-1")
      (should (file-directory-p payloads))
      (should (= (length (directory-files payloads nil "\\`[^.]")) 1))
      (limen-hooks--tick)
      (should (equal (limen-hooks-tests--drained-numbers) '(1)))
      (should (equal (alist-get 'blob (car limen-hooks-tests--drained)) blob))
      (should-not (directory-files payloads nil "\\`[^.]")))))

(ert-deftest limen-hooks-a-drained-log-rotates-and-its-late-lines-drain-first ()
  "A drained `events.log' above 1 MiB, idle for an hour, is renamed to
`events.log.1' behind an offset naming both files and a new empty log;
a line a hook appended to the old file after the rename drains before
the new log's line, and `.1' stays while the hook timeout since the
rotation has not passed."
  (limen-hooks-tests--with-drain
    (let* ((directory (limen-hooks-tests--session-path root))
           (log (expand-file-name "events.log" directory))
           (rotated (expand-file-name "events.log.1" directory))
           (size (* 2 1024 1024)))
      (limen-hooks-tests--append
       log (apply #'concat (make-list 2048 (concat (make-string 1023 ?x) "\n"))))
      (with-temp-file (expand-file-name "offset" directory)
        (insert (format "events.log %d\n" size)))
      (limen-hooks-tests--age 3600 log)
      (let ((before (floor (float-time))))
        (limen-hooks-tests--subscribe)
        (limen-hooks--tick)
        (should (equal (limen-hooks-tests--size rotated) size))
        (should (equal (limen-hooks-tests--size log) 0))
        (should-not limen-hooks-tests--drained)
        (let ((offset (limen-hooks-tests--offset directory)))
          (should (and offset
                       (string-match (format "\\`events\\.log\\.1 %d \\([0-9]+\\) events\\.log 0\\'"
                                             size)
                                     offset)))
          (let ((rotated-at (string-to-number (match-string 1 offset)))
                (late (limen-hooks-tests--line 1 (floor (float-time)))))
            (should (<= before rotated-at (float-time)))
            (limen-hooks-tests--append rotated late)
            (limen-hooks-tests--hook root "{\"hook_event_name\":\"Stop\",\"n\":2}"
                                     "LIMEN_SESSION=limen-1")
            (limen-hooks--tick)
            (should (equal (limen-hooks-tests--drained-numbers) '(1 2)))
            (should (file-exists-p rotated))
            (should (equal (limen-hooks-tests--offset directory)
                           (format "events.log.1 %d %d events.log %d"
                                   (+ size (string-bytes late)) rotated-at
                                   (limen-hooks-tests--size log))))))))))

(ert-deftest limen-hooks-a-rotation-cut-short-before-its-rename-reads-the-log-on ()
  "An offset naming an `events.log.1' that does not exist, as a crash
between saving it and the rename leaves it, reads `events.log' from the
saved offset, so no line drains twice."
  (limen-hooks-tests--with-drain
    (let* ((directory (limen-hooks-tests--session-path root))
           (log (expand-file-name "events.log" directory))
           (old (- (floor (float-time)) 3600))
           (drained (concat (limen-hooks-tests--line 1 old)
                            (limen-hooks-tests--line 2 old))))
      (limen-hooks-tests--append log drained
                                 (limen-hooks-tests--line 3 (floor (float-time))))
      (with-temp-file (expand-file-name "offset" directory)
        (insert (format "events.log.1 %d %d events.log 0\n" (string-bytes drained) old)))
      (limen-hooks-tests--subscribe)
      (limen-hooks--tick)
      (should (equal (limen-hooks-tests--drained-numbers) '(3)))
      (should (equal (limen-hooks-tests--offset directory)
                     (format "events.log %d" (limen-hooks-tests--size log)))))))

(ert-deftest limen-hooks-a-rotation-cut-short-after-its-rename-drains-the-old-log-first ()
  "After a crash between the rename and creating the new log, the drain
reads the rest of `events.log.1' before the `events.log' a hook's append
created, and retires `.1' since the hook timeout has passed since both
the rotation and its last write."
  (limen-hooks-tests--with-drain
    (let* ((directory (limen-hooks-tests--session-path root))
           (log (expand-file-name "events.log" directory))
           (rotated (expand-file-name "events.log.1" directory))
           (old (- (floor (float-time)) 3600))
           (first (limen-hooks-tests--line 1 old)))
      (limen-hooks-tests--append rotated first (limen-hooks-tests--line 2 old))
      (limen-hooks-tests--age 3600 rotated)
      (limen-hooks-tests--append log (limen-hooks-tests--line 3 (floor (float-time))))
      (with-temp-file (expand-file-name "offset" directory)
        (insert (format "events.log.1 %d %d events.log 0\n" (string-bytes first) old)))
      (limen-hooks-tests--subscribe)
      (limen-hooks--tick)
      (should (equal (limen-hooks-tests--drained-numbers) '(2 3)))
      (should-not (file-exists-p rotated))
      (should (equal (limen-hooks-tests--offset directory)
                     (format "events.log %d" (limen-hooks-tests--size log))))
      (limen-hooks--tick)
      (should (equal (limen-hooks-tests--drained-numbers) '(2 3))))))

(ert-deftest limen-hooks-the-owner-returns-stale-claims-to-notices ()
  "A notice whose claim is older than the hook timeout goes back to
`notices/' under its own name, so a later hook prints it; a fresh claim
stays with the hook that made it."
  (limen-hooks-tests--with-drain
    (let* ((directory (limen-hooks-tests--session-path root))
           (claimed (expand-file-name "claimed" directory))
           (notices (expand-file-name "notices" directory))
           (now (floor (float-time)))
           (fresh (format "1700000000.0000000002.78.%d" now)))
      (limen-hooks-tests--subscribe)
      (limen-hooks-tests--append (expand-file-name "events.log" directory))
      (make-directory claimed)
      (with-temp-file (expand-file-name (format "1700000000.0000000001.77.%d" (- now 60))
                                        claimed)
        (insert "herd: stale"))
      (with-temp-file (expand-file-name fresh claimed)
        (insert "herd: fresh"))
      (limen-hooks--tick)
      (should (file-directory-p notices))
      (should (equal (directory-files notices nil "\\`[^.]") '("1700000000.0000000001")))
      (should (equal (limen-hooks-tests--text
                      (expand-file-name "1700000000.0000000001" notices))
                     "herd: stale"))
      (should (equal (directory-files claimed nil "\\`[^.]") (list fresh))))))

(ert-deftest limen-hooks-an-idle-directory-retires-through-retired ()
  "A drained directory without answers idle past
`limen-hooks-idle-directory-age' is renamed to `retired/KEY.EPOCH', and
a late line still drains from it while the hook timeout since the rename
has not passed; a tombstone past it is drained to its end and deleted."
  (limen-hooks-tests--with-drain
    (let* ((limen-hooks-idle-directory-age 60)
           (directory (limen-hooks-tests--session-path root))
           (log (expand-file-name "events.log" directory))
           (offset (expand-file-name "offset" directory))
           (now (floor (float-time)))
           (retired (expand-file-name "retired" root))
           (stale (expand-file-name (format "s-b3RoZXI..%d" (- now 3600)) retired))
           (first (limen-hooks-tests--line 1 (- now 3600))))
      (limen-hooks-tests--append log first)
      (with-temp-file offset (insert (format "events.log %d\n" (string-bytes first))))
      (limen-hooks-tests--append (expand-file-name "events.log" stale)
                                 (limen-hooks-tests--line 3 (- now 3600)))
      (limen-hooks-tests--age 3600 log offset directory
                              (expand-file-name "events.log" stale) stale)
      (limen-hooks-tests--subscribe)
      (limen-hooks--tick)
      (should-not (file-exists-p directory))
      (should-not (file-exists-p stale))
      (should (equal (limen-hooks-tests--drained-numbers) '(3)))
      (let ((tombstones (and (file-directory-p retired)
                             (directory-files retired nil
                                              "\\`s-bGltZW4tMQ\\.\\.\\.[0-9]+\\'"))))
        (should (= (length tombstones) 1))
        (should (<= now
                    (string-to-number (substring (car tombstones)
                                                 (length "s-bGltZW4tMQ...")))
                    (float-time)))
        (let ((tombstone (expand-file-name (car tombstones) retired)))
          (limen-hooks-tests--append (expand-file-name "events.log" tombstone)
                                     (limen-hooks-tests--line 2 (floor (float-time))))
          (limen-hooks--tick)
          (should (equal (limen-hooks-tests--drained-numbers) '(3 2)))
          (should (file-directory-p tombstone)))))))

(ert-deftest limen-hooks-a-directory-another-instance-answered-retires ()
  "An `answers' link to another instance's generation counts as no
answers: taking the directory up removes the link, and the directory
retires once idle past `limen-hooks-idle-directory-age', while an open
session's directory, as idle, keeps its own."
  (limen-hooks-tests--with-runtime
    (let* ((limen-hooks-idle-directory-age 60)
           (project (file-truename (make-temp-file "limen-hooks-project" t)))
           (session (limen-open-session :provider 'claude :project-root project))
           (own (limen-hooks-directory-path (limen-hooks--session-directory session)))
           (dead (limen-hooks-tests--session-path root "s-ZGVhZA.."))
           (answers (expand-file-name "answers" dead)))
      (unwind-protect
          (progn
            (make-directory (expand-file-name "answers.99999-1000.4" dead) t)
            (make-symbolic-link "answers.99999-1000.4" answers)
            (limen-hooks-tests--age 3600 own dead)
            (limen-hooks--tick)
            (should-not (file-symlink-p answers))
            (when (file-directory-p dead)
              (limen-hooks-tests--age 3600 dead)
              (limen-hooks--tick))
            (should-not (file-exists-p dead))
            (should (directory-files (expand-file-name "retired" root) nil
                                     "\\`s-ZGVhZA\\.\\.\\.[0-9]+\\'"))
            (should (file-directory-p own))
            (should (file-symlink-p (expand-file-name "answers" own))))
        (limen-close-session session)
        (delete-directory project t)))))

(ert-deftest limen-hooks-closing-a-session-removes-its-answers-and-keeps-draining ()
  "Closing a session removes its `answers' at once, while its directory
stays and its later lines, `SessionEnd' among them, still drain."
  (limen-hooks-tests--with-runtime
    (let* ((limen-hooks-tests--drained nil)
           (project (file-truename (make-temp-file "limen-hooks-project" t)))
           (session (limen-open-session :provider 'claude :project-root project))
           (id (limen-session-id session))
           (directory (limen-hooks-tests--session-path
                       root (limen-hooks--directory-key id nil nil)))
           (answers (expand-file-name "answers" directory)))
      (unwind-protect
          (progn
            (limen-hooks-tests--subscribe)
            (should (file-symlink-p answers))
            (limen-close-session session)
            (should-not (file-symlink-p answers))
            (should (file-directory-p directory))
            (limen-hooks-tests--hook root "{\"hook_event_name\":\"SessionEnd\",\"n\":1}"
                                     (concat "LIMEN_SESSION=" id))
            (limen-hooks--tick)
            (should (equal (limen-hooks-tests--drained-numbers) '(1)))
            (should (equal (alist-get 'hook_event_name (car limen-hooks-tests--drained))
                           "SessionEnd"))
            (should-not (file-symlink-p answers)))
        (limen-hooks-unsubscribe "drain-test")
        (limen-close-session session)
        (delete-directory project t)))))

(ert-deftest limen-hooks-an-owner-again-drains-on-from-the-saved-offset ()
  "An Emacs that owns the root again stands each directory where its
`offset' says: once another owner drained and rotated the log, each line
appended after that rotation drains exactly once."
  (limen-hooks-tests--with-drain
    (let* ((directory (limen-hooks-tests--session-path root))
           (log (expand-file-name "events.log" directory))
           (rotated (expand-file-name "events.log.1" directory))
           (now (floor (float-time))))
      (limen-hooks-tests--append log
                                 (limen-hooks-tests--line 1 now)
                                 (limen-hooks-tests--line 2 now))
      (limen-hooks-tests--subscribe)
      (limen-hooks--tick)
      (limen-hooks-unsubscribe "drain-test")
      (limen-hooks-tests--append log (limen-hooks-tests--line 3 now))
      (rename-file log rotated)
      (delete-file rotated)
      (with-temp-file (expand-file-name "offset" directory)
        (insert "events.log 0\n"))
      (limen-hooks-tests--append log
                                 (limen-hooks-tests--line 4 now)
                                 (limen-hooks-tests--line 5 now))
      (setq limen-hooks-tests--drained nil)
      (limen-hooks-tests--subscribe)
      (limen-hooks--tick)
      (limen-hooks-tests--append log (limen-hooks-tests--line 6 now))
      (limen-hooks--tick)
      (should (equal (limen-hooks-tests--drained-numbers) '(4 5 6))))))

(ert-deftest limen-hooks-a-line-whose-directory-is-gone-reaches-the-subscriber ()
  "A drained line whose working directory was removed since its hook ran,
a removed worktree, still reaches the subscriber."
  (limen-hooks-tests--with-drain
    (let ((log (expand-file-name "events.log" (limen-hooks-tests--session-path root)))
          (request (json-parse-string (limen-hooks-tests--line 1 (floor (float-time)))
                                      :object-type 'alist))
          (gone (make-temp-file "limen-hooks-gone" t)))
      (delete-directory gone)
      (setf (alist-get 'cwd_base64 request) (base64-encode-string gone t))
      (limen-hooks-tests--append log (concat (json-serialize request) "\n"))
      (limen-hooks-tests--subscribe)
      (limen-hooks--tick)
      (should (equal (limen-hooks-tests--drained-numbers) '(1))))))

(ert-deftest limen-hooks-only-the-owner-drains-and-its-successor-replays-the-backlog ()
  "While `owner' names another live Emacs this one drains nothing; once
that Emacs is gone, the next fallback tick takes the root over and
drains the backlog as replay."
  (limen-hooks-tests--with-drain
    (let* ((process (make-process :name "limen-hooks-tests-owner"
                                  :command '("sleep" "60") :noquery t))
           (pid (process-id process))
           (log (expand-file-name "events.log" (limen-hooks-tests--session-path root)))
           (earlier (- (floor (float-time)) 10)))
      (unwind-protect
          (progn
            (limen-hooks-tests--drive
             #'accept-process-output 2
             (lambda () (alist-get 'start (process-attributes pid))))
            (make-symbolic-link
             (format "%d-%d" pid
                     (floor (float-time (alist-get 'start (process-attributes pid)))))
             (expand-file-name "owner" root))
            (limen-hooks-tests--subscribe)
            (limen-hooks-tests--append log
                                       (limen-hooks-tests--line 1 earlier)
                                       (limen-hooks-tests--line 2 earlier))
            (limen-hooks--tick)
            (should-not limen-hooks-tests--drained)
            (delete-process process)
            (limen-hooks-tests--drive
             #'accept-process-output 5 (lambda () (null (process-attributes pid))))
            (limen-hooks--tick)
            (should (equal (limen-hooks-tests--drained-numbers) '(1 2)))
            (dolist (payload limen-hooks-tests--drained)
              (should (eq (alist-get 'replay payload) t))))
        (when (process-live-p process)
          (delete-process process))))))

(ert-deftest limen-hooks-a-drained-event-runs-event-functions-with-pane-and-server ()
  "Each drained event of a known provider runs the event functions with
its provider, its payload with the hook's Herdr server and pane added,
its session, and the context of the directory the hook ran in; an
unknown provider's event runs none."
  (limen-hooks-tests--with-drain
    (let ((project (file-truename (make-temp-file "limen-hooks-events" t)))
          (seen nil))
      (unwind-protect
          (progn
            (limen-hooks-tests--subscribe
             (lambda (provider payload session context)
               (push (list provider
                           (alist-get 'hook_event_name payload)
                           (alist-get 'server payload)
                           (alist-get 'pane payload)
                           session
                           (directory-file-name (limen-request-project-root context)))
                     seen)
               nil))
            (limen-hooks-tests--drain-requests
             root project
             (append (limen-hooks-tests--hook-request "claude" "PreToolUse")
                     `((server_base64 . ,(base64-encode-string "/tmp/h.sock" t))
                       (pane_base64 . ,(base64-encode-string "%7" t))))
             (limen-hooks-tests--hook-request "codex" "Stop")
             (limen-hooks-tests--hook-request "cursor" "Stop")
             (limen-hooks-tests--hook-request "pi" "UserPromptSubmit"))
            (should (equal (reverse seen)
                           `(("claude" "PreToolUse" "/tmp/h.sock" "%7" nil ,project)
                             ("codex" "Stop" nil nil nil ,project)
                             ("pi" "UserPromptSubmit" nil nil nil ,project)))))
        (delete-directory project t)))))

(ert-deftest limen-hooks-a-drained-event-names-its-session-by-id-then-pane ()
  "A drained event reaches the event functions with the session its line
names by id, else by its Herdr pane, else, under
`limen-hooks-answer-unattached', the open session of the project the
hook ran in."
  (limen-hooks-tests--with-drain
    (let* ((project (file-truename (make-temp-file "limen-hooks-resolve" t)))
           (other (file-truename (make-temp-file "limen-hooks-other" t)))
           (session (limen-open-session :provider 'codex :project-root project
                                        :location (cons (limen-server-key "/tmp/h.sock")
                                                        "%7")))
           (seen nil))
      (unwind-protect
          (cl-flet ((prompt (&optional id pane)
                      (append (limen-hooks-tests--hook-request
                               "codex" "UserPromptSubmit" id)
                              (and pane
                                   `((server_base64 . ,(base64-encode-string "/tmp/h.sock" t))
                                     (pane_base64 . ,(base64-encode-string pane t))))))
                    (sessions (cwd &rest requests)
                      (setq seen nil)
                      (apply #'limen-hooks-tests--drain-requests root cwd requests)
                      (reverse seen)))
            (limen-hooks-tests--subscribe
             (lambda (_provider _payload found _context) (push found seen) nil))
            (should (equal (sessions other
                                     (prompt (limen-session-id session))
                                     (prompt nil "%7"))
                           (list session session)))
            (should (equal (sessions project (prompt) (prompt nil "%8"))
                           '(nil nil)))
            (let ((limen-hooks-answer-unattached t))
              (should (equal (sessions project (prompt)) (list session)))
              (should (equal (sessions other (prompt)) '(nil)))))
        (limen-close-session session)
        (delete-directory project t)
        (delete-directory other t)))))

(defconst limen-hooks-tests--prompt
  "{\"hook_event_name\":\"UserPromptSubmit\",\"session_id\":\"agent-1\",\"prompt\":\"hi\"}"
  "The payload of a submitted prompt.")

(defun limen-hooks-tests--prompt-context (root &rest environment)
  "Run a prompt hook against ROOT with ENVIRONMENT; return what it added.
Return nil when the hook printed nothing."
  (let ((output (apply #'limen-hooks-tests--hook root limen-hooks-tests--prompt
                       environment)))
    (unless (string-empty-p output)
      (alist-get 'additionalContext
                 (alist-get 'hookSpecificOutput
                            (json-parse-string output :object-type 'alist))))))

(ert-deftest limen-hooks-a-readopted-agent-is-answered-where-its-hook-writes ()
  "An agent adopted in a pane while it still carries the `LIMEN_SESSION'
of a session this Emacs never opened writes another directory than its
session's.  Once a line drains from it, a context sent to the session, a
notice held for its pane and the block reach that directory, and the
session's own directory keeps being answered too."
  (limen-hooks-tests--with-runtime
    (let* ((project (file-truename (make-temp-file "limen-hooks-project" t)))
           (socket (expand-file-name "h.sock" project))
           (location (cons (limen-server-key socket) "%7"))
           (session (limen-open-session :provider 'claude :project-root project
                                        :location location))
           (environment (list "LIMEN_SESSION=old-id" "HERDR_ENV=1"
                              (concat "HERDR_SOCKET_PATH=" socket) "HERDR_PANE_ID=%7"))
           (written (limen-hooks-tests--session-path
                     root (limen-hooks--directory-key "old-id" nil nil)))
           (own (expand-file-name
                 "answers" (limen-hooks-tests--session-path
                            root (limen-hooks--directory-key nil socket "%7")))))
      (unwind-protect
          (progn
            (apply #'limen-hooks-tests--prompt-context root environment)
            (limen-hooks--tick)
            (should (limen-hooks-hold-notice
                     `((server_key . ,(car location)) (pane_id . "%7"))
                     "herd: gaia is done"))
            (should (limen-hooks--queue-push
                     session '((buffer . "*scratch*") (major_mode . "lisp-interaction-mode")
                               (line . 1) (column . 0) (text . "hello"))
                     project))
            (let ((context (apply #'limen-hooks-tests--prompt-context root environment)))
              (should context)
              (should (string-prefix-p "Emacs context\n" context))
              (should (string-match-p "^sent from: \\*scratch\\*:1:0$" context))
              (should (string-match-p "^herd: gaia is done$" context)))
            (should-not (directory-files (expand-file-name "notices" written) nil "\\`[^.]"))
            (should (string-match-p "^sent from: \\*scratch\\*:1:0$"
                                    (limen-hooks-tests--body own "context"))))
        (limen-close-session session)
        (delete-directory project t)))))

(ert-deftest limen-hooks-an-unattached-pane-is-answered-by-its-projects-session ()
  "Under `limen-hooks-answer-unattached', once a line drains from a pane
Emacs never took up, its next prompt gets the block of the open session
of the project it ran in; a pane in another project gets nothing."
  (limen-hooks-tests--with-runtime
    (let* ((limen-hooks-answer-unattached t)
           (project (file-truename (make-temp-file "limen-hooks-project" t)))
           (other (file-truename (make-temp-file "limen-hooks-other" t)))
           (socket (expand-file-name "h.sock" project))
           (session (limen-open-session :provider 'claude :project-root project)))
      (unwind-protect
          (cl-flet ((prompt (cwd pane)
                      (let ((default-directory (file-name-as-directory cwd)))
                        (limen-hooks-tests--prompt-context
                         root "HERDR_ENV=1" (concat "HERDR_SOCKET_PATH=" socket)
                         (concat "HERDR_PANE_ID=" pane)))))
            (prompt project "%9")
            (limen-hooks--tick)
            (prompt other "%8")
            (limen-hooks--tick)
            (let ((context (prompt project "%9")))
              (should context)
              (should (string-prefix-p "Emacs context\n" context)))
            (should-not (prompt other "%8")))
        (limen-close-session session)
        (delete-directory project t)
        (delete-directory other t)))))

(ert-deftest limen-hooks-an-adopted-pane-answers-as-its-own-session ()
  "An unattached pane answered by its project's session A, once adopted
as session B and a line of B's agent drains, answers as B: a context
sent to A no longer prints on B's agent's prompt and one sent to B does."
  (limen-hooks-tests--with-runtime
    (let* ((limen-hooks-answer-unattached t)
           (project (file-truename (make-temp-file "limen-hooks-project" t)))
           (socket (expand-file-name "h.sock" project))
           (a (limen-open-session :provider 'claude :project-root project))
           b)
      (unwind-protect
          (cl-flet ((prompt ()
                      (let ((default-directory (file-name-as-directory project)))
                        (limen-hooks-tests--prompt-context
                         root "HERDR_ENV=1" (concat "HERDR_SOCKET_PATH=" socket)
                         "HERDR_PANE_ID=%9")))
                    (send (session buffer)
                      (limen-hooks--queue-push
                       session `((buffer . ,buffer) (major_mode . "lisp-interaction-mode")
                                 (line . 1) (column . 0) (text . "hello"))
                       project)))
            (prompt)
            (limen-hooks--tick)
            (should (prompt))
            (setq b (limen-open-session :provider 'claude :project-root project
                                        :location (cons (limen-server-key socket) "%9")))
            (prompt)
            (limen-hooks--tick)
            (send a "*for-a*")
            (let ((context (prompt)))
              (should-not (and context (string-match-p "\\*for-a\\*" context))))
            (should (eq (limen-hooks--directory-session
                         (limen-hooks--session-directory b))
                        b))
            (should (send b "*for-b*"))
            (let ((context (prompt)))
              (should context)
              (should (string-match-p "^sent from: \\*for-b\\*:1:0$" context))
              (should-not (string-match-p "\\*for-a\\*" context))))
        (when b (limen-close-session b))
        (limen-close-session a)
        (delete-directory project t)))))

(ert-deftest limen-hooks-closing-a-session-ends-the-directories-bound-to-it ()
  "Closing a session stops answering the directory a drained line bound to
it, and a session adopted again in the pane answers there only once a
line from it drains."
  (limen-hooks-tests--with-runtime
    (let* ((project (file-truename (make-temp-file "limen-hooks-project" t)))
           (socket (expand-file-name "h.sock" project))
           (location (cons (limen-server-key socket) "%7"))
           (session (limen-open-session :provider 'claude :project-root project
                                        :location location))
           (environment (list "LIMEN_SESSION=old-id" "HERDR_ENV=1"
                              (concat "HERDR_SOCKET_PATH=" socket) "HERDR_PANE_ID=%7"))
           (next nil))
      (unwind-protect
          (progn
            (apply #'limen-hooks-tests--prompt-context root environment)
            (limen-hooks--tick)
            (should (apply #'limen-hooks-tests--prompt-context root environment))
            (limen-close-session session)
            (should-not (apply #'limen-hooks-tests--prompt-context root environment))
            (setq next (limen-open-session :provider 'claude :project-root project
                                           :location location))
            (should-not (apply #'limen-hooks-tests--prompt-context root environment)))
        (limen-close-session session)
        (when next (limen-close-session next))
        (delete-directory project t)))))

(ert-deftest limen-hooks-a-readopted-session-takes-context-once-its-hook-is-heard ()
  "A session adopted in a pane, not launched, leaves a sent context to
Herdr until a line of its agent drains; from then on the context goes
through the hook, and the next prompt prints it and not the one refused."
  (limen-hooks-tests--with-runtime
    (let* ((project (file-truename (make-temp-file "limen-hooks-project" t)))
           (socket (expand-file-name "h.sock" project))
           (session (limen-open-session
                     :provider 'claude :project-root project
                     :location (cons (limen-server-key socket) "%7")))
           (environment (list "LIMEN_SESSION=old-id" "HERDR_ENV=1"
                              (concat "HERDR_SOCKET_PATH=" socket) "HERDR_PANE_ID=%7")))
      (unwind-protect
          (progn
            (should-not (limen-hooks--queue-push
                         session '((buffer . "*refused*") (major_mode . "lisp-interaction-mode")
                                   (line . 4) (column . 0) (text . "early"))
                         project))
            (apply #'limen-hooks-tests--prompt-context root environment)
            (limen-hooks--tick)
            (should (limen-hooks--queue-push
                     session '((buffer . "*scratch*") (major_mode . "lisp-interaction-mode")
                               (line . 1) (column . 0) (text . "hello"))
                     project))
            (let ((context (apply #'limen-hooks-tests--prompt-context root environment)))
              (should context)
              (should (string-match-p "^sent from: \\*scratch\\*:1:0$" context))
              (should-not (string-match-p "\\*refused\\*" context))))
        (limen-close-session session)
        (delete-directory project t)))))

(ert-deftest limen-hooks-a-provider-reads-context-mid-turn-where-its-meta-says ()
  "The published `meta' names each provider's mid-turn context events,
`PostToolUse' for Claude and none for Codex.  A drained event the hook
carried context on, from a session or under
`limen-hooks-answer-unattached', reaches the event functions marked
`context'."
  (limen-hooks-tests--with-runtime
    (let* ((limen-hooks-tests--drained nil)
           (limen-hooks-answer-unattached nil)
           (project (file-truename (make-temp-file "limen-hooks-project" t)))
           (session (limen-open-session :provider 'claude :project-root project)))
      (unwind-protect
          (let ((meta (limen-hooks-tests--meta (car (limen-hooks-tests--answers root)))))
            (should (equal (split-string (or (assoc-default "turn_claude" meta) ""))
                           '("PostToolUse")))
            (should-not (split-string (or (assoc-default "turn_codex" meta) "")))
            (limen-hooks-tests--subscribe)
            (cl-flet ((marks (&rest requests)
                        (setq limen-hooks-tests--drained nil)
                        (apply #'limen-hooks-tests--drain-requests root project requests)
                        (mapcar (lambda (payload) (alist-get 'context payload))
                                (reverse limen-hooks-tests--drained))))
              (should (equal (marks (limen-hooks-tests--hook-request "claude" "PostToolUse")
                                    (limen-hooks-tests--hook-request
                                     "claude" "PostToolUse" (limen-session-id session)))
                             '(nil t)))
              (let ((limen-hooks-answer-unattached t))
                (should (equal (marks (limen-hooks-tests--hook-request "claude" "PostToolUse")
                                      (limen-hooks-tests--hook-request "codex" "PostToolUse"))
                               '(t nil))))))
        (limen-hooks-unsubscribe "drain-test")
        (limen-close-session session)
        (delete-directory project t)))))

(ert-deftest limen-hooks-review-opens-a-diff-after-a-project-edit ()
  "A drained edit by a session's agent to a file of its project opens a
diff, under `limen-hooks-review-attached-only' only while Emacs shows
the agent; `limen-hooks-answer-unattached' reviews an edit no session
claims within the project the hook ran in."
  (limen-hooks-tests--with-drain
    (let* ((project (file-truename (make-temp-file "limen-hooks-review" t)))
           (outside (file-truename (make-temp-file "limen-hooks-outside" t)))
           (inside (expand-file-name "edited.el" project))
           (away (expand-file-name "away.el" outside))
           (session (limen-open-session :provider 'claude :project-root project
                                        :location (cons (limen-server-key "/tmp/h.sock")
                                                        "%7")))
           (reviewed nil)
           (attached t)
           (limen-hooks-review-function (lambda (file) (push file reviewed))))
      (unwind-protect
          (progn
            (limen-hooks-tests--subscribe #'limen-hooks--review-edit)
            (cl-letf (((symbol-function 'run-at-time)
                       (lambda (_time _repeat function &rest arguments)
                         (apply function arguments)))
                      ((symbol-function 'limen-herdr-attached-p)
                       (lambda (_session) attached)))
              (cl-flet ((fire (provider event tool file &optional pane)
                          (limen-hooks-tests--drain-requests
                           root project
                           (limen-hooks-tests--tool-request
                            provider event tool file project pane))))
                (with-temp-file inside (insert "x\n"))
                (with-temp-file away (insert "y\n"))
                (fire "claude" "PostToolUse" "Edit" inside "%7")
                (should-not reviewed)
                (let ((limen-hooks-review-edits t))
                  (dolist (tool '("Edit" "Write" "MultiEdit"))
                    (fire "claude" "PostToolUse" tool inside "%7"))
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
                    (should (equal reviewed (list inside))))))))
        (limen-close-session session)
        (delete-directory project t)
        (delete-directory outside t)))))

;;; Recording what each prompt carried

(defconst limen-hooks-tests--pushed
  '((buffer . "*scratch*") (major_mode . "lisp-interaction-mode")
    (line . 1) (column . 0) (text . "hello"))
  "A context sent to an agent, rendering a `sent from' line.")

(defun limen-hooks-tests--prompt-line (id cwd answered)
  "Return the line `limen hook claude' appends for a prompt of session ID.
The prompt ran in CWD and the hook printed what ANSWERED names."
  (concat (json-serialize
           `((version . 1) (method . "hook") (provider . "claude")
             (session_base64 . ,(base64-encode-string id t))
             (server_base64 . "") (pane_base64 . "")
             (payload_base64
              . ,(base64-encode-string
                  "{\"hook_event_name\":\"UserPromptSubmit\",\"prompt\":\"go\"}" t))
             (cwd_base64 . ,(base64-encode-string cwd t))
             (ts . ,(floor (float-time))) (answered . ,answered)))
          "\n"))

(defmacro limen-hooks-tests--with-prompts (&rest body)
  "Run BODY as the owner answering a fresh claude session.
BODY sees `session', `project', `answers', `log' and `instance', this
Emacs as the published `meta' names it; the recorder is subscribed."
  (declare (indent 0) (debug t))
  `(limen-hooks-tests--with-runtime
     (let* ((limen-hooks-tests--drained nil)
            (project (file-truename (make-temp-file "limen-hooks-project" t)))
            (session (limen-open-session :provider 'claude :project-root project))
            (directory (limen-hooks-tests--session-path
                        root (limen-hooks--directory-key (limen-session-id session) nil nil)))
            (answers (expand-file-name "answers" directory))
            (log (expand-file-name "events.log" directory)))
       (unwind-protect
           (let ((instance (assoc-default "instance" (limen-hooks-tests--meta answers))))
             (limen-hooks-tests--subscribe)
             ,@body)
         (limen-hooks-unsubscribe "drain-test")
         (limen-close-session session)
         (delete-directory project t)))))

(defun limen-hooks-tests--version (answers)
  "Return the version of the generation behind ANSWERS."
  (assoc-default "version" (limen-hooks-tests--meta answers)))

(ert-deftest limen-hooks-a-drained-prompt-records-the-version-it-carried ()
  "AC-8: a prompt that printed the diff at one version, then a pending
context, then a prompt that printed the whole block at the pending
context's version: the first line advances `base' and keeps the
pending context, the second takes `--last' to that block, `base' to its
version and clears the pending context, and the next generation says so."
  (limen-hooks-tests--with-prompts
    (let ((diffed (limen-hooks-tests--version answers))
          (diffed-block (limen-hooks-tests--body answers "context")))
      (should (limen-hooks--queue-push session limen-hooks-tests--pushed project))
      (let ((whole (limen-hooks-tests--version answers))
            (whole-block (limen-hooks-tests--body answers "context")))
        (should-not (equal whole diffed))
        (should-not (equal whole-block diffed-block))
        (limen-hooks-tests--append
         log (limen-hooks-tests--prompt-line
              (limen-session-id session) project (format "%s %s diff 1" instance diffed)))
        (limen-hooks--tick)
        (should (= (length limen-hooks-tests--drained) 1))
        (should (equal (gethash session limen-hooks--last) diffed-block))
        (let ((meta (limen-hooks-tests--meta answers)))
          (should (equal (assoc-default "base" meta) diffed))
          (should (equal (assoc-default "pending" meta) whole)))
        (limen-hooks-tests--append
         log (limen-hooks-tests--prompt-line
              (limen-session-id session) project (format "%s %s whole 0" instance whole)))
        (limen-hooks--tick)
        (should (= (length limen-hooks-tests--drained) 2))
        (should (equal (gethash session limen-hooks--last) whole-block))
        (let ((meta (limen-hooks-tests--meta answers)))
          (should (equal (assoc-default "base" meta) whole))
          (should (equal (assoc-default "pending" meta) "")))))))

(ert-deftest limen-hooks-a-delivery-of-the-replaced-pending-version-keeps-its-replacement ()
  "A prompt that printed a pending context since replaced advances `base'
to its version and leaves the replacement pending."
  (limen-hooks-tests--with-prompts
    (should (limen-hooks--queue-push session limen-hooks-tests--pushed project))
    (let ((replaced (limen-hooks-tests--version answers))
          (replaced-block (limen-hooks-tests--body answers "context")))
      (should (limen-hooks--queue-push
               session '((buffer . "notes.org") (major_mode . "org-mode")
                         (line . 4) (column . 2))
               project))
      (let ((replacement (limen-hooks-tests--version answers)))
        (should-not (equal replacement replaced))
        (limen-hooks-tests--append
         log (limen-hooks-tests--prompt-line
              (limen-session-id session) project (format "%s %s whole 0" instance replaced)))
        (limen-hooks--tick)
        (should (= (length limen-hooks-tests--drained) 1))
        (should (equal (gethash session limen-hooks--last) replaced-block))
        (let ((meta (limen-hooks-tests--meta answers)))
          (should (equal (assoc-default "base" meta) replaced))
          (should (equal (assoc-default "pending" meta) replacement)))))))

(ert-deftest limen-hooks-a-prompt-a-subscriber-signals-on-still-records-its-delivery ()
  "A drained prompt that printed the pending context's whole block, whose
subscriber signals, still takes `--last' to that block, `base' to its
version and clears the pending context."
  (limen-hooks-tests--with-prompts
    (limen-hooks-tests--subscribe
     (lambda (&rest _) (error "Subscriber failed on purpose")))
    (should (limen-hooks--queue-push session limen-hooks-tests--pushed project))
    (let ((whole (limen-hooks-tests--version answers))
          (whole-block (limen-hooks-tests--body answers "context"))
          (limen-hooks-tests--logged nil))
      (should (gethash session limen-hooks--pending))
      (limen-hooks-tests--append
       log (limen-hooks-tests--prompt-line
            (limen-session-id session) project (format "%s %s whole 0" instance whole)))
      (advice-add 'message :before #'limen-hooks-tests--log)
      (unwind-protect
          (limen-hooks--tick)
        (advice-remove 'message #'limen-hooks-tests--log))
      (should (= (length limen-hooks-tests--logged) 1))
      (should (equal (gethash session limen-hooks--last) whole-block))
      (should-not (gethash session limen-hooks--pending))
      (let ((meta (limen-hooks-tests--meta answers)))
        (should (equal (assoc-default "base" meta) whole))
        (should (equal (assoc-default "pending" meta) ""))))))

(ert-deftest limen-hooks-a-foreign-or-undelivered-prompt-changes-nothing ()
  "A prompt line from a previous Emacs and one whose hook delivered
nothing, drained while a pending context waits, leave `--last', `base'
and the pending context as they were; what a subscriber returns reaches
no published body."
  (limen-hooks-tests--with-prompts
    (limen-hooks-tests--subscribe
     (lambda (provider payload session context)
       (limen-hooks-tests--record provider payload session context)
       "[herd limen] gaia is done."))
    (should (limen-hooks--queue-push session limen-hooks-tests--pushed project))
    (let ((meta (limen-hooks-tests--meta answers))
          (last (gethash session limen-hooks--last)))
      (should-not (equal instance "4242-1600000000"))
      (limen-hooks-tests--append
       log
       (limen-hooks-tests--prompt-line
        (limen-session-id session) project
        (format "4242-1600000000 %s whole 0" (assoc-default "version" meta)))
       (limen-hooks-tests--prompt-line (limen-session-id session) project "- 0 none 0"))
      (limen-hooks--tick)
      (should (= (length limen-hooks-tests--drained) 2))
      (should (equal (gethash session limen-hooks--last) last))
      (let ((after (limen-hooks-tests--meta answers)))
        (should (equal (assoc-default "base" after) (assoc-default "base" meta)))
        (should (equal (assoc-default "pending" after) (assoc-default "pending" meta))))
      (dolist (name '("context" "diff" "unchanged"))
        (when (file-exists-p (expand-file-name name (file-truename answers)))
          (should-not (string-search "gaia is done"
                                     (limen-hooks-tests--body answers name))))))))
