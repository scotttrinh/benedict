;;; benedict-distro-session-test.el --- Current distro composition  -*- lexical-binding: t; -*-

;;; Code:
(require 'ert)
(require 'test-helper)
(require 'benedict-distro)

(defconst benedict-distro-session-test--tools (benedict-tool-list)
  "Tool objects loaded by the distro before registry isolation.")

(defun benedict-distro-session-test--register-tools ()
  "Register the distro's tool objects in the isolated test registry."
  (dolist (tool benedict-distro-session-test--tools)
    (benedict-tool-register tool)))

(defun benedict-distro-session-test--bytes (directory)
  "Return literal file contents below DIRECTORY, in stable path order."
  (mapcar (lambda (file)
            (cons (file-relative-name file directory)
                  (with-temp-buffer
                    (set-buffer-multibyte nil)
                    (insert-file-contents-literally file)
                    (buffer-string))))
          (sort (directory-files-recursively directory ".") #'string<)))

(ert-deftest benedict-distro-session-current-configuration ()
  "Resume eval history under current coding behavior, without restoring grants."
  (benedict-test-with-clean-registries
    (benedict-distro-session-test--register-tools)
    (benedict-test-with-manual-defer
      (benedict-test-with-store-dir store
        (let* ((root (make-temp-file "benedict-project-" t))
               (old-model (benedict-test-model :id "old"))
               (new-model (benedict-test-model :id "new"))
               session id)
          (unwind-protect
              (progn
                (setq session (benedict-distro-new-session
                               :store-directory store :directory root :model old-model
                               :configure 'coding-with-eval :system-prompt "old")
                      id (benedict-session-id session))
                (should (memq 'eval-elisp (mapcar #'benedict-tool-id
                                                  (benedict-session-tool-list session))))
                (benedict-session-note session "legacy profile"
                                       '(:benedict-workspace (:tool-profile removed-profile)))
                (benedict-store-close-session session)
                (setq session (benedict-distro-resume-session
                               id :store-directory store :model new-model :system-prompt nil))
                (should (eq (benedict-session-model session) new-model))
                (should-not (benedict-session-system-prompt session))
                (should-not (memq 'eval-elisp (mapcar #'benedict-tool-id
                                                      (benedict-session-tool-list session))))
                (should-not (benedict-session-get session :benedict-eval-context))
                (should (benedict-session-get session :benedict-project-root))
                (benedict-store-close-session session))
            (delete-directory root t)))))))

(ert-deftest benedict-distro-session-anonymous-and-live-reuse ()
  "A direct function configures once; live reuse ignores invalid replacements."
  (benedict-test-with-clean-registries
    (benedict-test-with-manual-defer
      (benedict-test-with-store-dir store
        (let* ((root (make-temp-file "benedict-project-" t))
               (calls 0) session)
          (unwind-protect
              (progn
                (setq session (benedict-distro-new-session
                               :store-directory store :directory root
                               :model (benedict-test-model)
                               :configure (lambda (s) (cl-incf calls)
                                            (benedict-session-put s :custom t))))
                (should (benedict-session-get session :custom))
                (should (eq session (benedict-distro-resume-session
                                     (benedict-session-id session) :store-directory store
                                     :directory "/no/such/project" :model "missing/model"
                                     :configure (lambda (_) (error "configured twice")))))
                (should (= calls 1))
                (benedict-store-close-session session))
            (delete-directory root t)))))))

(ert-deftest benedict-distro-session-missing-root-requires-choice ()
  "Missing roots require explicit detach or relocation before continuation."
  (benedict-test-with-clean-registries
    (benedict-distro-session-test--register-tools)
    (benedict-test-with-manual-defer
      (benedict-test-with-store-dir store
        (let* ((root (make-temp-file "benedict-project-" t))
               (replacement (make-temp-file "benedict-project-" t))
               (model (benedict-test-model)) session id)
          (unwind-protect
              (progn
                (setq session (benedict-distro-new-session :store-directory store
                                                           :directory root :model model)
                      id (benedict-session-id session))
                (benedict-store-close-session session)
                (delete-directory root t)
                (let ((before (benedict-distro-session-test--bytes store)))
                  (should (seq-some
                           (lambda (entry)
                             (benedict-entry-meta-member entry :benedict-project-association))
                           (benedict-transcript-path
                            (benedict-store-load id :directory store))))
                  (should-error (benedict-distro-resume-session id :store-directory store :model model)
                                :type 'benedict-project-error)
                  (should (equal before (benedict-distro-session-test--bytes store))))
                (setq session (benedict-distro-resume-session id :store-directory store
                                                              :directory replacement :model model))
                (should (equal (benedict-session-get session :benedict-project-root)
                               (benedict-project-root replacement)))
                (benedict-store-close-session session)
                (setq session (benedict-distro-resume-session id :store-directory store
                                                              :directory nil :model model))
                (should-not (benedict-session-get session :benedict-project-root))
                (benedict-store-close-session session))
            (when (file-directory-p root) (delete-directory root t))
            (delete-directory replacement t)))))))

(ert-deftest benedict-distro-session-grants-are-not-restored ()
  "A previously granted eval requires a new decision after resume."
  (benedict-test-with-clean-registries
    (benedict-distro-session-test--register-tools)
    (benedict-test-with-manual-defer
      (benedict-test-with-store-dir store
        (let* ((root (make-temp-file "benedict-project-" t))
               (script (benedict-provider-fake-script
                        '(((:tool-call eval-elisp (:form "(+ 1 1)"))
                           (:tool-call eval-elisp (:form "(+ 1 1)")))
                          ((:text "done"))
                          ((:tool-call eval-elisp (:form "(+ 1 1)")))
                          ((:text "done again")))))
               (model (benedict-provider-fake-model script :id "grant"))
               (buffers (buffer-list))
               (prompts 0) (runs 0) session id)
          (benedict-deftool eval-elisp :parameters '((form :type string)) :sync t
            :handler (lambda (_) (cl-incf runs) (benedict-tool-result :content "evaluated")))
          (unwind-protect
              (progn
                (setq session (benedict-distro-new-session
                               :store-directory store :directory root :model model
                               :configure 'coding-with-eval)
                      id (benedict-session-id session))
                (should-not (benedict-provider-fake-requests script))
                (should-not (seq-difference (buffer-list) buffers))
                (benedict-approvals-set-presenter
                 session (lambda (request respond)
                           (cl-incf prompts)
                           (funcall respond (benedict-approval-request-id request) 'allow-session)))
                (benedict-session-submit session "write")
                (benedict-test-drain)
                (should (= prompts 1))
                (should (= runs 2))
                (benedict-store-close-session session)
                (setq session (benedict-distro-resume-session id :store-directory store :model model))
                (should-not (memq 'eval-elisp (mapcar #'benedict-tool-id
                                                      (benedict-session-tool-list session))))
                (should-not (benedict-session-get session :benedict-eval-context))
                (benedict-store-close-session session)
                (setq session (benedict-distro-resume-session id :store-directory store :model model
                                                              :configure 'coding-with-eval))
                (benedict-approvals-set-presenter
                 session (lambda (request respond)
                           (cl-incf prompts)
                           (funcall respond (benedict-approval-request-id request) 'deny)))
                (benedict-session-submit session "write again")
                (benedict-test-drain)
                (should (= prompts 2))
                (should (= runs 2))
                (benedict-store-close-session session))
            (delete-directory root t)))))))

(ert-deftest benedict-distro-session-failed-setup-cleans-up ()
  "Error, quit and throw unwind writer, hooks and external extension resources."
  (dolist (exit '(error quit throw))
    (benedict-test-with-clean-registries
      (benedict-distro-session-test--register-tools)
      (benedict-test-with-manual-defer
        (benedict-test-with-store-dir store
          (let ((root (make-temp-file "benedict-project-" t))
                (original (symbol-function 'benedict-process-detach))
                captured writer (detached 0))
            (unwind-protect
                (cl-letf (((symbol-function 'benedict-process-detach)
                           (lambda (&rest args)
                             (cl-incf detached)
                             (apply original args))))
                  (catch 'finished
                    (condition-case nil
                        (benedict-distro-new-session
                         :store-directory store :directory root :model (benedict-test-model)
                         :configure (lambda (session)
                                      (setq captured session writer (benedict-store-for-session session))
                                      (benedict-distro-coding session)
                                      (pcase exit
                                        ('error (error "failed"))
                                        ('quit (signal 'quit nil))
                                        ('throw (throw 'finished t)))))
                      ((error quit) nil)))
                  (should captured)
                  (should (= detached 1))
                  (should-not (benedict-store-for-session captured))
                  (should-not (eq (benedict-store-state writer) 'active))
                  (should-not (benedict-session-hooks captured))
                  (should-not (benedict-session-terminal-hooks captured))
                  (should-not (benedict-session-properties captured))
                  (should-not benedict-retry-http--installed))
              (delete-directory root t))))))))

(ert-deftest benedict-distro-session-model-never-consults-catalog ()
  "Only resolved models are accepted without consulting a provider catalog."
  (benedict-test-with-clean-registries
    (benedict-test-with-manual-defer
      (benedict-test-with-store-dir store
        (let* ((root (make-temp-file "benedict-project-" t))
               (model (benedict-test-model)) session id)
          (unwind-protect
              (cl-letf (((symbol-function 'benedict-provider-models)
                         (lambda (&rest _) (error "catalog called"))))
                (should-error (benedict-distro-new-session
                               :store-directory store :directory root :model "provider/model")
                              :type 'benedict-error)
                (should-not (directory-files store nil "\\.pages\\'"))
                (setq session (benedict-distro-new-session
                               :store-directory store :directory root :model model
                               :configure #'ignore)
                      id (benedict-session-id session))
                (benedict-store-close-session session)
                (let ((before (benedict-distro-session-test--bytes store)))
                  (should-error (benedict-distro-resume-session
                                 id :store-directory store :model "provider/model")
                                :type 'benedict-error)
                  (should (equal before (benedict-distro-session-test--bytes store))))
                (setq session (benedict-distro-resume-session
                               id :store-directory store :model model :configure #'ignore))
                (benedict-store-close-session session))
            (delete-directory root t)))))))

(ert-deftest benedict-distro-session-interrupted-choice-precedes-setup ()
  "Uncertain histories require an explicit choice before validation or writes."
  (benedict-test-with-clean-registries
    (benedict-test-with-manual-defer
      (benedict-test-with-store-dir store
        (let* ((root (make-temp-file "benedict-project-" t))
               (model (benedict-test-model)) session id)
          (unwind-protect
              (progn
                (setq session (benedict-distro-new-session
                               :store-directory store :directory root :model model :configure #'ignore)
                      id (benedict-session-id session))
                (benedict-recovery-record-operation session 'process "unfinished" 'pending)
                (benedict-store-close-session session)
                (let* ((before (benedict-distro-session-test--bytes store))
                       (condition (should-error
                                   (benedict-distro-resume-session id :store-directory store
                                                                 :model "invalid")
                                   :type 'benedict-store-choice-required))
                       (tip (car (cadr condition))))
                  (should (equal before (benedict-distro-session-test--bytes store)))
                  (setq session (benedict-distro-resume-session
                                 id :store-directory store :tip tip :model model :configure #'ignore))
                  (should (equal (plist-get (car (benedict-session-get
                                                  session :benedict-unknown-operations)) :id)
                                 "unfinished"))
                  (benedict-store-close-session session)))
            (delete-directory root t)))))))

(ert-deftest benedict-distro-session-detach-discards-old-root-policy ()
  "A detached session treats the former project's files as outside the root."
  (benedict-test-with-clean-registries
    (benedict-distro-session-test--register-tools)
    (benedict-test-with-manual-defer
      (benedict-test-with-store-dir store
        (let* ((root (make-temp-file "benedict-project-" t))
               (path (expand-file-name "file" root))
               (script (benedict-provider-fake-script
                        `(((:tool-call read-file (:path ,path))) ((:text "done")))))
               (model (benedict-provider-fake-model script :id "detached"))
               session id category (runs 0))
          (benedict-deftool read-file :parameters '((path :type string)) :sync t
            :handler (lambda (_) (cl-incf runs) (benedict-tool-result :content "read")))
          (unwind-protect
              (progn
                (setq session (benedict-distro-new-session
                               :store-directory store :directory root :model model)
                      id (benedict-session-id session))
                (benedict-store-close-session session)
                (setq session (benedict-distro-resume-session
                               id :store-directory store :model model :directory nil))
                (benedict-approvals-set-presenter
                 session (lambda (request respond)
                           (setq category (benedict-approval-request-category request))
                           (funcall respond (benedict-approval-request-id request) 'deny)))
                (benedict-session-submit session "read")
                (benedict-test-drain)
                (should (eq category 'outside-root))
                (should (= runs 0))
                (benedict-store-close-session session))
            (delete-directory root t)))))))

(ert-deftest benedict-distro-session-store-cleanup-exits ()
  "Cleanup exits and failed writers still retire once, including nonlocal throws."
  (dolist (exit '(error quit throw failed-writer))
    (benedict-test-with-clean-registries
      (benedict-test-with-manual-defer
        (benedict-test-with-store-dir store
          (let* ((calls 0)
                 (session (benedict-store-new-session
                           :directory store
                           :cleanup (lambda (_)
                                      (cl-incf calls)
                                      (pcase exit
                                        ('error (error "cleanup"))
                                        ('quit (signal 'quit nil))
                                        ('throw (throw 'finished t))))))
                 (writer (benedict-store-for-session session)))
            (when (eq exit 'failed-writer)
              (setf (benedict-store-state writer) 'failed))
            (catch 'finished
              (condition-case nil (benedict-store-close-session session)
                ((error quit) nil)))
            (should (= calls 1))
            (should-not (benedict-store-for-session session))
            (should-not (eq (benedict-store-state writer) 'active))
            (benedict-store-close-session session)
            (should (= calls 1))))))))

(ert-deftest benedict-distro-session-process-cleanup ()
  "Failed setup and ordinary close terminate owned external processes."
  (dolist (fail '(nil t))
    (benedict-test-with-clean-registries
      (benedict-distro-session-test--register-tools)
      (benedict-test-with-manual-defer
        (benedict-test-with-store-dir store
          (let* ((root (make-temp-file "benedict-project-" t))
                 (benedict-artifacts-directory (make-temp-file "benedict-artifacts-" t))
                 (benedict-process--jobs (make-hash-table :test #'eq :weakness 'key))
                 (benedict-process--counters (make-hash-table :test #'eq :weakness 'key))
                 session process)
            (unwind-protect
                (progn
                  (condition-case nil
                      (setq session
                            (benedict-distro-new-session
                             :store-directory store :directory root :model (benedict-test-model)
                             :configure (lambda (current)
                                          (benedict-distro-coding current)
                                          (let* ((started (benedict-process-start
                                                           current :cwd root
                                                           :argv '("sh" "-c" "sleep 30")))
                                                 (job (benedict-process--lookup
                                                       current (plist-get started :job-id))))
                                            (setq process (benedict-process-job-process job))
                                            (should (process-live-p process)))
                                          (when fail (error "failed after starting process")))))
                    (error (unless fail (error "unexpected setup failure"))))
                  (when session (benedict-store-close-session session))
                  (should (processp process))
                  (should-not (process-live-p process)))
              (when (and (processp process) (process-live-p process)) (delete-process process))
              (delete-directory root t)
              (delete-directory benedict-artifacts-directory t))))))))

(ert-deftest benedict-distro-session-compacted-recovery-and-project ()
  "Compacted source history retains both the project and uncertain operations."
  (benedict-test-with-clean-registries
    (benedict-test-with-manual-defer
      (benedict-test-with-store-dir directory
        (let* ((root (make-temp-file "benedict-project-" t))
               (model (benedict-test-model)) session id)
          (unwind-protect
              (progn
                (setq session (benedict-distro-new-session
                               :store-directory directory :directory root :model model :configure #'ignore)
                      id (benedict-session-id session))
                (benedict-store-on-entry-end
                 session (benedict-session-append
                          session (benedict-entry-create
                                   :role 'assistant
                                   :content (list (benedict-block-tool-call "unfinished" 'old-tool nil)))))
                (benedict-recovery-record-operation session 'process "compacted-job" 'pending)
                (let* ((store (benedict-store-for-session session))
                       (ids (mapcar #'benedict-entry-id (benedict-session-path session))))
                  (benedict-store-publish-summary
                   store (copy-tree (benedict-store-cursor store)) (benedict-session-head session)
                   ids nil nil (benedict-entry-create :role 'note :content "summary")))
                (benedict-store-close-session session)
                (let* ((before (benedict-distro-session-test--bytes directory))
                       (condition (should-error
                                   (benedict-distro-resume-session
                                    id :store-directory directory :model model :configure #'ignore)
                                   :type 'benedict-store-choice-required))
                       (tip (car (cadr condition))))
                  (should (equal before (benedict-distro-session-test--bytes directory)))
                  (let ((details (benedict-chat--choice-details
                                  tip (benedict-store-load id :directory directory :tip tip))))
                    (should (string-match-p "unfinished" details))
                    (should (string-match-p "compacted-job" details)))
                  (setq session (benedict-distro-resume-session
                                 id :store-directory directory :tip tip :model model :configure #'ignore))
                  (should (equal (benedict-session-get session :benedict-project-root)
                                 (benedict-project-root root)))
                  (should (equal (plist-get (car (benedict-session-get
                                                  session :benedict-unknown-operations)) :id)
                                 "compacted-job"))
                  (should (equal (plist-get (car (benedict-session-get
                                                  session :benedict-unknown-tool-calls)) :id)
                                 "unfinished"))
                  (benedict-store-close-session session)))
            (delete-directory root t)))))))

(ert-deftest benedict-distro-session-compacted-completed-operations ()
  "Matched calls and completed operations hidden in summaries are not unknown."
  (benedict-test-with-clean-registries
    (benedict-test-with-manual-defer
      (benedict-test-with-store-dir directory
        (let* ((root (make-temp-file "benedict-project-" t))
               (model (benedict-test-model)) session id)
          (unwind-protect
              (progn
                (setq session (benedict-distro-new-session
                               :store-directory directory :directory root :model model :configure #'ignore)
                      id (benedict-session-id session))
                (dolist (entry (list (benedict-entry-create
                                      :role 'assistant
                                      :content (list (benedict-block-tool-call "call" 'old-tool nil)))
                                     (benedict-entry-create
                                      :role 'tool-result
                                      :content (list (benedict-block-tool-result "call" 'old-tool "done")))))
                  (benedict-store-on-entry-end session (benedict-session-append session entry)))
                (benedict-recovery-record-operation session 'process "job" 'pending)
                (benedict-recovery-record-operation session 'process "job" 'completed)
                (let* ((store (benedict-store-for-session session))
                       (ids (mapcar #'benedict-entry-id (benedict-session-path session))))
                  (benedict-store-publish-summary
                   store (copy-tree (benedict-store-cursor store)) (benedict-session-head session)
                   ids nil nil (benedict-entry-create :role 'note :content "summary")))
                (benedict-store-close-session session)
                (setq session (benedict-distro-resume-session
                               id :store-directory directory :model model :configure #'ignore))
                (should-not (benedict-session-get session :benedict-unknown-tool-calls))
                (should-not (benedict-session-get session :benedict-unknown-operations))
                (benedict-store-close-session session))
            (delete-directory root t)))))))

(ert-deftest benedict-distro-session-retry-install-failure-unwinds ()
  "A retry installation failure cannot leak a writer or global hooks."
  (benedict-test-with-clean-registries
    (benedict-test-with-manual-defer
      (benedict-test-with-store-dir store
        (let ((root (make-temp-file "benedict-project-" t))
              (original (symbol-function 'add-hook))
              (other (benedict-session-create)) session)
          (unwind-protect
              (progn
                (puthash other '(:attempt 7) benedict-retry--states)
                (cl-letf (((symbol-function 'add-hook)
                           (lambda (hook function &rest args)
                             (when (eq hook 'benedict-run-end-functions)
                               (error "retry install failure"))
                             (apply original hook function args))))
                  (should-error
                   (benedict-distro-new-session
                    :store-directory store :directory root :model (benedict-test-model)
                    :configure (lambda (current) (setq session current)))))
                (should session)
                (should-not (benedict-store-for-session session))
                (should-not benedict-retry-http--installed)
                (should-not benedict-retry--installed)
                (should-not (memq #'benedict-retry-http-classify benedict-http-result-filter-functions))
                (should-not (memq #'benedict-retry--on-run-start benedict-run-start-functions))
                (should (equal (gethash other benedict-retry--states) '(:attempt 7))))
            (delete-directory root t)))))))

(ert-deftest benedict-distro-session-configuration-cannot-start-work ()
  "Starting a run during configuration is rejected and the writer is retired."
  (benedict-test-with-clean-registries
    (benedict-test-with-manual-defer
      (benedict-test-with-store-dir store
        (let* ((root (make-temp-file "benedict-project-" t))
               (script (benedict-provider-fake-script '(((:text "unexpected")))))
               (model (benedict-provider-fake-model script :id "setup-run"))
               session writer)
          (unwind-protect
              (progn
                (should-error
                 (benedict-distro-new-session
                  :store-directory store :directory root :model model
                  :configure (lambda (current)
                               (setq session current writer (benedict-store-for-session current))
                               (benedict-session-submit current "unexpected")))
                 :type 'benedict-error)
                (benedict-test-drain)
                (should-not (benedict-store-for-session session))
                (should-not (eq (benedict-store-state writer) 'active))
                (should-not (benedict-provider-fake-requests script)))
            (delete-directory root t)))))))


(ert-deftest benedict-distro-session-restarts-project-and-continues ()
  "A restored project continues history using its current configuration."
  (benedict-test-with-clean-registries
    (benedict-test-with-manual-defer
      (benedict-test-with-store-dir store
        (let* ((root (make-temp-file "benedict-restart-" t))
               (script (benedict-provider-fake-script
                        '(((:text "first")) ((:text "continued")))))
               (model (benedict-provider-fake-model script))
               session)
          (unwind-protect
              (progn
                (setq session (benedict-distro-new-session
                               :directory root :model model :configure #'ignore
                               :system-prompt "first prompt"))
                (let ((id (benedict-session-id session)))
                  (benedict-session-submit session "start")
                  (benedict-test-drain)
                  (benedict-store-close-session session)
                  (setq session (benedict-distro-resume-session
                                 id :model model :configure #'ignore
                                 :system-prompt "current prompt"))
                  (should (equal (benedict-session-get session :benedict-project-root)
                                 (file-name-as-directory root)))
                  (should (equal (benedict-entry-text
                                  (car (last (benedict-session-path session)))) "first"))
                  (benedict-session-submit session "next")
                  (benedict-test-drain)
                  (should (equal (benedict-entry-text
                                  (car (last (benedict-session-path session)))) "continued"))
                  (should (equal (plist-get (benedict-provider-fake-last-request script)
                                            :system-prompt) "current prompt"))))
            (when session (benedict-store-close-session session))
            (delete-directory root t)))))))

(ert-deftest benedict-distro-session-historical-executable-settings-stay-inert ()
  "Legacy profiles, prompts and extensions stay data under current configuration."
  (benedict-test-with-clean-registries
    (benedict-test-with-manual-defer
      (benedict-test-with-store-dir store
        (let* ((root (make-temp-file "benedict-inert-" t))
               (script (benedict-provider-fake-script '(((:text "current")))))
               (model (benedict-provider-fake-model script))
               (legacy (list :version 1 :root root :tool-profile 'removed-profile
                             :system-prompt "historical prompt"
                             :extensions '((dangerous . (:callback do-not-call)))
                             :unknown '(:opaque 17)))
               calls session)
          (unwind-protect
              (progn
                (setq session (benedict-distro-new-session
                               :directory root :model model :configure #'ignore))
                (let ((id (benedict-session-id session)))
                  (benedict-session-note session "legacy" (list :benedict-workspace legacy))
                  (benedict-store-close-session session)
                  (cl-letf (((symbol-function 'removed-profile)
                             (lambda (&rest _) (setq calls t)))
                            ((symbol-function 'dangerous)
                             (lambda (&rest _) (setq calls t)))
                            ((symbol-function 'do-not-call)
                             (lambda (&rest _) (setq calls t))))
                    (setq session (benedict-distro-resume-session
                                   id :model model :configure #'ignore :system-prompt "today"))
                    (should (equal (benedict-entry-meta-get
                                    (car (last (benedict-session-path session)))
                                    :benedict-workspace) legacy))
                    (benedict-session-submit session "continue")
                    (benedict-test-drain)
                    (should-not calls)
                    (should (equal (plist-get (benedict-provider-fake-last-request script)
                                              :system-prompt) "today")))))
            (when session (benedict-store-close-session session))
            (delete-directory root t)))))))

(provide 'benedict-distro-session-test)
;;; benedict-distro-session-test.el ends here
