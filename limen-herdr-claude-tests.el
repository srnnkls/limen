;;; limen-herdr-claude-tests.el --- Claude adoption tests -*- lexical-binding: t; -*-

(require 'cl-lib)
(require 'ert)
(require 'limen-herdr-claude)

(defun limen-herdr-claude-tests--agent (name &optional agent)
  "Return the hc terminal entry of an AGENT, Claude by default, called NAME."
  `((agent . ,(or agent "claude")) (agent_status . "idle") (name . ,name)
    (terminal_id . ,(concat "t" name))
    (pane_id . ,(concat "t" name))
    (cwd . "/tmp")))

(defmacro limen-herdr-claude-tests--with-queue (held &rest body)
  "Run BODY with an empty adoption queue, Emacs holding the terminals HELD."
  (declare (indent 1))
  `(let ((limen-herdr-claude--adopt-queue nil)
         (limen-herdr-claude--adopt-timer nil)
         (limen-herdr-claude-auto-adopt-predicate (lambda (_agent) t)))
     (cl-letf (((symbol-function 'herdr-agent-find)
                (lambda (_server terminal) (member terminal ,held))))
       ,@body)))

(defun limen-herdr-claude-tests--queued ()
  "Return the names of the agents waiting to be adopted."
  (mapcar (lambda (queued) (alist-get 'name (car queued)))
          limen-herdr-claude--adopt-queue))

(ert-deftest limen-herdr-claude-auto-adoption-opens-no-terminal ()
  "Opening a terminal costs a third of a second an automatic adoption
never asked for, so the agent is taken up and the terminal is not."
  (limen-herdr-claude-tests--with-queue nil
    (let ((scheduled 0)
          (adopted nil))
      (cl-letf (((symbol-function 'herdr-agent-adopt)
                 (cl-function
                  (lambda (agent &key server-key attach display &allow-other-keys)
                    (push (list (alist-get 'name agent) server-key attach display)
                          adopted)
                    'session)))
                ((symbol-function 'run-with-idle-timer)
                 (lambda (&rest _) (cl-incf scheduled) 'timer)))
        (limen-herdr-claude--maybe-adopt "/tmp/a.sock" "created"
                                         (limen-herdr-claude-tests--agent "1"))
        (should (= scheduled 1))
        (should-not adopted)
        (limen-herdr-claude--drain-adoptions)
        (should (equal adopted '(("1" "/tmp/a.sock" nil nil))))
        (should-not limen-herdr-claude--adopt-queue)))))

(ert-deftest limen-herdr-claude-auto-adoption-queues-an-agent-once ()
  (limen-herdr-claude-tests--with-queue nil
    (cl-letf (((symbol-function 'run-with-idle-timer) (lambda (&rest _) 'timer)))
      (dolist (type '("snapshot" "status" "restarted"))
        (limen-herdr-claude--maybe-adopt "/tmp/a.sock" type
                                         (limen-herdr-claude-tests--agent "1")))
      (limen-herdr-claude--maybe-adopt "/tmp/a.sock" "created"
                                       (limen-herdr-claude-tests--agent "2"))
      (should (equal (limen-herdr-claude-tests--queued) '("1" "2"))))))

(ert-deftest limen-herdr-claude-auto-adoption-passes-over-what-it-should-not-take ()
  (limen-herdr-claude-tests--with-queue '("t1")
    (cl-letf (((symbol-function 'run-with-idle-timer) (lambda (&rest _) 'timer)))
      (limen-herdr-claude--maybe-adopt "/tmp/a.sock" "status"
                                       (limen-herdr-claude-tests--agent "1"))
      (limen-herdr-claude--maybe-adopt "/tmp/a.sock" "created"
                                       (limen-herdr-claude-tests--agent "2" "codex"))
      (dolist (type '("finished" "removed" "lost" "labels"))
        (limen-herdr-claude--maybe-adopt "/tmp/a.sock" type
                                         (limen-herdr-claude-tests--agent "3")))
      (should-not limen-herdr-claude--adopt-queue))))

(ert-deftest limen-herdr-claude-auto-adoption-seeds-the-agents-already-running ()
  (limen-herdr-claude-tests--with-queue nil
    (cl-letf (((symbol-function 'run-with-idle-timer) (lambda (&rest _) 'timer))
              ((symbol-function 'herdr-server-key) (lambda () "/tmp/a.sock"))
              ((symbol-function 'herdr-agent-list)
               (lambda (&optional server)
                 (should (equal server "/tmp/a.sock"))
                 (list (limen-herdr-claude-tests--agent "1" "codex")
                       (limen-herdr-claude-tests--agent "2")))))
      (limen-herdr-claude--seed)
      (should (equal (limen-herdr-claude-tests--queued) '("2")))
      (should (equal (cdar limen-herdr-claude--adopt-queue) "/tmp/a.sock")))))

(provide 'limen-herdr-claude-tests)
;;; limen-herdr-claude-tests.el ends here
