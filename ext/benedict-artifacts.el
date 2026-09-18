;;; benedict-artifacts.el --- Session-owned retained output  -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Scott Trinh
;; Author: Scott Trinh <scott@scotttrinh.com>
;; Version: 0.1.0
;; Package-Requires: ((emacs "29.1") (benedict "0.1.0") (benedict-store "0.1.0"))
;; Keywords: tools, convenience, ai
;; URL: https://github.com/scotttrinh/benedict

;;; Commentary:
;; Bounded tool results can point at full, append-only output owned by one
;; session.  Ownership is derived from the session id and checked on every read.

;;; Code:

(require 'cl-lib)
(require 'benedict-session)
(require 'benedict-store)
(require 'benedict-tool)

(define-error 'benedict-artifacts-error "Benedict artifact error" 'benedict-error)
(define-error 'benedict-artifacts-missing "Benedict artifact is missing"
  'benedict-artifacts-error)
(define-error 'benedict-artifacts-ownership "Benedict artifact ownership mismatch"
  'benedict-artifacts-error)

(defcustom benedict-artifacts-directory nil
  "Directory holding retained Benedict artifacts.
When nil, use an \"artifacts\" directory beside the session logs."
  :type '(choice (const :tag "Beside session logs" nil) directory)
  :group 'benedict)

(defconst benedict-artifacts-id-regexp "\\`[A-Za-z0-9][A-Za-z0-9._-]*\\'"
  "Regexp accepted for an artifact id.")

(defun benedict-artifacts--root ()
  "Return the absolute artifact storage root."
  (expand-file-name (or benedict-artifacts-directory
                        "artifacts")
                    (if benedict-artifacts-directory
                        default-directory
                      (file-name-directory
                       (directory-file-name (benedict-store--directory))))))

(defun benedict-artifacts--owner (session)
  "Return SESSION's validated durable owner id."
  (let ((id (benedict-session-id session)))
    (unless (and (stringp id)
                 (string-match-p benedict-store-session-id-regexp id))
      (signal 'benedict-artifacts-ownership (list id)))
    id))

(defun benedict-artifacts--path (session artifact-id)
  "Return the checked path for SESSION and ARTIFACT-ID."
  (unless (and (stringp artifact-id)
               (string-match-p benedict-artifacts-id-regexp artifact-id))
    (signal 'benedict-artifacts-error (list "Invalid artifact id" artifact-id)))
  (expand-file-name artifact-id
                    (expand-file-name (benedict-artifacts--owner session)
                                      (benedict-artifacts--root))))

(defun benedict-artifacts-create (session artifact-id)
  "Create an empty artifact ARTIFACT-ID owned by SESSION and return its id.
Signal `benedict-artifacts-error' when it already exists or cannot be created."
  (let ((path (benedict-artifacts--path session artifact-id)))
    (condition-case error
        (progn
          (make-directory (file-name-directory path) t)
          (when (file-exists-p path)
            (signal 'benedict-artifacts-error
                    (list "Artifact already exists" artifact-id)))
          (write-region "" nil path nil 'silent)
          artifact-id)
      (file-error
       (signal 'benedict-artifacts-error
               (list (error-message-string error) artifact-id))))))

(defun benedict-artifacts-append (session artifact-id text)
  "Append TEXT to SESSION's ARTIFACT-ID and return its byte size.
Signal `benedict-artifacts-missing' when the artifact does not exist."
  (let ((path (benedict-artifacts--path session artifact-id)))
    (unless (file-regular-p path)
      (signal 'benedict-artifacts-missing (list artifact-id)))
    (condition-case error
        (let ((coding-system-for-write 'utf-8-unix))
          (write-region text nil path t 'silent)
          (file-attribute-size (file-attributes path)))
      (file-error
       (signal 'benedict-artifacts-error
               (list (error-message-string error) artifact-id))))))

(defun benedict-artifacts-delete (session artifact-id)
  "Delete SESSION's ARTIFACT-ID and return non-nil when it existed.
Signal `benedict-artifacts-error' when an existing artifact cannot be deleted."
  (let ((path (benedict-artifacts--path session artifact-id)))
    (when (file-exists-p path)
      (condition-case error
          (progn (delete-file path) t)
        (file-error
         (signal 'benedict-artifacts-error
                 (list (error-message-string error) artifact-id)))))))

(cl-defun benedict-artifacts-read (session artifact-id &key (start 0) length)
  "Read a byte range of SESSION's ARTIFACT-ID and return a plist.
START is a zero-based byte offset.  LENGTH, when non-nil, is a positive byte
limit.  The result reports the total size and whether more bytes follow.
Signal `benedict-artifacts-missing' for an absent artifact,
`benedict-artifacts-ownership' for a mismatched owner, or
`benedict-artifacts-error' for an invalid range."
  (unless (and (integerp start) (>= start 0)
               (or (null length) (and (integerp length) (> length 0))))
    (signal 'benedict-artifacts-error (list "Invalid artifact range" start length)))
  (let ((path (benedict-artifacts--path session artifact-id)))
    (unless (file-regular-p path)
      (signal 'benedict-artifacts-missing (list artifact-id)))
    (let* ((size (file-attribute-size (file-attributes path)))
           (end (min size (if length (+ start length) size))))
      (when (> start size)
        (signal 'benedict-artifacts-error
                (list "Artifact range starts past end" artifact-id start size)))
      (condition-case error
          (with-temp-buffer
            (set-buffer-multibyte nil)
            (insert-file-contents-literally path nil start end)
            (list :artifact-id artifact-id :owner (benedict-artifacts--owner session)
                  :start start :end end :size size :truncated (< end size)
                  :content (decode-coding-string (buffer-string) 'utf-8 t)))
        (file-error
         (signal 'benedict-artifacts-error
                 (list (error-message-string error) artifact-id)))))))

(benedict-deftool artifact-read :label "Read artifact"
  :description "Read a byte range from a retained artifact owned by this session."
  :parameters '((artifact_id :type string :required t) (start :type integer)
                (length :type integer)) :sync t
  :handler
  (lambda (invocation)
    (condition-case error
        (let ((value
               (benedict-artifacts-read
                benedict-current-session (benedict-tool-arg invocation :artifact_id)
                :start (or (benedict-tool-arg invocation :start) 0)
                :length (benedict-tool-arg invocation :length))))
          (benedict-tool-result :content (prin1-to-string value) :meta value))
      (error
       (benedict-tool-result-error (error-message-string error)
                                   (list :condition (car error)))))))

(provide 'benedict-artifacts)
;;; benedict-artifacts.el ends here
