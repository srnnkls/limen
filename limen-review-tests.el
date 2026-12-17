;;; limen-review-tests.el --- Review thread tests -*- lexical-binding: t; -*-

(require 'cl-lib)
(require 'ert)
(require 'limen-review)
(require 'limen-fixtures-tests)

(defvar herdr-agent-event-functions)
(defvar herdr-socket-path)
(defvar scholia-thread-status-function)
(defvar scholia-thread-reply-function)

(defconst limen-review-tests--socket "/tmp/alpha.sock")

(defun limen-review-tests--server ()
  (limen-server-key limen-review-tests--socket))

(defun limen-review-tests--payload (event session &rest fields)
  (append fields
          `((hook_event_name . ,event) (session_id . ,session)
            (transcript_path . ,(format "/transcripts/%s.jsonl" session))
            (server . ,limen-review-tests--socket) (pane . "t7")
            (context . nil))))

(defun limen-review-tests--entry (terminal name &rest keys)
  "Return a herdr agent entry for TERMINAL called NAME.
KEYS may set :status, :session, :path and :agent."
  `((terminal_id . ,terminal) (name . ,name)
    (agent . ,(or (plist-get keys :agent) "claude"))
    (agent_status . ,(or (plist-get keys :status) "idle"))
    (agent_session . ,(when-let* ((session (plist-get keys :session)))
                        (seq-filter #'cdr
                                    `((source . "herdr:claude") (agent . "claude")
                                      (kind . "id") (value . ,session)
                                      (path . ,(plist-get keys :path))))))
    (cwd . "/src/project")))

(defmacro limen-review-tests--with-state (&rest body)
  "Run BODY with empty review caches and every synchronous herdr call failing."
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
         (limen-review--indexed t)
         (limen--sessions (make-hash-table :test #'eq)))
     (cl-letf (((symbol-function 'herdr-agent-get)
                (lambda (&rest _) (error "Synchronous herdr-agent-get")))
               ((symbol-function 'herdr-request)
                (lambda (&rest _) (error "Synchronous herdr-request"))))
       ,@body)))

(defun limen-review-tests--event (event session &rest fields)
  (limen-review--on-event "claude"
                          (apply #'limen-review-tests--payload event session fields)
                          nil nil))

(defun limen-review-tests--receiver-id (&optional pane)
  (when-let* ((receiver (limen-review-receiver (limen-review-tests--server)
                                               (or pane "t7"))))
    (limen-review-receiver-session-id receiver)))

(ert-deftest limen-review-receiver-map-follows-clear-to-the-new-session ()
  (limen-review-tests--with-state
    (limen-review-tests--event "SessionStart" "s1" '(source . "startup"))
    (should (equal (limen-review-tests--receiver-id) "s1"))
    (limen-review-tests--event "SessionStart" "s2" '(source . "clear"))
    (let ((receiver (limen-review-receiver (limen-review-tests--server) "t7")))
      (should (equal (limen-review-receiver-session-id receiver) "s2"))
      (should (equal (limen-review-receiver-transcript receiver)
                     "/transcripts/s2.jsonl"))
      (should (eq (limen-review-receiver-provider receiver) 'claude)))
    (let ((agent (limen--make-calling-agent
                  :name "reviewer" :server (limen-review-tests--server) :pane "t7")))
      (should (equal (limen-review-receiver-session-id
                      (limen-review-agent-receiver agent))
                     "s2")))))

(ert-deftest limen-review-receiver-map-reads-prompt-and-stop-events ()
  (limen-review-tests--with-state
    (limen-review-tests--event "UserPromptSubmit" "s3" '(prompt . "hi"))
    (should (equal (limen-review-tests--receiver-id) "s3"))
    (limen-review-tests--event "Stop" "s4")
    (should (equal (limen-review-tests--receiver-id) "s4"))
    (limen-review--on-event "claude" '((hook_event_name . "Stop") (session_id . "s5")
                                       (server . "/tmp/alpha.sock") (pane . nil))
                            nil nil)
    (should (= (hash-table-count limen-review--receivers) 1))))

(ert-deftest limen-review-other-events-leave-the-map-alone ()
  (limen-review-tests--with-state
    (limen-review-tests--event "SessionStart" "s1")
    (cl-letf (((symbol-function 'limen-server-key)
               (lambda (&rest _) (error "Resolved a server for an unread event"))))
      (dolist (event '("PreToolUse" "PostToolUse" "SessionEnd" "PostModelSwitch"))
        (should-not (limen-review-tests--event event "other"))))
    (should (equal (limen-review-tests--receiver-id) "s1"))))

(ert-deftest limen-review-herdr-events-index-agents-by-name ()
  (limen-review-tests--with-state
    (let ((server (limen-review-tests--server)))
      (limen-review--on-herdr-event limen-review-tests--socket "snapshot"
                                    (limen-review-tests--entry "t7" "reviewer"))
      (let ((agent (limen-review-agent-named "reviewer")))
        (should (equal (limen-review-agent-server agent) server))
        (should (equal (limen-review-agent-terminal agent) "t7"))
        (should (equal (limen-review-agent-status agent) "idle")))
      (limen-review--on-herdr-event limen-review-tests--socket "status"
                                    (limen-review-tests--entry "t7" "reviewer"
                                                               :status "working"))
      (should (equal (limen-review-agent-status (limen-review-agent-named "reviewer"))
                     "working"))
      (limen-review--on-herdr-event limen-review-tests--socket "labels"
                                    (limen-review-tests--entry "t7" "critic"))
      (should-not (limen-review-agent-named "reviewer"))
      (should (equal (limen-review-agent-terminal (limen-review-agent-named "critic"))
                     "t7"))
      (limen-review--on-herdr-event limen-review-tests--socket "created"
                                    (limen-review-tests--entry "t9" "critic"))
      (should (equal (limen-review-agent-terminal (limen-review-agent-named "critic"))
                     "t9"))
      (limen-review--on-herdr-event limen-review-tests--socket "finished"
                                    '((terminal_id . "t7")))
      (should (equal (limen-review-agent-terminal (limen-review-agent-named "critic"))
                     "t9"))
      (limen-review--on-herdr-event limen-review-tests--socket "removed"
                                    '((terminal_id . "t9")))
      (should-not (limen-review-agent-named "critic"))
      (should (= (hash-table-count limen-review--panes) 0)))))

(ert-deftest limen-review-herdr-agent-session-is-the-fallback-receiver ()
  (limen-review-tests--with-state
    (let (derived)
      (cl-letf (((symbol-function 'limen-transcript-file)
                 (lambda (provider session root)
                   (push (list provider session root) derived)
                   (format "/derived/%s.jsonl" session))))
        (limen-review--on-herdr-event
         limen-review-tests--socket "snapshot"
         (limen-review-tests--entry "t7" "reviewer" :session "h1"))
        (should-not derived)
        (let ((receiver (limen-review-receiver (limen-review-tests--server) "t7")))
          (should (equal (limen-review-receiver-session-id receiver) "h1"))
          (should (equal (limen-review-receiver-transcript receiver) "/derived/h1.jsonl"))
          (should (eq (limen-review-receiver-provider receiver) 'claude)))
        (should (equal derived '((claude "h1" "/src/project"))))
        (limen-review-receiver (limen-review-tests--server) "t7")
        (should (= (length derived) 1))
        (limen-review--on-herdr-event
         limen-review-tests--socket "labels"
         (limen-review-tests--entry "t8" "worker" :session "h2" :path "/labelled/h2.jsonl"))
        (should (equal (limen-review-receiver-transcript
                        (limen-review-receiver (limen-review-tests--server) "t8"))
                       "/labelled/h2.jsonl"))
        (should (= (length derived) 1))
        (limen-review-tests--event "SessionStart" "s2" '(source . "clear"))
        (limen-review--on-herdr-event
         limen-review-tests--socket "status"
         (limen-review-tests--entry "t7" "reviewer" :session "h1" :status "working"))
        (should (equal (limen-review-tests--receiver-id) "s2"))
        (limen-review--on-herdr-event limen-review-tests--socket "finished"
                                      '((terminal_id . "t7")))
        (should-not (limen-review-tests--receiver-id))))))

(ert-deftest limen-review-mode-subscribes-seeds-and-clears ()
  (let ((limen-hooks--subscriptions nil)
        (limen-hooks-event-functions nil)
        (herdr-agent-event-functions nil)
        (limen-hooks--requests nil)
        (limen-hooks--request-timer nil)
        (installed nil)
        (listed nil))
    (limen-review-tests--with-state
      (limen-open-session :id "limen-1" :provider 'claude
                          :location (cons (limen-server-key "/tmp/beta.sock") "t3"))
      (cl-letf (((symbol-function 'limen-hooks-request-install)
                 (lambda (feature) (push feature installed)))
                ((symbol-function 'limen-hooks-installing-providers)
                 (lambda () '(claude)))
                ((symbol-function 'limen-hooks--remove-groups) #'ignore)
                ((symbol-function 'herdr-server-key)
                 (lambda () (limen-server-key limen-review-tests--socket)))
                ((symbol-function 'herdr-agent-list-async)
                 (lambda (callback &optional _errback server-key)
                   (push server-key listed)
                   (funcall callback
                            (list (limen-review-tests--entry
                                   (if (equal server-key (limen-review-tests--server))
                                       "t7" "t3")
                                   (if (equal server-key (limen-review-tests--server))
                                       "reviewer" "worker")))))))
        (unwind-protect
            (progn
              (limen-review-mode 1)
              (should (equal (limen-hooks-events)
                             '(("SessionStart") ("UserPromptSubmit") ("Stop"))))
              (should (equal installed '("review-threads")))
              (should (memq #'limen-review--on-event limen-hooks-event-functions))
              (should (memq #'limen-review--on-herdr-event herdr-agent-event-functions))
              (should (equal (sort listed #'string<)
                             (sort (list (limen-review-tests--server)
                                         (limen-server-key "/tmp/beta.sock"))
                                   #'string<)))
              (should (equal (limen-review-agent-terminal
                              (limen-review-agent-named "reviewer"))
                             "t7"))
              (should (equal (limen-review-agent-terminal
                              (limen-review-agent-named "worker"))
                             "t3"))
              (limen-review-tests--event "SessionStart" "s1")
              (limen-review-mode -1)
              (should-not (limen-hooks-events))
              (should-not (memq #'limen-review--on-event limen-hooks-event-functions))
              (should-not (memq #'limen-review--on-herdr-event
                                herdr-agent-event-functions))
              (should (= (hash-table-count limen-review--agents) 0))
              (should (= (hash-table-count limen-review--receivers) 0)))
          (limen-review-mode -1))))))

(ert-deftest limen-review-calling-agent-comes-from-the-cache-first ()
  (limen-review-tests--with-state
    (let ((limen-calling-agent-functions '(limen-review--cached-agent-name))
          (server (limen-review-tests--server)))
      (limen-review--on-herdr-event limen-review-tests--socket "snapshot"
                                    (limen-review-tests--entry "t7" "reviewer"))
      (let ((agent (limen-request-calling-agent
                    (limen-make-request
                     :interface 'cli
                     :caller (limen--make-caller :server limen-review-tests--socket
                                                 :terminal "t7")))))
        (should (equal (limen-calling-agent-name agent) "reviewer"))
        (should (equal (limen-calling-agent-server agent) server))
        (should (equal (limen-calling-agent-pane agent) "t7"))))))

(defmacro limen-review-tests--with-plists (&rest body)
  "Run BODY with scholia turns and their sends read as plists."
  (declare (indent 0) (debug (body)))
  `(cl-letf (((symbol-function 'scholia-db-annotation-id)
              (lambda (turn) (plist-get turn :id)))
             ((symbol-function 'scholia-db-annotation-author-kind)
              (lambda (turn) (or (plist-get turn :author-kind) 'user)))
             ((symbol-function 'scholia-db-annotation-sends)
              (lambda (turn) (plist-get turn :sends)))
             ((symbol-function 'scholia-db-send-review-p)
              (lambda (send) (and (plist-get send :queued) t)))
             ((symbol-function 'scholia-db-send-typing)
              (lambda (send) (plist-get send :typing)))
             ((symbol-function 'scholia-db-send-typed)
              (lambda (send) (plist-get send :typed)))
             ((symbol-function 'scholia-db-send-delivered)
              (lambda (send) (plist-get send :delivered)))
             ((symbol-function 'scholia-db-send-dropped)
              (lambda (send) (plist-get send :dropped)))
             ((symbol-function 'scholia-db-send-session-id)
              (lambda (send) (plist-get send :session-id)))
             ((symbol-function 'scholia-db-send-id)
              (lambda (send) (plist-get send :send-id))))
     ,@body))

(defconst limen-review-tests--now "2026-12-17T12:00:00+0100")

(defun limen-review-tests--send (state &optional session)
  "Return a review send that reached STATE, typed into SESSION."
  (let ((now limen-review-tests--now))
    (append (list :send-id (format "send-%s" state) :queued now)
            (and session (list :session-id session :transcript "/t.jsonl"))
            (and (memq state '(typing typed delivered)) (list :typing now))
            (and (memq state '(typed delivered)) (list :typed now))
            (and (eq state 'delivered) (list :delivered now)))))

(ert-deftest limen-review-send-state-is-the-last-state-a-send-reached ()
  (limen-review-tests--with-plists
    (should (eq (limen-review-send-state '(:at "x" :kind agent)) 'legacy))
    (dolist (state limen-review-send-states)
      (should (eq (limen-review-send-state (limen-review-tests--send state "s1"))
                  state)))))

(ert-deftest limen-review-turn-status-follows-sends-per-receiver ()
  (limen-review-tests--with-plists
    (let ((typed `(:id "b" :sends (,(limen-review-tests--send 'typed "s1"))))
          (queued `(:id "c" :sends (,(limen-review-tests--send 'queued)))))
      (should-not (limen-review-turn-status '(:id "a") nil))
      (should (eq (limen-review-turn-status typed nil) 'typed))
      (should (eq (limen-review-turn-status typed "s1") 'typed))
      (should-not (limen-review-turn-status typed "s2"))
      (should (eq (limen-review-turn-status queued "s2") 'queued))
      (should (eq (limen-review-turn-status
                   `(:id "d" :sends (,(limen-review-tests--send 'typing "s1")))
                   "s1")
                  'unconfirmed))
      (should (eq (limen-review-turn-status
                   `(:id "e" :sends (,(limen-review-tests--send 'delivered "s1")))
                   nil)
                  'delivered)))))

(ert-deftest limen-review-dropped-send-gives-its-turn-no-status ()
  (limen-review-tests--with-plists
    (let* ((dropped (append (limen-review-tests--send 'queued)
                            (list :dropped limen-review-tests--now)))
           (alone `(:id "b" :sends (,dropped))))
      (should (eq (limen-review-send-state dropped) 'dropped))
      (should-not (limen-review-turn-status alone nil))
      (should-not (limen-review-turn-status alone nil '((:id "c" :author-kind agent))))
      (should (eq (limen-review-turn-status
                   `(:id "b" :sends (,(limen-review-tests--send 'delivered "s1") ,dropped))
                   nil)
                  'delivered)))))

(ert-deftest limen-review-turn-status-is-unconfirmed-once-typing-or-a-scan-failed ()
  "A typing mark without a request in flight, or a typed turn the last scan missed."
  (limen-review-tests--with-state
    (limen-review-tests--with-plists
      (let ((typing `(:id "d" :sends (,(limen-review-tests--send 'typing "s1"))))
            (typed `(:id "b" :sends (,(limen-review-tests--send 'typed "s1")))))
        (puthash "send-typing" t limen-review--typing)
        (should (eq (limen-review-turn-status typing nil) 'typing))
        (remhash "send-typing" limen-review--typing)
        (should (eq (limen-review-turn-status typing nil) 'unconfirmed))
        (should (eq (limen-review-turn-status typed nil) 'typed))
        (puthash "send-typed" t limen-review--missed)
        (should (eq (limen-review-turn-status typed nil) 'unconfirmed))
        (should (eq (limen-review-turn-status
                     `(:id "b" :sends (,(limen-review-tests--send 'typed "s1")
                                       ,(limen-review-tests--send 'delivered "s2")))
                     nil)
                    'delivered))
        (should (eq (limen-review-turn-status
                     `(:id "b" :sends (,(limen-review-tests--send 'typed "s1")
                                       ,(limen-review-tests--send 'queued)))
                     nil)
                    'unconfirmed))))))

(ert-deftest limen-review-turn-status-reads-a-legacy-send-as-delivered ()
  (limen-review-tests--with-plists
    (should (eq (limen-review-turn-status
                 '(:id "a" :sends ((:at "x" :kind agent :target "t1"))) "s1")
                'delivered))
    (should (eq (limen-review-turn-status
                 `(:id "a" :sends ((:at "x" :kind agent)
                                   ,(limen-review-tests--send 'typed "s1")))
                 nil)
                'delivered))))

(ert-deftest limen-review-turn-status-is-answered-once-an-agent-turn-follows ()
  (limen-review-tests--with-plists
    (let ((turn `(:id "a" :sends (,(limen-review-tests--send 'delivered "s1"))))
          (answer `(:id "b" :author-kind agent
                        :sends (,(limen-review-tests--send 'delivered "s1"))))
          (user '(:id "c")))
      (should (eq (limen-review-turn-status turn nil (list user answer)) 'answered))
      (should (eq (limen-review-turn-status turn nil (list user)) 'delivered))
      (should-not (limen-review-turn-status answer nil))
      (should-not (limen-review-turn-status user nil (list answer))))))

(ert-deftest limen-review-mode-sets-the-thread-status-function ()
  (let ((limen-hooks--subscriptions nil)
        (limen-hooks-event-functions nil)
        (herdr-agent-event-functions nil)
        (scholia-thread-status-function nil))
    (limen-review-tests--with-state
      (cl-letf (((symbol-function 'limen-hooks-request-install) #'ignore)
                ((symbol-function 'limen-hooks--remove-groups) #'ignore)
                ((symbol-function 'herdr-agent-list-async) #'ignore))
        (unwind-protect
            (progn
              (limen-review-mode 1)
              (should (eq scholia-thread-status-function
                          #'limen-review-thread-status))
              (limen-review-mode -1)
              (should-not scholia-thread-status-function))
          (limen-review-mode -1))))))

(defmacro limen-review-tests--starting (bindings &rest body)
  "Run BODY recording session bindings into BINDINGS and refusing to type.
Harnesses claude and pi answer limen hooks, codex does not; the project
writes to session review."
  (declare (indent 1) (debug (symbolp body)))
  `(cl-letf (((symbol-function 'scholia-session-file)
              (lambda (&optional name) (concat "/sessions/" name)))
             ((symbol-function 'scholia-session-name-p) #'stringp)
             ((symbol-function 'scholia-db-set-session-value)
              (lambda (file key value) (push (list file key value) ,bindings) value))
             ((symbol-function 'limen-scholia-write-target) (lambda (_root) "review"))
             ((symbol-function 'limen-review--hooked-harness-p)
              (lambda (kind) (member (format "%s" kind) '("claude" "pi"))))
             ((symbol-function 'herdr-agent-list) (lambda (&rest _) nil))
             ((symbol-function 'herdr-request-async)
              (lambda (&rest _) (error "Typed during review start")))
             ((symbol-function 'herdr-input-send)
              (lambda (&rest _) (error "Typed during review start"))))
     ,@body))

(defun limen-review-tests--start (arguments &optional caller)
  (limen-review--start-operation
   arguments (limen-make-request :interface 'cli :project-root "/src/project"
                                 :caller caller)))

(ert-deftest limen-review-start-binds-a-running-hooked-agent ()
  (limen-review-tests--with-state
    (let (bindings)
      (limen-review--on-herdr-event limen-review-tests--socket "snapshot"
                                    (limen-review-tests--entry "t7" "reviewer"))
      (limen-review-tests--starting bindings
        (should (equal (limen-review-tests--start '((session . "notes")
                                                    (agent . "reviewer")))
                       `((session . "notes")
                         (agent (name . "reviewer")
                                (server . ,(limen-review-tests--server))
                                (terminal . "t7"))
                         (created . :json-false))))
        (should (equal bindings '(("/sessions/notes" "review-agent" "reviewer"))))
        (should (equal (alist-get 'session
                                  (limen-review-tests--start '((agent . "reviewer"))))
                       "review"))))))

(ert-deftest limen-review-start-refuses-an-agent-without-hooks ()
  (limen-review-tests--with-state
    (let (bindings)
      (limen-review--on-herdr-event limen-review-tests--socket "snapshot"
                                    (limen-review-tests--entry "t8" "coder"
                                                               :agent "codex"))
      (limen-review-tests--starting bindings
        (should-error (limen-review-tests--start '((agent . "coder")))
                      :type 'limen-operation-failed)
        (should-error (limen-review-tests--start '((agent . "nobody")))
                      :type 'limen-invalid-arguments)
        (should-error (limen-review-tests--start '((agent . "coder")
                                                   (harness . "claude")))
                      :type 'limen-invalid-arguments)
        (should-not bindings)))))

(ert-deftest limen-review-start-binds-the-calling-agent-and-needs-one ()
  (limen-review-tests--with-state
    (let ((limen-calling-agent-functions '(limen-review--cached-agent-name))
          bindings)
      (limen-review--on-herdr-event limen-review-tests--socket "snapshot"
                                    (limen-review-tests--entry "t7" "reviewer"))
      (limen-review-tests--starting bindings
        (should-error (limen-review-tests--start nil)
                      :type 'limen-invalid-arguments)
        (should-not bindings)
        (should (equal (alist-get 'name
                                  (alist-get 'agent
                                             (limen-review-tests--start
                                              nil (limen--make-caller
                                                   :server limen-review-tests--socket
                                                   :terminal "t7"))))
                       "reviewer"))
        (should (equal bindings '(("/sessions/review" "review-agent" "reviewer"))))))))

(ert-deftest limen-review-start-launches-an-agent-of-a-hooked-harness ()
  (limen-review-tests--with-state
    (let (bindings started)
      (limen-review-tests--starting bindings
        (cl-letf (((symbol-function 'herdr-agent-start)
                   (lambda (kind name &rest keys)
                     (push (list kind name (plist-get keys :project-root)) started)
                     (list :name (concat name "-2") :server "/tmp/alpha.sock"
                           :terminal "t9")))
                  ((symbol-function 'herdr-agent-session-name)
                   (lambda (session) (plist-get session :name)))
                  ((symbol-function 'herdr-agent-session-server)
                   (lambda (session) (plist-get session :server)))
                  ((symbol-function 'herdr-agent-session-terminal)
                   (lambda (session) (plist-get session :terminal))))
          (should-error (limen-review-tests--start '((harness . "codex")))
                        :type 'limen-operation-failed)
          (should-not started)
          (let ((result (limen-review-tests--start '((session . "Perf Notes")
                                                     (harness . "claude")))))
            (should (equal started '(("claude" "review-perf-notes" "/src/project"))))
            (should (equal (alist-get 'agent result)
                           '((name . "review-perf-notes-2")
                             (server . "/tmp/alpha.sock") (terminal . "t9"))))
            (should (eq (alist-get 'created result) t))
            (should (equal bindings
                           '(("/sessions/Perf Notes" "review-agent"
                              "review-perf-notes-2"))))))))))

(ert-deftest limen-review-hooked-harness-needs-a-transport-and-hooks ()
  (let (asked)
    (cl-letf (((symbol-function 'limen-hooks-installed-p)
               (lambda (provider &optional specs)
                 (push (cons provider specs) asked)
                 (eq provider 'claude))))
      (should (limen-review--hooked-harness-p "claude"))
      (should (equal asked `((claude . ,limen-review--events))))
      (should-not (limen-review--hooked-harness-p "codex"))
      (should-not (limen-review--hooked-harness-p "bash")))))

(defun limen-review-tests--queued (turn)
  (limen-review--make-queued :session "review" :file "/src/a.el" :root "r"
                             :turn turn :send-id (concat "send-" turn)
                             :agent "reviewer"))

(ert-deftest limen-review-queue-types-one-turn-per-idle-or-done-turn ()
  (limen-review-tests--with-state
    (let (typed)
      (cl-letf (((symbol-function 'herdr-request-async) #'ignore)
                ((symbol-function 'limen-review--type)
                 (lambda (queued _agent receiver)
                   (push (cons (limen-review-queued-turn queued)
                               (limen-review-receiver-session-id receiver))
                         typed)
                   (puthash (limen-review-queued-agent queued) 'typing
                            limen-review--busy))))
        (limen-review--on-herdr-event limen-review-tests--socket "snapshot"
                                      (limen-review-tests--entry "t7" "reviewer"
                                                                 :status "working"))
        (limen-review-tests--event "SessionStart" "s1")
        (limen-review--queue-all (list (limen-review-tests--queued "a")
                                       (limen-review-tests--queued "b")))
        (limen-review--queue-all (list (limen-review-tests--queued "a")))
        (should-not typed)
        (should (= (length (gethash "reviewer" limen-review--queue)) 2))
        (limen-review--on-herdr-event limen-review-tests--socket "status"
                                      (limen-review-tests--entry "t7" "reviewer"))
        (should (equal typed '(("a" . "s1"))))
        (limen-review--settle "reviewer" t)
        (limen-review--on-herdr-event limen-review-tests--socket "labels"
                                      (limen-review-tests--entry "t7" "reviewer"))
        (should (= (length typed) 1))
        (limen-review--on-herdr-event limen-review-tests--socket "status"
                                      (limen-review-tests--entry "t7" "reviewer"
                                                                 :status "working"))
        (limen-review--on-herdr-event limen-review-tests--socket "status"
                                      (limen-review-tests--entry "t7" "reviewer"
                                                                 :status "done"))
        (should (equal (mapcar #'car typed) '("b" "a")))
        (should-not (gethash "reviewer" limen-review--queue))))))

(ert-deftest limen-review-queue-waits-for-an-agent-it-can-resolve ()
  (limen-review-tests--with-state
    (let (typed)
      (cl-letf (((symbol-function 'herdr-request-async) #'ignore)
                ((symbol-function 'limen-review--type)
                 (lambda (queued &rest _)
                   (push (limen-review-queued-turn queued) typed)
                   (puthash (limen-review-queued-agent queued) 'typing
                            limen-review--busy))))
        (limen-review-tests--event "SessionStart" "s1")
        (limen-review--queue-all (list (limen-review-tests--queued "a")))
        (should-not (limen-review-resolve-agent "reviewer"))
        (should-not typed)
        (limen-review--on-herdr-event limen-review-tests--socket "created"
                                      (limen-review-tests--entry "t7" "reviewer"
                                                                 :status "idle"))
        (should (equal typed '("a")))))))

;;; Delivery

(ert-deftest limen-review-needle-is-the-header-as-json-escapes-it ()
  (should (equal (limen-review-needle "a1" "\n  Why \"this\" \\ é?\t \nSecond")
                 "[a1] Why \\\"this\\\" \\\\ é?"))
  (should (equal (limen-review-needle "a1" "tab\there\x01") "[a1] tab\\there\\u0001"))
  (should (equal (limen-review-delivery-needle
                  (limen-review--make-delivery :turn "a1" :text "Why \"x\"?"))
                 "[a1] Why \\\"x\\\"?")))

(defun limen-review-tests--delivery (turn text &optional session-id)
  "Return a delivery of TURN carrying TEXT to receiver SESSION-ID, s1 by default."
  (limen-review--make-delivery :session "review" :turn turn :text text
                               :send-id (concat "send-" turn)
                               :session-id (or session-id "s1") :agent "reviewer"))

(defun limen-review-tests--index (&rest deliveries)
  "Put DELIVERIES into the delivery index."
  (mapc #'limen-review--index-add deliveries))

(defun limen-review-tests--await-scans ()
  "Wait until no transcript scan runs or awaits its sentinel."
  (while (seq-some #'limen-review-scan-process (hash-table-values limen-review--scans))
    (accept-process-output nil 0.05)))

(defmacro limen-review-tests--marking (marked &rest body)
  "Run BODY recording the sends marked delivered into MARKED."
  (declare (indent 1) (debug (symbolp body)))
  `(cl-letf (((symbol-function 'scholia-session-file)
              (lambda (&optional name) (concat "/sessions/" name)))
             ((symbol-function 'scholia-db-update-send)
              (lambda (file id send-id &rest fields)
                (push (list file id send-id (car fields)) ,marked)
                fields)))
     ,@body))

(defun limen-review-tests--receiver (transcript &optional provider)
  (limen-review--make-receiver :session-id "s1" :transcript transcript
                               :provider (or provider 'claude)))

(ert-deftest limen-review-scan-counts-a-header-in-user-prompts-only ()
  "A header in tool output of `annotations show' leaves its turn unconfirmed."
  (pcase-dolist (`(,provider . ,harness) '((claude . claude) (codex . codex)
                                           (pi . pi) (omp . pi)))
    (ert-info ((symbol-name provider))
      (limen-review-tests--with-state
        (let* ((shown (limen-review-tests--delivery "a1" "Why \"alpha\"?"))
               (typed (limen-review-tests--delivery "b2" "And beta?\nMore"))
               (file (limen-fixtures-transcript-file
                      harness "[b2] And beta?\nMore" "[a1] Why \"alpha\"?"))
               marked)
          (unwind-protect
              (limen-review-tests--marking marked
                (limen-review-tests--index shown typed)
                (should (processp (limen-review-scan
                                   (limen-review-tests--receiver file provider))))
                (limen-review-tests--await-scans)
                (should (equal (mapcar #'butlast marked)
                               '(("/sessions/review" "b2" "send-b2"))))
                (should (eq (nth 3 (car marked)) :delivered))
                (should (equal (gethash "s1" limen-review--deliveries) (list shown)))
                (should (gethash "send-a1" limen-review--missed))
                (should-not (gethash "send-b2" limen-review--missed)))
            (delete-file file)))))))

(ert-deftest limen-review-scan-waits-for-an-ended-scan-s-sentinel ()
  "A scan whose process ended but whose sentinel has not run is still in flight."
  (limen-review-tests--with-state
    (let ((file (limen-fixtures-transcript-file 'claude "[x9] Other" "[a1] Why?"))
          (ended (make-process :name "limen-review-tests-ended" :command '("true")
                               :sentinel #'ignore :noquery t)))
      (unwind-protect
          (progn
            (while (process-live-p ended)
              (accept-process-output ended 0.05))
            (limen-review-tests--index (limen-review-tests--delivery "a1" "Why?"))
            (let ((receiver (limen-review-tests--receiver file)))
              (setf (limen-review-scan-process (limen-review--scan-state "s1")) ended)
              (should-not (limen-review-scan receiver))
              (should (eq (limen-review-scan-again (gethash "s1" limen-review--scans))
                          receiver))))
        (delete-file file)))))

(ert-deftest limen-review-scan-runs-once-per-receiver-and-again-after ()
  (limen-review-tests--with-state
    (let ((file (limen-fixtures-transcript-file 'claude "[x9] Other" "[a1] Why?"))
          (started 0)
          (make (symbol-function 'make-process))
          marked)
      (unwind-protect
          (limen-review-tests--marking marked
            (cl-letf (((symbol-function 'make-process)
                       (lambda (&rest arguments)
                         (cl-incf started)
                         (apply make arguments))))
              (limen-review-tests--index (limen-review-tests--delivery "a1" "Why?"))
              (let ((receiver (limen-review-tests--receiver file)))
                (should (limen-review-scan receiver))
                (should-not (limen-review-scan receiver))
                (should-not (limen-review-scan receiver))
                (should (= started 1))
                (limen-review-tests--await-scans)
                (should (= started 2))
                (limen-review-tests--await-scans)
                (should (= started 2))
                (should-not marked)
                (should-not (limen-review--scan-due-p "s1" file))
                (write-region "{}\n" nil file t 'silent)
                (should (limen-review--scan-due-p "s1" file)))))
        (delete-file file)))))

(ert-deftest limen-review-scan-leaves-a-receiver-without-turns-alone ()
  (limen-review-tests--with-state
    (let ((told 0))
      (cl-letf (((symbol-function 'make-process)
                 (lambda (&rest _) (error "Scanned without a turn to find"))))
        (should-not (limen-review-scan (limen-review-tests--receiver "/t/s1.jsonl")
                                       (lambda () (cl-incf told))))
        (limen-review-tests--index (limen-review-tests--delivery "a1" "Why?"))
        (should-not (limen-review-scan (limen-review-tests--receiver
                                        "/nonexistent/s1.jsonl")
                                       (lambda () (cl-incf told))))
        (should (= told 2))))))

(ert-deftest limen-review-scan-tells-who-asked-once-a-later-scan-ends ()
  (limen-review-tests--with-state
    (let ((file (limen-fixtures-transcript-file 'claude "[x9] Other" "[a1] Why?"))
          told
          marked)
      (unwind-protect
          (limen-review-tests--marking marked
            (limen-review-tests--index (limen-review-tests--delivery "a1" "Why?"))
            (let ((receiver (limen-review-tests--receiver file)))
              (limen-review-scan receiver (lambda () (push 'first told)))
              (limen-review-scan receiver (lambda () (push 'second told)))
              (should-not told)
              (limen-review-tests--await-scans)
              (should (equal told '(second first)))))
        (delete-file file)))))

(ert-deftest limen-review-prompt-and-stop-scan-a-receiver-with-turns ()
  (limen-review-tests--with-state
    (let (scanned)
      (cl-letf (((symbol-function 'limen-review-scan)
                 (lambda (receiver)
                   (push (limen-review-receiver-session-id receiver) scanned))))
        (limen-review-tests--index (limen-review-tests--delivery "a1" "Why?"))
        (limen-review-tests--event "UserPromptSubmit" "s1" '(prompt . "hi"))
        (limen-review-tests--event "Stop" "s1")
        (limen-review-tests--event "Stop" "s2")
        (limen-review-tests--event "SessionStart" "s1")
        (limen-review-tests--event "PostToolUse" "s1")
        (should (equal scanned '("s1" "s1")))))))

(ert-deftest limen-review-other-events-cost-one-lookup ()
  (limen-review-tests--with-state
    (limen-review-tests--index (limen-review-tests--delivery "a1" "Why?"))
    (cl-letf (((symbol-function 'limen-review--deliveries-of)
               (lambda (&rest _) (error "Looked up the index on an unread event")))
              ((symbol-function 'limen-server-key)
               (lambda (&rest _) (error "Resolved a server for an unread event")))
              ((symbol-function 'limen-review-scan)
               (lambda (&rest _) (error "Scanned on an unread event"))))
      (dolist (event '("PreToolUse" "PostToolUse" "SessionEnd" "PostModelSwitch"))
        (should-not (limen-review-tests--event event "s1"))))))

(ert-deftest limen-review-index-builds-lazily-on-the-first-event ()
  (limen-review-tests--with-state
    (let ((limen-review--indexed nil)
          (built 0))
      (cl-letf (((symbol-function 'limen-review--index-all)
                 (lambda ()
                   (cl-incf built)
                   (setq limen-review--indexed t)))
                ((symbol-function 'limen-review-scan) #'ignore))
        (limen-review-tests--event "SessionStart" "s1")
        (should (= built 0))
        (limen-review-tests--event "UserPromptSubmit" "s1")
        (limen-review-tests--event "Stop" "s1")
        (should (= built 1))))))

;;; Ingest

(ert-deftest limen-review-a-prompt-carrying-one-typed-turn-opens-first-writer-wins ()
  "AD-4, AC-9: several headers, no prompt id or another agent's turn open nothing."
  (limen-review-tests--with-state
    (cl-letf (((symbol-function 'limen-review-scan) #'ignore))
      (limen-review--on-herdr-event limen-review-tests--socket "snapshot"
                                    (limen-review-tests--entry "t7" "reviewer"))
      (limen-review-tests--index
       (limen-review-tests--delivery "a1" "Why?")
       (limen-review-tests--delivery "b2" "And beta?")
       (limen-review--make-delivery :session "review" :turn "c3" :text "Gamma?"
                                    :send-id "send-c3" :session-id "s1"
                                    :agent "other"))
      (let ((prompt (lambda (id text)
                      (apply #'limen-review-tests--event "UserPromptSubmit" "s1"
                             `((prompt . ,text)
                               ,@(and id `((prompt_id . ,id)))))))
            (open (lambda ()
                    (mapcar (lambda (prompt)
                              (list (limen-review-prompt-prompt-id prompt)
                                    (limen-review-prompt-turn prompt)))
                            (gethash "s1" limen-review--prompts)))))
        (funcall prompt "p1" "[thread r] @code.el:1\n[a1] Why?")
        (funcall prompt "p1" "[b2] And beta?")
        (funcall prompt "p2" "[a1] Why?\n[b2] And beta?")
        (funcall prompt nil "[b2] And beta?")
        (funcall prompt "p3" "[c3] Gamma?")
        (funcall prompt "p4" "Nothing typed here")
        (should (equal (funcall open) '(("p1" "a1"))))
        (funcall prompt "p5" "[b2] And beta?")
        (should (equal (funcall open) '(("p5" "b2") ("p1" "a1"))))
        (limen-review-note-reply "s1")
        (should (equal (mapcar #'limen-review-prompt-replied
                               (gethash "s1" limen-review--prompts))
                       '(t nil)))))))

;;; Context after rebuild

(ert-deftest limen-review-session-start-lists-open-threads-after-a-rebuild ()
  "FR-11, AC-10: compact, clear and resume list; other sources answer nothing."
  (limen-review-tests--with-state
    (let ((threads '("[thread r1] @a.el:1" "[thread r2] @b.el:2-3"))
          asked)
      (cl-letf (((symbol-function 'limen-review--open-thread-lines)
                 (lambda (name) (push name asked) threads)))
        (should-not (limen-review-tests--event "SessionStart" "s1" '(source . "compact")))
        (limen-review--on-herdr-event limen-review-tests--socket "snapshot"
                                      (limen-review-tests--entry "t7" "reviewer"))
        (dolist (source '("compact" "clear" "resume"))
          (let ((answer (limen-review-tests--event "SessionStart" "s1"
                                                   `(source . ,source))))
            (should (string-search "[thread r1] @a.el:1\n[thread r2] @b.el:2-3"
                                   answer))
            (should (string-search "limen annotations show" answer))))
        (should (equal asked '("reviewer" "reviewer" "reviewer")))
        (dolist (source '("startup" "fork" nil))
          (should-not (limen-review-tests--event "SessionStart" "s1"
                                                 `(source . ,source))))
        (setq threads nil)
        (should-not (limen-review-tests--event "SessionStart" "s1" '(source . "compact")))))))

(ert-deftest limen-review-mode-sets-the-thread-reply-function ()
  (let ((limen-hooks--subscriptions nil)
        (limen-hooks-event-functions nil)
        (herdr-agent-event-functions nil)
        (scholia-thread-reply-function nil))
    (limen-review-tests--with-state
      (cl-letf (((symbol-function 'limen-hooks-request-install) #'ignore)
                ((symbol-function 'limen-hooks--remove-groups) #'ignore)
                ((symbol-function 'herdr-agent-list-async) #'ignore))
        (unwind-protect
            (progn
              (limen-review-mode 1)
              (should (eq scholia-thread-reply-function #'limen-review-reply))
              (limen-review-mode -1)
              (should-not scholia-thread-reply-function))
          (limen-review-mode -1))))))

(defmacro limen-review-tests--composing (calls reader &rest body)
  "Run BODY replying to a two-turn thread, recording CALLS newest first.
READER stands in for `limen-message-read-thread'."
  (declare (indent 2) (debug (symbolp form body)))
  `(limen-review-tests--with-state
     (cl-letf (((symbol-function 'scholia-db-annotation-id) #'car)
               ((symbol-function 'scholia-db-annotation-text) #'cadr)
               ((symbol-function 'scholia-db-annotation-beg) (lambda (_) 1))
               ((symbol-function 'scholia-db-annotation-end) (lambda (_) 6))
               ((symbol-function 'scholia-db-annotation-author-kind) #'caddr)
               ((symbol-function 'limen-review--thread)
                (lambda (session file root)
                  (push (list 'thread session file root) ,calls)
                  '(("root" "Why alpha?" nil) ("a1" "Alpha is fine." agent))))
               ((symbol-function 'scholia-view-hide-thread)
                (lambda (file root) (push (list 'hide file root) ,calls)))
               ((symbol-function 'scholia-view-show-thread)
                (lambda (file root) (push (list 'show file root) ,calls)))
               ((symbol-function 'limen-message-read-thread) ,reader)
               ((symbol-function 'limen-review-accept)
                (lambda (&rest arguments) (push (cons 'accept arguments) ,calls))))
       (with-temp-buffer
         (insert "alpha\nbeta\n")
         ,@body))))

(ert-deftest limen-review-reply-writes-the-turn-with-the-thread-hidden ()
  "AC-15: the composer hides the thread, writes through accept, shows it again."
  (let (calls)
    (limen-review-tests--composing calls
        (lambda (root turns bounds)
          (push (list 'read root turns bounds) calls)
          "And beta?")
      (limen-review-reply "review" "/src/code.el" '("root" "Why alpha?" nil))
      (should (equal (reverse calls)
                     '((thread "review" "/src/code.el" "root")
                       (hide "/src/code.el" "root")
                       (read "root" ((user . "Why alpha?") (agent . "Alpha is fine."))
                             (1 . 6))
                       (accept "review" "/src/code.el" "root" "And beta?")
                       (show "/src/code.el" "root")))))))

(ert-deftest limen-review-reply-shows-the-thread-again-when-cancelled ()
  (let (calls)
    (limen-review-tests--composing calls
        (lambda (&rest _) (signal 'quit nil))
      (should (eq (condition-case nil
                      (limen-review-reply "review" "/src/code.el" '("root" "Why alpha?" nil))
                    (quit 'quit))
                  'quit))
      (should (equal (car calls) '(show "/src/code.el" "root")))
      (should-not (assq 'accept calls)))))

(ert-deftest limen-review-reply-writes-nothing-blank ()
  (let (calls)
    (limen-review-tests--composing calls
        (lambda (&rest _) " \n")
      (limen-review-reply "review" "/src/code.el" '("root" "Why alpha?" nil))
      (should-not (assq 'accept calls))
      (should (equal (car calls) '(show "/src/code.el" "root"))))))

;;; Popup

(defvar scholia-thread-popup-function)

(defconst limen-review-tests--popup-thread
  '((:id "root" :text "Why alpha?\nMore"
         :sends ((:send-id "q1" :queued "q" :session-id "s1" :transcript "/t/s1.jsonl")))
    (:id "a1" :author-kind agent :text "Alpha is fine."
         :sends ((:send-id "d1" :queued "q" :session-id "s1" :transcript "/t/s1.jsonl")))
    (:id "b2" :text "And beta?"
         :sends ((:send-id "q2" :queued "q" :session-id "s1")
                 (:send-id "q3" :queued "q" :session-id "s2" :transcript "/t/s2.jsonl")
                 (:send-id "q4" :queued "q"))))
  "A thread typed to receiver s1 and then s2, its root and a reply user turns.")

(defmacro limen-review-tests--with-popup-plists (&rest body)
  "Run BODY with turns and sends read as plists, transcripts and texts too."
  (declare (indent 0) (debug (body)))
  `(limen-review-tests--with-plists
     (cl-letf (((symbol-function 'scholia-db-send-transcript)
                (lambda (send) (plist-get send :transcript)))
               ((symbol-function 'scholia-db-annotation-text)
                (lambda (turn) (plist-get turn :text))))
       ,@body)))

(ert-deftest limen-review-popup-receivers-are-the-thread-s-sessions-newest-first ()
  "A receiver's transcript comes from its latest send naming one."
  (limen-review-tests--with-popup-plists
    (should (equal (mapcar (lambda (receiver)
                             (cons (limen-review-receiver-session-id receiver)
                                   (limen-review-receiver-transcript receiver)))
                           (limen-review-popup-receivers
                            limen-review-tests--popup-thread))
                   '(("s2" . "/t/s2.jsonl") ("s1" . "/t/s1.jsonl"))))
    (should-not (limen-review-popup-receivers '((:id "root" :sends ((:at "x"))))))))

(ert-deftest limen-review-popup-narrows-the-receivers-transcripts-to-the-thread ()
  "AC-14: the popup shows the newest receiver first, narrowed to the user turns."
  (let ((limen-review-popup-action '(display-buffer-in-side-window))
        calls)
    (limen-review-tests--with-popup-plists
      (cl-letf (((symbol-function 'limen-review--thread)
                 (lambda (session file root)
                   (push (list 'thread session file root) calls)
                   limen-review-tests--popup-thread))
                ((symbol-function 'limen-memex-thread-popup)
                 (lambda (&rest arguments) (push (cons 'popup arguments) calls))))
        (limen-review-popup "review" "/src/code.el" '(:id "root"))
        (should (equal (reverse calls)
                       '((thread "review" "/src/code.el" "root")
                         (popup (("s2" . "/t/s2.jsonl") ("s1" . "/t/s1.jsonl"))
                                ("[root] Why alpha?" "[b2] And beta?")
                                (display-buffer-in-side-window)))))))))

(ert-deftest limen-review-popup-refuses-a-thread-no-session-received ()
  (limen-review-tests--with-popup-plists
    (cl-letf (((symbol-function 'limen-review--thread)
               (lambda (&rest _) '((:id "root" :text "Why?" :sends ((:send-id "q" :queued "q"))))))
              ((symbol-function 'limen-memex-thread-popup)
               (lambda (&rest _) (error "No popup expected"))))
      (should-error (limen-review-popup "review" "/src/code.el" '(:id "root"))
                    :type 'user-error))))

(ert-deftest limen-review-mode-sets-the-thread-popup-function ()
  (let ((limen-hooks--subscriptions nil)
        (limen-hooks-event-functions nil)
        (herdr-agent-event-functions nil)
        (scholia-thread-popup-function nil))
    (limen-review-tests--with-state
      (cl-letf (((symbol-function 'limen-hooks-request-install) #'ignore)
                ((symbol-function 'limen-hooks--remove-groups) #'ignore)
                ((symbol-function 'herdr-agent-list-async) #'ignore))
        (unwind-protect
            (progn
              (limen-review-mode 1)
              (should (eq scholia-thread-popup-function #'limen-review-popup))
              (limen-review-mode -1)
              (should-not scholia-thread-popup-function))
          (limen-review-mode -1))))))

;;; Working and redraw

(defun limen-review-tests--thread-delivery (turn text &optional root)
  "Return a delivery of TURN carrying TEXT to s1, of thread ROOT on /src/a.el."
  (limen-review--make-delivery :session "review" :file "/src/a.el" :root (or root "r")
                               :turn turn :text text :send-id (concat "send-" turn)
                               :session-id "s1" :agent "reviewer"))

(defun limen-review-tests--status (status &optional terminal name)
  "Report herdr agent NAME, reviewer by default, in TERMINAL with STATUS."
  (limen-review--on-herdr-event limen-review-tests--socket "status"
                                (limen-review-tests--entry (or terminal "t7")
                                                           (or name "reviewer")
                                                           :status status)))

(defmacro limen-review-tests--redrawing (redrawn &rest body)
  "Run BODY recording the thread lists redrawn into REDRAWN, newest first.
Scans and typing do nothing."
  (declare (indent 1) (debug (symbolp body)))
  `(limen-review-tests--with-state
     (cl-letf (((symbol-function 'limen-review--redraw-threads)
                (lambda (threads) (push threads ,redrawn)))
               ((symbol-function 'limen-review-scan) #'ignore)
               ((symbol-function 'herdr-request-async) #'ignore))
       ,@body)))

(ert-deftest limen-review-turn-status-is-working-while-its-prompt-runs ()
  "A delivered turn the running prompt carries is working while its agent is."
  (let (redrawn)
    (limen-review-tests--redrawing redrawn
      (limen-review-tests--with-plists
        (cl-letf (((symbol-function 'scholia-db-send-agent)
                   (lambda (send) (plist-get send :agent))))
          (let ((turn `(:id "a1" :sends (,(append (limen-review-tests--send 'delivered "s1")
                                                  '(:agent "reviewer")))))
                (other `(:id "b2" :sends (,(plist-put
                                            (append (limen-review-tests--send 'delivered "s1")
                                                    (list :agent "reviewer"))
                                            :send-id "send-b2")))))
            (limen-review-tests--status "working")
            (limen-review-tests--event "SessionStart" "s1")
            (limen-review-tests--index
             (limen-review--make-delivery :session "review" :file "/src/a.el" :root "r"
                                          :turn "a1" :text "Why alpha?"
                                          :send-id "send-delivered" :session-id "s1"
                                          :agent "reviewer"))
            (should (eq (limen-review-turn-status turn nil) 'delivered))
            (limen-review-tests--event "UserPromptSubmit" "s1"
                                       '(prompt . "[thread r] @a.el:1\n[a1] Why alpha?")
                                       '(prompt_id . "p1"))
            (should (eq (limen-review-turn-status turn nil) 'working))
            (should (eq (limen-review-turn-status turn "s1") 'working))
            (should (eq (limen-review-turn-status other nil) 'delivered))
            (should (eq (limen-review-turn-status turn nil '((:id "x" :author-kind agent)))
                        'answered))
            (limen-review-tests--status "idle")
            (should (eq (limen-review-turn-status turn nil) 'delivered))))))))

(ert-deftest limen-review-a-prompt-carries-its-turns-until-its-stop ()
  (let (redrawn)
    (limen-review-tests--redrawing redrawn
      (limen-review-tests--status "working")
      (limen-review-tests--event "SessionStart" "s1")
      (limen-review-tests--index (limen-review-tests--thread-delivery "a1" "Why alpha?")
                                 (limen-review-tests--thread-delivery "b2" "And beta?" "q"))
      (limen-review-tests--event "UserPromptSubmit" "s1"
                                 '(prompt . "[thread r] @a.el:1\n[a1] Why alpha?")
                                 '(prompt_id . "p1"))
      (should (equal (hash-table-keys limen-review--carried) '("send-a1")))
      (should-not redrawn)
      (limen-review-tests--event "Stop" "s1" '(prompt_id . "p1"))
      (should (zerop (hash-table-count limen-review--carried)))
      (should (equal redrawn '((("review" "/src/a.el" "r"))))))))

(ert-deftest limen-review-agent-status-changes-redraw-only-its-carried-threads ()
  "FR-19: a status change redraws the threads it changes the status of, once."
  (let (redrawn)
    (limen-review-tests--redrawing redrawn
      (limen-review-tests--status "idle")
      (limen-review-tests--status "idle" "t8" "other")
      (limen-review-tests--event "SessionStart" "s1")
      (limen-review-tests--index (limen-review-tests--thread-delivery "a1" "Why alpha?"))
      (limen-review-tests--event "UserPromptSubmit" "s1"
                                 '(prompt . "[a1] Why alpha?") '(prompt_id . "p1"))
      (should-not redrawn)
      (limen-review-tests--status "working")
      (should (equal redrawn '((("review" "/src/a.el" "r")))))
      (limen-review-tests--status "working")
      (limen-review-tests--status "working" "t8" "other")
      (should (= (length redrawn) 1))
      (limen-review-tests--status "idle")
      (should (= (length redrawn) 2))
      (limen-review-tests--status "working")
      (limen-review--on-herdr-event limen-review-tests--socket "finished"
                                    (limen-review-tests--entry "t7" "reviewer"))
      (should (= (length redrawn) 4))
      (limen-review-tests--status "working")
      (limen-review-tests--event "Stop" "s1" '(prompt_id . "p1"))
      (setq redrawn nil)
      (limen-review-tests--status "idle")
      (limen-review-tests--status "working")
      (should-not redrawn))))

(ert-deftest limen-review-scan-redraws-turns-it-delivered-or-newly-missed ()
  "The gap after delivery: marking a turn delivered draws it where it is visited."
  (let (redrawn marked)
    (limen-review-tests--redrawing redrawn
      (limen-review-tests--marking marked
        (let ((found (limen-review-tests--thread-delivery "a1" "Why alpha?"))
              (missed (limen-review-tests--thread-delivery "b2" "And beta?" "q")))
          (limen-review-tests--index found missed)
          (limen-review--note-scanned (list found missed) (list found))
          (should (equal (mapcar #'cadr marked) '("a1")))
          (should (equal redrawn '((("review" "/src/a.el" "r")
                                    ("review" "/src/a.el" "q")))))
          (limen-review--note-scanned (list missed) nil)
          (should (= (length redrawn) 1)))))))

(provide 'limen-review-tests)
;;; limen-review-tests.el ends here
