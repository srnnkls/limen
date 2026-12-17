;;; limen-review-tests.el --- Review thread tests -*- lexical-binding: t; -*-

(require 'cl-lib)
(require 'ert)
(require 'limen-review)

(defvar herdr-agent-event-functions)
(defvar herdr-socket-path)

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

(provide 'limen-review-tests)
;;; limen-review-tests.el ends here
