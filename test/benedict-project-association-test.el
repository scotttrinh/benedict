;;; benedict-project-association-test.el --- Project history associations -*- lexical-binding: t; -*-

;;; Code:
(require 'test-helper)

(ert-deftest benedict-project-association-follows-selected-history ()
  "Legacy roots, relocations and detach are branch-local and inert."
  (benedict-test-with-clean-registries
    (let* ((session (benedict-session-create))
           (missing "/benedict-missing-project/root/")
           (legacy (benedict-session-note
                    session "old" (list :benedict-workspace
                                        (list :root missing :tool-profile 'unavailable))))
           (legacy-id (benedict-entry-id legacy))
           (root (file-name-as-directory (make-temp-file "benedict-association-" t))))
      (unwind-protect
          (progn
            (should (equal missing (benedict-project-history-root (benedict-session-path session))))
            (benedict-project-bind session root)
            (let ((relocated-id (benedict-session-head session)))
              (should-not (benedict-entry-context-p (benedict-session-entry session relocated-id)))
              (should (equal root (benedict-project-history-root (benedict-session-path session))))
              (benedict-project-bind session root)
              (should (equal relocated-id (benedict-session-head session)))
              (benedict-project-bind session nil)
              (should-not (benedict-project-history-root (benedict-session-path session)))
              (benedict-session-note session "later legacy" (list :benedict-workspace (list :root missing)))
              (should-not (benedict-project-history-root (benedict-session-path session)))
              (benedict-session-fork session legacy-id)
              (should (equal missing (benedict-project-history-root (benedict-session-path session))))
              (benedict-session-fork session relocated-id)
              (should (equal root (benedict-project-history-root (benedict-session-path session))))))
        (delete-directory root t)))))

(ert-deftest benedict-project-bind-discovers-and-captures-without-writer ()
  "Resolve nested projects and non-repositories without using the selected buffer."
  (benedict-test-with-clean-registries
    (let* ((base (make-temp-file "benedict-association-dirs-" t))
           (project (file-name-as-directory (expand-file-name "project" base)))
           (nested (expand-file-name "nested/deep" project))
           (plain (file-name-as-directory (expand-file-name "plain" base)))
           (session (benedict-session-create)))
      (unwind-protect
          (progn
            (make-directory (expand-file-name ".git" project) t)
            (make-directory nested t)
            (make-directory plain t)
            (let ((default-directory plain))
              (should (equal (benedict-project-bind session nested) project))
              (should (equal (benedict-session-get session :benedict-project-root) project))
              (benedict-project-with-root (benedict-session-get session :benedict-project-root)
                (should (equal default-directory project))))
            (should (equal (benedict-project-bind session plain) plain))
            (let ((head (benedict-session-head session)))
              (should-error (benedict-project-bind session (expand-file-name "missing" base))
                            :type 'benedict-project-error)
              (should (equal head (benedict-session-head session)))
              (should (equal plain (benedict-session-get session :benedict-project-root))))
            (delete-directory plain)
            (should (equal plain (benedict-project-history-root (benedict-session-path session))))
            (should-error (benedict-project-with-root plain default-directory)
                          :type 'benedict-project-error)
            (should-not (benedict-project-bind session nil))
            (should-not (benedict-session-get session :benedict-project-root)))
        (delete-directory base t)))))

(ert-deftest benedict-project-latest-legacy-and-unchanged-bind ()
  "The last legacy root is read without replay or a redundant project note."
  (benedict-test-with-clean-registries
    (let ((root (file-name-as-directory (make-temp-file "benedict-legacy-root-" t)))
          (session (benedict-session-create)))
      (unwind-protect
          (progn
            (benedict-session-note session "first" '(:benedict-workspace (:root "/first/")))
            (benedict-session-note session "last"
                                   (list :benedict-workspace
                                         (list :root root :extensions '(unavailable))))
            (let ((head (benedict-session-head session)))
              (should (equal root (benedict-project-history-root (benedict-session-path session))))
              (should (equal root (benedict-project-bind session root)))
              (should (equal head (benedict-session-head session)))
              (should (equal root (benedict-session-get session :benedict-project-root)))))
        (delete-directory root t)))))

(ert-deftest benedict-project-initial-detach-prevents-later-legacy-fallback ()
  "A deliberate nil association is not confused with absent metadata."
  (benedict-test-with-clean-registries
    (let ((session (benedict-session-create)))
      (benedict-project-bind session nil)
      (let ((head (benedict-session-head session)))
        (benedict-project-bind session nil)
        (should (equal head (benedict-session-head session))))
      (benedict-session-note session "legacy" '(:benedict-workspace (:root "/old/")))
      (should-not (benedict-project-history-root (benedict-session-path session))))))

(ert-deftest benedict-project-invalid-root-does-not-revive-older-root ()
  "Malformed roots and irrelevant legacy values do not activate stale roots."
  (benedict-test-with-clean-registries
    (let ((session (benedict-session-create)))
      (benedict-session-note session "old" '(:benedict-workspace (:root "/old/")))
      (benedict-session-note session "invalid legacy" '(:benedict-workspace (:root 42)))
      (should-not (benedict-project-history-root (benedict-session-path session)))
      (benedict-session-note session "event" '(:benedict-project-association "relative"))
      (benedict-session-note session "unrelated" '(:benedict-workspace unavailable))
      (should-not (benedict-project-history-root (benedict-session-path session))))))

(ert-deftest benedict-project-bind-failed-publication-requires-reload ()
  "An aborted association cannot make a retry silently succeed."
  (dolist (exit '(error quit throw))
    (dolist (depth '(-100 100))
      (benedict-test-with-clean-registries
        (benedict-test-with-manual-defer
          (benedict-test-with-store-dir directory
            (let* ((root (file-name-as-directory (make-temp-file "benedict-bind-fail-" t)))
                   (session (benedict-store-new-session :directory directory))
                   (id (benedict-session-id session))
                   (failure (lambda (_session _entry)
                              (pcase exit
                                ('error (error "injected hook failure"))
                                ('quit (signal 'quit nil))
                                ('throw (throw 'association-test-exit 'throw))))))
              (unwind-protect
                  (progn
                    (benedict-project-bind session root)
                    (benedict-session-add-hook session 'benedict-entry-end-functions failure depth)
                    (should (eq exit
                                (catch 'association-test-exit
                                  (condition-case nil
                                      (progn (benedict-project-bind session nil) 'success)
                                    (quit 'quit)
                                    (error 'error)))))
                    (should (equal root (benedict-session-get session :benedict-project-root)))
                    (benedict-session-remove-hook session 'benedict-entry-end-functions failure)
                    (let ((loaded (benedict-store-load id :directory directory)))
                      (should (equal (if (< depth 0) root nil)
                                     (benedict-project-history-root
                                      (benedict-transcript-path loaded)))))
                    (should-error (benedict-project-bind session nil)
                                  :type 'benedict-project-error)
                    (should (equal root (benedict-session-get session :benedict-project-root)))
                    (condition-case nil (benedict-store-close-session session)
                      (benedict-store-error nil))
                    (let* ((tip (car (benedict-store-snapshot-tips
                                      (benedict-store-snapshot id :directory directory))))
                           (resumed (benedict-store-resume-session id :directory directory :tip tip)))
                      (should-not (eq resumed session))
                      (benedict-project-bind resumed nil)
                      (should-not (benedict-project-history-root (benedict-session-path resumed)))
                      (benedict-store-close-session resumed)
                      (should-not (benedict-project-history-root
                                   (benedict-transcript-path
                                    (benedict-store-load id :directory directory))))))
                (delete-directory root t)))))))))

(ert-deftest benedict-project-bind-rejects-silent-publication-failure ()
  "A skipped store append cannot silently publish an association."
  (benedict-test-with-clean-registries
    (benedict-test-with-manual-defer
      (benedict-test-with-store-dir directory
        (let* ((root (file-name-as-directory (make-temp-file "benedict-bind-silent-" t)))
               (session (benedict-store-new-session :directory directory))
               (store (benedict-store-for-session session))
               (id (benedict-session-id session)))
          (unwind-protect
              (progn
                (benedict-project-bind session root)
                (cl-letf (((symbol-function 'benedict-store-append)
                           (lambda (_writer entry) entry)))
                  (should-error (benedict-project-bind session nil)
                                :type 'benedict-store-error))
                (should (eq 'failed (benedict-store-state store)))
                (should (equal root (benedict-session-get session :benedict-project-root)))
                (should (equal root
                               (benedict-project-history-root
                                (benedict-transcript-path
                                 (benedict-store-load id :directory directory)))))
                (should-error (benedict-project-bind session nil)
                              :type 'benedict-project-error))
            (delete-directory root t)))))))

(ert-deftest benedict-project-bind-checks-unchanged-published-head ()
  "An unpublished preexisting event cannot satisfy the unchanged check."
  (benedict-test-with-clean-registries
    (benedict-test-with-manual-defer
      (benedict-test-with-store-dir directory
        (let* ((session (benedict-store-new-session :directory directory))
               (store (benedict-store-for-session session)))
          (benedict-session-append
           session (benedict-entry-create :role 'note :content "unpublished"
                                          :meta '(:benedict-project-association nil)))
          (should-error (benedict-project-bind session nil) :type 'benedict-store-error)
          (should (eq 'failed (benedict-store-state store)))
          (should-error (benedict-project-bind session nil) :type 'benedict-project-error))))))

(ert-deftest benedict-project-bind-unstored-nonlocal-exits-require-new-session ()
  "Hook and journal failures poison a bind even without a store."
  (dolist (source '(hook journal journal-before))
    (dolist (exit '(error quit throw))
      (benedict-test-with-clean-registries
        (let* ((session (benedict-session-create))
               (fail (lambda ()
                       (pcase exit
                         ('error (error "injected failure"))
                         ('quit (signal 'quit nil))
                         ('throw (throw 'association-test-exit 'throw))))))
          (if (eq source 'hook)
              (benedict-session-add-hook session 'benedict-entry-end-functions
                                         (lambda (_session _entry) (funcall fail)))
            (benedict-session-put session :benedict-recovery-journal
                                  (lambda (_session &optional entry)
                                    (when (or entry (eq source 'journal-before))
                                      (funcall fail)))))
          (should (eq exit
                      (catch 'association-test-exit
                        (condition-case nil
                            (progn (benedict-project-bind session nil) 'success)
                          (quit 'quit)
                          (error 'error)))))
          (should-error (benedict-project-bind session nil) :type 'benedict-project-error))))))

(ert-deftest benedict-project-association-survives-repeated-compaction ()
  "Read-only source history retains legacy and project events across summaries."
  (benedict-test-with-clean-registries
    (benedict-test-with-store-dir directory
      (let* ((store (benedict-store-open "project-compact" :directory directory))
             (tree (benedict-store-transcript store))
             (session (benedict-session-create :transcript tree))
             (root (file-name-as-directory (make-temp-file "benedict-compact-root-" t))))
        (unwind-protect
            (progn
              (benedict-store-append
               store (benedict-session-note session "legacy"
                                            '(:benedict-workspace (:root "/old/missing/"))))
              (benedict-project-bind session root)
              (benedict-store-append store (car (last (benedict-session-path session))))
              (let* ((ids (mapcar #'benedict-entry-id (benedict-session-path session)))
                     (first (benedict-store-publish-summary
                             store (copy-tree (benedict-store-cursor store))
                             (benedict-session-head session) ids nil nil
                             (benedict-entry-create :role 'note :content "summary"))))
                (let* ((loaded (benedict-store-load "project-compact" :directory directory))
                       (history (benedict-compact-transcript-history loaded)))
                  (should (equal root (benedict-project-history-root history)))
                  (should-not (benedict-project-history-root (benedict-transcript-path loaded)))
                  (let ((head (benedict-session-head session)))
                    (benedict-project-bind session root history)
                    (should (equal head (benedict-session-head session))))
                  (benedict-project-bind session nil history))
                (let ((detach (car (last (benedict-session-path session)))))
                  (benedict-store-append store detach)
                  (benedict-store-publish-summary
                   store (copy-tree (benedict-store-cursor store))
                   (benedict-session-head session)
                   (list (benedict-entry-id first) (benedict-entry-id detach)) nil nil
                   (benedict-entry-create :role 'note :content "second summary")))
                (let* ((loaded (benedict-store-load "project-compact" :directory directory))
                       (history (benedict-compact-transcript-history loaded))
                       (inspection (benedict-session-create :transcript loaded)))
                  (should-not (benedict-project-history-root history))
                  (should (= 3 (length history)))
                  (let ((head (benedict-session-head inspection)))
                    (benedict-project-bind inspection nil history)
                    (should (equal head (benedict-session-head inspection)))))))
          (delete-directory root t))))))

(provide 'benedict-project-association-test)
;;; benedict-project-association-test.el ends here
