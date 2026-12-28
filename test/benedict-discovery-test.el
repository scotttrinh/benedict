;;; benedict-discovery-test.el --- Read-only conversation discovery  -*- lexical-binding: t; -*-

;;; Commentary:
;; Discovery is independent of executable historical configuration.

;;; Code:
(require 'test-helper)
(require 'benedict-distro)

(ert-deftest benedict-discovery-store-and-chat ()
  "Store discovery and chat filtering accept inert legacy configuration."
  (benedict-test-with-clean-registries
    (benedict-test-with-store-dir directory
      (let* ((root (make-temp-file "benedict-discovery-root-" t))
             (store (benedict-store-open "discovery" :directory directory))
             (session (benedict-session-create :transcript (benedict-store-transcript store)))
             (default-directory root) offered)
        (unwind-protect
            (progn
              (benedict-store-install)
              (benedict-store-attach session store)
              (benedict-session-note session "legacy" (list :benedict-workspace
                                                              (list :root root :model 'unavailable)))
              (benedict-store-close store)
              (make-directory (expand-file-name "damaged.pages" directory))
              (should (= 1 (length (benedict-store-list directory))))
              (cl-letf (((symbol-function 'completing-read)
                         (lambda (_prompt collection predicate require-match &rest _)
                           (should require-match)
                           (should (test-completion "discovery" collection predicate))
                           (should-not (test-completion "missing" collection predicate))
                           (setq offered (all-completions "" collection predicate))
                           "discovery"))
                        ((symbol-function 'benedict-store-select-tip)
                         (lambda (&rest _) nil)))
                (call-interactively #'benedict-chat-resume-project-session))
              (should (equal offered '("discovery"))))
          (benedict-store-uninstall)
          (delete-directory root t))))))

(defun benedict-discovery-test--write (id directory metadata time)
  "Write ID with METADATA in DIRECTORY and set its tip TIME."
  (let* ((store (benedict-store-open id :directory directory))
         (entry (benedict-transcript-append
                 (benedict-store-transcript store)
                 (benedict-entry-create :role 'note :content id :meta metadata))))
    (benedict-store-append store entry)
    (benedict-store-close store)
    (let* ((tip (car (benedict-store-snapshot-tips
                      (benedict-store-snapshot id :directory directory))))
           (cursor (benedict-store-tip-cursor tip)))
      (set-file-times (benedict-store--record-path
                       (benedict-store--page-directory id directory)
                       (car cursor) (cadr cursor))
                      (seconds-to-time time)))))

(ert-deftest benedict-discovery-project-first-and-fallback ()
  "Completion uses branch roots and newest matching tips, then all histories."
  (benedict-test-with-clean-registries
    (benedict-test-with-store-dir directory
      (let ((root (make-temp-file "benedict-discovery-root-" t))
            (other (make-temp-file "benedict-discovery-other-" t))
            offered)
        (unwind-protect
            (progn
              (benedict-discovery-test--write
               "older" directory (list :benedict-workspace (list :root root)) 100)
              (benedict-discovery-test--write
               "newer" directory (list :benedict-project-association root) 200)
              (benedict-discovery-test--write
               "detached" directory (list :benedict-workspace (list :root root)
                                           :benedict-project-association nil) 300)
              (benedict-discovery-test--write
               "elsewhere" directory (list :benedict-project-association other) 400)
              (cl-letf (((symbol-function 'completing-read)
                         (lambda (_prompt collection predicate require-match &rest _)
                           (should require-match)
                           (let ((metadata (completion-metadata "" collection predicate)))
                             (should (eq (completion-metadata-get metadata 'display-sort-function)
                                         #'identity))
                             (should (eq (completion-metadata-get metadata 'cycle-sort-function)
                                         #'identity)))
                           (setq offered (all-completions "" collection predicate))
                           (should (test-completion (car offered) collection predicate))
                           (should-not (test-completion "missing" collection predicate))
                           (should-not (test-completion (car offered) collection
                                                        (lambda (_) nil)))
                           (should (equal (all-completions (car offered) collection predicate)
                                          (list (car offered))))
                           (car offered)))
                        ((symbol-function 'benedict-store-select-tip)
                         (lambda (&rest _) nil)))
                (let ((default-directory root))
                  (call-interactively #'benedict-chat-resume-project-session)
                  (should (equal offered '("newer" "older"))))
                (let ((default-directory directory))
                  (call-interactively #'benedict-chat-resume-project-session)
                  (should (equal offered '("elsewhere" "detached" "newer" "older"))))))
          (delete-directory root t)
          (delete-directory other t))))))

(ert-deftest benedict-discovery-compacted-associations ()
  "Compacted source retains legacy and explicit associations for the picker."
  (benedict-test-with-clean-registries
    (benedict-test-with-store-dir directory
      (let ((root (make-temp-file "benedict-discovery-compact-" t)))
        (unwind-protect
            (dolist (case `(("legacy" :benedict-workspace (:root ,root))
                            ("event" :benedict-project-association ,root)
                            ("detach" :benedict-workspace (:root ,root)
                             :benedict-project-association nil)))
              (let* ((id (car case))
                     (store (benedict-store-open id :directory directory))
                     (tree (benedict-store-transcript store))
                     (entry (benedict-transcript-append
                             tree (benedict-entry-create :role 'note :content id
                                                         :meta (cdr case)))))
                (benedict-store-append store entry)
                (benedict-store-publish-summary
                 store (copy-tree (benedict-store-cursor store))
                 (benedict-entry-id entry) (list (benedict-entry-id entry)) nil nil
                 (benedict-entry-create :role 'note :content "summary"))
                (benedict-store-close store))
              (should (member (car case) (benedict-chat--conversation-ids nil directory)))
              (should (eq (not (null (member (car case)
                                             (benedict-chat--conversation-ids root directory))))
                          (not (equal (car case) "detach")))))
          (delete-directory root t))))))

(ert-deftest benedict-discovery-matching-tip-controls-recency ()
  "A newer unrelated tip does not rank a conversation in this project."
  (benedict-test-with-clean-registries
    (benedict-test-with-store-dir directory
      (let ((root (make-temp-file "benedict-discovery-branch-" t))
            (other (make-temp-file "benedict-discovery-branch-other-" t)))
        (unwind-protect
            (progn
              (benedict-discovery-test--write "branch" directory
                                              (list :benedict-project-association root) 100)
              (let* ((tip (car (benedict-store-snapshot-tips
                                (benedict-store-snapshot "branch" :directory directory))))
                     (left (benedict-store-continue tip))
                     (right (benedict-store-continue tip)))
                (dolist (case `((,left ,root 100) (,right ,other 400)))
                  (let* ((store (nth 0 case))
                         (entry (benedict-transcript-append
                                 (benedict-store-transcript store)
                                 (benedict-entry-create
                                  :role 'note :content "root"
                                  :meta (list :benedict-project-association (nth 1 case))))))
                    (benedict-store-append store entry)
                    (benedict-store-close store)))
                (dolist (branch-tip (benedict-store-snapshot-tips
                                     (benedict-store-snapshot "branch" :directory directory)))
                  (let* ((tree (benedict-store-load "branch" :directory directory :tip branch-tip))
                         (branch-root (benedict-project-history-root
                                       (benedict-store-transcript-history tree)))
                         (cursor (benedict-store-tip-cursor branch-tip)))
                    (set-file-times (benedict-store--record-path
                                     (benedict-store--page-directory "branch" directory)
                                     (car cursor) (cadr cursor))
                                    (seconds-to-time (if (equal branch-root root) 100 400))))))
              (benedict-discovery-test--write "middle" directory
                                              (list :benedict-project-association root) 200)
              (should (equal (benedict-chat--conversation-ids root directory)
                             '("middle" "branch")))
              (should (equal (benedict-chat--conversation-ids nil directory)
                             '("branch" "middle")))
              (should-error (benedict-store-load "branch" :directory directory)
                            :type 'benedict-store-choice-required))
          (delete-directory root t)
          (delete-directory other t))))))

(ert-deftest benedict-discovery-legacy-pages-are-read-only ()
  "Inspect the captured competing branches and cancel without writing bytes."
  (benedict-test-with-clean-registries
    (benedict-test-with-store-dir directory
      (let* ((source (benedict-test-fixture "legacy-workspace/legacy-workspace.pages"))
             (copy (expand-file-name "legacy-workspace.pages" directory))
             (bytes (lambda (dir)
                      (mapcar (lambda (file)
                                (cons (file-relative-name file dir)
                                      (with-temp-buffer
                                        (set-buffer-multibyte nil)
                                        (insert-file-contents-literally file)
                                        (buffer-string))))
                              (sort (directory-files-recursively dir ".") #'string<))))
             (before (funcall bytes source)))
        (copy-directory source copy)
        (set-file-modes copy #o700)
        (dolist (file (directory-files-recursively copy ".")) (set-file-modes file #o600))
        (dolist (root '("/benedict-fixture/alpha/" "/benedict-fixture/beta/"))
          (should (equal (benedict-chat--conversation-ids root directory)
                         '("legacy-workspace"))))
        (let ((default-directory directory)
              (tips (benedict-store-snapshot-tips
                     (benedict-store-snapshot "legacy-workspace" :directory directory))))
          (cl-letf (((symbol-function 'completing-read)
                     (lambda (_prompt collection predicate require-match &rest _)
                       (should require-match)
                       (should (equal (all-completions "" collection predicate)
                                      '("legacy-workspace")))
                       (should (test-completion "legacy-workspace" collection predicate))
                       "legacy-workspace"))
                    ((symbol-function 'benedict-store-select-tip)
                     (lambda (&rest _) (signal 'benedict-store-choice-required (list tips))))
                    ((symbol-function 'benedict-chat--choose-continuation)
                     (lambda (_id choices) (should (= (length choices) 2)) nil)))
            (should-not (call-interactively #'benedict-chat-resume-project-session))))
        (should (equal before (funcall bytes copy)))
        (should (equal before (funcall bytes source)))))))

(ert-deftest benedict-chat-discovery-ignores-malformed-root ()
  "Malformed legacy root metadata does not match a project."
  (benedict-test-with-clean-registries
    (benedict-test-with-store-dir store-dir
      (let* ((store (benedict-store-open "malformed-workspace"))
             (session (benedict-session-create :transcript (benedict-store-transcript store))))
        (benedict-store-install)
        (benedict-store-attach session store)
        (benedict-session-note session "bad"
                               '(:benedict-workspace (:version 1 :root relative)))
        (benedict-store-close store)
        (should-not (benedict-chat--conversation-ids store-dir))
        (should (equal (benedict-chat--conversation-ids) '("malformed-workspace")))))))


(provide 'benedict-discovery-test)
;;; benedict-discovery-test.el ends here
