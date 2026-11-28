;;; limen-hooks-domain-tests.el --- Hook transport domain tests -*- lexical-binding: t; -*-

(require 'cl-lib)
(require 'ert)
(require 'limen-hooks-domain)
(require 'limen-test-helper)

(defconst limen-hooks-domain-tests--started "Tue Nov 14 22:13:20 2023"
  "The `ps -o lstart=' text of the test instance.")

(defun limen-hooks-domain-tests--instance (&optional pid start)
  (limen-hooks-instance-create :pid (or pid 4242) :start (or start 1700000000)
                               :started limen-hooks-domain-tests--started))

(defun limen-hooks-domain-tests--runtime ()
  (limen-hooks-runtime-create :root "/run/limen/" :cap 16777216
                              :instance (limen-hooks-domain-tests--instance)))

(defun limen-hooks-domain-tests--settings ()
  (limen-hooks-settings-create :repeat 3 :spill 65536
                               :turns '(("claude" "PostToolUse"))))

(defun limen-hooks-domain-tests--adopt (runtime)
  (limen-hooks-domain-adopt-directory
   runtime (limen-hooks-session-key-create :id "limen-1")
   "/run/limen/sessions/s-bGltZW4tMQ.."))

(defun limen-hooks-domain-tests--render (runtime directory block &optional pending)
  (limen-hooks-domain-render runtime directory block (list 'fingerprint block)
                             pending nil (limen-hooks-domain-tests--settings)
                             "SKILL" 1700000500))

(defun limen-hooks-domain-tests--deliver (version form &optional pid start)
  (limen-hooks-delivery-create
   :instance (limen-hooks-domain-tests--instance pid start)
   :version version :form form :shortened 0))

(defun limen-hooks-domain-tests--block (file)
  (concat "Emacs context\nfile: " file "\nmode: emacs-lisp-mode"))

(ert-deftest limen-hooks-domain-constructors-reject-what-their-invariants-exclude ()
  (let ((instance (limen-hooks-domain-tests--instance)))
    (pcase-dolist (`(,constructor . ,arguments)
                   `((limen-hooks-instance-create :pid 0 :start 1700000000 :started "x")
                     (limen-hooks-instance-create :pid "4242" :start 1700000000 :started "x")
                     (limen-hooks-instance-create :pid 4242 :start "1700000000" :started "x")
                     (limen-hooks-instance-create :pid 4242 :start 1700000000 :started "")
                     (limen-hooks-session-key-create :id "")
                     (limen-hooks-session-key-create :id nil)
                     (limen-hooks-pane-key-create :server "" :pane "%7")
                     (limen-hooks-pane-key-create :server "/run/h.sock" :pane "")
                     (limen-hooks-delivery-create :instance ,instance :version 4
                                                  :form none :shortened 0)
                     (limen-hooks-delivery-create :instance ,instance :version 4
                                                  :form bogus :shortened 0)
                     (limen-hooks-delivery-create :instance ,instance :version -1
                                                  :form whole :shortened 0)
                     (limen-hooks-delivery-create :instance ,instance :version 4
                                                  :form whole :shortened -1)
                     (limen-hooks-delivery-create :instance "4242-1700000000" :version 4
                                                  :form whole :shortened 0)
                     (limen-hooks-cursor-create :instance ,instance :version -1 :shortened 0)
                     (limen-hooks-cursor-create :instance "4242-1700000000" :version 4
                                                :shortened 0)
                     (limen-hooks-pending-create :context ((line . 1)) :version -1)
                     (limen-hooks-settings-create :repeat -1 :spill 65536 :turns nil)
                     (limen-hooks-settings-create :repeat 3 :spill 0 :turns nil)
                     (limen-hooks-claim-create :notice "" :pid 77 :epoch 1700000300)
                     (limen-hooks-claim-create :notice "1700000000.0000000001" :pid 0
                                               :epoch 1700000300)
                     (limen-hooks-claim-create :notice "1700000000.0000000001" :pid 77
                                               :epoch "now")
                     (limen-hooks-owner-create :instance nil :since 1700000000)
                     (limen-hooks-owner-create :instance ,instance :since "x")
                     (limen-hooks-yielding-create :owner "4242-1700000000")
                     (limen-hooks-unowned-create :reason bogus)
                     (limen-hooks-log-active-create :offset -1)
                     (limen-hooks-log-rotating-create :rotated-offset -1 :rotated-at 1700000000
                                                      :active-offset 0)
                     (limen-hooks-log-rotating-create :rotated-offset 300 :rotated-at 1700000000
                                                      :active-offset "0")
                     (limen-hooks-runtime-create :root "/run/limen/" :cap 0
                                                 :instance ,instance)))
      (ert-info ((format "%S %S" constructor arguments))
        (should-error (apply constructor arguments) :type 'limen-hooks-invalid)))))

(ert-deftest limen-hooks-domain-constructors-accept-representative-values ()
  (let ((instance (limen-hooks-domain-tests--instance)))
    (pcase-dolist (`(,accessor ,expected ,constructor . ,arguments)
                   `((limen-hooks-instance-started ,limen-hooks-domain-tests--started
                                                   limen-hooks-instance-create
                                                   :pid 4242 :start 1700000000
                                                   :started ,limen-hooks-domain-tests--started)
                     (limen-hooks-session-key-id "limen-1"
                                                 limen-hooks-session-key-create :id "limen-1")
                     (limen-hooks-pane-key-pane "%7"
                                                limen-hooks-pane-key-create
                                                :server "/run/h.sock" :pane "%7")
                     (limen-hooks-delivery-form whole
                                                limen-hooks-delivery-create
                                                :instance ,instance :version 4 :form whole
                                                :shortened 0)
                     (limen-hooks-delivery-form diff
                                                limen-hooks-delivery-create
                                                :instance ,instance :version 4 :form diff
                                                :shortened 1)
                     (limen-hooks-delivery-form unchanged
                                                limen-hooks-delivery-create
                                                :instance ,instance :version 0
                                                :form unchanged :shortened 2)
                     (limen-hooks-cursor-version 4
                                                 limen-hooks-cursor-create
                                                 :instance ,instance :version 4 :shortened 0)
                     (limen-hooks-pending-version 7
                                                  limen-hooks-pending-create
                                                  :context ((line . 1)) :version 7)
                     (limen-hooks-settings-repeat 0
                                                  limen-hooks-settings-create
                                                  :repeat 0 :spill 65536
                                                  :turns (("claude" "PostToolUse")))
                     (limen-hooks-claim-pid 77
                                            limen-hooks-claim-create
                                            :notice "1700000000.0000000001" :pid 77
                                            :epoch 1700000300)
                     (limen-hooks-owner-since 1700000000
                                              limen-hooks-owner-create
                                              :instance ,instance :since 1700000000)
                     (limen-hooks-unowned-reason unclaimed
                                                 limen-hooks-unowned-create :reason unclaimed)
                     (limen-hooks-unowned-reason relative
                                                 limen-hooks-unowned-create :reason relative)
                     (limen-hooks-unowned-reason foreign-owner
                                                 limen-hooks-unowned-create :reason foreign-owner)
                     (limen-hooks-unowned-reason group-or-other-bits
                                                 limen-hooks-unowned-create
                                                 :reason group-or-other-bits)
                     (limen-hooks-unowned-reason missing-parent
                                                 limen-hooks-unowned-create
                                                 :reason missing-parent)
                     (limen-hooks-log-active-offset 0
                                                    limen-hooks-log-active-create :offset 0)
                     (limen-hooks-log-rotating-rotated-at 1700000000
                                                          limen-hooks-log-rotating-create
                                                          :rotated-offset 300
                                                          :rotated-at 1700000000
                                                          :active-offset 0)
                     (limen-hooks-runtime-cap 16777216
                                              limen-hooks-runtime-create
                                              :root "/run/limen/" :cap 16777216
                                              :instance ,instance)))
      (ert-info ((format "%S %S" constructor arguments))
        (should (equal (funcall accessor (apply constructor arguments)) expected))))))

(ert-deftest limen-hooks-domain-key-chooses-the-session-id-first ()
  (let ((session (limen-hooks-session-key-create :id "limen-1"))
        (pane (limen-hooks-pane-key-create :server "/run/h.sock" :pane "%7")))
    (should (equal (limen-hooks-domain-key "limen-1" "/run/h.sock" "%7") session))
    (should (equal (limen-hooks-domain-key "limen-1" nil nil) session))
    (should (equal (limen-hooks-domain-key nil "/run/h.sock" "%7") pane))
    (should (equal (limen-hooks-domain-key "" "/run/h.sock" "%7") pane))
    (should-not (limen-hooks-domain-key nil "/run/h.sock" nil))
    (should-not (limen-hooks-domain-key nil nil "%7"))))

(ert-deftest limen-hooks-domain-timing-replays-what-precedes-the-owner ()
  (let ((owner (limen-hooks-owner-create
                :instance (limen-hooks-domain-tests--instance) :since 1700000100)))
    (should (eq (limen-hooks-domain-timing owner 1700000099) 'replay))
    (should (eq (limen-hooks-domain-timing owner 1700000100) 'live))
    (should (eq (limen-hooks-domain-timing owner 1700000200) 'live))))

(ert-deftest limen-hooks-domain-root-problem-names-each-unusable-root ()
  (let* ((parent (make-temp-file "limen-hooks-root" t))
         (root (expand-file-name "limen" parent))
         (uid (user-uid)))
    (unwind-protect
        (cl-labels ((problem (name uid)
                      (limen-hooks-domain-root-problem
                       name (file-attributes root 'integer)
                       (file-attributes parent 'integer) uid)))
          (make-directory root)
          (set-file-modes root #o700)
          (should-not (problem root uid))
          (should (eq (problem "limen" uid) 'relative))
          (should (eq (problem root (1+ uid)) 'foreign-owner))
          (set-file-modes root #o770)
          (should (eq (problem root uid) 'group-or-other-bits))
          (set-file-modes root #o705)
          (should (eq (problem root uid) 'group-or-other-bits))
          (should (eq (limen-hooks-domain-root-problem
                       (expand-file-name "missing/limen" parent) nil nil uid)
                      'missing-parent)))
      (delete-directory parent t))))

(ert-deftest limen-hooks-domain-retire-p-waits-for-an-idle-directory-without-answers ()
  (should (limen-hooks-domain-retire-p 1700000000 nil (+ 1700000000 86401) 86400))
  (should-not (limen-hooks-domain-retire-p 1700000000 t (+ 1700000000 86401) 86400))
  (should-not (limen-hooks-domain-retire-p 1700000000 nil (+ 1700000000 3600) 86400)))

(ert-deftest limen-hooks-domain-settled-p-waits-past-the-hook-timeout ()
  (should (limen-hooks-domain-settled-p 1700000000 1700000006 5))
  (should-not (limen-hooks-domain-settled-p 1700000000 1700000003 5)))

(ert-deftest limen-hooks-domain-changed-fields-keeps-only-what-changed ()
  (should (equal (limen-hooks-domain-changed-fields
                  (limen-hooks-domain-tests--block "a.el:9:0")
                  (limen-hooks-domain-tests--block "a.el:1:0"))
                 (concat "Emacs context — changed since the last prompt\n"
                         "file: a.el:9:0\n"
                         "unchanged: mode")))
  (should (equal (limen-hooks-domain-changed-fields
                  "Emacs context\nmode: emacs-lisp-mode"
                  (limen-hooks-domain-tests--block "a.el:1:0"))
                 (concat "Emacs context — changed since the last prompt\n"
                         "removed: file\n"
                         "unchanged: mode")))
  (should-not (limen-hooks-domain-changed-fields
               (limen-hooks-domain-tests--block "a.el:1:0")
               (limen-hooks-domain-tests--block "a.el:1:0")))
  (should-not (limen-hooks-domain-changed-fields
               (concat (limen-hooks-domain-tests--block "a.el:9:0") "\n```\nnew\n```")
               (concat (limen-hooks-domain-tests--block "a.el:1:0") "\n```\nold\n```"))))

(ert-deftest limen-hooks-domain-render-advances-the-version-only-on-a-changed-block ()
  (let* ((runtime (limen-hooks-domain-tests--runtime))
         (directory (limen-hooks-domain-tests--adopt runtime))
         (block (limen-hooks-domain-tests--block "a.el:1:0"))
         (first (limen-hooks-domain-tests--render runtime directory block))
         (again (limen-hooks-domain-render
                 runtime directory block 'moved nil nil
                 (limen-hooks-domain-tests--settings) "SKILL" 1700000600))
         (changed (limen-hooks-domain-tests--render
                   runtime directory (limen-hooks-domain-tests--block "a.el:9:0"))))
    (should (= (limen-hooks-generation-version again)
               (limen-hooks-generation-version first)))
    (should (= (limen-hooks-generation-version changed)
               (1+ (limen-hooks-generation-version first))))
    (should (= (limen-hooks-directory-version directory)
               (limen-hooks-generation-version changed)))
    (should (= (limen-hooks-generation-seq again)
               (1+ (limen-hooks-generation-seq first))))
    (should (= (limen-hooks-generation-seq changed)
               (1+ (limen-hooks-generation-seq again))))
    (should (= (limen-hooks-runtime-seq runtime)
               (limen-hooks-generation-seq changed)))
    (should (equal (limen-hooks-generation-published-at again) 1700000600))
    (should (equal (limen-hooks-generation-block changed)
                   (limen-hooks-domain-tests--block "a.el:9:0")))
    (should (equal (limen-hooks-generation-skill changed) "SKILL"))
    (should (equal (limen-hooks-generation-instance changed)
                   (limen-hooks-runtime-instance runtime)))))

(ert-deftest limen-hooks-domain-render-stores-the-fingerprint ()
  (let* ((runtime (limen-hooks-domain-tests--runtime))
         (directory (limen-hooks-domain-tests--adopt runtime))
         (block (limen-hooks-domain-tests--block "a.el:1:0")))
    (limen-hooks-domain-render runtime directory block '(window 1 tick 3) nil nil
                               (limen-hooks-domain-tests--settings) "SKILL" 1700000500)
    (should (equal (limen-hooks-directory-fingerprint directory) '(window 1 tick 3)))
    (limen-hooks-domain-render runtime directory block '(window 2 tick 3) nil nil
                               (limen-hooks-domain-tests--settings) "SKILL" 1700000501)
    (should (equal (limen-hooks-directory-fingerprint directory) '(window 2 tick 3)))))

(ert-deftest limen-hooks-domain-render-stamps-pending-context-once-and-keeps-it-on-nil ()
  (let* ((runtime (limen-hooks-domain-tests--runtime))
         (directory (limen-hooks-domain-tests--adopt runtime))
         (context '((path . "/tmp/p/a.el") (line . 1) (column . 0)))
         (held (limen-hooks-domain-tests--render
                runtime directory (limen-hooks-domain-tests--block "a.el:1:0") context))
         (later (limen-hooks-domain-tests--render
                 runtime directory (limen-hooks-domain-tests--block "a.el:9:0"))))
    (should (= (limen-hooks-generation-pending-version held)
               (limen-hooks-generation-version held)))
    (should (= (limen-hooks-generation-pending-version later)
               (limen-hooks-generation-version held)))
    (should (> (limen-hooks-generation-version later)
               (limen-hooks-generation-version held)))
    (let ((pending (limen-hooks-directory-pending directory)))
      (should (equal (limen-hooks-pending-context pending) context))
      (should (= (limen-hooks-pending-version pending)
                 (limen-hooks-generation-version held))))))

(ert-deftest limen-hooks-domain-render-rejects-an-unknown-withheld-reason ()
  (let* ((runtime (limen-hooks-domain-tests--runtime))
         (directory (limen-hooks-domain-tests--adopt runtime)))
    (dolist (withheld '(mode-off not-answered detached))
      (ert-info ((format "%S" withheld))
        (should (eq (limen-hooks-generation-withheld
                     (limen-hooks-domain-render
                      runtime directory (limen-hooks-domain-tests--block "a.el:1:0")
                      'print nil withheld (limen-hooks-domain-tests--settings)
                      "SKILL" 1700000500))
                    withheld))))
    (should-error (limen-hooks-domain-render
                   runtime directory (limen-hooks-domain-tests--block "a.el:1:0")
                   'print nil 'asleep (limen-hooks-domain-tests--settings)
                   "SKILL" 1700000500)
                  :type 'limen-hooks-invalid)))

(ert-deftest limen-hooks-domain-apply-delivery-advances-base-and-clears-pending-per-ad-17 ()
  (let* ((runtime (limen-hooks-domain-tests--runtime))
         (instance (limen-hooks-runtime-instance runtime))
         (directory (limen-hooks-domain-tests--adopt runtime))
         (first (limen-hooks-domain-tests--render
                 runtime directory (limen-hooks-domain-tests--block "a.el:1:0")))
         (second (limen-hooks-domain-tests--render
                  runtime directory (limen-hooks-domain-tests--block "a.el:5:0")
                  '((line . 5))))
         (diffed (limen-hooks-generation-version first))
         (whole (limen-hooks-generation-version second)))
    (limen-hooks-domain-apply-delivery
     directory (limen-hooks-domain-tests--deliver diffed 'diff) instance)
    (should (= (limen-hooks-directory-base directory) diffed))
    (should (equal (limen-hooks-pending-context (limen-hooks-directory-pending directory))
                   '((line . 5))))
    (let ((generation (limen-hooks-domain-tests--render
                       runtime directory (limen-hooks-domain-tests--block "a.el:9:0"))))
      (should (= (limen-hooks-generation-base generation) diffed))
      (should (equal (limen-hooks-generation-diff generation)
                     (concat "Emacs context — changed since the last prompt\n"
                             "file: a.el:9:0\n"
                             "unchanged: mode"))))
    (limen-hooks-domain-apply-delivery
     directory (limen-hooks-domain-tests--deliver whole 'whole) instance)
    (should (= (limen-hooks-directory-base directory) whole))
    (should-not (limen-hooks-directory-pending directory))
    (let ((generation (limen-hooks-domain-tests--render
                       runtime directory (limen-hooks-domain-tests--block "a.el:7:0"))))
      (should (= (limen-hooks-generation-base generation) whole))
      (should-not (limen-hooks-generation-pending-version generation))
      (should (equal (limen-hooks-generation-diff generation)
                     (concat "Emacs context — changed since the last prompt\n"
                             "file: a.el:7:0\n"
                             "unchanged: mode"))))))

(ert-deftest limen-hooks-domain-apply-delivery-ignores-a-foreign-or-missing-delivery ()
  (let* ((runtime (limen-hooks-domain-tests--runtime))
         (instance (limen-hooks-runtime-instance runtime))
         (directory (limen-hooks-domain-tests--adopt runtime)))
    (limen-hooks-domain-tests--render
     runtime directory (limen-hooks-domain-tests--block "a.el:1:0") '((line . 1)))
    (let ((version (limen-hooks-directory-version directory))
          (before (prin1-to-string directory)))
      (limen-hooks-domain-apply-delivery
       directory (limen-hooks-domain-tests--deliver version 'whole 4141 1600000000)
       instance)
      (should (equal (prin1-to-string directory) before))
      (limen-hooks-domain-apply-delivery
       directory (limen-hooks-domain-tests--deliver version 'whole 4242 1600000000)
       instance)
      (should (equal (prin1-to-string directory) before))
      (limen-hooks-domain-apply-delivery directory nil instance)
      (should (equal (prin1-to-string directory) before))
      (limen-hooks-domain-apply-delivery
       directory (limen-hooks-domain-tests--deliver version 'whole) instance)
      (should (= (limen-hooks-directory-base directory) version))
      (should-not (limen-hooks-directory-pending directory)))))

(ert-deftest limen-hooks-domain-advance-moves-rotates-and-retires-the-log-position ()
  (let* ((runtime (limen-hooks-domain-tests--runtime))
         (directory (limen-hooks-domain-tests--adopt runtime))
         (rotated (limen-hooks-log-rotating-create
                   :rotated-offset 300 :rotated-at 1700000000 :active-offset 0)))
    (cl-labels ((advance (position drained log-size rotated-size rotated-mtime now)
                  (setf (limen-hooks-directory-position directory) position)
                  (limen-hooks-domain-advance
                   directory (car (limen-hooks-domain-log-source position rotated-size))
                   drained log-size (and log-size 1700000000)
                   rotated-size rotated-mtime now 5))
                (position () (limen-hooks-directory-position directory)))
      (ert-info ("drained bytes move an active position")
        (should-not (advance (limen-hooks-log-active-create :offset 100)
                             50 400 nil nil 1700001000))
        (should (equal (position) (limen-hooks-log-active-create :offset 150))))
      (ert-info ("a drained log above 1 MiB rotates")
        (should-not (eq (advance (limen-hooks-log-active-create :offset 2097152)
                                 0 2097152 nil nil 1700001000)
                        'retire))
        (should (equal (position)
                       (limen-hooks-log-rotating-create
                        :rotated-offset 2097152 :rotated-at 1700001000
                        :active-offset 0))))
      (ert-info ("a drained .1 waits past its mtime and the hook timeout")
        (should-not (eq (advance rotated 0 0 300 1700000010 1700000012) 'retire))
        (should (equal (position) rotated)))
      (ert-info ("a drained .1 waits past its rotation time and the hook timeout")
        (let ((late (limen-hooks-log-rotating-create
                     :rotated-offset 300 :rotated-at 1700000010 :active-offset 0)))
          (should-not (eq (advance late 0 0 300 1700000000 1700000012) 'retire))
          (should (equal (position) late))))
      (ert-info ("an undrained .1 stays")
        (should-not (eq (advance (limen-hooks-log-rotating-create
                                  :rotated-offset 200 :rotated-at 1700000000
                                  :active-offset 0)
                                 0 0 300 1700000000 1700009999)
                        'retire)))
      (ert-info ("a drained .1 past the timeout retires")
        (should (eq (advance rotated 0 40 300 1700000010 1700000016) 'retire))
        (should (equal (position) (limen-hooks-log-active-create :offset 0))))
      (ert-info ("a rotating position whose .1 is absent reads the log at its offset")
        (advance rotated 0 300 nil nil 1700001000)
        (should (equal (position) (limen-hooks-log-active-create :offset 300)))))))

(ert-deftest limen-hooks-domain-value-functions-leave-their-inputs-unchanged ()
  (let* ((runtime (limen-hooks-domain-tests--runtime))
         (directory (limen-hooks-domain-tests--adopt runtime))
         (owner (limen-hooks-owner-create
                 :instance (limen-hooks-domain-tests--instance) :since 1700000100))
         (settings (limen-hooks-domain-tests--settings))
         (context (list (cons 'line 1)))
         (parent (make-temp-file "limen-hooks-root" t))
         (attributes (file-attributes parent 'integer))
         (inputs (list owner settings context attributes))
         (before (prin1-to-string inputs)))
    (unwind-protect
        (let* ((generation (limen-hooks-domain-render
                            runtime directory (limen-hooks-domain-tests--block "a.el:1:0")
                            'print context nil settings "SKILL" 1700000500))
               (delivery (limen-hooks-domain-tests--deliver
                          (limen-hooks-generation-version generation) 'whole))
               (delivered (prin1-to-string delivery)))
          (limen-hooks-domain-timing owner 1700000000)
          (limen-hooks-domain-root-problem parent attributes attributes (user-uid))
          (limen-hooks-domain-apply-delivery
           directory delivery (limen-hooks-runtime-instance runtime))
          (should (equal (prin1-to-string inputs) before))
          (should (equal (prin1-to-string delivery) delivered)))
      (delete-directory parent t))))

(provide 'limen-hooks-domain-tests)
;;; limen-hooks-domain-tests.el ends here
