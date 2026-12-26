;;; benedict-workspace-live-test.el --- Live workspace lifecycle  -*- lexical-binding: t; -*-

;;; Commentary:
;; Public workspace and chat lifecycle behavior.

;;; Code:
(require 'test-helper)
(require 'benedict-distro)

(ert-deftest benedict-workspace-live-reuse-close-and-buffer-death ()
  (benedict-test-with-clean-registries
    (benedict-test-with-store-dir dir
      (let* ((root (make-temp-file "benedict-root-" t))
             (alias (concat (directory-file-name dir) "-alias"))
             (workspace (benedict-workspace-create :directory root :model (benedict-test-model)))
             (session (benedict-workspace-session workspace))
             (id (benedict-session-id session))
             (buffer (benedict-chat-for-session session)))
        (unwind-protect
            (progn
              (should (equal (buffer-local-value 'default-directory buffer)
                             (benedict-workspace-root workspace)))
              (make-symbolic-link dir alias)
              (cl-letf (((symbol-function 'benedict-store-snapshot)
                         (lambda (&rest _) (error "live lookup scanned the store"))))
                (should (eq workspace (benedict-workspace-resume id :directory alias :tip 'ignored)))
                (should (eq workspace (benedict-distro-resume-project-session id))))
              (with-current-buffer buffer
                (let ((inhibit-read-only t)) (goto-char (point-max)) (insert "DRAFT")))
              (should (eq workspace (benedict-chat-resume-project-session id)))
              (should (eq buffer (benedict-chat-buffer-for-session session)))
              (with-current-buffer buffer (should (string-match-p "DRAFT" (buffer-string))))
              (should (eq buffer (benedict-chat-for-session session)))
              (kill-buffer buffer)
              (setq buffer (benedict-chat-for-session session))
              (should (buffer-live-p buffer))
              (should (eq session (buffer-local-value 'benedict-chat--session buffer)))
              (benedict-test-with-manual-defer
                (benedict-session-submit session "busy")
                (should-error (benedict-workspace-close workspace) :type 'benedict-workspace-error)
                (should (eq workspace (benedict-workspace-resume id)))
                (benedict-test-drain))
              (benedict-workspace-close workspace)
              (should-not (benedict-store-for-session session))
              (let ((next (benedict-workspace-resume id)))
                (should-not (eq workspace next))
                (benedict-workspace-close workspace)
                (should (eq next (benedict-workspace-resume id)))
                (benedict-workspace-close next)))
          (when (buffer-live-p buffer) (kill-buffer buffer))
          (delete-file alias)
          (delete-directory root t))))))

(ert-deftest benedict-workspace-live-distinguishes-stores-with-equal-ids ()
  (benedict-test-with-clean-registries
    (benedict-test-with-store-dir dir
      (let* ((root (make-temp-file "benedict-root-" t))
             (other-dir (make-temp-file "benedict-other-store-" t))
             (workspace (benedict-workspace-create :directory root :model (benedict-test-model)))
             (session (benedict-workspace-session workspace))
             (id (benedict-session-id session))
             other first-buffer second-buffer)
        (unwind-protect
            (progn
              (copy-directory (expand-file-name (concat id ".pages") dir)
                              (expand-file-name (concat id ".pages") other-dir))
              (let ((tip (car (benedict-store-snapshot-tips
                               (benedict-store-snapshot id :directory other-dir)))))
                (setq other (benedict-workspace-resume id :directory other-dir :tip tip)))
              (should-not (eq workspace other))
              (setq first-buffer (benedict-chat-for-session session)
                    second-buffer (benedict-chat-for-session (benedict-workspace-session other)))
              (should-not (eq first-buffer second-buffer))
              (should (eq session (buffer-local-value 'benedict-chat--session first-buffer)))
              (should (eq (benedict-workspace-session other)
                          (buffer-local-value 'benedict-chat--session second-buffer)))
              (should (eq other (benedict-workspace-resume id :directory other-dir)))
              (should (eq other (benedict-distro-resume-project-session
                                 id :directory other-dir :tip 'ignored)))
              (benedict-workspace-close other)
              (benedict-workspace-close workspace))
          (when (buffer-live-p first-buffer) (kill-buffer first-buffer))
          (when (buffer-live-p second-buffer) (kill-buffer second-buffer))
          (delete-directory root t)
          (delete-directory other-dir t))))))

(ert-deftest benedict-workspace-failed-create-retires-attachments ()
  (benedict-test-with-clean-registries
    (benedict-test-with-store-dir dir
      (let* ((root (make-temp-file "benedict-root-" t))
             (benedict-workspace-extension-assemblers nil)
             captured-session captured-store detached)
        (unwind-protect
            (progn
              (benedict-workspace-register-extension
               'capture (lambda (session _root _settings)
                          (setq captured-session session
                                captured-store (benedict-store-for-session session)))
               (lambda (&rest _) (setq detached t)))
              (cl-letf (((symbol-function 'benedict-project-attach-instructions)
                         (lambda (&rest _) (error "injected failure"))))
                (should-error (benedict-workspace-create
                               :directory root :model (benedict-test-model)
                               :extensions '((capture . nil)))))
              (should detached)
              (should-not (benedict-store-for-session captured-session))
              (should (eq (benedict-store-state captured-store) 'closed))
              (let* ((failed-session captured-session)
                     (resumed (benedict-workspace-resume
                               (benedict-session-id failed-session))))
                (should-not (eq failed-session (benedict-workspace-session resumed)))
                (benedict-workspace-close resumed)))
          (delete-directory root t))))))

(ert-deftest benedict-workspace-closed-session-cannot-dispatch ()
  (benedict-test-with-clean-registries
    (benedict-test-with-store-dir dir
      (let* ((root (make-temp-file "benedict-root-" t))
             (script (benedict-provider-fake-script '(((:text "unexpected")))))
             (workspace (benedict-workspace-create
                         :directory root :model (benedict-provider-fake-model script)))
             (session (benedict-workspace-session workspace))
             (buffer (benedict-chat-for-session session)))
        (unwind-protect
            (progn
              (benedict-workspace-close workspace)
              (benedict-test-with-manual-defer
                (benedict-session-submit session "must not dispatch")
                (benedict-test-drain)
                (should-not (benedict-provider-fake-requests script))
                (should (eq (car (benedict-session-last-error session))
                            'benedict-workspace-closed)))
              (with-current-buffer buffer
                (should-error (benedict-chat-send "must not dispatch") :type 'user-error)))
          (kill-buffer buffer)
          (delete-directory root t))))))

(ert-deftest benedict-workspace-failed-resume-retires-attachments ()
  (benedict-test-with-clean-registries
    (benedict-test-with-store-dir dir
      (let* ((root (make-temp-file "benedict-root-" t))
             (benedict-workspace-extension-assemblers nil)
             (workspace (benedict-workspace-create :directory root :model (benedict-test-model)))
             (id (benedict-session-id (benedict-workspace-session workspace)))
             captured-session captured-store)
        (unwind-protect
            (progn
              (benedict-workspace-close workspace)
              (cl-letf (((symbol-function 'benedict-project-attach-instructions)
                         (lambda (session _root)
                           (setq captured-session session
                                 captured-store (benedict-store-for-session session))
                           (error "injected failure"))))
                (should-error (benedict-workspace-resume id)))
              (should (eq (benedict-store-state captured-store) 'closed))
              (should-not (benedict-store-for-session captured-session))
              (let ((resumed (benedict-workspace-resume id)))
                (should-not (eq captured-session (benedict-workspace-session resumed)))
                (benedict-workspace-close resumed)))
          (delete-directory root t))))))

(ert-deftest benedict-workspace-close-publication-failure-retires-writer ()
  (benedict-test-with-clean-registries
    (benedict-test-with-store-dir dir
      (let* ((root (make-temp-file "benedict-root-" t))
             (workspace (benedict-workspace-create :directory root :model (benedict-test-model)))
             (session (benedict-workspace-session workspace))
             (id (benedict-session-id session))
             (store (benedict-store-for-session session)))
        (unwind-protect
            (progn
              (cl-letf (((symbol-function 'benedict-store--publish)
                         (lambda (&rest _) (error "injected seal failure"))))
                (should-error (benedict-workspace-close workspace)))
              (should (eq (benedict-store-state store) 'failed))
              (should-not (benedict-store-for-session session))
              (should-not (benedict-workspace-ready-p workspace))
              (should-error (benedict-workspace-resume id)
                            :type 'benedict-workspace-choice-required)
              (benedict-workspace-close workspace))
          (delete-directory root t))))))

(ert-deftest benedict-workspace-closed-recovery-cannot-be-repaired ()
  (benedict-test-with-clean-registries
    (benedict-test-with-store-dir dir
      (let* ((root (make-temp-file "benedict-root-" t))
             (workspace (benedict-workspace-create :directory root :model (benedict-test-model)))
             (id (benedict-session-id (benedict-workspace-session workspace)))
             recovered buffer)
        (unwind-protect
            (progn
              (benedict-workspace-close workspace)
              (let ((benedict-workspace-tool-profiles nil))
                (setq recovered (benedict-workspace-resume id)))
              (should (benedict-workspace-issues recovered))
              (setq buffer (benedict-chat-for-session (benedict-workspace-session recovered)))
              (benedict-workspace-close recovered)
              (let* ((session (benedict-workspace-session recovered))
                     (head (benedict-session-head session))
                     (config (copy-tree (benedict-workspace-configuration recovered)))
                     (issues (copy-tree (benedict-workspace-issues recovered))))
                (should-error (benedict-workspace-repair recovered :tool-profile 'all)
                              :type 'benedict-workspace-closed)
                (with-current-buffer buffer
                  (should-error (benedict-chat-repair-workspace nil nil 'all nil)
                                :type 'benedict-workspace-closed))
                (should (equal head (benedict-session-head session)))
                (should (equal config (benedict-workspace-configuration recovered)))
                (should (equal issues (benedict-workspace-issues recovered)))
                (should-not (benedict-store-for-session session))))
          (when (buffer-live-p buffer) (kill-buffer buffer))
          (delete-directory root t))))))

(ert-deftest benedict-workspace-quit-during-assembly-unwinds ()
  (benedict-test-with-clean-registries
    (benedict-test-with-store-dir dir
      (let* ((root (make-temp-file "benedict-root-" t))
             (benedict-workspace-extension-assemblers nil)
             session store cleaned)
        (unwind-protect
            (progn
              (benedict-workspace-register-extension
               'first (lambda (s _root _settings)
                        (setq session s store (benedict-store-for-session s)))
               (lambda (&rest _) (setq cleaned t)))
              (benedict-workspace-register-extension
               'second (lambda (&rest _) (signal 'quit nil)))
              (should (condition-case nil
                          (progn (benedict-workspace-create
                                  :directory root :model (benedict-test-model)
                                  :extensions '((first . nil) (second . nil)))
                                 nil)
                        (quit t)))
              (should cleaned)
              (should-not (benedict-store-for-session session))
              (should (eq (benedict-store-state store) 'closed)))
          (delete-directory root t))))))

(ert-deftest benedict-workspace-quit-during-repair-restores-runtime ()
  (benedict-test-with-clean-registries
    (benedict-test-with-store-dir dir
      (let* ((root (make-temp-file "benedict-root-" t))
             (benedict-workspace-extension-assemblers nil)
             failing cleaned workspace recovered)
        (unwind-protect
            (progn
              (benedict-workspace-register-extension
               'first (lambda (&rest _) nil)
               (lambda (&rest _) (setq cleaned t)))
              (benedict-workspace-register-extension
               'second (lambda (&rest _) (when failing (signal 'quit nil))))
              (setq workspace (benedict-workspace-create
                               :directory root :model (benedict-test-model)
                               :extensions '((first . nil) (second . nil))))
              (let ((id (benedict-session-id (benedict-workspace-session workspace))))
                (benedict-workspace-close workspace)
                (let ((benedict-workspace-tool-profiles nil))
                  (setq recovered (benedict-workspace-resume id))))
              (let* ((session (benedict-workspace-session recovered))
                     (model (benedict-session-model session))
                     (tools (benedict-session-tool-selection session))
                     (hooks (copy-tree (benedict-session-hooks session)))
                     (properties (copy-tree (benedict-session-properties session)))
                     (head (benedict-session-head session)))
                (setq failing t cleaned nil)
                (should (condition-case nil
                            (progn (benedict-workspace-repair recovered :tool-profile 'all) nil)
                          (quit t)))
                (should cleaned)
                (should (eq model (benedict-session-model session)))
                (should (equal tools (benedict-session-tool-selection session)))
                (should (equal hooks (benedict-session-hooks session)))
                (should (equal properties (benedict-session-properties session)))
                (should (equal head (benedict-session-head session)))
                (should (benedict-workspace-issues recovered))
                (benedict-workspace-close recovered)))
          (delete-directory root t))))))

(ert-deftest benedict-workspace-repair-quit-keeps-retired-store-retired ()
  (benedict-test-with-clean-registries
    (benedict-test-with-store-dir dir
      (let* ((root (make-temp-file "benedict-root-" t))
             (workspace (benedict-workspace-create :directory root :model (benedict-test-model)))
             (id (benedict-session-id (benedict-workspace-session workspace)))
             recovered)
        (unwind-protect
            (progn
              (benedict-workspace-close workspace)
              (let ((benedict-workspace-tool-profiles nil))
                (setq recovered (benedict-workspace-resume id)))
              (let* ((session (benedict-workspace-session recovered))
                     (store (benedict-store-for-session session))
                     (head (benedict-session-head session)))
                (cl-letf (((symbol-function 'benedict-project-attach-instructions)
                           (lambda (&rest _)
                             (benedict-session-append
                              session (benedict-entry-create :role 'note :content "partial"))
                             (setf (benedict-store-state store) 'failed)
                             (signal 'quit nil)))
                          ((symbol-function 'benedict-session-fork)
                           (lambda (&rest _) (error "must not write through retired store"))))
                  (should (condition-case nil
                              (progn (benedict-workspace-repair recovered :tool-profile 'all) nil)
                            (quit t))))
                (should (equal head (benedict-session-head session)))
                (should (eq (benedict-store-state store) 'failed))
                (should (benedict-workspace-issues recovered))))
          (delete-directory root t))))))

(ert-deftest benedict-workspace-close-continues-after-cleanup-quit ()
  (benedict-test-with-clean-registries
    (benedict-test-with-store-dir dir
      (let* ((root (make-temp-file "benedict-root-" t))
             (benedict-workspace-extension-assemblers nil)
             calls workspace)
        (unwind-protect
            (progn
              (benedict-workspace-register-extension
               'first (lambda (&rest _) nil)
               (lambda (&rest _) (push 'first calls)))
              (benedict-workspace-register-extension
               'second (lambda (&rest _) nil)
               (lambda (&rest _) (push 'second calls) (signal 'quit nil)))
              (setq workspace (benedict-workspace-create
                               :directory root :model (benedict-test-model)
                               :extensions '((first . nil) (second . nil))))
              (let* ((session (benedict-workspace-session workspace))
                     (id (benedict-session-id session))
                     (store (benedict-store-for-session session)))
                (should (eq workspace
                            (condition-case nil (benedict-workspace-close workspace)
                              (quit 'unexpected-quit))))
                (should (equal calls '(first second)))
                (should (eq (benedict-store-state store) 'closed))
                (should-not (benedict-store-for-session session))
                (let ((resumed (benedict-workspace-resume id)))
                  (should-not (eq workspace resumed))
                  (benedict-workspace-close workspace)
                  (should (eq resumed (benedict-workspace-resume id)))
                  (benedict-workspace-close resumed))))
          (delete-directory root t))))))

(ert-deftest benedict-workspace-failed-construction-continues-after-cleanup-quit ()
  (benedict-test-with-clean-registries
    (benedict-test-with-store-dir dir
      (let* ((root (make-temp-file "benedict-root-" t))
             (benedict-workspace-extension-assemblers nil)
             calls session store)
        (unwind-protect
            (progn
              (benedict-workspace-register-extension
               'first (lambda (s &rest _)
                        (setq session s store (benedict-store-for-session s)))
               (lambda (&rest _) (push 'first calls)))
              (benedict-workspace-register-extension
               'second (lambda (&rest _) nil)
               (lambda (&rest _) (push 'second calls) (signal 'quit nil)))
              (cl-letf (((symbol-function 'benedict-project-attach-instructions)
                         (lambda (&rest _) (error "original construction failure"))))
                (should (eq 'error
                            (condition-case condition
                                (progn (benedict-workspace-create
                                        :directory root :model (benedict-test-model)
                                        :extensions '((first . nil) (second . nil)))
                                       nil)
                              (error (car condition))
                              (quit 'unexpected-quit)))))
              (should (equal calls '(first second)))
              (should-not (benedict-store-for-session session))
              (should (eq (benedict-store-state store) 'closed))
              (let* ((failed-session session)
                     (resumed (benedict-workspace-resume (benedict-session-id failed-session))))
                (should-not (eq failed-session (benedict-workspace-session resumed)))
                (benedict-workspace-close resumed)))
          (delete-directory root t))))))

(ert-deftest benedict-workspace-failed-assembly-continues-after-cleanup-quit ()
  (benedict-test-with-clean-registries
    (benedict-test-with-store-dir dir
      (let* ((root (make-temp-file "benedict-root-" t))
             (benedict-workspace-extension-assemblers nil)
             calls session store)
        (unwind-protect
            (progn
              (benedict-workspace-register-extension
               'first (lambda (s &rest _)
                        (setq session s store (benedict-store-for-session s)))
               (lambda (&rest _) (push 'first calls)))
              (benedict-workspace-register-extension
               'second (lambda (&rest _) nil)
               (lambda (&rest _) (push 'second calls) (signal 'quit nil)))
              (benedict-workspace-register-extension
               'third (lambda (&rest _) (error "original assembly failure")))
              (should (eq 'benedict-workspace-error
                          (condition-case condition
                              (progn (benedict-workspace-create
                                      :directory root :model (benedict-test-model)
                                      :extensions '((first . nil) (second . nil) (third . nil)))
                                     nil)
                            (error (car condition))
                            (quit 'unexpected-quit))))
              (should (equal calls '(first second)))
              (should-not (benedict-store-for-session session))
              (should (eq (benedict-store-state store) 'closed)))
          (delete-directory root t))))))

(ert-deftest benedict-workspace-close-detaches-after-cleanup-nonlocal-exit ()
  (benedict-test-with-clean-registries
    (benedict-test-with-store-dir dir
      (let* ((root (make-temp-file "benedict-root-" t))
             (benedict-workspace-extension-assemblers nil)
             workspace calls)
        (unwind-protect
            (progn
              (benedict-workspace-register-extension
               'first (lambda (&rest _) nil) (lambda (&rest _) (push 'first calls)))
              (benedict-workspace-register-extension
               'escape (lambda (&rest _) nil)
               (lambda (&rest _) (push 'escape calls) (throw 'cleanup-exit 'escaped)))
              (setq workspace (benedict-workspace-create
                               :directory root :model (benedict-test-model)
                               :extensions '((first . nil) (escape . nil))))
              (let* ((session (benedict-workspace-session workspace))
                     (id (benedict-session-id session))
                     (store (benedict-store-for-session session)))
                (should (eq 'escaped
                            (catch 'cleanup-exit (benedict-workspace-close workspace))))
                (should (eq (benedict-store-state store) 'closed))
                (should-not (benedict-store-for-session session))
                (should (equal calls '(first escape)))
                (let ((resumed (benedict-workspace-resume id)))
                  (should-not (eq workspace resumed))
                  (should (eq 'escaped
                              (catch 'cleanup-exit (benedict-workspace-close resumed)))))))
          (delete-directory root t))))))

(ert-deftest benedict-workspace-failed-create-retires-after-cleanup-nonlocal-exit ()
  (benedict-test-with-clean-registries
    (benedict-test-with-store-dir dir
      (let* ((root (make-temp-file "benedict-root-" t))
             (benedict-workspace-extension-assemblers nil)
             session store calls)
        (unwind-protect
            (progn
              (benedict-workspace-register-extension
               'first (lambda (&rest _) nil) (lambda (&rest _) (push 'first calls)))
              (benedict-workspace-register-extension
               'escape (lambda (s &rest _)
                         (setq session s store (benedict-store-for-session s)))
               (lambda (&rest _) (push 'escape calls) (throw 'cleanup-exit 'escaped)))
              (cl-letf (((symbol-function 'benedict-project-attach-instructions)
                         (lambda (&rest _) (error "construction failed"))))
                (should (eq 'escaped
                            (catch 'cleanup-exit
                              (benedict-workspace-create
                               :directory root :model (benedict-test-model)
                               :extensions '((first . nil) (escape . nil)))))))
              (should (equal calls '(first escape)))
              (should-not (benedict-store-for-session session))
              (should (eq (benedict-store-state store) 'closed)))
          (delete-directory root t))))))

(ert-deftest benedict-workspace-failed-assembly-runs-cleanups-after-throw ()
  (benedict-test-with-clean-registries
    (benedict-test-with-store-dir dir
      (let* ((root (make-temp-file "benedict-root-" t))
             (benedict-workspace-extension-assemblers nil)
             session store calls external-resource)
        (unwind-protect
            (progn
              (benedict-workspace-register-extension
               'first (lambda (s &rest _)
                        (setq session s store (benedict-store-for-session s)
                              external-resource t))
               (lambda (&rest _) (push 'first calls) (setq external-resource nil)))
              (benedict-workspace-register-extension
               'second (lambda (&rest _) nil)
               (lambda (&rest _) (push 'second calls) (throw 'cleanup-exit 'original)))
              (benedict-workspace-register-extension
               'third (lambda (&rest _) (error "assembly failure")))
              (should (eq 'original
                          (catch 'cleanup-exit
                            (benedict-workspace-create
                             :directory root :model (benedict-test-model)
                             :extensions '((first . nil) (second . nil) (third . nil))))))
              (should (equal calls '(first second)))
              (should-not external-resource)
              (should-not (benedict-store-for-session session))
              (should (eq (benedict-store-state store) 'closed)))
          (delete-directory root t))))))

(ert-deftest benedict-workspace-repair-runs-cleanups-after-throw ()
  (benedict-test-with-clean-registries
    (benedict-test-with-store-dir dir
      (let* ((root (make-temp-file "benedict-root-" t))
             (benedict-workspace-extension-assemblers nil)
             fail-cleanup calls workspace recovered)
        (unwind-protect
            (progn
              (benedict-workspace-register-extension
               'first (lambda (&rest _) nil) (lambda (&rest _) (push 'first calls)))
              (benedict-workspace-register-extension
               'second (lambda (&rest _) nil)
               (lambda (&rest _)
                 (push 'second calls)
                 (when fail-cleanup (throw 'cleanup-exit 'original))))
              (setq workspace (benedict-workspace-create
                               :directory root :model (benedict-test-model)
                               :extensions '((first . nil) (second . nil))))
              (let ((id (benedict-session-id (benedict-workspace-session workspace))))
                (benedict-workspace-close workspace)
                (let ((benedict-workspace-tool-profiles nil))
                  (setq recovered (benedict-workspace-resume id))))
              (let* ((session (benedict-workspace-session recovered))
                     (tools (benedict-session-tool-selection session))
                     (properties (copy-tree (benedict-session-properties session)))
                     (head (benedict-session-head session)))
                (setq fail-cleanup t calls nil)
                (cl-letf (((symbol-function 'benedict-project-attach-instructions)
                           (lambda (&rest _) (error "repair failure"))))
                  (should (eq 'original
                              (catch 'cleanup-exit
                                (benedict-workspace-repair recovered :tool-profile 'all)))))
                (should (equal calls '(first second)))
                (should (equal tools (benedict-session-tool-selection session)))
                (should (equal properties (benedict-session-properties session)))
                (should (equal head (benedict-session-head session)))
                (should (benedict-workspace-issues recovered))
                (setq fail-cleanup nil)
                (benedict-workspace-close recovered)))
          (delete-directory root t))))))

(provide 'benedict-workspace-live-test)
;;; benedict-workspace-live-test.el ends here
