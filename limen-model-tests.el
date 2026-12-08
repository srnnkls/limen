;;; limen-model-tests.el --- Model reporting tests -*- lexical-binding: t; -*-

(require 'cl-lib)
(require 'ert)
(require 'limen-model)

(defvar herdr-usage-model-token)
(defvar herdr-usage-functions)

(defvar herdr-socket-path)

(defun limen-model-tests--payload (event key value)
  "Return a hook payload for EVENT carrying VALUE under KEY."
  `((hook_event_name . ,event)
    (server . "/tmp/alpha.sock")
    (pane . "%1")
    ,@(and key (list (cons key value)))))

(ert-deftest limen-model-reads-the-model-each-event-carries ()
  (should (equal (limen-model-of
                  (limen-model-tests--payload "SessionStart" 'model "Opus 5"))
                 "Opus 5"))
  (should (equal (limen-model-of
                  (limen-model-tests--payload "PostModelSwitch" 'to_model "Sonnet"))
                 "Sonnet"))
  (should-not (limen-model-of
               (limen-model-tests--payload "SessionStart" nil nil)))
  (should-not (limen-model-of
               (limen-model-tests--payload "SessionStart" 'model "")))
  (should-not (limen-model-of
               (limen-model-tests--payload "UserPromptSubmit" 'model "Opus 5")))
  (should-not (limen-model-of
               (limen-model-tests--payload "PostModelSwitch" 'from_model "Opus 5"))))

(ert-deftest limen-model-picks-the-spelling-asked-for ()
  (let ((named '((id . "claude-opus-5") (display_name . "Opus 5"))))
    (let ((limen-model-prefer 'display-name))
      (should (equal (limen-model--name named) "Opus 5")))
    (let ((limen-model-prefer 'id))
      (should (equal (limen-model--name named) "claude-opus-5")))
    (let ((limen-model-prefer 'id))
      (should (equal (limen-model--name '((display_name . "Opus 5"))) "Opus 5")))
    (let ((limen-model-prefer 'display-name))
      (should (equal (limen-model--name '((id . "claude-opus-5")))
                     "claude-opus-5")))
    (should-not (limen-model--name '((id . ""))))
    (should-not (limen-model--name nil))))

(ert-deftest limen-model-labels-the-terminal-the-event-came-from ()
  (let ((limen-model-token "model")
        (limen-model--panes (make-hash-table :test #'equal))
        calls)
    (cl-letf (((symbol-function 'herdr-api-terminal-label)
               (lambda (labels terminal)
                 (push (list terminal herdr-socket-path labels) calls)))
              ((symbol-function 'limen-herdr-pane-key) #'cons))
      (limen-model-report "/tmp/alpha.sock" "t1" "Opus 5")
      (limen-model-report "/tmp/alpha.sock" "t2" "Opus 5.5" "high")
      (should (equal calls
                     '(("t2" "/tmp/alpha.sock" ((model . "Opus 5.5/high")))
                       ("t1" "/tmp/alpha.sock" ((model . "Opus 5"))))))
      (cl-letf (((symbol-function 'limen-herdr-entry-pane-key)
                 (lambda (entry) (cons "/tmp/alpha.sock" (alist-get 'terminal_id entry)))))
        (should (equal (limen-model--answer '((terminal_id . "t1")))
                       '((model . "Opus 5"))))
        (should (equal (limen-model--answer '((terminal_id . "t2")))
                       '((model . "Opus 5.5") (effort . "high"))))
        (should-not (limen-model--answer '((terminal_id . "t3"))))))))

(ert-deftest limen-model-leaves-the-hook-filter-before-reaching-herdr ()
  (let (scheduled)
    (cl-letf (((symbol-function 'run-at-time)
               (lambda (time repeat function &rest arguments)
                 (push (list time repeat function arguments) scheduled)))
              ((symbol-function 'herdr-api-terminal-label)
               (lambda (&rest _)
                 (ert-fail "reported from inside the hook"))))
      (should-not (limen-model--report-event
                   "claude"
                   (limen-model-tests--payload "SessionStart" 'model "Opus 5")
                   nil nil))
      (should (equal scheduled
                     '((0 nil limen-model--report-with-effort
                          ("/tmp/alpha.sock" "%1" "Opus 5" nil claude nil)))))
      (setq scheduled nil)
      (limen-model--report-event
       "claude" (limen-model-tests--payload "UserPromptSubmit" 'model "Opus 5")
       nil nil)
      (should-not scheduled)
      (limen-model--report-event
       "claude" (limen-model-tests--payload "SessionStart" nil nil) nil nil)
      (should-not scheduled))))

(ert-deftest limen-model-reports-the-effort-a-status-line-sees ()
  (let (scheduled)
    (cl-letf (((symbol-function 'run-at-time)
               (lambda (_time _repeat function &rest arguments)
                 (push (cons function arguments) scheduled))))
      (limen-model--report-event
       "claude"
       (append (limen-model-tests--payload "StatusLine" 'model "claude-opus-5-5")
               '((effort . "high") (transcript_path . "/tmp/t.jsonl")))
       nil nil)
      (should (equal scheduled
                     '((limen-model--report-with-effort
                        "/tmp/alpha.sock" "%1" "claude-opus-5-5" "/tmp/t.jsonl"
                        claude "high")))))
    (cl-letf (((symbol-function 'limen-model-report)
               (lambda (_server _pane model effort) (limen-model-label model effort)))
              ((symbol-function 'limen-model-effort)
               (lambda (&rest _) (ert-fail "read the transcript"))))
      (should (equal (limen-model--report-with-effort
                      "/s" "%1" "claude-opus-5-5" "/tmp/t.jsonl" 'claude "high")
                     "claude-opus-5-5/high")))))

(ert-deftest limen-model-redraws-the-dashboard-on-a-report ()
  (let (redrawn)
    (cl-letf (((symbol-function 'herdr-api-terminal-label) #'ignore)
              ((symbol-function 'limen-herdr-pane-key) #'cons)
              ((symbol-function 'herdr-status-request-refresh)
               (lambda () (setq redrawn t))))
      (should (equal (limen-model-report "/tmp/alpha.sock" "%1" "Opus 5" "high")
                     "Opus 5/high"))
      (should redrawn))))

(ert-deftest limen-model-drops-a-report-an-unreachable-server-refuses ()
  (cl-letf (((symbol-function 'herdr-api-terminal-label)
             (lambda (&rest _) (error "no herdr socket"))))
    (should-not (limen-model-report "/tmp/gone.sock" "%1" "Opus 5")))
  (cl-letf (((symbol-function 'herdr-api-terminal-label)
             (lambda (&rest _) (ert-fail "reported without a pane"))))
    (should-not (limen-model-report "/tmp/alpha.sock" nil "Opus 5"))
    (should-not (limen-model-report "/tmp/alpha.sock" "%1" nil))))

(ert-deftest limen-model-mode-asks-for-its-events-and-gives-them-back ()
  (let ((limen-hooks--subscriptions nil)
        (limen-hooks-event-functions nil)
        (herdr-usage-functions nil)
        requested removed)
    (cl-letf (((symbol-function 'limen-hooks-request-install)
               (lambda (feature) (push feature requested)))
              ((symbol-function 'limen-hooks-installing-providers)
               (lambda () '(claude codex)))
              ((symbol-function 'limen-hooks--remove-groups)
               (lambda (provider predicate)
                 (push (cons provider
                             (seq-filter (lambda (event) (funcall predicate event nil))
                                         '("PostModelSwitch" "Stop" "SessionEnd")))
                       removed))))
      (limen-model-mode 1)
      (should (equal requested '("model")))
      (should (equal (limen-hooks-events 'claude)
                     '(("PostModelSwitch") ("Stop"))))
      (should-not (limen-hooks-events 'codex))
      (should (memq #'limen-model--report-event limen-hooks-event-functions))
      (should (memq #'limen-model--answer herdr-usage-functions))
      (limen-model-mode 1)
      (should (equal (limen-hooks-events 'claude)
                     '(("PostModelSwitch") ("Stop"))))
      (should (= (length limen-hooks--subscriptions) 1))
      (limen-model-mode -1)
      (should-not (limen-hooks-events 'claude))
      (should-not (memq #'limen-model--report-event limen-hooks-event-functions))
      (should-not (memq #'limen-model--answer herdr-usage-functions))
      (should (equal removed '((claude "PostModelSwitch" "Stop")))))))

(ert-deftest limen-model-reports-the-effort-behind-the-model ()
  "A session that set no effort runs at the one its settings start it on."
  (should (equal (limen-model-label "Opus 5.5" "xhigh") "Opus 5.5/xhigh"))
  (should (equal (limen-model-label "Opus 5.5" nil) "Opus 5.5"))
  (let* ((directory (make-temp-file "limen-model-settings" t))
         (process-environment (cons (concat "CLAUDE_CONFIG_DIR=" directory)
                                    process-environment))
         (transcript (make-temp-file "limen-model" nil ".jsonl"
                                     "{\"type\":\"assistant\"}\n"))
         reported)
    (unwind-protect
        (progn
          (with-temp-file (expand-file-name "settings.json" directory)
            (insert "{\"effortLevel\":\"medium\"}"))
          (should (equal (limen-model-effort transcript 'claude) "medium"))
          (cl-letf (((symbol-function 'limen-model-report)
                     (lambda (_server _pane model effort)
                       (setq reported (limen-model-label model effort)))))
            (limen-model--report-with-effort "/s" "%1" "Opus 5.5" transcript 'claude))
          (should (equal reported "Opus 5.5/medium")))
      (delete-file transcript)
      (delete-directory directory t))))

(ert-deftest limen-model-starts-a-model-on-its-own-effort ()
  "A model's `modelSettings' effort stands over the general one."
  (let* ((directory (make-temp-file "limen-model-settings" t))
         (process-environment (cons (concat "CLAUDE_CONFIG_DIR=" directory)
                                    process-environment))
         (transcript (make-temp-file "limen-model" nil ".jsonl"
                                     "{\"type\":\"assistant\"}\n")))
    (unwind-protect
        (progn
          (with-temp-file (expand-file-name "settings.json" directory)
            (insert "{\"effortLevel\":\"medium\","
                    "\"modelSettings\":{\"claude-opus-5-5\":{\"effortLevel\":\"high\"}}}"))
          (should (equal (limen-model-effort transcript 'claude "claude-opus-5-5") "high"))
          (should (equal (limen-model-effort transcript 'claude "claude-fable-5-2") "medium"))
          (should (equal (limen-model-effort transcript 'claude) "medium")))
      (delete-file transcript)
      (delete-directory directory t))))

(provide 'limen-model-tests)
;;; limen-model-tests.el ends here

(ert-deftest limen-model-passes-over-an-agent-already-named ()
  (let ((limen-model-token "model"))
    (should (limen-model--reported-p '((tokens . ((model . "claude-opus-5"))))))
    (should-not (limen-model--reported-p '((tokens . ((model . ""))))))
    (should-not (limen-model--reported-p '((tokens . ((context . "1k/200k"))))))
    (should-not (limen-model--reported-p '((terminal_id . "%1"))))))

(ert-deftest limen-model-takes-the-token-name-from-whatever-reads-it ()
  (let ((limen-model-token nil))
    (let ((herdr-usage-model-token "harness-model"))
      (should (equal (limen-model-token) "harness-model")))
    (should (equal (limen-model-token) "model")))
  (let ((limen-model-token "engine")
        (herdr-usage-model-token "harness-model"))
    (should (equal (limen-model-token) "engine"))))
