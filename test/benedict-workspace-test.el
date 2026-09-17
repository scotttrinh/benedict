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
              (let (warning resumed)
                (cl-letf (((symbol-function 'display-warning)
                           (lambda (_type message &rest _)
                             (setq warning message))))
                  (setq resumed (benedict-workspace-resume id)))
                (should (string-match-p "ends mid-record" warning))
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

(ert-deftest benedict-workspace-recovery-gates-direct-and-headless-submission ()
  "Every submission frontend stops before provider dispatch while unresolved."
  (benedict-test-with-clean-registries
    (benedict-test-with-store-dir store-dir
      (let* ((root (make-temp-file "benedict-project-" t))
             (script (benedict-provider-fake-script '(((:text "must not run")))))
             (model (benedict-provider-fake-model script))
             (workspace (benedict-workspace-create :directory root :model model))
             (id (benedict-session-id (benedict-workspace-session workspace))))
        (unwind-protect
            (progn
              (delete-directory root t)
              (benedict-test-with-manual-defer
                (let* ((resumed (benedict-workspace-resume id))
                       (session (benedict-workspace-session resumed)))
                  (benedict-session-submit session "direct")
                  (benedict-test-drain)
                  (benedict-headless-run session "headless")
                  (benedict-test-drain)
                  (should-not (benedict-provider-fake-requests script))
                  (should (eq (car (benedict-session-last-error session))
                              'benedict-workspace-recovery-required)))))
          (when (file-directory-p root) (delete-directory root t)))))))

(ert-deftest benedict-workspace-repair-persists-and-lifts-the-gate ()
  "Replacing unavailable configuration permits a later direct submission."
  (benedict-test-with-clean-registries
    (benedict-test-with-store-dir store-dir
      (let* ((old-root (make-temp-file "benedict-project-old-" t))
             (new-root (make-temp-file "benedict-project-new-" t))
             (script (benedict-provider-fake-script '(((:text "repaired")))))
             (model (benedict-provider-fake-model script))
             (workspace (benedict-workspace-create :directory old-root :model model))
             (id (benedict-session-id (benedict-workspace-session workspace))))
        (unwind-protect
            (progn
              (delete-directory old-root t)
              (let* ((benedict-workspace-tool-profiles nil)
                     (resumed (benedict-workspace-resume id)))
                (should-not (benedict-workspace-ready-p resumed))
                (let ((benedict-workspace-tool-profiles
                       '((replacement . benedict-workspace--all-tools))))
                  (benedict-workspace-repair
                   resumed :root new-root :tool-profile 'replacement :extensions nil))
                (should (benedict-workspace-ready-p resumed))
                (should (equal (plist-get
                                (benedict-workspace-configuration-for-session
                                 (benedict-workspace-session resumed))
                                :tool-profile)
                               'replacement))
                (benedict-test-with-manual-defer
                  (benedict-session-submit (benedict-workspace-session resumed) "go")
                  (benedict-test-drain))
                (should (= (length (benedict-provider-fake-requests script)) 1))))
          (when (file-directory-p old-root) (delete-directory old-root t))
          (delete-directory new-root t))))))

(ert-deftest benedict-workspace-binds-root-for-provider-and-tool-operations ()
  "Ambient cwd changes cannot affect request preparation or tool execution."
  (benedict-test-with-clean-registries
    (benedict-test-with-store-dir store-dir
      (let* ((root (make-temp-file "benedict-project-root-" t))
             (ambient (make-temp-file "benedict-project-ambient-" t))
             provider-cwd tool-cwd
             (script (benedict-provider-fake-script
                      '(((:tool-call cwd-tool nil)) ((:text "done")))))
             (model (benedict-provider-fake-model script)))
        (unwind-protect
            (progn
              (benedict-tool-register
               (benedict-tool-create
                :id 'cwd-tool :description "Observe cwd." :parameters nil :sync t
                :handler (lambda (_invocation)
                           (setq tool-cwd default-directory)
                           (benedict-tool-result :content "ok"))))
              (let* ((workspace (benedict-workspace-create :directory root :model model))
                     (session (benedict-workspace-session workspace)))
                (benedict-session-add-hook
                 session 'benedict-request-prepare-functions
                 (lambda (request next _fail)
                   (setq provider-cwd default-directory)
                   (funcall next request)))
                (let ((default-directory ambient))
                  (benedict-test-with-manual-defer
                    (benedict-session-submit session "go")
                    (benedict-test-drain)))
                (should (equal provider-cwd (file-name-as-directory root)))
                (should (equal tool-cwd (file-name-as-directory root)))))
          (delete-directory root t)
          (delete-directory ambient t))))))

(ert-deftest benedict-workspace-rejects-executable-extension-settings ()
  "Malformed durable data is rejected before an assembler can observe it."
  (benedict-test-with-clean-registries
    (benedict-test-with-store-dir store-dir
      (let* ((root (make-temp-file "benedict-project-" t))
             (model (benedict-provider-fake-model
                     (benedict-provider-fake-script nil)))
             (called nil)
             (benedict-workspace-extension-assemblers nil))
        (unwind-protect
            (progn
              (benedict-workspace-register-extension
               'unsafe (lambda (&rest _) (setq called t)))
              (should-error
               (benedict-workspace-create
                :directory root :model model
                :extensions (list (cons 'unsafe (list :callback (lambda () t)))))
               :type 'benedict-workspace-config-error)
              (should-not called))
          (delete-directory root t))))))

(ert-deftest benedict-chat-shows-recovery-and-unknown-outcomes ()
  "The chat transcript presents both recovery classes without hiding history."
  (benedict-test-with-clean-registries
    (benedict-test-with-store-dir store-dir
      (let* ((root (make-temp-file "benedict-project-" t))
             (model (benedict-provider-fake-model
                     (benedict-provider-fake-script nil)))
             (workspace (benedict-workspace-create :directory root :model model))
             (session (benedict-workspace-session workspace))
             (id (benedict-session-id session))
             (call (benedict-entry-create
                    :role 'assistant
                    :content (list (benedict-block-tool-call
                                    "unknown-1" 'write-something nil)))))
        (benedict-session-append session call)
        (benedict-store-on-entry-end session call)
        (delete-directory root t)
        (let* ((resumed (benedict-workspace-resume id))
               (buffer (benedict-chat-for-session
                        (benedict-workspace-session resumed))))
          (unwind-protect
              (with-current-buffer buffer
                (let ((text (buffer-substring-no-properties (point-min) (point-max))))
                  (should (string-match-p "Recovery required" text))
                  (should (string-match-p "Unknown tool outcomes" text))
                  (should (string-match-p "write-something" text))))
            (benedict-chat-detach (benedict-workspace-session resumed))
            (kill-buffer buffer)))))))

(provide 'benedict-workspace-test)
;;; benedict-workspace-test.el ends here
