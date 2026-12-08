;;; limen-scholia-tests.el --- Scholia bridge tests -*- lexical-binding: t; -*-

(require 'cl-lib)
(require 'ert)
(require 'limen-scholia)

(ert-deftest limen-scholia-references-name-annotations-by-file-and-line ()
  (let* ((root (file-name-as-directory (make-temp-file "limen-scholia" t)))
         (file (expand-file-name "limen.el" root)))
    (unwind-protect
        (progn
          (with-temp-file file (insert "code"))
          (cl-letf (((symbol-function 'limen-scholia--visible-sessions)
                     (lambda () '("default")))
                    ((symbol-function 'limen-scholia--confined-files)
                     (lambda (_name _root) (list file "buffer:0ff")))
                    ((symbol-function 'limen-scholia--session-records-for)
                     (lambda (_name files) (mapcar (lambda (each) (list :file each))
                                                   files)))
                    ((symbol-function 'scholia-db-record-file)
                     (lambda (record) (plist-get record :file)))
                    ((symbol-function 'scholia-db-record-annotations)
                     (lambda (record)
                       (when (equal (plist-get record :file) file)
                         '((:line 12 :text "needs a test")
                           (:line 40 :text "rename this")))))
                    ((symbol-function 'scholia-db-annotation-line)
                     (lambda (annotation) (plist-get annotation :line)))
                    ((symbol-function 'scholia-db-annotation-text)
                     (lambda (annotation) (plist-get annotation :text))))
            (cl-progv '(limen-scholia-available-p) '(t)
              (should (equal (limen-scholia-annotation-references root)
                             '(("limen.el:12" . "needs a test")
                               ("limen.el:40" . "rename this"))))
              (should-not (limen-scholia-annotation-references nil)))
            (cl-progv '(limen-scholia-available-p) '(nil)
              (should-not (limen-scholia-annotation-references root)))))
      (delete-directory root t))))

(defvar scholia-edit-icon)
(defvar scholia-edit-icon-fallback)

(ert-deftest limen-scholia-composer-p-needs-scholia-mode-defined-and-on ()
  "A buffer opened before scholia's mode is defined carries no annotations."
  (skip-unless (not (boundp 'scholia-mode)))
  (with-temp-buffer
    (cl-progv '(limen-scholia-available-p) '(t)
      (should-not (limen-scholia-composer-p (current-buffer))))))

(ert-deftest limen-scholia-composer-part-names-a-session-not-the-default ()
  (with-temp-buffer
    (let ((session "review")
          (scholia-edit-icon "nf-md-comment_quote_outline")
          (scholia-edit-icon-fallback "❝"))
      (cl-letf (((symbol-function 'scholia-session-name) (lambda () session))
                ((symbol-function 'scholia-session-default-name) (lambda () "default"))
                ((symbol-function 'scholia-edit-glyph)
                 (lambda (&rest _) (propertize "G" 'face '(:foreground "#F5DD8E")))))
        (should (equal (limen-scholia-composer-part (current-buffer) 'file)
                       "review · buffer"))
        (setq session "default")
        (should (equal (limen-scholia-composer-part (current-buffer) nil) "off"))
        (should (equal (limen-scholia-composer-part (current-buffer) 'region)
                       "selection"))
        (let ((glyph (limen-scholia-composer-glyph)))
          (should (equal glyph "G"))
          (should-not (text-properties-at 0 glyph)))))))

(defmacro limen-scholia-tests--with-quoting (&rest body)
  "Run BODY with annotations read as plists and herdr quoting stubbed."
  (declare (indent 0) (debug t))
  `(cl-letf (((symbol-function 'scholia-db-annotation-line)
              (lambda (annotation) (plist-get annotation :line)))
             ((symbol-function 'scholia-db-annotation-annotated-text)
              (lambda (annotation) (plist-get annotation :annotated-text)))
             ((symbol-function 'scholia-db-annotation-text)
              (lambda (annotation) (plist-get annotation :text)))
             ((symbol-function 'scholia-export--threads)
              (lambda (annotations)
                (let ((threads (mapcar (lambda (annotation)
                                         (list (cons annotation 0)))
                                       annotations)))
                  (cons (seq-filter (lambda (thread) (plist-get (caar thread) :line))
                                    threads)
                        (seq-remove (lambda (thread) (plist-get (caar thread) :line))
                                    threads)))))
             ((symbol-function 'herdr-message-quote)
              (lambda (text &optional place conversation)
                (format "<%s|%s|%s>" text place conversation))))
     ,@body))

(ert-deftest limen-scholia-composer-payload-quotes-annotations-as-selections ()
  "Each thread quotes its marked text as a selection, its notes below."
  (let* ((root (file-name-as-directory (make-temp-file "limen-scholia" t)))
         (file (expand-file-name "src/app.typ" root))
         asked)
    (unwind-protect
        (with-temp-buffer
          (setq default-directory root)
          (insert "alpha beta gamma")
          (limen-scholia-tests--with-quoting
            (cl-letf (((symbol-function 'limen--project-root) (lambda (_) root))
                      ((symbol-function 'herdr-message--conversation-p) #'ignore)
                      ((symbol-function 'scholia-herdr-annotations)
                       (lambda (scope &optional beg end)
                         (setq asked (list scope beg end (point)))
                         `((,file (:line 16 :annotated-text "a\nb\n" :text "Too narrow?")
                                  (:text "Detached."))
                           ("/elsewhere/other.typ" (:line 1 :annotated-text "x" :text "x"))))))
              (should (equal (limen-scholia-composer-payload
                              (current-buffer) 'region '(7 . 12))
                             (concat "<a\nb\n|src/app.typ:16-17|nil>\n\nToo narrow?"
                                     "\n\n<|src/app.typ|nil>\n\nDetached.")))
              (should (equal asked '(region 7 12 7)))
              (should (= (point) (point-max)))
              (cl-letf (((symbol-function 'scholia-herdr-annotations) #'ignore))
                (should-not (limen-scholia-composer-payload
                             (current-buffer) 'point '(1 . 1)))))))
      (delete-directory root t))))

(ert-deftest limen-scholia-composer-payload-quotes-the-agents-conversation ()
  "Text marked in the agent's own conversation is quoted as what was said."
  (with-temp-buffer
    (limen-scholia-tests--with-quoting
      (cl-letf (((symbol-function 'limen--project-root) (lambda (_) default-directory))
                ((symbol-function 'herdr-message--conversation-p)
                 (lambda (target) (equal target "agent")))
                ((symbol-function 'scholia-herdr-annotations)
                 (lambda (&rest _)
                   '((nil (:line 3 :annotated-text "It fails." :text "Why?"))))))
        (should (equal (limen-scholia-composer-payload
                        (current-buffer) 'point '(1 . 1) "agent")
                       "<It fails.|nil|t>\n\nWhy?"))
        (should (equal (limen-scholia-composer-payload
                        (current-buffer) 'point '(1 . 1) "other")
                       "<It fails.|nil|nil>\n\nWhy?"))))))

(provide 'limen-scholia-tests)
;;; limen-scholia-tests.el ends here
