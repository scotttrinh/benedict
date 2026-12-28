;;; benedict-store-effects-test.el --- Durable effect recovery  -*- lexical-binding: t; -*-

;;; Code:
(require 'ert)
(require 'test-helper)
(require 'benedict-store)
(require 'benedict-distro)
(require 'benedict-approvals)
(require 'benedict-process)

(ert-deftest benedict-store-effect-sealed-unanswered-call-needs-choice ()
  (benedict-test-with-clean-registries
    (benedict-test-with-store-dir dir
      (let* ((root (make-temp-file "benedict-effects-" t))
             (script (benedict-provider-fake-script nil))
             (session (benedict-store-new-session :model (benedict-provider-fake-model script) :tools (lambda (_) (benedict-tool-list))))
             (id (benedict-session-id session))
             (call (benedict-entry-create
                    :role 'assistant :content
                    (list (benedict-block-tool-call "same" 'write-file '(:path "x"))))))
        (unwind-protect
            (progn
              (benedict-session-append session call)
              (benedict-store-on-entry-end session call)
              (benedict-store-close-session session)
              (let* ((condition (should-error (benedict-store-resume-session id :model (benedict-provider-fake-model script) :tools (lambda (_) (benedict-tool-list)))
                                              :type 'benedict-store-choice-required))
                     (tip (car (cadr condition)))
                     (resumed (benedict-store-resume-session id :tip tip :model (benedict-provider-fake-model script) :tools (lambda (_) (benedict-tool-list)))))
                (should (equal (plist-get (car (benedict-recovery-unknown-tool-calls resumed))
                                          :entry-id)
                               (benedict-entry-id call)))
                (should-not (benedict-provider-fake-requests script))
                (benedict-store-close-session resumed)))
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

(defun benedict-store-effects-test--snapshot-session (session)
  "Read SESSION's current published tip without attaching a writer."
  (let* ((id (benedict-session-id session))
         (tip (car (benedict-store-snapshot-tips (benedict-store-snapshot id)))))
    (benedict-session-create :transcript (benedict-store-load id :tip tip))))

(ert-deftest benedict-store-effect-publication-failure-never-dispatches-again ()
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
                       (session (benedict-store-new-session :model (benedict-provider-fake-model script) :tools (lambda (_) (benedict-tool-list))))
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
                    (should-not (benedict-store-published-head-p session))
                    (let ((requests (length (benedict-provider-fake-requests script))))
                      (should-error (benedict-session-submit session "again"))
                      (benedict-test-drain)
                      (should (= requests (length (benedict-provider-fake-requests script))))
                      (should (= effects (if (eq failed-role 'assistant) 0 1))))
                    (let ((history (benedict-store-effects-test--snapshot-session session)))
                      (should (= (length (benedict-recovery-unknown-tool-calls history))
                                 (if (eq failed-role 'assistant) 0 1)))))))
            (delete-directory root t)))))))

(ert-deftest benedict-store-effect-approval-pending-and-resolution-are-published ()
  (benedict-test-with-clean-registries
    (benedict-test-with-store-dir dir
      (let ((root (make-temp-file "benedict-effects-" t)) (effects 0) respond request)
        (unwind-protect
            (progn
              (benedict-deftool mutate :parameters nil :sync t
                :handler (lambda (_) (cl-incf effects) (benedict-tool-result :content "ok")))
              (let* ((script (benedict-provider-fake-script
                              '(((:tool-call mutate nil)) ((:text "done")))))
                     (session (benedict-store-new-session :model (benedict-provider-fake-model script) :tools (lambda (_) (benedict-tool-list)))))
                (benedict-approvals-attach session root nil
                 (lambda (shown callback) (setq request shown respond callback) nil))
                (benedict-test-with-manual-defer
                  (benedict-session-submit session "go")
                  (benedict-test-drain)
                  (should request)
                  (let* ((history (benedict-store-effects-test--snapshot-session session))
                         (unknown (benedict-recovery-unknown-operations history)))
                    (should (= (length unknown) 1))
                    (should (eq (plist-get (car unknown) :kind) 'approval))
                    (should (equal (plist-get (car unknown) :id)
                                   (benedict-approval-request-id request)))
                    (should (= (length (benedict-recovery-unknown-tool-calls history)) 1)))
                  (funcall respond (benedict-approval-request-id request) 'allow-session)
                  (benedict-test-drain)
                  (should (= effects 1))
                  (let ((history (benedict-store-effects-test--snapshot-session session)))
                    (should-not (benedict-recovery-unknown-operations history))
                    (should-not (benedict-recovery-unknown-tool-calls history)))
                  (benedict-store-close-session session))))
          (delete-directory root t))))))

(ert-deftest benedict-store-effect-process-pending-and-terminal-are-published ()
  (benedict-test-with-clean-registries
    (benedict-test-with-store-dir dir
      (let* ((root (make-temp-file "benedict-effects-" t))
             (benedict-artifacts-directory (make-temp-file "benedict-artifacts-" t))
             (session (benedict-store-new-session :model (benedict-test-model) :tools (lambda (_) (benedict-tool-list))))
             job)
        (unwind-protect
            (progn
              (setq job (plist-get (benedict-process-start
                                    session :cwd root :argv '("sh" "-c" "sleep 30")) :job-id))
              (let* ((history (benedict-store-effects-test--snapshot-session session))
                     (unknown (benedict-recovery-unknown-operations history)))
                (should (equal (plist-get (car unknown) :id) job))
                (should (eq (plist-get (car unknown) :status) 'unknown))
                (should-error (benedict-process-inspect history job) :type 'benedict-process-unknown))
              (benedict-process-cancel session job)
              (let ((deadline (+ (float-time) 5)))
                (while (and (benedict-recovery-unknown-operations
                             (benedict-store-effects-test--snapshot-session session))
                            (< (float-time) deadline))
                  (accept-process-output nil 0.05)))
              (should-not (benedict-recovery-unknown-operations
                           (benedict-store-effects-test--snapshot-session session)))
              (benedict-process-detach session)
              (benedict-store-close-session session))
          (ignore-errors (benedict-process-detach session))
          (delete-directory root t)
          (delete-directory benedict-artifacts-directory t))))))

(ert-deftest benedict-store-effect-approval-journal-failure-blocks-handler-and-grant ()
  (benedict-test-with-clean-registries
    (dolist (failed-state '(pending allow-session))
      (benedict-test-with-store-dir dir
        (let ((root (make-temp-file "benedict-effects-" t)) (effects 0) (prompts 0))
          (unwind-protect
              (progn
                (benedict-deftool mutate :parameters nil :sync t
                  :handler (lambda (_) (cl-incf effects) (benedict-tool-result :content "ok")))
                (let* ((script (benedict-provider-fake-script '(((:tool-call mutate nil)))))
                       (session (benedict-store-new-session :model (benedict-provider-fake-model script) :tools (lambda (_) (benedict-tool-list))))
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

(ert-deftest benedict-store-effect-process-journal-failure-prevents-spawn ()
  (benedict-test-with-clean-registries
    (benedict-test-with-store-dir dir
      (let* ((root (make-temp-file "benedict-effects-" t))
             (benedict-artifacts-directory (make-temp-file "benedict-artifacts-" t))
             (session (benedict-store-new-session :model (benedict-test-model) :tools (lambda (_) (benedict-tool-list))))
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

(ert-deftest benedict-store-effect-process-refuses-missing-persistence-hook ()
  (benedict-test-with-clean-registries
    (benedict-test-with-store-dir dir
      (let* ((root (make-temp-file "benedict-effects-" t))
             (benedict-artifacts-directory (make-temp-file "benedict-artifacts-" t))
             (session (benedict-store-new-session :model (benedict-test-model) :tools (lambda (_) (benedict-tool-list))))
             (store (benedict-store-for-session session))
             (spawns 0))
        (unwind-protect
            (progn
              (benedict-session-remove-hook session 'benedict-entry-end-functions #'benedict-store-on-entry-end)
              (cl-letf (((symbol-function 'make-process)
                         (lambda (&rest _) (cl-incf spawns))))
                (should-error (benedict-process-start session :cwd root :argv '("sh" "-c" "true")))
                (should (= spawns 0))
                (should (eq (benedict-store-state store) 'failed))))
          (delete-directory root t)
          (delete-directory benedict-artifacts-directory t))))))

(ert-deftest benedict-store-effect-select-pending-approval-never-restores-or-retries ()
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
                     (session (benedict-store-new-session :model (benedict-provider-fake-model script) :tools (lambda (_) (benedict-tool-list))))
                     (id (benedict-session-id session)))
                (benedict-approvals-attach session root nil
                 (lambda (request _respond) (setq old-request request) nil))
                (benedict-test-with-manual-defer
                  (benedict-session-submit session "go")
                  (benedict-test-drain)
                  (should old-request)
                  (let* ((tip (car (benedict-store-snapshot-tips (benedict-store-snapshot id))))
                         (benedict-store--live (make-hash-table :test #'equal))
                         (resumed (benedict-store-resume-session id :tip tip :model (benedict-provider-fake-model script) :tools (lambda (_) (benedict-tool-list))))
                         (again resumed))
                    (should (= (length (benedict-recovery-unknown-tool-calls resumed)) 1))
                    (should (equal (plist-get (car (benedict-recovery-unknown-operations resumed))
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
                    (benedict-store-close-session resumed))
                  (benedict-session-abort session)
                  (benedict-test-drain)
                  (benedict-store-close-session session))))
          (delete-directory root t))))))

(ert-deftest benedict-store-effect-sealed-pending-operation-needs-choice ()
  (benedict-test-with-clean-registries
    (dolist (kind '(approval process))
      (benedict-test-with-store-dir dir
        (let* ((root (make-temp-file "benedict-effects-" t))
               (session (benedict-store-new-session :model (benedict-test-model) :tools (lambda (_) (benedict-tool-list))))
               (id (benedict-session-id session)))
          (unwind-protect
              (progn
                (benedict-recovery-record-operation session kind "pending-1" 'pending)
                (benedict-store-close-session session)
                (let* ((condition (should-error (benedict-store-resume-session id :model (benedict-test-model))
                                                :type 'benedict-store-choice-required))
                       (resumed (benedict-store-resume-session id :tip (car (cadr condition)) :model (benedict-test-model))))
                  (should (eq (plist-get (car (benedict-recovery-unknown-operations resumed)) :kind)
                              kind))
                  (benedict-store-close-session resumed)))
            (delete-directory root t)))))))

(ert-deftest benedict-store-effect-reopen-does-not-restore-session-grants ()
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
                     (session (benedict-store-new-session :model (benedict-provider-fake-model script) :tools (lambda (_) (benedict-tool-list))))
                     (id (benedict-session-id session)))
                (benedict-approvals-attach session root nil
                 (lambda (request respond)
                   (cl-incf prompts)
                   (funcall respond (benedict-approval-request-id request) 'allow-session)))
                (benedict-test-with-manual-defer
                  (benedict-session-submit session "first")
                  (benedict-test-drain)
                  (should (= effects 1))
                  (benedict-store-close-session session)
                  (let* ((resumed (benedict-store-resume-session id :model (benedict-provider-fake-model script) :tools (lambda (_) (benedict-tool-list))))
                         (again resumed))
                    (benedict-approvals-attach again root nil
                     (lambda (request respond)
                       (cl-incf prompts)
                       (funcall respond (benedict-approval-request-id request) 'deny)))
                    (benedict-session-submit again "second")
                    (benedict-test-drain)
                    (should (= prompts 2))
                    (should (= effects 1))
                    (benedict-store-close-session resumed)))))
          (delete-directory root t))))))

(ert-deftest benedict-store-effect-process-terminal-publication-failure-remains-unknown ()
  (benedict-test-with-clean-registries
    (benedict-test-with-store-dir dir
      (let* ((root (make-temp-file "benedict-effects-" t))
             (benedict-artifacts-directory (make-temp-file "benedict-artifacts-" t))
             (session (benedict-store-new-session :model (benedict-test-model) :tools (lambda (_) (benedict-tool-list))))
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
              (let* ((history (benedict-store-effects-test--snapshot-session session))
                     (unknown (benedict-recovery-unknown-operations history)))
                (should (equal (plist-get (car unknown) :id) job)))
              (should-not (benedict-store-published-head-p session))
              (should-error (benedict-session-submit session "never dispatch")))
          (ignore-errors (benedict-process-detach session))
          (delete-directory root t)
          (delete-directory benedict-artifacts-directory t))))))

(ert-deftest benedict-store-effect-approval-rechecks-intent-at-handler-entry ()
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
                     (session (benedict-store-new-session :model (benedict-provider-fake-model script) :tools (lambda (_) (benedict-tool-list))))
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
                  (benedict-store-close-session session))))
          (delete-directory root t))))))

(ert-deftest benedict-store-effect-retired-writer-refuses-configuration ()
  "A failed association cannot be retried to reach later configuration."
  (benedict-test-with-clean-registries
    (benedict-test-with-store-dir dir
      (let* ((root (make-temp-file "benedict-effects-" t))
             (session (benedict-store-new-session :model (benedict-test-model)))
             (store (benedict-store-for-session session))
             (configured 0))
        (unwind-protect
            (progn
              (cl-letf (((symbol-function 'benedict-store--publish)
                         (lambda (&rest _) (error "publication failed"))))
                (should-error (benedict-distro--setup
                               session root nil (lambda (_) (cl-incf configured)))))
              (should (eq (benedict-store-state store) 'failed))
              (should-error (benedict-distro--setup
                             session root nil (lambda (_) (cl-incf configured))))
              (should (= configured 0))
              (should (eq (benedict-store-state store) 'failed)))
          (delete-directory root t))))))

(ert-deftest benedict-store-effect-missing-hook-never-publishes-association ()
  "A missing writer hook cannot make a project change durable or dispatch."
  (benedict-test-with-clean-registries
    (benedict-test-with-manual-defer
      (benedict-test-with-store-dir dir
        (let* ((root (make-temp-file "benedict-effects-" t))
               (script (benedict-provider-fake-script '(((:text "unexpected")))))
               (session (benedict-store-new-session :model (benedict-provider-fake-model script)))
               (store (benedict-store-for-session session)))
          (unwind-protect
              (progn
                (benedict-session-remove-hook session 'benedict-entry-end-functions
                                              #'benedict-store-on-entry-end)
                (should-error (benedict-project-bind session root) :type 'benedict-store-error)
                (should (eq (benedict-store-state store) 'failed))
                (should-not (benedict-store-published-head-p session))
                (benedict-session-submit session "never dispatch")
                (benedict-test-drain)
                (should-not (benedict-provider-fake-requests script)))
            (delete-directory root t)))))))

(ert-deftest benedict-store-effect-rewritten-identities-answer-original-calls ()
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
                       (session (benedict-store-new-session :model (benedict-provider-fake-model script) :tools (lambda (_) (benedict-tool-list)))))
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
                    (let* ((history (benedict-store-effects-test--snapshot-session session))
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
                    (benedict-store-close-session session))))
            (delete-directory root t)))))))

(provide 'benedict-store-effects-test)
;;; benedict-store-effects-test.el ends here
