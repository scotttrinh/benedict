;;; benedict-models-test.el --- Model selection behavior  -*- lexical-binding: t; -*-

;;; Code:

(require 'ert)
(require 'test-helper)
(require 'benedict-models)
(require 'benedict-distro)

(ert-deftest benedict-models-completion-orders-available-favorites-first ()
  "Completion promotes available favorites without transport or credentials."
  (benedict-test-with-clean-registries
    (benedict-test-with-temp-cache
      (benedict-provider-unregister 'vercel-ai-gateway)
      (let* ((catalog-requests 0)
             (credential-requests 0)
             (a (benedict-test-model :id "a"))
             (b (benedict-test-model :id "b"))
             (benedict-models-favorites '("fake/b" "missing/nope"))
             (choices
              (cl-letf (((symbol-function 'benedict-http-request-sync)
                         (lambda (&rest _)
                           (cl-incf catalog-requests)
                           (list :error "fixture transport failed" :reason 'process)))
                        ((symbol-function 'benedict-auth-resolve)
                         (lambda (_provider callback)
                           (cl-incf credential-requests)
                           (funcall callback nil (list :error "fixture credential unavailable"
                                                       :reason 'missing)))))
                (benedict-models-completion-table))))
        (should (zerop catalog-requests))
        (should (zerop credential-requests))
        (should (equal choices (list (cons "fake/b" b) (cons "fake/a" a))))))))

(ert-deftest benedict-models-switch-is-idle-visible-and-cancels-retry ()
  "A switch is an idle durable transcript operation and invalidates retry."
  (benedict-test-with-clean-registries
    (let* ((old (benedict-provider-fake-model
                 (benedict-provider-fake-script nil) :id "old"))
           (new (benedict-provider-fake-model
                 (benedict-provider-fake-script nil) :id "new"))
           (session (benedict-session-create :model old))
           (timer (run-at-time 3600 nil #'ignore)))
      (unwind-protect
          (progn
            (puthash session (list :attempt 1 :timer timer) benedict-retry--states)
            (benedict-models-switch session new)
            (should (eq (benedict-session-model session) new))
            (should-not (benedict-retry-pending-p session))
            (let ((note (car (last (benedict-session-path session)))))
              (should (eq (benedict-entry-role note) 'note))
              (should (equal (plist-get
                              (benedict-entry-meta-get note :benedict-model-switch)
                              :to)
                             "fake/new")))
            (setf (benedict-session-state session) 'provider-wait)
            (should-error (benedict-models-switch session old) :type 'user-error))
        (when (timerp timer) (cancel-timer timer))))))

(ert-deftest benedict-models-switch-rechecks-idle-run-after-catalog-callbacks ()
  "Reentrant catalog resolution cannot mutate an active session switch."
  (benedict-test-with-clean-registries
    (let* ((old (benedict-provider-fake-model
                 (benedict-provider-fake-script nil) :id "old"))
           (new (benedict-provider-fake-model
                 (benedict-provider-fake-script nil) :id "new"))
           (session (benedict-session-create :model old))
           (timer (run-at-time 3600 nil #'ignore))
           (controls '(:reasoning high))
           (head (benedict-session-head session)))
      (unwind-protect
          (progn
            (benedict-session-put session :benedict-model-controls controls)
            (puthash session (list :attempt 1 :timer timer) benedict-retry--states)
            (let ((resolve (symbol-function 'benedict-model-resolve)))
              (cl-letf (((symbol-function 'benedict-model-resolve)
                         (lambda (spec)
                           (setf (benedict-session-state session) 'provider-wait)
                           (funcall resolve spec))))
                (should-error (benedict-models-switch session new)
                              :type 'user-error)))
            (should (eq (benedict-session-model session) old))
            (should (eq (benedict-session-head session) head))
            (should (equal (benedict-models-controls session) controls))
            (should (benedict-retry-pending-p session)))
        (when (timerp timer) (cancel-timer timer))))))

(ert-deftest benedict-models-switch-rejects-completed-reentrant-run ()
  "A complete reentrant run changes the epoch and invalidates a switch."
  (benedict-test-with-clean-registries
    (benedict-test-with-manual-defer
      (let* ((old (benedict-provider-fake-model
                   (benedict-provider-fake-script '(((:text "reentrant"))))
                   :id "old"))
             (new (benedict-provider-fake-model
                   (benedict-provider-fake-script nil) :id "new"))
             (session (benedict-session-create :model old))
             (timer (run-at-time 3600 nil #'ignore))
             (controls '(:reasoning high)))
        (unwind-protect
            (progn
              (benedict-session-put session :benedict-model-controls controls)
              (puthash session (list :attempt 1 :timer timer) benedict-retry--states)
              (let ((resolve (symbol-function 'benedict-model-resolve)))
                (cl-letf (((symbol-function 'benedict-model-resolve)
                           (lambda (spec)
                             (benedict-session-submit session "nested")
                             (benedict-test-drain)
                             (funcall resolve spec))))
                  (should-error (benedict-models-switch session new)
                                :type 'user-error)))
              (should (eq (benedict-session-model session) old))
              (should (equal (benedict-models-controls session) controls))
              (should (benedict-retry-pending-p session))
              (should-not (seq-some
                           (lambda (entry)
                             (benedict-entry-meta-get entry :benedict-model-switch))
                           (benedict-session-path session))))
          (when (timerp timer) (cancel-timer timer)))))))

(ert-deftest benedict-chat-new-project-session-uses-default-distro ()
  "The outside-facing interactive constructor assembles the default runtime."
  (benedict-test-with-clean-registries
    (benedict-test-with-store-dir store-dir
      (let* ((root (make-temp-file "benedict-default-distro-" t))
             (model (benedict-provider-fake-model
                     (benedict-provider-fake-script nil) :id "default")))
        (unwind-protect
            (cl-letf (((symbol-function 'benedict-chat-for-session)
                       (lambda (_session) (get-buffer-create " *distro-test*"))))
              (let* ((workspace (benedict-chat-new-project-session root model))
                     (session (benedict-workspace-session workspace))
                     (config (benedict-workspace-configuration workspace)))
                (should (equal (plist-get config :extensions)
                               benedict-distro-default-extensions))
                (should (benedict-session-get session :benedict-approvals))
                (should (memq #'benedict-process--on-run-end
                              (benedict-session-hook-functions
                               session 'benedict-run-end-functions)))
                (should (eq (cdr (assq 'benedict-request-filter-functions
                                       (benedict-session-terminal-hooks session)))
                            #'benedict-models--request-controls))
                (should benedict-retry--installed)))
          (when (get-buffer " *distro-test*") (kill-buffer " *distro-test*"))
          (delete-directory root t))))))

(ert-deftest benedict-chat-resume-loads-default-distro-in-fresh-image ()
  "The chat resume autoload registers distro assemblers before reconstruction."
  (benedict-test-with-clean-registries
    (benedict-test-with-store-dir store-dir
      (let* ((root (make-temp-file "benedict-fresh-resume-" t))
             (model (benedict-provider-fake-model
                     (benedict-provider-fake-script nil) :id "fresh"))
             (workspace (benedict-distro-new-project-session
                         :directory root :model model))
             (id (benedict-session-id (benedict-workspace-session workspace))))
        (unwind-protect
            (progn
              (unload-feature 'benedict-distro t)
              (setq benedict-workspace-extension-assemblers nil)
              (autoload 'benedict-distro-resume-project-session
                "benedict-distro" nil nil)
              (cl-letf (((symbol-function 'benedict-chat-for-session)
                         (lambda (_session) (get-buffer-create " *fresh-resume*"))))
                (let* ((resumed (benedict-chat-resume-project-session id))
                       (session (benedict-workspace-session resumed)))
                  (should-not (benedict-workspace-issues resumed))
                  (should (benedict-session-get session :benedict-approvals))
                  (should (assq 'process benedict-workspace-extension-assemblers))
                  (should (assq 'models benedict-workspace-extension-assemblers)))))
          (require 'benedict-distro)
          (when (get-buffer " *fresh-resume*") (kill-buffer " *fresh-resume*"))
          (delete-directory root t))))))

(ert-deftest benedict-models-switch-persists-through-workspace-resume ()
  "The latest switch configuration reconstructs the selected model."
  (benedict-test-with-clean-registries
    (benedict-test-with-store-dir store-dir
      (let* ((root (make-temp-file "benedict-model-switch-" t))
             (old (benedict-provider-fake-model
                   (benedict-provider-fake-script nil) :id "old"))
             (new (benedict-provider-fake-model
                   (benedict-provider-fake-script nil) :id "new")))
        (unwind-protect
            (let* ((workspace (benedict-workspace-create :directory root :model old))
                   (session (benedict-workspace-session workspace))
                   (id (benedict-session-id session)))
              (benedict-models-switch session new)
              (let* ((resumed (benedict-workspace-resume id))
                     (again (benedict-workspace-session resumed)))
                (should (equal (benedict-model-id (benedict-session-model again)) "new"))
                (should (seq-some
                         (lambda (entry)
                           (benedict-entry-meta-get entry :benedict-model-switch))
                         (benedict-session-path again)))))
          (delete-directory root t))))))

(ert-deftest benedict-models-controls-require-explicit-model-support ()
  "Controls are offered and sent only when current metadata declares them."
  (benedict-test-with-clean-registries
    (let* ((plain (benedict-provider-fake-model
                   (benedict-provider-fake-script nil) :id "plain"))
           (capable (benedict-provider-fake-model
                     (benedict-provider-fake-script nil) :id "capable"
                     :compat '(:reasoning-controls (low high)
                               :output-controls (low medium high))))
           (session (benedict-session-create :model plain)))
      (should-error (benedict-models-set-control session 'reasoning 'high)
                    :type 'benedict-models-control-unsupported)
      (setf (benedict-session-model session) capable)
      (benedict-models-set-control session 'reasoning 'high)
      (benedict-models-set-control session 'output 'medium)
      (should (equal (plist-get
                      (benedict-models--request-controls
                       (list :entries nil :model capable) capable session)
                      :model-controls)
                     '(:reasoning high :output medium)))
      (benedict-models-switch session plain)
      (should-not (benedict-models-controls session)))))

(ert-deftest benedict-models-controls-follow-final-routed-model ()
  "Routing to an unsupported model strips session-model controls."
  (benedict-test-with-clean-registries
    (let* ((capable (benedict-provider-fake-model
                     (benedict-provider-fake-script nil) :id "capable"
                     :compat '(:reasoning-controls (high))))
           (routed (benedict-provider-fake-model
                    (benedict-provider-fake-script nil) :id "routed"))
           (session (benedict-session-create :model capable)))
      (benedict-session-put session :benedict-model-controls '(:reasoning high))
      (should-not
       (plist-get (benedict-models--request-controls
                   (list :model routed) capable session)
                  :model-controls)))))

(ert-deftest benedict-models-controls-run-after-late-max-depth-router ()
  "The terminal control filter observes the model from the latest router."
  (benedict-test-with-clean-registries
    (let* ((capable (benedict-provider-fake-model
                     (benedict-provider-fake-script nil) :id "capable"
                     :compat '(:reasoning-controls (high))))
           (routed (benedict-provider-fake-model
                    (benedict-provider-fake-script nil) :id "routed"))
           (session (benedict-session-create :model capable)))
      (benedict-session-put session :benedict-model-controls '(:reasoning high))
      (benedict-session-set-terminal-hook
       session 'benedict-request-filter-functions #'benedict-models--request-controls)
      (benedict-session-add-hook
       session 'benedict-request-filter-functions
       (lambda (request _model _session)
         (plist-put (plist-put (copy-sequence request) :model routed)
                    :model-controls '(:reasoning high)))
       most-positive-fixnum)
      (let ((request (benedict-hook-filter
                      session 'benedict-request-filter-functions
                      (list :model capable) capable session)))
        (should (eq (plist-get request :model) routed))
        (should-not (plist-member request :model-controls))))))

(ert-deftest benedict-models-rejects-tools-for-declared-text-only-model ()
  "A model explicitly declaring no tool support cannot replace a tool session."
  (benedict-test-with-clean-registries
    (let* ((old (benedict-provider-fake-model
                 (benedict-provider-fake-script nil) :id "old"))
           (limited (benedict-provider-fake-model
                     (benedict-provider-fake-script nil) :id "limited"
                     :compat '(:supports-tools nil)))
           (tool (benedict-tool-create :id 'anything :description "Anything."
                                       :parameters nil :sync t
                                       :handler (lambda (_invocation)
                                                  (benedict-tool-result
                                                   :content "ok"))))
           (_registered (benedict-tool-register tool))
           (session (benedict-session-create :model old :tools '(anything))))
      (should-error (benedict-models-switch session limited)
                    :type 'benedict-models-incompatible)
      (should (eq (benedict-session-model session) old)))))

(ert-deftest benedict-models-milestone-a-offline-dogfood-checkpoint ()
  "Default assembly writes an extension, exposes its diff, switches, and resumes."
  (benedict-test-with-clean-registries
    ;; The clean-registry fixture deliberately retains only its minimal baseline;
    ;; reload the distro tool module as a user requiring the distro would.
    (load "benedict-files" nil t)
    (benedict-test-with-store-dir store-dir
      (let* ((root (make-temp-file "benedict-dogfood-" t))
             (path (expand-file-name "dogfood-extension.el" root))
             (content ";;; dogfood-extension.el --- Dogfood fixture  -*- lexical-binding: t; -*-\n(provide 'dogfood-extension)\n;;; dogfood-extension.el ends here\n")
             (script (benedict-provider-fake-script
                      `(((:tool-call write-file
                          (:path ,path :content ,content
                           :expected_identity "missing")))
                        ((:text "Extension implemented.")))))
             (first (benedict-provider-fake-model script :id "dogfood-a"))
             (second (benedict-provider-fake-model
                      (benedict-provider-fake-script
                       '(((:text "Continued after restart."))))
                      :id "dogfood-b"))
             (benedict-distro-default-extensions
              '((process . nil) (approvals . ((write . allow))) (models . nil))))
        (unwind-protect
            (benedict-test-with-manual-defer
              (let* ((workspace (benedict-distro-new-project-session
                                 :directory root :model first))
                     (session (benedict-workspace-session workspace))
                     (id (benedict-session-id session)))
                (benedict-session-submit session "Implement a small extension.")
                (benedict-test-drain)
                (should (equal (car (benedict-files--disk-text path)) content))
                (let* ((result-entry
                        (seq-find (lambda (entry)
                                    (eq (benedict-entry-role entry) 'tool-result))
                                  (benedict-session-path session)))
                       (result (car (benedict-entry-content result-entry))))
                  (should (string-match-p "dogfood-extension.el"
                                          (benedict-block-get result :content)))
                  (should (string-match-p "^+" (benedict-block-get result :content))))
                (benedict-models-switch session second)
                (let* ((resumed (benedict-workspace-resume id))
                       (resumed-session (benedict-workspace-session resumed)))
                  (should (equal (benedict-model-id
                                  (benedict-session-model resumed-session))
                                 "dogfood-b"))
                  (benedict-session-submit resumed-session
                                           "Continue on the switched model.")
                  (benedict-test-drain)
                  (let ((assistant (car (last (benedict-session-path
                                               resumed-session)))))
                    (should (eq (benedict-entry-role assistant) 'assistant))
                    (should (equal (plist-get (benedict-entry-origin assistant)
                                              :model)
                                   "dogfood-b"))))))
          (delete-directory root t))))))

(provide 'benedict-models-test)
;;; benedict-models-test.el ends here
