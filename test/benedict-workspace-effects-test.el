;;; benedict-workspace-effects-test.el --- Durable effect recovery  -*- lexical-binding: t; -*-

;;; Code:
(require 'ert)
(require 'test-helper)
(require 'benedict-workspace)
(require 'benedict-approvals)
(require 'benedict-process)

(ert-deftest benedict-workspace-sealed-unanswered-call-needs-choice ()
  (benedict-test-with-clean-registries
    (benedict-test-with-store-dir dir
      (let* ((root (make-temp-file "benedict-effects-" t))
             (script (benedict-provider-fake-script nil))
             (workspace (benedict-workspace-create
                         :directory root :model (benedict-provider-fake-model script)))
             (session (benedict-workspace-session workspace))
             (id (benedict-session-id session))
             (call (benedict-entry-create
                    :role 'assistant :content
                    (list (benedict-block-tool-call "same" 'write-file '(:path "x"))))))
        (unwind-protect
            (progn
              (benedict-session-append session call)
              (benedict-store-on-entry-end session call)
              (benedict-workspace-close workspace)
              (let* ((condition (should-error (benedict-workspace-resume id)
                                              :type 'benedict-workspace-choice-required))
                     (tip (car (cadr condition)))
                     (resumed (benedict-workspace-resume id :tip tip)))
                (should (equal (plist-get (car (benedict-workspace-unknown-tool-calls resumed))
                                          :entry-id)
                               (benedict-entry-id call)))
                (should-not (benedict-provider-fake-requests script))
                (benedict-workspace-close resumed)))
          (delete-directory root t))))))

(ert-deftest benedict-recovery-explicit-result-identity-disambiguates-reused-ids ()
  (let* ((session (benedict-session-create))
         (first (benedict-session-append
                 session (benedict-entry-create
                          :role 'assistant :content
                          '((:type tool-call :id "same" :name mutate :arguments (:n 1))))))
         (second (benedict-session-append
                  session (benedict-entry-create
                           :role 'assistant :content
                           '((:type tool-call :id "same" :name mutate :arguments (:n 2)))))))
    (benedict-session-append
     session (benedict-entry-create
              :role 'tool-result
              :content '((:type tool-result :id "same" :name mutate :content "ok"))
              :meta (list :benedict-call-entry (benedict-entry-id first))))
    (should (equal (mapcar (lambda (r) (plist-get r :entry-id))
                           (benedict-recovery-unknown-tool-calls session))
                   (list (benedict-entry-id second))))))

(ert-deftest benedict-recovery-operation-notes-survive-tool-outcomes ()
  (let ((session (benedict-session-create)))
    (benedict-recovery-record-operation session 'process "job-1" 'pending)
    (benedict-recovery-record-operation session 'approval "approval-1" 'pending)
    (let ((unknown (benedict-recovery-unknown-operations session)))
      (should (equal (mapcar (lambda (x) (plist-get x :kind)) unknown)
                     '(process approval)))
      (should (seq-every-p (lambda (x) (eq (plist-get x :status) 'unknown)) unknown)))
    (benedict-recovery-record-operation session 'process "job-1" 'exited)
    (benedict-recovery-record-operation session 'approval "approval-1" 'deny)
    (should-not (benedict-recovery-unknown-operations session))))

(defun benedict-workspace-effects-test--snapshot-session (session)
  "Read SESSION's current published tip without attaching a writer."
  (let* ((id (benedict-session-id session))
         (tip (car (benedict-store-snapshot-tips (benedict-store-snapshot id)))))
    (benedict-session-create :transcript (benedict-store-load id :tip tip))))

(ert-deftest benedict-workspace-effect-publication-failure-never-dispatches-again ()
  (benedict-test-with-clean-registries
    (dolist (failed-role '(assistant tool-result))
      (benedict-test-with-store-dir dir
        (let ((root (make-temp-file "benedict-effects-" t)) (effects 0))
          (unwind-protect
              (progn
                (benedict-deftool mutate :parameters nil :sync t
                  :handler (lambda (_) (cl-incf effects) (benedict-tool-result :content "ok")))
                (let* ((script (benedict-provider-fake-script
                                '(((:tool-call mutate nil)) ((:text "unexpected")))))
                       (workspace (benedict-workspace-create
                                   :directory root :model (benedict-provider-fake-model script)))
                       (session (benedict-workspace-session workspace))
                       (store (benedict-store-for-session session))
                       (publish (symbol-function 'benedict-store--publish)))
                  (benedict-test-with-manual-defer
                    (cl-letf (((symbol-function 'benedict-store--publish)
                               (lambda (file form &rest args)
                                 (if (eq (plist-get (plist-get form :entry) :role) failed-role)
                                     (error "injected publication failure")
                                   (apply publish file form args)))))
                      (benedict-session-submit session "go")
                      (benedict-test-drain))
                    (should (= effects (if (eq failed-role 'assistant) 0 1)))
                    (should (eq (benedict-store-state store) 'failed))
                    (should-not (benedict-workspace-ready-p workspace))
                    (let ((requests (length (benedict-provider-fake-requests script))))
                      (should-error (benedict-session-submit session "again"))
                      (benedict-test-drain)
                      (should (= requests (length (benedict-provider-fake-requests script))))
                      (should (= effects (if (eq failed-role 'assistant) 0 1))))
                    (let ((history (benedict-workspace-effects-test--snapshot-session session)))
                      (should (= (length (benedict-recovery-unknown-tool-calls history))
                                 (if (eq failed-role 'assistant) 0 1)))))))
            (delete-directory root t)))))))

(ert-deftest benedict-workspace-approval-pending-and-resolution-are-published ()
  (benedict-test-with-clean-registries
    (benedict-test-with-store-dir dir
      (let ((root (make-temp-file "benedict-effects-" t)) (effects 0) respond request)
        (unwind-protect
            (progn
              (benedict-deftool mutate :parameters nil :sync t
                :handler (lambda (_) (cl-incf effects) (benedict-tool-result :content "ok")))
              (let* ((script (benedict-provider-fake-script
                              '(((:tool-call mutate nil)) ((:text "done")))))
                     (workspace (benedict-workspace-create
                                 :directory root :model (benedict-provider-fake-model script)))
                     (session (benedict-workspace-session workspace)))
                (benedict-approvals-attach session root nil
                 (lambda (shown callback) (setq request shown respond callback) nil))
                (benedict-test-with-manual-defer
                  (benedict-session-submit session "go")
                  (benedict-test-drain)
                  (should request)
                  (let* ((history (benedict-workspace-effects-test--snapshot-session session))
                         (unknown (benedict-recovery-unknown-operations history)))
                    (should (= (length unknown) 1))
                    (should (eq (plist-get (car unknown) :kind) 'approval))
                    (should (equal (plist-get (car unknown) :id)
                                   (benedict-approval-request-id request)))
                    (should (= (length (benedict-recovery-unknown-tool-calls history)) 1)))
                  (funcall respond (benedict-approval-request-id request) 'allow-session)
                  (benedict-test-drain)
                  (should (= effects 1))
                  (let ((history (benedict-workspace-effects-test--snapshot-session session)))
                    (should-not (benedict-recovery-unknown-operations history))
                    (should-not (benedict-recovery-unknown-tool-calls history)))
                  (benedict-workspace-close workspace))))
          (delete-directory root t))))))

(ert-deftest benedict-workspace-process-pending-and-terminal-are-published ()
  (benedict-test-with-clean-registries
    (benedict-test-with-store-dir dir
      (let* ((root (make-temp-file "benedict-effects-" t))
             (benedict-artifacts-directory (make-temp-file "benedict-artifacts-" t))
             (workspace (benedict-workspace-create :directory root :model (benedict-test-model)))
             (session (benedict-workspace-session workspace))
             job)
        (unwind-protect
            (progn
              (setq job (plist-get (benedict-process-start
                                    session :cwd root :argv '("sh" "-c" "sleep 30")) :job-id))
              (let* ((history (benedict-workspace-effects-test--snapshot-session session))
                     (unknown (benedict-recovery-unknown-operations history)))
                (should (equal (plist-get (car unknown) :id) job))
                (should (eq (plist-get (car unknown) :status) 'unknown))
                (should-error (benedict-process-inspect history job) :type 'benedict-process-unknown))
              (benedict-process-cancel session job)
              (let ((deadline (+ (float-time) 5)))
                (while (and (benedict-recovery-unknown-operations
                             (benedict-workspace-effects-test--snapshot-session session))
                            (< (float-time) deadline))
                  (accept-process-output nil 0.05)))
              (should-not (benedict-recovery-unknown-operations
                           (benedict-workspace-effects-test--snapshot-session session)))
              (benedict-process-detach session)
              (benedict-workspace-close workspace))
          (ignore-errors (benedict-process-detach session))
          (delete-directory root t)
          (delete-directory benedict-artifacts-directory t))))))

(ert-deftest benedict-workspace-approval-journal-failure-blocks-handler-and-grant ()
  (benedict-test-with-clean-registries
    (dolist (failed-state '(pending allow-session))
      (benedict-test-with-store-dir dir
        (let ((root (make-temp-file "benedict-effects-" t)) (effects 0) (prompts 0))
          (unwind-protect
              (progn
                (benedict-deftool mutate :parameters nil :sync t
                  :handler (lambda (_) (cl-incf effects) (benedict-tool-result :content "ok")))
                (let* ((script (benedict-provider-fake-script '(((:tool-call mutate nil)))))
                       (workspace (benedict-workspace-create
                                   :directory root :model (benedict-provider-fake-model script)))
                       (session (benedict-workspace-session workspace))
                       (store (benedict-store-for-session session))
                       (publish (symbol-function 'benedict-store--publish)))
                  (benedict-approvals-attach session root nil
                   (lambda (request respond)
                     (cl-incf prompts)
                     (funcall respond (benedict-approval-request-id request) 'allow-session)))
                  (benedict-test-with-manual-defer
                    (cl-letf (((symbol-function 'benedict-store--publish)
                               (lambda (file form &rest args)
                                 (let* ((entry (plist-get form :entry))
                                        (operation (plist-get (plist-get entry :meta)
                                                              :benedict-operation)))
                                   (if (eq (plist-get operation :state) failed-state)
                                       (error "injected journal failure")
                                     (apply publish file form args))))))
                      (benedict-session-submit session "go")
                      (benedict-test-drain))
                    (should (= effects 0))
                    (should (= prompts (if (eq failed-state 'pending) 0 1)))
                    (should (eq (benedict-store-state store) 'failed))
                    (should-error (benedict-session-submit session "again"))
                    (should (= effects 0)))))
            (delete-directory root t)))))))

(ert-deftest benedict-workspace-process-journal-failure-prevents-spawn ()
  (benedict-test-with-clean-registries
    (benedict-test-with-store-dir dir
      (let* ((root (make-temp-file "benedict-effects-" t))
             (benedict-artifacts-directory (make-temp-file "benedict-artifacts-" t))
             (workspace (benedict-workspace-create :directory root :model (benedict-test-model)))
             (session (benedict-workspace-session workspace))
             (store (benedict-store-for-session session))
             (spawns 0))
        (unwind-protect
            (cl-letf (((symbol-function 'benedict-store--publish)
                       (lambda (&rest _) (error "injected journal failure")))
                      ((symbol-function 'make-process)
                       (lambda (&rest _) (cl-incf spawns))))
              (should-error (benedict-process-start session :cwd root :argv '("sh" "-c" "true")))
              (should (= spawns 0))
              (should (eq (benedict-store-state store) 'failed)))
          (delete-directory root t)
          (delete-directory benedict-artifacts-directory t))))))

(ert-deftest benedict-workspace-process-refuses-missing-persistence-hook ()
  (benedict-test-with-clean-registries
    (benedict-test-with-store-dir dir
      (let* ((root (make-temp-file "benedict-effects-" t))
             (benedict-artifacts-directory (make-temp-file "benedict-artifacts-" t))
             (workspace (benedict-workspace-create :directory root :model (benedict-test-model)))
             (session (benedict-workspace-session workspace))
             (store (benedict-store-for-session session))
             (spawns 0))
        (unwind-protect
            (let ((benedict-entry-end-functions nil))
              (cl-letf (((symbol-function 'make-process)
                         (lambda (&rest _) (cl-incf spawns))))
                (should-error (benedict-process-start session :cwd root :argv '("sh" "-c" "true")))
                (should (= spawns 0))
                (should (eq (benedict-store-state store) 'failed))))
          (delete-directory root t)
          (delete-directory benedict-artifacts-directory t))))))

(ert-deftest benedict-workspace-select-pending-approval-never-restores-or-retries ()
  (benedict-test-with-clean-registries
    (benedict-test-with-store-dir dir
      (let ((root (make-temp-file "benedict-effects-" t)) (effects 0) (prompts 0)
            old-request)
        (unwind-protect
            (progn
              (benedict-deftool mutate :parameters nil :sync t
                :handler (lambda (_) (cl-incf effects) (benedict-tool-result :content "ok")))
              (let* ((script (benedict-provider-fake-script
                              '(((:tool-call mutate nil)) ((:tool-call mutate nil))
                                ((:text "done")))))
                     (workspace (benedict-workspace-create
                                 :directory root :model (benedict-provider-fake-model script)))
                     (session (benedict-workspace-session workspace))
                     (id (benedict-session-id session)))
                (benedict-approvals-attach session root nil
                 (lambda (request _respond) (setq old-request request) nil))
                (benedict-test-with-manual-defer
                  (benedict-session-submit session "go")
                  (benedict-test-drain)
                  (should old-request)
                  (let* ((tip (car (benedict-store-snapshot-tips (benedict-store-snapshot id))))
                         (benedict-workspace--live (make-hash-table :test #'equal))
                         (resumed (benedict-workspace-resume id :tip tip))
                         (again (benedict-workspace-session resumed)))
                    (should (= (length (benedict-workspace-unknown-tool-calls resumed)) 1))
                    (should (equal (plist-get (car (benedict-workspace-unknown-operations resumed))
                                              :id)
                                   (benedict-approval-request-id old-request)))
                    (should (= effects 0))
                    (should (= (length (benedict-provider-fake-requests script)) 1))
                    (benedict-approvals-attach again root nil
                     (lambda (request respond)
                       (cl-incf prompts)
                       (funcall respond (benedict-approval-request-id request) 'deny)))
                    (benedict-session-submit again "new explicit request")
                    (benedict-test-drain)
                    (should (= prompts 1))
                    (should (= effects 0))
                    (should (= (length (benedict-recovery-unknown-tool-calls again)) 1))
                    (benedict-workspace-close resumed))
                  (benedict-session-abort session)
                  (benedict-test-drain)
                  (benedict-workspace-close workspace))))
          (delete-directory root t))))))

(ert-deftest benedict-workspace-sealed-pending-operation-needs-choice ()
  (benedict-test-with-clean-registries
    (dolist (kind '(approval process))
      (benedict-test-with-store-dir dir
        (let* ((root (make-temp-file "benedict-effects-" t))
               (workspace (benedict-workspace-create :directory root :model (benedict-test-model)))
               (session (benedict-workspace-session workspace))
               (id (benedict-session-id session)))
          (unwind-protect
              (progn
                (benedict-recovery-record-operation session kind "pending-1" 'pending)
                (benedict-workspace-close workspace)
                (let* ((condition (should-error (benedict-workspace-resume id)
                                                :type 'benedict-workspace-choice-required))
                       (resumed (benedict-workspace-resume id :tip (car (cadr condition)))))
                  (should (eq (plist-get (car (benedict-workspace-unknown-operations resumed)) :kind)
                              kind))
                  (benedict-workspace-close resumed)))
            (delete-directory root t)))))))

(ert-deftest benedict-workspace-reopen-does-not-restore-session-grants ()
  (benedict-test-with-clean-registries
    (benedict-test-with-store-dir dir
      (let ((root (make-temp-file "benedict-effects-" t)) (effects 0) (prompts 0))
        (unwind-protect
            (progn
              (benedict-deftool mutate :parameters nil :sync t
                :handler (lambda (_) (cl-incf effects) (benedict-tool-result :content "ok")))
              (let* ((script (benedict-provider-fake-script
                              '(((:tool-call mutate nil)) ((:text "done"))
                                ((:tool-call mutate nil)) ((:text "done")))))
                     (workspace (benedict-workspace-create
                                 :directory root :model (benedict-provider-fake-model script)))
                     (session (benedict-workspace-session workspace))
                     (id (benedict-session-id session)))
                (benedict-approvals-attach session root nil
                 (lambda (request respond)
                   (cl-incf prompts)
                   (funcall respond (benedict-approval-request-id request) 'allow-session)))
                (benedict-test-with-manual-defer
                  (benedict-session-submit session "first")
                  (benedict-test-drain)
                  (should (= effects 1))
                  (benedict-workspace-close workspace)
                  (let* ((resumed (benedict-workspace-resume id))
                         (again (benedict-workspace-session resumed)))
                    (benedict-approvals-attach again root nil
                     (lambda (request respond)
                       (cl-incf prompts)
                       (funcall respond (benedict-approval-request-id request) 'deny)))
                    (benedict-session-submit again "second")
                    (benedict-test-drain)
                    (should (= prompts 2))
                    (should (= effects 1))
                    (benedict-workspace-close resumed)))))
          (delete-directory root t))))))

(ert-deftest benedict-workspace-process-terminal-publication-failure-remains-unknown ()
  (benedict-test-with-clean-registries
    (benedict-test-with-store-dir dir
      (let* ((root (make-temp-file "benedict-effects-" t))
             (benedict-artifacts-directory (make-temp-file "benedict-artifacts-" t))
             (workspace (benedict-workspace-create :directory root :model (benedict-test-model)))
             (session (benedict-workspace-session workspace))
             (store (benedict-store-for-session session))
             (job (plist-get (benedict-process-start
                              session :cwd root :argv '("sh" "-c" "sleep 30")) :job-id)))
        (unwind-protect
            (progn
              (cl-letf (((symbol-function 'benedict-store--publish)
                         (lambda (&rest _) (error "terminal write failed"))))
                (benedict-process-cancel session job)
                (let ((deadline (+ (float-time) 5)))
                  (while (and (eq (benedict-store-state store) 'active)
                              (< (float-time) deadline))
                    (accept-process-output nil 0.05))))
              (should (eq (benedict-store-state store) 'failed))
              (let* ((history (benedict-workspace-effects-test--snapshot-session session))
                     (unknown (benedict-recovery-unknown-operations history)))
                (should (equal (plist-get (car unknown) :id) job)))
              (should-not (benedict-workspace-ready-p workspace))
              (should-error (benedict-session-submit session "never dispatch")))
          (ignore-errors (benedict-process-detach session))
          (delete-directory root t)
          (delete-directory benedict-artifacts-directory t))))))

(ert-deftest benedict-workspace-approval-rechecks-intent-at-handler-entry ()
  (benedict-test-with-clean-registries
    (benedict-test-with-store-dir dir
      (let ((root (make-temp-file "benedict-effects-" t)) (effects 0) (prompts 0)
            respond request)
        (unwind-protect
            (progn
              (benedict-deftool mutate :parameters nil :sync t
                :handler (lambda (_) (cl-incf effects) (benedict-tool-result :content "ok")))
              (let* ((script (benedict-provider-fake-script
                              '(((:tool-call mutate nil)) ((:tool-call mutate nil))
                                ((:text "done")))))
                     (workspace (benedict-workspace-create
                                 :directory root :model (benedict-provider-fake-model script)))
                     (session (benedict-workspace-session workspace))
                     (before-call (benedict-session-head session)))
                (benedict-approvals-attach session root nil
                 (lambda (shown callback)
                   (cl-incf prompts)
                   (if (= prompts 1) (setq request shown respond callback)
                     (funcall callback (benedict-approval-request-id shown) 'deny))
                   nil))
                (benedict-test-with-manual-defer
                  (benedict-session-submit session "go")
                  (benedict-test-drain)
                  (should request)
                  (benedict-session-fork session before-call)
                  (should-error (funcall respond (benedict-approval-request-id request)
                                         'allow-session)
                                :type 'benedict-store-error)
                  (benedict-test-drain)
                  (should (= effects 0))
                  (benedict-session-submit session "new request")
                  (benedict-test-drain)
                  (should (= prompts 2))
                  (should (= effects 0))
                  (benedict-workspace-close workspace))))
          (delete-directory root t))))))

(ert-deftest benedict-workspace-repair-refuses-retired-writer-before-assembly ()
  (benedict-test-with-clean-registries
    (benedict-test-with-store-dir dir
      (let ((root (make-temp-file "benedict-effects-" t)) (assemblies 0)
            (benedict-workspace-extension-assemblers nil))
        (unwind-protect
            (progn
              (benedict-workspace-register-extension
               'capture (lambda (&rest _) (cl-incf assemblies)))
              (let* ((workspace (benedict-workspace-create
                                 :directory root :model (benedict-test-model)
                                 :extensions '((capture . nil))))
                     (id (benedict-session-id (benedict-workspace-session workspace))))
                (benedict-workspace-close workspace)
                (let* ((resumed (let ((benedict-workspace-tool-profiles nil))
                                  (benedict-workspace-resume id)))
                       (store (benedict-store-for-session (benedict-workspace-session resumed))))
                  (setq assemblies 0)
                  (cl-letf (((symbol-function 'benedict-store--publish)
                             (lambda (&rest _) (error "publication failed"))))
                    (should-error (benedict-workspace-repair resumed :tool-profile 'all)))
                  (should (eq (benedict-store-state store) 'failed))
                  (setq assemblies 0)
                  (should-error (benedict-workspace-repair resumed :tool-profile 'all)
                                :type 'benedict-store-error)
                  (should (= assemblies 0)))))
          (delete-directory root t))))))

(ert-deftest benedict-workspace-repair-does-not-lift-gate-without-publication ()
  (benedict-test-with-clean-registries
    (benedict-test-with-store-dir dir
      (let* ((root (make-temp-file "benedict-effects-" t))
             (workspace (benedict-workspace-create :directory root :model (benedict-test-model)))
             (id (benedict-session-id (benedict-workspace-session workspace))))
        (unwind-protect
            (progn
              (benedict-workspace-close workspace)
              (let* ((resumed (let ((benedict-workspace-tool-profiles nil))
                                (benedict-workspace-resume id)))
                     (session (benedict-workspace-session resumed))
                     (store (benedict-store-for-session session)))
                (let ((benedict-entry-end-functions nil))
                  (should-error (benedict-workspace-repair resumed :tool-profile 'all)
                                :type 'benedict-store-error))
                (should (eq (benedict-store-state store) 'failed))
                (should (benedict-workspace-issues resumed))
                (should-not (benedict-workspace-ready-p resumed))))
          (delete-directory root t))))))

(ert-deftest benedict-workspace-rewritten-identities-answer-original-calls ()
  (benedict-test-with-clean-registries
    (dolist (blocked '(nil t))
      (benedict-test-with-store-dir dir
        (let ((root (make-temp-file "benedict-effects-" t)) (effects 0))
          (unwind-protect
              (progn
                (benedict-deftool tool-a :parameters nil :sync t
                  :handler (lambda (_) (cl-incf effects) (benedict-tool-result :content "done")))
                (benedict-deftool tool-b :parameters nil
                  :handler (lambda (_ _done) nil))
                (let* ((script (benedict-provider-fake-script
                                '(((:tool-call tool-a nil :id "A")
                                   (:tool-call tool-b nil :id "B")))))
                       (workspace (benedict-workspace-create
                                   :directory root :model (benedict-provider-fake-model script)))
                       (session (benedict-workspace-session workspace)))
                  (benedict-session-add-hook
                   session 'benedict-tool-dispatch-functions
                   (lambda (invocation next)
                     (if (equal (benedict-invocation-id invocation) "A")
                         (let ((routed (benedict-invocation-with
                                        invocation :id "B" :name 'tool-b)))
                           (funcall next (if blocked (benedict-tool-blocked routed "denied") routed)))
                       (funcall next invocation))))
                  (benedict-test-with-manual-defer
                    (benedict-session-submit session "go")
                    (benedict-test-drain)
                    (should (= effects (if blocked 0 1)))
                    (let* ((history (benedict-workspace-effects-test--snapshot-session session))
                           (result (seq-find #'benedict-entry-tool-result-p
                                             (benedict-session-path history)))
                           (block (car (benedict-entry-content result)))
                           (unknown (benedict-recovery-unknown-tool-calls history)))
                      (should (equal (plist-get block :id) "A"))
                      (should (eq (plist-get block :name) 'tool-a))
                      (should (eq (and (plist-get block :error-p) t) blocked))
                      (should (equal (mapcar (lambda (x) (plist-get x :id)) unknown) '("B"))))
                    (benedict-session-abort session)
                    (benedict-test-drain)
                    (benedict-workspace-close workspace))))
            (delete-directory root t)))))))

(provide 'benedict-workspace-effects-test)
;;; benedict-workspace-effects-test.el ends here
