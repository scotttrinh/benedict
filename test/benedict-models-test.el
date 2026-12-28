;;; benedict-models-test.el --- Model selection behavior  -*- lexical-binding: t; -*-

;;; Code:

(require 'ert)
(require 'test-helper)
(require 'benedict-models)
(require 'benedict-distro)

(defconst benedict-models-test--distro-tools
  (mapcar #'benedict-tool-get benedict-distro-coding-tools)
  "Distro tools captured before isolated tests reset the registries.")

(defun benedict-models-test--register-distro-tools ()
  "Register the actual distro tools inside a clean-registry fixture."
  (mapc #'benedict-tool-register benedict-models-test--distro-tools))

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

(defun benedict-models-test--clear-providers ()
  "Clear the provider registry inside a clean-registries fixture."
  (dolist (provider (benedict-provider-list))
    (benedict-provider-unregister (benedict-provider-id provider))))

(ert-deftest benedict-models-catalog-keeps-first-usable-record-and-isolates-providers ()
  "Malformed rows, collections, and expected callback failures do not hide choices."
  (benedict-test-with-clean-registries
    (benedict-models-test--clear-providers)
    (let* ((a (benedict-model-create :id "a" :provider 'fixture :api 'fixture-api))
           (b (benedict-model-create :id "b" :provider 'fixture :api 'fixture-api))
           (other (benedict-model-create :id "a" :provider 'other :api 'fixture-api))
           (cyclic (list 'text))
           (warnings nil)
           (calls nil)
           (benedict-log-level 'warn)
           (benedict-log-echo-level nil))
      (setcdr cyclic cyclic)
      (benedict-defprovider fixture :api 'fixture-api
        :models (lambda (force)
                  (push (cons 'fixture force) calls)
                  (list (benedict-model-create :id "b" :provider 'fixture :api 'fixture-api :max-tokens 0)
                        b nil #s(benedict-model "sentinel-forged") a
                        (benedict-model-create :id "b" :provider 'fixture :api 'fixture-api :max-tokens 42)
                        (benedict-model-create :id "sentinel-owner" :provider 'other :api 'fixture-api)
                        (benedict-model-create :id "sentinel-api" :provider 'fixture)
                        (benedict-model-create :id "sentinel-provider" :api 'fixture-api)
                        (benedict-model-create :id "" :provider 'fixture :api 'fixture-api)
                        (benedict-model-create :id "sentinel-modalities" :provider 'fixture
                                               :api 'fixture-api :input-modalities cyclic)
                        (benedict-model-create :id "sentinel-compat" :provider 'fixture
                                               :api 'fixture-api :compat '(:supports-tools . t))
                        (benedict-model-create :id "sentinel-controls" :provider 'fixture
                                               :api 'fixture-api :compat (list :reasoning-controls cyclic)))))
      (benedict-defprovider nil :api 'fixture-api
        :models (lambda (force)
                  (push (cons 'missing-owner force) calls)
                  (list (benedict-model-create :id "sentinel-other" :provider 'other :api 'fixture-api))))
      (benedict-defprovider other :api 'fixture-api
        :models (lambda (force) (push (cons 'other force) calls) (list other)))
      (benedict-defprovider sentinel-broken :api 'fixture-api
        :models (lambda (force) (push (cons 'broken force) calls) '(nil . "sentinel-tail")))
      (benedict-defprovider sentinel-unavailable :api 'fixture-api
        :models (lambda (force)
                  (push (cons 'unavailable force) calls)
                  (signal 'benedict-provider-error '("sentinel-auth"))))
      (cl-letf (((symbol-function 'benedict-log-record)
                 (lambda (_level text) (push text warnings))))
        (should (equal (benedict-models-catalog t) (list a b other))))
      (should (equal (nreverse calls)
                     '((fixture . t) (missing-owner . t) (other . t) (broken . t) (unavailable . t))))
      (let ((diagnostics (string-join warnings "\n")))
        (dolist (reason '("invalid-max-tokens" "invalid-record" "duplicate-id" "invalid-owner"
                          "invalid-api" "invalid-provider" "invalid-id" "invalid-modalities"
                          "invalid-capabilities" "invalid-catalog" "provider-error"))
          (should (string-search reason diagnostics)))
        (should-not (string-search "sentinel" diagnostics))))))

(ert-deftest benedict-models-catalog-rejects-nonlist-and-cyclic-collections ()
  "Invalid collection shapes never enter row iteration."
  (benedict-test-with-clean-registries
    (benedict-models-test--clear-providers)
    (let ((cycle (list nil)))
      (setcdr cycle cycle)
      (dolist (rows (list [nil] cycle))
        (benedict-defprovider fixture :api 'fixture-api :models (lambda (_force) rows))
        (benedict-test-with-quiet-log
          (should-not (benedict-models-catalog)))))))

(ert-deftest benedict-models-catalog-propagates-programming-errors-and-quit ()
  "Only the expected provider condition is recoverable."
  (benedict-test-with-clean-registries
    (benedict-models-test--clear-providers)
    (benedict-defprovider fixture :api 'fixture-api
      :models (lambda (_force) (signal 'arith-error '("fixture defect"))))
    (should-error (benedict-models-catalog) :type 'arith-error)
    (benedict-defprovider fixture :api 'fixture-api
      :models (lambda (_force) (signal 'quit nil)))
    (should (eq 'interrupted
                (condition-case nil (benedict-models-catalog) (quit 'interrupted))))
    (let ((model (benedict-model-create :id "ok" :provider 'fixture :api 'fixture-api)))
      (benedict-defprovider fixture :api 'fixture-api :models (lambda (_force) (list model)))
      (cl-letf (((symbol-function 'benedict-models--model-problem)
                 (lambda (&rest _) (signal 'benedict-provider-error '("fixture validation defect")))))
        (should-error (benedict-models-catalog) :type 'benedict-provider-error)))))

(ert-deftest benedict-models-read-reports-distinct-empty-states-before-prompting ()
  "No configured provider and no usable choices have separate remedies."
  (benedict-test-with-clean-registries
    (benedict-models-test--clear-providers)
    (let ((prompts 0))
      (cl-letf (((symbol-function 'completing-read)
                 (lambda (&rest _) (cl-incf prompts) "")))
        (let ((none (should-error (benedict-models-read) :type 'user-error)))
          (should (string-search "benedict-vercel" (error-message-string none))))
        (benedict-defprovider fixture :api 'fixture-api :models (lambda (_force) nil))
        (let ((empty (should-error (benedict-models-read) :type 'user-error)))
          (should (string-search "No usable" (error-message-string empty)))
          (should (string-search "refresh" (error-message-string empty)))))
      (should (zerop prompts)))))

(ert-deftest benedict-models-read-uses-exactly-one-catalog-callback ()
  "Return the selected table object or a user error without a second lookup."
  (benedict-test-with-clean-registries
    (benedict-models-test--clear-providers)
    (let ((calls 0)
          (model (benedict-model-create :id "available" :provider 'fixture :api 'fixture-api)))
      (benedict-defprovider fixture :api 'fixture-api
        :models (lambda (_force) (cl-incf calls) (list model)))
      (cl-letf (((symbol-function 'completing-read) (lambda (&rest _) "fixture/available")))
        (should (eq (benedict-models-read) model)))
      (should (= calls 1))
      (setq calls 0)
      (cl-letf (((symbol-function 'completing-read) (lambda (&rest _) "fixture/injected")))
        (should-error (benedict-models-read) :type 'user-error))
      (should (= calls 1)))))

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
    (benedict-models-test--register-distro-tools)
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
    (benedict-models-test--register-distro-tools)
    (benedict-test-with-store-dir store-dir
      (let* ((root (make-temp-file "benedict-fresh-resume-" t))
             (model (benedict-provider-fake-model
                     (benedict-provider-fake-script nil) :id "fresh"))
             (workspace (benedict-distro-new-project-session
                         :directory root :model model))
             (id (benedict-session-id (benedict-workspace-session workspace))))
        (unwind-protect
            (progn
              (benedict-test-close-workspace-store workspace)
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

(ert-deftest benedict-models-switch-records-provenance-without-workspace-snapshot ()
  "Switching a workspace session leaves its configuration untouched."
  (benedict-test-with-clean-registries
    (benedict-test-with-store-dir store-dir
      (let* ((old (benedict-test-model :id "old"))
             (new (benedict-test-model :id "new"))
             (workspace (benedict-workspace-create :directory store-dir :model old))
             (session (benedict-workspace-session workspace))
             (config (copy-tree (benedict-workspace-configuration workspace))))
        (benedict-models-switch session new)
        (let ((note (car (last (benedict-session-path session)))))
          (should (equal (benedict-entry-meta-get note :benedict-model-switch)
                         '(:from "fake/old" :to "fake/new")))
          (should-not (benedict-entry-meta-get note :benedict-workspace)))
        (should (equal config (benedict-workspace-configuration workspace)))))))

(ert-deftest benedict-models-switch-persists-through-workspace-resume ()
  "The latest branch switch suggests the model to the workspace launcher."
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
              (benedict-test-close-workspace-store workspace)
              (let* ((resumed (benedict-workspace-resume id))
                     (again (benedict-workspace-session resumed)))
                (should (equal (benedict-model-id (benedict-session-model again)) "new"))
                (should (seq-some
                         (lambda (entry)
                           (benedict-entry-meta-get entry :benedict-model-switch))
                         (benedict-session-path again)))))
          (delete-directory root t))))))

(ert-deftest benedict-models-store-resume-uses-current-choice-not-switch ()
  "A historical switch cannot install behavior or override a current model."
  (benedict-test-with-clean-registries
    (benedict-test-with-manual-defer
      (benedict-test-with-store-dir store-dir
        (let* ((old (benedict-test-model :id "old"))
               (retired (benedict-test-model :id "retired"))
               (script (benedict-provider-fake-script '(((:text "current")))))
               (current (benedict-provider-fake-model script :id "current"))
               (session (benedict-store-new-session :directory store-dir :model old))
               (id (benedict-session-id session)))
          (benedict-headless-switch-model session retired)
          (benedict-store-close-session session)
          (cl-letf (((symbol-function 'benedict-model-resolve)
                     (lambda (choice)
                       (if (eq choice current) current
                         (error "Historical model was resolved: %S" choice)))))
            (let ((resumed (benedict-store-resume-session
                            id :directory store-dir :model current :system-prompt "today")))
              (should (eq (benedict-session-model resumed) current))
              (should (equal (benedict-entry-meta-get
                              (car (last (benedict-session-path resumed)))
                              :benedict-model-switch)
                             '(:from "fake/old" :to "fake/retired")))
              (benedict-session-submit resumed "continue")
              (benedict-test-drain)
              (let ((request (benedict-provider-fake-last-request script)))
                (should (eq (plist-get request :model) current))
                (should (equal (plist-get request :system-prompt) "today")))
              (benedict-store-close-session resumed))))))))

(ert-deftest benedict-models-resume-selects-switch-on-chosen-branch ()
  "A switch on a competing page does not determine the selected model."
  (benedict-test-with-clean-registries
    (benedict-test-with-store-dir store-dir
      (let* ((old (benedict-test-model :id "old"))
             (new (benedict-test-model :id "new"))
             (workspace (benedict-workspace-create :directory store-dir :model old))
             (id (benedict-session-id (benedict-workspace-session workspace))))
        (benedict-workspace-close workspace)
        (let* ((base (car (benedict-store-snapshot-tips (benedict-store-snapshot id))))
               (left (benedict-store-continue base))
               (right (benedict-store-continue base)))
          (dolist (pair (list (cons left "fake/new") (cons right "fake/old")))
            (let* ((store (car pair))
                   (entry (benedict-transcript-append
                           (benedict-store-transcript store)
                           (benedict-entry-create
                            :role 'note :content "switch"
                            :meta (list :benedict-model-switch
                                        (list :from "fake/old" :to (cdr pair)))))))
              (benedict-store-append store entry)
              (benedict-store-close store)))
          (should (= 2 (length (benedict-store-snapshot-tips (benedict-store-snapshot id)))))
          (dolist (tip (benedict-store-snapshot-tips (benedict-store-snapshot id)))
            (let* ((transcript (benedict-store-load id :tip tip))
                   (note (car (last (benedict-transcript-path transcript))))
                   (target (plist-get (benedict-entry-meta-get note :benedict-model-switch) :to))
                   (resumed (benedict-workspace-resume id :tip tip)))
              (should (eq (benedict-session-model (benedict-workspace-session resumed))
                          (if (equal target "fake/new") new old)))
              (benedict-workspace-close resumed))))))))

(ert-deftest benedict-models-resume-honors-later-config-and-ignores-malformed-event ()
  "Only valid switches after the latest configuration change the suggestion."
  (benedict-test-with-clean-registries
    (benedict-test-with-store-dir store-dir
      (let* ((old (benedict-test-model :id "old"))
             (new (benedict-test-model :id "new"))
             (workspace (benedict-workspace-create :directory store-dir :model old))
             (session (benedict-workspace-session workspace))
             (id (benedict-session-id session))
             (config (copy-tree (benedict-workspace-configuration workspace))))
        (benedict-models-switch session new)
        (benedict-session-note session "malformed" '(:benedict-model-switch (:to 42)))
        (benedict-workspace-close workspace)
        (setq workspace (benedict-workspace-resume id)
              session (benedict-workspace-session workspace))
        (should (eq new (benedict-session-model session)))
        (benedict-session-note session "later configuration" (list :benedict-workspace config))
        (benedict-workspace-close workspace)
        (setq workspace (benedict-workspace-resume id))
        (should (eq old (benedict-session-model (benedict-workspace-session workspace))))
        (benedict-workspace-close workspace)))))

(ert-deftest benedict-models-resume-repair-keeps-switch-suggestion ()
  "Repairing a missing root preserves the selected-branch model."
  (benedict-test-with-clean-registries
    (benedict-test-with-store-dir store-dir
      (let* ((root (make-temp-file "benedict-model-repair-" t))
             (replacement (make-temp-file "benedict-model-replacement-" t))
             (old (benedict-test-model :id "old"))
             (new (benedict-test-model :id "new"))
             (workspace (benedict-workspace-create :directory root :model old))
             (session (benedict-workspace-session workspace))
             (id (benedict-session-id session)))
        (unwind-protect
            (progn
              (benedict-models-switch session new)
              (benedict-workspace-close workspace)
              (delete-directory root)
              (setq workspace (benedict-workspace-resume id))
              (should (eq new (benedict-session-model (benedict-workspace-session workspace))))
              (should (seq-find (lambda (issue) (eq (plist-get issue :kind) 'root))
                                (benedict-workspace-issues workspace)))
              (benedict-workspace-repair workspace :root replacement)
              (should (eq new (benedict-session-model (benedict-workspace-session workspace))))
              (benedict-workspace-close workspace)
              (setq workspace (benedict-workspace-resume id))
              (should (eq new (benedict-session-model (benedict-workspace-session workspace)))))
          (when (file-directory-p root) (delete-directory root t))
          (delete-directory replacement t))))))

(ert-deftest benedict-models-resume-unavailable-switch-requires-current-choice ()
  "Repair does not silently fall back to the original available model."
  (benedict-test-with-clean-registries
    (benedict-test-with-store-dir store-dir
      (let* ((old (benedict-test-model :id "old"))
             (retired (benedict-test-model :id "retired"))
             (workspace (benedict-workspace-create :directory store-dir :model old))
             (session (benedict-workspace-session workspace))
             (id (benedict-session-id session)))
        (benedict-models-switch session retired)
        (benedict-workspace-close workspace)
        (let ((resolve (symbol-function 'benedict-model-resolve)))
          (cl-letf (((symbol-function 'benedict-model-resolve)
                     (lambda (model)
                       (if (equal model "fake/retired")
                           (signal 'benedict-provider-error '("retired"))
                         (funcall resolve model)))))
            (setq workspace (benedict-workspace-resume id))
            (should-not (benedict-session-model (benedict-workspace-session workspace)))
            (should-error (benedict-workspace-repair workspace :root store-dir)
                          :type 'benedict-workspace-error)
            (benedict-workspace-repair workspace :model old)
            (should (eq old (benedict-session-model (benedict-workspace-session workspace))))
            (benedict-workspace-close workspace)))))))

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
    (benedict-models-test--register-distro-tools)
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
                (benedict-test-close-workspace-store workspace)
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

(ert-deftest benedict-models-invalid-switch-does-not-mutate-session ()
  "Invalid direct model objects and spoofed durable names fail before mutation."
  (benedict-test-with-clean-registries
    (benedict-test-with-store-dir store-dir
      (let* ((old (benedict-test-model :id "old"))
             (workspace (benedict-workspace-create :directory store-dir :model old))
             (session (benedict-workspace-session workspace))
             (head (benedict-session-head session))
             (config (copy-tree (benedict-workspace-configuration workspace)))
             (cancelled 0))
        (benedict-defprovider fixture :api 'fixture-api
          :models (lambda (_force)
                    (list (benedict-model-create :id "spoofed" :provider 'fake :api 'fake))))
        (cl-letf (((symbol-function 'benedict-retry-cancel)
                   (lambda (_session) (cl-incf cancelled))))
          (dolist (choice (list (benedict-model-create :id "sentinel-input" :provider 'fake)
                                "fixture/spoofed"))
            (let ((condition (should-error (benedict-models-switch session choice)
                                          :type 'benedict-models-error)))
              (should-not (string-search "sentinel-input" (error-message-string condition))))))
        (should (zerop cancelled))
        (should (eq old (benedict-session-model session)))
        (should (eq head (benedict-session-head session)))
        (should (equal config (benedict-workspace-configuration workspace)))))))

(defmacro benedict-models-test--with-isolated-env (&rest body)
  "Evaluate BODY with an isolated home, XDG paths, and no gateway key."
  (declare (indent 0) (debug body))
  `(benedict-test-with-temp-cache
     (setenv "HOME" (xdg-cache-home))
     (setenv "XDG_CONFIG_HOME" (expand-file-name "config" (xdg-cache-home)))
     (setenv "XDG_DATA_HOME" (expand-file-name "data" (xdg-cache-home)))
     (setenv "AI_GATEWAY_API_KEY" nil)
     (let ((default-directory (file-name-as-directory (xdg-cache-home))))
       ,@body)))

(ert-deftest benedict-models-read-vercel-favorite-without-auth-until-submit ()
  "Choose the real fixture candidate, then report the missing key on submit."
  (benedict-test-with-clean-registries
    (benedict-models-test--with-isolated-env
      (benedict-test-with-manual-defer
        (benedict-provider-unregister 'fake)
        (let* ((auth (symbol-function 'benedict-auth-resolve))
               (benedict-auth-file (expand-file-name "missing.json" (getenv "XDG_CONFIG_HOME")))
               (benedict-models-favorites '("vercel-ai-gateway/openai/gpt-5"))
               (catalog-requests nil) (credential-requests nil) (stream-requests 0)
               candidate)
          (benedict-test-with-quiet-log
            (cl-letf (((symbol-function 'benedict-http-request-sync)
                       (lambda (url &rest args)
                         (push (list url (plist-get args :method)) catalog-requests)
                         '(:status 200 :body
                           "{\"data\":[{\"type\":\"language\",\"id\":\"bad\",\"max_tokens\":0},
                                     {\"type\":\"language\",\"id\":\"a\"},
                                     {\"type\":\"language\",\"id\":\"openai/gpt-5\"}]}")))
                      ((symbol-function 'benedict-auth-resolve)
                       (lambda (provider callback)
                         (push (benedict-provider-id provider) credential-requests)
                         (funcall auth provider callback)))
                      ((symbol-function 'benedict-http-stream)
                       (lambda (&rest _)
                         (cl-incf stream-requests)
                         (error "Unexpected completion stream")))
                      ((symbol-function 'completing-read)
                       (lambda (_prompt table &rest _)
                         (should (equal (mapcar #'car table)
                                        '("vercel-ai-gateway/openai/gpt-5" "vercel-ai-gateway/a")))
                         (setq candidate (cdar table))
                         (caar table))))
              (let ((model (benedict-models-read)))
                (should (eq model candidate))
                (should-not credential-requests)
                (let ((session (benedict-session-create :model model)))
                  (benedict-session-submit session "Use the chosen model")
                  (benedict-test-drain)
                  (let ((reply (car (last (benedict-session-path session)))))
                    (should (eq (benedict-entry-role reply) 'assistant))
                    (should (eq (benedict-entry-meta-get reply :stop-reason) 'error))
                    (should (string-search "Set AI_GATEWAY_API_KEY"
                                           (benedict-entry-meta-get reply :error-message))))))))
          (should (equal catalog-requests '(("https://ai-gateway.vercel.sh/v1/models" "GET"))))
          (should (equal credential-requests '(vercel-ai-gateway)))
          (should (zerop stream-requests)))))))

(defun benedict-models-test--resume-and-submit (store id)
  "Resume ID from STORE in a fresh image and verify the dispatched origin."
  (benedict-test-with-clean-registries
    (benedict-provider-unregister 'vercel-ai-gateway)
    (let* ((benedict-store-directory store)
           (script (benedict-provider-fake-script '(((:text "Fresh resumed reply")))))
           (model (benedict-provider-fake-model script :id "selected"))
           (workspace (benedict-workspace-resume id))
           (session (benedict-workspace-session workspace)))
      (should-not (benedict-workspace-issues workspace))
      (should (eq (benedict-session-model session) model))
      (benedict-test-with-manual-defer
        (benedict-session-submit session "Continue after restart")
        (benedict-test-drain))
      (let ((request (benedict-provider-fake-last-request script))
            (reply (car (last (benedict-session-path session)))))
        (should (= (length (benedict-provider-fake-requests script)) 1))
        (should (equal (benedict-model-triple (plist-get request :model)) '(fake fake "selected")))
        (should (equal (benedict-entry-origin reply) '(:provider fake :api fake :model "selected")))
        (should (equal (benedict-entry-text reply) "Fresh resumed reply"))))))

(ert-deftest benedict-models-selected-switch-drives-next-request-in-fresh-emacs ()
  "The selected idle switch restores the full model identity in a second Emacs."
  (benedict-test-with-clean-registries
    (benedict-models-test--with-isolated-env
      (benedict-provider-unregister 'vercel-ai-gateway)
      (let* ((store (expand-file-name "store" (xdg-cache-home)))
             (benedict-store-directory store)
             (old (benedict-test-model :id "original"))
             (new (benedict-test-model :id "selected"))
             (workspace (benedict-workspace-create :directory (xdg-cache-home) :model old))
             (session (benedict-workspace-session workspace))
             (id (benedict-session-id session)))
        (cl-letf (((symbol-function 'completing-read) (lambda (&rest _) "fake/selected")))
          (should (eq new (benedict-models-switch session (benedict-models-read)))))
        (benedict-workspace-close workspace)
        (setenv "EMACSLOADPATH" nil)
        (setenv "EMACSNATIVELOADPATH" nil)
        (with-temp-buffer
          (let ((exit (call-process
                       (expand-file-name invocation-name invocation-directory)
                       nil t nil "-Q" "--batch" "-L" (expand-file-name "test" benedict-test-root)
                       "-l" (expand-file-name "test/benedict-models-test.el" benedict-test-root)
                       "--eval" (prin1-to-string `(benedict-models-test--resume-and-submit ,store ,id)))))
            (ert-info ((buffer-string)) (should (equal exit 0)))))))))

(provide 'benedict-models-test)
;;; benedict-models-test.el ends here
