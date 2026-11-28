;;; limen-activity-tests.el --- Agent activity tests -*- lexical-binding: t; -*-

(require 'cl-lib)
(require 'ert)
(require 'limen-activity)
(require 'limen-test-helper)

(defmacro limen-activity-tests--with-records (&rest body)
  "Run BODY with empty activity records and no refresh to request."
  (declare (indent 0))
  `(let ((limen-activity--heard (make-hash-table :test #'equal))
         (limen-activity--written (make-hash-table :test #'equal))
         (limen-activity--transcripts (make-hash-table :test #'equal)))
     (cl-letf (((symbol-function 'run-at-time) #'ignore)
               ((symbol-function 'herdr-entry-directory) #'ignore))
       ,@body)))

(defun limen-activity-tests--entry (pane)
  "Return a Claude agent entry running in PANE of the alpha server."
  `((agent . "claude") (server_key . "/tmp/alpha.sock") (pane_id . ,pane)
    (agent_session . ((value . "s1")))))

(defun limen-activity-tests--transcript (time)
  "Return a temporary transcript whose last record was written at TIME."
  (let ((file (make-temp-file "limen-activity" nil ".jsonl")))
    (limen-activity-tests--append file time)
    file))

(defun limen-activity-tests--append (file time)
  "Append a record written at TIME to FILE, then touch FILE an hour on."
  (write-region (format "{\"type\":\"user\",\"timestamp\":\"%s\"}\n"
                        (format-time-string "%FT%T.000Z" time t))
                nil file t 'silent)
  (set-file-times file (time-add time 3600)))

(ert-deftest limen-activity-dates-an-agent-by-its-later-hook-or-write ()
  (limen-activity-tests--with-records
    (let* ((written (encode-time '(0 0 9 1 11 2026 nil nil t)))
           (heard (encode-time '(0 0 10 1 11 2026 nil nil t)))
           (file (limen-activity-tests--transcript written)))
      (unwind-protect
          (progn
            (cl-letf (((symbol-function 'current-time) (lambda () heard)))
              (limen-activity--record
               "claude" `((server . "/tmp/alpha.sock") (pane . "%1")
                          (transcript_path . ,file))
               nil nil))
            (should (time-equal-p (limen-activity-time
                                   (limen-activity-tests--entry "%1"))
                                  heard))
            (limen-activity-tests--append file (time-add heard 60))
            (should (time-equal-p (limen-activity-time
                                   (limen-activity-tests--entry "%1"))
                                  (time-add heard 60))))
        (delete-file file)))))

(ert-deftest limen-activity-reads-an-unheard-agent-from-its-transcript ()
  (limen-activity-tests--with-records
    (let* ((written (encode-time '(0 0 9 1 11 2026 nil nil t)))
           (file (limen-activity-tests--transcript written))
           (lookups 0))
      (unwind-protect
          (cl-letf (((symbol-function 'limen-transcript-file)
                     (lambda (provider session _root)
                       (cl-incf lookups)
                       (and (eq provider 'claude) (equal session "s1") file))))
            (should (time-equal-p (limen-activity-time
                                   (limen-activity-tests--entry "%2"))
                                  written))
            (limen-activity-time (limen-activity-tests--entry "%2"))
            (should (= lookups 1)))
        (delete-file file)))))

(ert-deftest limen-activity-knows-nothing-of-a-silent-agent ()
  (limen-activity-tests--with-records
    (cl-letf (((symbol-function 'limen-transcript-file) #'ignore))
      (should-not (limen-activity-time (limen-activity-tests--entry "%3"))))))

(provide 'limen-activity-tests)
;;; limen-activity-tests.el ends here
