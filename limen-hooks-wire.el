;;; limen-hooks-wire.el --- Hook transport wire codecs -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Sören Nikolaus

;; Author: Sören Nikolaus <soeren@code17.io>
;; Version: 0.1.0
;; Keywords: tools, processes
;; URL: https://github.com/srnnkls/limen
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:

;; One parse and one print per grammar of the runtime root's files, the
;; same grammars `bin/limen hook' reads and writes.  A parse turns text
;; into `limen-hooks-domain' values and signals `limen-hooks-wire-invalid'
;; on text its grammar excludes.

;;; Code:

(require 'limen-hooks-domain)

(define-error 'limen-hooks-wire-invalid "Malformed hook transport text"
              'limen-hooks-invalid)

(defun limen-hooks-wire--invalid (grammar text)
  "Signal `limen-hooks-wire-invalid' for TEXT read as GRAMMAR."
  (signal 'limen-hooks-wire-invalid (list grammar text)))

(defun limen-hooks-wire--match (grammar regexp text)
  "Return TEXT's REGEXP groups as strings, or signal it is not GRAMMAR."
  (unless (and (stringp text) (string-match regexp text))
    (limen-hooks-wire--invalid grammar text))
  (let (groups)
    (dotimes (group (/ (length (match-data)) 2))
      (push (match-string group text) groups))
    (cdr (nreverse groups))))

(defun limen-hooks-wire--build (grammar text constructor &rest arguments)
  "Return CONSTRUCTOR applied to ARGUMENTS, read from TEXT as GRAMMAR.
A value the constructor rejects signals `limen-hooks-wire-invalid'."
  (condition-case nil
      (apply constructor arguments)
    (limen-hooks-invalid (limen-hooks-wire--invalid grammar text))))

;;; Instance, cap and epoch

(defconst limen-hooks-wire--instance-regexp "\\([0-9]+\\)-\\([0-9]+\\)"
  "Match `PID-START', grouping both.")

(defun limen-hooks-wire-parse-instance (text)
  "Return the instance TEXT names as `PID-START'."
  (pcase-let ((`(,pid ,start)
               (limen-hooks-wire--match
                'instance (concat "\\`" limen-hooks-wire--instance-regexp "\\'") text)))
    (limen-hooks-wire--build 'instance text #'limen-hooks-instance-create
                             :pid (string-to-number pid) :start (string-to-number start))))

(defun limen-hooks-wire-print-instance (instance)
  "Return INSTANCE as `PID-START'."
  (format "%d-%d" (limen-hooks-instance-pid instance) (limen-hooks-instance-start instance)))

(defun limen-hooks-wire-parse-cap (text)
  "Return the positive log cap TEXT holds as `CAP\\n'."
  (let ((cap (string-to-number
              (car (limen-hooks-wire--match 'cap "\\`\\([0-9]+\\)\n?\\'" text)))))
    (if (> cap 0) cap (limen-hooks-wire--invalid 'cap text))))

(defun limen-hooks-wire-print-cap (cap)
  "Return CAP as the `draining' file holds it."
  (format "%d\n" cap))

(defun limen-hooks-wire-parse-epoch (text)
  "Return the epoch seconds TEXT holds as `EPOCH\\n'."
  (string-to-number (car (limen-hooks-wire--match 'epoch "\\`\\([0-9]+\\)\n?\\'" text))))

(defun limen-hooks-wire-print-epoch (epoch)
  "Return EPOCH as the `alive' file holds it."
  (format "%d\n" epoch))

;;; Bodies

(defun limen-hooks-wire-parse-text (text)
  "Return the string TEXT encodes as a JSON string body without its quotes."
  (condition-case nil
      (json-parse-string (concat "\"" text "\""))
    (json-error (limen-hooks-wire--invalid 'text text))))

(defun limen-hooks-wire-print-text (text)
  "Return TEXT encoded as a JSON string without its quotes."
  (let ((json (json-serialize (vector text))))
    (substring (if (multibyte-string-p json) json (decode-coding-string json 'utf-8))
               2 -2)))

;;; Cursor and delivery

(defun limen-hooks-wire--natural (grammar text field)
  "Return FIELD of TEXT, read as GRAMMAR, as a natural number."
  (if (string-match-p "\\`[0-9]+\\'" field)
      (string-to-number field)
    (limen-hooks-wire--invalid grammar text)))

(defun limen-hooks-wire--line (text)
  "Return TEXT without one trailing newline, or nil when it is no string."
  (and (stringp text)
       (if (string-suffix-p "\n" text) (substring text 0 -1) text)))

(defun limen-hooks-wire--fields (grammar text count)
  "Return the COUNT space-separated fields of TEXT read as GRAMMAR."
  (let ((fields (and (stringp text) (split-string (limen-hooks-wire--line text) " "))))
    (if (= (length fields) count)
        fields
      (limen-hooks-wire--invalid grammar text))))

(defun limen-hooks-wire--field-instance (grammar text field)
  "Return the instance FIELD of TEXT names, read as GRAMMAR."
  (condition-case nil
      (limen-hooks-wire-parse-instance field)
    (limen-hooks-invalid (limen-hooks-wire--invalid grammar text))))

(defun limen-hooks-wire-parse-cursor (text)
  "Return the cursor TEXT holds as `INSTANCE VERSION SHORTENED'."
  (pcase-let ((`(,instance ,version ,shortened)
               (limen-hooks-wire--fields 'cursor text 3)))
    (limen-hooks-cursor-create
     :instance (limen-hooks-wire--field-instance 'cursor text instance)
     :version (limen-hooks-wire--natural 'cursor text version)
     :shortened (limen-hooks-wire--natural 'cursor text shortened))))

(defun limen-hooks-wire-print-cursor (cursor)
  "Return CURSOR as `INSTANCE VERSION SHORTENED'."
  (format "%s %d %d"
          (limen-hooks-wire-print-instance (limen-hooks-cursor-instance cursor))
          (limen-hooks-cursor-version cursor) (limen-hooks-cursor-shortened cursor)))

(defun limen-hooks-wire-parse-delivery (text)
  "Return the delivery TEXT holds as `INSTANCE VERSION FORM SHORTENED'.
FORM `none' reads as nil whatever the other fields hold."
  (pcase-let ((`(,instance ,version ,form ,shortened)
               (limen-hooks-wire--fields 'delivery text 4)))
    (unless (equal form "none")
      (limen-hooks-wire--build
       'delivery text #'limen-hooks-delivery-create
       :instance (limen-hooks-wire--field-instance 'delivery text instance)
       :version (limen-hooks-wire--natural 'delivery text version)
       :form (intern form)
       :shortened (limen-hooks-wire--natural 'delivery text shortened)))))

(defun limen-hooks-wire-print-delivery (delivery)
  "Return DELIVERY as `INSTANCE VERSION FORM SHORTENED', nil as `- 0 none 0'."
  (if delivery
      (format "%s %d %s %d"
              (limen-hooks-wire-print-instance (limen-hooks-delivery-instance delivery))
              (limen-hooks-delivery-version delivery) (limen-hooks-delivery-form delivery)
              (limen-hooks-delivery-shortened delivery))
    "- 0 none 0"))

;;; Log position

(defun limen-hooks-wire-parse-log-position (text)
  "Return the log position TEXT holds as the `offset' file does."
  (let ((text (limen-hooks-wire--line text)))
    (cond
     ((and text (string-match "\\`events\\.log \\([0-9]+\\)\\'" text))
      (limen-hooks-log-active-create :offset (string-to-number (match-string 1 text))))
     ((and text (string-match "\\`events\\.log\\.1 \\([0-9]+\\) \\([0-9]+\\) events\\.log \\([0-9]+\\)\\'"
                              text))
      (limen-hooks-log-rotating-create
       :rotated-offset (string-to-number (match-string 1 text))
       :rotated-at (string-to-number (match-string 2 text))
       :active-offset (string-to-number (match-string 3 text))))
     (t (limen-hooks-wire--invalid 'log-position text)))))

(defun limen-hooks-wire-print-log-position (position)
  "Return POSITION as the `offset' file holds it."
  (pcase position
    ((cl-struct limen-hooks-log-active offset) (format "events.log %d" offset))
    ((cl-struct limen-hooks-log-rotating rotated-offset rotated-at active-offset)
     (format "events.log.1 %d %d events.log %d" rotated-offset rotated-at active-offset))))

;;; Log line

(defconst limen-hooks-wire--spill-regexp "\\`payloads/[^/.][^/]*\\'"
  "Match the `payload_file' a spilled line names, relative to its directory.")

(defun limen-hooks-wire--event-kind (text payload)
  "Return the hook event name of the Base64 PAYLOAD of log line TEXT, or nil."
  (unless (equal payload "")
    (let ((decoded (condition-case nil
                       (json-parse-string
                        (decode-coding-string (base64-decode-string payload) 'utf-8)
                        :object-type 'alist)
                     (error (limen-hooks-wire--invalid 'event text)))))
      (unless (consp decoded)
        (limen-hooks-wire--invalid 'event text))
      (let ((kind (alist-get 'hook_event_name decoded)))
        (and (stringp kind) kind)))))

(defun limen-hooks-wire-parse-event (text key ownership read-spill)
  "Return the event the log line TEXT holds for the directory of KEY.
OWNERSHIP times it against the moment this Emacs became owner.  A
spilled line's `payload_file' is passed to READ-SPILL, which returns
that payload as Base64; the event's request carries it as
`payload_base64' in the field's place."
  (let ((request (condition-case nil
                     (json-parse-string (decode-coding-string (limen-hooks-wire--line text) 'utf-8)
                                        :object-type 'alist)
                   (json-error (limen-hooks-wire--invalid 'event text)))))
    (unless (consp request)
      (limen-hooks-wire--invalid 'event text))
    (when-let* ((file (alist-get 'payload_file request)))
      (unless (and (stringp file) (string-match-p limen-hooks-wire--spill-regexp file))
        (limen-hooks-wire--invalid 'event text))
      (setq request (cons (cons 'payload_base64 (funcall read-spill file))
                          (assq-delete-all 'payload_file (copy-alist request)))))
    (let ((ts (alist-get 'ts request))
          (payload (alist-get 'payload_base64 request)))
      (unless (and (integerp ts) (stringp payload))
        (limen-hooks-wire--invalid 'event text))
      (limen-hooks-wire--build
       'event text #'limen-hooks-event-create
       :kind (limen-hooks-wire--event-kind text payload)
       :provider (alist-get 'provider request)
       :key key :ts ts
       :delivery (limen-hooks-wire-parse-delivery (alist-get 'answered request))
       :timing (limen-hooks-domain-timing ownership ts)
       :request request))))

;;; Names

(defun limen-hooks-wire--b64url (text)
  "Return TEXT as Base64 with `/+=' mapped to `_-.'."
  (subst-char-in-string
   ?= ?. (base64url-encode-string (encode-coding-string text 'utf-8))))

(defun limen-hooks-wire-print-key (key)
  "Return the directory name KEY prints as."
  (pcase key
    ((cl-struct limen-hooks-session-key id) (concat "s-" (limen-hooks-wire--b64url id)))
    ((cl-struct limen-hooks-pane-key server pane)
     (concat "h-" (limen-hooks-wire--b64url server) "-" (limen-hooks-wire--b64url pane)))))

(defconst limen-hooks-wire-generation-regexp
  "\\`answers\\.\\([0-9]+-[0-9]+\\)\\.\\([0-9]+\\)\\'"
  "Match a generation directory name, grouping its instance and seq.")

(defun limen-hooks-wire-parse-generation (text)
  "Return (INSTANCE . SEQ) of the generation directory TEXT names."
  (pcase-let ((`(,instance ,seq)
               (limen-hooks-wire--match 'generation limen-hooks-wire-generation-regexp text)))
    (cons (limen-hooks-wire--field-instance 'generation text instance)
          (string-to-number seq))))

(defun limen-hooks-wire-print-generation (instance seq)
  "Return the name of INSTANCE's generation directory SEQ."
  (format "answers.%s.%d" (limen-hooks-wire-print-instance instance) seq))

(defun limen-hooks-wire-parse-claim (text)
  "Return the claim TEXT names as `NAME.PID.EPOCH'."
  (pcase-let ((`(,notice ,pid ,epoch)
               (limen-hooks-wire--match
                'claim "\\`\\(.+\\)\\.\\([0-9]+\\)\\.\\([0-9]+\\)\\'" text)))
    (limen-hooks-wire--build 'claim text #'limen-hooks-claim-create
                             :notice notice :pid (string-to-number pid)
                             :epoch (string-to-number epoch))))

(defun limen-hooks-wire-print-claim (claim)
  "Return CLAIM as `NAME.PID.EPOCH'."
  (format "%s.%d.%d" (limen-hooks-claim-notice claim) (limen-hooks-claim-pid claim)
          (limen-hooks-claim-epoch claim)))

(defun limen-hooks-wire-parse-retired (text)
  "Return (NAME . EPOCH) of the retired directory TEXT names as `NAME.EPOCH'."
  (pcase-let ((`(,name ,epoch)
               (limen-hooks-wire--match 'retired "\\`\\(.+\\)\\.\\([0-9]+\\)\\'" text)))
    (cons name (string-to-number epoch))))

(defun limen-hooks-wire-print-retired (name epoch)
  "Return the name directory NAME takes when retired at EPOCH."
  (format "%s.%d" name epoch))

;;; Meta

(defun limen-hooks-wire-print-meta (generation)
  "Return GENERATION's `meta' file as shell-readable `k=v' lines."
  (let ((instance (limen-hooks-generation-instance generation))
        (settings (limen-hooks-generation-settings generation)))
    (mapconcat
     (pcase-lambda (`(,key . ,value)) (format "%s=%s\n" key value))
     (append
      `((pid . ,(limen-hooks-instance-pid instance))
        (start . ,(limen-hooks-instance-started instance))
        (instance . ,(limen-hooks-wire-print-instance instance))
        (version . ,(limen-hooks-generation-version generation))
        (base . ,(limen-hooks-generation-base generation))
        (pending . ,(or (limen-hooks-generation-pending-version generation) ""))
        (published_at . ,(limen-hooks-generation-published-at generation))
        (context . ,(if (limen-hooks-generation-withheld generation) "no" "yes"))
        (repeat . ,(limen-hooks-settings-repeat settings))
        (spill . ,(limen-hooks-settings-spill settings)))
      (mapcar (pcase-lambda (`(,provider . ,events))
                (cons (format "turn_%s" provider) (mapconcat #'identity events " ")))
              (limen-hooks-settings-turns settings)))
     "")))

(provide 'limen-hooks-wire)
;;; limen-hooks-wire.el ends here
