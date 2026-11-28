;;; limen-usage-tests.el --- Context window reporting tests -*- lexical-binding: t; -*-

(require 'cl-lib)
(require 'ert)
(require 'limen-usage)
(require 'limen-test-helper)

(defvar herdr-usage-context-token)
(defvar herdr-usage-functions)

(defvar herdr-socket-path)

(defvar herdr-status-refresh-hook)

(defun limen-usage-tests--answer (model held &optional sidechain)
  "Return an answer line on MODEL accounting for HELD tokens.
A SIDECHAIN line is marked as a subagent's."
  (json-serialize
   `((type . "assistant")
     ,@(and sidechain '((isSidechain . t)))
     (message . ((model . ,model)
                 (usage . ((input_tokens . 2)
                           (cache_creation_input_tokens . 1000)
                           (cache_read_input_tokens . ,(- held 1102))
                           (output_tokens . 100))))))))

(defun limen-usage-tests--transcript (lines)
  "Write LINES to a temporary transcript and return its name."
  (let ((file (make-temp-file "limen-usage" nil ".jsonl")))
    (with-temp-file file
      (dolist (line lines) (insert line "\n")))
    file))

(ert-deftest limen-usage-reads-the-window-the-model-answers-on ()
  (should (equal (limen-usage--limit "claude-opus-5[1m]" 10000) 1000000))
  (should (equal (limen-usage--limit "claude-opus-5" 10000) 200000))
  (should (equal (limen-usage--limit nil 10000) 200000))
  (let ((limen-usage-limits '(("\\`gpt-" . 400000))))
    (should (equal (limen-usage--limit "gpt-5-codex" 10000) 400000))
    (should (equal (limen-usage--limit "claude-opus-5[1m]" 10000) 200000))))

(ert-deftest limen-usage-takes-a-count-past-the-window-as-the-larger-one ()
  (should (equal (limen-usage--limit "claude-fable-5-1" 535684) 1000000))
  (should (equal (limen-usage--limit "claude-fable-5-1" 199999) 200000))
  (let ((limen-usage-windows '(200000 500000 1000000)))
    (should (equal (limen-usage--limit "claude-opus-5" 480000) 500000)))
  (should (equal (limen-usage--limit "claude-opus-5" 1200000) 1000000)))

(ert-deftest limen-usage-takes-the-last-answer-of-the-conversation-itself ()
  (let ((file (limen-usage-tests--transcript
               (list (limen-usage-tests--answer "claude-opus-5" 10000)
                     (json-serialize '((type . "user")))
                     (limen-usage-tests--answer "claude-opus-5[1m]" 140000)
                     (limen-usage-tests--answer "claude-haiku-4-5" 9000 t)))))
    (unwind-protect
        (should (equal (limen-usage-of-transcript file) '(140000 . 1000000)))
      (delete-file file))))

(ert-deftest limen-usage-widens-its-read-until-an-answer-turns-up ()
  (let* ((filler (json-serialize `((type . "user") (content . ,(make-string 200000 ?x)))))
         (file (limen-usage-tests--transcript
                (list (limen-usage-tests--answer "claude-opus-5" 120000) filler))))
    (unwind-protect
        (should (equal (limen-usage-of-transcript file) '(120000 . 200000)))
      (delete-file file))))

(ert-deftest limen-usage-answers-nothing-for-a-transcript-without-answers ()
  (let ((file (limen-usage-tests--transcript
               (list (json-serialize '((type . "user"))) "not json" ""))))
    (unwind-protect
        (should-not (limen-usage-of-transcript file))
      (delete-file file)))
  (should-not (limen-usage-of-transcript "/nonexistent/transcript.jsonl"))
  (should-not (limen-usage-of-transcript nil)))

(defun limen-usage-tests--count (held window)
  "Return a codex count line naming HELD tokens against WINDOW."
  (json-serialize
   `((type . "event_msg")
     (payload . ((type . "token_count")
                 (info . ((last_token_usage
                           . ((input_tokens . ,(- held 384))
                              (cached_input_tokens . 35584)
                              (output_tokens . 384)
                              (total_tokens . ,held)))
                          ,@(and window (list (cons 'model_context_window
                                                    window))))))))))

(ert-deftest limen-usage-takes-the-window-codex-counts-against ()
  (let ((file (limen-usage-tests--transcript
               (list (limen-usage-tests--count 12000 258400)
                     (json-serialize '((type . "response_item")))
                     (limen-usage-tests--count 36455 258400)))))
    (unwind-protect
        (should (equal (limen-usage-of-transcript file 'codex)
                       '(36455 . 258400)))
      (delete-file file))))

(ert-deftest limen-usage-falls-back-to-a-read-window-for-a-count-naming-none ()
  (let ((file (limen-usage-tests--transcript
               (list (limen-usage-tests--count 36455 nil)))))
    (unwind-protect
        (should (equal (limen-usage-of-transcript file 'codex)
                       '(36455 . 200000)))
      (delete-file file))))

(defun limen-usage-tests--omp-answer (model held)
  "Return an omp answer line on MODEL totalling HELD tokens."
  (json-serialize
   `((type . "message")
     (message . ((role . "assistant")
                 (model . ,model)
                 (usage . ((input . 1302) (output . 241)
                           (cacheRead . ,(- held 1543)) (cacheWrite . 0)
                           (totalTokens . ,held))))))))

(ert-deftest limen-usage-totals-what-omp-counted-for-itself ()
  (let ((file (limen-usage-tests--transcript
               (list (limen-usage-tests--omp-answer "gpt-5.6-luna" 12000)
                     (json-serialize '((type . "model_change")))
                     (limen-usage-tests--omp-answer "gpt-5.6-luna" 48135)))))
    (unwind-protect
        (should (equal (limen-usage-of-transcript file 'omp) '(48135 . 200000)))
      (delete-file file))))

(ert-deftest limen-usage-reads-a-transcript-only-on-the-terms-of-its-writer ()
  (let ((file (limen-usage-tests--transcript
               (list (limen-usage-tests--count 36455 258400)))))
    (unwind-protect
        (should-not (limen-usage-of-transcript file 'claude))
      (delete-file file)))
  (let ((file (limen-usage-tests--transcript
               (list (limen-usage-tests--answer "claude-opus-5" 10000)))))
    (unwind-protect
        (progn
          (should-not (limen-usage-of-transcript file 'codex))
          (should-not (limen-usage-of-transcript file 'pi)))
      (delete-file file))))

(ert-deftest limen-usage-sends-the-waiting-count-after-a-failure-and-forgets-it-on-disable ()
  "A failed report gives way to the count waiting behind it; disabling drops what waits."
  (skip-unless (require 'herdr-usage nil t))
  (let ((limen-usage-token "context")
        (limen-usage-source "limen")
        (limen-herdr--reports (make-hash-table :test #'equal))
        (limen-usage--panes (make-hash-table :test #'equal))
        (limen-hooks--subscriptions nil)
        (herdr-status-refresh-hook nil)
        requests waited messages)
    (cl-letf (((symbol-function 'herdr-request-async)
               (lambda (method params callback &optional errback _timeout)
                 (setq requests (append requests
                                        (list (list herdr-socket-path method params
                                                    callback errback))))
                 'connection))
              ((symbol-function 'herdr-request)
               (lambda (&rest call) (push call waited)))
              ((symbol-function 'herdr-api-pane-report-metadata)
               (lambda (&rest call) (push call waited)))
              ((symbol-function 'accept-process-output)
               (lambda (&rest call) (push call waited)))
              ((symbol-function 'message)
               (lambda (&rest arguments) (push arguments messages)))
              ((symbol-function 'limen-herdr-pane-key) #'cons))
      (let ((sent (lambda ()
                    (mapcar (lambda (request) (alist-get 'tokens (nth 2 request)))
                            requests))))
        (should (equal (limen-usage-report "/tmp/alpha.sock" "%1" '(12000 . 200000))
                       '(12000 . 200000)))
        (should (equal (limen-usage-report "/tmp/alpha.sock" "%1" '(13000 . 200000))
                       '(13000 . 200000)))
        (should-not (limen-usage-report nil "%1" '(13000 . 200000)))
        (should (= (length requests) 1))
        (pcase-let ((`(,socket ,method ,params ,_callback ,_errback) (car requests)))
          (should (equal (file-truename socket) (file-truename "/tmp/alpha.sock")))
          (should (equal method "pane.report_metadata"))
          (should (equal (alist-get 'pane_id params) "%1"))
          (should (equal (alist-get 'source params) "limen"))
          (should (equal (alist-get 'tokens params) '((context . "12k/200k")))))
        (funcall (nth 4 (nth 0 requests))
                 '(herdr-error "Timed out waiting for herdr response"))
        (should (equal (funcall sent)
                       '(((context . "12k/200k")) ((context . "13k/200k")))))
        (limen-usage-report "/tmp/alpha.sock" "%1" '(14000 . 200000))
        (limen-usage-mode -1)
        (funcall (nth 3 (nth 1 requests)) nil)
        (should (= (length requests) 2))
        (should (equal (limen-usage-report "/tmp/alpha.sock" "%1" '(15000 . 200000))
                       '(15000 . 200000)))
        (should (equal (funcall sent)
                       '(((context . "12k/200k")) ((context . "13k/200k"))
                         ((context . "15k/200k")))))
        (should-not waited)
        (should-not messages)))))

(ert-deftest limen-usage-reports-to-the-pane-the-event-came-from ()
  (skip-unless (require 'herdr-usage nil t))
  (let ((limen-usage-token "context")
        (limen-usage-source "limen")
        (limen-usage--panes (make-hash-table :test #'equal))
        (limen-herdr--reports (make-hash-table :test #'equal))
        calls)
    (cl-letf (((symbol-function 'herdr-request-async)
               (lambda (_method params _callback &optional _errback _timeout)
                 (push (list (alist-get 'pane_id params) (alist-get 'source params)
                             herdr-socket-path (alist-get 'tokens params))
                       calls)))
              ((symbol-function 'limen-herdr-pane-key) #'cons))
      (should (equal (limen-usage-report "/tmp/alpha.sock" "%1" '(135600 . 200000))
                     '(135600 . 200000)))
      (should (equal calls
                     `(("%1" "limen" ,(file-truename "/tmp/alpha.sock")
                        ((context . "136k/200k"))))))
      (should (equal (gethash '("/tmp/alpha.sock" . "%1") limen-usage--panes)
                     '(135600 . 200000))))))

(ert-deftest limen-usage-answers-herdr-with-what-it-last-counted ()
  (let ((limen-usage--panes (make-hash-table :test #'equal)))
    (puthash '("/tmp/alpha.sock" . "%1") '(188000 . 1000000) limen-usage--panes)
    (cl-letf (((symbol-function 'limen-herdr-entry-pane-key)
               (lambda (entry) (cons "/tmp/alpha.sock" (alist-get 'pane_id entry)))))
      (should (equal (limen-usage--answer '((pane_id . "%1")))
                     '((context . (188000 . 1000000)))))
      (should-not (limen-usage--answer '((pane_id . "%2")))))))

(ert-deftest limen-usage-mode-answers-herdr-while-on ()
  (let ((herdr-usage-functions nil)
        (limen-usage-mode nil))
    (cl-letf (((symbol-function 'limen-hooks-subscribe) #'ignore)
              ((symbol-function 'limen-hooks-unsubscribe) #'ignore))
      (limen-usage-mode 1)
      (should (memq #'limen-usage--answer herdr-usage-functions))
      (limen-usage-mode -1)
      (should-not (memq #'limen-usage--answer herdr-usage-functions)))))

(ert-deftest limen-usage-takes-the-count-an-event-carries ()
  (should (equal (limen-usage-of '((hook_event_name . "PostModelSwitch")
                                   (to_model . "claude-opus-5[1m]")
                                   (context_tokens . 535684)))
                 '(535684 . 1000000)))
  (should (equal (limen-usage-of '((hook_event_name . "SessionStart")
                                   (model . "claude-opus-5")
                                   (context_tokens . 135600)))
                 '(135600 . 200000)))
  (should-not (limen-usage-of '((hook_event_name . "SessionStart")
                                (context_tokens . 0))))
  (should-not (limen-usage-of '((hook_event_name . "Stop")))))

(ert-deftest limen-usage-reads-no-transcript-for-an-event-it-counts-on-a-count ()
  (let (scheduled)
    (cl-letf (((symbol-function 'run-at-time)
               (lambda (_time _repeat function &rest arguments)
                 (push (cons function arguments) scheduled))))
      (limen-usage--report-event
       "claude"
       '((hook_event_name . "PostModelSwitch") (to_model . "claude-opus-5")
         (context_tokens . 135600) (server . "/tmp/alpha.sock") (pane . "%1")
         (transcript_path . "/tmp/a.jsonl"))
       nil nil)
      (should (equal scheduled
                     '((limen-usage-report
                        "/tmp/alpha.sock" "%1" (135600 . 200000)))))
      (setq scheduled nil)
      (limen-usage--report-event
       "claude"
       '((hook_event_name . "UserPromptSubmit") (server . "/tmp/alpha.sock")
         (pane . "%1") (transcript_path . "/tmp/a.jsonl"))
       nil nil)
      (should-not scheduled))))

(ert-deftest limen-usage-leaves-the-hook-filter-before-reading-or-reporting ()
  (let (scheduled)
    (cl-letf (((symbol-function 'run-at-time)
               (lambda (time repeat function &rest arguments)
                 (push (list time repeat function arguments) scheduled)))
              ((symbol-function 'herdr-api-pane-report-metadata)
               (lambda (&rest _) (ert-fail "reported from inside the hook"))))
      (should-not (limen-usage--report-event
                   "claude"
                   '((hook_event_name . "Stop") (server . "/tmp/alpha.sock")
                     (pane . "%1") (transcript_path . "/tmp/a.jsonl"))
                   nil nil))
      (should (equal scheduled
                     '((0 nil limen-usage--report
                          ("/tmp/alpha.sock" "%1" "/tmp/a.jsonl" claude nil nil)))))
      (setq scheduled nil)
      (limen-usage--report-event
       "claude"
       '((hook_event_name . "Stop") (server . "/tmp/alpha.sock") (pane . "%1"))
       nil nil)
      (should-not scheduled))))

(provide 'limen-usage-tests)
;;; limen-usage-tests.el ends here

(ert-deftest limen-usage-takes-the-window-an-event-names ()
  (should (equal (limen-usage-of '((hook_event_name . "Stop")
                                   (context_tokens . 48135)
                                   (context_window . 258400)))
                 '(48135 . 258400)))
  (should (equal (limen-usage-of '((hook_event_name . "Stop")
                                   (context_tokens . 48135)
                                   (context_window . 400)))
                 '(48135 . 200000))))

(ert-deftest limen-usage-reads-a-transcript-on-the-window-its-status-line-named ()
  (let ((limen-usage--session-windows (make-hash-table :test #'equal))
        (file (limen-usage-tests--transcript
               (list (limen-usage-tests--answer "claude-opus-5-5" 188000))))
        scheduled reported)
    (unwind-protect
        (cl-letf (((symbol-function 'run-at-time)
                   (lambda (_time _repeat function &rest arguments)
                     (push (cons function arguments) scheduled)))
                  ((symbol-function 'limen-usage-report)
                   (lambda (_server _pane usage) (push usage reported))))
          (limen-usage--report-event
           "claude"
           `((hook_event_name . "StatusLine") (session_id . "s")
             (context_window . 1000000) (server . "/tmp/alpha.sock")
             (pane . "%1") (transcript_path . ,file))
           nil nil)
          (limen-usage--report-event
           "claude"
           `((hook_event_name . "Stop") (session_id . "s")
             (server . "/tmp/alpha.sock") (pane . "%1")
             (transcript_path . ,file))
           nil nil)
          (should (equal (mapcar #'last scheduled) '((1000000) (1000000))))
          (dolist (call scheduled) (apply (car call) (cdr call)))
          (should (equal reported '((188000 . 1000000) (188000 . 1000000)))))
      (delete-file file))))

(ert-deftest limen-usage-reads-back-the-window-a-pane-carries-for-its-session ()
  (skip-unless (require 'herdr-usage nil t))
  (let ((limen-usage--session-windows (make-hash-table :test #'equal))
        (file (limen-usage-tests--transcript
               (list (limen-usage-tests--answer "claude-opus-5-5" 150000))))
        (pane '((pane_id . "%1")
                (agent_session . ((kind . "id") (value . "s")))
                (tokens . ((context . "120k/1M")))))
        reported)
    (unwind-protect
        (cl-letf (((symbol-function 'herdr-request-async)
                   (lambda (method _params callback &optional _errback _timeout)
                     (should (equal method "pane.get"))
                     (funcall callback `((type . "pane") (pane . ,pane)))))
                  ((symbol-function 'limen-usage-report)
                   (lambda (_server _pane usage) (push usage reported))))
          (limen-usage--report "/tmp/alpha.sock" "%1" file 'claude "s" nil)
          (should (equal reported '((150000 . 1000000))))
          (should (equal (gethash "s" limen-usage--session-windows) 1000000))
          (setq reported nil)
          (limen-usage--report "/tmp/alpha.sock" "%1" file 'claude "other" nil)
          (should (equal reported '((150000 . 200000))))
          (should-not (gethash "other" limen-usage--session-windows)))
      (delete-file file))))

(ert-deftest limen-usage-passes-over-an-agent-already-counted ()
  (let ((limen-usage-token "context"))
    (should (limen-usage--reported-p '((tokens . ((context . "48k/258k"))))))
    (should-not (limen-usage--reported-p '((tokens . ((context . ""))))))
    (should-not (limen-usage--reported-p '((tokens . ((model . "opus"))))))
    (should-not (limen-usage--reported-p '((pane_id . "%1")))))
  (let ((limen-usage-token "held"))
    (should (limen-usage--reported-p '((tokens . ((held . "1k/200k"))))))
    (should-not (limen-usage--reported-p '((tokens . ((context . "1k/200k"))))))))

(ert-deftest limen-usage-backfill-reads-nothing-for-a-counted-agent ()
  (let ((limen-usage-token "context")
        read reported)
    (cl-letf (((symbol-function 'limen-usage--agent-answer)
               (lambda (entry) (push entry read) nil))
              ((symbol-function 'limen-usage-report)
               (lambda (&rest arguments) (push arguments reported) t)))
      (should (= (limen-usage-backfill
                  '(("/tmp/a.sock" . ((pane_id . "%1")
                                      (tokens . ((context . "48k/258k")))))))
                 0))
      (should-not read)
      (should-not reported))))

(ert-deftest limen-usage-takes-the-token-name-from-whatever-reads-it ()
  (let ((limen-usage-token nil))
    (let ((herdr-usage-context-token "window"))
      (should (equal (limen-usage-token) "window")))
    (should (equal (limen-usage-token) "context")))
  (let ((limen-usage-token "held")
        (herdr-usage-context-token "window"))
    (should (equal (limen-usage-token) "held"))))
