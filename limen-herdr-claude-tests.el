;;; limen-herdr-claude-tests.el --- Claude adoption tests -*- lexical-binding: t; -*-

(require 'cl-lib)
(require 'ert)
(require 'limen-herdr-claude)

(defvar herdr-agent-event-functions)

(defmacro limen-herdr-claude-tests--recording-waits (waited &rest body)
  "Run BODY with herdr's waiting calls recorded in WAITED instead of made."
  (declare (indent 1))
  `(cl-letf ,(mapcar (lambda (name)
                       `((symbol-function ',name)
                         (lambda (&rest _) (push ',name ,waited) nil)))
                     '(herdr-agent-list
                       herdr-herd-live-agents
                       herdr-sessions
                       herdr-available-p
                       herdr-request
                       herdr--send-request))
     ,@body))

(defun limen-herdr-claude-tests--agent (name)
  "Return a Herdr Claude agent entry called NAME."
  `((agent . "claude") (agent_status . "idle") (name . ,name)
    (terminal_id . ,(concat "term-" name))
    (pane_id . ,(concat "%" name))
    (cwd . "/tmp")))

(defun limen-herdr-claude-tests--detected (name)
  "Return the event payload announcing the agent called NAME."
  `((agent . "claude") (pane_id . ,(concat "%" name))))

(ert-deftest limen-herdr-claude-auto-adoption-opens-no-terminal ()
  "Opening a terminal costs a third of a second an automatic adoption
never asked for, so the agent is taken up and the terminal is not."
  (let ((limen-herdr-claude--adopt-queue nil)
        (limen-herdr-claude--adopt-timer nil)
        (limen-herdr-claude-auto-adopt-predicate (lambda (_agent) t))
        (scheduled 0)
        (adopted nil))
    (cl-letf (((symbol-function 'herdr-agent-list-async)
               (lambda (callback &optional _errback _key)
                 (funcall callback
                          (list (limen-herdr-claude-tests--agent "a")))))
              ((symbol-function 'herdr-agent-adopt)
               (cl-function
                (lambda (agent &key attach display &allow-other-keys)
                  (push (list (alist-get 'name agent) attach display) adopted)
                  'session)))
              ((symbol-function 'run-with-idle-timer)
               (lambda (&rest _) (cl-incf scheduled) 'timer)))
      (limen-herdr-claude--maybe-adopt "/tmp/a.sock" "pane.agent_detected"
                                       (limen-herdr-claude-tests--detected "a"))
      (should (= scheduled 1))
      (should-not adopted)
      (limen-herdr-claude--drain-adoptions)
      (should (equal adopted '(("a" nil nil))))
      (should-not limen-herdr-claude--adopt-queue))))

(ert-deftest limen-herdr-claude-auto-adoption-queues-an-agent-once ()
  (let ((limen-herdr-claude--adopt-queue nil)
        (limen-herdr-claude--adopt-timer nil)
        (limen-herdr-claude-auto-adopt-predicate (lambda (_agent) t)))
    (cl-letf (((symbol-function 'herdr-agent-list-async)
               (lambda (callback &optional _errback _key)
                 (funcall callback
                          (list (limen-herdr-claude-tests--agent "a")
                                (limen-herdr-claude-tests--agent "b")))))
              ((symbol-function 'run-with-idle-timer)
               (lambda (&rest _) 'timer)))
      (dotimes (_ 3)
        (limen-herdr-claude--maybe-adopt "/tmp/a.sock" "pane.agent_detected"
                                         (limen-herdr-claude-tests--detected "a")))
      (limen-herdr-claude--maybe-adopt "/tmp/a.sock" "pane.agent_detected"
                                       (limen-herdr-claude-tests--detected "b"))
      (should (equal (mapcar (lambda (queued)
                               (alist-get 'name (car queued)))
                             limen-herdr-claude--adopt-queue)
                     '("a" "b"))))))

(ert-deftest limen-herdr-claude-auto-adoption-ignores-a-released-pane ()
  (let ((limen-herdr-claude--adopt-queue nil)
        (limen-herdr-claude--adopt-timer nil)
        (limen-herdr-claude-auto-adopt-predicate (lambda (_agent) t)))
    (cl-letf (((symbol-function 'herdr-agent-list-async)
               (lambda (callback &optional _errback _key)
                 (funcall callback
                          (list (limen-herdr-claude-tests--agent "a")))))
              ((symbol-function 'run-with-idle-timer)
               (lambda (&rest _) 'timer)))
      (limen-herdr-claude--maybe-adopt
       "/tmp/a.sock" "pane.agent_detected"
       (cons '(released . t) (limen-herdr-claude-tests--detected "a")))
      (should-not limen-herdr-claude--adopt-queue))))

(ert-deftest limen-herdr-claude-detected-agent-is-looked-up-without-waiting ()
  "A detected agent is looked up on its event's server without waiting on
herdr, and queued for adoption once herdr's answer arrives."
  (let ((limen-herdr-claude--adopt-queue nil)
        (limen-herdr-claude--adopt-timer nil)
        (limen-herdr-claude-adopt-quietly t)
        (limen-herdr-claude-auto-adopt-predicate (lambda (_agent) t))
        waited asked)
    (limen-herdr-claude-tests--recording-waits waited
      (cl-letf (((symbol-function 'herdr-agent-list-async)
                 (lambda (callback &optional errback server-key)
                   (setq asked (append asked (list (list server-key callback errback))))))
                ((symbol-function 'run-with-idle-timer)
                 (lambda (&rest _) 'timer)))
        (limen-herdr-claude--maybe-adopt "/tmp/a.sock" "pane.agent_detected"
                                         (limen-herdr-claude-tests--detected "b"))
        (limen-herdr-claude--maybe-adopt "/tmp/b.sock" "pane.agent_detected"
                                         (limen-herdr-claude-tests--detected "z"))
        (should-not waited)
        (should-not limen-herdr-claude--adopt-queue)
        (should (equal (mapcar #'car asked) '("/tmp/a.sock" "/tmp/b.sock")))
        (funcall (nth 1 (nth 0 asked))
                 (list (limen-herdr-claude-tests--agent "a")
                       (limen-herdr-claude-tests--agent "b")))
        (funcall (nth 1 (nth 1 asked))
                 (list (limen-herdr-claude-tests--agent "a")))
        (should (equal (mapcar (lambda (queued)
                                 (list (alist-get 'name (car queued)) (cdr queued)))
                               limen-herdr-claude--adopt-queue)
                       '(("b" "/tmp/a.sock"))))
        (should-not waited)))))

(ert-deftest limen-herdr-claude-enabling-adoption-seeds-without-waiting ()
  "Enabling adoption asks herdr for the running agents without waiting,
and queues the accepted Claude agents once the answer arrives."
  (let ((loaded features)
        (limen-herdr-mode t)
        (limen-herdr-claude-auto-adopt-mode nil)
        (herdr-agent-event-functions nil)
        (limen-herdr-claude--adopt-queue nil)
        (limen-herdr-claude--adopt-timer nil)
        (limen-herdr-claude-adopt-quietly t)
        (limen-herdr-claude-auto-adopt-predicate
         (lambda (agent) (not (equal (alist-get 'name agent) "x"))))
        waited asked)
    (limen-herdr-claude-tests--recording-waits waited
      (cl-letf (((symbol-function 'herdr-herd-live-agents-async)
                 (lambda (callback &optional errback _session)
                   (push (cons callback errback) asked)))
                ((symbol-function 'run-with-idle-timer)
                 (lambda (&rest _) 'timer)))
        (unwind-protect
            (progn
              (provide 'herdr-herd)
              (limen-herdr-claude-auto-adopt-mode 1)
              (should-not waited)
              (should-not limen-herdr-claude--adopt-queue)
              (should (= (length asked) 1))
              (funcall (car (car asked))
                       (list (cons '(server_key . "/tmp/a.sock")
                                   (limen-herdr-claude-tests--agent "a"))
                             '((agent . "codex") (name . "c") (terminal_id . "term-c")
                               (server_key . "/tmp/a.sock"))
                             (cons '(server_key . "/tmp/a.sock")
                                   (limen-herdr-claude-tests--agent "x"))
                             (cons '(server_key . "/tmp/b.sock")
                                   (limen-herdr-claude-tests--agent "b"))))
              (should (equal (mapcar (lambda (queued)
                                       (list (alist-get 'name (car queued)) (cdr queued)))
                                     limen-herdr-claude--adopt-queue)
                             '(("a" "/tmp/a.sock") ("b" "/tmp/b.sock"))))
              (should-not waited))
          (limen-herdr-claude-auto-adopt-mode -1)
          (setq features loaded))))))

(ert-deftest limen-herdr-claude-answer-after-disabling-adopts-nothing ()
  "An answer herdr gives after adoption was disabled queues nothing, even
once adoption is enabled again."
  (let ((loaded features)
        (limen-herdr-mode t)
        (limen-herdr-claude-auto-adopt-mode nil)
        (herdr-agent-event-functions nil)
        (limen-herdr-claude--adopt-queue nil)
        (limen-herdr-claude--adopt-timer nil)
        (limen-herdr-claude-adopt-quietly t)
        (limen-herdr-claude-auto-adopt-predicate (lambda (_agent) t))
        seeds lookups)
    (cl-letf (((symbol-function 'herdr-herd-live-agents-async)
               (lambda (callback &optional _errback _session)
                 (setq seeds (append seeds (list callback)))))
              ((symbol-function 'herdr-agent-list-async)
               (lambda (callback &optional _errback _server-key)
                 (push callback lookups)))
              ((symbol-function 'run-with-idle-timer)
               (lambda (&rest _) 'timer)))
      (unwind-protect
          (progn
            (provide 'herdr-herd)
            (limen-herdr-claude-auto-adopt-mode 1)
            (run-hook-with-args 'herdr-agent-event-functions "/tmp/a.sock"
                                "pane.agent_detected"
                                (limen-herdr-claude-tests--detected "b"))
            (limen-herdr-claude-auto-adopt-mode -1)
            (funcall (car seeds)
                     (list (cons '(server_key . "/tmp/a.sock")
                                 (limen-herdr-claude-tests--agent "a"))))
            (should-not limen-herdr-claude--adopt-queue)
            (limen-herdr-claude-auto-adopt-mode 1)
            (funcall (car lookups) (list (limen-herdr-claude-tests--agent "b")))
            (should-not limen-herdr-claude--adopt-queue))
        (limen-herdr-claude-auto-adopt-mode -1)
        (setq features loaded)))))

(provide 'limen-herdr-claude-tests)
;;; limen-herdr-claude-tests.el ends here
