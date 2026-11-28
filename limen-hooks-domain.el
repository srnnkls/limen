;;; limen-hooks-domain.el --- Hook transport domain values -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Sören Nikolaus

;; Author: Sören Nikolaus <soeren@code17.io>
;; Version: 0.1.0
;; Keywords: tools, processes
;; URL: https://github.com/srnnkls/limen
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:

;; The values the hook transport works on: records built through
;; validating constructors, the variants they form, the session directory
;; and runtime aggregates with the functions that update them, and the
;; pure functions answer selection and draining decide by.  Nothing here
;; reads a file, a clock or the editor; `limen-hooks-wire' turns the
;; runtime root's text into these values and back.

;;; Code:

(require 'cl-lib)

(define-error 'limen-hooks-invalid "Invalid hook transport value")

(defconst limen-hooks--unchanged-line
  "Emacs context: unchanged; `limen context` reads the snapshot, `limen context --section focus` reaches Emacs."
  "Line a prompt carries while its context stands as the last one sent.")

(defconst limen-hooks-domain--rotate-bytes 1048576
  "Size above which a drained `events.log' rotates to `events.log.1'.")

(defconst limen-hooks-domain--withheld '(nil mode-off not-answered detached)
  "Why a generation carries no context; nil when it does.")

;;; Scalars

(defun limen-hooks--positive-p (value)
  "Return non-nil when VALUE is a positive integer."
  (and (integerp value) (> value 0)))

(defun limen-hooks--text-p (value)
  "Return non-nil when VALUE is a non-empty string."
  (and (stringp value) (> (length value) 0)))

(defun limen-hooks--ensure (slot value valid)
  "Return VALUE, the value of SLOT, when VALID holds for it.
Otherwise signal `limen-hooks-invalid' naming SLOT and VALUE."
  (if (funcall valid value)
      value
    (signal 'limen-hooks-invalid (list slot value))))

(defun limen-hooks--one-of (values)
  "Return a predicate holding for a member of VALUES."
  (lambda (value) (memq value values)))

(defun limen-hooks--or-nil (valid)
  "Return a predicate holding for nil and wherever VALID holds."
  (lambda (value) (or (null value) (funcall valid value))))

;;; Records

(cl-defstruct (limen-hooks-instance
               (:constructor limen-hooks--make-instance)
               (:copier nil))
  "One Emacs process: PID started at START epoch seconds.
STARTED is the start as `LC_ALL=C ps -o lstart=' prints it, nil on an
instance read from the wire."
  pid start started)

