;;; limen-hooks-wire-tests.el --- Hook transport wire tests -*- lexical-binding: t; -*-

(require 'cl-lib)
(require 'ert)
(require 'limen-hooks-domain)
(require 'limen-hooks-wire)
(require 'limen-test-helper)

(defun limen-hooks-wire-tests--instance (&optional pid start)
  (limen-hooks-instance-create :pid (or pid 4242) :start (or start 1700000000)
                               :started "Tue Nov 14 22:13:20 2023"))

(defun limen-hooks-wire-tests--names (instance pid start)
  "Check that INSTANCE is the instance PID and START name."
  (should (equal (limen-hooks-instance-pid instance) pid))
  (should (equal (limen-hooks-instance-start instance) start)))

(ert-deftest limen-hooks-wire-round-trips-every-shared-vector ()
  (pcase-dolist (`(,id . ,wire) '(("limen-1" . "s-bGltZW4tMQ..")
                                  ("limen-1?>???" . "s-bGltZW4tMT8-Pz8_")))
    (ert-info (wire)
      (should (equal (limen-hooks-wire-print-key
                      (limen-hooks-session-key-create :id id))
                     wire))))
  (let ((pane (limen-hooks-pane-key-create :server "/run/h.sock" :pane "%7")))
    (should (equal (limen-hooks-wire-print-key pane) "h-L3J1bi9oLnNvY2s.-JTc.")))
  (let ((cursor (limen-hooks-wire-parse-cursor "4242-1700000000 4 0")))
    (limen-hooks-wire-tests--names (limen-hooks-cursor-instance cursor) 4242 1700000000)
    (should (equal (limen-hooks-cursor-version cursor) 4))
    (should (equal (limen-hooks-cursor-shortened cursor) 0)))
  (should (equal (limen-hooks-wire-print-cursor
                  (limen-hooks-cursor-create :instance (limen-hooks-wire-tests--instance)
                                             :version 4 :shortened 0))
                 "4242-1700000000 4 0"))
  (should (equal (limen-hooks-wire-print-delivery nil) "- 0 none 0"))
  (should-not (limen-hooks-wire-parse-delivery "4242-1700000000 4 none 0"))
  (should-not (limen-hooks-wire-parse-delivery "- 0 none 0"))
  (let ((claim (limen-hooks-claim-create :notice "1700000000.0000000001" :pid 77
                                         :epoch 1700000300)))
    (should (equal (limen-hooks-wire-parse-claim "1700000000.0000000001.77.1700000300")
                   claim))
    (should (equal (limen-hooks-wire-print-claim claim)
                   "1700000000.0000000001.77.1700000300"))))

(ert-deftest limen-hooks-wire-parses-and-prints-each-grammar ()
  (let ((instance (limen-hooks-wire-tests--instance)))
    (limen-hooks-wire-tests--names (limen-hooks-wire-parse-instance "4242-1700000000")
                                   4242 1700000000)
    (should (equal (limen-hooks-wire-print-instance instance) "4242-1700000000"))
    (should (equal (limen-hooks-wire-parse-cap "16777216\n") 16777216))
    (should (equal (limen-hooks-wire-print-cap 16777216) "16777216\n"))
    (should (equal (limen-hooks-wire-parse-epoch "1700000000\n") 1700000000))
    (should (equal (limen-hooks-wire-print-epoch 1700000000) "1700000000\n"))
    (should (equal (limen-hooks-wire-print-text "line \"one\"\nline two")
                   "line \\\"one\\\"\\nline two"))
    (should (equal (limen-hooks-wire-parse-text "line \\\"one\\\"\\nline two")
                   "line \"one\"\nline two"))
    (let ((delivery (limen-hooks-wire-parse-delivery "4242-1700000000 5 diff 1")))
      (limen-hooks-wire-tests--names (limen-hooks-delivery-instance delivery)
                                     4242 1700000000)
      (should (equal (limen-hooks-delivery-version delivery) 5))
      (should (eq (limen-hooks-delivery-form delivery) 'diff))
      (should (equal (limen-hooks-delivery-shortened delivery) 1)))
    (should-not (limen-hooks-wire-parse-delivery "anything at none all"))
    (should (equal (limen-hooks-wire-print-delivery
                    (limen-hooks-delivery-create :instance instance :version 5
                                                 :form 'whole :shortened 0))
                   "4242-1700000000 5 whole 0"))
    (pcase-dolist (`(,wire . ,position)
                   `(("events.log 120" . ,(limen-hooks-log-active-create :offset 120))
                     ("events.log.1 300 1700000000 events.log 40"
                      . ,(limen-hooks-log-rotating-create
                          :rotated-offset 300 :rotated-at 1700000000 :active-offset 40))))
      (ert-info (wire)
        (should (equal (limen-hooks-wire-parse-log-position wire) position))
        (should (equal (limen-hooks-wire-print-log-position position) wire))))))

(ert-deftest limen-hooks-wire-rejects-malformed-input-of-each-grammar ()
  (pcase-dolist (`(,parse . ,inputs)
                 '((limen-hooks-wire-parse-instance "4242" "4242-" "x-1700000000" "")
                   (limen-hooks-wire-parse-cap "x\n" "0\n" "")
                   (limen-hooks-wire-parse-epoch "soon\n" "")
                   (limen-hooks-wire-parse-text "a\"b" "a\\")
                   (limen-hooks-wire-parse-cursor "4242-1700000000 4" "4242-1700000000 four 0"
                                                  "4242 4 0")
                   (limen-hooks-wire-parse-delivery "4242-1700000000 4 bogus 0"
                                                    "4242-1700000000 4 diff"
                                                    "4242-1700000000 x whole 0")
                   (limen-hooks-wire-parse-log-position "events.log" "events.log -1"
                                                        "other.log 4"
                                                        "events.log.1 300 1700000000 events.log")
                   (limen-hooks-wire-parse-claim "1700000000.0000000001.x.1700000300"
                                                 "1700000000.0000000001.77.later")
                   (limen-hooks-wire-parse-generation "answers.4242.1"
                                                      "answers.4242-1700000000")
                   (limen-hooks-wire-parse-retired "s-bGltZW4tMQ.." "s-bGltZW4tMQ..later")))
    (dolist (input inputs)
      (ert-info ((format "%S %S" parse input))
        (should-error (funcall parse input) :type 'limen-hooks-wire-invalid)
        (should (eq (condition-case nil
                        (progn (funcall parse input) 'parsed)
                      (limen-hooks-invalid 'caught))
                    'caught))))))

(provide 'limen-hooks-wire-tests)
;;; limen-hooks-wire-tests.el ends here
