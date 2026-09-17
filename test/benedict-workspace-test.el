;;; benedict-workspace-test.el --- Project session recovery  -*- lexical-binding: t; -*-

;;; Commentary:
;; Behavioral coverage for A1's restart boundary: durable configuration is
;; data, executable pieces are resolved afresh, and uncertain effects stay
;; visible without replay.

;;; Code:

(require 'ert)
(require 'test-helper)

(ert-deftest benedict-workspace-restarts-on-the-same-project-and-continues ()
  "A stored branch and its project assembly survive reconstruction."
  (benedict-test-with-clean-registries
    (benedict-test-with-store-dir store-dir
      (let* ((root (make-temp-file "benedict-project-" t))
             (benedict-workspace-tool-profiles
              '((coding . benedict-workspace--all-tools)))
             (benedict-workspace-extension-assemblers nil)
             (attached-roots nil)
             (script (benedict-provider-fake-script
                      '(((:text "first")) ((:text "continued")))))
             (model (benedict-provider-fake-model script)))
        (unwind-protect
            (progn
              (benedict-workspace-register-extension
               'capture-root
               (lambda (_session captured-root settings)
                 (push (list captured-root settings) attached-roots)))
              (benedict-test-with-manual-defer
                (let* ((workspace
                        (benedict-workspace-create
                         :directory root :model model :tool-profile 'coding
                         :system-prompt "steady"
                         :extensions '((capture-root . (:mode careful)))))
                       (session (benedict-workspace-session workspace))
                       (id (benedict-session-id session)))
                  (benedict-session-submit session "start")
                  (benedict-test-drain)
                  (let* ((resumed (benedict-workspace-resume id))
                         (again (benedict-workspace-session resumed)))
                    (should (benedict-workspace-ready-p resumed))
                    (should (equal (benedict-workspace-root resumed)
                                   (file-name-as-directory root)))
                    (should (equal (benedict-entry-text
                                    (car (last (benedict-session-path again))))
                                   "first"))
                    (should (equal (benedict-session-system-prompt again) "steady"))
                    (benedict-session-submit again "next")
                    (benedict-test-drain)
                    (should (equal (benedict-entry-text
                                    (car (last (benedict-session-path again))))
                                   "continued"))
                    (should (= (length attached-roots) 2))
                    (should (equal (mapcar #'benedict-workspace-summary-session-id
                                           (benedict-workspace-list root))
                                   (list id)))))))
          (delete-directory root t))))))

(ert-deftest benedict-workspace-recovery-exposes-truncation-and-unknown-call ()
  "Recovery keeps complete history and does not replay an unanswered call."
  (benedict-test-with-clean-registries
    (benedict-test-with-store-dir store-dir
      (let* ((root (make-temp-file "benedict-project-" t))
             (benedict-workspace-tool-profiles
              '((all . benedict-workspace--all-tools)))
             (benedict-workspace-extension-assemblers nil)
             (model (benedict-provider-fake-model
                     (benedict-provider-fake-script '(((:text "unused")))))))
        (unwind-protect
            (let* ((workspace (benedict-workspace-create :directory root :model model))
                   (session (benedict-workspace-session workspace))
                   (id (benedict-session-id session))
                   (call (benedict-entry-create
                          :role 'assistant
                          :content (list (benedict-block-tool-call
                                          "call-1" 'dangerous '(:path "x"))))))
              (benedict-session-append session call)
              (benedict-store-on-entry-end session call)
              (write-region "(:truncated" nil
                            (benedict-store-session-file id) 'append 'silent)
              (let* ((warning-minimum-level :emergency)
                     (resumed (benedict-workspace-resume id)))
                (should (= (length (benedict-workspace-unknown-tool-calls resumed)) 1))
                (should (eq (plist-get (car (benedict-workspace-unknown-tool-calls resumed))
                                       :name)
                            'dangerous))
                (should-not (benedict-provider-fake-requests
                             (benedict-provider-fake-script-of model)))))
          (delete-directory root t))))))

(ert-deftest benedict-workspace-missing-runtime-pieces-still-opens-history ()
  "A missing root and tool profile produce choices instead of hiding history."
  (benedict-test-with-clean-registries
    (benedict-test-with-store-dir store-dir
      (let* ((root (make-temp-file "benedict-project-" t))
             (model (benedict-provider-fake-model
                     (benedict-provider-fake-script nil)))
             (workspace (benedict-workspace-create :directory root :model model))
             (id (benedict-session-id (benedict-workspace-session workspace))))
        (delete-directory root t)
        (let* ((benedict-workspace-tool-profiles nil)
               (resumed (benedict-workspace-resume id)))
          (should (benedict-session-p (benedict-workspace-session resumed)))
          (should-not (benedict-workspace-ready-p resumed))
          (should (equal (sort (mapcar (lambda (issue) (plist-get issue :kind))
                                      (benedict-workspace-issues resumed))
                               (lambda (a b) (string< (symbol-name a) (symbol-name b))))
                         '(root tools))))))))

(provide 'benedict-workspace-test)
;;; benedict-workspace-test.el ends here
