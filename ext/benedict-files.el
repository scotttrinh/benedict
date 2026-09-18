;;; benedict-files.el --- Structured file tools  -*- lexical-binding: t; -*-

;; Author: Scott Trinh <scott@scotttrinh.com>
;; Version: 0.1.0
;; Package-Requires: ((emacs "29.1") (benedict "0.1.0"))
;; Keywords: tools, files, ai

;;; Commentary:
;; Reviewable file operations with explicit content identities and one buffer/
;; disk contract.  Reads prefer a visiting buffer and say when it is modified;
;; writes operate on disk and refuse to cross unsaved visiting-buffer changes.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'benedict)
(require 'benedict-tool)

(define-error 'benedict-files-error "Benedict file error" 'benedict-error)
(define-error 'benedict-files-stale "Benedict file content is stale" 'benedict-files-error)
(define-error 'benedict-files-dirty-buffer "Benedict file has an unsaved visiting buffer" 'benedict-files-error)
(define-error 'benedict-files-ambiguous "Benedict edit anchor is ambiguous" 'benedict-files-error)

(defcustom benedict-files-max-read-characters 20000
  "Maximum characters returned by one `benedict-files-read' call."
  :type 'integer :group 'benedict)

(defcustom benedict-files-max-search-results 100
  "Maximum matches returned by one `benedict-files-search' call."
  :type 'integer :group 'benedict)

(defcustom benedict-files-max-search-file-size 1000000
  "Maximum byte size of a disk file considered by `benedict-files-search'."
  :type 'integer :group 'benedict)

(defcustom benedict-files-max-diff-characters 20000
  "Maximum characters returned in a file mutation's textual diff."
  :type 'integer :group 'benedict)

(defun benedict-files--path (path)
  "Return PATH expanded and absolute, or signal `benedict-files-error'."
  (unless (and (stringp path) (file-name-absolute-p path))
    (signal 'benedict-files-error (list "Path must be absolute" path)))
  (expand-file-name path))

(defun benedict-files--identity (content)
  "Return the stable content identity for CONTENT."
  (secure-hash 'sha256 content))

(defun benedict-files--disk-content (path)
  "Return PATH's decoded disk content, or nil when PATH does not exist."
  (when (file-exists-p path)
    (unless (file-regular-p path)
      (signal 'benedict-files-error (list "Path is not a regular file" path)))
    (with-temp-buffer
      (insert-file-contents path)
      (buffer-string))))

(defun benedict-files--disk-identity (path)
  "Return PATH's disk identity, using `missing' when absent."
  (if-let ((content (benedict-files--disk-content path)))
      (benedict-files--identity content)
    "missing"))

(defun benedict-files--source (path)
  "Return (CONTENT SOURCE MODIFIED) for PATH under the read contract."
  (if-let ((buffer (find-buffer-visiting path)))
      (with-current-buffer buffer
        (list (buffer-substring-no-properties (point-min) (point-max))
              'buffer (and (buffer-modified-p) t)))
    (let ((content (benedict-files--disk-content path)))
      (unless content
        (signal 'benedict-files-error (list "File does not exist" path)))
      (list content 'disk nil))))

(cl-defun benedict-files-read (path &key start-line end-line
                                    (max-characters benedict-files-max-read-characters))
  "Read an inclusive line range from absolute PATH and return a result plist.

START-LINE defaults to 1 and END-LINE defaults to the end of the file.  At
most MAX-CHARACTERS are returned.  The result reports whether content came
from disk or a visiting buffer, whether that buffer had unsaved changes, the
identity of the exact source content, and whether the requested text was
truncated.  Signal `benedict-files-error' for invalid input or a missing file."
  (setq path (benedict-files--path path)
        start-line (or start-line 1))
  (unless (and (integerp start-line) (> start-line 0)
               (or (null end-line) (and (integerp end-line) (>= end-line start-line)))
               (integerp max-characters) (> max-characters 0))
    (signal 'benedict-files-error (list "Invalid read range or limit")))
  (pcase-let* ((`(,content ,source ,modified) (benedict-files--source path))
               (identity (benedict-files--identity content))
               (lines (split-string content "\n" nil))
               (total (length lines))
               (finish (min total (or end-line total)))
               (selected (if (> start-line total) ""
                           (string-join (cl-subseq lines (1- start-line) finish) "\n")))
               (truncated (> (length selected) max-characters)))
    (list :path path :source source :buffer-modified modified
          :identity identity :start-line start-line :end-line finish
          :total-lines total :truncated truncated
          :content (if truncated (substring selected 0 max-characters) selected))))

(defun benedict-files--assert-writable (path expected-identity)
  "Refuse unsafe writes to PATH and verify EXPECTED-IDENTITY against disk."
  (when-let ((buffer (find-buffer-visiting path)))
    (when (buffer-modified-p buffer)
      (signal 'benedict-files-dirty-buffer
              (list (format "Save or revert the visiting buffer for %s, then retry" path)))))
  (unless (and (stringp expected-identity)
               (equal expected-identity (benedict-files--disk-identity path)))
    (signal 'benedict-files-stale
            (list "Disk content changed; read the file again and retry" path))))

(defun benedict-files--diff (old new path)
  "Return a bounded unified-style diff from OLD to NEW for PATH."
  (if (equal old new) ""
    (let ((old-lines (split-string old "\n" nil))
          (new-lines (split-string new "\n" nil)))
      (let ((diff (concat "--- " path "\n+++ " path "\n"
                          (mapconcat (lambda (line) (concat "-" line)) old-lines "\n") "\n"
                          (mapconcat (lambda (line) (concat "+" line)) new-lines "\n"))))
        (if (> (length diff) benedict-files-max-diff-characters)
            (concat (substring diff 0 benedict-files-max-diff-characters)
                    (format "\n[diff truncated: %d of %d characters shown]"
                            benedict-files-max-diff-characters (length diff)))
          diff)))))

(defun benedict-files--write (path content old expected-identity)
  "Write CONTENT to PATH after comparing OLD with EXPECTED-IDENTITY."
  (benedict-files--assert-writable path expected-identity)
  ;; Re-read immediately before mutation.  This second check narrows the race
  ;; between constructing an edit and applying it.
  (unless (equal old (or (benedict-files--disk-content path) ""))
    (signal 'benedict-files-stale
            (list "Disk content changed immediately before write" path)))
  (make-directory (file-name-directory path) t)
  (write-region content nil path nil 'silent)
  (when-let ((buffer (find-buffer-visiting path)))
    (with-current-buffer buffer
      (let ((position (point)))
        (revert-buffer :ignore-auto :noconfirm :preserve-modes)
        (goto-char (min position (point-max))))))
  (list :path path :changed (not (equal old content))
        :changed-paths (if (equal old content) nil (list path))
        :identity (benedict-files--identity content)
        :diff (benedict-files--diff old content path)))

(defun benedict-files-write (path content expected-identity)
  "Write all of CONTENT to absolute PATH and return a structured change plist.

EXPECTED-IDENTITY must equal the current disk SHA-256 identity, or the string
`missing' for a new file.  Signal `benedict-files-stale' on disagreement and
`benedict-files-dirty-buffer' when PATH has unsaved buffer edits.  Successful
writes refresh a clean visiting buffer and preserve its point when possible."
  (setq path (benedict-files--path path))
  (unless (stringp content)
    (signal 'benedict-files-error (list "Content must be a string")))
  (let ((old (or (benedict-files--disk-content path) "")))
    (benedict-files--write path content old expected-identity)))

(defun benedict-files-edit (path old-text new-text expected-identity)
  "Replace one literal OLD-TEXT in absolute PATH and return a change plist.

NEW-TEXT is the replacement.  EXPECTED-IDENTITY must match disk.  Signal
`benedict-files-ambiguous' unless OLD-TEXT occurs exactly once; signal
`benedict-files-stale' if disk changed, without modifying PATH."
  (setq path (benedict-files--path path))
  (unless (and (stringp old-text) (not (string-empty-p old-text)) (stringp new-text))
    (signal 'benedict-files-error (list "Edit anchors must be non-empty strings")))
  (benedict-files--assert-writable path expected-identity)
  (let* ((content (or (benedict-files--disk-content path)
                      (signal 'benedict-files-error (list "File does not exist" path))))
         (first (string-search old-text content))
         (second (and first (string-search old-text content (+ first (length old-text))))))
    (unless (and first (null second))
      (signal 'benedict-files-ambiguous
              (list (if first "Edit anchor occurs more than once"
                      "Edit anchor was not found") path)))
    (benedict-files--write
     path (concat (substring content 0 first) new-text
                  (substring content (+ first (length old-text))))
     content expected-identity)))

(cl-defun benedict-files-search (path pattern &key
                                      (max-results benedict-files-max-search-results)
                                      (max-file-size benedict-files-max-search-file-size))
  "Search absolute file or directory PATH for regexp PATTERN.

Return a plist containing bounded match plists with explicit file, line,
column, text, source, and unsaved-buffer status.  Files larger than
MAX-FILE-SIZE bytes are skipped unless a visiting buffer supplies the text.
Stop after MAX-RESULTS and report truncation.  Signal `benedict-files-error'
for invalid arguments."
  (setq path (benedict-files--path path))
  (unless (and (stringp pattern) (integerp max-results) (> max-results 0)
               (integerp max-file-size) (> max-file-size 0))
    (signal 'benedict-files-error (list "Invalid search arguments")))
  (condition-case error (string-match-p pattern "")
    (invalid-regexp (signal 'benedict-files-error (list (error-message-string error)))))
  (let ((files (if (file-directory-p path)
                   (directory-files-recursively path "." nil nil t)
                 (list path)))
        matches truncated)
    (catch 'full
      (dolist (file files)
        (when (and (file-regular-p file)
                   (or (find-buffer-visiting file)
                       (<= (file-attribute-size (file-attributes file)) max-file-size)))
          (pcase-let ((`(,content ,source ,modified) (benedict-files--source file)))
            (with-temp-buffer
              (insert content)
              (goto-char (point-min))
              (while (re-search-forward pattern nil t)
                (when (>= (length matches) max-results)
                  (setq truncated t)
                  (throw 'full nil))
                (let ((position (match-beginning 0)))
                  (save-excursion
                    (goto-char position)
                    (push (list :path file :line (line-number-at-pos position)
                                :column (- position (line-beginning-position))
                                :text (buffer-substring-no-properties
                                       (line-beginning-position) (line-end-position))
                                :source source :buffer-modified modified)
                          matches)))))))))
    (setq matches (nreverse matches))
    (list :path path :pattern pattern :matches matches
          :count (length matches) :truncated truncated)))

(defun benedict-files--tool-result (thunk)
  "Call THUNK and turn its plist or error into a tool result."
  (condition-case error
      (let ((value (funcall thunk)))
        (benedict-tool-result :content (prin1-to-string value) :meta value))
    (error (benedict-tool-result-error (error-message-string error)))))

(benedict-deftool read-file :label "Read file"
  :description "Read an explicit absolute file path or inclusive line range. Returns source identity and reports unsaved buffer text and truncation."
  :parameters '((path :type string :required t) (start_line :type integer)
                (end_line :type integer) (max_characters :type integer))
  :sync t :handler (lambda (i) (benedict-files--tool-result
    (lambda () (benedict-files-read (benedict-tool-arg i :path)
      :start-line (benedict-tool-arg i :start_line) :end-line (benedict-tool-arg i :end_line)
      :max-characters (or (benedict-tool-arg i :max_characters) benedict-files-max-read-characters))))))

(benedict-deftool write-file :label "Write file"
  :description "Replace a whole file on disk. Requires the identity from a prior read, or `missing` for creation; refuses unsaved visiting buffers."
  :parameters '((path :type string :required t) (content :type string :required t)
                (expected_identity :type string :required t))
  :sync t :handler (lambda (i) (benedict-files--tool-result
    (lambda () (benedict-files-write (benedict-tool-arg i :path)
      (benedict-tool-arg i :content) (benedict-tool-arg i :expected_identity))))))

(benedict-deftool edit-file :label "Edit file"
  :description "Replace one unique literal anchor on disk. Requires a current identity, refuses dirty visiting buffers, and returns changed paths and a diff."
  :parameters '((path :type string :required t) (old_text :type string :required t)
                (new_text :type string :required t) (expected_identity :type string :required t))
  :sync t :handler (lambda (i) (benedict-files--tool-result
    (lambda () (benedict-files-edit (benedict-tool-arg i :path)
      (benedict-tool-arg i :old_text) (benedict-tool-arg i :new_text)
      (benedict-tool-arg i :expected_identity))))))

(benedict-deftool search :label "Search files"
  :description "Search an explicit absolute file or directory with a regexp and bounded results. Reports unsaved-buffer matches."
  :parameters '((path :type string :required t) (pattern :type string :required t)
                (max_results :type integer) (max_file_size :type integer))
  :sync t :handler (lambda (i) (benedict-files--tool-result
    (lambda () (benedict-files-search (benedict-tool-arg i :path)
      (benedict-tool-arg i :pattern) :max-results (or (benedict-tool-arg i :max_results) benedict-files-max-search-results)
      :max-file-size (or (benedict-tool-arg i :max_file_size) benedict-files-max-search-file-size))))))

(provide 'benedict-files)
;;; benedict-files.el ends here
