;;; benedict-store.el --- Append-only transcript log  -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Scott Trinh

;; Author: Scott Trinh <scott@scotttrinh.com>
;; Version: 0.1.0
;; Package-Requires: ((emacs "29.1") (benedict "0.1.0") (benedict-recovery "0.1.0"))
;; Keywords: tools, convenience, ai
;; URL: https://github.com/scotttrinh/benedict

;; This file is not part of GNU Emacs.

;;; Commentary:

;; Persist transcript entries and changes of head so a session can resume
;; on the same branch after a restart.

;;; Code:

(require 'cl-lib)
(require 'xdg)
(require 'benedict)
(require 'benedict-message)
(require 'benedict-recovery)

;;;; Errors

(define-error 'benedict-store-error
  "Benedict store error"
  'benedict-error)

(define-error 'benedict-store-invalid-session-id
  "Invalid Benedict session id"
  'benedict-store-error)

(define-error 'benedict-store-format-error
  "Unsupported Benedict session log format"
  'benedict-store-error)

(define-error 'benedict-store-page-collision
  "Benedict page name is already reserved"
  'file-already-exists)

(define-error 'benedict-store-session-collision
  "Benedict session ID is already reserved"
  'file-already-exists)

;;;; Configuration

(defconst benedict-store-page-format-version 3
  "Format version of newly written immutable page headers.
Readers also support legacy format 2 per-record pages.")

(defconst benedict-store--read-retry-count 3
  "Number of retries when reading a `.page' file that shows a trailing error.")

(defcustom benedict-store-directory nil
  "Directory holding Benedict session logs.

When nil, resolved at call time to \"benedict/sessions\" under
`xdg-data-home' -- normally ~/.local/share/benedict/sessions.  Resolving
at call time rather than at load time means XDG_DATA_HOME can change
after Emacs starts, and lets tests redirect writes without reloading."
  :type '(choice (const :tag "XDG data directory" nil) directory)
  :group 'benedict)

(defconst benedict-store-session-id-regexp "\\`[A-Za-z0-9][A-Za-z0-9._-]*\\'"
  "Regexp a session id must match to be usable as a filename.")

(defun benedict-store--directory ()
  "Return the directory session logs are written to."
  (or benedict-store-directory
      (expand-file-name "benedict/sessions" (xdg-data-home))))

(defun benedict-store--check-session-id (session-id)
  "Signal `benedict-store-invalid-session-id' unless SESSION-ID is usable.

Deliberately refuses rather than sanitizing.  Two ids that sanitize to
the same filename would silently write into one log, which is data loss
wearing the costume of robustness."
  (unless (and (stringp session-id)
               (string-match-p benedict-store-session-id-regexp session-id))
    (signal 'benedict-store-invalid-session-id (list session-id))))

;;;; Records

(defun benedict-store-entry->form (entry)
  "Return ENTRY as the plist written to a session log."
  (list :id (benedict-entry-id entry)
        :parent (benedict-entry-parent entry)
        :role (benedict-entry-role entry)
        :timestamp (benedict-entry-timestamp entry)
        :content (benedict-entry-content entry)
        :meta (benedict-entry-meta entry)))

(defun benedict-store-form->entry (form)
  "Return the `benedict-entry' that FORM, a log record plist, describes.
Signal `benedict-entry-error' when FORM does not describe a valid entry."
  (benedict-entry-create
   :id (plist-get form :id)
   :parent (plist-get form :parent)
   :role (plist-get form :role)
   :content (plist-get form :content)
   :timestamp (plist-get form :timestamp)
   :meta (plist-get form :meta)))

;;;; Writing

(defun benedict-store--page-directory (session-id directory)
  "Return the page directory for SESSION-ID under DIRECTORY."
  (benedict-store--check-session-id session-id)
  (expand-file-name (concat session-id ".pages") directory))

(defun benedict-store--local-path (path)
  "Signal `benedict-store-error' if PATH uses a file handler or is remote."
  (when (or (file-remote-p path) (find-file-name-handler path 'file-exists-p))
    (signal 'benedict-store-error (list "Store requires local files" path))))

(defun benedict-store--private-p (path)
  "Return non-nil if PATH is owned by the current user and private."
  (let ((attributes (file-attributes path 'integer)))
    (and (= (file-attribute-user-id attributes) (user-uid))
         (zerop (logand (file-modes path) #o077)))))

(defun benedict-store--private-directory (directory &optional create)
  "Return canonical DIRECTORY after checking it is local and private.
When CREATE is non-nil, create a missing directory with private modes."
  (let ((directory (expand-file-name directory)))
    (benedict-store--local-path directory)
    (when (and create (not (file-exists-p directory)))
      (with-file-modes #o700 (make-directory directory t)))
    (unless (file-directory-p directory)
      (signal 'benedict-store-error (list "Not a store directory" directory)))
    (setq directory (directory-file-name (file-truename directory)))
    (benedict-store--local-path directory)
    (unless (benedict-store--private-p directory)
      (signal 'benedict-store-error (list "Store directory is not private" directory)))
    directory))

(defun benedict-store--page-file (directory page)
  "Return the Format 3 `.page' path in DIRECTORY for PAGE."
  (expand-file-name (concat page ".page") directory))

(defun benedict-store--legacy-record-path (directory page ordinal)
  "Return the legacy Format 2 record path in DIRECTORY of PAGE at ORDINAL."
  (expand-file-name (if (and (equal page "root") (zerop ordinal))
                        "root"
                      (format "%s.%d" page ordinal))
                    directory))

(defun benedict-store--print-record (form)
  "Return FORM serialized according to the page record format."
  (let ((print-length nil) (print-level nil) (print-circle t)
        (print-escape-newlines t) (print-escape-control-characters t)
        (print-quoted t) (float-output-format nil))
    (concat (prin1-to-string form) "\n")))

(defun benedict-store--read-private-bytes (file)
  "Return literal unibyte contents of regular, private, local FILE.
Signal `benedict-store-error' on malformed, nonlocal, or unsafe input."
  (benedict-store--local-path file)
  (unless (and (not (file-symlink-p file)) (file-regular-p file))
    (signal 'benedict-store-error (list "Record is not a regular file" file)))
  (unless (benedict-store--private-p file)
    (signal 'benedict-store-error (list "Record is not private" file)))
  (with-temp-buffer
    (set-buffer-multibyte nil)
    (insert-file-contents-literally file)
    (buffer-string)))

(defun benedict-store--decode-payload (bytes context)
  "Decode unibyte BYTES as one `utf-8-emacs-unix' form and return (FORM BYTES).
Signal `benedict-store-error' with CONTEXT on invalid encoding, syntax, or
trailing data."
  (condition-case err
      (let* ((text (decode-coding-string bytes 'utf-8-emacs-unix))
             (form (with-temp-buffer
                     (insert text)
                     (goto-char (point-min))
                     (let ((result (read (current-buffer))))
                       (skip-chars-forward " \t\r\n\f")
                       (unless (eobp) (error "Trailing data"))
                       result))))
        (unless (equal bytes (encode-coding-string text 'utf-8-emacs-unix))
          (error "Invalid encoded bytes"))
        (list form bytes))
    (error (signal 'benedict-store-error (list "Invalid record" context err)))))

(defun benedict-store--parse-page-bytes (bytes file page)
  "Parse Format 3 framed records from unibyte BYTES for PAGE in FILE.
Return (RECORDS . DIAGNOSTIC), where RECORDS is a list of (FORM PAYLOAD-BYTES)
pairs in ordinal order and DIAGNOSTIC is nil when clean or a plist describing
the first malformed or truncated trailing record."
  (let ((total (length bytes))
        (pos 0)
        (ordinal 0)
        records diagnostic)
    (when (zerop total)
      (setq diagnostic (list :file file :page page :offset 0
                             :ordinal 0 :reason 'truncated-frame)))
    (while (and (< pos total) (not diagnostic))
      (let ((lf (string-match "\n" bytes pos)))
        (if (not lf)
            (setq diagnostic (list :file file :page page :offset pos
                                   :ordinal ordinal :reason 'truncated-frame))
          (let ((len-str (substring bytes pos lf)))
            (if (not (string-match-p "\\`\\(0\\|[1-9][0-9]*\\)\\'" len-str))
                (setq diagnostic (list :file file :page page :offset pos
                                       :ordinal ordinal :reason 'malformed-frame))
              (let* ((len (string-to-number len-str))
                     (payload-start (1+ lf))
                     (payload-end (+ payload-start len))
                     (frame-end (1+ payload-end)))
                (cond
                 ((> frame-end total)
                  (setq diagnostic (list :file file :page page :offset pos
                                         :ordinal ordinal :reason 'truncated-frame)))
                 ((not (eql (aref bytes payload-end) ?\n))
                  (setq diagnostic (list :file file :page page :offset pos
                                         :ordinal ordinal :reason 'malformed-frame)))
                 (t
                  (let ((payload (substring bytes payload-start payload-end)))
                    (condition-case err
                        (push (benedict-store--decode-payload payload file) records)
                      (benedict-store-error
                       (setq diagnostic (list :file file :page page :offset pos
                                              :ordinal ordinal :reason 'invalid-record
                                              :detail (cdr err))))))
                  (unless diagnostic
                    (setq pos frame-end)
                    (cl-incf ordinal))))))))))
    (cons (nreverse records) diagnostic)))

(defun benedict-store--read-page (file page &optional allow-partial)
  "Return (RECORDS . DIAGNOSTIC) from Format 3 `.page' FILE for PAGE.
Retries up to `benedict-store--read-retry-count' times when a trailing parse
error occurs, to handle transient mid-append reads.  When ALLOW-PARTIAL is nil,
signal `benedict-store-error' if any diagnostic remains after retries."
  (let ((attempt 0)
        result)
    (while (<= attempt benedict-store--read-retry-count)
      (let ((bytes (benedict-store--read-private-bytes file)))
        (setq result (benedict-store--parse-page-bytes bytes file page)))
      (if (or (null (cdr result))
              (= attempt benedict-store--read-retry-count))
          (setq attempt (1+ benedict-store--read-retry-count))
        (cl-incf attempt)))
    (when (and (not allow-partial) (cdr result))
      (signal 'benedict-store-error (list "Damaged page file" file (cdr result))))
    result))

(defun benedict-store--read-record (file)
  "Return (FORM BYTES) from one immutable Format 2 record FILE.
Signal `benedict-store-error' on malformed, nonlocal, or unsafe input."
  (benedict-store--decode-payload (benedict-store--read-private-bytes file) file))

(defun benedict-store--publish (file form page ordinal &optional link-state)
  "Publish FORM at Format 3 `.page' FILE and return (PAGE ORDINAL DIGEST).
For ORDINAL 0 (page header), write to a private sibling staging file with
`create-lockfiles' nil and `write-region-inhibit-fsync' nil, verify by
read-back, and publish exclusively with `add-name-to-file' overwrite nil.
For ORDINAL >= 1 (events), verify in memory and append directly to FILE.
LINK-STATE, when non-nil, is a one-cell list tracking uncertain header link.
Signal `benedict-store-page-collision' if a header already exists, or
`benedict-store-error' on verification or file-safety failure."
  (let* ((text (benedict-store--print-record form))
         (payload-text (substring text 0 -1))
         (payload-bytes (encode-coding-string payload-text 'utf-8-emacs-unix))
         (framed-bytes (concat (number-to-string (length payload-bytes)) "\n"
                               payload-bytes "\n"))
         (coding-system-for-write 'no-conversion)
         (create-lockfiles nil)
         (write-region-inhibit-fsync nil))
    (if (zerop ordinal)
        (let ((temporary (with-file-modes #o600
                           (make-temp-file
                            (expand-file-name ".benedict-stage-"
                                              (file-name-directory file))))))
          (unwind-protect
              (progn
                (write-region framed-bytes nil temporary nil 'no-message)
                (pcase-let* ((`(,records . ,diag) (benedict-store--read-page temporary page)))
                  (when (or diag (/= (length records) 1))
                    (signal 'benedict-store-error (list "Record verification failed" file)))
                  (pcase-let ((`(,decoded ,actual) (car records)))
                    (unless (and (equal payload-bytes actual)
                                 (equal text (benedict-store--print-record decoded)))
                      (signal 'benedict-store-error (list "Record verification failed" file)))))
                (when link-state (setcar link-state t))
                (condition-case err
                    (add-name-to-file temporary file nil)
                  (file-already-exists
                   (if (and (file-exists-p file) (not (file-equal-p temporary file)))
                       (progn
                         (when link-state (setcar link-state nil))
                         (signal 'benedict-store-page-collision (list file)))
                     (signal (car err) (cdr err)))))
                (list page ordinal (secure-hash 'sha256 payload-bytes)))
            (ignore-errors (delete-file temporary))))
      (pcase-let ((`(,decoded ,actual) (benedict-store--decode-payload payload-bytes file)))
        (unless (and (equal payload-bytes actual)
                     (equal text (benedict-store--print-record decoded)))
          (signal 'benedict-store-error (list "Record verification failed" file))))
      (benedict-store--local-path file)
      (unless (and (not (file-symlink-p file)) (file-regular-p file))
        (signal 'benedict-store-error (list "Page file is not a regular file" file)))
      (unless (benedict-store--private-p file)
        (signal 'benedict-store-error (list "Page file is not private" file)))
      (write-region framed-bytes nil file t 'no-message)
      (list page ordinal (secure-hash 'sha256 payload-bytes)))))

(cl-defstruct (benedict-store (:constructor benedict-store--create) (:copier nil))
  "A writable handle on one immutable conversation page."
  (session-id nil :documentation "Session ID belonging to this store.")
  (file nil :documentation "Absolute directory containing this conversation's records.")
  (transcript nil :documentation "Fresh transcript reserved for this writable page.")
  (cursor nil :documentation "Cursor of the most recently published record.")
  (last-id nil :documentation "Head ID after the most recently published record.")
  (last-entry nil :documentation "Most recent entry object, for duplicate notifications.")
  (state 'active :documentation "Writer state: active, writing, failed, or closed."))

(cl-defun benedict-store-open (session-id &key directory)
  "Create a new conversation SESSION-ID and return its writable store.
DIRECTORY defaults to `benedict-store--directory'.  The caller must pass
`benedict-store-transcript' as :transcript when creating its session.
Signal `benedict-store-invalid-session-id' for an invalid ID,
`benedict-store-error' for an unsafe directory, or `file-already-exists'
for an existing reservation.  Never reopen existing history."
  (benedict-store--check-session-id session-id)
  (let* ((directory (benedict-store--private-directory
                     (or directory (benedict-store--directory)) t))
         (page-dir (benedict-store--page-directory session-id directory))
         (transcript (benedict-transcript-create :session-id session-id)))
    (condition-case err
        (with-file-modes #o700 (make-directory page-dir))
      (file-already-exists
       (signal 'benedict-store-session-collision (cdr err))))
    (benedict-transcript-set-namespace transcript "root")
    (let ((cursor (benedict-store--publish
                   (benedict-store--page-file page-dir "root")
                   (list :format benedict-store-page-format-version
                         :session-id session-id :page "root" :n 0
                         :kind 'root :base nil :head nil)
                   "root" 0)))
      (benedict-store--create :session-id session-id :file page-dir
                              :transcript transcript :cursor cursor))))

(cl-defun benedict-store-create (&key directory)
  "Reserve a generated session ID in DIRECTORY and return its new store.
Retry definite ID collisions; propagate other file errors.  Signal
`benedict-store-error' if repeated collisions prevent a reservation."
  (let ((attempts 0) store)
    (while (and (< attempts 128) (not store))
      (cl-incf attempts)
      (condition-case nil
          (setq store (benedict-store-open (benedict-generate-session-id)
                                           :directory directory))
        (benedict-store-session-collision nil)))
    (or store (signal 'benedict-store-error (list "Could not reserve a session ID")))))

(defun benedict-store--write-event (store form)
  "Publish event FORM on STORE and update its cursor."
  (let* ((page (car (benedict-store-cursor store)))
         (ordinal (1+ (nth 1 (benedict-store-cursor store))))
         (file (benedict-store--page-file (benedict-store-file store) page)))
    (setf (benedict-store-cursor store)
          (benedict-store--publish file form page ordinal))))

(defun benedict-store--with-write (store function)
  "Run FUNCTION under STORE's exclusive writer state.
On an error or quit, retire STORE because publication may be uncertain."
  (unless (eq (benedict-store-state store) 'active)
    (signal 'benedict-store-error (list "Store is not writable" (benedict-store-state store))))
  (setf (benedict-store-state store) 'writing)
  (unwind-protect
      (prog1 (funcall function)
        (when (eq (benedict-store-state store) 'writing)
          (setf (benedict-store-state store) 'active)))
    (when (eq (benedict-store-state store) 'writing)
      (setf (benedict-store-state store) 'failed))))

(defun benedict-store-append (store entry)
  "Publish ENTRY to STORE and return ENTRY, mutating STORE's cursor.
A repeated notification of the same entry object is ignored.  The metadata key
`:benedict-store-compaction' is reserved for summary headers.  Signal
`benedict-store-error' on invalid entries or an unwritable store."
  (benedict-store--with-write
   store
   (lambda ()
     (unless (eq entry (benedict-store-last-entry store))
       (let ((id (benedict-entry-id entry)))
         (unless (and (equal (benedict-entry-id-session id) (benedict-store-session-id store))
                      (equal (benedict-entry-id-namespace id)
                             (car (benedict-store-cursor store)))
                      (> (or (benedict-entry-id-counter id) 0) 0)
                      (numberp (benedict-entry-timestamp entry))
                      (memq (benedict-entry-role entry) benedict-entry-roles)
                      (proper-list-p (benedict-entry-meta entry))
                      (cl-evenp (length (benedict-entry-meta entry)))
                      (not (benedict-entry-meta-member entry :benedict-store-compaction))
                      (equal (benedict-entry-parent entry) (benedict-store-last-id store)))
           (signal 'benedict-store-error (list "Entry does not extend this page" id)))
         (benedict-store--write-event
          store (list :prev (benedict-store-cursor store) :type 'entry
                      :entry (benedict-store-entry->form entry)))
         (setf (benedict-store-last-id store) id
               (benedict-store-last-entry store) entry)))))
  entry)

(defun benedict-store--new-page-name ()
  "Return a new 128-bit lowercase hexadecimal page name."
  (mapconcat (lambda (_) (format "%02x" (random 256))) (number-sequence 1 16) ""))

(defun benedict-store--fresh-page (store kind head &optional link-state entry-function)
  "Publish a successor for STORE with KIND and HEAD; return its cursor.
LINK-STATE tracks uncertain publication.  ENTRY-FUNCTION, when non-nil,
receives the chosen page and returns the entry form for the header.
The caller owns STORE's writer state."
  (let ((transcript (benedict-store-transcript store))
        (attempts 0) cursor)
    (while (and (not cursor) (< attempts 128))
      (cl-incf attempts)
      (let* ((page (benedict-store--new-page-name))
             (file (benedict-store--page-file (benedict-store-file store) page)))
        (unless (or (not (string-match-p "\\`[0-9a-f]\\{32\\}\\'" page))
                    (cl-some (lambda (entry)
                               (equal page (benedict-entry-id-namespace
                                            (benedict-entry-id entry))))
                             (benedict-transcript-entries transcript)))
          (condition-case nil
              (setq cursor
                    (benedict-store--publish
                     file (append (list :format benedict-store-page-format-version
                                        :session-id (benedict-store-session-id store)
                                        :page page :n 0 :kind kind
                                        :base (benedict-store-cursor store) :head head)
                                  (when entry-function
                                    (list :entry (funcall entry-function page))))
                     page 0 link-state))
            (benedict-store-page-collision nil)))))
    (unless cursor
      (signal 'benedict-store-error (list "Could not reserve a fresh page")))
    cursor))

(defun benedict-store--summary-parent (transcript metadata)
  "Validate METADATA against TRANSCRIPT's current path and return its parent.
Signal `benedict-store-error' for an invalid range or reconstruction IDs."
  (unless (benedict-store--record-keys-p
           metadata '(:source-head :replaced-ids :suffix-ids :note-ids))
    (signal 'benedict-store-error (list "Invalid summary metadata" metadata)))
  (let* ((source (plist-get metadata :source-head))
         (replaced (plist-get metadata :replaced-ids))
         (suffix (plist-get metadata :suffix-ids))
         (notes (plist-get metadata :note-ids))
         (path (benedict-transcript-path transcript))
         (ids (mapcar #'benedict-entry-id path))
         (start (and (consp replaced) (member (car replaced) ids))))
    (unless (and (equal source (benedict-transcript-head transcript))
                 (proper-list-p replaced) (proper-list-p suffix) (proper-list-p notes)
                 start (equal start (append replaced suffix)))
      (signal 'benedict-store-error (list "Invalid summary range" metadata)))
    (let ((calls (make-hash-table :test #'equal)))
      (dolist (entry path)
        (let ((inside (and (member (benedict-entry-id entry) replaced) t)))
          (dolist (block (benedict-entry-tool-calls entry))
            (puthash (plist-get block :id) (cons inside t) calls))
          (dolist (block (benedict-entry-tool-results entry))
            (let* ((id (plist-get block :id)) (call (gethash id calls)))
              (when (and call (not (eq (car call) inside)))
                (signal 'benedict-store-error (list "Summary splits a tool pair" id)))
              (remhash id calls))))))
    (let ((remaining replaced))
      (dolist (id notes)
        (setq remaining (member id remaining))
        (let ((entry (benedict-transcript-entry transcript id)))
          (unless (and remaining entry (benedict-entry-note-p entry)
                       (benedict-entry-context-p entry))
            (signal 'benedict-store-error (list "Invalid summary note" id))))
        (setq remaining (cdr remaining))))
    (benedict-entry-parent (benedict-transcript-entry transcript (car replaced)))))

(defun benedict-store-publish-summary (store source-cursor source-head replaced-ids suffix-ids note-ids summary)
  "Mutate STORE and its transcript by atomically publishing SUMMARY; return it.
Mutation occurs only after publication.  SOURCE-CURSOR and SOURCE-HEAD must
match the current writer and transcript.  REPLACED-IDS is a
nonempty contiguous range on that path; SUFFIX-IDS is the complete remaining
suffix.  NOTE-IDS lists applicable context notes from the range, in order.
SUMMARY is an unassigned entry; its metadata must not already contain
`:benedict-store-compaction'.  Its content and metadata trees are copied,
but their strings and other non-cons objects are shared.  The returned entry
records the source head and all three ID lists under that reserved key.
Signal `benedict-store-error' for a stale source, invalid candidate, or an
unwritable store.  On uncertain publication the writer is retired; reload."
  (unless (and (proper-list-p replaced-ids) (proper-list-p suffix-ids)
               (proper-list-p note-ids))
    (signal 'benedict-store-error (list "Invalid summary IDs")))
  (let* ((transcript (benedict-store-transcript store))
         (metadata (list :source-head source-head :replaced-ids (copy-sequence replaced-ids)
                         :suffix-ids (copy-sequence suffix-ids) :note-ids (copy-sequence note-ids))))
    (unless (and (eq (benedict-store-state store) 'active)
                 (equal source-cursor (benedict-store-cursor store))
                 (equal source-head (benedict-store-last-id store))
                 (equal source-head (benedict-transcript-head transcript))
                 (benedict-entry-p summary) (null (benedict-entry-id summary))
                 (null (benedict-entry-parent summary))
                 (numberp (benedict-entry-timestamp summary))
                 (memq (benedict-entry-role summary) benedict-entry-roles)
                 (proper-list-p (benedict-entry-meta summary))
                 (cl-evenp (length (benedict-entry-meta summary)))
                 (not (benedict-entry-meta-member summary :benedict-store-compaction)))
      (signal 'benedict-store-error (list "Stale source or invalid summary")))
    (let ((parent (benedict-store--summary-parent transcript metadata)) entry)
      (benedict-store--with-write
       store
       (lambda ()
         (let ((cursor
                (benedict-store--fresh-page
                 store 'summary parent nil
                 (lambda (page)
                   (setq entry
                         (benedict-entry-with
                          summary :id (benedict-entry-mint-id
                                       (benedict-store-session-id store) 1 page)
                          :parent parent
                          :meta (plist-put (copy-tree (benedict-entry-meta summary))
                                           :benedict-store-compaction metadata)))
                   (benedict-store-entry->form entry)))))
           (benedict-transcript-set-namespace transcript (car cursor))
           (benedict-transcript-insert transcript entry)
           (setf (benedict-transcript-head transcript) (benedict-entry-id entry)
                 (benedict-store-cursor store) cursor
                 (benedict-store-last-id store) (benedict-entry-id entry)
                 (benedict-store-last-entry store) entry))))
      entry)))

(defun benedict-store-set-head (store id)
  "Publish a fork moving STORE's head to ID, and return ID.
Mutates STORE and its transcript; a move to the current head writes nothing.
Signal `benedict-store-error' for invalid heads or an unwritable store."
  (benedict-store--with-write
   store
   (lambda ()
     (unless (equal id (benedict-store-last-id store))
       (let ((transcript (benedict-store-transcript store))
             (old (benedict-store-last-id store))
             (link-state (list nil))
             completed)
         (unwind-protect
             (progn
               (unless (and (equal (benedict-transcript-head transcript) id)
                            (or (null id) (benedict-transcript-entry transcript id)))
                 (signal 'benedict-store-error (list "Unknown fork head" id)))
               (let ((cursor (benedict-store--fresh-page store 'fork id link-state)))
                 (benedict-transcript-set-namespace transcript (car cursor))
                 (setf (benedict-store-cursor store) cursor
                       (benedict-store-last-id store) id
                       (benedict-store-last-entry store) nil)
                 (setq completed t)))
           (unless (or completed (car link-state))
             (benedict-transcript-fork transcript old)))))))
  id)

(defun benedict-store-close (store &optional head-id)
  "Seal STORE, mutating and retiring it, and return STORE.
HEAD-ID, when non-nil, must match its current head.  Signal
`benedict-store-error' when STORE is unwritable or HEAD-ID differs."
  (benedict-store--with-write
   store
   (lambda ()
     (when (and head-id (not (equal head-id (benedict-store-last-id store))))
       (signal 'benedict-store-error (list "Head does not match store" head-id)))
     (benedict-store--write-event store (list :prev (benedict-store-cursor store) :type 'seal))
     (setf (benedict-store-state store) 'closed)))
  store)

;;;; Reading

(defun benedict-store--record-keys-p (record keys)
  "Return non-nil if RECORD is a plist with exactly the unique KEYS."
  (when (and (proper-list-p record) (cl-evenp (length record)))
    (let ((remaining record) seen valid)
      (setq valid t)
      (while remaining
        (let ((key (pop remaining)))
          (pop remaining)
          (when (or (not (memq key keys)) (memq key seen))
            (setq valid nil))
          (push key seen)))
      (and valid (= (length seen) (length keys))))))

(define-error 'benedict-store-choice-required
  "Benedict history requires a tip choice" 'benedict-store-error)

(cl-defstruct (benedict-store-tip (:constructor benedict-store-tip--create) (:copier nil))
  "A read-only selection of one published conversation position.
Treat this struct and its cursor and reasons as immutable."
  (directory nil :documentation "Canonical store directory.")
  (session-id nil :documentation "Conversation ID within the store.")
  (cursor nil :documentation "Pre-seal cursor identifying this position.")
  (head nil :documentation "Transcript head at this cursor, or nil.")
  (sealed nil :documentation "Non-nil if this page ended with a seal.")
  (reasons nil :documentation "Recovery reasons, including `unsealed' when applicable."))

(cl-defstruct (benedict-store-snapshot (:constructor benedict-store-snapshot--create)
                                       (:copier nil))
  "A validated view of the maximal published conversation positions."
  (tips nil :documentation "List of independent `benedict-store-tip' choices.")
  (diagnostics nil :documentation "Diagnostics associated with this snapshot."))

(defun benedict-store--valid-page-p (page)
  "Return non-nil when PAGE is a legal page identifier."
  (and (stringp page)
       (or (equal page "root")
           (string-match-p "\\`[0-9a-f]\\{32\\}\\'" page))))

(defun benedict-store--valid-cursor-p (cursor)
  "Return non-nil when CURSOR has a valid page, ordinal and digest."
  (and (proper-list-p cursor) (= (length cursor) 3)
       (benedict-store--valid-page-p (nth 0 cursor))
       (natnump (nth 1 cursor))
       (stringp (nth 2 cursor))
       (string-match-p "\\`[0-9a-f]\\{64\\}\\'" (nth 2 cursor))))

(defun benedict-store--record-path (directory page ordinal)
  "Return the path in DIRECTORY of PAGE at ORDINAL.
Returns the `.page' path for Format 3 pages and the per-record path for
legacy Format 2 pages."
  (let ((page-file (benedict-store--page-file directory page)))
    (if (file-exists-p page-file)
        page-file
      (benedict-store--legacy-record-path directory page ordinal))))

(defun benedict-store--lookup-record (directory page ordinal cache &optional allow-partial)
  "Return (FORMAT FORM BYTES PATH) for PAGE at ORDINAL in DIRECTORY.
CACHE is a hash table caching parsed Format 3 `.page' files and Format 2
detection per page ID.  When ALLOW-PARTIAL is non-nil, tolerate a trailing
error in a Format 3 `.page' file when ORDINAL falls within the valid prefix.
Signal `benedict-store-error' if the record is missing or damaged."
  (let ((cached (gethash page cache)))
    (unless cached
      (let ((page-file (benedict-store--page-file directory page)))
        (if (file-exists-p page-file)
            (let* ((parsed (benedict-store--read-page page-file page allow-partial))
                   (vec (vconcat (car parsed))))
              (setq cached (cons 3 vec)))
          (setq cached (cons 2 nil)))
        (puthash page cached cache)))
    (if (eql (car cached) 3)
        (let ((vec (cdr cached))
              (page-file (benedict-store--page-file directory page)))
          (when (>= ordinal (length vec))
            (signal 'benedict-store-error
                    (list "Missing record ordinal" page-file ordinal)))
          (let ((entry (aref vec ordinal)))
            (list 3 (car entry) (cadr entry) page-file)))
      (let* ((path (benedict-store--legacy-record-path directory page ordinal))
             (entry (benedict-store--read-record path)))
        (list 2 (car entry) (cadr entry) path)))))

(defun benedict-store--walk (directory session-id cursor &optional cache allow-partial)
  "Return validated record positions leading to CURSOR in DIRECTORY.
SESSION-ID identifies the conversation.  CACHE, when non-nil, is reused across
records in the same walk.  ALLOW-PARTIAL, when non-nil, allows walking a
validated prefix of a Format 3 `.page' file that has a trailing parse error.
Signal `benedict-store-error' for invalid links, cycles, unsupported events,
or malformed headers."
  (let ((seen (make-hash-table :test #'equal))
        (page-cache (or cache (make-hash-table :test #'equal)))
        positions)
    (while cursor
      (unless (benedict-store--valid-cursor-p cursor)
        (signal 'benedict-store-error (list "Invalid cursor" cursor)))
      (when (gethash cursor seen)
        (signal 'benedict-store-error (list "Page cursor cycle" cursor)))
      (puthash cursor t seen)
      (let* ((page (nth 0 cursor))
             (ordinal (nth 1 cursor))
             (info (benedict-store--lookup-record directory page ordinal
                                                  page-cache allow-partial))
             (format (nth 0 info))
             (record (nth 1 info))
             (bytes (nth 2 info))
             (path (nth 3 info))
             (digest (secure-hash 'sha256 bytes))
             previous)
        (unless (equal digest (nth 2 cursor))
          (signal 'benedict-store-error (list "Cursor digest mismatch" cursor)))
        (if (zerop ordinal)
            (progn
              (unless (and (benedict-store--record-keys-p
                            record (if (and (proper-list-p record)
                                            (eq (plist-get record :kind) 'summary))
                                       '(:format :session-id :page :n :kind :base :head :entry)
                                     '(:format :session-id :page :n :kind :base :head)))
                           (eql (plist-get record :format) format)
                           (equal (plist-get record :session-id) session-id)
                           (equal (plist-get record :page) page)
                           (eql (plist-get record :n) 0)
                           (if (equal page "root")
                               (and (eq (plist-get record :kind) 'root)
                                    (null (plist-get record :base))
                                    (null (plist-get record :head)))
                             (and (memq (plist-get record :kind) '(fork resume summary))
                                  (benedict-store--valid-cursor-p (plist-get record :base)))))
                (signal 'benedict-store-format-error (list "Invalid page header" path)))
              (setq previous (plist-get record :base)))
          (unless (and (benedict-store--record-keys-p record '(:prev :type :entry))
                       (eq (plist-get record :type) 'entry)
                       (benedict-store--valid-cursor-p (plist-get record :prev))
                       (equal (car (plist-get record :prev)) page)
                       (= (nth 1 (plist-get record :prev)) (1- ordinal)))
            (signal 'benedict-store-error (list "Invalid page event or link" path)))
          (setq previous (plist-get record :prev)))
        (push (cons cursor record) positions)
        (setq cursor previous)))
    positions))

(defun benedict-store--replay-entry (transcript form session-id page at &optional summary)
  "Validate and insert FORM at AT into TRANSCRIPT for SESSION-ID and PAGE.
SUMMARY is non-nil only for an ordinal-zero summary header."
  (unless (benedict-store--record-keys-p
           form '(:id :parent :role :timestamp :content :meta))
    (signal 'benedict-store-error (list "Invalid entry" at)))
  (let ((id (plist-get form :id)))
    (unless (and (numberp (plist-get form :timestamp))
                 (equal (benedict-entry-id-session id) session-id)
                 (equal (benedict-entry-id-namespace id) page)
                 (> (or (benedict-entry-id-counter id) 0) 0)
                 (proper-list-p (plist-get form :meta))
                 (cl-evenp (length (plist-get form :meta)))
                 (or summary (not (plist-member (plist-get form :meta)
                                               :benedict-store-compaction)))
                 (equal (plist-get form :parent) (benedict-transcript-head transcript)))
      (signal 'benedict-store-error (list "Invalid entry" at)))
    (condition-case err
        (let ((entry (benedict-store-form->entry form)))
          (benedict-transcript-insert transcript entry)
          (setf (benedict-transcript-head transcript) id))
      ((benedict-entry-error benedict-transcript-error)
       (signal 'benedict-store-error (list "Invalid entry" at err))))))

(defun benedict-store--replay (directory session-id cursor &optional cache allow-partial)
  "Replay CURSOR in DIRECTORY for SESSION-ID and return its transcript.
CACHE, when non-nil, is reused across record lookups.  ALLOW-PARTIAL, when
non-nil, allows replaying a validated prefix of a Format 3 `.page' file that
has a trailing parse error.  Signal `benedict-store-error' for malformed
entries or impossible moves."
  (let ((transcript (benedict-transcript-create :session-id session-id)))
    (dolist (position (benedict-store--walk directory session-id cursor cache allow-partial))
      (let* ((at (car position)) (record (cdr position))
             (page (car at)) (ordinal (nth 1 at)))
        (if (zerop ordinal)
            (pcase (plist-get record :kind)
              ('root nil)
              ('resume
               (unless (equal (plist-get record :head) (benedict-transcript-head transcript))
                 (signal 'benedict-store-error (list "Resume changed head" at))))
              ('fork
               (let ((head (plist-get record :head)))
                 (when (or (equal head (benedict-transcript-head transcript))
                           (and head (not (benedict-transcript-entry transcript head))))
                   (signal 'benedict-store-error (list "Invalid fork head" at head)))
                 (benedict-transcript-fork transcript head)))
              ('summary
               (let* ((form (plist-get record :entry))
                      (_ (unless (and (benedict-store--record-keys-p
                                       form '(:id :parent :role :timestamp :content :meta))
                                      (proper-list-p (plist-get form :meta))
                                      (cl-evenp (length (plist-get form :meta))))
                           (signal 'benedict-store-error (list "Invalid summary entry" at))))
                      (metadata (plist-get (plist-get form :meta) :benedict-store-compaction))
                      (parent (benedict-store--summary-parent transcript metadata)))
                 (unless (and (equal parent (plist-get record :head))
                              (equal parent (plist-get form :parent))
                              (eql (benedict-entry-id-counter (plist-get form :id)) 1))
                   (signal 'benedict-store-error (list "Invalid summary header" at)))
                 (benedict-transcript-fork transcript parent)
                 (benedict-store--replay-entry transcript form session-id page at t))))
          (benedict-store--replay-entry transcript (plist-get record :entry)
                                        session-id page at))))
    transcript))

(defun benedict-store--page-tips (directory session-id page-dir)
  "Validate PAGE-DIR and return (TIPS . DIAGNOSTICS) for SESSION-ID.
DIRECTORY is the canonical parent store directory.  Format 3 `.page' files with
a valid prefix and a truncated or malformed trailing record contribute their
validated prefix tip with `'damaged' in `reasons' and a diagnostic entry.
Signal `benedict-store-error' on missing headers, invalid schemas, conflicting
page formats, seals with trailing records, or damaged legacy Format 2 records."
  (let ((pages (make-hash-table :test #'equal))
        (cache (make-hash-table :test #'equal))
        candidates diagnostics)
    (dolist (name (directory-files page-dir nil nil t))
      (cond
       ((member name '("." "..")) nil)
       ((string-prefix-p ".benedict-stage-" name) nil)
       ((string-match "\\`\\(root\\|[0-9a-f]\\{32\\}\\)\\.page\\'" name)
        (let ((page (match-string 1 name)))
          (when (and (gethash page pages) (not (eq (gethash page pages) 'page)))
            (signal 'benedict-store-error (list "Conflicting page formats" page)))
          (puthash page 'page pages)))
       ((equal name "root")
        (when (eq (gethash "root" pages) 'page)
          (signal 'benedict-store-error (list "Conflicting page formats" "root")))
        (push 0 (gethash "root" pages)))
       ((string-match "\\`\\(root\\|[0-9a-f]\\{32\\}\\)\\.\\(0\\|[1-9][0-9]*\\)\\'" name)
        (let ((page (match-string 1 name)) (ordinal (string-to-number (match-string 2 name))))
          (when (and (equal page "root") (zerop ordinal))
            (signal 'benedict-store-error (list "Invalid root header name" name)))
          (when (eq (gethash page pages) 'page)
            (signal 'benedict-store-error (list "Conflicting page formats" page)))
          (push ordinal (gethash page pages))))
       (t (signal 'benedict-store-error (list "Unsupported page record" name)))))
    (unless (gethash "root" pages)
      (cond
       ((file-exists-p (benedict-store--page-file page-dir "root"))
        (puthash "root" 'page pages))
       ((file-exists-p (benedict-store--legacy-record-path page-dir "root" 0))
        (puthash "root" '(0) pages))
       (t (signal 'benedict-store-error (list "Missing root header" page-dir)))))
    ;; Populate Format 3 cache entries first so walks can inspect prefixes.
    (maphash
     (lambda (page kind-or-ordinals)
       (when (eq kind-or-ordinals 'page)
         (let* ((file (benedict-store--page-file page-dir page))
                (parsed (benedict-store--read-page file page t))
                (records (car parsed))
                (diag (cdr parsed)))
           (unless records
             (signal 'benedict-store-error
                     (list "Damaged page header" file diag)))
           (when diag
             (push diag diagnostics))
           (puthash page (cons 3 (vconcat records)) cache))))
     pages)
    (maphash
     (lambda (page kind-or-ordinals)
       (let (cursor seal reasons)
         (if (eq kind-or-ordinals 'page)
             (let* ((vec (cdr (gethash page cache)))
                    (count (length vec))
                    (page-diag (cl-find-if (lambda (d) (equal (plist-get d :page) page))
                                           diagnostics))
                    (last-idx (1- count)))
               ;; Reject any record appearing after a seal.
               (dotimes (i count)
                 (when (and (> i 0) (not seal))
                   (let ((rec (car (aref vec i))))
                     (when (and (benedict-store--record-keys-p rec '(:prev :type))
                                (eq (plist-get rec :type) 'seal))
                       (when (< (1+ i) count)
                         (signal 'benedict-store-error
                                 (list "Records after seal" page (1+ i))))
                       (when page-diag
                         (signal 'benedict-store-error
                                 (list "Damaged trailing bytes after seal" page page-diag)))
                       (let ((previous (plist-get rec :prev)))
                         (unless (and (benedict-store--valid-cursor-p previous)
                                      (equal (car previous) page)
                                      (= (nth 1 previous) (1- i)))
                           (signal 'benedict-store-error
                                   (list "Invalid seal link" page i)))
                         (setq seal t cursor previous))))))
               (unless seal
                 (setq cursor (list page last-idx
                                    (secure-hash 'sha256 (cadr (aref vec last-idx))))))
               (setq reasons (append (when page-diag '(damaged))
                                     (unless seal '(unsealed)))))
           ;; Legacy Format 2 page
           (let* ((ordinals (sort kind-or-ordinals #'<))
                  ;; Replay resolves predecessors directly; the listing can omit them.
                  (ordinal (car (last ordinals)))
                  (info (benedict-store--lookup-record page-dir page ordinal cache))
                  (record (nth 1 info))
                  (bytes (nth 2 info)))
             (setq cursor (list page ordinal (secure-hash 'sha256 bytes)))
             (setq seal (and (> ordinal 0)
                             (benedict-store--record-keys-p record '(:prev :type))
                             (eq (plist-get record :type) 'seal)))
             (when seal
               (let ((previous (plist-get record :prev)))
                 (unless (and (benedict-store--valid-cursor-p previous)
                              (equal (car previous) page)
                              (= (nth 1 previous) (1- ordinal)))
                   (signal 'benedict-store-error (list "Invalid seal link" cursor)))
                 (setq cursor previous)))
             (setq reasons (unless seal '(unsealed)))))
         (let ((transcript (benedict-store--replay page-dir session-id cursor cache t)))
           (push (benedict-store-tip--create
                  :directory directory :session-id session-id :cursor cursor
                  :head (benedict-transcript-head transcript) :sealed seal
                  :reasons reasons)
                 candidates))))
     pages)
    (let ((tips (cl-remove-if
                 (lambda (tip)
                   (cl-some (lambda (other)
                              (and (not (eq other tip))
                                   (assoc (benedict-store-tip-cursor tip)
                                          (benedict-store--walk
                                           page-dir session-id
                                           (benedict-store-tip-cursor other)
                                           cache t))))
                            candidates))
                 candidates)))
      (cons tips (nreverse diagnostics)))))

(cl-defun benedict-store-snapshot (session-id &key directory)
  "Return a validated snapshot of SESSION-ID under DIRECTORY.
DIRECTORY defaults to `benedict-store--directory'.  Captured names and their
published dependencies form a validated view, not a global instant; call
again to discover later publications.  Tips identify maximal positions by
ancestry, with a seal marking its preceding position.  When a Format 3 `.page'
file has a valid prefix followed by a truncated or malformed trailing record,
its validated prefix tip is surfaced with `'damaged' in `reasons' and the
error recorded in `benedict-store-snapshot-diagnostics'.  Signal
`benedict-store-error' on missing headers, invalid schemas, conflicting
formats, or damaged legacy Format 2 records."
  (let* ((directory (benedict-store--private-directory
                     (or directory (benedict-store--directory))))
         (page-dir (benedict-store--page-directory session-id directory)))
    (when (file-symlink-p page-dir)
      (signal 'benedict-store-error (list "Symlinked page directory" page-dir)))
    (setq page-dir (benedict-store--private-directory page-dir))
    (pcase-let ((`(,tips . ,diagnostics)
                 (benedict-store--page-tips directory session-id page-dir)))
      (benedict-store-snapshot--create :tips tips :diagnostics diagnostics))))

(defun benedict-store-list (&optional directory)
  "Return validated conversation snapshots in DIRECTORY without writing.
DIRECTORY defaults to the store directory.  Only page histories are considered;
invalid or damaged conversations are skipped independently.  Snapshot tips
identify their conversation.  The order has no continuation-selection meaning.
Signal `file-error' if DIRECTORY itself cannot be listed."
  (let ((directory (or directory (benedict-store--directory))) snapshots)
    (when (file-directory-p directory)
      (dolist (file (directory-files directory t "\\.pages\\'" t))
        (condition-case nil
            (let ((snapshot (benedict-store-snapshot (file-name-base file)
                                                     :directory directory)))
              (unless (benedict-store-snapshot-diagnostics snapshot)
                (push snapshot snapshots)))
          (error nil))))
    snapshots))

(defun benedict-store-transcript-history (transcript &optional head)
  "Return uncompacted source history in validated TRANSCRIPT at HEAD.
Summary entries are omitted; their replaced ranges and suffixes are visited
once, in chronological order.  TRANSCRIPT must have been validated by the store;
do not use this to interpret metadata on arbitrary in-memory transcripts.
Signal `benedict-store-error' for missing summary source entries, or a
`benedict-transcript-error' for an invalid selected path."
  (let ((seen (make-hash-table :test #'equal)) result)
    (cl-labels ((visit (entry)
                  (let ((id (benedict-entry-id entry)))
                    (unless (gethash id seen)
                      (puthash id t seen)
                      (let ((metadata (benedict-entry-meta-get entry :benedict-store-compaction)))
                        (if metadata
                            (dolist (source-id (append (plist-get metadata :replaced-ids)
                                                       (plist-get metadata :suffix-ids)))
                              (visit (or (benedict-transcript-entry transcript source-id)
                                         (signal 'benedict-store-error
                                                 (list "Missing summary entry" source-id)))))
                          (push entry result)))))))
      (dolist (entry (benedict-transcript-path transcript head)) (visit entry)))
    (nreverse result)))

(defun benedict-store--tip-transcript (tip)
  "Return TIP's exactly selected transcript after validating its identity."
  (unless (benedict-store-tip-p tip)
    (signal 'benedict-store-error (list "Invalid tip" tip)))
  (let* ((directory (benedict-store--private-directory (benedict-store-tip-directory tip)))
         (session-id (benedict-store-tip-session-id tip))
         (page-dir (benedict-store--page-directory session-id directory)))
    (when (file-symlink-p page-dir)
      (signal 'benedict-store-error (list "Symlinked page directory" page-dir)))
    (setq page-dir (benedict-store--private-directory page-dir))
    (let ((transcript (benedict-store--replay page-dir session-id
                                              (benedict-store-tip-cursor tip)
                                              nil t)))
      (unless (equal (benedict-transcript-head transcript) (benedict-store-tip-head tip))
        (signal 'benedict-store-error (list "Selected tip changed" tip)))
      transcript)))

(defun benedict-store-tip-time (tip)
  "Return TIP's published cursor modification time for display only.
Signal `benedict-store-error' for an invalid or damaged TIP."
  (benedict-store--tip-transcript tip)
  (let* ((page-dir (benedict-store--page-directory
                    (benedict-store-tip-session-id tip) (benedict-store-tip-directory tip)))
         (cursor (benedict-store-tip-cursor tip)))
    (file-attribute-modification-time
     (file-attributes (benedict-store--record-path page-dir (car cursor) (cadr cursor))))))

(defun benedict-store-common-history (first second)
  "Return (CURSOR . TRANSCRIPT) at the common published ancestor of FIRST and SECOND.
Both tips must belong to the same conversation.  The transcript is read-only;
no writer is attached.  Signal `benedict-store-error' for invalid tips or
histories."
  (benedict-store--tip-transcript first)
  (benedict-store--tip-transcript second)
  (unless (and (equal (benedict-store-tip-directory first) (benedict-store-tip-directory second))
               (equal (benedict-store-tip-session-id first) (benedict-store-tip-session-id second)))
    (signal 'benedict-store-error (list "Tips belong to different conversations")))
  (let* ((id (benedict-store-tip-session-id first))
         (page-dir (benedict-store--page-directory id (benedict-store-tip-directory first)))
         (cache (make-hash-table :test #'equal))
         (left (benedict-store--walk page-dir id (benedict-store-tip-cursor first) cache t))
         (right (benedict-store--walk page-dir id (benedict-store-tip-cursor second) cache t))
         cursor)
    (while (and left right (equal (caar left) (caar right)))
      (setq cursor (caar left) left (cdr left) right (cdr right)))
    (unless cursor (signal 'benedict-store-error (list "Tips have no common cursor")))
    (cons cursor (benedict-store--replay page-dir id cursor cache t))))

(defun benedict-store-validated-transcript (store)
  "Return a fresh transcript validated against STORE's published cursor.
Signal `benedict-store-error' if STORE or its published history is invalid.
The result is independent of STORE's mutable in-memory transcript."
  (unless (and (benedict-store-p store)
               (eq (benedict-store-state store) 'active))
    (signal 'benedict-store-error (list "Invalid store" store)))
  (when (file-symlink-p (benedict-store-file store))
    (signal 'benedict-store-error (list "Symlinked page directory" (benedict-store-file store))))
  (let* ((directory (benedict-store--private-directory (benedict-store-file store)))
         (transcript (benedict-store--replay directory (benedict-store-session-id store)
                                             (benedict-store-cursor store))))
    (unless (equal (benedict-transcript-head transcript) (benedict-store-last-id store))
      (signal 'benedict-store-error (list "Store head does not match cursor" store)))
    transcript))

(cl-defun benedict-store-load (session-id &key directory tip)
  "Return SESSION-ID's read-only transcript under DIRECTORY.
TIP selects an exact position; otherwise require one unambiguous, clean tip
with no snapshot diagnostics.  Signal `benedict-store-choice-required' for
multiple tips and `benedict-store-error' for invalid or damaged histories."
  (let* ((directory (benedict-store--private-directory
                     (or directory (benedict-store--directory))))
         (selected
          (or tip
              (let* ((snapshot (benedict-store-snapshot session-id :directory directory))
                     (diagnostics (benedict-store-snapshot-diagnostics snapshot))
                     (tips (benedict-store-snapshot-tips snapshot)))
                (when diagnostics
                  (signal 'benedict-store-error
                          (list "Damaged session history" session-id diagnostics)))
                (unless (= (length tips) 1)
                  (signal 'benedict-store-choice-required (list tips)))
                (car tips)))))
    (unless (and (benedict-store-tip-p selected)
                 (equal (benedict-store-tip-directory selected) directory)
                 (equal (benedict-store-tip-session-id selected) session-id))
      (signal 'benedict-store-error (list "Tip belongs to another store" selected)))
    (benedict-store--tip-transcript selected)))

(defun benedict-store-continue (tip)
  "Create a new writable page from TIP and return its store.
The matching transcript is available through `benedict-store-transcript'.
Signal `benedict-store-error' if TIP is invalid or its cursor no longer matches."
  (let* ((transcript (benedict-store--tip-transcript tip))
         (store (benedict-store--create
                 :session-id (benedict-store-tip-session-id tip)
                 :file (benedict-store--page-directory
                        (benedict-store-tip-session-id tip)
                        (benedict-store-tip-directory tip))
                 :transcript transcript :cursor (benedict-store-tip-cursor tip)
                 :last-id (benedict-store-tip-head tip)))
         (cursor (benedict-store--fresh-page store 'resume (benedict-store-tip-head tip))))
    (benedict-transcript-set-namespace transcript (car cursor))
    (setf (benedict-store-cursor store) cursor)
    store))

;;;; Subscribing a store to a session

;; The kernel emits entries; the store subscribes.  Two hooks carry everything
;; a log needs: `benedict-entry-end-functions' fires once an entry is complete
;; and appended, and `benedict-head-change-functions' fires when head moves any
;; other way -- in practice a fork, without which a session that ends on a
;; branch reloads on the wrong one.
;;
;; Installation is `benedict-store-install' rather than a bare `add-hook' at
;; load time, so that requiring this file to read a log does not quietly
;; subscribe the caller to every session in the image.

(defvar benedict-store--attached
  (make-hash-table :test #'eq :weakness 'key)
  "Hash table mapping a session object to its `benedict-store'.
Weak on its keys so that attaching a store does not keep a finished
session alive.")

(defun benedict-store-attach (session store)
  "Attach STORE to SESSION so that its entries are persisted.  Return STORE.

The weak attachment takes precedence over a real session's `:store' slot.
Replacing an attachment does not close the previous store; callers own every
store handle they attach."
  (puthash session store benedict-store--attached))

(defun benedict-store-detach (session)
  "Stop persisting SESSION's entries and return its effective store.

Removes the weak attachment and, when SESSION is a real session, clears its
`:store' slot too.  Thus a `:store' created session is detached completely,
while arbitrary identity objects retain weak-table attachment support.  The
returned store is not closed or deleted; callers own its lifetime."
  (let ((store (benedict-store-for-session session)))
    (remhash session benedict-store--attached)
    (when (and (fboundp 'benedict-session-p)
               (benedict-session-p session))
      (setf (cl-struct-slot-value 'benedict-session 'store session) nil))
    store))

(defun benedict-store-for-session (session)
  "Return the `benedict-store' persisting SESSION, or nil.

Checks stores attached with `benedict-store-attach' first, then the
session's own store slot when the kernel is loaded and SESSION really is
one.  Anything else is treated as an identity and nothing else, so a
caller may use any object at all as a stand-in for a session."
  (or (gethash session benedict-store--attached)
      (and (fboundp 'benedict-session-p)
           (benedict-session-p session)
           (benedict-session-store session))))

(defun benedict-store--owner-p (session store)
  "Return non-nil if SESSION may write through STORE."
  (or (not (benedict-session-p session))
      (let ((owned (benedict-session-get session :benedict-store-live-writer)))
        (or (null owned)
            (and (eq owned store)
                 (benedict-store-p store)
                 (eq (benedict-store-transcript store)
                     (benedict-session-transcript session)))))))

(defun benedict-store--check-owner (session store)
  "Signal `benedict-store-error' unless SESSION may write through STORE."
  (unless (benedict-store--owner-p session store)
    (signal 'benedict-store-error (list "Session writer ownership changed" session))))

(defun benedict-store-on-entry-end (session entry)
  "Persist ENTRY for SESSION.  Return ENTRY.

Intended for `benedict-entry-end-functions', whose calling convention is
\(SESSION ENTRY) and whose return value is ignored.  Does nothing when
SESSION has no store, so it is safe to install globally.  Signal
`benedict-store-error' if a session does not own its attached writer."
  (when-let* ((store (benedict-store-for-session session)))
    (benedict-store--check-owner session store)
    (benedict-store-append store entry))
  entry)

(defun benedict-store-on-head-change (session _old new)
  "Record NEW as SESSION's head.  Return NEW.

Intended for `benedict-head-change-functions', whose calling convention
is \(SESSION OLD-ID NEW-ID); OLD is ignored, since the log records where
head went rather than how it moved.  Does nothing when SESSION has no
store.  Signal `benedict-store-error' if a session does not own its attached
writer."
  (when-let* ((store (benedict-store-for-session session)))
    (benedict-store--check-owner session store)
    (benedict-store-set-head store new))
  new)

;;;###autoload
(defun benedict-store-install ()
  "Subscribe the store to every session in this image.  Return t.

Adds `benedict-store-on-entry-end' and `benedict-store-on-head-change' to
the kernel's entry and head hooks.  Both no-op for a session with no
store, so installing globally is safe and a session opts in simply by
being created with one.

Idempotent, because `add-hook' with a named function is: calling this
twice, or reloading this file, subscribes nothing twice."
  (add-hook 'benedict-entry-end-functions #'benedict-store-on-entry-end)
  (add-hook 'benedict-head-change-functions #'benedict-store-on-head-change)
  t)

(defun benedict-store-uninstall ()
  "Unsubscribe the store from the kernel's global hooks.  Return t.
Sessions keep their stores.  Sessions created by the store lifecycle have
session-local persistence hooks and continue writing after this call."
  (remove-hook 'benedict-entry-end-functions #'benedict-store-on-entry-end)
  (remove-hook 'benedict-head-change-functions #'benedict-store-on-head-change)
  t)

(defvar benedict-store--live (make-hash-table :test #'equal)
  "Live sessions indexed by canonical directory and conversation ID.")

(defvar benedict-store--retired-functions nil
  "Private observers called with a session after its live registration is removed.")

(defun benedict-store--session-key (directory id &optional create)
  "Return the canonical key for ID in DIRECTORY, optionally creating DIRECTORY."
  (benedict-store--check-session-id id)
  (cons (directory-file-name
         (benedict-store--private-directory (or directory (benedict-store--directory)) create))
        id))

(defun benedict-store-live-session (id &optional directory)
  "Return the live session for conversation ID in DIRECTORY, or nil.
DIRECTORY defaults to the current store directory.  Signal `benedict-store-error'
for an invalid ID or store directory."
  (gethash (benedict-store--session-key directory id) benedict-store--live))

(defun benedict-store-session-live-p (session)
  "Return non-nil if SESSION is registered as a live store session."
  (let ((key (benedict-session-get session :benedict-store-live-key)))
    (and key (eq session (gethash key benedict-store--live)))))

(defun benedict-store-session-closed-p (session)
  "Return non-nil when a store-managed SESSION has been retired."
  (and (benedict-session-get session :benedict-store-live-key)
       (not (benedict-store-session-live-p session))))

(defun benedict-store-published-head-p (session)
  "Return non-nil when SESSION's active head is published by an active writer."
  (let ((store (benedict-store-for-session session)))
    (and (benedict-store-p store) (eq (benedict-store-state store) 'active)
         (benedict-store--owner-p session store)
         (equal (benedict-store-last-id store) (benedict-session-head session)))))

(defun benedict-store-verify-publication (session &optional entry)
  "Verify SESSION's published head and optional ENTRY, retiring an uncertain writer.
Signal `benedict-store-error' when publication is uncertain or ENTRY is not on
SESSION's active path.  Mutates the writer on failure."
  (when-let* ((store (benedict-store-for-session session)))
    (benedict-store--check-owner session store))
  (unless (and (benedict-store-published-head-p session)
               (or (null entry) (memq entry (benedict-session-path session))))
    (let ((store (benedict-store-for-session session)))
      (when (and (benedict-store-p store) (eq (benedict-store-state store) 'active))
        (setf (benedict-store-state store) 'failed)))
    (signal 'benedict-store-error (list "Publication is uncertain; reload"))))

(defun benedict-store-guard-intent (session _invocation)
  "Retire an uncertain writer while checking SESSION's tool intent for INVOCATION.
For `benedict-tool-execution-guard-functions'; its return value is ignored.
Signal `benedict-store-error' if publication or the original intent is uncertain."
  (let* ((run (benedict-session-run session))
         (entry (and run (benedict-run-assistant-entry run)))
         (intent (and run (benedict-run-tool-intent run))))
    (benedict-store-verify-publication session)
    (unless (and entry intent
                 (equal (benedict-entry-id entry) (plist-get intent :entry-id))
                 (memq entry (benedict-session-path session))
                 (seq-some (lambda (call)
                             (and (equal (plist-get call :id) (plist-get intent :id))
                                  (eq (plist-get call :name) (plist-get intent :name))))
                           (benedict-entry-tool-calls entry)))
      (signal 'benedict-store-error (list "Tool intent is not on the published path")))))

(defun benedict-store-guard-request (session _request)
  "Retire an uncertain writer while checking SESSION before dispatching REQUEST.
For `benedict-request-execution-guard-functions'; its return value is ignored.
Signal `benedict-store-error' when publication is uncertain."
  (benedict-store-verify-publication session))

(defun benedict-store--cleanup-session (session)
  "Run SESSION's one-shot lifecycle cleanup, if present."
  (when-let* ((cleanup (benedict-session-get session :benedict-store-cleanup)))
    (benedict-session-put session :benedict-store-cleanup nil)
    (funcall cleanup session)))

(defun benedict-store--start-session (store model tools system-prompt setup cleanup)
  "Adopt STORE with MODEL, TOOLS, SYSTEM-PROMPT, SETUP and CLEANUP."
  (let (session hooks terminal-hooks properties completed)
    (unwind-protect
        (progn
          (setq session (benedict-session-create
                         :transcript (benedict-store-transcript store)
                         :model model :tools tools :system-prompt system-prompt)
                hooks (copy-tree (benedict-session-hooks session))
                terminal-hooks (copy-tree (benedict-session-terminal-hooks session))
                properties (copy-tree (benedict-session-properties session)))
          (benedict-session-put session :benedict-store-live-writer store)
          (benedict-session-put session :benedict-store-cleanup cleanup)
          (benedict-store-attach session store)
          (benedict-session-add-hook session 'benedict-entry-end-functions
                                     #'benedict-store-on-entry-end)
          (benedict-session-add-hook session 'benedict-head-change-functions
                                     #'benedict-store-on-head-change)
          (benedict-session-set-terminal-hook session 'benedict-request-execution-guard-functions
                                              #'benedict-store-guard-request)
          (benedict-session-set-terminal-hook session 'benedict-tool-execution-guard-functions
                                              #'benedict-store-guard-intent)
          (benedict-session-put session :benedict-recovery-journal #'benedict-store-verify-publication)
          ;; Cache even without a summary: later compaction hides title notes.
          (let ((history (benedict-store-transcript-history
                          (benedict-store-transcript store))))
            (when (seq-some (lambda (entry)
                              (and (benedict-entry-note-p entry)
                                   (benedict-entry-meta-member
                                    entry :benedict-session-title)))
                            history)
              (benedict-session-put session :benedict-title
                                    (benedict-session-history-title history))))
          (when setup (funcall setup session))
          (unless (eq store (benedict-store-for-session session))
            (signal 'benedict-store-error (list "Session writer ownership changed" session)))
          (benedict-store-verify-publication session)
          (let ((key (benedict-store--session-key
                      (file-name-directory (directory-file-name (benedict-store-file store)))
                      (benedict-session-id session))))
            (when (gethash key benedict-store--live)
              (signal 'benedict-store-error (list "Session already live" key)))
            (benedict-session-put session :benedict-store-live-key key)
            (puthash key session benedict-store--live))
          (setq completed t)
          session)
      (unless completed
        (unwind-protect
            (when session
              (unwind-protect
                  (condition-case nil
                      (benedict-session-abort session t)
                    ((error quit) nil))
                (unwind-protect
                    (condition-case nil (benedict-store--cleanup-session session)
                      ((error quit) nil))
                  (unwind-protect (benedict-store-detach session)
                    (setf (benedict-session-hooks session) hooks
                          (benedict-session-terminal-hooks session) terminal-hooks
                          (benedict-session-properties session) properties)))))
          (when (eq (benedict-store-state store) 'active)
            (unwind-protect
                (condition-case nil (benedict-store-close store) ((error quit) nil))
              (when (eq (benedict-store-state store) 'active)
                (setf (benedict-store-state store) 'failed)))))))))

(cl-defun benedict-store-new-session (&key directory model tools system-prompt setup cleanup)
  "Create a stored session under DIRECTORY with current MODEL, TOOLS and SYSTEM-PROMPT.
SETUP, if non-nil, is called with the attached session before registration.
CLEANUP, if non-nil, is called once with the session on setup failure or close,
before retiring its writer.  It must tolerate partially completed setup.
Return the kernel session.  On setup failure or nonlocal exit, detach and retire
its writer, invalidate any run started during setup, and restore its hooks and
properties.  Signal `benedict-store-error' for persistence failures and
propagate configuration and setup conditions."
  (benedict-store--start-session (benedict-store-create :directory directory)
                                 model tools system-prompt setup cleanup))

(defun benedict-store-select-tip (id &optional directory tip)
  "Select a read-only validated continuation of ID in DIRECTORY.
TIP explicitly acknowledges uncertainty.  Without it require one sealed tip
without snapshot diagnostics or unknown outcomes.  Signal
`benedict-store-choice-required' with the available tips otherwise, and
`benedict-store-error' for invalid history.
No writer is attached and no history is changed."
  (let* ((snapshot (benedict-store-snapshot id :directory directory))
         (tips (benedict-store-snapshot-tips snapshot))
         (diagnostics (benedict-store-snapshot-diagnostics snapshot))
         (selected (or tip (and (= (length tips) 1) (car tips)))))
    (when (and (not tip) diagnostics)
      (signal 'benedict-store-error
              (list "Damaged session history" id diagnostics)))
    (let* ((history (and selected (benedict-store-load id :directory directory :tip selected)))
           (source (and history (benedict-store-transcript-history history))))
      (unless (or tip
                  (and selected (benedict-store-tip-sealed selected)
                       (let ((probe (benedict-session-create :transcript history)))
                         (and (null (benedict-recovery-unknown-tool-calls probe source))
                              (null (benedict-recovery-unknown-operations probe source))))))
        (signal 'benedict-store-choice-required (list tips)))
      selected)))

(cl-defun benedict-store-resume-session (id &key directory tip model tools system-prompt setup prepare cleanup)
  "Return the live session for ID, or continue its selected history under DIRECTORY.
A live session is returned unchanged before examining TIP or configuration.
Otherwise TIP explicitly chooses a validated position.  Without TIP, require
one sealed tip with no unknown calls or operations; signal
`benedict-store-choice-required' with the tips otherwise, before writing.
MODEL, TOOLS, SYSTEM-PROMPT and SETUP configure today's session, not history.
PREPARE, if non-nil, receives the validated selected transcript read-only before
writing; its return value is ignored.  It is not called for a live session or
before an interruption choice.  SETUP receives the attached session; CLEANUP
receives it on setup failure or close before writer retirement.  Failures
unwind the writer and session hooks and properties.  Signal `benedict-store-error'
for invalid histories or ownership, and propagate configuration conditions."
  (let* ((key (benedict-store--session-key directory id))
         (live (gethash key benedict-store--live)))
    (or live
        (let* ((selected (benedict-store-select-tip id (car key) tip))
               (history (benedict-store-load id :directory (car key) :tip selected)))
          (when prepare (funcall prepare history))
          (let ((current (benedict-session-create :transcript history :model model :tools tools
                                                  :system-prompt system-prompt)))
            (benedict-store--start-session (benedict-store-continue selected)
                                           (benedict-session-model current)
                                           tools system-prompt setup cleanup))))))

(defun benedict-store-close-session (session)
  "Seal and detach idle SESSION if it still owns its live writer; return SESSION.
A stale or already closed session is unchanged.  Run its one-shot cleanup before
sealing; sealing is attempted even if cleanup exits nonlocally.  Signal `benedict-store-error'
if the session is busy, has queued input, or its writer no longer matches its
registration; propagate cleanup conditions."
  (let* ((key (benedict-session-get session :benedict-store-live-key))
         (owner (and key (gethash key benedict-store--live))))
    (when (eq session owner)
      (unless (and (eq (benedict-session-state session) 'idle)
                   (null (benedict-session-run session))
                   (not (benedict-session-queued-p session)))
        (signal 'benedict-store-error (list "Session is busy or has queued input" session)))
      (let ((store (benedict-store-for-session session)))
        (unless (and (benedict-store-p store)
                     (eq store (benedict-session-get session :benedict-store-live-writer))
                     (equal key (benedict-store--session-key
                                 (file-name-directory (directory-file-name (benedict-store-file store)))
                                 (benedict-store-session-id store)))
                     (eq (benedict-store-transcript store) (benedict-session-transcript session)))
          (signal 'benedict-store-error (list "Session writer ownership changed" session)))
        (unwind-protect
            (unwind-protect
                (benedict-store--cleanup-session session)
              (benedict-store-verify-publication session)
              (benedict-store-close store (benedict-session-head session)))
          (unless (eq (benedict-store-state store) 'active)
            (benedict-store-detach session)
            (when (eq session (gethash key benedict-store--live))
              (remhash key benedict-store--live)
              (dolist (function (copy-sequence benedict-store--retired-functions))
                (condition-case err
                    (funcall function session)
                  ((error quit)
                   (message "Store retirement observer failed: %s"
                            (error-message-string err)))))))))))
  session)

(provide 'benedict-store)

;;; benedict-store.el ends here
