;;; limen-scholia-tests.el --- Limen and scholia bridge tests -*- lexical-binding: t; -*-

(require 'cl-lib)
(require 'ert)
(require 'scholia)
(require 'scholia-test-helper)
(require 'limen-scholia)

(defmacro limen-scholia-tests--with-project (root &rest body)
  "Run BODY with ROOT bound to a fresh project directory and session store."
  (declare (indent 1) (debug (symbolp body)))
  `(scholia-test-with-session-directory
     (let ((,root (file-truename (make-temp-file "limen-scholia-root" t)))
           (scholia-visible-sessions nil)
           (scholia-project-sessions nil)
           (limen-project-path-deny-regexps nil))
       (unwind-protect
           (progn ,@body)
         (dolist (buffer (buffer-list))
           (when (and (buffer-file-name buffer)
                      (string-prefix-p ,root (buffer-file-name buffer)))
             (with-current-buffer buffer (set-buffer-modified-p nil))
             (kill-buffer buffer)))
         (delete-directory ,root t)))))

(defun limen-scholia-tests--annotate (file session beg end text)
  "Annotate BEG to END of FILE with TEXT in SESSION and return the buffer."
  (let ((buffer (find-file-noselect file)))
    (with-current-buffer buffer
      (setq-local scholia-session session)
      (scholia-mode 1)
      (scholia-create-chain beg end text)
      (scholia-core--store (scholia-core--buffer-annotations session) session))
    buffer))

(defun limen-scholia-tests--write (file content)
  (with-temp-file file (insert content))
  file)

(defun limen-scholia-tests--context (root)
  (limen-make-request :interface 'cli :project-root root
                      :frame (selected-frame) :window (selected-window)))

(defun limen-scholia-tests--names (records)
  (mapcar (lambda (record) (alist-get 'name record)) (append records nil)))

(ert-deftest limen-scholia-sessions-report-active-target-and-confined-file-counts ()
  (limen-scholia-tests--with-project root
    (let* ((outside (file-truename (make-temp-file "limen-scholia-outside" t)))
           (inside (limen-scholia-tests--write
                    (expand-file-name "inside.el" root) "alpha\nbeta\n"))
           (away (limen-scholia-tests--write
                  (expand-file-name "away.el" outside) "gamma\n"))
           (context (limen-scholia-tests--context root)))
      (unwind-protect
          (progn
            (limen-scholia-tests--annotate inside "review" 1 6 "check")
            (limen-scholia-tests--annotate away "review" 1 6 "far")
            (limen-scholia-tests--annotate inside "perf" 7 11 "slow")
            (let ((scholia-visible-sessions '("perf"))
                  (scholia-project-sessions (list (cons root "review"))))
              (let* ((records (limen-call "annotation.sessions" nil context))
                     (review (seq-find (lambda (r) (equal (alist-get 'name r) "review"))
                                       records))
                     (perf (seq-find (lambda (r) (equal (alist-get 'name r) "perf"))
                                     records)))
                (should (equal (sort (limen-scholia-tests--names records) #'string<)
                               '("perf" "review")))
                (should (eq (alist-get 'active review) :json-false))
                (should (eq (alist-get 'target review) t))
                (should (= (alist-get 'files review) 1))
                (should (eq (alist-get 'active perf) t))
                (should (eq (alist-get 'target perf) :json-false))
                (should (= (alist-get 'files perf) 1)))))
        (when-let* ((buffer (get-file-buffer away)))
          (set-buffer-modified-p nil)
          (kill-buffer buffer))
        (delete-directory outside t)))))

(ert-deftest limen-scholia-list-confines-files-and-caps-with-limit ()
  (limen-scholia-tests--with-project root
    (let* ((outside (file-truename (make-temp-file "limen-scholia-outside" t)))
           (inside (limen-scholia-tests--write
                    (expand-file-name "inside.el" root) "alpha\nbeta\n"))
           (away (limen-scholia-tests--write
                  (expand-file-name "away.el" outside) "gamma\n"))
           (context (limen-scholia-tests--context root)))
      (unwind-protect
          (progn
            (limen-scholia-tests--annotate inside "review" 1 6 "check")
            (limen-scholia-tests--annotate inside "review" 7 11 "again")
            (limen-scholia-tests--annotate away "review" 1 6 "far")
            (let* ((records (append (limen-call "annotation.list"
                                                '((session . "review")) context)
                                    nil)))
              (should (= (length records) 2))
              (should (seq-every-p (lambda (r) (equal (alist-get 'file r) inside))
                                   records))
              (should (equal (mapcar (lambda (r) (alist-get 'text r)) records)
                             '("check" "again")))
              (should (= (alist-get 'line (car records)) 1))
              (should (equal (alist-get 'annotated_text (car records)) "alpha"))
              (should (equal (alist-get 'session (car records)) "review")))
            (should (= (length (limen-call "annotation.list"
                                           '((session . "review") (limit . 1))
                                           context))
                       1))
            (should (= (length (limen-call "annotation.list"
                                           '((session . "review") (path . "inside.el"))
                                           context))
                       2))
            (let ((scholia-visible-sessions '("review")))
              (should (= (length (limen-call "annotation.list" nil context)) 2)))
            (should (= (length (limen-call "annotation.list" nil context)) 0))
            (should-error (limen-call "annotation.list" '((session . "missing"))
                                      context)
                          :type 'limen-invalid-arguments)
            (should-error (limen-call "annotation.list"
                                      `((session . "review") (path . ,away))
                                      context)
                          :type 'limen-operation-failed))
        (when-let* ((buffer (get-file-buffer away)))
          (set-buffer-modified-p nil)
          (kill-buffer buffer))
        (delete-directory outside t)))))

(ert-deftest limen-scholia-export-renders-rustc-for-a-file-and-a-session ()
  (limen-scholia-tests--with-project root
    (let* ((first (limen-scholia-tests--write
                   (expand-file-name "first.el" root) "alpha\nbeta\n"))
           (second (limen-scholia-tests--write
                    (expand-file-name "second.el" root) "gamma\n"))
           (context (limen-scholia-tests--context root)))
      (limen-scholia-tests--annotate first "review" 7 11 "check")
      (limen-scholia-tests--annotate second "review" 1 6 "again")
      (let ((one (limen-call "annotation.export"
                             '((session . "review") (path . "first.el")) context))
            (all (limen-call "annotation.export" '((session . "review")) context)))
        (should (stringp one))
        (should (string-match-p (concat "--> " (regexp-quote first) ":2:1 \\[") one))
        (should (string-match-p "\\^\\^\\^\\^ check" one))
        (should-not (string-match-p "again" one))
        (should (string-match-p "check" all))
        (should (string-match-p "again" all)))
      (should (string-match-p
               "check"
               (limen-call "annotation.export"
                           '((session . "review") (format . "integrate")) context)))
      (should-error (limen-call "annotation.export"
                                '((session . "review") (format . "bogus")) context)
                    :type 'limen-invalid-arguments)
      (should-error (limen-call "annotation.export" '((session . "missing")) context)
                    :type 'limen-invalid-arguments))))

(ert-deftest limen-scholia-context-field-names-visible-sessions-with-counts ()
  (limen-scholia-tests--with-project root
    (let* ((file (limen-scholia-tests--write
                  (expand-file-name "noted.el" root) "alpha\nbeta\n"))
           (context (limen-scholia-tests--context root))
           (buffer (limen-scholia-tests--annotate file "review" 1 6 "check")))
      (with-current-buffer buffer
        (should (equal (limen-scholia--context-field nil root)
                       '("annotations: review (1) — `limen annotations list`")))
        (let ((scholia-visible-sessions '("review")))
          (limen-scholia-tests--annotate
           (limen-scholia-tests--write (expand-file-name "other.el" root) "x\n")
           "perf" 1 2 "slow")
          (let ((scholia-visible-sessions '("review" "perf")))
            (should (equal (limen-scholia--context-field nil root)
                           '("annotations: review (1), perf — `limen annotations list`")))
            (should (equal (limen-scholia-tests--names
                            (alist-get 'sessions
                                       (alist-get 'annotations
                                                  (limen-call "context.get" nil context))))
                           '("review" "perf"))))))
      (with-temp-buffer
        (setq default-directory root)
        (should-not (limen-scholia--context-field nil root))
        (should-not (assq 'annotations (limen-call "context.get" nil context)))))))

(defun limen-scholia-tests--reply (name file parent text &optional agent)
  "Store TEXT answering PARENT in FILE of session NAME and return it.
With AGENT, the turn is that agent's, written from receiver session s1."
  (let* ((session-file (scholia-session-file name))
         (reply (scholia-db-make-annotation
                 (scholia-db-make-id) text nil nil nil nil nil
                 (scholia-db-annotation-id parent))))
    (if agent
        (scholia-db-add-agent-turn session-file file
                                   (scholia-db-annotation-set-agent reply agent "s1"))
      (scholia-db-add-reply session-file file reply)
      reply)))

(defun limen-scholia-tests--ids (turns)
  (mapcar (lambda (turn) (alist-get 'id turn)) (append turns nil)))

(defun limen-scholia-tests--agent-context (root)
  "Return a call from the agent reviewer in pane t7, receiver session s1."
  (limen-make-request :interface 'cli :project-root root
                      :caller (limen--make-caller :server "/tmp/hc.sock"
                                                  :terminal "t7")))

(defmacro limen-scholia-tests--as-reviewer (&rest body)
  "Run BODY with pane t7 running the agent reviewer in receiver session s1."
  (declare (indent 0) (debug (body)))
  `(let ((limen-calling-agent-functions
          (list (lambda (_server pane) (and (equal pane "t7") "reviewer")))))
     (cl-letf (((symbol-function 'limen-review-agent-receiver)
                (lambda (_agent)
                  (limen-review--make-receiver :session-id "s1"
                                               :transcript "/t/s1.jsonl"
                                               :provider 'claude))))
       ,@body)))

(ert-deftest limen-scholia-show-prints-a-thread-by-any-turn-id ()
  (limen-scholia-tests--with-project root
    (let* ((file (limen-scholia-tests--write
                  (expand-file-name "code.el" root) "alpha\nbeta\ngamma\n"))
           (context (limen-scholia-tests--context root))
           (head (scholia-db-add-root (scholia-session-file "review") file 1 2
                                      "Why both?"))
           (second (limen-scholia-tests--reply "review" file head "Because."
                                               "reviewer"))
           (third (limen-scholia-tests--reply "review" file second "Merge them."))
           (ids (mapcar #'scholia-db-annotation-id (list head second third)))
           (shown (limen-call "annotation.show" `((id . ,(nth 1 ids))) context))
           (turns (alist-get 'turns shown)))
      (should (equal (alist-get 'thread shown) (car ids)))
      (should (equal (alist-get 'reference shown)
                     (format "[thread %s] @code.el:1-2" (car ids))))
      (should (equal (alist-get 'anchor shown) "alpha\nbeta"))
      (should (equal (limen-scholia-tests--ids turns) ids))
      (should (equal (mapcar (lambda (turn) (alist-get 'marked turn)) turns)
                     '(:json-false t :json-false)))
      (should (equal (mapcar (lambda (turn) (alist-get 'author_kind turn)) turns)
                     '("user" "agent" "user")))
      (should (equal (alist-get 'author (aref turns 1)) "reviewer"))
      (should (equal (alist-get 'text (aref turns 2)) "Merge them."))
      (should (assq 'status (aref turns 0)))
      (should (string-prefix-p (alist-get 'reference shown) (alist-get 'text shown)))
      (should (string-match-p (regexp-quote (format "▶ [%s] Because." (nth 1 ids)))
                              (alist-get 'text shown)))
      (should (equal (alist-get 'thread
                                (limen-call "annotation.show"
                                            `((id . ,(car ids))) context))
                     (car ids)))
      (let* ((since (limen-call "annotation.show"
                                `((id . ,(nth 2 ids)) (since . ,(car ids)))
                                context))
             (text (alist-get 'text since)))
        (should (equal (limen-scholia-tests--ids (alist-get 'turns since))
                       (cdr ids)))
        (should (string-prefix-p (alist-get 'reference shown) text))
        (should (string-match-p (regexp-quote (format "[%s] Because.\n  — reviewer"
                                                      (nth 1 ids)))
                                text))
        (should (string-match-p (regexp-quote (format "▶ [%s] Merge them." (nth 2 ids)))
                                text))
        (should-not (string-match-p (regexp-quote "Why both?") text)))
      (should-error (limen-call "annotation.show" '((id . "missing")) context)
                    :type 'limen-invalid-arguments)
      (should-error (limen-call "annotation.show"
                                `((id . ,(car ids)) (since . "missing"))
                                context)
                    :type 'limen-invalid-arguments))))

(ert-deftest limen-scholia-list-gives-every-record-its-thread-and-status ()
  (limen-scholia-tests--with-project root
    (let* ((file (limen-scholia-tests--write
                  (expand-file-name "code.el" root) "alpha\nbeta\n"))
           (context (limen-scholia-tests--context root))
           (head (scholia-db-add-root (scholia-session-file "review") file 1 1 "One"))
           (reply (limen-scholia-tests--reply "review" file head "Two"))
           (records (append (limen-call "annotation.list" '((session . "review"))
                                        context)
                            nil)))
      (should (equal (mapcar (lambda (record) (alist-get 'id record)) records)
                     (mapcar #'scholia-db-annotation-id (list head reply))))
      (dolist (record records)
        (should (equal (alist-get 'thread record) (scholia-db-annotation-id head)))
        (should (assq 'status record))))))

(ert-deftest limen-scholia-list-open-mine-keeps-the-agents-awaiting-threads ()
  (limen-scholia-tests--with-project root
    (let* ((file (limen-scholia-tests--write
                  (expand-file-name "code.el" root) "alpha\nbeta\ngamma\ndelta\n"))
           (session-file (scholia-session-file "review"))
           (context (limen-scholia-tests--agent-context root))
           (answered (scholia-db-add-root session-file file 1 1 "Answered"))
           (awaiting (scholia-db-add-root session-file file 2 2 "Awaiting"))
           (other (scholia-db-add-root session-file file 3 3 "Elsewhere"
                                       :review-agent "other"))
           (sent (scholia-db-add-root (scholia-session-file "loose") file 4 4 "Sent"
                                      :sends (list (scholia-db-make-send
                                                    :queued "2026-12-17T12:00:00+0100"
                                                    :session-id "s1")))))
      (scholia-db-set-session-value session-file scholia-db-review-agent-key "reviewer")
      (limen-scholia-tests--reply "review" file answered "Done." "reviewer")
      (let ((follow (limen-scholia-tests--reply "review" file awaiting "Done?"
                                                "reviewer")))
        (limen-scholia-tests--reply "review" file follow "Not yet."))
      (limen-scholia-tests--as-reviewer
        (let* ((records (append (limen-call "annotation.list"
                                            '((session . "review") (open . t)
                                              (mine . t))
                                            context)
                                nil)))
          (should (equal (delete-dups (mapcar (lambda (r) (alist-get 'thread r))
                                              records))
                         (list (scholia-db-annotation-id awaiting))))
          (should (= (length records) 3))
          (should (seq-every-p (lambda (r) (assq 'status r)) records)))
        (should (equal (mapcar (lambda (r) (alist-get 'thread r))
                               (append (limen-call "annotation.list"
                                                   '((session . "loose") (mine . t))
                                                   context)
                                       nil))
                       (list (scholia-db-annotation-id sent))))
        (should-not (seq-find (lambda (r) (equal (alist-get 'thread r)
                                                 (scholia-db-annotation-id other)))
                              (limen-call "annotation.list"
                                          '((session . "review") (mine . t))
                                          context))))
      (should-error (limen-call "annotation.list" '((session . "review") (mine . t))
                                (limen-scholia-tests--context root))
                    :type 'limen-invalid-arguments))))

(ert-deftest limen-scholia-list-mine-without-a-session-walks-every-session ()
  (limen-scholia-tests--with-project root
    (let* ((outside (file-truename (make-temp-file "limen-scholia-outside" t)))
           (file (limen-scholia-tests--write
                  (expand-file-name "code.el" root) "alpha\nbeta\n"))
           (away (limen-scholia-tests--write
                  (expand-file-name "away.el" outside) "gamma\n"))
           (session-file (scholia-session-file "review"))
           (context (limen-scholia-tests--agent-context root))
           (sends (list (scholia-db-make-send :queued "2026-12-17T12:00:00+0100"
                                              :session-id "s1")))
           (bound (scholia-db-add-root session-file file 1 1 "Bound"))
           (sent (scholia-db-add-root (scholia-session-file "loose") file 2 2 "Sent"
                                      :sends sends))
           (far (scholia-db-add-root (scholia-session-file "loose") away 1 1 "Far"
                                     :sends sends)))
      (unwind-protect
          (progn
            (scholia-db-set-session-value session-file scholia-db-review-agent-key
                                          "reviewer")
            (limen-scholia-tests--as-reviewer
              (let* ((scholia-visible-sessions '("review"))
                     (threads (mapcar (lambda (r) (alist-get 'thread r))
                                      (limen-call "annotation.list" '((mine . t))
                                                  context))))
                (should (member (scholia-db-annotation-id bound) threads))
                (should (member (scholia-db-annotation-id sent) threads))
                (should-not (member (scholia-db-annotation-id far) threads)))))
        (delete-directory outside t)))))

(defmacro limen-scholia-tests--spying (calls &rest body)
  "Run BODY collecting the reloads and reply notes it makes into CALLS."
  (declare (indent 1) (debug (symbolp body)))
  `(let ((reload (symbol-function 'scholia-reload-annotations)))
     (cl-letf (((symbol-function 'scholia-reload-annotations)
                (lambda (file &optional session)
                  (push (list 'reload file session) ,calls)
                  (funcall reload file session)))
               ((symbol-function 'limen-review-note-reply)
                (lambda (session-id) (push (list 'note session-id) ,calls))))
       ,@body)))

(defun limen-scholia-tests--stored (name file id)
  "Return the turn ID stored for FILE in session NAME."
  (seq-find (lambda (turn) (equal (scholia-db-annotation-id turn) id))
            (scholia-db-record-annotations
             (scholia-db-record (scholia-session-file name) file))))

(ert-deftest limen-scholia-reply-is-the-calling-agents-delivered-turn ()
  (limen-scholia-tests--with-project root
    (let* ((file (limen-scholia-tests--write
                  (expand-file-name "code.el" root) "alpha\nbeta\n"))
           (head (scholia-db-add-root (scholia-session-file "review") file 1 1
                                      "Why?"))
           (thread (scholia-db-annotation-id head))
           (calls nil))
      (limen-scholia-tests--spying calls
        (limen-scholia-tests--as-reviewer
          (let* ((result (limen-call "annotation.reply"
                                     `((id . ,thread) (text . "Because."))
                                     (limen-scholia-tests--agent-context root)))
                 (turn (limen-scholia-tests--stored "review" file
                                                    (alist-get 'id result)))
                 (send (car (scholia-db-annotation-sends turn))))
            (should (equal (alist-get 'thread result) thread))
            (should (equal (scholia-db-annotation-reply-to turn) thread))
            (should (equal (scholia-db-annotation-text turn) "Because."))
            (should (eq (scholia-db-annotation-author-kind turn) 'agent))
            (should (equal (scholia-db-annotation-agent turn) "reviewer"))
            (should (equal (scholia-db-annotation-session-id turn) "s1"))
            (should (= (length (scholia-db-annotation-sends turn)) 1))
            (should (eq (limen-review-send-state send) 'delivered))
            (should (equal (scholia-db-send-session-id send) "s1"))
            (should (equal (scholia-db-send-agent send) "reviewer"))
            (should (equal (reverse calls)
                           `((reload ,file "review") (note "s1"))))))))))

(ert-deftest limen-scholia-reply-without-identity-is-the-users ()
  (limen-scholia-tests--with-project root
    (let* ((file (limen-scholia-tests--write
                  (expand-file-name "code.el" root) "alpha\nbeta\n"))
           (head (scholia-db-add-root (scholia-session-file "review") file 1 1
                                      "Why?"))
           (context (limen-scholia-tests--context root))
           (calls nil))
      (limen-scholia-tests--spying calls
        (let* ((result (limen-call "annotation.reply"
                                   `((id . ,(scholia-db-annotation-id head))
                                     (text . "Me too."))
                                   context))
               (turn (limen-scholia-tests--stored "review" file
                                                  (alist-get 'id result))))
          (should (eq (scholia-db-annotation-author-kind turn) 'user))
          (should-not (scholia-db-annotation-sends turn))
          (should (equal calls `((reload ,file "review"))))))
      (should-error (limen-call "annotation.reply"
                                '((id . "missing") (text . "x")) context)
                    :type 'limen-invalid-arguments)
      (should-error (limen-call "annotation.reply"
                                `((id . ,(scholia-db-annotation-id head)) (text . " "))
                                context)
                    :type 'limen-invalid-arguments))))

(ert-deftest limen-scholia-add-roots-a-thread-in-the-resolved-session ()
  (limen-scholia-tests--with-project root
    (let* ((file (limen-scholia-tests--write
                  (expand-file-name "code.el" root) "alpha\nbeta\ngamma\n"))
           (agent-context (limen-scholia-tests--agent-context root))
           (context (limen-scholia-tests--context root))
           (calls nil))
      (scholia-db-set-session-value (scholia-session-file "notes") "other" "x")
      (scholia-db-set-session-value (scholia-session-file "review")
                                    scholia-db-review-agent-key "reviewer")
      (limen-scholia-tests--spying calls
        (limen-scholia-tests--as-reviewer
          (let* ((result (limen-call "annotation.add"
                                     '((range . "code.el:2-3") (text . "Join these")
                                       (agent . "other"))
                                     agent-context))
                 (head (limen-scholia-tests--stored "review" file
                                                    (alist-get 'id result))))
            (should (equal (alist-get 'session result) "review"))
            (should (equal (alist-get 'file result) file))
            (should (= (alist-get 'line result) 2))
            (should (equal (scholia-db-annotation-annotated-text head) "beta\ngamma"))
            (should (equal (scholia-db-annotation-text head) "Join these"))
            (should (equal (scholia-db-annotation-review-agent head) "other"))
            (should (eq (scholia-db-annotation-author-kind head) 'agent))
            (should (equal (scholia-db-annotation-agent head) "reviewer"))
            (should (equal (scholia-db-annotation-session-id head) "s1"))
            (should (equal calls `((reload ,file "review")))))
          (should (equal (alist-get 'session
                                    (limen-call "annotation.add"
                                                '((range . "code.el:1") (text . "A")
                                                  (session . "notes"))
                                                agent-context))
                         "notes")))
        (let* ((result (limen-call "annotation.add"
                                   `((range . ,(concat file ":1")) (text . "Mine"))
                                   context))
               (head (limen-scholia-tests--stored (alist-get 'session result) file
                                                  (alist-get 'id result))))
          (should (equal (alist-get 'session result) (scholia-session-default-name)))
          (should (eq (scholia-db-annotation-author-kind head) 'user))
          (should-not (scholia-db-annotation-review-agent head))))
      (dolist (range '("code.el" "code.el:0" "code.el:3-2" "code.el:9"))
        (should-error (limen-call "annotation.add"
                                  `((range . ,range) (text . "x")) context)
                      :type 'limen-invalid-arguments))
      (should-error (limen-call "annotation.add"
                                '((range . "code.el:1") (text . "x")
                                  (session . "missing"))
                                context)
                    :type 'limen-invalid-arguments))))

(ert-deftest limen-scholia-add-outside-the-project-stores-nothing ()
  (limen-scholia-tests--with-project root
    (let* ((outside (file-truename (make-temp-file "limen-scholia-outside" t)))
           (away (limen-scholia-tests--write
                  (expand-file-name "away.el" outside) "gamma\n"))
           (context (limen-scholia-tests--context root)))
      (unwind-protect
          (progn
            (dolist (range (list (concat away ":1") "../away.el:1" "missing.el:1"))
              (should-error (limen-call "annotation.add"
                                        `((range . ,range) (text . "far"))
                                        context)
                            :type 'limen-operation-failed))
            (should-not (scholia-session-list)))
        (delete-directory outside t)))))

(provide 'limen-scholia-tests)
;;; limen-scholia-tests.el ends here
