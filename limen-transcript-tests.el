;;; limen-transcript-tests.el --- Transcript tail tests -*- lexical-binding: t; -*-

(require 'ert)
(require 'limen-transcript)
(require 'limen-fixtures-tests)

(defun limen-transcript-tests--file (text)
  "Write TEXT to a temporary transcript and return its name."
  (let ((file (make-temp-file "limen-transcript" nil ".jsonl")))
    (with-temp-file file (insert text))
    file))

(ert-deftest limen-transcript-reads-the-whole-of-a-short-transcript ()
  (let ((file (limen-transcript-tests--file "{\"a\":1}\n{\"a\":2}\n")))
    (unwind-protect
        (should (equal (limen-transcript-lines file) '("{\"a\":1}" "{\"a\":2}")))
      (delete-file file))))

(ert-deftest limen-transcript-cuts-a-bounded-tail-back-to-a-whole-line ()
  (let ((file (limen-transcript-tests--file
               (concat "first line that the tail cannot reach\n"
                       "{\"second\":true}\n{\"third\":true}\n"))))
    (unwind-protect
        (should (equal (limen-transcript-lines file 24)
                       '("{\"third\":true}")))
      (delete-file file))))

(ert-deftest limen-transcript-keeps-the-characters-a-tail-cuts-across ()
  (let ((file (limen-transcript-tests--file "{\"a\":\"ä\"}\n{\"b\":\"öü\"}\n")))
    (unwind-protect
        (should (equal (limen-transcript-lines file 14) '("{\"b\":\"öü\"}")))
      (delete-file file))))

(ert-deftest limen-transcript-answers-nothing-for-what-it-cannot-read ()
  (should-not (limen-transcript-tail "/nonexistent/transcript.jsonl"))
  (should-not (limen-transcript-tail nil))
  (should-not (limen-transcript-lines nil))
  (let ((file (limen-transcript-tests--file "")))
    (unwind-protect
        (should-not (limen-transcript-tail file))
      (delete-file file))))

(ert-deftest limen-transcript-counts-what-the-model-was-sent-and-answered ()
  (should (equal (limen-transcript--sum
                  '((input_tokens . 2) (cache_creation_input_tokens . 1000)
                    (cache_read_input_tokens . 534000) (output_tokens . 98))
                  '(input_tokens cache_creation_input_tokens
                                 cache_read_input_tokens output_tokens))
                 535100))
  (should (equal (limen-transcript--sum '((input_tokens . 12)) '(input_tokens)) 12))
  (should (equal (limen-transcript--sum '((input_tokens . :null)) '(input_tokens)) 0)))

(ert-deftest limen-transcript-names-the-model-of-the-last-answer ()
  (let ((file (make-temp-file "limen-transcript" nil ".jsonl")))
    (unwind-protect
        (progn
          (with-temp-file file
            (insert (json-serialize
                     '((type . "assistant")
                       (message . ((model . "claude-opus-5")
                                   (usage . ((input_tokens . 10)))))))
                    "\n"))
          (should (equal (alist-get 'model (limen-transcript-answer file 'claude))
                         "claude-opus-5"))
          (should-not (limen-transcript-answer file 'codex))
          (should-not (limen-transcript-answer file 'cursor)))
      (delete-file file))))

(ert-deftest limen-transcript-reads-the-effort-each-harness-last-set ()
  "A quoted command in tool output is no setting; the last real one stands."
  (let ((claude (limen-transcript-tests--file
                 (concat "{\"type\":\"user\",\"message\":{\"content\":\"<local-command-stdout>Set effort level to high (saved as your default for new sessions)</local-command-stdout>\"}}\n"
                         "{\"type\":\"user\",\"message\":{\"content\":[{\"type\":\"tool_result\",\"content\":\"<local-command-stdout>Set effort level to low\"}]}}\n")))
        (codex (limen-transcript-tests--file
                (concat "{\"type\":\"turn_context\",\"payload\":{\"effort\":\"medium\"}}\n"
                        "{\"type\":\"turn_context\",\"payload\":{\"effort\":\"xhigh\"}}\n")))
        (pi (limen-transcript-tests--file
             "{\"type\":\"thinking_level_change\",\"thinkingLevel\":\"off\"}\n")))
    (unwind-protect
        (progn
          (should (equal (limen-transcript-effort claude 'claude) "high"))
          (should (equal (limen-transcript-effort codex 'codex) "xhigh"))
          (should (equal (limen-transcript-effort pi 'pi) "off")))
      (mapc #'delete-file (list claude codex pi)))))

(ert-deftest limen-transcript-reads-the-effort-claude-answered-at ()
  "An effort chosen at launch shows on the answers; a later `/effort' wins."
  (let ((file (limen-transcript-tests--file
               (concat "{\"type\":\"assistant\",\"effort\":\"xhigh\",\"message\":{}}\n"
                       "{\"type\":\"assistant\",\"isSidechain\":true,\"effort\":\"low\",\"message\":{}}\n"
                       "{\"type\":\"api-request\",\"params\":{\"output_config\":{\"effort\":\"max\"}}}\n")))
        (append (lambda (file text)
                  (with-temp-buffer
                    (insert text)
                    (write-region (point-min) (point-max) file t 'silent)))))
    (unwind-protect
        (progn
          (should (equal (limen-transcript-effort file 'claude) "xhigh"))
          (funcall append file "{\"type\":\"user\",\"message\":{\"content\":\"<local-command-stdout>Set effort level to medium</local-command-stdout>\"}}\n")
          (should (equal (limen-transcript-effort file 'claude) "medium")))
      (delete-file file))))

(ert-deftest limen-transcript-follows-an-effort-set-after-it-was-read ()
  (let ((file (limen-transcript-tests--file
               "{\"type\":\"thinking_level_change\",\"thinkingLevel\":\"low\"}\n"))
        (append (lambda (file text)
                  (with-temp-buffer
                    (insert text)
                    (write-region (point-min) (point-max) file t 'silent)))))
    (unwind-protect
        (progn
          (should (equal (limen-transcript-effort file 'pi) "low"))
          (funcall append file "{\"type\":\"message\"}\n")
          (should (equal (limen-transcript-effort file 'pi) "low"))
          (funcall append file "{\"type\":\"thinking_level_change\",\"thinkingLevel\":\"high\"}\n")
          (should (equal (limen-transcript-effort file 'pi) "high")))
      (delete-file file))))

(ert-deftest limen-transcript-dates-a-file-by-its-last-timestamped-record ()
  (let ((file (make-temp-file "limen-transcript" nil ".jsonl")))
    (unwind-protect
        (progn
          (write-region (concat "{\"timestamp\":\"2026-10-14T07:05:37.241Z\"}\n"
                                "{\"type\":\"cost-state\"}\n")
                        nil file nil 'silent)
          (should (time-equal-p (limen-transcript-last-time file)
                                (parse-iso8601-time-string "2026-10-14T07:05:37.241Z")))
          (write-region "{\"timestamp\":1793000000000}\n" nil file t 'silent)
          (should (time-equal-p (limen-transcript-last-time file)
                                (seconds-to-time 1793000000.0)))
          (write-region "{\"type\":\"reasoning\"}\n" nil file nil 'silent)
          (should-not (limen-transcript-last-time file)))
      (delete-file file))))

(ert-deftest limen-transcript-passes-over-claude-s-own-notices ()
  "An answer from the `<synthetic>' model is Claude's, not the model's."
  (let ((file (limen-transcript-tests--file
               (concat "{\"type\":\"assistant\",\"message\":{\"model\":\"claude-opus-5-5\",\"usage\":{\"input_tokens\":1}}}\n"
                       "{\"type\":\"assistant\",\"message\":{\"model\":\"<synthetic>\",\"usage\":{\"input_tokens\":0}}}\n"))))
    (unwind-protect
        (should (equal (alist-get 'model (limen-transcript-answer file 'claude))
                       "claude-opus-5-5"))
      (delete-file file))))

;;; The prompts

(ert-deftest limen-transcript-prompt-reads-only-user-prompt-records ()
  "Tool output, notes, summaries, subagents and answers hold no prompt."
  (pcase-dolist (`(,provider . ,harness) '((claude . claude) (codex . codex)
                                           (pi . pi) (omp . pi) (nil . claude)
                                           (nil . codex) (nil . pi)))
    (dolist (line (split-string (limen-fixtures-transcript
                                 harness "[a1] Why \"alpha\"?" "[b2] Shown")
                                "\n" t))
      (ert-info ((format "%s: %s" provider line))
        (let ((prompt (limen-transcript-prompt line provider)))
          (if (string-search "[a1]" line)
              (should (string-search "[a1] Why \"alpha\"?" prompt))
            (should-not prompt)))))))

(ert-deftest limen-transcript-prompt-reads-no-other-harness-s-records ()
  (let ((claude (car (split-string (limen-fixtures-transcript
                                    'claude "[a1] Why?" "x")
                                   "\n" t))))
    (should (equal (limen-transcript-prompt claude 'claude)
                   "[thread r1] @code.el:1-2\n[a1] Why?"))
    (should-not (limen-transcript-prompt claude 'codex))
    (should-not (limen-transcript-prompt claude 'pi))
    (should-not (limen-transcript-prompt claude 'cursor))
    (should-not (limen-transcript-prompt "not json" 'claude))))

(provide 'limen-transcript-tests)
;;; limen-transcript-tests.el ends here
