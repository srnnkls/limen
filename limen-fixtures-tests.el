;;; limen-fixtures-tests.el --- Fixtures shared by the test suites -*- lexical-binding: t; -*-

(require 'json)

(defconst limen-fixtures-transcripts
  (expand-file-name "fixtures/transcripts/"
                    (file-name-directory (or load-file-name buffer-file-name)))
  "Directory of transcript lines copied from each harness's own files.")

(defun limen-fixtures-transcript (harness prompt other)
  "Return HARNESS's fixture transcript with PROMPT and OTHER filled in.
A line holding `{{prompt}}' is a user prompt record and one holding
`{{other}}' is not; both texts are put in as JSON strings hold them."
  (let ((escape (lambda (text) (substring (json-encode-string text) 1 -1))))
    (with-temp-buffer
      (insert-file-contents
       (expand-file-name (format "%s.jsonl" harness) limen-fixtures-transcripts))
      (string-replace "{{other}}" (funcall escape other)
                      (string-replace "{{prompt}}" (funcall escape prompt)
                                      (buffer-string))))))

(defun limen-fixtures-transcript-file (harness prompt other)
  "Write HARNESS's fixture transcript with PROMPT and OTHER and return its name.
See `limen-fixtures-transcript' for where they go."
  (let ((file (make-temp-file "limen-transcript" nil ".jsonl")))
    (write-region (limen-fixtures-transcript harness prompt other) nil file nil 'silent)
    file))

(provide 'limen-fixtures-tests)
;;; limen-fixtures-tests.el ends here
