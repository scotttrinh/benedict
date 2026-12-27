;;; benedict-store-legacy-fixture-test.el --- Captured legacy page inspection  -*- lexical-binding: t; -*-

;;; Commentary:
;; Exercise the pre-refactor fixture without modifying its recorded bytes.

;;; Code:

(require 'ert)
(require 'test-helper)

(defun benedict-store-legacy-fixture-test--bytes (directory)
  "Return sorted relative filenames and literal bytes under DIRECTORY."
  (mapcar (lambda (file)
            (cons (file-relative-name file directory)
                  (with-temp-buffer
                    (set-buffer-multibyte nil)
                    (insert-file-contents-literally file)
                    (buffer-string))))
          (sort (directory-files-recursively directory "." nil nil) #'string<)))

(ert-deftest benedict-store-legacy-fixture-inspection ()
  "Inspect both captured branches without interpreting configuration or writing."
  (benedict-test-with-clean-registries
    (benedict-test-with-manual-defer
      (benedict-test-with-store-dir directory
        (let* ((source (benedict-test-fixture "legacy-workspace/legacy-workspace.pages"))
               (copy (expand-file-name "legacy-workspace.pages" directory))
               (before (benedict-store-legacy-fixture-test--bytes source)))
          (copy-directory source copy)
          (set-file-modes copy #o700)
          (dolist (file (directory-files-recursively copy "."))
            (set-file-modes file #o600))
          (let ((tips (benedict-store-snapshot-tips
                       (benedict-store-snapshot "legacy-workspace" :directory directory)))
                found)
            (should (= (length tips) 2))
            (should (seq-every-p #'benedict-store-tip-sealed tips))
            (should (equal (mapcar #'benedict-entry-text
                                   (benedict-transcript-path
                                    (cdr (benedict-store-common-history
                                          (car tips) (cadr tips)))))
                           '("Synthetic question")))
            (should-error (benedict-store-load "legacy-workspace" :directory directory)
                          :type 'benedict-store-choice-required)
            (dolist (tip tips)
              (let* ((transcript (benedict-store-load "legacy-workspace"
                                                      :directory directory :tip tip))
                     (path (benedict-transcript-path transcript))
                     (config (benedict-entry-meta-get (nth 1 path) :benedict-workspace))
                     (root (plist-get config :root)))
                (should (equal (mapcar #'benedict-entry-text path)
                               (list "Synthetic question" "Project session configuration"
                                     (cond ((equal root "/benedict-fixture/alpha/") "Alpha answer")
                                           ((equal root "/benedict-fixture/beta/") "Beta answer")))))
                (should (equal (mapcar #'benedict-entry-role path) '(user note assistant)))
                (should (equal config
                               (list :version 1 :root root :model "fixture/retired-model"
                                     :tool-profile 'fixture-unavailable-profile
                                     :extensions nil :system-prompt "Synthetic old prompt"
                                     :parent-id nil :child-ids nil)))
                (should (equal (benedict-entry-meta-get (nth 1 path) :fixture-unknown)
                               '(:opaque ("untrusted" 17) :enabled nil)))
                (push root found)))
            (should (equal (sort found #'string<)
                           '("/benedict-fixture/alpha/" "/benedict-fixture/beta/"))))
          (should (equal before (benedict-store-legacy-fixture-test--bytes copy)))
          (should (equal before (benedict-store-legacy-fixture-test--bytes source))))))))

(provide 'benedict-store-legacy-fixture-test)
;;; benedict-store-legacy-fixture-test.el ends here
