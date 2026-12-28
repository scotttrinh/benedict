;;; benedict-store-page-only-test.el --- Page-only public behavior  -*- lexical-binding: t; -*-

;;; Commentary:
;; Flat files are unrelated data, even when they share a page session's name.

;;; Code:

(require 'ert)
(require 'test-helper)

(defun benedict-store-page-only-test--flat (directory id)
  "Write a plausible flat session named ID under DIRECTORY and return its bytes."
  (let* ((config (list :version 1 :root (file-name-as-directory directory)
                       :model "fake/model" :tool-profile 'all :extensions nil
                       :system-prompt nil :parent-id nil :child-ids nil))
         (entry (benedict-entry-create :id (concat id "-e0001") :role 'note
                                       :timestamp 1.0 :content "flat"
                                       :meta (list :benedict-workspace config)))
         (bytes (concat (prin1-to-string (list :type 'header :format 1 :session-id id))
                        "\n" (prin1-to-string (benedict-store-entry->form entry)) "\n")))
    (with-temp-file (expand-file-name (concat id ".eld") directory) (insert bytes))
    bytes))

(ert-deftest benedict-store-page-only-ignores-flat-files ()
  "Open, load, and list use only pages without touching similarly named files."
  (benedict-test-with-clean-registries
    (benedict-test-with-store-dir directory
      (let ((orphan (benedict-store-page-only-test--flat directory "orphan"))
            (same (benedict-store-page-only-test--flat directory "same")))
        (should-error (benedict-store-load "orphan" :directory directory)
                      :type 'benedict-store-error)
        (should-not (benedict-store-list directory))
        (let* ((store (benedict-store-open "same" :directory directory))
               (session (benedict-session-create
                         :transcript (benedict-store-transcript store) :store store))
               (config (list :version 1 :root (file-name-as-directory directory)
                             :model "fake/model" :tool-profile 'all :extensions nil
                             :system-prompt nil :parent-id nil :child-ids nil)))
          (unwind-protect
              (progn
                (benedict-store-install)
                (benedict-session-note session "page" (list :benedict-workspace config))
                (benedict-store-close store)
                (should (equal (mapcar #'benedict-entry-text
                                       (benedict-transcript-path
                                        (benedict-store-load "same" :directory directory)))
                               '("page")))
                (let* ((tip (car (benedict-store-snapshot-tips
                                  (benedict-store-snapshot "same" :directory directory))))
                       (loaded (benedict-store-load "same" :directory directory :tip tip))
                       (next (benedict-store-continue tip)))
                  (should (equal (benedict-transcript-head loaded)
                                 (benedict-transcript-head (benedict-store-transcript next))))
                  (benedict-store-close next))
                (let ((summaries (benedict-store-list directory)))
                  (should (equal (mapcar (lambda (snapshot)
                                   (benedict-store-tip-session-id
                                    (car (benedict-store-snapshot-tips snapshot))))
                                 summaries)
                                 '("same")))))
            (benedict-store-uninstall)))
        (dolist (item `(("orphan" . ,orphan) ("same" . ,same)))
          (should (equal (cdr item)
                         (with-temp-buffer
                           (insert-file-contents (expand-file-name (concat (car item) ".eld") directory))
                           (buffer-string)))))))))

(provide 'benedict-store-page-only-test)
;;; benedict-store-page-only-test.el ends here
