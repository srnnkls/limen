;;; limen-review-tests.el --- Review threads against scholia -*- lexical-binding: t; -*-

(require 'cl-lib)
(require 'ert)
(require 'scholia)
(require 'scholia-core)
(require 'scholia-test-helper)
(require 'scholia-export)
(require 'limen-review)
(require 'limen-fixtures-tests)
(require 'limen-scholia)

(defvar herdr-agent-event-functions)
(defvar scholia-review-send-function)
(defvar scholia-export-directory)

(defmacro limen-review-tests--with-store (file &rest body)
  "Run BODY with FILE bound to a fresh annotated file and a session store."
  (declare (indent 1) (debug (symbolp body)))
  `(scholia-test-with-session-directory
     (let* ((root (file-truename (make-temp-file "limen-review-root" t)))
            (,file (expand-file-name "code.el" root)))
       (unwind-protect
           (progn
             (with-temp-file ,file (insert "alpha\nbeta\ngamma\n"))
             ,@body)
         (delete-directory root t)))))

(ert-deftest limen-review-thread-status-reads-the-thread-from-the-store ()
  (limen-review-tests--with-store file
    (let* ((session-file (scholia-session-file "review"))
           (root (scholia-db-add-root session-file file 1 2 "Why alpha?"))
           (now "2026-12-17T12:00:00+0100")
           (reply (scholia-db-add-reply-with-send
                   session-file file
                   (scholia-db-make-annotation
                    (scholia-db-make-id) "And beta?" nil nil nil nil nil
                    (scholia-db-annotation-id root))
                   (scholia-db-make-send :kind 'agent :agent "reviewer"
                                         :queued now :session-id "s1"
                                         :typing now :typed now)))
           (send-id (scholia-db-send-id
                     (car (scholia-db-annotation-sends reply)))))
      (should-not (limen-review-thread-status "review" root))
      (should (eq (limen-review-thread-status "review" reply) 'typed))
      (scholia-db-update-send session-file (scholia-db-annotation-id reply)
                              send-id :delivered now)
      (let ((stored (car (last (scholia-db-record-annotations
                                (scholia-db-record session-file file))))))
        (should (eq (limen-review-thread-status "review" stored) 'delivered))
        (scholia-db-add-agent-turn
         session-file file
         (scholia-db-annotation-set-agent
          (scholia-db-make-annotation
           (scholia-db-make-id) "Both are fine." nil nil nil nil nil
           (scholia-db-annotation-id stored))
          "reviewer" "s1" "p1"))
        (should (eq (limen-review-thread-status "review" stored) 'answered))))))

(ert-deftest limen-review-start-binds-the-session-table-or-leaves-it ()
  (limen-review-tests--with-store file
    (ignore file)
    (let ((limen-review--agents (make-hash-table :test #'equal))
          (session-file (scholia-session-file "review"))
          (context (limen-make-request :interface 'cli
                                       :project-root default-directory)))
      (puthash "coder" (limen-review--make-agent :name "coder" :server "/s"
                                                 :terminal "t8" :harness "codex")
               limen-review--agents)
      (puthash "reviewer" (limen-review--make-agent :name "reviewer" :server "/s"
                                                    :terminal "t7" :harness "claude")
               limen-review--agents)
      (cl-letf (((symbol-function 'limen-review--hooked-harness-p)
                 (lambda (kind) (equal kind "claude"))))
        (should-error (limen-review--start-operation
                       '((session . "review") (agent . "coder")) context)
                      :type 'limen-operation-failed)
        (should-not (limen-review-binding "review"))
        (limen-review--start-operation '((session . "review") (agent . "reviewer"))
                                       context)
        (should (equal (scholia-db-session-review-agent session-file) "reviewer"))
        (should (equal (limen-review-binding "review") "reviewer"))))))

(defun limen-review-tests--reply (session-file file parent text &rest sends)
  "Store TEXT answering PARENT in FILE of SESSION-FILE, carrying SENDS."
  (let ((reply (scholia-db-make-annotation (scholia-db-make-id) text nil nil nil nil nil
                                           (scholia-db-annotation-id parent))))
    (if sends
        (let ((stored (scholia-db-add-reply-with-send session-file file reply (car sends))))
          (dolist (send (cdr sends))
            (scholia-db-add-send-batch session-file
                                       (list (scholia-db-annotation-id stored)) send))
          stored)
      (scholia-db-add-reply session-file file reply)
      reply)))

(defun limen-review-tests--stored (session-file file id)
  "Return the turn ID of FILE as SESSION-FILE stores it."
  (seq-find (lambda (turn) (equal (scholia-db-annotation-id turn) id))
            (scholia-db-record-annotations (scholia-db-record session-file file))))

(defun limen-review-tests--review-sends (session-file file id)
  "Return the review sends the turn ID of FILE carries in SESSION-FILE."
  (seq-filter #'scholia-db-send-review-p
              (scholia-db-annotation-sends
               (limen-review-tests--stored session-file file id))))

(defun limen-review-tests--thread (session-file file)
  "Return the first thread of FILE in SESSION-FILE, its root first."
  (car (limen-review-threads
        (scholia-db-record-annotations (scholia-db-record session-file file)))))

(ert-deftest limen-review-payload-introduces-a-thread-once-per-receiver ()
  (limen-review-tests--with-store file
    (let* ((scholia-export-directory (file-name-directory file))
           (session-file (scholia-session-file "review"))
           (root (scholia-db-add-root session-file file 1 2 "Why alpha?"))
           (first (limen-review--make-receiver :session-id "s1" :transcript "/t/s1.jsonl"))
           (second (limen-review--make-receiver :session-id "s2" :transcript "/t/s2.jsonl"))
           (typed (limen-review-tests--reply
                   session-file file root "And beta?"
                   (append (scholia-db-make-send :kind 'agent :agent "reviewer"
                                                 :session-id "s1")
                           '(:queued "q" :typing "t" :typed "d"))))
           (thread (limen-review-tests--thread session-file file)))
      (should (equal (limen-review-payload "review" file thread root second)
                     (string-join
                      (list (format "[thread %s] @code.el:1-2"
                                    (scholia-db-annotation-id root))
                            "> alpha" "> beta"
                            (format "Review session review; `limen annotations show %s` prints the thread."
                                    (scholia-db-annotation-id root))
                            (format "[%s] Why alpha?" (scholia-db-annotation-id root)))
                      "\n")))
      (should (equal (limen-review-payload "review" file thread typed first)
                     (string-join
                      (list (format "[thread %s] @code.el:1-2"
                                    (scholia-db-annotation-id root))
                            (format "[%s] And beta?" (scholia-db-annotation-id typed)))
                      "\n")))
      (let ((send-id (scholia-db-send-id
                      (car (scholia-db-annotation-sends
                            (limen-review-tests--stored
                             session-file file (scholia-db-annotation-id typed)))))))
        (should (string-match-p "Review session review"
                                (limen-review-payload "review" file thread typed
                                                      first send-id)))))))

(ert-deftest limen-review-send-queues-each-turn-once-for-its-agent ()
  (limen-review-tests--with-store file
    (let* ((session-file (scholia-session-file "review"))
           (root (scholia-db-add-root session-file file 1 1 "Why alpha?"))
           (other (scholia-db-add-root session-file file 3 3 "And gamma?"
                                       :review-agent "other"))
           (answer (scholia-db-add-agent-turn
                    session-file file
                    (scholia-db-annotation-set-agent
                     (scholia-db-make-annotation (scholia-db-make-id) "Fine." nil nil nil
                                                 nil nil (scholia-db-annotation-id root))
                     "reviewer" "s1" "p1")))
           (entries (lambda ()
                      (let ((scholia-review-send-function #'limen-review-send))
                        (scholia-thread-select-send
                         session-file
                         (list (cons file (scholia-db-record-annotations
                                           (scholia-db-record session-file file)))))))))
      (ignore answer)
      (scholia-db-set-session-value session-file "review-agent" "reviewer")
      (limen-review-send "review" (funcall entries))
      (let ((sends (limen-review-tests--review-sends
                    session-file file (scholia-db-annotation-id root))))
        (should (= (length sends) 1))
        (should (equal (scholia-db-send-agent (car sends)) "reviewer"))
        (should (eq (limen-review-send-state (car sends)) 'queued)))
      (should (equal (mapcar #'scholia-db-send-agent
                             (limen-review-tests--review-sends
                              session-file file (scholia-db-annotation-id other)))
                     '("other")))
      (should-not (funcall entries))
      (limen-review-send "review" (list (list file root other)))
      (should (= (length (limen-review-tests--review-sends
                          session-file file (scholia-db-annotation-id root)))
                 1))
      (should (= (length (limen-review-tests--review-sends
                          session-file file (scholia-db-annotation-id other)))
                 1)))))

(ert-deftest limen-review-mode-delivers-bound-sessions-from-scholia ()
  (let ((limen-hooks--subscriptions nil)
        (limen-hooks-event-functions nil)
        (herdr-agent-event-functions nil)
        (scholia-review-send-function nil))
    (cl-letf (((symbol-function 'limen-hooks-request-install) #'ignore)
              ((symbol-function 'limen-hooks--remove-groups) #'ignore)
              ((symbol-function 'herdr-agent-list-async) #'ignore))
      (unwind-protect
          (progn
            (limen-review-mode 1)
            (should (eq scholia-review-send-function #'limen-review-send))
            (limen-review-mode -1)
            (should-not scholia-review-send-function))
        (limen-review-mode -1)))))

(defvar herdr-socket-path)
(defvar scholia-session-switch-hook)
(defvar scholia-session)

(defconst limen-review-tests--socket "/tmp/alpha.sock")

(defvar limen-review-tests--typed nil
  "Typing requests made, newest first.
Each is (SOCKET METHOD PARAMS CALLBACK ERRBACK TIMEOUT).")

(defmacro limen-review-tests--fresh (&rest body)
  "Run BODY with empty review state."
  (declare (indent 0) (debug (body)))
  `(let ((limen-review--agents (make-hash-table :test #'equal))
         (limen-review--panes (make-hash-table :test #'equal))
         (limen-review--receivers (make-hash-table :test #'equal))
         (limen-review--fallbacks (make-hash-table :test #'equal))
         (limen-review--queue (make-hash-table :test #'equal))
         (limen-review--busy (make-hash-table :test #'equal))
         (limen-review--deliveries (make-hash-table :test #'equal))
         (limen-review--scans (make-hash-table :test #'equal))
         (limen-review--typing (make-hash-table :test #'equal))
         (limen-review--missed (make-hash-table :test #'equal))
         (limen-review--prompts (make-hash-table :test #'equal))
         (limen-review--carried (make-hash-table :test #'equal))
         (limen-review--indexed nil))
     ,@body))

(defmacro limen-review-tests--typing (&rest body)
  "Run BODY with empty review state, recording typing requests.
Every synchronous herdr call fails (TR-6)."
  (declare (indent 0) (debug (body)))
  `(limen-review-tests--fresh
     (let ((limen-review-tests--typed nil))
       (cl-letf (((symbol-function 'herdr-request)
                  (lambda (&rest _) (error "Synchronous herdr-request")))
                 ((symbol-function 'herdr-agent-get)
                  (lambda (&rest _) (error "Synchronous herdr-agent-get")))
                 ((symbol-function 'herdr-agent-status)
                  (lambda (&rest _) (error "Synchronous herdr-agent-status")))
                 ((symbol-function 'herdr-request-async)
                  (lambda (method params callback &optional errback timeout)
                    (push (list herdr-socket-path method params callback errback timeout)
                          limen-review-tests--typed))))
         ,@body))))

(defun limen-review-tests--agent (status &optional terminal name)
  "Report herdr agent NAME in TERMINAL with STATUS, nil for none."
  (limen-review--on-herdr-event
   limen-review-tests--socket "status"
   `((terminal_id . ,(or terminal "t7")) (name . ,(or name "reviewer"))
     (agent . "claude") (agent_status . ,status) (cwd . "/src/project"))))

(defun limen-review-tests--session-start (session-id &optional pane)
  "Report a SessionStart of receiver SESSION-ID in PANE."
  (limen-review--on-event
   "claude"
   `((hook_event_name . "SessionStart") (session_id . ,session-id)
     (transcript_path . ,(format "/transcripts/%s.jsonl" session-id))
     (server . ,limen-review-tests--socket) (pane . ,(or pane "t7")))
   nil nil))

(defun limen-review-tests--text (request)
  "Return the text typing REQUEST carries."
  (alist-get 'text (nth 2 request)))

(defun limen-review-tests--state (session-file file id)
  "Return the states of the review sends turn ID of FILE holds."
  (mapcar #'limen-review-send-state
          (limen-review-tests--review-sends session-file file id)))

(defun limen-review-tests--bound (session-file &optional name)
  "Bind the session in SESSION-FILE to agent NAME, reviewer by default."
  (scholia-db-set-session-value session-file "review-agent" (or name "reviewer")))

(ert-deftest limen-review-accept-types-a-turn-once-the-agent-turns-idle ()
  (limen-review-tests--with-store file
    (limen-review-tests--typing
      (let* ((session-file (scholia-session-file "review"))
             (root (scholia-db-add-root session-file file 1 2 "Why alpha?")))
        (limen-review-tests--bound session-file)
        (limen-review-tests--agent "working")
        (limen-review-tests--session-start "s1")
        (let* ((turn (limen-review-accept "review" file
                                          (scholia-db-annotation-id root) "And beta?"))
               (id (scholia-db-annotation-id turn)))
          (should (equal (scholia-db-annotation-reply-to turn)
                         (scholia-db-annotation-id root)))
          (should-not limen-review-tests--typed)
          (should (equal (limen-review-tests--state session-file file id) '(queued)))
          (limen-review-tests--agent "idle")
          (should (= (length limen-review-tests--typed) 1))
          (pcase-let ((`(,socket ,method ,params ,callback ,_errback ,timeout)
                       (car limen-review-tests--typed)))
            (should (equal socket (limen-server-key limen-review-tests--socket)))
            (should (equal method "terminal.send"))
            (should (equal (alist-get 'terminal params) "t7"))
            (should (string-match-p (regexp-quote (format "[%s] And beta?" id))
                                    (alist-get 'text params)))
            (should (string-match-p "Review session review" (alist-get 'text params)))
            (should (> timeout 60))
            (let ((send (car (limen-review-tests--review-sends session-file file id))))
              (should (eq (limen-review-send-state send) 'typing))
              (should (equal (scholia-db-send-agent send) "reviewer"))
              (should (equal (scholia-db-send-session-id send) "s1"))
              (should (equal (scholia-db-send-transcript send) "/transcripts/s1.jsonl")))
            (funcall callback '((status . "working"))))
          (should (equal (limen-review-tests--state session-file file id) '(typed)))
          (limen-review-tests--agent "working")
          (limen-review-tests--agent "idle")
          (should (= (length limen-review-tests--typed) 1)))))))

(ert-deftest limen-review-rebuild-types-queued-turns-once-and-never-typing-ones ()
  (limen-review-tests--with-store file
    (let* ((session-file (scholia-session-file "review"))
           (root (scholia-db-add-root session-file file 1 1 "Why alpha?"))
           (other (scholia-db-add-root session-file file 3 3 "And gamma?"))
           (typing (limen-review-tests--reply
                    session-file file other "Still there?"
                    (append (scholia-db-make-send :kind 'agent :agent "reviewer"
                                                  :session-id "s1")
                            '(:queued "q" :typing "t"))))
           queued)
      (limen-review-tests--bound session-file)
      (limen-review-tests--typing
        (limen-review-tests--agent "working")
        (setq queued (scholia-db-annotation-id
                      (limen-review-accept "review" file
                                           (scholia-db-annotation-id root) "And beta?")))
        (should-not limen-review-tests--typed))
      (limen-review-tests--typing
        (limen-review-tests--session-start "s1")
        (limen-review--rebuild "review")
        (limen-review--rebuild "review")
        (should (= (length (gethash "reviewer" limen-review--queue)) 1))
        (should-not limen-review-tests--typed)
        (limen-review-tests--agent "idle")
        (should (= (length limen-review-tests--typed) 1))
        (should (string-match-p (regexp-quote (format "[%s] And beta?" queued))
                                (limen-review-tests--text
                                 (car limen-review-tests--typed))))
        (funcall (nth 3 (car limen-review-tests--typed)) nil)
        (limen-review--rebuild "review")
        (limen-review-tests--agent "working")
        (limen-review-tests--agent "idle")
        (should (= (length limen-review-tests--typed) 1))
        (should (equal (limen-review-tests--state session-file file queued) '(typed)))
        (should (equal (limen-review-tests--state
                        session-file file (scholia-db-annotation-id typing))
                       '(typing)))))))

(ert-deftest limen-review-root-agent-overrides-the-session-binding ()
  (limen-review-tests--with-store file
    (limen-review-tests--typing
      (let* ((session-file (scholia-session-file "review"))
             (root (scholia-db-add-root session-file file 1 1 "Why alpha?"
                                        :review-agent "other")))
        (limen-review-tests--bound session-file)
        (limen-review-tests--agent "idle" "t7" "reviewer")
        (limen-review-tests--agent "idle" "t8" "other")
        (limen-review-tests--session-start "s1" "t7")
        (limen-review-tests--session-start "s2" "t8")
        (let ((id (scholia-db-annotation-id
                   (limen-review-accept "review" file
                                        (scholia-db-annotation-id root) "And beta?"))))
          (should (= (length limen-review-tests--typed) 1))
          (should (equal (alist-get 'terminal (nth 2 (car limen-review-tests--typed)))
                         "t8"))
          (let ((send (car (limen-review-tests--review-sends session-file file id))))
            (should (equal (scholia-db-send-agent send) "other"))
            (should (equal (scholia-db-send-session-id send) "s2"))))))))

(ert-deftest limen-review-turns-wait-for-a-known-agent-and-a-receiver ()
  (limen-review-tests--with-store file
    (limen-review-tests--typing
      (let* ((session-file (scholia-session-file "review"))
             (root (scholia-db-add-root session-file file 1 1 "Why alpha?"))
             (first (progn (limen-review-tests--bound session-file)
                           (limen-review-accept "review" file
                                                (scholia-db-annotation-id root)
                                                "And beta?"))))
        (should-not (limen-review-resolve-agent "reviewer"))
        (let ((second (limen-review-accept "review" file
                                           (scholia-db-annotation-id root) "Gamma?")))
          (should-not limen-review-tests--typed)
          (limen-review-tests--agent nil)
          (should-not limen-review-tests--typed)
          (should (equal (limen-review-tests--state
                          session-file file (scholia-db-annotation-id second))
                         '(queued)))
          (limen-review-tests--session-start "s1")
          (should (= (length limen-review-tests--typed) 1))
          (should (equal (limen-review-tests--state
                          session-file file (scholia-db-annotation-id second))
                         '(queued)))
          (funcall (nth 3 (car limen-review-tests--typed)) nil)
          (should (= (length limen-review-tests--typed) 2))
          (should (string-match-p "Gamma\\?" (limen-review-tests--text
                                              (car limen-review-tests--typed))))
          (should-not (string-match-p "Review session"
                                      (limen-review-tests--text
                                       (car limen-review-tests--typed))))
          (ignore first))))))

(ert-deftest limen-review-types-one-thread-per-prompt ()
  (limen-review-tests--with-store file
    (limen-review-tests--typing
      (let* ((session-file (scholia-session-file "review"))
             (one (scholia-db-add-root session-file file 1 1 "Why alpha?"))
             (two (scholia-db-add-root session-file file 3 3 "And gamma?")))
        (limen-review-tests--bound session-file)
        (limen-review-tests--agent "idle")
        (limen-review-tests--session-start "s1")
        (limen-review-accept "review" file (scholia-db-annotation-id one) "First")
        (let ((second (scholia-db-annotation-id
                       (limen-review-accept "review" file
                                            (scholia-db-annotation-id two) "Second"))))
          (should (= (length limen-review-tests--typed) 1))
          (funcall (nth 3 (car limen-review-tests--typed)) nil)
          (should (= (length limen-review-tests--typed) 1))
          (limen-review-tests--agent "working")
          (should (= (length limen-review-tests--typed) 1))
          (limen-review-tests--agent "done")
          (should (= (length limen-review-tests--typed) 2))
          (should (string-match-p "\\] Second" (limen-review-tests--text
                                                (car limen-review-tests--typed))))
          (funcall (nth 4 (car limen-review-tests--typed))
                   '(herdr-error "Timed out"))
          (should (equal (limen-review-tests--state session-file file second)
                         '(typing)))
          (limen-review-tests--agent "idle")
          (should (= (length limen-review-tests--typed) 2)))))))

(ert-deftest limen-review-legacy-sends-type-nothing-once-bound ()
  (limen-review-tests--with-store file
    (limen-review-tests--typing
      (let* ((session-file (scholia-session-file "review"))
             (root (scholia-db-add-root session-file file 1 1 "Why alpha?")))
        (scholia-db-add-send-batch session-file (list (scholia-db-annotation-id root))
                                   (scholia-db-make-send :kind 'agent :target "t7"))
        (limen-review-tests--bound session-file)
        (limen-review-tests--agent "idle")
        (limen-review-tests--session-start "s1")
        (limen-review--rebuild "review")
        (should-not (let ((scholia-review-send-function #'limen-review-send))
                      (scholia-thread-select-send
                       session-file
                       (list (cons file (scholia-db-record-annotations
                                         (scholia-db-record session-file file)))))))
        (should-not limen-review-tests--typed)))))

(ert-deftest limen-review-mode-rebuilds-the-queue-on-enable-and-switch ()
  (limen-review-tests--with-store file
    (let ((limen-hooks--subscriptions nil)
          (limen-hooks-event-functions nil)
          (herdr-agent-event-functions nil)
          (scholia-session-switch-hook nil)
          (scholia-review-send-function nil)
          (session-file (scholia-session-file "review"))
          id)
      (limen-review-tests--typing
        (let ((root (scholia-db-add-root session-file file 1 1 "Why alpha?")))
          (limen-review-tests--bound session-file)
          (setq id (scholia-db-annotation-id
                    (limen-review-accept "review" file
                                         (scholia-db-annotation-id root) "And beta?")))))
      (limen-review-tests--typing
        (cl-letf (((symbol-function 'limen-hooks-request-install) #'ignore)
                  ((symbol-function 'limen-hooks--remove-groups) #'ignore)
                  ((symbol-function 'herdr-server-key)
                   (lambda () (limen-server-key limen-review-tests--socket)))
                  ((symbol-function 'herdr-agent-list-async) #'ignore))
          (unwind-protect
              (progn
                (limen-review-mode 1)
                (should (memq #'limen-review--rebuild-current scholia-session-switch-hook))
                (should (= (length (gethash "reviewer" limen-review--queue)) 1))
                (clrhash limen-review--queue)
                (let ((scholia-session "review"))
                  (run-hooks 'scholia-session-switch-hook))
                (should (= (length (gethash "reviewer" limen-review--queue)) 1))
                (limen-review-tests--session-start "s1")
                (limen-review-tests--agent "idle")
                (should (= (length limen-review-tests--typed) 1))
                (should (equal (limen-review-tests--state session-file file id)
                               '(typing)))
                (limen-review-mode -1)
                (should-not (memq #'limen-review--rebuild-current
                                  scholia-session-switch-hook))
                (should (= (hash-table-count limen-review--queue) 0)))
            (limen-review-mode -1)))))))

;;; Delivery

(defun limen-review-tests--transcript (prompt other)
  "Write a Claude transcript whose prompts carry PROMPT and the rest OTHER."
  (limen-fixtures-transcript-file 'claude prompt other))

(defun limen-review-tests--stop (session-id transcript)
  "Report the Stop of receiver SESSION-ID writing TRANSCRIPT in pane t7."
  (limen-review--on-event
   "claude"
   `((hook_event_name . "Stop") (session_id . ,session-id)
     (transcript_path . ,transcript)
     (server . ,limen-review-tests--socket) (pane . "t7"))
   nil nil))

(defun limen-review-tests--await-scans ()
  "Wait until no transcript scan runs or awaits its sentinel."
  (while (seq-some #'limen-review-scan-process (hash-table-values limen-review--scans))
    (accept-process-output nil 0.05)))

(ert-deftest limen-review-stop-confirms-typed-turns-and-failed-typing ()
  "AC-7, AC-21: a typing errback does not keep a turn from being delivered."
  (limen-review-tests--with-store file
    (limen-review-tests--typing
      (let* ((session-file (scholia-session-file "review"))
             (root (scholia-db-add-root session-file file 1 2 "Why alpha?")))
        (limen-review-tests--bound session-file)
        (limen-review-tests--agent "idle")
        (limen-review-tests--session-start "s1")
        (let ((first (scholia-db-annotation-id
                      (limen-review-accept "review" file (scholia-db-annotation-id root)
                                           "And \"beta\"?\nSee below."))))
          (funcall (nth 3 (car limen-review-tests--typed)) nil)
          (limen-review-tests--agent "working")
          (limen-review-tests--agent "idle")
          (let* ((second (scholia-db-annotation-id
                          (limen-review-accept "review" file
                                               (scholia-db-annotation-id root) "Gamma?")))
                 (texts (mapcar #'limen-review-tests--text limen-review-tests--typed))
                 (transcript (limen-review-tests--transcript
                              (string-join (reverse texts) "\n\n") "unrelated")))
            (unwind-protect
                (progn
                  (should (= (length texts) 2))
                  (funcall (nth 4 (car limen-review-tests--typed))
                           '(herdr-error "Timed out"))
                  (should (equal (limen-review-tests--state session-file file first)
                                 '(typed)))
                  (should (equal (limen-review-tests--state session-file file second)
                                 '(typing)))
                  (limen-review-tests--stop "s1" transcript)
                  (limen-review-tests--await-scans)
                  (should (equal (limen-review-tests--state session-file file first)
                                 '(delivered)))
                  (should (equal (limen-review-tests--state session-file file second)
                                 '(delivered)))
                  (should-not (gethash "s1" limen-review--deliveries)))
              (delete-file transcript))))))))

(ert-deftest limen-review-header-in-tool-output-delivers-nothing ()
  "AC-19: `annotations show' output quoting the header is no delivery."
  (limen-review-tests--with-store file
    (limen-review-tests--typing
      (let* ((session-file (scholia-session-file "review"))
             (root (scholia-db-add-root session-file file 1 2 "Why alpha?")))
        (limen-review-tests--bound session-file)
        (limen-review-tests--agent "idle")
        (limen-review-tests--session-start "s1")
        (let* ((id (scholia-db-annotation-id
                    (limen-review-accept "review" file (scholia-db-annotation-id root)
                                         "And beta?")))
               (transcript (limen-review-tests--transcript
                            "Something else" (format "[%s] And beta?" id))))
          (unwind-protect
              (progn
                (funcall (nth 3 (car limen-review-tests--typed)) nil)
                (limen-review-tests--stop "s1" transcript)
                (limen-review-tests--await-scans)
                (should (equal (limen-review-tests--state session-file file id) '(typed)))
                (should (= (length (gethash "s1" limen-review--deliveries)) 1)))
            (delete-file transcript)))))))

(ert-deftest limen-review-index-rebuilds-typing-sends-from-the-store ()
  "TR-3: a send typing when Emacs went down is scanned for after restart."
  (limen-review-tests--with-store file
    (let* ((session-file (scholia-session-file "review"))
           (root (scholia-db-add-root session-file file 1 1 "Why alpha?"))
           (typing (limen-review-tests--reply
                    session-file file root "Still there?"
                    (append (scholia-db-make-send :kind 'agent :agent "reviewer"
                                                  :session-id "s1"
                                                  :transcript "/transcripts/s1.jsonl")
                            '(:queued "q" :typing "t"))))
           (id (scholia-db-annotation-id typing))
           (transcript (limen-review-tests--transcript
                        (format "[thread %s] @code.el:1\n[%s] Still there?"
                                (scholia-db-annotation-id root) id)
                        "unrelated")))
      (limen-review-tests--bound session-file)
      (unwind-protect
          (limen-review-tests--typing
            (limen-review-tests--stop "s1" transcript)
            (limen-review-tests--await-scans)
            (should-not limen-review-tests--typed)
            (should (equal (limen-review-tests--state session-file file id)
                           '(delivered))))
        (delete-file transcript)))))

(defun limen-review-tests--status (session-file file id)
  "Return the status turn ID of FILE in SESSION-FILE draws."
  (limen-review-thread-status "review" (limen-review-tests--stored session-file file id)))

(ert-deftest limen-review-failed-typing-and-missed-scans-read-unconfirmed ()
  "AC-8, AC-19, TR-3."
  (limen-review-tests--with-store file
    (limen-review-tests--typing
      (let* ((session-file (scholia-session-file "review"))
             (root (scholia-db-add-root session-file file 1 2 "Why alpha?")))
        (limen-review-tests--bound session-file)
        (limen-review-tests--agent "idle")
        (limen-review-tests--session-start "s1")
        (let* ((id (scholia-db-annotation-id
                    (limen-review-accept "review" file (scholia-db-annotation-id root)
                                         "And beta?")))
               (transcript (limen-review-tests--transcript
                            "Something else" (format "[%s] And beta?" id))))
          (unwind-protect
              (progn
                (should (eq (limen-review-tests--status session-file file id) 'typing))
                (funcall (nth 4 (car limen-review-tests--typed)) '(herdr-error "Lost"))
                (should (eq (limen-review-tests--status session-file file id)
                            'unconfirmed))
                (clrhash limen-review--deliveries)
                (limen-review--rebuild "review")
                (should (eq (limen-review-tests--status session-file file id)
                            'unconfirmed))
                (limen-review-tests--stop "s1" transcript)
                (limen-review-tests--await-scans)
                (should (eq (limen-review-tests--status session-file file id)
                            'unconfirmed)))
            (delete-file transcript)))))))

(ert-deftest limen-review-resend-rescans-and-types-only-what-is-still-absent ()
  "AC-8: resend types a turn the transcript still lacks, and only that."
  (limen-review-tests--with-store file
    (limen-review-tests--typing
      (let* ((session-file (scholia-session-file "review"))
             (root (scholia-db-add-root session-file file 1 2 "Why alpha?"))
             (other (scholia-db-add-root session-file file 3 3 "And gamma?")))
        (limen-review-tests--bound session-file)
        (limen-review-tests--agent "idle")
        (limen-review-tests--session-start "s1")
        (let* ((absent (scholia-db-annotation-id
                        (limen-review-accept "review" file
                                             (scholia-db-annotation-id root) "And beta?")))
               (arrived (progn
                          (funcall (nth 3 (car limen-review-tests--typed)) nil)
                          (limen-review-tests--agent "working")
                          (limen-review-tests--agent "idle")
                          (scholia-db-annotation-id
                           (limen-review-accept "review" file
                                                (scholia-db-annotation-id other)
                                                "Delta?"))))
               (transcript (limen-review-tests--transcript
                            "Something else" (format "[%s] And beta?" absent))))
          (unwind-protect
              (progn
                (funcall (nth 3 (car limen-review-tests--typed)) nil)
                (limen-review-tests--agent "working")
                (limen-review-tests--agent "idle")
                (should (= (length limen-review-tests--typed) 2))
                (limen-review-tests--stop "s1" transcript)
                (limen-review-tests--await-scans)
                (should (eq (limen-review-tests--status session-file file absent)
                            'unconfirmed))
                (should (eq (limen-review-tests--status session-file file arrived)
                            'unconfirmed))
                (with-temp-file transcript
                  (insert (limen-fixtures-transcript
                           'claude (format "[%s] Delta?" arrived)
                           (format "[%s] And beta?" absent))))
                (limen-review-resend "review" arrived)
                (limen-review-tests--await-scans)
                (should (= (length limen-review-tests--typed) 2))
                (should (equal (limen-review-tests--state session-file file arrived)
                               '(delivered)))
                (limen-review-resend "review" absent)
                (limen-review-tests--await-scans)
                (should (= (length limen-review-tests--typed) 3))
                (should (string-match-p (regexp-quote (format "[%s] And beta?" absent))
                                        (limen-review-tests--text
                                         (car limen-review-tests--typed))))
                (should (equal (limen-review-tests--state session-file file absent)
                               '(typed typing)))
                (should-error (limen-review-resend "review" absent) :type 'user-error)
                (should (= (length limen-review-tests--typed) 3)))
            (delete-file transcript)))))))

(defun limen-review-tests--resent (session-file file)
  "Type a turn of FILE in SESSION-FILE that its transcript lacks, then resend it.
The agent works while the resend is queued, so the new send waits.
Return the turn's id and the transcript."
  (let ((root (scholia-db-add-root session-file file 1 2 "Why alpha?"))
        (transcript (limen-review-tests--transcript "Something else" "unrelated")))
    (limen-review-tests--bound session-file)
    (limen-review-tests--agent "idle")
    (limen-review-tests--session-start "s1")
    (let ((id (scholia-db-annotation-id
               (limen-review-accept "review" file (scholia-db-annotation-id root)
                                    "And beta?"))))
      (funcall (nth 3 (car limen-review-tests--typed)) nil)
      (limen-review-tests--stop "s1" transcript)
      (limen-review-tests--await-scans)
      (limen-review-tests--agent "working")
      (limen-review-resend "review" id)
      (limen-review-tests--await-scans)
      (should (= (length limen-review-tests--typed) 1))
      (should (equal (limen-review-tests--state session-file file id) '(typed queued)))
      (list id transcript))))

(ert-deftest limen-review-resend-drops-a-send-whose-turn-arrived-before-typing ()
  "AC-8: an earlier send delivered between queue and type leaves nothing typed."
  (limen-review-tests--with-store file
    (limen-review-tests--typing
      (pcase-let* ((session-file (scholia-session-file "review"))
                   (`(,id ,transcript) (limen-review-tests--resent session-file file))
                   (earlier (car (limen-review-tests--review-sends session-file file id))))
        (unwind-protect
            (progn
              (scholia-db-update-send session-file id (scholia-db-send-id earlier)
                                      :delivered "2026-12-17T12:00:00+0100")
              (limen-review-tests--agent "idle")
              (should (= (length limen-review-tests--typed) 1))
              (should (equal (limen-review-tests--state session-file file id)
                             '(delivered dropped)))
              (should (eq (limen-review-tests--status session-file file id) 'delivered))
              (should-not (gethash "reviewer" limen-review--busy))
              (limen-review--rebuild "review")
              (should-not (gethash "reviewer" limen-review--queue))
              (should (= (length limen-review-tests--typed) 1)))
          (delete-file transcript))))))

(ert-deftest limen-review-resend-types-nothing-when-the-scan-before-typing-finds-it ()
  "AC-8: the record landing after the resend's scan still keeps the turn untyped.
The agent stays busy while that scan runs, so no other thread types meanwhile."
  (limen-review-tests--with-store file
    (limen-review-tests--typing
      (pcase-let* ((session-file (scholia-session-file "review"))
                   (`(,id ,transcript) (limen-review-tests--resent session-file file))
                   (other (scholia-db-add-root session-file file 3 3 "And gamma?")))
        (unwind-protect
            (progn
              (with-temp-file transcript
                (insert (limen-fixtures-transcript
                         'claude (format "[%s] And beta?" id) "unrelated")))
              (limen-review-tests--agent "idle")
              (should (gethash "reviewer" limen-review--busy))
              (limen-review-accept "review" file (scholia-db-annotation-id other) "Delta?")
              (should (= (length limen-review-tests--typed) 1))
              (limen-review-tests--await-scans)
              (should (equal (limen-review-tests--state session-file file id)
                             '(delivered dropped)))
              (should (= (length limen-review-tests--typed) 2))
              (should (string-match-p "Delta\\?" (limen-review-tests--text
                                                  (car limen-review-tests--typed))))
              (should-not (string-match-p "And beta\\?" (limen-review-tests--text
                                                         (car limen-review-tests--typed)))))
          (delete-file transcript))))))

(ert-deftest limen-review-resend-types-once-when-the-scan-before-typing-misses ()
  "AC-8: a resend still absent after its scan before typing is typed once."
  (limen-review-tests--with-store file
    (limen-review-tests--typing
      (pcase-let* ((session-file (scholia-session-file "review"))
                   (`(,id ,transcript) (limen-review-tests--resent session-file file)))
        (unwind-protect
            (progn
              (limen-review-tests--agent "idle")
              (should (= (length limen-review-tests--typed) 1))
              (limen-review-tests--agent "working")
              (limen-review-tests--agent "idle")
              (should (= (length limen-review-tests--typed) 1))
              (limen-review-tests--await-scans)
              (should (= (length limen-review-tests--typed) 2))
              (should (string-match-p (regexp-quote (format "[%s] And beta?" id))
                                      (limen-review-tests--text
                                       (car limen-review-tests--typed))))
              (should (equal (limen-review-tests--state session-file file id)
                             '(typed typing)))
              (limen-review-tests--agent "working")
              (limen-review-tests--agent "idle")
              (should (= (length limen-review-tests--typed) 2)))
          (delete-file transcript))))))

(defun limen-review-tests--slow-rg (directory)
  "Write into DIRECTORY an rg that searches a snapshot taken as it starts.
It touches the transcript's name with `.snapped' appended once the
snapshot is taken, then waits before searching it."
  (let ((program (expand-file-name "slow-rg" directory)))
    (with-temp-file program
      (insert "#!/bin/bash\n"
              "file=\"${!#}\"\n"
              "snapshot=\"$file.snapshot\"\n"
              "cp \"$file\" \"$snapshot\"\n"
              "touch \"$file.snapped\"\n"
              "sleep 0.3\n"
              "rg \"${@:1:$#-1}\" \"$snapshot\"\n"))
    (set-file-modes program #o755)
    program))

(ert-deftest limen-review-resend-joining-a-running-scan-waits-for-a-fresh-one ()
  "AC-8: a record landing during a scan already in flight keeps the resend untyped."
  (limen-review-tests--with-store file
    (limen-review-tests--typing
      (pcase-let* ((session-file (scholia-session-file "review"))
                   (`(,id ,transcript) (limen-review-tests--resent session-file file))
                   (limen-review-rg-program
                    (limen-review-tests--slow-rg (file-name-directory transcript))))
        (unwind-protect
            (progn
              (should (limen-review-scan (limen-review--scan-receiver "s1")))
              (while (not (file-exists-p (concat transcript ".snapped")))
                (accept-process-output nil 0.01))
              (with-temp-file transcript
                (insert (limen-fixtures-transcript
                         'claude (format "[%s] And beta?" id) "unrelated")))
              (limen-review-tests--agent "idle")
              (limen-review-tests--await-scans)
              (should (= (length limen-review-tests--typed) 1))
              (should (equal (limen-review-tests--state session-file file id)
                             '(delivered dropped))))
          (dolist (path (list transcript (concat transcript ".snapped")
                              (concat transcript ".snapshot")))
            (when (file-exists-p path)
              (delete-file path))))))))

(ert-deftest limen-review-resend-joining-a-scan-that-delivers-releases-the-agent ()
  "AC-8: the running scan confirming the last pending turn still calls the resend back."
  (limen-review-tests--with-store file
    (limen-review-tests--typing
      (pcase-let* ((session-file (scholia-session-file "review"))
                   (`(,id ,transcript) (limen-review-tests--resent session-file file))
                   (limen-review-rg-program
                    (limen-review-tests--slow-rg (file-name-directory transcript))))
        (unwind-protect
            (progn
              (with-temp-file transcript
                (insert (limen-fixtures-transcript
                         'claude (format "[%s] And beta?" id) "unrelated")))
              (should (limen-review-scan (limen-review--scan-receiver "s1")))
              (while (not (file-exists-p (concat transcript ".snapped")))
                (accept-process-output nil 0.01))
              (limen-review-tests--agent "idle")
              (limen-review-tests--await-scans)
              (should-not (gethash "reviewer" limen-review--busy))
              (should (= (length limen-review-tests--typed) 1))
              (should (equal (limen-review-tests--state session-file file id)
                             '(delivered dropped))))
          (dolist (path (list transcript (concat transcript ".snapped")
                              (concat transcript ".snapshot")))
            (when (file-exists-p path)
              (delete-file path))))))))

(ert-deftest limen-review-failed-typing-to-an-idle-agent-types-its-next-turn ()
  "AC-7: a request herdr failed leaves the idle agent free for the next turn."
  (limen-review-tests--with-store file
    (limen-review-tests--typing
      (let* ((session-file (scholia-session-file "review"))
             (root (scholia-db-add-root session-file file 1 2 "Why alpha?"))
             (other (scholia-db-add-root session-file file 3 3 "Why gamma?")))
        (limen-review-tests--bound session-file)
        (limen-review-tests--agent "idle")
        (limen-review-tests--session-start "s1")
        (limen-review-accept "review" file (scholia-db-annotation-id root) "And beta?")
        (should (= (length limen-review-tests--typed) 1))
        (funcall (nth 4 (car limen-review-tests--typed)) '(herdr-error "No herdr socket"))
        (limen-review-accept "review" file (scholia-db-annotation-id other) "And delta?")
        (should (= (length limen-review-tests--typed) 2))
        (should (string-match-p "And delta\\?"
                                (limen-review-tests--text (car limen-review-tests--typed))))))))

(ert-deftest limen-review-resend-without-rg-types-at-once ()
  "AC-8: with no rg to scan with, a resend types as soon as the agent takes it."
  (limen-review-tests--with-store file
    (limen-review-tests--typing
      (let* ((limen-review-rg-program "limen-review-tests-no-rg")
             (session-file (scholia-session-file "review"))
             (root (scholia-db-add-root session-file file 1 2 "Why alpha?")))
        (limen-review-tests--bound session-file)
        (limen-review-tests--agent "idle")
        (limen-review-tests--session-start "s1")
        (let ((id (scholia-db-annotation-id
                   (limen-review-accept "review" file (scholia-db-annotation-id root)
                                        "And beta?"))))
          (funcall (nth 3 (car limen-review-tests--typed)) nil)
          (limen-review-tests--agent "working")
          (limen-review-resend "review" id)
          (should (= (length limen-review-tests--typed) 1))
          (limen-review-tests--agent "idle")
          (should (= (length limen-review-tests--typed) 2))
          (should (equal (limen-review-tests--state session-file file id)
                         '(typed typing))))))))

;;; Ingest

(defun limen-review-tests--prompt (session-id prompt-id text)
  "Report the UserPromptSubmit of PROMPT-ID carrying TEXT from SESSION-ID in t7."
  (limen-review--on-event
   "claude"
   `((hook_event_name . "UserPromptSubmit") (session_id . ,session-id)
     (prompt_id . ,prompt-id) (prompt . ,text)
     (server . ,limen-review-tests--socket) (pane . "t7"))
   nil nil))

(defun limen-review-tests--answer (session-id prompt-id answer)
  "Report the Stop of PROMPT-ID from SESSION-ID in t7 answering ANSWER."
  (limen-review--on-event
   "claude"
   `((hook_event_name . "Stop") (session_id . ,session-id)
     (prompt_id . ,prompt-id) (last_assistant_message . ,answer)
     (server . ,limen-review-tests--socket) (pane . "t7"))
   nil nil))

(defun limen-review-tests--agent-turns (session-file file)
  "Return the agent turns FILE holds in SESSION-FILE."
  (seq-filter (lambda (turn) (eq (scholia-db-annotation-author-kind turn) 'agent))
              (scholia-db-record-annotations (scholia-db-record session-file file))))

(defmacro limen-review-tests--reviewing (&rest body)
  "Run BODY with a bound review session, its typed root and reloads recorded.
BODY sees SESSION-FILE, FILE, ROOT, the typed turn ID, its typed TEXT
and RELOADS, the (FILE SESSION) of each reload, newest first."
  (declare (indent 0) (debug (body)))
  `(limen-review-tests--with-store file
     (limen-review-tests--typing
       (let* ((session-file (scholia-session-file "review"))
              (root (scholia-db-add-root session-file file 1 2 "Why alpha?"))
              (reloads nil))
         (ignore root)
         (cl-letf (((symbol-function 'scholia-reload-annotations)
                    (lambda (file &optional session) (push (list file session) reloads))))
           (limen-review-tests--bound session-file)
           (limen-review-tests--agent "idle")
           (limen-review-tests--session-start "s1")
           (let* ((id (scholia-db-annotation-id
                       (limen-review-accept "review" file
                                            (scholia-db-annotation-id root)
                                            "And beta?")))
                  (text (limen-review-tests--text (car limen-review-tests--typed))))
             (funcall (nth 3 (car limen-review-tests--typed)) nil)
             ,@body))))))

(ert-deftest limen-review-stop-of-a-single-thread-prompt-is-an-agent-turn ()
  "FR-10, FR-19, AD-4: once per prompt, and never from an empty answer."
  (limen-review-tests--reviewing
    (limen-review-tests--prompt "s1" "p1" text)
    (setq reloads nil)
    (limen-review-tests--answer "s1" "p1" "Both are fine.")
    (let ((answers (limen-review-tests--agent-turns session-file file)))
      (should (= (length answers) 1))
      (let ((answer (car answers)))
        (should (equal (scholia-db-annotation-text answer) "Both are fine."))
        (should (equal (scholia-db-annotation-reply-to answer) id))
        (should (equal (scholia-db-annotation-agent answer) "reviewer"))
        (should (equal (scholia-db-annotation-session-id answer) "s1"))
        (should (equal (scholia-db-annotation-prompt-id answer) "p1"))
        (should (equal (mapcar #'limen-review-send-state
                               (scholia-db-annotation-sends answer))
                       '(delivered)))))
    (should (equal reloads `((,file "review"))))
    (should (eq (limen-review-tests--status session-file file id) 'answered))
    (limen-review-tests--prompt "s1" "p1" text)
    (limen-review-tests--answer "s1" "p1" "Both are fine.")
    (should (= (length (limen-review-tests--agent-turns session-file file)) 1))
    (limen-review-tests--prompt "s1" "p2" text)
    (limen-review-tests--answer "s1" "p2" "")
    (limen-review-tests--answer "s1" "p3" "Unasked.")
    (should (= (length (limen-review-tests--agent-turns session-file file)) 1))))

(ert-deftest limen-review-a-reply-during-the-prompt-suppresses-its-ingest ()
  "AC-2: the session answered through `annotations reply'; its Stop adds nothing."
  (limen-review-tests--reviewing
    (let ((limen-calling-agent-functions
           (list (lambda (_server pane) (and (equal pane "t7") "reviewer")))))
      (limen-review-tests--prompt "s1" "p1" text)
      (limen-scholia--reply-operation
       `((id . ,id) (text . "Because."))
       (limen-make-request :interface 'cli
                           :project-root (file-name-directory file)
                           :caller (limen--make-caller
                                    :server limen-review-tests--socket :terminal "t7")))
      (limen-review-tests--answer "s1" "p1" "Because, as I wrote.")
      (should (equal (mapcar #'scholia-db-annotation-text
                             (limen-review-tests--agent-turns session-file file))
                     '("Because."))))))

(ert-deftest limen-review-a-user-reply-in-a-bound-thread-goes-to-its-agent ()
  "FR-7, AD-13: `annotations reply' without a calling agent queues the turn."
  (limen-review-tests--reviewing
    (let* ((limen-review-mode t)
           (result (limen-scholia--reply-operation
                    `((id . ,id) (text . "And gamma?"))
                    (limen-make-request :interface 'emacs
                                        :project-root (file-name-directory file))))
           (turn (alist-get 'id result)))
      (should (equal (limen-review-tests--state session-file file turn) '(queued)))
      (limen-review-tests--agent "working")
      (limen-review-tests--agent "idle")
      (should (= (length limen-review-tests--typed) 2))
      (should (string-match-p (regexp-quote (format "[%s] And gamma?" turn))
                              (limen-review-tests--text (car limen-review-tests--typed)))))))

(ert-deftest limen-review-prompts-of-two-threads-or-mid-turn-ingest-nothing ()
  "AC-9."
  (limen-review-tests--reviewing
    (let* ((other (scholia-db-add-root session-file file 3 3 "And gamma?"))
           (second (progn
                     (limen-review-tests--agent "working")
                     (limen-review-tests--agent "idle")
                     (limen-review-accept "review" file
                                          (scholia-db-annotation-id other) "Delta?")))
           (both (concat text "\n\n"
                         (limen-review-tests--text (car limen-review-tests--typed)))))
      (should (= (length limen-review-tests--typed) 2))
      (should (string-match-p (regexp-quote (scholia-db-annotation-id second)) both))
      (limen-review-tests--prompt "s1" "p1" both)
      (limen-review-tests--answer "s1" "p1" "Two answers in one.")
      (limen-review-tests--prompt "s1" "p2" "Plain work, no review turn")
      (limen-review-tests--prompt "s1" "p3" text)
      (limen-review-tests--answer "s1" "p2" "Answer to the plain work.")
      (limen-review-tests--answer "s1" "p3" "Late.")
      (should-not (limen-review-tests--agent-turns session-file file)))))

;;; Context after rebuild

(ert-deftest limen-review-open-threads-are-the-agent-s-unanswered-ones ()
  "AC-10, AD-20: the binding or a root's agent decides; an answered thread is closed."
  (limen-review-tests--with-store file
    (let* ((scholia-export-directory (file-name-directory file))
           (review (scholia-session-file "review"))
           (other (scholia-session-file "other"))
           (open (scholia-db-add-root review file 1 2 "Why alpha?"))
           (answered (scholia-db-add-root review file 3 3 "And gamma?"))
           (moved (scholia-db-add-root review file 2 2 "Beta?" :review-agent "critic"))
           (borrowed (scholia-db-add-root other file 3 3 "Gamma?" :review-agent "reviewer"))
           (foreign (scholia-db-add-root other file 1 1 "Alpha?")))
      (ignore moved foreign)
      (limen-review-tests--bound review)
      (limen-review-tests--bound other "critic")
      (limen-review-tests--reply review file open "And beta?")
      (scholia-db-add-agent-turn
       review file
       (scholia-db-annotation-set-agent
        (scholia-db-make-annotation (scholia-db-make-id) "Fine." nil nil nil nil nil
                                    (scholia-db-annotation-id answered))
        "reviewer" "s1" "p1"))
      (should (equal (sort (limen-review--open-thread-lines "reviewer") #'string<)
                     (sort (list (format "[thread %s] @code.el:1-2"
                                         (scholia-db-annotation-id open))
                                 (format "[thread %s] @code.el:3"
                                         (scholia-db-annotation-id borrowed)))
                           #'string<)))
      (should-not (limen-review--open-thread-lines "nobody")))))

(defvar scholia-thread-reply-function)
(defvar scholia-thread-popup-function)
(defvar scholia-annotation-authors)
(defvar scholia-record-authors)
(defvar scholia-project-root-function)

(defun limen-review-tests--pane-text (pane)
  "Return the text PANE draws, whether one string or blocks."
  (let ((text (cera-pane-text pane)))
    (if (stringp text) text (mapconcat #'car text "\n"))))

(ert-deftest limen-review-composer-writes-the-turn-and-redraws-the-thread ()
  "AC-15: the reply key opens the composer over the thread's last turns with
the thread's pane hidden; closing it queues the turn and redraws the thread."
  (scholia-test-with-session-directory
    (scholia-test-with-temp-file-buffer buffer "alpha beta\ngamma delta\n"
      (setq-local scholia-session "review")
      (setq-local scholia-project-root-function (lambda () nil))
      (limen-review-tests--typing
        (let ((scholia-annotation-authors nil)
              (scholia-record-authors nil)
              (scholia-thread-status-function nil)
              (scholia-thread-popup-function nil)
              (scholia-thread-reply-function #'limen-review-reply)
              (limen-message--drafts (make-hash-table :test #'equal))
              (file (buffer-file-name))
              (session-file (scholia-session-file "review"))
              opened)
          (switch-to-buffer buffer)
          (scholia-mode 1)
          (goto-char 1)
          (scholia-annotate "Why alpha?")
          (scholia-save-annotations)
          (let* ((chain (car (scholia-buffer-chains)))
                 (root-id (scholia-db-annotation-id
                           (plist-get (scholia-chain-thread chain) :root)))
                 (answer (scholia-db-add-agent-turn
                          session-file file
                          (scholia-db-annotation-set-agent
                           (scholia-db-make-annotation
                            (scholia-db-make-id) "Alpha is fine." nil nil nil nil nil
                            root-id)
                           "reviewer" "s1" "p1"))))
            (limen-review-tests--bound session-file)
            (scholia-reload-annotations file)
            (puthash (limen-message--thread-key root-id) "And" limen-message--drafts)
            (cl-letf (((symbol-function 'cera-read-stack)
                       (lambda (panes _table _keymap)
                         (setq opened (list (scholia-render-note chain)
                                            (mapcar #'limen-review-tests--pane-text
                                                    panes)))
                         "And beta?")))
              (goto-char 2)
              (scholia-view-reply))
            (pcase-let ((`(,note ,texts) opened))
              (should-not note)
              (should (string-match-p "Why alpha?" (nth 0 texts)))
              (should (string-match-p "Alpha is fine." (nth 1 texts)))
              (should (equal (nth 3 texts) "And")))
            (let ((turn (car (last (limen-review-tests--thread session-file file)))))
              (should (equal (scholia-db-annotation-text turn) "And beta?"))
              (should (equal (scholia-db-annotation-reply-to turn)
                             (scholia-db-annotation-id answer)))
              (should (equal (limen-review-tests--state
                              session-file file (scholia-db-annotation-id turn))
                             '(queued))))
            (should (string-match-p "And beta?" (scholia-render-note chain)))
            (should-not (gethash (limen-message--thread-key root-id)
                                 limen-message--drafts))))))))

(ert-deftest limen-review-visiting-buffers-draw-each-status-as-it-changes ()
  "FR-13, FR-19: the glimpse follows the reply through typing, typed,
delivered and working without a revert, and back once the agent idles."
  (scholia-test-with-session-directory
    (scholia-test-with-temp-file-buffer buffer "alpha beta\ngamma delta\n"
      (setq-local scholia-session "review")
      (setq-local scholia-project-root-function (lambda () nil))
      (limen-review-tests--typing
        (let ((scholia-annotation-authors nil)
              (scholia-record-authors nil)
              (scholia-thread-status-function #'limen-review-thread-status)
              (scholia-thread-popup-function nil)
              (file (buffer-file-name))
              (session-file (scholia-session-file "review")))
          (switch-to-buffer buffer)
          (scholia-mode 1)
          (goto-char 1)
          (scholia-annotate "Why alpha?")
          (scholia-save-annotations)
          (let* ((chain (car (scholia-buffer-chains)))
                 (root-id (scholia-db-annotation-id
                           (plist-get (scholia-chain-thread chain) :root)))
                 (glyph (lambda (status)
                          (concat (alist-get status scholia-thread-status-glyphs)
                                  " And beta?")))
                 (drawn (lambda () (scholia-render-note chain))))
            (limen-review-tests--bound session-file)
            (limen-review-tests--agent "idle")
            (limen-review-tests--session-start "s1")
            (let* ((id (scholia-db-annotation-id
                        (limen-review-accept "review" file root-id "And beta?")))
                   (transcript (limen-review-tests--transcript
                                (limen-review-tests--text (car limen-review-tests--typed))
                                "unrelated")))
              (unwind-protect
                  (progn
                    (should (string-search (funcall glyph 'typing) (funcall drawn)))
                    (funcall (nth 3 (car limen-review-tests--typed)) nil)
                    (should (string-search (funcall glyph 'typed) (funcall drawn)))
                    (should-not (string-search (funcall glyph 'delivered) (funcall drawn)))
                    (limen-review--on-event
                     "claude"
                     `((hook_event_name . "UserPromptSubmit") (session_id . "s1")
                       (transcript_path . ,transcript) (prompt_id . "p1")
                       (prompt . ,(limen-review-tests--text (car limen-review-tests--typed)))
                       (server . ,limen-review-tests--socket) (pane . "t7"))
                     nil nil)
                    (limen-review-tests--await-scans)
                    (should (equal (limen-review-tests--state session-file file id)
                                   '(delivered)))
                    (should (string-search (funcall glyph 'delivered) (funcall drawn)))
                    (limen-review-tests--agent "working")
                    (should (string-search (funcall glyph 'working) (funcall drawn)))
                    (limen-review-tests--agent "idle")
                    (should (string-search (funcall glyph 'delivered) (funcall drawn))))
                (delete-file transcript)))))))))

(require 'memex-view nil t)

(defun limen-review-tests--memex-records (session path &rest specs)
  "Return memex records of SESSION at PATH, one per SPEC.
Each spec is (DOC-ID ROLE TEXT . FIELDS), FIELDS more record fields."
  (mapcar (pcase-lambda (`(,doc-id ,role ,text . ,fields))
            (append `((doc_id . ,doc-id) (ts . ,(+ 1787671116000 doc-id))
                      (source . "claude") (session_id . ,session)
                      (role . ,role) (text . ,text) (source_path . ,path))
                    fields))
          specs))

(defun limen-review-tests--rendered-doc-ids (buffer)
  "Return the `doc_id' of every record memex BUFFER renders, in order."
  (with-current-buffer buffer
    (let ((position (point-min))
          ids)
      (while (< position (point-max))
        (when-let* ((record (get-text-property position 'memex-record))
                    (id (alist-get 'doc_id record)))
          (unless (memql id ids)
            (push id ids)))
        (setq position (next-single-property-change position 'memex-record
                                                    nil (point-max))))
      (nreverse ids))))

(ert-deftest limen-review-popup-narrows-the-newest-transcript-to-the-thread ()
  "AC-14: the popup shows the newer receiver's transcript narrowed to the
thread's prompts with their tool calls, beside the untouched full one;
widening shows all, and the step key goes to the older receiver."
  (skip-unless (featurep 'memex-view))
  (limen-review-tests--with-store file
    (let* ((session-file (scholia-session-file "review"))
           (root (scholia-db-add-root session-file file 1 2 "Why alpha?"))
           (root-id (scholia-db-annotation-id root))
           (now "2026-12-17T12:00:00+0100")
           (sent (lambda (session transcript)
                   (append (scholia-db-make-send :kind 'agent :agent "reviewer"
                                                 :session-id session
                                                 :transcript transcript)
                           (list :queued now :typing now :typed now :delivered now))))
           (reply (progn
                    (scholia-db-add-send-batch session-file (list root-id)
                                               (funcall sent "s-old" "/t/old.jsonl"))
                    (limen-review-tests--reply session-file file root "And beta?"
                                               (funcall sent "s-new" "/t/new.jsonl"))))
           (header (format "[thread %s] @code.el:1-2\n[%s] And beta?"
                           root-id (scholia-db-annotation-id reply)))
           (transcripts
            `(("s-new" "/t/new.jsonl"
               ,@(limen-review-tests--memex-records
                  "s-new" "/t/new.jsonl"
                  '(1 "user" "Unrelated before")
                  '(2 "assistant" "Before, done.")
                  `(3 "user" ,header)
                  '(4 "tool_use" "rg beta" (tool_name . "Bash")
                      (event_id . "toolu_beta"))
                  '(5 "tool_result" "beta found" (tool_name . "Bash")
                      (parent_tool_use_id . "toolu_beta"))
                  '(6 "assistant" "Beta is fine.")
                  '(7 "user" "Unrelated after")
                  '(8 "assistant" "After, done.")))
              ("s-old" "/t/old.jsonl"
               ,@(limen-review-tests--memex-records
                  "s-old" "/t/old.jsonl"
                  `(11 "user" ,(format "[thread %s] @code.el:1-2\n> alpha\n[%s] Why alpha?"
                                       root-id root-id))
                  '(12 "assistant" "Alpha is fine.")))))
           (limen-review-popup-action '(display-buffer-same-window)))
      (unwind-protect
          (cl-letf (((symbol-function 'memex-api-sessions)
                     (lambda (callback &rest keys)
                       (funcall callback
                                (when-let* ((entry (assoc (plist-get keys :session-id)
                                                          transcripts)))
                                  `(((session_id . ,(car entry))
                                     (source_path . ,(cadr entry))))))))
                    ((symbol-function 'memex-api-session)
                     (lambda (id _path callback &rest _)
                       (funcall callback `((records . ,(cddr (assoc id transcripts)))
                                           (cwd)))
                       nil)))
            (save-window-excursion
              (memex-view-session "s-new" "/t/new.jsonl")
              (let* ((full (memex-view-session-buffer "s-new" "/t/new.jsonl"))
                     (shown (with-current-buffer full (buffer-string))))
                (limen-review-popup "review" file root)
                (let ((narrowed (memex-view-session-filtered-buffer "s-new" "/t/new.jsonl")))
                  (should (buffer-live-p narrowed))
                  (should (eq (window-buffer) narrowed))
                  (should (equal (limen-review-tests--rendered-doc-ids narrowed)
                                 '(3 4 6)))
                  (should (equal (with-current-buffer full (buffer-string)) shown))
                  (with-current-buffer narrowed
                    (memex-view-widen))
                  (should (equal (limen-review-tests--rendered-doc-ids narrowed)
                                 '(1 2 3 4 6 7 8)))
                  (with-current-buffer narrowed
                    (limen-memex-popup-next))
                  (let ((older (memex-view-session-filtered-buffer "s-old" "/t/old.jsonl")))
                    (should (eq (window-buffer) older))
                    (should (equal (limen-review-tests--rendered-doc-ids older)
                                   '(11 12))))))))
        (dolist (buffer (buffer-list))
          (when (eq (buffer-local-value 'major-mode buffer) 'memex-session-mode)
            (kill-buffer buffer)))))))

;;; End to end

(require 'herdr-agent)
(require 'limen-hooks)
(require 'scholia-herdr)

(cl-defstruct (limen-review-tests--herdr
               (:constructor limen-review-tests--make-herdr)
               (:copier nil))
  "A fake herdr-core server answering on a local socket.
TERMINALS maps each terminal address to its record, REQUESTS holds
every request taken as (METHOD . PARAMS), newest first, and HELD the
connections whose `terminal.send' goes unanswered while HOLD is set.
HANDLED counts the herdr events Emacs ran `herdr-agent-event-functions'
for, and SUBSCRIPTION is Emacs's event connection."
  socket terminals requests subscribers (seq 0) (handled 0) hold held subscription)

(defun limen-review-tests--transcript-path (session)
  "Return the transcript file of receiver SESSION, in the scratch home."
  (expand-file-name (concat session ".jsonl") (getenv "HOME")))

(defun limen-review-tests--herdr-terminal (address name session)
  "Return herdr-core's record of terminal ADDRESS running Claude as NAME, idle.
Its labels name receiver SESSION, as Claude's hook sets them."
  `((address . ,address) (name . ,name) (argv . ["claude"])
    (labels . ((name . ,name) (session.id . ,session)
               (session.path . ,(limen-review-tests--transcript-path session))))
    (status . ((state . "idle") (app . "claude")))))

(defun limen-review-tests--herdr-answer (connection id result)
  "Answer CONNECTION's request ID with RESULT."
  (process-send-string
   connection (concat (json-serialize `((id . ,id) (result . ,result))) "\n")))

(defun limen-review-tests--herdr-take (herdr connection line)
  "Record the request LINE CONNECTION sent HERDR and answer it."
  (let* ((request (json-parse-string line :object-type 'alist :array-type 'list
                                     :null-object nil :false-object nil))
         (id (alist-get 'id request))
         (method (alist-get 'method request))
         (terminals (vconcat (mapcar #'cdr (limen-review-tests--herdr-terminals herdr)))))
    (push (cons method (alist-get 'params request))
          (limen-review-tests--herdr-requests herdr))
    (pcase method
      ("terminal.list"
       (limen-review-tests--herdr-answer connection id `((terminals . ,terminals))))
      ("events.subscribe"
       (push connection (limen-review-tests--herdr-subscribers herdr))
       (limen-review-tests--herdr-answer
        connection id `((seq . ,(limen-review-tests--herdr-seq herdr))
                        (terminals . ,terminals))))
      ("terminal.send"
       (if (limen-review-tests--herdr-hold herdr)
           (push connection (limen-review-tests--herdr-held herdr))
         (limen-review-tests--herdr-answer connection id '((ok . t)))))
      (_ (process-send-string
          connection
          (concat (json-serialize `((id . ,id) (error . ((code . "unsupported")
                                                         (message . ,method)))))
                  "\n"))))))

(defun limen-review-tests--herdr-read (herdr connection chunk)
  "Take each whole request line CONNECTION sent HERDR, CHUNK the newest output."
  (let ((pending (concat (process-get connection 'pending) chunk)))
    (while (string-match "\n" pending)
      (let ((line (substring pending 0 (match-beginning 0))))
        (setq pending (substring pending (match-end 0)))
        (limen-review-tests--herdr-take herdr connection line)))
    (process-put connection 'pending pending)))

(defun limen-review-tests--herdr-start (records)
  "Start a fake herdr-core server running the terminals RECORDS and return it."
  (let* ((socket (expand-file-name "herdr.sock" (make-temp-file "limen-herdr" t)))
         (herdr (limen-review-tests--make-herdr
                 :socket socket
                 :terminals (mapcar (lambda (record)
                                      (cons (alist-get 'address record) record))
                                    records))))
    (make-network-process :name "limen-review-herdr" :server t :family 'local
                          :service socket :coding 'utf-8-unix :noquery t
                          :filter (lambda (connection chunk)
                                    (limen-review-tests--herdr-read herdr connection chunk)))
    herdr))

(defun limen-review-tests--herdr-stop (herdr)
  "Stop HERDR and close Emacs's connections to it without their callbacks."
  (dolist (process (process-list))
    (when (string-match-p "\\`\\(herdr-api\\|limen-review-herdr\\)" (process-name process))
      (let ((buffer (process-buffer process)))
        (set-process-sentinel process #'ignore)
        (delete-process process)
        (when (buffer-live-p buffer)
          (kill-buffer buffer)))))
  (delete-directory (file-name-directory (limen-review-tests--herdr-socket herdr)) t))

(defun limen-review-tests--until (predicate)
  "Run the event loop until PREDICATE holds, failing after five seconds."
  (let ((deadline (+ (float-time) 5)))
    (while (not (funcall predicate))
      (when (> (float-time) deadline)
        (ert-fail (list "Timed out waiting for" predicate)))
      (accept-process-output nil 0.01))))

(defun limen-review-tests--herdr-settle (herdr)
  "Wait until HERDR answered every request Emacs sent it but those it holds."
  (limen-review-tests--until
   (lambda ()
     (= (seq-count (lambda (process)
                     (and (string-prefix-p "herdr-api" (process-name process))
                          (process-live-p process)
                          (not (eq process (limen-review-tests--herdr-subscription
                                            herdr)))))
                   (process-list))
        (length (limen-review-tests--herdr-held herdr))))))

(defun limen-review-tests--herdr-status (herdr address state)
  "Have HERDR report terminal ADDRESS in STATE through its event stream.
Return once Emacs handled the event and HERDR took what it sent."
  (let* ((status `((state . ,state) (app . "claude")))
         (record (alist-get address (limen-review-tests--herdr-terminals herdr)
                            nil nil #'equal))
         (seq (cl-incf (limen-review-tests--herdr-seq herdr)))
         (handled (limen-review-tests--herdr-handled herdr))
         (event (json-serialize
                 `((method . "event")
                   (params . ((type . "status") (terminal . ,address) (seq . ,seq)
                              (data . ((status . ,status)))))))))
    (setf (alist-get address (limen-review-tests--herdr-terminals herdr) nil nil #'equal)
          (cons (cons 'status status) (assq-delete-all 'status (copy-alist record))))
    (dolist (subscriber (limen-review-tests--herdr-subscribers herdr))
      (process-send-string subscriber (concat event "\n")))
    (limen-review-tests--until
     (lambda () (> (limen-review-tests--herdr-handled herdr) handled)))
    (limen-review-tests--herdr-settle herdr)))

(defun limen-review-tests--sent (herdr &optional terminal)
  "Return the texts typed through HERDR into TERMINAL, t7 by default, oldest first."
  (limen-review-tests--herdr-settle herdr)
  (let (texts)
    (pcase-dolist (`(,method . ,params) (limen-review-tests--herdr-requests herdr))
      (when (and (equal method "terminal.send")
                 (equal (alist-get 'terminal params) (or terminal "t7")))
        (push (alist-get 'text params) texts)))
    texts))

(defun limen-review-tests--base64 (text)
  "Return TEXT Base64-encoded as `bin/limen' encodes it."
  (base64-encode-string (encode-coding-string text 'utf-8) t))

(defun limen-review-tests--dispatch (request)
  "Return the payload Emacs answers the `bin/limen' REQUEST with.
The request runs in `default-directory'; a failing status fails the test."
  (let ((answer (limen-server-dispatch
                 (limen-review-tests--base64
                  (json-serialize
                   (cons `(cwd_base64 . ,(limen-review-tests--base64 default-directory))
                         request))))))
    (should (string-prefix-p "0:" answer))
    (decode-coding-string (base64-decode-string (substring answer 2)) 'utf-8)))

(defun limen-review-tests--hook (herdr pane event session &rest fields)
  "Send Claude's hook EVENT of receiver SESSION in PANE as `limen hook claude'.
PANE runs on HERDR's server, and FIELDS join the hook's payload."
  (limen-review-tests--dispatch
   `((version . 1) (method . "hook") (provider . "claude") (session_base64 . "")
     (server_base64 . ,(limen-review-tests--base64 (limen-review-tests--herdr-socket herdr)))
     (pane_base64 . ,(limen-review-tests--base64 pane))
     (payload_base64
      . ,(limen-review-tests--base64
          (json-serialize
           `((hook_event_name . ,event) (session_id . ,session)
             (transcript_path . ,(limen-review-tests--transcript-path session))
             (cwd . ,default-directory)
             ,@fields)))))))

(defun limen-review-tests--call (herdr pane operation arguments)
  "Return the result of OPERATION on ARGUMENTS called by `limen' in PANE.
PANE runs on HERDR's server; string ARGUMENTS travel Base64-wrapped as
the CLI wraps them."
  (let ((reply (json-parse-string
                (limen-review-tests--dispatch
                 `((version . 1) (method . "call") (operation . ,operation)
                   (arguments
                    . ,(mapcar (pcase-lambda (`(,name . ,value))
                                 (cons name
                                       (if (stringp value)
                                           `((base64 . ,(limen-review-tests--base64 value)))
                                         value)))
                               arguments))
                   (server_base64
                    . ,(limen-review-tests--base64 (limen-review-tests--herdr-socket herdr)))
                   (pane_base64 . ,(limen-review-tests--base64 pane))))
                :object-type 'alist :array-type 'list :null-object nil :false-object nil)))
    (should (eq (alist-get 'ok reply) t))
    (alist-get 'result reply)))

(defun limen-review-tests--receive (session prompt)
  "Write the transcript of receiver SESSION with PROMPT as its user prompt."
  (write-region (limen-fixtures-transcript 'claude prompt "unrelated") nil
                (limen-review-tests--transcript-path session) nil 'silent))

(defun limen-review-tests--enable ()
  "Turn `limen-review-mode' on and wait until its cache knows both agents."
  (limen-review-mode 1)
  (limen-review-tests--until (lambda () (and (limen-review-agent-named "reviewer")
                                             (limen-review-agent-named "other")))))

(defmacro limen-review-tests--end-to-end (&rest body)
  "Run BODY reviewing FILE of a fresh project against a fake herdr server.
BODY sees FILE, SESSION-FILE of the session review and HERDR, whose
terminal t7 runs Claude as agent reviewer in receiver session s1 and t8
as agent other in s2, both idle.  `default-directory' is the project,
hooks install into a scratch home, `limen-review-mode' is on and knows
both agents, and herdr.el follows the server's events."
  (declare (indent 0) (debug (body)))
  `(limen-review-tests--with-store file
     (let* ((home (make-temp-file "limen-review-home" t))
            (process-environment
             (append (list (concat "HOME=" home)
                           (concat "CLAUDE_CONFIG_DIR=" (expand-file-name ".claude" home))
                           (concat "CODEX_HOME=" (expand-file-name ".codex" home)))
                     process-environment))
            (default-directory (file-name-directory file))
            (session-file (scholia-session-file "review"))
            (scholia-export-directory default-directory)
            (limen-project-path-deny-regexps nil)
            (limen-hooks--subscriptions nil)
            (limen-hooks-event-functions nil)
            (limen-calling-agent-functions nil)
            (scholia-session-switch-hook nil)
            (scholia-thread-status-function nil)
            (scholia-review-send-function nil)
            (scholia-thread-reply-function nil)
            (scholia-thread-popup-function nil)
            (herdr (limen-review-tests--herdr-start
                    (list (limen-review-tests--herdr-terminal "t7" "reviewer" "s1")
                          (limen-review-tests--herdr-terminal "t8" "other" "s2"))))
            (herdr-socket-path (limen-review-tests--herdr-socket herdr))
            (herdr-agent-event-functions
             (list (lambda (&rest _) (cl-incf (limen-review-tests--herdr-handled herdr))))))
       (limen-review-tests--fresh
         (unwind-protect
             (progn
               (limen-review-tests--enable)
               (setf (limen-review-tests--herdr-subscription herdr)
                     (herdr-agent-subscribe herdr-socket-path))
               (limen-review-tests--until
                (lambda () (= (limen-review-tests--herdr-handled herdr) 2)))
               ,@body)
           (limen-review-mode -1)
           (limen-review-tests--herdr-stop herdr)
           (delete-directory home t))))))

(ert-deftest limen-review-loop-runs-end-to-end ()
  "AC-2, AC-7, AC-17: one review loop through scholia's send, herdr's
socket, the hook dispatch and `limen annotations' from the agent's pane."
  (limen-review-tests--end-to-end
    (let* ((root-id (scholia-db-annotation-id
                     (scholia-db-add-root session-file file 1 2 "Why alpha?")))
           (reference (format "[thread %s] @code.el:1-2" root-id)))
      (limen-review-start "review" "reviewer")
      (should (equal (limen-review-binding "review") "reviewer"))
      (limen-review-tests--hook herdr "t7" "SessionStart" "s1" '(source . "startup"))
      (scholia-herdr-send-session "review")
      (should (equal (limen-review-tests--sent herdr)
                     (list (string-join
                            (list reference "> alpha" "> beta"
                                  (format "Review session review; `limen annotations show %s` prints the thread."
                                          root-id)
                                  (format "[%s] Why alpha?" root-id))
                            "\n"))))
      (limen-review-tests--herdr-status herdr "t7" "working")
      (let ((reply-id (scholia-db-annotation-id
                       (limen-review-accept "review" file root-id "And beta?"))))
        (should (= (length (limen-review-tests--sent herdr)) 1))
        (should (equal (limen-review-tests--state session-file file reply-id) '(queued)))
        (limen-review-tests--herdr-status herdr "t7" "idle")
        (let ((typed (car (last (limen-review-tests--sent herdr)))))
          (should (equal typed (format "%s\n[%s] And beta?" reference reply-id)))
          (should (equal (limen-review-tests--state session-file file reply-id) '(typed)))
          (limen-review-tests--herdr-status herdr "t7" "working")
          (limen-review-tests--hook herdr "t7" "UserPromptSubmit" "s1"
                                    '(prompt_id . "p1") `(prompt . ,typed))
          (limen-review-tests--await-scans)
          (should (equal (limen-review-tests--state session-file file reply-id) '(typed)))
          (limen-review-tests--receive "s1" (string-join (limen-review-tests--sent herdr)
                                                         "\n\n"))
          (limen-review-tests--hook herdr "t7" "Stop" "s1" '(prompt_id . "p1")
                                    '(last_assistant_message . "Both are fine."))
          (limen-review-tests--await-scans)
          (should (equal (limen-review-tests--state session-file file reply-id)
                         '(delivered)))
          (should (equal (mapcar #'scholia-db-annotation-text
                                 (limen-review-tests--agent-turns session-file file))
                         '("Both are fine.")))
          (should (eq (limen-review-tests--status session-file file reply-id) 'answered))
          (limen-review-tests--herdr-status herdr "t7" "idle")
          (should (= (length (limen-review-tests--sent herdr)) 2))))
      (let* ((follow-id (scholia-db-annotation-id
                         (limen-review-accept "review" file root-id "Why gamma?")))
             (follow (car (last (limen-review-tests--sent herdr)))))
        (should (equal follow (format "%s\n[%s] Why gamma?" reference follow-id)))
        (limen-review-tests--herdr-status herdr "t7" "working")
        (limen-review-tests--hook herdr "t7" "UserPromptSubmit" "s1"
                                  '(prompt_id . "p2") `(prompt . ,follow))
        (let ((shown (limen-review-tests--call herdr "t7" "annotation.show"
                                               `((id . ,follow-id)))))
          (should (equal (alist-get 'thread shown) root-id))
          (should (equal (mapcar (lambda (turn) (alist-get 'text turn))
                                 (alist-get 'turns shown))
                         '("Why alpha?" "And beta?" "Both are fine." "Why gamma?"))))
        (let ((answer (limen-review-tests--call herdr "t7" "annotation.reply"
                                                `((id . ,follow-id) (text . "Because.")))))
          (should (equal (alist-get 'thread answer) root-id))
          (limen-review-tests--receive "s1" follow)
          (limen-review-tests--hook herdr "t7" "Stop" "s1" '(prompt_id . "p2")
                                    '(last_assistant_message . "Because, as I wrote."))
          (limen-review-tests--await-scans)
          (should (equal (limen-review-tests--state session-file file follow-id)
                         '(delivered)))
          (should (equal (mapcar #'scholia-db-annotation-text
                                 (limen-review-tests--agent-turns session-file file))
                         '("Both are fine." "Because.")))
          (limen-review-tests--herdr-status herdr "t7" "idle")
          (should (= (length (limen-review-tests--sent herdr)) 3))
          (let ((delta-id (scholia-db-annotation-id
                           (limen-review-tests--reply
                            session-file file
                            (limen-review-tests--stored session-file file
                                                        (alist-get 'id answer))
                            "Delta?"))))
            (scholia-herdr-send-session "review")
            (should (equal (limen-review-tests--sent herdr)
                           (append (butlast (limen-review-tests--sent herdr))
                                   (list (format "%s\n[%s] Delta?" reference delta-id)))))
            (should (= (length (limen-review-tests--sent herdr)) 4))
            (should-error (scholia-herdr-send-session "review") :type 'user-error)
            (should (= (length (limen-review-tests--sent herdr)) 4))))))))

(ert-deftest limen-review-root-for-another-agent-types-to-it-end-to-end ()
  "AC-20: a root added with `--agent other' from the bound agent's pane
types its reply to other, whose `--mine' lists it and reviewer's does not."
  (limen-review-tests--end-to-end
    (limen-review-start "review" "reviewer")
    (limen-review-tests--hook herdr "t7" "SessionStart" "s1" '(source . "startup"))
    (limen-review-tests--hook herdr "t8" "SessionStart" "s2" '(source . "startup"))
    (let* ((added (limen-review-tests--call herdr "t7" "annotation.add"
                                            '((range . "code.el:3") (text . "Gamma is yours")
                                              (agent . "other"))))
           (root-id (alist-get 'id added))
           (reply-id (scholia-db-annotation-id
                      (limen-review-accept "review" file root-id "Is it?")))
           (mine (lambda (pane)
                   (delete-dups
                    (mapcar (lambda (record) (alist-get 'thread record))
                            (limen-review-tests--call herdr pane "annotation.list"
                                                      '((session . "review") (open . t)
                                                        (mine . t))))))))
      (should (equal (alist-get 'session added) "review"))
      (should-not (limen-review-tests--sent herdr "t7"))
      (pcase-let ((`(,typed) (limen-review-tests--sent herdr "t8")))
        (should (string-match-p (regexp-quote (format "[%s] Is it?" reply-id)) typed)))
      (should (equal (mapcar #'scholia-db-send-session-id
                             (limen-review-tests--review-sends session-file file reply-id))
                     '("s2")))
      (should (equal (funcall mine "t8") (list root-id)))
      (should-not (funcall mine "t7")))))

(ert-deftest limen-review-mode-restart-types-a-queued-turn-once-and-no-typing-one ()
  "AC-7: across a restart of `limen-review-mode' a queued turn is typed
once, and one whose typing herdr never answered reads unconfirmed and
is not typed again."
  (limen-review-tests--end-to-end
    (let ((root-id (scholia-db-annotation-id
                    (scholia-db-add-root session-file file 1 2 "Why alpha?"))))
      (limen-review-start "review" "reviewer")
      (limen-review-tests--hook herdr "t7" "SessionStart" "s1" '(source . "startup"))
      (setf (limen-review-tests--herdr-hold herdr) t)
      (let* ((typing (scholia-db-annotation-id
                      (limen-review-accept "review" file root-id "And beta?")))
             (queued (progn
                       (limen-review-tests--herdr-status herdr "t7" "working")
                       (scholia-db-annotation-id
                        (limen-review-accept "review" file root-id "And gamma?")))))
        (should (= (length (limen-review-tests--sent herdr)) 1))
        (should (equal (limen-review-tests--state session-file file queued) '(queued)))
        (limen-review-mode -1)
        (setf (limen-review-tests--herdr-hold herdr) nil)
        (limen-review-tests--enable)
        (should (eq (limen-review-tests--status session-file file typing) 'unconfirmed))
        (limen-review-tests--herdr-status herdr "t7" "idle")
        (should (= (length (limen-review-tests--sent herdr)) 2))
        (should (string-match-p (regexp-quote (format "[%s] And gamma?" queued))
                                (car (last (limen-review-tests--sent herdr)))))
        (should (equal (limen-review-tests--state session-file file queued) '(typed)))
        (limen-review-tests--herdr-status herdr "t7" "working")
        (limen-review-tests--herdr-status herdr "t7" "idle")
        (should (= (length (limen-review-tests--sent herdr)) 2))
        (should (eq (limen-review-tests--status session-file file typing) 'unconfirmed))))))

(provide 'limen-review-tests)
;;; limen-review-tests.el ends here
