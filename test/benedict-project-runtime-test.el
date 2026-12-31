;;; benedict-project-runtime-test.el --- Project runtime directory -*- lexical-binding: t; -*-

;;; Code:
(require 'test-helper)
(require 'benedict-process)
(require 'benedict-distro)

(defconst benedict-project-runtime-test--eval-tool (benedict-tool-get 'eval-elisp))
(defconst benedict-project-runtime-test--process-tool (benedict-tool-get 'process-start))

(ert-deftest benedict-project-runtime-binds-provider-and-delayed-tool ()
  "A standalone binding survives buffer changes and suspended dispatch."
  (benedict-test-with-clean-registries
    (benedict-test-with-manual-defer
      (let* ((root (file-name-as-directory (make-temp-file "benedict-runtime-root-" t)))
             (ambient (file-name-as-directory (make-temp-file "benedict-runtime-ambient-" t)))
             (script (benedict-provider-fake-script
                      '(((:tool-call runtime-cwd nil)) ((:text "done")))))
             session
             (original (symbol-function 'benedict-provider-stream))
             held-prepare held-dispatch provider-cwd tool-cwd tool-text)
        (unwind-protect
            (progn
              (with-temp-file (expand-file-name "marker" root) (insert "project"))
              (with-temp-file (expand-file-name "marker" ambient) (insert "ambient"))
              (benedict-tool-register
               (benedict-tool-create :id 'runtime-cwd :description "Observe cwd."
                                     :parameters nil :sync t
                                     :handler (lambda (_)
                                                (setq tool-cwd default-directory
                                                      tool-text (with-temp-buffer
                                                                  (insert-file-contents "marker")
                                                                  (buffer-string)))
                                                (benedict-tool-result :content tool-text))))
              (setq session (benedict-session-create :model (benedict-provider-fake-model script)
                                                      :tools '(runtime-cwd)))
              (benedict-project-bind session root)
              (benedict-project-bind session root)
              (benedict-session-add-hook
               session 'benedict-request-prepare-functions
               (lambda (request next _fail)
                 (unless held-prepare
                   (setq held-prepare (lambda () (funcall next request))))
                 (when (eq held-prepare 'resumed) (funcall next request))) -50)
              (benedict-session-add-hook
               session 'benedict-tool-dispatch-functions
               (lambda (invocation next)
                 (setq held-dispatch (lambda () (funcall next invocation)))) -50)
              (cl-letf (((symbol-function 'benedict-provider-stream)
                         (lambda (model request handler)
                           (setq provider-cwd default-directory)
                           (funcall original model request handler))))
                (with-temp-buffer
                  (setq default-directory ambient)
                  (benedict-session-submit session "go")
                  (benedict-test-run-until (lambda () (functionp held-prepare)))
                  (let ((continue held-prepare))
                    (setq held-prepare 'resumed)
                    (funcall continue))
                  (benedict-test-run-until (lambda () held-dispatch))
                  (funcall held-dispatch)
                  (benedict-test-drain)))
              (should-not (benedict-session-last-error session))
              (should (equal provider-cwd root))
              (should (equal tool-cwd root))
              (should (equal tool-text "project")))
          (delete-directory root t)
          (delete-directory ambient t))))))

(ert-deftest benedict-project-runtime-aligns-process-and-eval-across-bindings ()
  "Relative process cwd and eval follow relocation and explicit detachment."
  (benedict-test-with-clean-registries
    (benedict-test-with-manual-defer
      (let* ((base (make-temp-file "benedict-runtime-all-" t))
             (first (file-name-as-directory (expand-file-name "first" base)))
             (second (file-name-as-directory (expand-file-name "second" base)))
             (ambient (file-name-as-directory (expand-file-name "ambient" base)))
             (benedict-artifacts-directory (expand-file-name "artifacts" base))
             (script (benedict-provider-fake-script
                      '(((:tool-call process-start (:cwd "." :shell "true" :yield_ms 0))
                         (:tool-call eval-elisp (:form "default-directory")))
                        ((:text "done"))
                        ((:tool-call eval-elisp (:form "default-directory")))
                        ((:text "done"))
                        ((:tool-call eval-elisp (:form "default-directory")))
                        ((:text "done")))))
             session)
        (unwind-protect
            (progn
              (mapc (lambda (dir) (make-directory dir t)) (list first second ambient))
              (benedict-tool-register benedict-project-runtime-test--process-tool)
              (benedict-tool-register benedict-project-runtime-test--eval-tool)
              (setq session (benedict-session-create
                             :model (benedict-provider-fake-model script)
                             :tools '(process-start eval-elisp)))
              (benedict-eval-attach session :project-root first)
              (benedict-project-bind session first)
              (with-temp-buffer
                (setq default-directory ambient)
                (benedict-session-submit session "first")
                (benedict-test-drain)
                (should-not (benedict-session-last-error session))
                (let* ((request (cadr (benedict-provider-fake-requests script)))
                       (entries (seq-filter #'benedict-entry-tool-result-p
                                            (plist-get request :entries)))
                       (results (mapcan #'benedict-entry-tool-results entries)))
                  (should (= (length results) 2))
                  (should-not (seq-some (lambda (result) (plist-get result :error-p)) results))
                  (should (equal (plist-get (read (plist-get (car results) :content)) :cwd) first))
                  (should (equal (plist-get (cadr results) :content) (prin1-to-string first))))
                (benedict-project-bind session second)
                (benedict-session-submit session "relocated")
                (benedict-test-drain)
                (should-not (benedict-session-last-error session))
                (let* ((entry (car (last (seq-filter #'benedict-entry-tool-result-p
                                                    (benedict-session-path session)))))
                       (result (car (benedict-entry-tool-results entry))))
                  (should (equal (plist-get result :content) (prin1-to-string second))))
                (benedict-project-bind session nil)
                (benedict-session-submit session "detached")
                (benedict-test-drain)
                (should-not (benedict-session-last-error session))
                (let* ((entry (car (last (seq-filter #'benedict-entry-tool-result-p
                                                    (benedict-session-path session)))))
                       (result (car (benedict-entry-tool-results entry))))
                  (should (equal (plist-get result :content) (prin1-to-string ambient))))))
          (when session (benedict-process-detach session))
          (delete-directory base t))))))

(ert-deftest benedict-project-runtime-binds-approved-handler-after-resume ()
  "An asynchronously approved handler runs in the captured root."
  (benedict-test-with-clean-registries
    (benedict-test-with-manual-defer
      (let* ((root (file-name-as-directory (make-temp-file "benedict-runtime-approve-" t)))
             (ambient (file-name-as-directory (make-temp-file "benedict-runtime-outside-" t)))
             (script (benedict-provider-fake-script
                      '(((:tool-call runtime-approved nil)) ((:text "done")))))
             session request respond seen)
        (unwind-protect
            (progn
              (benedict-tool-register
               (benedict-tool-create :id 'runtime-approved :description "Observe cwd."
                                     :parameters nil :sync t
                                     :handler (lambda (_) (setq seen default-directory)
                                                (benedict-tool-result :content "ok"))))
              (setq session (benedict-session-create :model (benedict-provider-fake-model script)
                                                      :tools '(runtime-approved)))
              (benedict-project-bind session root)
              (benedict-approvals-attach session root nil
               (lambda (shown callback) (setq request shown respond callback) nil))
              (with-temp-buffer
                (setq default-directory ambient)
                (benedict-session-submit session "go")
                (benedict-test-run-until (lambda () request))
                (funcall respond (benedict-approval-request-id request) 'allow-once)
                (benedict-test-drain))
              (should-not (benedict-session-last-error session))
              (should (equal seen root)))
          (delete-directory root t)
          (delete-directory ambient t))))))

(ert-deftest benedict-project-runtime-rejects-rebind-during-approval ()
  "An approval cannot be redirected by changing or detaching the project."
  (benedict-test-with-clean-registries
    (benedict-test-with-manual-defer
      (let* ((first (file-name-as-directory (make-temp-file "benedict-approval-first-" t)))
             (second (file-name-as-directory (make-temp-file "benedict-approval-second-" t)))
             (script (benedict-provider-fake-script
                      '(((:tool-call approved-write nil)) ((:text "done")))))
             session request respond)
        (unwind-protect
            (progn
              (benedict-tool-register
               (benedict-tool-create
                :id 'approved-write :description "Write a relative file."
                :parameters nil :sync t
                :handler (lambda (_)
                           (with-temp-file "approved.txt" (insert "approved"))
                           (benedict-tool-result :content "done"))))
              (setq session (benedict-session-create :model (benedict-provider-fake-model script)
                                                      :tools '(approved-write)))
              (benedict-project-bind session first)
              (benedict-approvals-attach session first nil
               (lambda (shown callback) (setq request shown respond callback) nil))
              (benedict-session-submit session "go")
              (benedict-test-run-until (lambda () request))
              (let ((head (benedict-session-head session)))
                (dolist (directory (list second nil first))
                  (should-error (benedict-project-bind session directory)
                                :type 'benedict-project-error)
                  (should (equal head (benedict-session-head session)))
                  (should (equal first (benedict-session-get session :benedict-project-root)))
                  (should-not (benedict-session-get session :benedict-project-bind-uncertain))))
              (funcall respond (benedict-approval-request-id request) 'allow-once)
              (benedict-test-drain)
              (should-not (benedict-session-last-error session))
              (should (file-exists-p (expand-file-name "approved.txt" first)))
              (should-not (file-exists-p (expand-file-name "approved.txt" second))))
          (delete-directory first t)
          (delete-directory second t))))))

(ert-deftest benedict-project-runtime-bind-requires-idle-run-lifecycle ()
  "Preparation, stopping and idle terminal notification all reject binding."
  (benedict-test-with-clean-registries
    (benedict-test-with-manual-defer
      (let* ((first (file-name-as-directory (make-temp-file "benedict-bind-lifecycle-a-" t)))
             (second (file-name-as-directory (make-temp-file "benedict-bind-lifecycle-b-" t)))
             (script (benedict-provider-fake-script '(((:text "done")))))
             (session (benedict-session-create :model (benedict-provider-fake-model script)))
             held terminal-checked)
        (unwind-protect
            (progn
              (benedict-project-bind session first)
              (benedict-session-set-terminal-hook
               session 'benedict-request-prepare-functions
               (lambda (request next _fail) (setq held (lambda () (funcall next request))) nil))
              (benedict-session-add-hook
               session 'benedict-run-end-functions
               (lambda (owner)
                 (should (eq (benedict-session-state owner) 'idle))
                 (should (benedict-session-run owner))
                 (should-error (benedict-project-bind owner second) :type 'benedict-project-error)
                 (setq terminal-checked t)))
              (benedict-session-submit session "go")
              (benedict-test-run-until (lambda () held))
              (let ((head (benedict-session-head session)))
                (should-error (benedict-project-bind session second) :type 'benedict-project-error)
                (should (equal head (benedict-session-head session)))
                (benedict-session-abort session)
                (should (eq (benedict-session-state session) 'stopping))
                (should-error (benedict-project-bind session nil) :type 'benedict-project-error)
                (should (equal head (benedict-session-head session))))
              (benedict-test-drain)
              (should terminal-checked)
              (should-not (benedict-session-get session :benedict-project-bind-uncertain))
              (should (equal (benedict-project-bind session second) second)))
          (delete-directory first t)
          (delete-directory second t))))))

(ert-deftest benedict-project-runtime-stored-approval-resumes-without-new-association ()
  "A restored project retains its root during delayed approval without new events."
  (benedict-test-with-clean-registries
    (benedict-test-with-manual-defer
      (benedict-test-with-store-dir directory
        (let* ((root (file-name-as-directory (make-temp-file "benedict-runtime-workspace-" t)))
               (ambient (file-name-as-directory (make-temp-file "benedict-runtime-outside-" t)))
               (script (benedict-provider-fake-script
                        '(((:tool-call runtime-workspace nil)) ((:text "done")))))
               session request respond seen)
          (unwind-protect
              (progn
                (benedict-tool-register
                 (benedict-tool-create :id 'runtime-workspace :description "Observe cwd."
                                       :parameters nil :sync t
                                       :handler (lambda (_) (setq seen default-directory)
                                                  (benedict-tool-result :content "ok"))))
                (let* ((model (benedict-provider-fake-model script))
                       (configure (lambda (s)
                                    (setf (benedict-session-tool-selection s)
                                          '(runtime-workspace)))))
                  (setq session (benedict-distro-new-session
                                 :directory root :model model :configure configure))
                  (let ((id (benedict-session-id session)))
                    (benedict-store-close-session session)
                    (setq session (benedict-distro-resume-session
                                   id :model model :configure configure)))
                  (let ((associations (seq-count
                                       (lambda (entry)
                                         (benedict-entry-meta-member
                                          entry :benedict-project-association))
                                       (benedict-session-path session))))
                    (should (= associations 1))
                    (benedict-approvals-attach session root nil
                     (lambda (shown callback) (setq request shown respond callback) nil))
                    (with-temp-buffer
                      (setq default-directory ambient)
                      (benedict-session-submit session "go")
                      (benedict-test-run-until (lambda () request))
                      (funcall respond (benedict-approval-request-id request) 'allow-once)
                      (benedict-test-drain))
                    (should-not (benedict-session-last-error session))
                    (should (equal seen root))
                    (should (= associations
                               (seq-count
                                (lambda (entry)
                                  (benedict-entry-meta-member entry :benedict-project-association))
                                (benedict-session-path session)))))))
            (when session (benedict-store-close-session session))
            (delete-directory root t)
            (delete-directory ambient t)))))))

(ert-deftest benedict-project-runtime-blocks-disappeared-root-before-dispatch ()
  "A removed root cannot fall back to the resuming buffer during dispatch."
  (benedict-test-with-clean-registries
    (benedict-test-with-manual-defer
      (let* ((root (file-name-as-directory (make-temp-file "benedict-runtime-gone-" t)))
             (script (benedict-provider-fake-script '(((:tool-call runtime-effect nil)))))
             session held effects)
        (unwind-protect
            (progn
              (benedict-tool-register
               (benedict-tool-create :id 'runtime-effect :description "Observe effect."
                                     :parameters nil :sync t
                                     :handler (lambda (_) (setq effects t)
                                                (benedict-tool-result :content "ran"))))
              (setq session (benedict-session-create :model (benedict-provider-fake-model script)
                                                      :tools '(runtime-effect)))
              (benedict-project-bind session root)
              (benedict-session-add-hook
               session 'benedict-tool-dispatch-functions
               (lambda (invocation next) (setq held (lambda () (funcall next invocation)))) -50)
              (benedict-session-submit session "go")
              (benedict-test-run-until (lambda () held))
              (delete-directory root t)
              (funcall held)
              (benedict-test-drain)
              (should-not effects)
              (should (eq (car (benedict-session-last-error session)) 'benedict-project-error)))
          (when (file-directory-p root) (delete-directory root t)))))))

(ert-deftest benedict-project-runtime-rechecks-root-after-approval ()
  "Removal while an approval is pending cannot execute in another directory."
  (benedict-test-with-clean-registries
    (benedict-test-with-manual-defer
      (let* ((root (file-name-as-directory (make-temp-file "benedict-runtime-approve-gone-" t)))
             (script (benedict-provider-fake-script '(((:tool-call runtime-vanished nil)))))
             session request respond effect)
        (unwind-protect
            (progn
              (benedict-tool-register
               (benedict-tool-create :id 'runtime-vanished :description "Observe effect."
                                     :parameters nil :sync t
                                     :handler (lambda (_) (setq effect t)
                                                (benedict-tool-result :content "ran"))))
              (setq session (benedict-session-create :model (benedict-provider-fake-model script)
                                                      :tools '(runtime-vanished)))
              (benedict-project-bind session root)
              (benedict-approvals-attach session root nil
               (lambda (shown callback) (setq request shown respond callback) nil))
              (benedict-session-submit session "go")
              (benedict-test-run-until (lambda () request))
              (delete-directory root t)
              (funcall respond (benedict-approval-request-id request) 'allow-once)
              (benedict-test-drain)
              (should-not effect)
              (should (eq (car (benedict-session-last-error session)) 'benedict-project-error)))
          (when (file-directory-p root) (delete-directory root t)))))))

(ert-deftest benedict-project-runtime-rechecks-after-terminal-preparation ()
  "A suspended terminal preparation cannot drop or reuse a missing root."
  (benedict-test-with-clean-registries
    (benedict-test-with-manual-defer
      (let* ((root (file-name-as-directory (make-temp-file "benedict-runtime-terminal-" t)))
             (ambient (file-name-as-directory (make-temp-file "benedict-runtime-outside-" t)))
             (script (benedict-provider-fake-script '(((:text "done")))))
             (session (benedict-session-create :model (benedict-provider-fake-model script)))
             (original (symbol-function 'benedict-provider-stream)) held seen)
        (unwind-protect
            (progn
              (benedict-project-bind session root)
              (benedict-session-set-terminal-hook
               session 'benedict-request-prepare-functions
               (lambda (request next _fail) (setq held (lambda () (funcall next request))) nil))
              (cl-letf (((symbol-function 'benedict-provider-stream)
                         (lambda (model request handler)
                           (setq seen default-directory)
                           (funcall original model request handler))))
                (with-temp-buffer
                  (setq default-directory ambient)
                  (benedict-session-submit session "go")
                  (benedict-test-run-until (lambda () held))
                  (funcall held)
                  (benedict-test-drain)
                  (should (equal seen root))
                  (setq held nil)
                  (benedict-session-submit session "again")
                  (benedict-test-run-until (lambda () held))
                  (delete-directory root t)
                  (funcall held)
                  (benedict-test-drain)))
              (should (= 1 (length (benedict-provider-fake-requests script))))
              (should (eq (car (benedict-session-last-error session)) 'benedict-project-error)))
          (when (file-directory-p root) (delete-directory root t))
          (delete-directory ambient t))))))

(ert-deftest benedict-project-runtime-swallowed-root-error-fails-resumed-request ()
  "A wrapper cannot swallow a missing root and leave preparation waiting."
  (benedict-test-with-clean-registries
    (benedict-test-with-manual-defer
      (let* ((root (file-name-as-directory (make-temp-file "benedict-runtime-swallow-" t)))
             (script (benedict-provider-fake-script '(((:text "must not run")))))
             (session (benedict-session-create :model (benedict-provider-fake-model script)))
             held caught)
        (unwind-protect
            (progn
              (benedict-project-bind session root)
              (benedict-session-add-hook
               session 'benedict-operation-context-functions
               (lambda (_session next)
                 (condition-case nil (funcall next)
                   (benedict-project-error (setq caught t)))) -100)
              (benedict-session-set-terminal-hook
               session 'benedict-request-prepare-functions
               (lambda (request next _fail) (setq held (lambda () (funcall next request))) nil))
              (benedict-session-submit session "go")
              (benedict-test-run-until (lambda () held))
              (delete-directory root t)
              (funcall held)
              (benedict-test-drain)
              (should caught)
              (should (eq (benedict-session-state session) 'idle))
              (should-not (benedict-session-run session))
              (should (eq (car (benedict-session-last-error session)) 'benedict-session-error))
              (should-not (benedict-provider-fake-requests script))
              (funcall held)
              (benedict-test-drain)
              (should-not (benedict-provider-fake-requests script)))
          (when (file-directory-p root) (delete-directory root t)))))))

(ert-deftest benedict-project-runtime-swallowed-root-error-fails-resumed-dispatch ()
  "A wrapper cannot swallow a missing root and leave tool dispatch waiting."
  (benedict-test-with-clean-registries
    (benedict-test-with-manual-defer
      (let* ((root (file-name-as-directory (make-temp-file "benedict-runtime-swallow-" t)))
             (script (benedict-provider-fake-script '(((:tool-call runtime-swallow nil)))))
             session held caught effect)
        (unwind-protect
            (progn
              (benedict-tool-register
               (benedict-tool-create :id 'runtime-swallow :description "Observe effect."
                                     :parameters nil :sync t
                                     :handler (lambda (_) (setq effect t)
                                                (benedict-tool-result :content "ran"))))
              (setq session (benedict-session-create :model (benedict-provider-fake-model script)
                                                      :tools '(runtime-swallow)))
              (benedict-project-bind session root)
              (benedict-session-add-hook
               session 'benedict-operation-context-functions
               (lambda (_session next)
                 (condition-case nil (funcall next)
                   (benedict-project-error (setq caught t)))) -100)
              (benedict-session-set-terminal-hook
               session 'benedict-tool-dispatch-functions
               (lambda (invocation next) (setq held (lambda () (funcall next invocation)))))
              (benedict-session-submit session "go")
              (benedict-test-run-until (lambda () held))
              (delete-directory root t)
              (funcall held)
              (benedict-test-drain)
              (should caught)
              (should (eq (benedict-session-state session) 'idle))
              (should-not (benedict-session-run session))
              (should (eq (car (benedict-session-last-error session)) 'benedict-session-error))
              (should-not effect)
              (funcall held)
              (benedict-test-drain)
              (should-not effect))
          (when (file-directory-p root) (delete-directory root t)))))))

(ert-deftest benedict-project-runtime-swallowed-error-cannot-fail-replacement ()
  "A swallowed root error cannot make an old continuation fail a new run."
  (dolist (stage '(prepare dispatch))
    (benedict-test-with-clean-registries
      (benedict-test-with-manual-defer
        (let* ((root (file-name-as-directory (make-temp-file "benedict-runtime-replaced-" t)))
               (script (benedict-provider-fake-script
                        (if (eq stage 'prepare)
                            '(((:text "replacement")))
                          '(((:tool-call runtime-old nil)) ((:text "replacement"))))))
               session held terminal wrapper caught effect)
          (unwind-protect
              (progn
                (benedict-tool-register
                 (benedict-tool-create :id 'runtime-old :description "Never execute."
                                       :parameters nil :sync t
                                       :handler (lambda (_) (setq effect t)
                                                  (benedict-tool-result :content "ran"))))
                (setq session (benedict-session-create :model (benedict-provider-fake-model script)
                                                        :tools '(runtime-old)))
                (benedict-project-bind session root)
                (if (eq stage 'prepare)
                    (progn
                      (setq terminal (lambda (request next _fail)
                                       (setq held (lambda () (funcall next request))) nil))
                      (benedict-session-set-terminal-hook
                       session 'benedict-request-prepare-functions terminal))
                  (setq terminal (lambda (invocation next)
                                   (setq held (lambda () (funcall next invocation)))))
                  (benedict-session-set-terminal-hook
                   session 'benedict-tool-dispatch-functions terminal))
                (setq wrapper
                      (lambda (_session next)
                        (condition-case nil (funcall next)
                          (benedict-project-error
                           (setq caught t)
                           (benedict-session-remove-hook
                            session 'benedict-operation-context-functions wrapper)
                           (benedict-session-clear-terminal-hook
                            session (if (eq stage 'prepare)
                                        'benedict-request-prepare-functions
                                      'benedict-tool-dispatch-functions) terminal)
                           (benedict-session-abort session)
                           (benedict-test-drain)
                           (benedict-project-bind session nil)
                           (benedict-session-submit session "replacement")))))
                (benedict-session-add-hook session 'benedict-operation-context-functions wrapper -100)
                (benedict-session-submit session "old")
                (benedict-test-run-until (lambda () held))
                (delete-directory root t)
                (funcall held)
                (funcall held)
                (benedict-test-drain)
                (should caught)
                (should-not effect)
                (should (eq (benedict-session-state session) 'idle))
                (should-not (benedict-session-last-error session))
                (should (equal (benedict-entry-text (car (last (benedict-session-path session))))
                               "replacement"))
                (should (= (length (benedict-provider-fake-requests script))
                           (if (eq stage 'prepare) 1 2))))
            (when (file-directory-p root) (delete-directory root t))))))))

(ert-deftest benedict-project-runtime-blocks-uncertain-bind ()
  "An uncertain association cannot continue under the old root."
  (benedict-test-with-clean-registries
    (benedict-test-with-manual-defer
      (let* ((root (file-name-as-directory (make-temp-file "benedict-runtime-uncertain-" t)))
             (script (benedict-provider-fake-script '(((:text "must not run")))))
             (session (benedict-session-create :model (benedict-provider-fake-model script))))
        (unwind-protect
            (progn
              (benedict-project-bind session root)
              (benedict-session-add-hook session 'benedict-entry-end-functions
                                         (lambda (_session _entry) (error "failed association")))
              (should-error (benedict-project-bind session nil))
              (setf (benedict-session-hooks session)
                    (assq-delete-all 'benedict-entry-end-functions (benedict-session-hooks session)))
              (benedict-session-submit session "go")
              (benedict-test-drain)
              (should-not (benedict-provider-fake-requests script))
              (should (eq (car (benedict-session-last-error session)) 'benedict-project-error)))
          (delete-directory root t))))))

(provide 'benedict-project-runtime-test)
;;; benedict-project-runtime-test.el ends here
