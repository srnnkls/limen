;;; limen-review-tests.el --- Review threads against scholia -*- lexical-binding: t; -*-

(require 'cl-lib)
(require 'ert)
(require 'scholia)
(require 'scholia-core)
(require 'scholia-test-helper)
(require 'scholia-export)
(require 'limen-review)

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
                      (scholia-thread-select-send
                       session-file
                       (list (cons file (scholia-db-record-annotations
                                         (scholia-db-record session-file file))))))))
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

(provide 'limen-review-tests)
;;; limen-review-tests.el ends here