(cl-defun limen-hooks-instance-create (&key pid start started)
  "Return the instance PID started at START, STARTED as `ps' prints it."
  (limen-hooks--make-instance
   :pid (limen-hooks--ensure 'pid pid #'limen-hooks--positive-p)
   :start (limen-hooks--ensure 'start start #'integerp)
   :started (limen-hooks--ensure 'started started
                                 (limen-hooks--or-nil #'limen-hooks--text-p))))

(defun limen-hooks-domain-same-instance-p (instance other)
  "Return non-nil when INSTANCE and OTHER name one process by pid and start."
  (and (limen-hooks-instance-p instance) (limen-hooks-instance-p other)
       (= (limen-hooks-instance-pid instance) (limen-hooks-instance-pid other))
       (= (limen-hooks-instance-start instance) (limen-hooks-instance-start other))))

(cl-defstruct (limen-hooks-session-key
               (:constructor limen-hooks--make-session-key)
               (:copier nil))
  "The key of a directory named by the Limen session ID."
  id)

(cl-defun limen-hooks-session-key-create (&key id)
  "Return the key of the directory of the Limen session ID."
  (limen-hooks--make-session-key
   :id (limen-hooks--ensure 'id id #'limen-hooks--text-p)))

(cl-defstruct (limen-hooks-pane-key
               (:constructor limen-hooks--make-pane-key)
               (:copier nil))
  "The key of a directory named by Herdr's SERVER key and PANE id."
  server pane)

(cl-defun limen-hooks-pane-key-create (&key server pane)
  "Return the key of the directory of PANE on the Herdr SERVER."
  (limen-hooks--make-pane-key
   :server (limen-hooks--ensure 'server server #'limen-hooks--text-p)
   :pane (limen-hooks--ensure 'pane pane #'limen-hooks--text-p)))

(cl-defstruct (limen-hooks-delivery
               (:constructor limen-hooks--make-delivery)
               (:copier nil))
  "What a hook printed: the FORM of INSTANCE's VERSION.
SHORTENED counts the shortened prompts its cursor held."
  instance version form shortened)

(cl-defun limen-hooks-delivery-create (&key instance version form shortened)
  "Return the delivery of INSTANCE's VERSION in FORM after SHORTENED prompts."
  (limen-hooks--make-delivery
   :instance (limen-hooks--ensure 'instance instance #'limen-hooks-instance-p)
   :version (limen-hooks--ensure 'version version #'natnump)
   :form (limen-hooks--ensure 'form form (limen-hooks--one-of '(whole diff unchanged)))
   :shortened (limen-hooks--ensure 'shortened shortened #'natnump)))

(cl-defstruct (limen-hooks-cursor
               (:constructor limen-hooks--make-cursor)
               (:copier nil))
  "The hook's last delivery: INSTANCE's VERSION after SHORTENED prompts."
  instance version shortened)

(cl-defun limen-hooks-cursor-create (&key instance version shortened)
  "Return the cursor at INSTANCE's VERSION after SHORTENED prompts."
  (limen-hooks--make-cursor
   :instance (limen-hooks--ensure 'instance instance #'limen-hooks-instance-p)
   :version (limen-hooks--ensure 'version version #'natnump)
   :shortened (limen-hooks--ensure 'shortened shortened #'natnump)))

(cl-defstruct (limen-hooks-pending
               (:constructor limen-hooks--make-pending)
               (:copier nil))
  "A CONTEXT waiting for the next prompt, held since VERSION."
  context version)

(cl-defun limen-hooks-pending-create (&key context version)
  "Return CONTEXT held since VERSION."
  (limen-hooks--make-pending
   :context (limen-hooks--ensure 'context context #'consp)
   :version (limen-hooks--ensure 'version version #'natnump)))

(cl-defstruct (limen-hooks-settings
               (:constructor limen-hooks--make-settings)
               (:copier nil))
  "The hook's settings: REPEAT, SPILL bytes and the TURNS events per provider."
  repeat spill turns)

(cl-defun limen-hooks-settings-create (&key repeat spill turns)
  "Return the settings REPEAT, SPILL and TURNS."
  (limen-hooks--make-settings
   :repeat (limen-hooks--ensure 'repeat repeat #'natnump)
   :spill (limen-hooks--ensure 'spill spill #'limen-hooks--positive-p)
   :turns (limen-hooks--ensure 'turns turns #'listp)))

(cl-defstruct (limen-hooks-event
               (:constructor limen-hooks--make-event)
               (:copier nil))
  "One drained hook line.
KIND is its hook event name, PROVIDER its harness, KEY its directory's
key, TS its epoch seconds, DELIVERY what the hook printed, TIMING `live'
or `replay' and REQUEST the request alist the line carries."
  kind provider key ts delivery timing request)

(cl-defun limen-hooks-event-create (&key kind provider key ts delivery timing request)
  "Return the event KIND of PROVIDER for KEY at TS.
DELIVERY, TIMING and REQUEST are as the slots of `limen-hooks-event' hold them."
  (limen-hooks--make-event
   :kind (limen-hooks--ensure 'kind kind (limen-hooks--or-nil #'stringp))
   :provider (limen-hooks--ensure 'provider provider #'limen-hooks--text-p)
   :key (limen-hooks--ensure 'key key
                             (lambda (key)
                               (or (null key) (limen-hooks-session-key-p key)
                                   (limen-hooks-pane-key-p key))))
   :ts (limen-hooks--ensure 'ts ts #'integerp)
   :delivery (limen-hooks--ensure 'delivery delivery
                                  (limen-hooks--or-nil #'limen-hooks-delivery-p))
   :timing (limen-hooks--ensure 'timing timing (limen-hooks--one-of '(live replay)))
   :request (limen-hooks--ensure 'request request #'listp)))

(cl-defstruct (limen-hooks-generation
               (:constructor limen-hooks--make-generation)
               (:copier nil))
  "One published answer generation, everything its `meta' and bodies print.
INSTANCE published it as its SEQ; VERSION, BASE and PENDING-VERSION
select the answer, PUBLISHED-AT is in epoch seconds and WITHHELD says why
it carries no context.  BLOCK, DIFF, UNCHANGED and SKILL are the bodies."
  instance seq version base pending-version published-at withheld settings
  block diff unchanged skill)

(cl-defun limen-hooks-generation-create
    (&key instance seq version base pending-version published-at withheld settings
          block diff unchanged skill)
  "Return the generation SEQ of INSTANCE.
VERSION, BASE, PENDING-VERSION, PUBLISHED-AT, WITHHELD, SETTINGS, BLOCK,
DIFF, UNCHANGED and SKILL are as the slots of `limen-hooks-generation'
hold them."
  (limen-hooks--make-generation
   :instance (limen-hooks--ensure 'instance instance #'limen-hooks-instance-p)
   :seq (limen-hooks--ensure 'seq seq #'natnump)
   :version (limen-hooks--ensure 'version version #'natnump)
   :base (limen-hooks--ensure 'base base #'natnump)
   :pending-version (limen-hooks--ensure 'pending-version pending-version
                                         (limen-hooks--or-nil #'natnump))
   :published-at (limen-hooks--ensure 'published-at published-at #'integerp)
   :withheld (limen-hooks--ensure 'withheld withheld
                                  (limen-hooks--one-of limen-hooks-domain--withheld))
   :settings (limen-hooks--ensure 'settings settings #'limen-hooks-settings-p)
   :block (limen-hooks--ensure 'block block #'stringp)
   :diff (limen-hooks--ensure 'diff diff (limen-hooks--or-nil #'stringp))
   :unchanged (limen-hooks--ensure 'unchanged unchanged #'stringp)
   :skill (limen-hooks--ensure 'skill skill #'stringp)))

(cl-defstruct (limen-hooks-claim
               (:constructor limen-hooks--make-claim)
               (:copier nil))
  "The NOTICE a hook of PID claimed at EPOCH."
  notice pid epoch)

(cl-defun limen-hooks-claim-create (&key notice pid epoch)
  "Return the claim of NOTICE by the hook PID at EPOCH."
  (limen-hooks--make-claim
   :notice (limen-hooks--ensure 'notice notice #'limen-hooks--text-p)
   :pid (limen-hooks--ensure 'pid pid #'limen-hooks--positive-p)
   :epoch (limen-hooks--ensure 'epoch epoch #'integerp)))

;;; Ownership

(cl-defstruct (limen-hooks-owner
               (:constructor limen-hooks--make-owner)
               (:copier nil))
  "INSTANCE owns the root since SINCE epoch seconds."
  instance since)

(cl-defun limen-hooks-owner-create (&key instance since)
  "Return the ownership of INSTANCE since SINCE."
  (limen-hooks--make-owner
   :instance (limen-hooks--ensure 'instance instance #'limen-hooks-instance-p)
   :since (limen-hooks--ensure 'since since #'integerp)))

(cl-defstruct (limen-hooks-yielding
               (:constructor limen-hooks--make-yielding)
               (:copier nil))
  "Another live OWNER instance owns the root."
  owner)

(cl-defun limen-hooks-yielding-create (&key owner)
  "Return the ownership yielding to the live OWNER instance."
  (limen-hooks--make-yielding
   :owner (limen-hooks--ensure 'owner owner #'limen-hooks-instance-p)))

(cl-defstruct (limen-hooks-unowned
               (:constructor limen-hooks--make-unowned)
               (:copier nil))
  "Nobody this Emacs knows of owns the root, for REASON."
  reason)

(cl-defun limen-hooks-unowned-create (&key reason)
  "Return the ownership of a root unowned for REASON."
  (limen-hooks--make-unowned
   :reason (limen-hooks--ensure 'reason reason
                                (limen-hooks--one-of
                                 '(unclaimed relative foreign-owner group-or-other-bits
                                             missing-parent)))))

;;; Log positions

(cl-defstruct (limen-hooks-log-active
               (:constructor limen-hooks--make-log-active)
               (:copier nil))
  "The drain reads `events.log' from OFFSET."
  offset)

(cl-defun limen-hooks-log-active-create (&key offset)
  "Return the position OFFSET bytes into `events.log'."
  (limen-hooks--make-log-active
   :offset (limen-hooks--ensure 'offset offset #'natnump)))

(cl-defstruct (limen-hooks-log-rotating
               (:constructor limen-hooks--make-log-rotating)
               (:copier nil))
  "The drain reads `events.log.1' from ROTATED-OFFSET, then `events.log'.
ROTATED-AT is the rotation's epoch seconds and ACTIVE-OFFSET the offset
into the new `events.log'."
  rotated-offset rotated-at active-offset)

(cl-defun limen-hooks-log-rotating-create (&key rotated-offset rotated-at active-offset)
  "Return the position ROTATED-OFFSET into `.1' rotated at ROTATED-AT.
ACTIVE-OFFSET is the offset into the new `events.log'."
  (limen-hooks--make-log-rotating
   :rotated-offset (limen-hooks--ensure 'rotated-offset rotated-offset #'natnump)
   :rotated-at (limen-hooks--ensure 'rotated-at rotated-at #'integerp)
   :active-offset (limen-hooks--ensure 'active-offset active-offset #'natnump)))

;;; Aggregates

(cl-defstruct (limen-hooks-directory
               (:constructor limen-hooks--make-directory)
               (:copier nil))
  "One session directory NAME at PATH, keyed by KEY or discovered without one.
POSITION is where its drain stands.  VERSION is the version of the latest
rendered block and BASE the version the agent's prompts last carried;
BLOCKS maps BASE and every version above it to its block.  PENDING is the
context waiting for the next prompt and FINGERPRINT what the latest
generation was rendered from."
  name key path (position (limen-hooks--make-log-active :offset 0))
  (version 0) (base 0) blocks pending fingerprint)

(cl-defstruct (limen-hooks-runtime
               (:constructor limen-hooks--make-runtime)
               (:copier nil))
  "The runtime ROOT as this Emacs INSTANCE holds it.
OWNERSHIP is its standing at ROOT, CAP the log cap, SEQ the last
generation published and DIRECTORIES maps a directory's name to it.
HEARD holds the name of every directory a line has drained from, and
BINDINGS maps the name of a directory whose lines resolved to a session
keyed otherwise to the name of that session's own directory."
  root ownership cap instance (seq 0) directories heard bindings)

(cl-defun limen-hooks-runtime-create (&key root cap instance)
  "Return the unclaimed runtime ROOT of INSTANCE with the log CAP."
  (limen-hooks--make-runtime
   :root (limen-hooks--ensure 'root root #'limen-hooks--text-p)
   :ownership (limen-hooks--make-unowned :reason 'unclaimed)
   :cap (limen-hooks--ensure 'cap cap #'limen-hooks--positive-p)
   :instance (limen-hooks--ensure 'instance instance #'limen-hooks-instance-p)
   :directories (make-hash-table :test #'equal)
   :heard (make-hash-table :test #'equal)
   :bindings (make-hash-table :test #'equal)))

;;; Functions

(defun limen-hooks-domain-key (session server pane)
  "Return the key of the directory a hook names, or nil.
SESSION is the Limen session id, SERVER the Herdr server key and PANE the
Herdr pane id.  SESSION keys the directory whenever it is set; SERVER and
PANE only without it."
  (cond
   ((limen-hooks--text-p session) (limen-hooks-session-key-create :id session))
   ((and (limen-hooks--text-p server) (limen-hooks--text-p pane))
    (limen-hooks-pane-key-create :server server :pane pane))))

(defun limen-hooks-domain-root-problem (root root-attributes parent-attributes uid)
  "Return why ROOT cannot be the runtime root of user UID, or nil.
ROOT-ATTRIBUTES and PARENT-ATTRIBUTES are the integer file attributes of
ROOT and its parent, nil for a missing file.  A missing ROOT is no
problem while its parent exists."
  (cond
   ((not (file-name-absolute-p root)) 'relative)
   ((null root-attributes) (unless parent-attributes 'missing-parent))
   ((/= (file-attribute-user-id root-attributes) uid) 'foreign-owner)
   ((not (equal (substring (file-attribute-modes root-attributes) 4) "------"))
    'group-or-other-bits)))

(defun limen-hooks-domain-claim (runtime owner live-p now)
  "Set and return RUNTIME's ownership given the OWNER instance the root names.
OWNER is nil when the root names none, LIVE-P non-nil when OWNER runs
and NOW the epoch seconds.  RUNTIME owns the root when OWNER is its
instance, since NOW unless it owned it already; becoming owner forgets
every directory's fingerprint, so each one publishes again."
  (let* ((previous (limen-hooks-runtime-ownership runtime))
         (ownership
          (cond
           ((null owner) (limen-hooks--make-unowned :reason 'unclaimed))
           ((limen-hooks-domain-same-instance-p owner (limen-hooks-runtime-instance runtime))
            (if (limen-hooks-owner-p previous)
                previous
              (limen-hooks-owner-create :instance (limen-hooks-runtime-instance runtime)
                                        :since now)))
           (live-p (limen-hooks-yielding-create :owner owner))
           (t (limen-hooks--make-unowned :reason 'unclaimed)))))
    (unless (or (eq ownership previous) (not (limen-hooks-owner-p ownership)))
      (maphash (lambda (_name directory)
                 (setf (limen-hooks-directory-fingerprint directory) nil))
               (limen-hooks-runtime-directories runtime)))
    (setf (limen-hooks-runtime-ownership runtime) ownership)))

(defun limen-hooks-domain-adopt-directory (runtime key path &optional position)
  "Add the directory at PATH, keyed by KEY or nil, to RUNTIME and return it.
The directory is known by the last component of PATH.  Its drain stands
at the saved log POSITION, or at the start of `events.log' without one."
  (let ((name (file-name-nondirectory (directory-file-name path))))
    (puthash name (limen-hooks--make-directory
                   :name name :key key :path path
                   :position (or position (limen-hooks--make-log-active :offset 0)))
             (limen-hooks-runtime-directories runtime))))

(defun limen-hooks-domain-drop-pending (directory)
  "Clear DIRECTORY's pending context; its versions and blocks stay."
  (setf (limen-hooks-directory-pending directory) nil))

(defun limen-hooks-domain-forget-directory (runtime name)
  "Remove the retired directory NAME, its pending context with it, from RUNTIME.
Its binding and that a line drained from it go too."
  (remhash name (limen-hooks-runtime-directories runtime))
  (remhash name (limen-hooks-runtime-heard runtime))
  (remhash name (limen-hooks-runtime-bindings runtime)))

(defun limen-hooks-domain-hear (runtime name session)
  "Record in RUNTIME that a line drained from the directory NAME.
SESSION is the name of the own directory of the session the line
resolved to, or nil; NAME is bound to it when the two differ, and
unbound otherwise."
  (puthash name t (limen-hooks-runtime-heard runtime))
  (if (and session (not (equal session name)))
      (puthash name session (limen-hooks-runtime-bindings runtime))
    (remhash name (limen-hooks-runtime-bindings runtime))))

(defun limen-hooks-domain-heard-p (runtime name)
  "Return non-nil when a line of RUNTIME has drained from the directory NAME."
  (gethash name (limen-hooks-runtime-heard runtime)))

(defun limen-hooks-domain-bound (runtime session)
  "Return the names of RUNTIME's directories bound to the directory SESSION."
  (let (names)
    (maphash (lambda (name bound)
               (when (equal bound session)
                 (push name names)))
             (limen-hooks-runtime-bindings runtime))
    (nreverse names)))

(defun limen-hooks-domain-unbind (runtime session)
  "End every binding of RUNTIME to the directory SESSION; return the names unbound."
  (let ((names (limen-hooks-domain-bound runtime session)))
    (dolist (name names)
      (remhash name (limen-hooks-runtime-bindings runtime)))
    names))

(defun limen-hooks-domain-timing (ownership ts)
  "Return `replay' when TS precedes OWNERSHIP's start, else `live'.
Only an owner drains; any other OWNERSHIP replays."
  (if (and (limen-hooks-owner-p ownership)
           (>= ts (limen-hooks-owner-since ownership)))
      'live
    'replay))

(defun limen-hooks-domain--block-parts (block)
  "Return BLOCK as its heading, its field lines, and the text below them."
  (let* ((fence (string-search "\n```" block))
         (head (if fence (substring block 0 fence) block))
         (body (if fence (substring block fence) ""))
         (lines (split-string head "\n")))
    (list (car lines) (cdr lines) body)))

(defun limen-hooks-domain--field-name (line)
  "Return the name LINE gives its value, or LINE itself."
  (if (string-match "\\`\\([a-z_]+\\(?: [a-z_]+\\)*\\):" line)
      (match-string 1 line)
    line))

(defun limen-hooks-domain-changed-fields (block base)
  "Return BLOCK with the fields the BASE block already carried left out, or nil.
Nothing comes back when a field the agent was told changed cannot be
told apart from one it was not: an unnamed line, or a changed body."
  (pcase-let ((`(,heading ,lines ,body) (limen-hooks-domain--block-parts block))
              (`(,_ ,base-lines ,base-body) (limen-hooks-domain--block-parts base)))
    (when (and (equal body base-body)
               (cl-every (lambda (line)
                           (not (equal line (limen-hooks-domain--field-name line))))
                         (append lines base-lines)))
      (let* ((changed (cl-remove-if (lambda (line) (member line base-lines)) lines))
             (kept (cl-remove-if-not (lambda (line) (member line base-lines)) lines))
             (names (mapcar #'limen-hooks-domain--field-name lines))
             (removed (cl-remove-if (lambda (name) (member name names))
                                    (mapcar #'limen-hooks-domain--field-name base-lines))))
        (when (or changed removed)
          (mapconcat
           #'identity
           (append (list (concat heading " — changed since the last prompt"))
                   changed
                   (when removed
                     (list (concat "removed: " (mapconcat #'identity removed ", "))))
                   (when kept
                     (list (concat "unchanged: "
                                   (mapconcat #'limen-hooks-domain--field-name kept ", ")))))
           "\n"))))))

(defun limen-hooks-domain-record-fingerprint (directory block fingerprint)
  "Store FINGERPRINT as what DIRECTORY's latest BLOCK was rendered from.
Return non-nil when BLOCK is the block of DIRECTORY's version."
  (setf (limen-hooks-directory-fingerprint directory) fingerprint)
  (equal block (alist-get (limen-hooks-directory-version directory)
                          (limen-hooks-directory-blocks directory))))

(defun limen-hooks-domain-render
    (runtime directory block fingerprint pending withheld settings skill now)
  "Return DIRECTORY's next generation of RUNTIME for BLOCK, published at NOW.
DIRECTORY's version advances only when BLOCK differs from the block of
its version, and it keeps the block of every version from its base up.
FINGERPRINT is stored as what the generation was rendered from.  A
PENDING context is held, stamped at the version this render produces;
nil keeps the held one as it was stamped.  WITHHELD says why the
generation carries no context, SETTINGS and SKILL are what it carries
for the hook, and the generation takes RUNTIME's next seq."
  (limen-hooks--ensure 'withheld withheld (limen-hooks--one-of limen-hooks-domain--withheld))
  (let ((base (limen-hooks-directory-base directory)))
    (unless (limen-hooks-domain-record-fingerprint directory block fingerprint)
      (push (cons (cl-incf (limen-hooks-directory-version directory)) block)
            (limen-hooks-directory-blocks directory)))
    (setf (limen-hooks-directory-blocks directory)
          (cl-remove-if (lambda (entry) (< (car entry) base))
                        (limen-hooks-directory-blocks directory)))
    (when pending
      (setf (limen-hooks-directory-pending directory)
            (limen-hooks-pending-create :context pending
                                        :version (limen-hooks-directory-version directory))))
    (limen-hooks-generation-create
     :instance (limen-hooks-runtime-instance runtime)
     :seq (cl-incf (limen-hooks-runtime-seq runtime))
     :version (limen-hooks-directory-version directory)
     :base base
     :pending-version (let ((held (limen-hooks-directory-pending directory)))
                        (and held (limen-hooks-pending-version held)))
     :published-at now
     :withheld withheld
     :settings settings
     :block block
     :diff (let ((last (alist-get base (limen-hooks-directory-blocks directory))))
             (and last (limen-hooks-domain-changed-fields block last)))
     :unchanged limen-hooks--unchanged-line
     :skill skill)))

(defun limen-hooks-domain-apply-delivery (directory delivery instance)
  "Advance DIRECTORY's base to what DELIVERY by INSTANCE printed (AD-17).
The base moves up to DELIVERY's version, dropping the blocks below it,
and the pending context goes once that version reaches the one it was
held since.  A DELIVERY of another instance, or nil, changes nothing."
  (when (and delivery
             (limen-hooks-domain-same-instance-p (limen-hooks-delivery-instance delivery)
                                                 instance))
    (let ((version (limen-hooks-delivery-version delivery))
          (pending (limen-hooks-directory-pending directory)))
      (when (>= version (limen-hooks-directory-base directory))
        (setf (limen-hooks-directory-base directory) version
              (limen-hooks-directory-blocks directory)
              (cl-remove-if (lambda (entry) (< (car entry) version))
                            (limen-hooks-directory-blocks directory))))
      (when (and pending (>= version (limen-hooks-pending-version pending)))
        (setf (limen-hooks-directory-pending directory) nil)))))

(defun limen-hooks-domain-settled-p (epoch now timeout)
  "Return non-nil when NOW lies more than the hook TIMEOUT past EPOCH.
A claim made at EPOCH may then be returned, and a tombstone renamed or
last written at EPOCH deleted."
  (> (- now epoch) timeout))

(defun limen-hooks-domain-retire-p (mtime answers-p now idle-age)
  "Return non-nil when a directory last written at MTIME retires at NOW.
It retires once idle longer than IDLE-AGE seconds while ANSWERS-P is nil."
  (and (not answers-p) (> (- now mtime) idle-age)))

(defun limen-hooks-domain-log-source (position rotated-size)
  "Return (FILE . OFFSET) where a drain standing at POSITION reads next.
FILE is `log' for `events.log' or `rotated-log' for `events.log.1',
whose size ROTATED-SIZE is nil when it is absent.  `.1' is read to its
end before `events.log'; a rotating position whose `.1' is absent reads
`events.log' from its rotated offset."
  (pcase position
    ((cl-struct limen-hooks-log-active offset) (cons 'log offset))
    ((cl-struct limen-hooks-log-rotating rotated-offset active-offset)
     (cond
      ((null rotated-size) (cons 'log rotated-offset))
      ((< rotated-offset rotated-size) (cons 'rotated-log rotated-offset))
      (t (cons 'log active-offset))))))

(defun limen-hooks-domain-drained-p (position log-size rotated-size)
  "Return non-nil when a drain at POSITION stands at the end of its only log.
LOG-SIZE and ROTATED-SIZE are the sizes of `events.log' and
`events.log.1', each nil when the file is absent."
  (pcase position
    ((cl-struct limen-hooks-log-active offset)
     (and (null rotated-size) (>= offset (or log-size 0))))))

(defun limen-hooks-domain-advance
    (directory source drained log-size _log-mtime rotated-size rotated-mtime now timeout)
  "Move DIRECTORY's log position past DRAINED bytes read from SOURCE.
SOURCE is the file `limen-hooks-domain-log-source' named for the read.
LOG-SIZE and LOG-MTIME describe `events.log', ROTATED-SIZE and
ROTATED-MTIME `events.log.1', each nil when the file is absent; NOW is
the epoch seconds and TIMEOUT the hook timeout.  Return `rotate' when a
drained `events.log' above 1 MiB is to be renamed to `.1', and `retire'
when a drained `.1' is past the TIMEOUT and may be deleted; either only
after the new position is saved.  A rotating position whose `.1' is
absent becomes active past its rotated offset."
  (pcase (limen-hooks-directory-position directory)
    ((cl-struct limen-hooks-log-active offset)
     (let ((offset (+ offset drained)))
       (if (and log-size (null rotated-size) (>= offset log-size)
                (> log-size limen-hooks-domain--rotate-bytes))
           (progn
             (setf (limen-hooks-directory-position directory)
                   (limen-hooks-log-rotating-create
                    :rotated-offset offset :rotated-at now :active-offset 0))
             'rotate)
         (setf (limen-hooks-directory-position directory)
               (limen-hooks-log-active-create :offset offset))
         nil)))
    ((cl-struct limen-hooks-log-rotating rotated-offset rotated-at active-offset)
     (if (null rotated-size)
         (progn
           (setf (limen-hooks-directory-position directory)
                 (limen-hooks-log-active-create :offset (+ rotated-offset drained)))
           nil)
       (let ((rotated-offset (if (eq source 'rotated-log)
                                 (+ rotated-offset drained)
                               rotated-offset))
             (active-offset (if (eq source 'log)
                                (+ active-offset drained)
                              active-offset)))
         (if (and (>= rotated-offset rotated-size)
                  (limen-hooks-domain-settled-p (max rotated-mtime rotated-at) now timeout))
             (progn
               (setf (limen-hooks-directory-position directory)
                     (limen-hooks-log-active-create :offset active-offset))
               'retire)
           (setf (limen-hooks-directory-position directory)
                 (limen-hooks-log-rotating-create
                  :rotated-offset rotated-offset :rotated-at rotated-at
                  :active-offset active-offset))
           nil))))))

(provide 'limen-hooks-domain)
;;; limen-hooks-domain.el ends here
