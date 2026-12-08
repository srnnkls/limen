;;; limen-herd-tests.el --- Herd notice tests against herdr-herd -*- lexical-binding: t; -*-

(require 'cl-lib)
(require 'ert)
(require 'herdr-herd)
(require 'herdr-herd-tests)
(require 'herdr-status)
(require 'limen-herd)

(defmacro limen-herd-integration-tests--with-state (&rest body)
  (declare (indent 0) (debug t))
  `(let ((limen-herd--prompts (make-hash-table :test #'equal))
         (limen-herd--held (make-hash-table :test #'equal))
         (limen-herd--names (make-hash-table :test #'equal)))
     ,@body))

(defun limen-herd-integration-tests--event (event terminal session &rest fields)
  (prog1 (limen-herd--on-event "codex"
                               (append fields `((hook_event_name . ,event)
                                                (session_id . ,session)
                                                (server . "/tmp/hc.sock")
                                                (pane . ,terminal)
                                                (context . t)))
                               nil nil)
    (when limen-herd--queue-timer
      (cancel-timer limen-herd--queue-timer))
    (limen-herd--drain)))

(defun limen-herd-integration-tests--entry (cwd title &rest keys)
  "Return `herdr-herd-tests--entry' of CWD, TITLE and KEYS as hc reports it.
Its terminal stands for its pane, and KEYS may carry `:notify', the
terminal's `notify' label."
  (let ((entry (apply #'herdr-herd-tests--entry cwd title keys)))
    (append `((pane_id . ,(alist-get 'terminal_id entry))
              (tokens . ,(append (alist-get 'tokens entry)
                                 (and (plist-get keys :notify)
                                      `((notify . ,(plist-get keys :notify)))))))
            entry)))

(ert-deftest limen-herd-resolves-recipients-through-herdr ()
  (let ((one (limen-herd-integration-tests--entry
              "/tmp/projects/memex/" "index" :name "one" :terminal "t1" :herd "refactor"))
        (two (limen-herd-integration-tests--entry
              "/tmp/projects/nmnm/" "nmnm" :name "two" :terminal "t2" :herd "refactor"
              :notify "finished"))
        (three (limen-herd-integration-tests--entry
                "/tmp/dotfiles/" "dots" :name "three" :terminal "t3" :herd "refactor"))
        (loose (limen-herd-integration-tests--entry
                "/tmp/dotfiles/" "loose" :name "loose" :terminal "t4" :notify "finished"))
        (limen-herd--snapshot nil)
        (limen-herd--queue nil)
        (limen-herd--queue-timer nil))
    (herdr-herd-tests--with-stubs (list one two three loose)
      (limen-herd-integration-tests--with-state
        (limen-herd-integration-tests--event "UserPromptSubmit" "t1" "s1"
                                             '(prompt . "rebase onto main"))
        (limen-herd-integration-tests--event "Stop" "t1" "s1")
        (should-not herdr-herd-tests--prompts)
        (should (equal (limen-herd-integration-tests--event
                        "UserPromptSubmit" "t2" "s2" '(prompt . "next"))
                       "[herd refactor] one finished: \"rebase onto main\"."))
        (limen-herd-integration-tests--event "UserPromptSubmit" "t4" "s4"
                                             '(prompt . "alone"))
        (limen-herd-integration-tests--event "Stop" "t4" "s4")
        (should (= (hash-table-count limen-herd--held) 0))
        (limen-herd-subscribe (list three) '(exited))
        (should (equal (car herdr-herd-tests--labels)
                       '("t3" (notify . "exited"))))))))

(ert-deftest limen-herd-joining-members-learn-about-notices ()
  (let ((entry (herdr-herd-tests--entry "/tmp/projects/memex/" "index"
                                        :name "one" :terminal "t1"))
        (herdr-herd-protocol-functions (list #'limen-herd--protocol)))
    (herdr-herd-tests--with-stubs (list entry)
      (herdr-herd-add (list entry) "refactor")
      (should (string-match-p "notify=finished,exited"
                              (cdr (car herdr-herd-tests--prompts)))))))

(ert-deftest limen-herd-menu-attaches-to-the-herd-menu-only ()
  (unwind-protect
      (let ((new-agent (lookup-key herdr-status-mode-map "n"))
            (dispatch-n (transient-get-suffix 'herdr-status-dispatch "n")))
        (limen-herd--attach-menu)
        (limen-herd--attach-menu)
        (should (eq (plist-get (cdr (transient-get-suffix 'herdr-herd-dispatch "N"))
                               :command)
                    'limen-herd-dispatch))
        (should (eq (lookup-key herdr-status-mode-map "n") new-agent))
        (limen-herd--detach-menu)
        (should-not (ignore-errors (transient-get-suffix 'herdr-herd-dispatch "N")))
        (should (equal (transient-get-suffix 'herdr-status-dispatch "n") dispatch-n)))
    (limen-herd--detach-menu)))

(provide 'limen-herd-integration-tests)
;;; limen-herd-tests.el ends here
