;;; limen-review-tests.el --- Review threads against scholia -*- lexical-binding: t; -*-

(require 'cl-lib)
(require 'ert)
(require 'scholia)
(require 'scholia-core)
(require 'scholia-test-helper)
(require 'limen-review)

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

(provide 'limen-review-tests)
;;; limen-review-tests.el ends here
