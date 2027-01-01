;;; benedict-files.el --- Structured file tools  -*- lexical-binding: t; -*-

;; Author: Scott Trinh <scott@scotttrinh.com>
;; Version: 0.1.0
;; Package-Requires: ((emacs "29.1") (benedict "0.1.0") (benedict-project "0.1.0"))
;; Keywords: tools, files, ai
;; URL: https://github.com/scotttrinh/benedict

;;; Commentary:
;; Reviewable file operations guarded by identities of exact disk bytes.

;;; Code:
(require 'cl-lib)
(require 'subr-x)
(require 'json)
(require 'benedict)
(require 'benedict-tool)
(require 'benedict-project)

(define-error 'benedict-files-error "Benedict file error" 'benedict-error)
(define-error 'benedict-files-stale "Benedict file content is stale" 'benedict-files-error)
(define-error 'benedict-files-dirty-buffer "Benedict file has an unsaved visiting buffer" 'benedict-files-error)
(define-error 'benedict-files-ambiguous "Benedict edit anchor is ambiguous" 'benedict-files-error)

(defcustom benedict-files-ripgrep-executable "rg"
  "Ripgrep executable used for search, or nil to use Emacs regexps."
  :type '(choice (const :tag "Emacs regexp" nil) string) :group 'benedict)

(defcustom benedict-files-max-read-characters 20000 "Maximum characters returned by one file read." :type 'integer :group 'benedict)
(defcustom benedict-files-max-search-results 100 "Maximum matches returned by one file search." :type 'integer :group 'benedict)
(defcustom benedict-files-max-search-file-size 1000000 "Maximum bytes considered from a file or visiting buffer." :type 'integer :group 'benedict)
(defcustom benedict-files-max-search-files 1000 "Maximum regular files visited by one search." :type 'integer :group 'benedict)
(defcustom benedict-files-max-search-match-characters 1000 "Maximum characters returned for one matching line." :type 'integer :group 'benedict)
(defcustom benedict-files-max-search-output-characters 20000 "Maximum total matching-line characters returned." :type 'integer :group 'benedict)
(defcustom benedict-files-max-diff-characters 20000 "Maximum characters returned in a localized diff." :type 'integer :group 'benedict)

(defconst benedict-files-min-diff-characters 16
  "Smallest diff budget that can show old/new text and a truncation marker.")

(defvar benedict-files--before-write-function nil
  "Internal test seam called after preparation and before the final checks.")

(defvar benedict-files--before-commit-guard nil
  "Dynamically bound instruction guard for a structured mutation.")

(defvar benedict-files--after-search-preflight-function nil
  "Internal test seam called after search size preflight and before source read.")

(defvar benedict-files--before-refresh-function nil
  "Internal test seam called after a write and before visitor refresh.")

(defun benedict-files--path (path)
  "Canonicalize PATH once, or signal `benedict-files-error'.
Relative PATHs are resolved from the current session's `:benedict-project-root'
when available; otherwise PATH must be absolute.  Existing aliases and missing
targets through their nearest existing ancestor, including dangling final
symlinks, are resolved by `file-truename'."
  (unless (stringp path)
    (signal 'benedict-files-error (list "Path must be a string" path)))
  (let* ((root (and benedict-current-session
                    (benedict-session-get benedict-current-session
                                          :benedict-project-root)))
         (resolved (cond
                    ((file-name-absolute-p path) path)
                    ((and (stringp root) (file-name-absolute-p root))
                     (expand-file-name path root))
                    (t (signal 'benedict-files-error
                               (list "Path must be absolute" path))))))
    (condition-case error (file-truename (expand-file-name resolved))
      (file-error (signal 'benedict-files-error (list (error-message-string error) path))))))

(defun benedict-files--identity (bytes)
  "Return a SHA-256 identity for exact unibyte BYTES."
  (secure-hash 'sha256 bytes))

(defun benedict-files--disk-bytes (path)
  "Return PATH exact bytes, nil if missing, or signal benedict-files-error."
  (condition-case error
      (when (file-exists-p path)
        (unless (file-regular-p path)
          (signal 'benedict-files-error (list "Path is not a regular file" path)))
        (with-temp-buffer
          (set-buffer-multibyte nil)
          (insert-file-contents-literally path)
          (buffer-string)))
    (file-error (signal 'benedict-files-error
                        (list (error-message-string error) path)))
    (coding-system-error
     (signal 'benedict-files-error (list (format "%S" error) path)))))

(defun benedict-files--disk-identity (path)
  "Return PATH exact byte identity or missing.
Signal benedict-files-error for an existing non-regular PATH."
  (if-let ((bytes (benedict-files--disk-bytes path)))
      (benedict-files--identity bytes)
    "missing"))

(defun benedict-files--disk-text (path)
  "Return (TEXT CODING BYTES) for PATH, nil if missing.
Signal benedict-files-error for an existing non-regular PATH."
  (when-let ((bytes (benedict-files--disk-bytes path)))
    (pcase-let ((`(,text ,coding) (benedict-files--decode-bytes bytes path)))
      (list text coding bytes))))

(defun benedict-files--decode-bytes (bytes path)
  "Return (TEXT CODING) decoded from the single snapshot BYTES for PATH.
Signal `benedict-files-error' when coding detection or decoding fails."
  (condition-case error
      (let ((coding
             (if (string-empty-p bytes) 'utf-8-unix
               (with-temp-buffer
                 (set-buffer-multibyte nil)
                 (insert bytes)
                 (detect-coding-region (point-min) (point-max) t)))))
        (list (decode-coding-string bytes coding) coding))
    (coding-system-error
     (signal 'benedict-files-error (list (format "%S" error) path)))))

(defun benedict-files--disk-bytes-bounded (path limit)
  "Read at most LIMIT exact bytes from PATH or signal `benedict-files-error'."
  (condition-case error
      (with-temp-buffer
        (set-buffer-multibyte nil)
        (insert-file-contents-literally path nil 0 limit)
        (buffer-string))
    (file-error
     (signal 'benedict-files-error (list (error-message-string error) path)))
    (coding-system-error
     (signal 'benedict-files-error (list (format "%S" error) path)))))

(defun benedict-files--visiting-buffers (path)
  "Return every live buffer visiting canonical PATH, dirty buffers first."
  (sort
   (seq-filter
    (lambda (buffer)
      (when-let ((file (and (buffer-live-p buffer)
                            (buffer-local-value 'buffer-file-name buffer))))
        (condition-case nil
            (or (equal (file-truename file) path)
                (and (file-exists-p file) (file-exists-p path)
                     (file-equal-p file path)))
          (file-error nil))))
    (buffer-list))
   (lambda (a b)
     (and (with-current-buffer a (buffer-modified-p))
          (not (with-current-buffer b (buffer-modified-p)))))))

(defun benedict-files--visiting-buffer (path)
  "Return the preferred buffer visiting canonical PATH.
A dirty visitor takes precedence over clean visitors."
  (car (benedict-files--visiting-buffers path)))

(defun benedict-files--refresh (buffer)
  "Refresh clean visiting BUFFER from disk while preserving point reasonably."
  (condition-case error
      (with-current-buffer buffer
        (let ((position (point)))
          (revert-buffer :ignore-auto :noconfirm :preserve-modes)
          (goto-char (min position (point-max)))))
    (file-error (signal 'benedict-files-error
                        (list (error-message-string error))))
    (coding-system-error
     (signal 'benedict-files-error (list (format "%S" error))))))

(defun benedict-files--source (path)
  "Return (TEXT SOURCE MODIFIED TEXT-ID DISK-ID SIZE) for canonical PATH.
Refresh a clean stale visiting buffer first.  Signal benedict-files-error for
a missing or non-regular file."
  (if-let ((buffer (benedict-files--visiting-buffer path)))
      (let ((disk-id (benedict-files--disk-identity path)))
        (when (equal disk-id "missing")
          (signal 'benedict-files-error (list "File does not exist" path)))
        (with-current-buffer buffer
          (when (and (not (buffer-modified-p))
                     (not (verify-visited-file-modtime buffer)))
            (benedict-files--refresh buffer))
          (let ((text (buffer-substring-no-properties (point-min) (point-max))))
            (list text 'buffer (and (buffer-modified-p) t)
                  (secure-hash 'sha256 text) disk-id (string-bytes text)))))
    (pcase-let ((`(,text ,_coding ,bytes)
                 (or (benedict-files--disk-text path)
                     (signal 'benedict-files-error
                             (list "File does not exist" path)))))
      (list text 'disk nil (secure-hash 'sha256 text)
            (benedict-files--identity bytes) (length bytes)))))

(cl-defun benedict-files-read (path &key start-line end-line
                                    (max-characters benedict-files-max-read-characters))
  "Read an inclusive line range from absolute PATH and return a plist.
The result distinguishes `:identity' (source text SHA-256) from
`:disk-identity' (exact disk-byte SHA-256).  START-LINE defaults to one,
END-LINE defaults to the end of the file, and MAX-CHARACTERS bounds returned
text.

When the selected range exceeds MAX-CHARACTERS, truncate on a line boundary
whenever at least one full line fits, so `:end-line' reports the actual last
line included in `:content' rather than the requested END-LINE.  If even the
first line exceeds MAX-CHARACTERS, slice that single line to MAX-CHARACTERS and
include `:line-truncated' t.  Whenever `:truncated' is non-nil, include
`:next-start-line' set to `(1+ :end-line)' as the continuation cursor (when
`:line-truncated' is t, the remainder of that line is skipped).

Signal `benedict-files-error' for an invalid range, path, or missing file."
  (setq path (benedict-files--path path) start-line (or start-line 1))
  (unless (and (integerp start-line) (> start-line 0)
               (or (null end-line) (and (integerp end-line) (>= end-line start-line)))
               (integerp max-characters) (> max-characters 0))
    (signal 'benedict-files-error (list "Invalid read range or limit")))
  (pcase-let* ((`(,text ,source ,modified ,text-id ,disk-id ,_size)
                 (benedict-files--source path))
               (lines (split-string text "\n" nil))
               (total (length lines))
               (finish (min total (or end-line total)))
               (selected-lines (if (> start-line total) nil
                                 (cl-subseq lines (1- start-line) finish)))
               (truncated nil)
               (line-truncated nil)
               (actual-end finish)
               (content ""))
    (if (null selected-lines)
        (setq content "")
      (let* ((first (car selected-lines))
             (first-len (length first)))
        (if (> first-len max-characters)
            (setq content (substring first 0 max-characters)
                  actual-end start-line
                  truncated t
                  line-truncated t)
          (let ((kept (list first))
                (used first-len)
                (count 1)
                (rest (cdr selected-lines)))
            (while rest
              (let* ((line (car rest))
                     (needed (+ 1 (length line))))
                (if (> (+ used needed) max-characters)
                    (setq truncated t
                          rest nil)
                  (push line kept)
                  (cl-incf used needed)
                  (cl-incf count)
                  (setq rest (cdr rest)))))
            (setq content (string-join (nreverse kept) "\n")
                  actual-end (+ start-line count -1))))))
    (append (list :path path :source source :buffer-modified modified :identity text-id
                  :disk-identity disk-id :start-line start-line :end-line actual-end
                  :total-lines total :truncated truncated)
            (when line-truncated
              (list :line-truncated t))
            (when truncated
              (list :next-start-line (1+ actual-end)))
            (list :content content))))

(defun benedict-files--assert-writable (path expected)
  "Guard canonical PATH using expected disk-byte identity EXPECTED.
Signal benedict-files-dirty-buffer for unsaved text,
benedict-files-stale for disagreement, or benedict-files-error for a bad target."
  (dolist (buffer (benedict-files--visiting-buffers path))
    (when (with-current-buffer buffer (buffer-modified-p))
      (signal 'benedict-files-dirty-buffer
              (list (format "Save or revert the visiting buffer for %s, read again, then retry" path)))))
  (unless (and (stringp expected) (equal expected (benedict-files--disk-identity path)))
    (signal 'benedict-files-stale (list "Disk bytes changed; read again and retry" path))))

(defun benedict-files--change (old new)
  "Return (OFFSET REMOVED INSERTED) for replacing OLD with NEW."
  (let ((prefix 0) (suffix 0) (ol (length old)) (nl (length new)))
    (while (and (< prefix ol) (< prefix nl) (eq (aref old prefix) (aref new prefix)))
      (cl-incf prefix))
    (while (and (< suffix (- ol prefix)) (< suffix (- nl prefix))
                (eq (aref old (- ol suffix 1)) (aref new (- nl suffix 1))))
      (cl-incf suffix))
    (list prefix (substring old prefix (- ol suffix))
          (substring new prefix (- nl suffix)))))

(defun benedict-files--diff (old new path)
  "Return a bounded localized hunk showing OLD changing to NEW at PATH."
  (if (equal old new) ""
    (pcase-let* ((`(,prefix ,old-change ,new-change) (benedict-files--change old new))
                 (core (concat "-" old-change "\n+" new-change))
                 (header (format "--- %s\n+++ %s\n@@ character %d @@\n"
                                 path path prefix))
                 (limit benedict-files-max-diff-characters)
                 (marker "[truncated]")
                 (full (concat header core)))
      (cond
       ((<= (length full) limit) full)
       ((<= (length core) limit) core)
       (t
        (let* ((available (max 0 (- limit (length marker) 3)))
               (old-budget (/ available 2))
               (new-budget (- available old-budget))
               (bounded (concat "-" (substring old-change 0 (min old-budget (length old-change)))
                                "\n+" (substring new-change 0 (min new-budget (length new-change)))
                                marker)))
          (substring bounded 0 (min limit (length bounded)))))))))

(defun benedict-files--apply-edit (text old-text new-text path)
  "Replace unique literal OLD-TEXT in TEXT with NEW-TEXT for PATH.
Signal `benedict-files-ambiguous' unless exactly one anchor occurs, including
overlaps, distinguishing a missing anchor from multiple occurrences."
  (let* ((first (string-search old-text text))
         (second (and first (string-search old-text text (1+ first)))))
    (unless (and first (null second))
      (signal 'benedict-files-ambiguous
              (list (if first "Edit anchor occurs more than once"
                      "Edit anchor was not found")
                    path)))
    (concat (substring text 0 first) new-text
            (substring text (+ first (length old-text))))))

(defun benedict-files-review (invocation)
  "Return a complete private review of structured file INVOCATION.
The plist includes `:target', zero-based character `:offset', exact `:removed'
and `:inserted' strings, and `:diff'.  The diff uses quoted Emacs Lisp strings;
its `\\n' escapes mark newlines, including a final newline when present.
The disk identity and all visiting buffers are checked before edit anchors.
Signal `benedict-files-error', `benedict-files-stale',
`benedict-files-dirty-buffer', or `benedict-files-ambiguous' if it cannot run.
The returned plist contains private file content and is for local review only."
  (let* ((name (benedict-tool-id (benedict-invocation-tool invocation)))
         (path (benedict-files--path (benedict-tool-arg invocation :path)))
         (expected (benedict-tool-arg invocation :expected_identity))
         (content (and (eq name 'write-file) (benedict-tool-arg invocation :content)))
         (anchor (and (eq name 'edit-file) (benedict-tool-arg invocation :old_text)))
         (replacement (and (eq name 'edit-file) (benedict-tool-arg invocation :new_text))))
    (pcase name
      ('write-file
       (unless (stringp content) (signal 'benedict-files-error (list "Invalid content"))))
      ('edit-file
       (unless (and (stringp anchor) (not (string-empty-p anchor)) (stringp replacement))
         (signal 'benedict-files-error (list "Invalid edit"))))
      (_ (signal 'benedict-files-error (list "Not a file mutation"))))
    (benedict-files--validate-diff-limit)
    (benedict-files--assert-writable path expected)
    (let* ((snapshot (benedict-files--disk-text path))
           (old (or (car snapshot) ""))
           (bytes (nth 2 snapshot)))
      (unless (equal expected (if bytes (benedict-files--identity bytes) "missing"))
        (signal 'benedict-files-stale (list "File changed during review")))
      (let ((new (if (eq name 'write-file)
                     content
                   (unless snapshot
                     (signal 'benedict-files-error (list "File does not exist" path)))
                   (benedict-files--apply-edit old anchor replacement path))))
        (benedict-files--validate-encoding new (or (nth 1 snapshot) 'utf-8-unix) path)
        (pcase-let* ((`(,offset ,removed ,inserted) (benedict-files--change old new))
                     (removed (substring-no-properties removed))
                     (inserted (substring-no-properties inserted))
                     (print-length nil) (print-level nil)
                     (print-escape-newlines t) (print-escape-control-characters t)
                     (diff (format "Strings use Emacs Lisp escapes; \\n marks newline.\n--- %S\n+++ %S\n@@ character %d @@\n- %S\n+ %S\n"
                                   path path offset removed inserted)))
          (list :target path :offset offset :removed removed :inserted inserted :diff diff))))))

(defun benedict-files--validate-diff-limit ()
  "Signal `benedict-files-error' when the configured diff budget is unusable."
  (unless (and (integerp benedict-files-max-diff-characters)
               (>= benedict-files-max-diff-characters
                   benedict-files-min-diff-characters))
    (signal 'benedict-files-error
            (list (format "Diff budget must be at least %d characters"
                          benedict-files-min-diff-characters)))))

(defun benedict-files--validate-encoding (content coding path)
  "Ensure CONTENT is exactly representable by CODING for PATH.
Signal `benedict-files-error' without writing when it is not, or when coding
validation signals `coding-system-error'."
  (condition-case error
      (with-temp-buffer
        (insert content)
        (when-let ((position
                    (unencodable-char-position (point-min) (point-max) coding)))
          (signal 'benedict-files-error
                  (list (format "Content at character %d is not representable by %s"
                                position coding)
                        path))))
    (coding-system-error
     (signal 'benedict-files-error (list (format "%S" error) path)))))

(defun benedict-files--write (path content old-text old-bytes coding expected)
  "Write CONTENT to canonical PATH preserving CODING and guarding OLD-BYTES.
Signal benedict-files-dirty-buffer, benedict-files-stale, or
benedict-files-error as documented by benedict-files--assert-writable."
  (benedict-files--assert-writable path expected)
  (benedict-files--validate-encoding content coding path)
  (when benedict-files--before-write-function
    (funcall benedict-files--before-write-function path))
  (when benedict-files--before-commit-guard
    (funcall benedict-files--before-commit-guard path))
  ;; The test seam and all fallible preparation precede these final guards.
  ;; Nothing that consults disk or visitors may occur between the byte compare
  ;; and the committing write.
  (benedict-files--assert-writable path expected)
  (unless (equal old-bytes (benedict-files--disk-bytes path))
    (signal 'benedict-files-stale
            (list "Disk bytes changed immediately before write" path)))
  (condition-case error
      (progn
        (make-directory (file-name-directory path) t)
        (let ((coding-system-for-write coding))
          (write-region content nil path nil 'silent nil
                        (and (equal expected "missing") 'excl))))
    (file-already-exists
     (signal 'benedict-files-stale
             (list "A file appeared during exclusive creation; read again" path)))
    (file-error
     (signal 'benedict-files-error (list (error-message-string error) path)))
    (coding-system-error
     (signal 'benedict-files-error (list (format "%S" error) path))))
  (when benedict-files--before-refresh-function
    (funcall benedict-files--before-refresh-function path))
  (let (dirty-visitors)
    (dolist (buffer (benedict-files--visiting-buffers path))
      (if (with-current-buffer buffer (buffer-modified-p))
          (push (buffer-name buffer) dirty-visitors)
        (benedict-files--refresh buffer)))
    (let* ((new-bytes (or (benedict-files--disk-bytes path)
                          (signal 'benedict-files-error
                                  (list "File disappeared after write" path))))
         (changed (not (equal old-bytes new-bytes))))
      (list :path path :changed changed :changed-paths (and changed (list path))
            :disk-identity (benedict-files--identity new-bytes)
            :dirty-visitors (nreverse dirty-visitors)
            :diff (benedict-files--diff old-text content path)))))

(defun benedict-files-write (path content expected-disk-identity)
  "Write all CONTENT to absolute PATH and return a structured change plist.
EXPECTED-DISK-IDENTITY is from a read, or missing for creation.  Preserve
existing coding and EOL.  Signal benedict-files-error for invalid input,
benedict-files-stale for byte disagreement, or benedict-files-dirty-buffer."
  (setq path (benedict-files--path path))
  (unless (stringp content) (signal 'benedict-files-error (list "Content must be a string")))
  (benedict-files--validate-diff-limit)
  (pcase-let ((`(,old ,coding ,bytes)
               (or (benedict-files--disk-text path) (list "" 'utf-8-unix nil))))
    (benedict-files--write path content old bytes coding expected-disk-identity)))

(defun benedict-files-edit (path old-text new-text expected-disk-identity)
  "Replace unique literal OLD-TEXT in absolute PATH with NEW-TEXT.
Guard disk bytes and preserve coding/EOL.  Signal benedict-files-error for
invalid input, benedict-files-ambiguous unless exactly one anchor occurs
including overlaps, benedict-files-stale for disagreement, or
benedict-files-dirty-buffer for unsaved text."
  (setq path (benedict-files--path path))
  (unless (and (stringp old-text) (not (string-empty-p old-text)) (stringp new-text))
    (signal 'benedict-files-error (list "Edit anchors must be non-empty strings")))
  (benedict-files--validate-diff-limit)
  (benedict-files--assert-writable path expected-disk-identity)
  (pcase-let ((`(,text ,coding ,bytes)
               (or (benedict-files--disk-text path)
                   (signal 'benedict-files-error (list "File does not exist" path)))))
    (let ((new (benedict-files--apply-edit text old-text new-text path)))
      (benedict-files--write path new text bytes coding expected-disk-identity))))

(defun benedict-files--search-files (path limit)
  "Return (FILES TRUNCATED) beneath PATH, stopping actual traversal at LIMIT.
Signal `benedict-files-error' when directory enumeration fails."
  (if (file-regular-p path)
      (list (list path) nil)
    (let ((stack (list path))
          (seen (make-hash-table :test #'equal))
          files truncated)
      (condition-case error
          (catch 'done
            (while stack
              (let* ((directory (pop stack))
                     (canonical (file-truename directory)))
                (unless (gethash canonical seen)
                  (puthash canonical t seen)
                  (dolist (entry (directory-files
                                  directory t directory-files-no-dot-files-regexp))
                    (cond
                     ((file-directory-p entry) (push entry stack))
                     ((file-regular-p entry)
                      (if (>= (length files) limit)
                          (progn (setq truncated t) (throw 'done nil))
                        (push entry files)))))))))
        (file-error
         (signal 'benedict-files-error
                 (list (error-message-string error) path))))
      (list (nreverse files) truncated))))

(defun benedict-files--search-source-size (path)
  "Return PATH source byte extent without copying its contents.
Use a visiting buffer's byte extent when present.  Signal
`benedict-files-error' when file metadata cannot be read."
  (if-let ((buffer (seq-find
                    (lambda (candidate)
                      (with-current-buffer candidate (buffer-modified-p)))
                    (benedict-files--visiting-buffers path))))
      (with-current-buffer buffer
        (save-restriction
          (widen)
          (if-let ((end (position-bytes (point-max)))
                   (start (position-bytes (point-min))))
              (- end start)
            (buffer-size))))
    (condition-case error
        (if-let ((attributes (file-attributes path)))
            (file-attribute-size attributes)
          (signal 'benedict-files-error
                  (list "File disappeared before search preflight" path)))
      (file-error
       (signal 'benedict-files-error (list (error-message-string error) path))))))

(defun benedict-files--search-source (path max-bytes)
  "Return (TEXT SOURCE MODIFIED SIZE) for PATH within MAX-BYTES, else nil.
Dirty visiting text is copied only after its byte extent passes the bound.
Disk input is acquired once with a MAX-BYTES+1 literal read, then decoded from
that exact bounded snapshot."
  (if-let ((buffer (seq-find
                    (lambda (candidate)
                      (with-current-buffer candidate (buffer-modified-p)))
                    (benedict-files--visiting-buffers path))))
      (with-current-buffer buffer
        (save-restriction
          (widen)
          (let ((size (if-let ((end (position-bytes (point-max)))
                               (start (position-bytes (point-min))))
                          (- end start)
                        (buffer-size))))
            (when (<= size max-bytes)
              (list (buffer-substring-no-properties (point-min) (point-max))
                    'buffer t size)))))
    (let ((bytes (benedict-files--disk-bytes-bounded path (1+ max-bytes))))
      (when (<= (length bytes) max-bytes)
        (pcase-let ((`(,text ,_coding) (benedict-files--decode-bytes bytes path)))
          (list text 'disk nil (length bytes)))))))

(defun benedict-files--ripgrep-files (executable path limit)
  "Use EXECUTABLE to enumerate at most LIMIT files beneath PATH.
Return the files and a cutoff flag, stopping when a further file is observed."
  (if (file-regular-p path)
      (list (list path) nil)
    (let ((pending "") files cut process
          (stderr (generate-new-buffer " *benedict-rg-errors*")))
      (unwind-protect
          (progn
            (setq process
                  (make-process
                   :name "benedict-rg-files" :buffer nil :stderr stderr :noquery t
                   :coding 'utf-8-unix :connection-type 'pipe
                   :command (list executable "--no-config" "--files" "--null"
                                  "--no-require-git" "--" path)
                   :filter (lambda (proc chunk)
                             (setq pending (concat pending chunk))
                             (while (and (not cut) (string-match "\0" pending))
                               (let ((file (substring pending 0 (match-beginning 0))))
                                 (setq pending (substring pending (match-end 0)))
                                 (if (>= (length files) limit)
                                     (progn (setq cut t) (delete-process proc))
                                   (push file files)))))))
            (while (process-live-p process) (accept-process-output process 0.05))
            (unless (or cut (memq (process-exit-status process) '(0 1)))
              (signal 'benedict-files-error
                      (list "Ripgrep file enumeration failed"
                            (with-current-buffer stderr (buffer-string)))))
            (list (nreverse files) cut))
        (when (and process (process-live-p process)) (delete-process process))
        (kill-buffer stderr)))))

(defun benedict-files--ripgrep-matches (executable pattern text max-file-size max-lines)
  "Use EXECUTABLE to find PATTERN in TEXT bounded by MAX-FILE-SIZE.
Return at most MAX-LINES matching-line events.  Signal `benedict-files-error'
on search failure."
  (let ((output (generate-new-buffer " *benedict-rg-output*")))
    (unwind-protect
        (with-temp-buffer
          (insert text)
          (let* ((coding-system-for-write 'utf-8-unix)
                 (coding-system-for-read 'utf-8-unix)
                 (status (call-process-region
                          (point-min) (point-max) executable nil (list output t) nil
                          "--no-config" "--json" "--max-filesize"
                          (number-to-string max-file-size) "--max-count"
                          (number-to-string max-lines) "--" pattern "-")))
            (unless (memq status '(0 1))
              (signal 'benedict-files-error
                      (list "Ripgrep search failed"
                            (with-current-buffer output (buffer-string)))))
            (with-current-buffer output
              (goto-char (point-min))
              (let (events)
                (while (not (eobp))
                  (let ((event (json-parse-string
                                (buffer-substring-no-properties
                                 (line-beginning-position) (line-end-position))
                                :object-type 'plist :array-type 'list)))
                    (when (equal (plist-get event :type) "match")
                      (push (plist-get event :data) events)))
                  (forward-line 1))
                (nreverse events)))))
      (kill-buffer output))))

(defun benedict-files--ripgrep-dirty-files (path)
  "Return canonical paths of dirty visitors inside PATH."
  (let (files)
    (dolist (buffer (buffer-list))
      (with-current-buffer buffer
        (when (and buffer-file-name (buffer-modified-p))
          (condition-case nil
              (let ((file (file-truename buffer-file-name)))
                (when (or (equal path file)
                          (and (file-directory-p path) (file-in-directory-p file path)))
                  (cl-pushnew file files :test #'equal)))
            (file-error nil)))))
    (nreverse files)))

(cl-defun benedict-files-search
    (path pattern &key (max-results benedict-files-max-search-results)
          (max-file-size benedict-files-max-search-file-size)
          (max-files benedict-files-max-search-files)
          (max-match-characters benedict-files-max-search-match-characters)
          (max-output-characters benedict-files-max-search-output-characters))
  "Search existing PATH for regexp PATTERN with complete bounds.
PATH defaults to the session project root, then `default-directory'.  Ripgrep
syntax is used when available; otherwise use Emacs regexp syntax.  All buffers
obey MAX-FILE-SIZE.  MAX-FILES, MAX-RESULTS, MAX-MATCH-CHARACTERS, and
MAX-OUTPUT-CHARACTERS bound files, matches, each line, and total text.
Ripgrep searches omit new unsaved files whose ignore status cannot be checked,
reporting `unverified-buffer' in `:truncation-reasons'.
Signal `benedict-files-error' for invalid input, failed search, or missing PATH."
  (setq path (benedict-files--path
              (or path (benedict-session-get benedict-current-session :benedict-project-root)
                  default-directory)))
  (condition-case error
      (progn
        (unless (file-exists-p path)
          (signal 'benedict-files-error (list "Search path does not exist" path)))
        (unless (or (file-regular-p path) (file-directory-p path))
          (signal 'benedict-files-error
                  (list "Search path is not a file or directory" path))))
    (file-error
     (signal 'benedict-files-error (list (error-message-string error) path))))
  (unless (and (stringp pattern)
               (seq-every-p (lambda (n) (and (integerp n) (> n 0)))
                            (list max-results max-file-size max-files
                                  max-match-characters max-output-characters)))
    (signal 'benedict-files-error (list "Invalid search arguments")))
  (let ((rg (and benedict-files-ripgrep-executable
                 (executable-find benedict-files-ripgrep-executable))))
    (if rg
        (benedict-files--ripgrep-matches rg pattern "" max-file-size 1)
      (condition-case error (string-match-p pattern "")
        (invalid-regexp (signal 'benedict-files-error (list (error-message-string error))))))
    (pcase-let* ((`(,files ,files-cut)
                  (if rg (benedict-files--ripgrep-files rg path max-files)
                    (benedict-files--search-files path max-files)))
                 (reasons (and files-cut '(files)))
                 (matches nil) (output-size 0) (visited 0) (skipped-large 0))
      (when rg
        (dolist (file (benedict-files--ripgrep-dirty-files path))
          (unless (file-exists-p file)
            (cl-pushnew 'unverified-buffer reasons))))
      (cl-labels
          ((record (file line column text source modified)
             (when (>= (length matches) max-results)
               (cl-pushnew 'matches reasons)
               (throw 'full nil))
             (let* ((cut (> (length text) max-match-characters))
                    (shown (if cut (substring text 0 max-match-characters) text)))
               (when cut (cl-pushnew 'match-characters reasons))
               (when (> (+ output-size (length shown)) max-output-characters)
                 (cl-pushnew 'output-characters reasons)
                 (throw 'full nil))
               (cl-incf output-size (length shown))
               (push (list :path file :line line :column column :text shown
                           :text-truncated cut :source source :buffer-modified modified)
                     matches))))
        (catch 'full
          (dolist (file files)
            (cl-incf visited)
            (let ((file (benedict-files--path file)))
              (if (> (benedict-files--search-source-size file) max-file-size)
                  (cl-incf skipped-large)
                (when benedict-files--after-search-preflight-function
                  (funcall benedict-files--after-search-preflight-function file))
                (if-let ((snapshot (benedict-files--search-source file max-file-size)))
                    (pcase-let ((`(,text ,source ,modified ,_size) snapshot))
                      (if rg
                          (dolist (event (benedict-files--ripgrep-matches
                                          rg pattern text max-file-size
                                          (1+ (- max-results (length matches)))))
                            (let* ((line (plist-get (plist-get event :lines) :text))
                                   (line (string-remove-suffix "\n" line))
                                   (bytes (encode-coding-string line 'utf-8-unix)))
                              (dolist (submatch (plist-get event :submatches))
                                (record file (plist-get event :line_number)
                                        (length (decode-coding-string
                                                 (substring bytes 0 (plist-get submatch :start))
                                                 'utf-8-unix))
                                        line source modified))))
                        (with-temp-buffer
                          (insert text)
                          (goto-char (point-min))
                          (let (done)
                            (while (and (not done) (re-search-forward pattern nil t))
                              (let ((position (match-beginning 0))
                                    (empty (= (match-beginning 0) (match-end 0))))
                                (save-excursion
                                  (goto-char position)
                                  (record file (line-number-at-pos position)
                                          (- position (line-beginning-position))
                                          (buffer-substring-no-properties
                                           (line-beginning-position) (line-end-position))
                                          source modified))
                                (when empty
                                  (if (eobp) (setq done t) (forward-char 1)))))))))
                  (cl-incf skipped-large)))))))
      (when (> skipped-large 0) (cl-pushnew 'file-size reasons))
      (setq matches (nreverse matches))
      (list :path path :pattern pattern :matches matches :count (length matches)
            :files-visited visited :files-skipped-large skipped-large
            :output-characters output-size :truncated (and reasons t)
            :truncation-reasons (nreverse reasons)))))

(defun benedict-files--compact-search-result (result)
  "Return search RESULT as a compact plist grouped by file for tool output.
Group matches under `:files', where each entry carries `:path', optional
`:source' (when not `disk'), optional `:buffer-modified' (when non-nil), and
`:matches' of compact match plists.  Each match plist carries `:line',
optional `:column' (when greater than zero), `:text', and optional
`:text-truncated' (when non-nil).  Top-level `:files-skipped-large' is included
only when greater than zero; `:truncated' and `:truncation-reasons' are
included only when truncated."
  (let ((by-file (make-hash-table :test #'equal))
        (order nil))
    (dolist (match (plist-get result :matches))
      (let* ((file (plist-get match :path))
             (source (plist-get match :source))
             (modified (plist-get match :buffer-modified))
             (column (plist-get match :column))
             (text-truncated (plist-get match :text-truncated))
             (item (append (list :line (plist-get match :line))
                           (when (and (integerp column) (> column 0))
                             (list :column column))
                           (list :text (plist-get match :text))
                           (when text-truncated
                             (list :text-truncated t))))
             (entry (gethash file by-file)))
        (if entry
            (push item (nth 3 entry))
          (push file order)
          (puthash file (list file source modified (list item)) by-file))))
    (let ((files (mapcar (lambda (file)
                           (pcase-let ((`(,path ,source ,modified ,rev-matches)
                                        (gethash file by-file)))
                             (append (list :path path)
                                     (when (and source (not (eq source 'disk)))
                                       (list :source source))
                                     (when modified
                                       (list :buffer-modified t))
                                     (list :matches (nreverse rev-matches)))))
                         (nreverse order)))
          (skipped (or (plist-get result :files-skipped-large) 0))
          (truncated (plist-get result :truncated)))
      (append (list :path (plist-get result :path)
                    :pattern (plist-get result :pattern)
                    :count (plist-get result :count)
                    :files-visited (plist-get result :files-visited))
              (when (> skipped 0)
                (list :files-skipped-large skipped))
              (when truncated
                (list :truncated t
                      :truncation-reasons (plist-get result :truncation-reasons)))
              (list :files files)))))

(defun benedict-files--tool-result (thunk &optional formatter)
  "Call THUNK and return structured metadata, converting every signal.
When FORMATTER is non-nil, call it with the returned value to produce the
serialized `:content' string (used directly if it returns a string, otherwise
encoded with `prin1-to-string'); `:meta' always retains the raw value."
  (condition-case error
      (let* ((value (funcall thunk))
             (formatted (if formatter (funcall formatter value) value))
             (content (if (stringp formatted)
                          formatted
                        (prin1-to-string formatted))))
        (benedict-tool-result :content content :meta value))
    (error (benedict-tool-result-error (error-message-string error)
                                       (list :condition (car error))))))

(defun benedict-files--access-result (thunk &optional formatter)
  "Call THUNK and register its successful structured access with the session.
Pass optional FORMATTER through to `benedict-files--tool-result'."
  (benedict-files--tool-result
   (lambda ()
     (let ((result (funcall thunk)))
       (benedict-project-record-access benedict-current-session
                                       (plist-get result :path))
       result))
   formatter))

(defun benedict-files--mutation-result (path thunk)
  "Check PATH's request instructions, then call THUNK with its canonical target."
  (condition-case error
      (let* ((canonical (benedict-files--path path))
             (tag (make-symbol "instruction-mismatch"))
             (guard (lambda (target)
                      (when-let* ((reconsider
                                   (benedict-project-check-mutation
                                    benedict-current-session target)))
                        (throw tag (benedict-tool-result-error
                                    (prin1-to-string reconsider) reconsider))))))
        (catch tag
          (funcall guard canonical)
          (let ((benedict-files--before-commit-guard guard))
            (benedict-files--tool-result (lambda () (funcall thunk canonical))))))
    (error (benedict-tool-result-error (error-message-string error)
                                       (list :condition (car error))))))

(defun benedict-files--json-string-p (string)
  "Return non-nil if STRING can be serialized by `json-serialize'."
  (and (stringp string)
       (condition-case nil
           (progn (json-serialize (list :s string) :false-object :false) t)
         (error nil))))

(defun benedict-files--format-read-result (result)
  "Serialize read RESULT as a single-line metadata header and verbatim content.
Emit a one-line `prin1' plist of every metadata field except `:content' (with
newlines and control characters escaped and integers printed in decimal),
followed by \"\\n---\\n\" and the raw `:content' string without escaping or
prefixes.  When the formatted string cannot be serialized by `json-serialize'
\(for example, binary or undecodable raw bytes in `:path' or `:content',
whether unibyte or multibyte), fall back to `prin1-to-string' of the entire
RESULT plist so subsequent provider requests remain serializable."
  (let ((content (or (plist-get result :content) ""))
        (pairs nil))
    (cl-loop for (key value) on result by #'cddr
             unless (eq key :content)
             do (progn (push key pairs) (push value pairs)))
    (let* ((print-length nil)
           (print-level nil)
           (print-circle nil)
           (print-quoted t)
           (print-gensym nil)
           (print-integers-as-characters nil)
           (print-escape-newlines t)
           (print-escape-control-characters t)
           (print-escape-nonascii nil)
           (print-escape-multibyte nil)
           (print-continuous-numbering nil)
           (formatted (concat (prin1-to-string (nreverse pairs)) "\n---\n" content)))
      (if (benedict-files--json-string-p formatted)
          formatted
        (let ((print-escape-nonascii t) (print-escape-multibyte t))
          (prin1-to-string result))))))

(benedict-deftool read-file :label "Read file"
  :description "Read a file or line range (absolute or relative to the project root). Returns a one-line metadata plist header (source-text and exact disk-byte identities, unsaved-buffer status, line range, and truncation), a `---' separator line, and the file content verbatim (no escaping or prefixes)."
  :parameters '((path :type string :required t) (start_line :type integer) (end_line :type integer) (max_characters :type integer))
  :sync t :handler (lambda (i) (benedict-files--access-result (lambda () (benedict-files-read (benedict-tool-arg i :path) :start-line (benedict-tool-arg i :start_line) :end-line (benedict-tool-arg i :end_line) :max-characters (or (benedict-tool-arg i :max_characters) benedict-files-max-read-characters))) #'benedict-files--format-read-result)))
(benedict-deftool write-file :label "Write file"
  :description "Replace a file (absolute or project-root-relative path) preserving coding/EOL. Requires disk_identity or missing; refuses unsaved buffers. If the identity is stale, read the file again and reconsider the change before retrying."
  :parameters '((path :type string :required t) (content :type string :required t) (expected_identity :type string :required t))
  :sync t :handler (lambda (i) (benedict-files--mutation-result (benedict-tool-arg i :path) (lambda (path) (benedict-files-write path (benedict-tool-arg i :content) (benedict-tool-arg i :expected_identity))))))
(benedict-deftool edit-file :label "Edit file"
  :description "Replace one unique literal anchor (absolute or project-root-relative path) preserving coding/EOL. Requires disk_identity and returns changed paths and localized diff. If the identity is stale, read the file again and reconsider the edit before retrying."
  :parameters '((path :type string :required t) (old_text :type string :required t) (new_text :type string :required t) (expected_identity :type string :required t))
  :sync t :handler (lambda (i) (benedict-files--mutation-result (benedict-tool-arg i :path) (lambda (path) (benedict-files-edit path (benedict-tool-arg i :old_text) (benedict-tool-arg i :new_text) (benedict-tool-arg i :expected_identity))))))
(benedict-deftool search :label "Search files"
  :description "Search files with ripgrep regexp syntax (or Emacs regexp if ripgrep is unavailable). Optional path accepts a file or directory, absolute or relative to the project root (defaults to the project root). Returns bounded matches grouped by file, including unsaved buffers."
  :parameters '((path :type string) (pattern :type string :required t) (max_results :type integer) (max_file_size :type integer) (max_files :type integer) (max_match_characters :type integer) (max_output_characters :type integer))
  :sync t :handler (lambda (i) (benedict-files--access-result (lambda () (benedict-files-search (benedict-tool-arg i :path) (benedict-tool-arg i :pattern) :max-results (or (benedict-tool-arg i :max_results) benedict-files-max-search-results) :max-file-size (or (benedict-tool-arg i :max_file_size) benedict-files-max-search-file-size) :max-files (or (benedict-tool-arg i :max_files) benedict-files-max-search-files) :max-match-characters (or (benedict-tool-arg i :max_match_characters) benedict-files-max-search-match-characters) :max-output-characters (or (benedict-tool-arg i :max_output_characters) benedict-files-max-search-output-characters))) #'benedict-files--compact-search-result)))

(provide 'benedict-files)
;;; benedict-files.el ends here
