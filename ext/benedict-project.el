;;; benedict-project.el --- Project identity for Benedict  -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Scott Trinh
;; Author: Scott Trinh <scott@scotttrinh.com>
;; Version: 0.1.0
;; Package-Requires: ((emacs "29.1") (benedict "0.1.0"))
;; Keywords: tools, convenience, ai
;; URL: https://github.com/scotttrinh/benedict

;;; Commentary:
;; Resolve one durable project root at session construction time.  Operations
;; use the captured root; they never infer it again from the current buffer.

;;; Code:

(require 'project)
(require 'benedict)

(define-error 'benedict-project-error "Benedict project error" 'benedict-error)

(defun benedict-project-root (&optional directory)
  "Return an absolute project root for DIRECTORY.

DIRECTORY defaults to `default-directory'.  When `project-current' finds a
project, return its root.  Otherwise DIRECTORY itself is the explicit fallback.
Signal `benedict-project-error' when the directory does not exist."
  (let ((directory (file-name-as-directory
                    (expand-file-name (or directory default-directory)))))
    (unless (file-directory-p directory)
      (signal 'benedict-project-error
              (list "Project directory does not exist" directory)))
    (file-name-as-directory
     (expand-file-name
      (if-let* ((project (project-current nil directory)))
          (project-root project)
        directory)))))

(defmacro benedict-project-with-root (root &rest body)
  "Evaluate BODY with `default-directory' bound to absolute ROOT.

This is the operation boundary for project work.  Signal
`benedict-project-error' when ROOT is unavailable."
  (declare (indent 1) (debug (form body)))
  `(let* ((captured-root (file-name-as-directory (expand-file-name ,root)))
          (default-directory
           (if (file-directory-p captured-root)
               captured-root
             (signal 'benedict-project-error
                     (list "Captured project root does not exist" captured-root)))))
     ,@body))

(provide 'benedict-project)
;;; benedict-project.el ends here
