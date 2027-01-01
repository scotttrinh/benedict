;;; benedict-sources.el --- Instruction and skill sources  -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Scott Trinh

;;; Commentary:
;; Source precedence belongs to the project package.  The consumers decide
;; what to publish: user rules go in the default prompt, project rules and
;; selected skills become scoped transcript entries.

;;; Code:

(require 'seq)
(require 'xdg)
(require 'benedict-message)

(defun benedict-sources--config (name)
  "Return the path to NAME under Benedict's user configuration directory."
  (expand-file-name (concat "benedict/" name) (xdg-config-home)))

(defun benedict-sources--user-instructions ()
  "Read current user instructions, or nil when no user rules are configured.
Signal a file error if an existing rules file cannot be read."
  (let ((file (benedict-sources--config "AGENTS.md")))
    (when (file-regular-p file)
      (with-temp-buffer
        (insert-file-contents file)
        (buffer-substring-no-properties (point-min) (point-max))))))

(defun benedict-sources--skill-roots (root user-directory)
  "Return (SOURCE . DIRECTORY) pairs in decreasing order of precedence.
ROOT is the associated project or nil.  USER-DIRECTORY replaces both defaults."
  (append (when root (list (cons 'project (expand-file-name ".agents/skills/" root))))
          (if user-directory
              (list (cons 'user user-directory))
            (list (cons 'user (benedict-sources--config "skills/"))
                  (cons 'user (expand-file-name "~/.agents/skills/"))))))

(defun benedict-sources--project-instructions (root directory)
  "Return (ORIGIN . TARGET) pairs from canonical ROOT to DIRECTORY.
DIRECTORY must already be validated as inside ROOT.  Ignore links that
would read rules from outside the project."
  (let ((parts (split-string (file-relative-name directory root) "/" t))
        (cursor root) files)
    (dolist (part (cons nil (remove "." parts)) (nreverse files))
      (when part (setq cursor (expand-file-name part cursor)))
      (let ((file (expand-file-name "AGENTS.md" cursor)))
        (when (file-regular-p file)
          (let ((target (file-truename file)))
            (when (file-in-directory-p target root)
              (push (cons file target) files))))))))

(defun benedict-sources--after (entries head)
  "Return ENTRIES after HEAD, all for nil HEAD, none for an absent HEAD."
  (if head
      (cdr (seq-drop-while (lambda (entry) (not (equal (benedict-entry-id entry) head)))
                           entries))
    entries))

(provide 'benedict-sources)
;;; benedict-sources.el ends here
