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
                  (benedict-test-close-workspace-store workspace)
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
                    (benedict-test-close-workspace-store resumed)
                    (should (equal (benedict-chat--conversation-ids root)
                                   (list id)))))))
          (delete-directory root t))))))

(ert-deftest benedict-workspace-recovery-exposes-truncation-and-unknown-call ()
  "Recovery exposes an unanswered call without replaying it."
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
              (benedict-test-close-workspace-store workspace)
              (let ((resumed (benedict-workspace-resume
                              id :tip (car (benedict-store-snapshot-tips
                                            (benedict-store-snapshot id))))))
                (should (= (length (benedict-workspace-unknown-tool-calls resumed)) 1))
                (should (eq (plist-get (car (benedict-workspace-unknown-tool-calls resumed))
                                       :name)
                            'dangerous))
                (should-not (benedict-provider-fake-requests
                             (benedict-provider-fake-script-of model)))))
          (delete-directory root t))))))

(ert-deftest benedict-workspace-unsealed-tip-requires-explicit-choice ()
  "Resume does not silently continue an unsealed writer."
  (benedict-test-with-clean-registries
    (benedict-test-with-store-dir store-dir
      (let* ((root (make-temp-file "benedict-project-" t))
             (model (benedict-provider-fake-model (benedict-provider-fake-script nil)))
             (workspace (benedict-workspace-create :directory root :model model))
             (session (benedict-workspace-session workspace))
             (id (benedict-session-id session))
             (page-dir (benedict-store-file (benedict-store-for-session session)))
             (before (directory-files page-dir nil "\\`[^.]")))
        (unwind-protect
            (progn
              (let ((benedict-workspace--live (make-hash-table :test #'equal)))
                (should-error (benedict-workspace-resume id)
                              :type 'benedict-workspace-choice-required))
              (should (equal before (directory-files page-dir nil "\\`[^.]")))
              (benedict-test-close-workspace-store workspace)
              (let ((resumed (benedict-workspace-resume id)))
                (should (benedict-workspace-ready-p resumed))
                (benedict-test-close-workspace-store resumed)))
          (delete-directory root t))))))

(ert-deftest benedict-workspace-refuses-truncated-page ()
  "A damaged published page is not silently resumed or repaired."
  (benedict-test-with-clean-registries
    (benedict-test-with-store-dir store-dir
      (let* ((root (make-temp-file "benedict-project-" t))
             (model (benedict-provider-fake-model (benedict-provider-fake-script nil)))
             (workspace (benedict-workspace-create :directory root :model model))
             (session (benedict-workspace-session workspace))
             (id (benedict-session-id session))
             (file (expand-file-name "root.1"
                                     (benedict-store-file (benedict-store-for-session session)))))
        (unwind-protect
            (progn
              (benedict-test-close-workspace-store workspace)
              (with-temp-file file (insert "(:truncated"))
              (should-error (benedict-workspace-resume id) :type 'benedict-store-error)
              (should (equal (with-temp-buffer (insert-file-contents file) (buffer-string))
                             "(:truncated")))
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
        (benedict-test-close-workspace-store workspace)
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
              (benedict-test-close-workspace-store workspace)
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
             (script (benedict-provider-fake-script
                      '(((:text "repaired")) ((:text "again")))))
             (model (benedict-provider-fake-model script))
             (workspace (benedict-workspace-create :directory old-root :model model))
             (id (benedict-session-id (benedict-workspace-session workspace))))
        (unwind-protect
            (progn
              (benedict-test-close-workspace-store workspace)
              (delete-directory old-root t)
              (let* ((benedict-workspace-tool-profiles nil)
                     (resumed (benedict-workspace-resume id)))
                (should-not (benedict-workspace-ready-p resumed))
                (let ((benedict-workspace-tool-profiles
                       '((replacement . benedict-workspace--all-tools))))
                  (let ((buffer (benedict-chat-for-session
                                 (benedict-workspace-session resumed))))
                    (unwind-protect
                        (with-current-buffer buffer
                          (benedict-chat-repair-workspace
                           new-root nil 'replacement t))
                      (benedict-chat-detach (benedict-workspace-session resumed))
                      (kill-buffer buffer)))
                  (should (benedict-workspace-ready-p resumed))
                  (should (equal (plist-get
                                  (benedict-workspace-configuration-for-session
                                   (benedict-workspace-session resumed))
                                  :tool-profile)
                                 'replacement))
                  (benedict-test-with-manual-defer
                    (benedict-session-submit (benedict-workspace-session resumed) "go")
                    (benedict-test-drain))
                  (benedict-test-close-workspace-store resumed)
                  (let ((again (benedict-workspace-resume id)))
                    (should (benedict-workspace-ready-p again))
                    (should (equal (benedict-workspace-root again)
                                   (file-name-as-directory new-root)))
                    (benedict-test-with-manual-defer
                      (benedict-session-submit (benedict-workspace-session again) "more")
                      (benedict-test-drain))
                    (should (= (length (benedict-provider-fake-requests script)) 2))))))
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
                     (session (benedict-workspace-session workspace))
                     (original (symbol-function 'benedict-provider-stream)))
                (cl-letf (((symbol-function 'project-current)
                           (lambda (&rest _) (error "must not rediscover root")))
                          ((symbol-function 'benedict-provider-stream)
                           (lambda (used-model request handler)
                             (setq provider-cwd default-directory)
                             (funcall original used-model request handler))))
                  (let ((default-directory ambient))
                    (benedict-test-with-manual-defer
                      (benedict-session-submit session "go")
                      (benedict-test-drain))))
                (should (equal provider-cwd (file-name-as-directory root)))
                (should (equal tool-cwd (file-name-as-directory root)))))
          (delete-directory root t)
          (delete-directory ambient t))))))

(ert-deftest benedict-workspace-root-wrappers-enclose-async-resumption ()
  "Resumed outer filters still reach provider and handler inside the root."
  (benedict-test-with-clean-registries
    (benedict-test-with-store-dir store-dir
      (let* ((root (make-temp-file "benedict-project-root-" t))
             (ambient (make-temp-file "benedict-project-ambient-" t))
             held-prepare held-dispatch provider-cwd tool-cwd
             (script (benedict-provider-fake-script
                      '(((:tool-call async-cwd nil)) ((:text "done")))))
             (model (benedict-provider-fake-model script)))
        (unwind-protect
            (progn
              (benedict-tool-register
               (benedict-tool-create
                :id 'async-cwd :description "Observe cwd." :parameters nil :sync t
                :handler (lambda (_invocation)
                           (setq tool-cwd default-directory)
                           (benedict-tool-result :content "ok"))))
              (let* ((workspace (benedict-workspace-create :directory root :model model))
                     (session (benedict-workspace-session workspace))
                     (original (symbol-function 'benedict-provider-stream)))
                (benedict-session-add-hook
                 session 'benedict-request-prepare-functions
                 (lambda (request next _fail)
                   (setq held-prepare (lambda () (funcall next request)))) -50)
                (benedict-session-add-hook
                 session 'benedict-tool-dispatch-functions
                 (lambda (invocation next)
                   (setq held-dispatch (lambda () (funcall next invocation)))) -50)
                (cl-letf (((symbol-function 'benedict-provider-stream)
                           (lambda (used-model request handler)
                             (setq provider-cwd default-directory)
                             (funcall original used-model request handler))))
                  (let ((default-directory ambient))
                    (benedict-test-with-manual-defer
                      (benedict-session-submit session "go")
                      (benedict-test-run-until (lambda () held-prepare))
                      (funcall held-prepare)
                      (benedict-test-run-until (lambda () held-dispatch))
                      (funcall held-dispatch)
                      (benedict-test-drain))))
                (should (equal provider-cwd (file-name-as-directory root)))
                (should (equal tool-cwd (file-name-as-directory root)))))
          (delete-directory root t)
          (delete-directory ambient t))))))

(ert-deftest benedict-workspace-resume-reports-profile-with-unregistered-tool ()
  "A still-registered profile cannot smuggle a missing tool into execution."
  (benedict-test-with-clean-registries
    (benedict-test-with-store-dir store-dir
      (let* ((root (make-temp-file "benedict-project-" t))
             (model (benedict-provider-fake-model (benedict-provider-fake-script nil)))
             (benedict-workspace-tool-profiles '((selected . ignored)))
             (tool (benedict-tool-create :id 'vanishing :description "Gone."
                                         :parameters nil :sync t
                                         :handler (lambda (_) nil))))
        (unwind-protect
            (progn
              (benedict-workspace-register-tool-profile 'selected
                                                        (lambda () '(vanishing)))
              (benedict-tool-register tool)
              (let* ((created (benedict-workspace-create
                               :directory root :model model :tool-profile 'selected))
                     (id (benedict-session-id (benedict-workspace-session created))))
                (benedict-tool-unregister 'vanishing)
                (benedict-test-close-workspace-store created)
                (let ((resumed (benedict-workspace-resume id)))
                  (should (eq (plist-get (car (benedict-workspace-issues resumed)) :kind)
                              'tools))
                  (should-not (benedict-session-tool-list
                               (benedict-workspace-session resumed))))))
          (delete-directory root t))))))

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

(ert-deftest benedict-workspace-collects-root-and-extension-issues-together ()
  "Compound recovery exposes every choice before invoking any assembler."
  (benedict-test-with-clean-registries
    (benedict-test-with-store-dir store-dir
      (let* ((root (make-temp-file "benedict-project-" t))
             (model (benedict-provider-fake-model (benedict-provider-fake-script nil)))
             (called nil)
             (benedict-workspace-extension-assemblers nil))
        (benedict-workspace-register-extension 'present
                                               (lambda (&rest _) (setq called t)))
        (let* ((created (benedict-workspace-create
                         :directory root :model model
                         :extensions '((present . nil))))
               (id (benedict-session-id (benedict-workspace-session created))))
          (benedict-test-close-workspace-store created)
          (delete-directory root t)
          (setq benedict-workspace-extension-assemblers nil called nil)
          (let ((resumed (benedict-workspace-resume id)))
            (should (equal (sort (mapcar (lambda (issue) (plist-get issue :kind))
                                        (benedict-workspace-issues resumed))
                                 (lambda (a b) (string< (symbol-name a) (symbol-name b))))
                           '(extension root)))
            (should-not called)))))))

(ert-deftest benedict-workspace-missing-extension-prevents-partial-attachment ()
  "A missing peer preflight stops available extensions before repair to none."
  (benedict-test-with-clean-registries
    (benedict-test-with-store-dir store-dir
      (let* ((root (make-temp-file "benedict-project-" t))
             (model (benedict-provider-fake-model (benedict-provider-fake-script nil)))
             (attached 0)
             (benedict-workspace-extension-assemblers nil))
        (unwind-protect
            (progn
              ;; Create with both names present, then remove one before resume.
              (benedict-workspace-register-extension
               'available (lambda (session _root _settings)
                            (cl-incf attached)
                            (benedict-session-put session :attached t)))
              (benedict-workspace-register-extension 'missing (lambda (&rest _)))
              (let* ((created (benedict-workspace-create
                               :directory root :model model
                               :extensions '((available . nil) (missing . nil))))
                     (id (benedict-session-id (benedict-workspace-session created))))
                (benedict-test-close-workspace-store created)
                (setq attached 0)
                (setf (alist-get 'missing benedict-workspace-extension-assemblers
                                 nil 'remove #'eq) nil)
                (let ((resumed (benedict-workspace-resume id)))
                  (should-not (benedict-session-get
                               (benedict-workspace-session resumed) :attached))
                  (should (zerop attached))
                  (let ((buffer (benedict-chat-for-session
                                 (benedict-workspace-session resumed))))
                    (unwind-protect
                        (with-current-buffer buffer
                          (benedict-chat-repair-workspace nil nil nil t))
                      (benedict-chat-detach (benedict-workspace-session resumed))
                      (kill-buffer buffer)))
                  (should (benedict-workspace-ready-p resumed))
                  (should (= attached 1))
                  (should (equal (mapcar #'car
                                         (plist-get
                                          (benedict-workspace-configuration resumed)
                                          :extensions))
                                 '(available))))))
          (delete-directory root t))))))

(ert-deftest benedict-workspace-rejects-propertized-durable-strings ()
  "Hidden image-local text properties cannot enter a resumable config."
  (benedict-test-with-clean-registries
    (benedict-test-with-store-dir store-dir
      (let* ((root (make-temp-file "benedict-project-" t))
             (model (benedict-provider-fake-model (benedict-provider-fake-script nil)))
             (unsafe (propertize "prompt" 'buffer (current-buffer))))
        (unwind-protect
            (should-error (benedict-workspace-create
                           :directory root :model model :system-prompt unsafe)
                          :type 'benedict-workspace-config-error)
          (delete-directory root t))))))

(ert-deftest benedict-workspace-persistence-failure-rolls-back-repair ()
  "A failed config-note write cleans candidate attachments and restores state."
  (benedict-test-with-clean-registries
    (benedict-test-with-store-dir store-dir
      (let* ((root (make-temp-file "benedict-project-" t))
             (candidate-root (make-temp-file "benedict-project-new-" t))
             (model (benedict-provider-fake-model (benedict-provider-fake-script nil)))
             (candidate-model (benedict-provider-fake-model
                               (benedict-provider-fake-script nil) :id "candidate"))
             (workspace (benedict-workspace-create :directory root :model model))
             (session (benedict-workspace-session workspace))
             (old-head (benedict-session-head session))
             (old-tools (benedict-session-tool-selection session))
             (old-hooks (copy-tree (benedict-session-hooks session)))
             (old-properties (copy-tree (benedict-session-properties session)))
             (old-config (copy-tree (benedict-workspace-configuration workspace)))
             (old-issues (list (list :kind 'extension :value 'candidate
                                     :message "repair" :actions '(disable-extension))))
             (cleaned 0)
             (benedict-workspace-extension-assemblers nil)
             (benedict-workspace-tool-profiles
              '((all . benedict-workspace--all-tools)
                (candidate . benedict-workspace--all-tools))))
        (unwind-protect
            (progn
              (setf (benedict-workspace-issues workspace) old-issues)
              (benedict-session-put session :benedict-recovery-issues old-issues)
              (setq old-properties (copy-tree (benedict-session-properties session)))
              (benedict-workspace-register-extension
               'candidate
               (lambda (target _root _settings)
                 (should (eq (benedict-session-model target) candidate-model))
                 (should (equal (benedict-session-system-prompt target) "candidate"))
                 (should (equal (benedict-session-get target :benedict-project-root)
                                (file-name-as-directory candidate-root)))
                 (should (equal (benedict-session-get target :benedict-recovery-issues)
                                old-issues))
                 (benedict-session-put target :candidate-attached t))
               (lambda (&rest _) (cl-incf cleaned)))
              (cl-letf (((symbol-function 'benedict-store-append)
                         (lambda (&rest _) (error "disk failed"))))
                (should-error
                 (benedict-workspace-repair
                  workspace :root candidate-root :model candidate-model
                  :tool-profile 'candidate :system-prompt "candidate"
                  :extensions '((candidate . nil)))))
              (should (= cleaned 1))
              (should-not (benedict-session-get session :candidate-attached))
              (should (equal (benedict-session-head session) old-head))
              (should (eq (benedict-session-model session) model))
              (should-not (benedict-session-system-prompt session))
              (should (equal (benedict-session-tool-selection session) old-tools))
              (should (equal (benedict-session-hooks session) old-hooks))
              (should (equal (benedict-session-properties session) old-properties))
              (should (eq (benedict-session-get session :benedict-workspace) workspace))
              (should (equal (benedict-workspace-root workspace)
                             (file-name-as-directory root)))
              (should (equal (benedict-workspace-configuration workspace) old-config))
              (should (equal (benedict-workspace-issues workspace) old-issues))
              (should-not (benedict-workspace-ready-p workspace))
              (benedict-test-close-workspace-store workspace)
              (let ((again (benedict-workspace-resume
                            (benedict-session-id session))))
                (should (equal (benedict-workspace-configuration again) old-config))))
          (delete-directory root t)
          (delete-directory candidate-root t))))))

(ert-deftest benedict-workspace-assembler-failure-rolls-back-earlier-attachment ()
  "A later assembler failure restores session state and calls prior cleanup."
  (benedict-test-with-clean-registries
    (benedict-test-with-store-dir store-dir
      (let* ((root (make-temp-file "benedict-project-" t))
             (model (benedict-provider-fake-model (benedict-provider-fake-script nil)))
             (cleaned 0)
             (benedict-workspace-extension-assemblers nil)
             (workspace (benedict-workspace-create :directory root :model model))
             (session (benedict-workspace-session workspace)))
        (unwind-protect
            (progn
              (benedict-workspace-register-extension
               'first
               (lambda (target _root _settings)
                 (benedict-session-put target :partial t))
               (lambda (&rest _) (cl-incf cleaned)))
              (benedict-workspace-register-extension
               'second (lambda (&rest _) (error "attach failed")))
              (let ((issues '((:kind extension :value second :message "repair"
                               :actions (disable-extension)))))
                (setf (benedict-workspace-issues workspace) issues)
                (benedict-session-put session :benedict-recovery-issues issues))
              (should-error
               (benedict-workspace-repair
                workspace :extensions '((first . nil) (second . nil)))
               :type 'benedict-workspace-error)
              (should-not (benedict-session-get session :partial))
              (should (= cleaned 1))
              (should-not (plist-get (benedict-workspace-configuration workspace)
                                     :extensions)))
          (delete-directory root t))))))

(ert-deftest benedict-workspace-repair-encloses-assembler-added-async-hook ()
  "Final root hooks added after repair enclose asynchronously resumed hooks."
  (benedict-test-with-clean-registries
    (benedict-test-with-store-dir store-dir
      (let* ((root (make-temp-file "benedict-project-" t))
             (ambient (make-temp-file "benedict-ambient-" t))
             (script (benedict-provider-fake-script '(((:text "ok")))))
             (model (benedict-provider-fake-model script))
             (workspace (benedict-workspace-create :directory root :model model))
             (session (benedict-workspace-session workspace))
             held provider-cwd
             (original (symbol-function 'benedict-provider-stream))
             (benedict-workspace-extension-assemblers nil))
        (unwind-protect
            (progn
              (benedict-workspace-register-extension
               'async
               (lambda (target _root _settings)
                 (benedict-session-add-hook
                  target 'benedict-request-prepare-functions
                  (lambda (request next _fail)
                    (setq held (lambda () (funcall next request))))
                  most-positive-fixnum)))
              (let ((issues '((:kind extension :value async :message "repair"
                               :actions (disable-extension)))))
                (setf (benedict-workspace-issues workspace) issues)
                (benedict-session-put session :benedict-recovery-issues issues))
              (benedict-workspace-repair workspace :extensions '((async . nil)))
              (cl-letf (((symbol-function 'benedict-provider-stream)
                         (lambda (used-model request handler)
                           (setq provider-cwd default-directory)
                           (funcall original used-model request handler))))
                (let ((default-directory ambient))
                  (benedict-test-with-manual-defer
                    (benedict-session-submit session "go")
                    (benedict-test-run-until (lambda () held))
                    (funcall held)
                    (benedict-test-drain))))
              (should (equal provider-cwd (file-name-as-directory root))))
          (delete-directory root t)
          (delete-directory ambient t))))))

(ert-deftest benedict-workspace-ready-workspace-rejects-repair-without-effects ()
  "Repair cannot duplicate or replace attachments on a ready workspace."
  (benedict-test-with-clean-registries
    (benedict-test-with-store-dir store-dir
      (let* ((root (make-temp-file "benedict-project-" t))
             (model (benedict-provider-fake-model (benedict-provider-fake-script nil)))
             (attached 0) (cleaned 0)
             (benedict-workspace-extension-assemblers nil))
        (unwind-protect
            (progn
              (benedict-workspace-register-extension
               'stable (lambda (&rest _) (cl-incf attached))
               (lambda (&rest _) (cl-incf cleaned)))
              (let* ((workspace (benedict-workspace-create
                                 :directory root :model model
                                 :extensions '((stable . (:mode one)))))
                     (session (benedict-workspace-session workspace))
                     (config (copy-tree (benedict-workspace-configuration workspace)))
                     (hooks (copy-tree (benedict-session-hooks session)))
                     (properties (copy-tree (benedict-session-properties session))))
                (should-error (benedict-workspace-repair workspace :extensions nil)
                              :type 'benedict-workspace-recovery-required)
                (should-error
                 (with-current-buffer (benedict-chat-for-session session)
                   (unwind-protect
                       (benedict-chat-repair-workspace nil nil nil t)
                     (benedict-chat-detach session)
                     (kill-buffer (current-buffer))))
                 :type 'user-error)
                (should (= attached 1))
                (should (zerop cleaned))
                (should (equal (benedict-workspace-configuration workspace) config))
                (should (equal (benedict-session-hooks session) hooks))
                (should (equal (benedict-session-properties session) properties))))
          (delete-directory root t))))))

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
        (benedict-test-close-workspace-store workspace)
        (delete-directory root t)
        (let* ((resumed (benedict-workspace-resume
                         id :tip (car (benedict-store-snapshot-tips
                                       (benedict-store-snapshot id)))))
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
