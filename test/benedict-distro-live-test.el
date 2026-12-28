;;; benedict-distro-live-test.el --- Live store and distro sessions  -*- lexical-binding: t; -*-

;;; Code:
(require 'test-helper)
(require 'benedict-distro)

(ert-deftest benedict-distro-live-reuse-close-and-buffer-death ()
  (benedict-test-with-clean-registries
    (benedict-test-with-manual-defer
      (benedict-test-with-store-dir dir
        (let* ((root (make-temp-file "benedict-root-" t))
               (alias (concat (directory-file-name dir) "-alias"))
               (session (benedict-distro-new-session
                         :store-directory dir :directory root :model (benedict-test-model)
                         :configure #'ignore))
               (id (benedict-session-id session))
               (buffer (benedict-chat-for-session session)) next)
          (unwind-protect
              (progn
                (should (equal (buffer-local-value 'default-directory buffer)
                               (benedict-project-root root)))
                (make-symbolic-link dir alias)
                (cl-letf (((symbol-function 'benedict-store-snapshot)
                           (lambda (&rest _) (error "live lookup scanned the store"))))
                  (should (eq session (benedict-distro-resume-session
                                       id :store-directory alias :tip 'ignored
                                       :configure (lambda (_) (error "reconfigured"))))))
                (with-current-buffer buffer
                  (let ((inhibit-read-only t)) (goto-char (point-max)) (insert "DRAFT")))
                (should (eq buffer (benedict-chat-for-session session)))
                (with-current-buffer buffer (should (string-match-p "DRAFT" (buffer-string))))
                (kill-buffer buffer)
                (setq buffer (benedict-chat-for-session session))
                (should (buffer-live-p buffer))
                (should (eq session (buffer-local-value 'benedict-chat--session buffer)))
                (benedict-session-submit session "busy")
                (should-error (benedict-store-close-session session) :type 'benedict-store-error)
                (should (eq session (benedict-distro-resume-session id :store-directory dir)))
                (benedict-test-drain)
                (benedict-store-close-session session)
                (should-not (benedict-store-for-session session))
                (setq next (benedict-distro-resume-session
                            id :store-directory dir :model (benedict-test-model) :configure #'ignore))
                (should-not (eq session next))
                (benedict-store-close-session session)
                (should (eq next (benedict-distro-resume-session id :store-directory dir)))
                (benedict-store-close-session next))
            (when (buffer-live-p buffer) (kill-buffer buffer))
            (when (file-symlink-p alias) (delete-file alias))
            (delete-directory root t)))))))

(ert-deftest benedict-distro-live-distinguishes-stores-with-equal-ids ()
  (benedict-test-with-clean-registries
    (benedict-test-with-manual-defer
      (benedict-test-with-store-dir dir
        (let* ((root (make-temp-file "benedict-root-" t))
               (other-dir (make-temp-file "benedict-other-store-" t))
               (session (benedict-distro-new-session
                         :store-directory dir :directory root :model (benedict-test-model)
                         :configure #'ignore))
               (id (benedict-session-id session)) other first-buffer second-buffer)
          (unwind-protect
              (progn
                (copy-directory (expand-file-name (concat id ".pages") dir)
                                (expand-file-name (concat id ".pages") other-dir))
                (let ((tip (car (benedict-store-snapshot-tips
                                 (benedict-store-snapshot id :directory other-dir)))))
                  (setq other (benedict-distro-resume-session
                               id :store-directory other-dir :tip tip
                               :model (benedict-test-model) :configure #'ignore)))
                (should-not (eq session other))
                (setq first-buffer (benedict-chat-for-session session)
                      second-buffer (benedict-chat-for-session other))
                (should-not (eq first-buffer second-buffer))
                (should (eq session (buffer-local-value 'benedict-chat--session first-buffer)))
                (should (eq other (buffer-local-value 'benedict-chat--session second-buffer)))
                (should (eq other (benedict-distro-resume-session id :store-directory other-dir)))
                (benedict-store-close-session other)
                (benedict-store-close-session session))
            (when (buffer-live-p first-buffer) (kill-buffer first-buffer))
            (when (buffer-live-p second-buffer) (kill-buffer second-buffer))
            (delete-directory root t)
            (delete-directory other-dir t)))))))

(ert-deftest benedict-distro-live-closed-session-cannot-dispatch ()
  (benedict-test-with-clean-registries
    (benedict-test-with-manual-defer
      (benedict-test-with-store-dir dir
        (let* ((root (make-temp-file "benedict-root-" t))
               (script (benedict-provider-fake-script '(((:text "unexpected")))))
               (session (benedict-distro-new-session
                         :store-directory dir :directory root
                         :model (benedict-provider-fake-model script) :configure #'ignore)))
          (unwind-protect
              (progn
                (benedict-store-close-session session)
                (benedict-session-submit session "must not dispatch")
                (benedict-test-drain)
                (should-not (benedict-provider-fake-requests script))
                (should (eq (car (benedict-session-last-error session)) 'benedict-store-error)))
            (delete-directory root t)))))))

(ert-deftest benedict-distro-live-close-publication-failure-retires-writer ()
  (benedict-test-with-clean-registries
    (benedict-test-with-manual-defer
      (benedict-test-with-store-dir dir
        (let* ((session (benedict-store-new-session :directory dir))
               (id (benedict-session-id session))
               (store (benedict-store-for-session session)))
          (cl-letf (((symbol-function 'benedict-store--publish)
                     (lambda (&rest _) (error "injected seal failure"))))
            (should-error (benedict-store-close-session session)))
          (should (eq (benedict-store-state store) 'failed))
          (should-not (benedict-store-for-session session))
          (should-not (benedict-store-live-session id dir))
          (should-error (benedict-store-resume-session id :directory dir)
                        :type 'benedict-store-choice-required)
          (benedict-store-close-session session))))))

(defconst benedict-distro-live-test--exits
  (list (cons 'error (lambda () (error "injected failure")))
        (cons 'quit (lambda () (signal 'quit nil)))
        (cons 'throw (lambda () (throw 'benedict-distro-live-test-exit 'throw))))
  "Expected outcomes and functions that produce the corresponding exits.")

(defun benedict-distro-live-test--outcome (function)
  "Call FUNCTION and return its exit outcome."
  (catch 'benedict-distro-live-test-exit
    (condition-case nil
        (progn (funcall function) 'returned)
      (error 'error) (quit 'quit))))

(defun benedict-distro-live-test--assert-setup-unwound (session writer dir model)
  "Check SESSION and WRITER were retired under DIR, then resume with MODEL."
  (let ((id (benedict-session-id session)))
    (should-not (benedict-store-for-session session))
    (should (eq (benedict-store-state writer) 'closed))
    (should-not (benedict-store-live-session id dir))
    (should-not (benedict-session-hooks session))
    (should-not (benedict-session-terminal-hooks session))
    (should-not (benedict-session-properties session))
    (let ((next (benedict-distro-resume-session
                 id :store-directory dir :model model :configure #'ignore)))
      (should-not (eq session next))
      (benedict-store-close-session next))))

(ert-deftest benedict-distro-live-failed-new-configuration-retires-writer ()
  (dolist (exit benedict-distro-live-test--exits)
    (benedict-test-with-clean-registries
      (benedict-test-with-manual-defer
        (benedict-test-with-store-dir dir
          (let ((root (make-temp-file "benedict-root-" t))
                (model (benedict-test-model)) session writer)
            (unwind-protect
                (progn
                  (should (eq (car exit)
                              (benedict-distro-live-test--outcome
                               (lambda ()
                                 (benedict-distro-new-session
                                  :store-directory dir :directory root :model model
                                  :configure (lambda (candidate)
                                               (setq session candidate writer (benedict-store-for-session candidate))
                                               (funcall (cdr exit))))))))
                  (benedict-distro-live-test--assert-setup-unwound session writer dir model))
              (delete-directory root t))))))))

(ert-deftest benedict-distro-live-failed-resume-configuration-retires-writer ()
  (dolist (exit benedict-distro-live-test--exits)
    (benedict-test-with-clean-registries
      (benedict-test-with-manual-defer
        (benedict-test-with-store-dir dir
          (let* ((root (make-temp-file "benedict-root-" t))
                 (model (benedict-test-model))
                 (first (benedict-distro-new-session
                         :store-directory dir :directory root :model model :configure #'ignore))
                 (id (benedict-session-id first)) session writer)
            (unwind-protect
                (progn
                  (benedict-store-close-session first)
                  (should (eq (car exit)
                              (benedict-distro-live-test--outcome
                               (lambda ()
                                 (benedict-distro-resume-session
                                  id :store-directory dir :model model
                                  :configure (lambda (candidate)
                                               (setq session candidate writer (benedict-store-for-session candidate))
                                               (funcall (cdr exit))))))))
                  (benedict-distro-live-test--assert-setup-unwound session writer dir model))
              (delete-directory root t))))))))

(ert-deftest benedict-distro-live-failed-relocation-configuration ()
  "A published relocation survives a later configuration quit and can be resumed."
  (benedict-test-with-clean-registries
    (benedict-test-with-manual-defer
      (benedict-test-with-store-dir dir
        (let* ((root (make-temp-file "benedict-root-" t))
               (replacement (make-temp-file "benedict-root-" t))
               (model (benedict-test-model))
               (first (benedict-distro-new-session
                       :store-directory dir :directory root :model model :configure #'ignore))
               (id (benedict-session-id first)) failed writer)
          (unwind-protect
              (progn
                (benedict-store-close-session first)
                (should (condition-case nil
                            (progn
                              (benedict-distro-resume-session
                               id :store-directory dir :directory replacement :model model
                               :configure (lambda (s)
                                            (setq failed s writer (benedict-store-for-session s))
                                            (signal 'quit nil)))
                              nil)
                          (quit t)))
                (should-not (benedict-store-for-session failed))
                (should (eq (benedict-store-state writer) 'closed))
                (should (equal (benedict-project-root replacement)
                               (benedict-project-history-root
                                (benedict-transcript-path
                                 (benedict-store-load id :directory dir)))))
                (let ((next (benedict-distro-resume-session
                             id :store-directory dir :model model :configure #'ignore)))
                  (should-not (eq failed next))
                  (should (equal (benedict-project-root replacement)
                                 (benedict-session-get next :benedict-project-root)))
                  (benedict-store-close-session next)))
            (delete-directory root t)
            (delete-directory replacement t)))))))

(defconst benedict-distro-live-test--close-cleanup-exits
  (list (cons 'returned (lambda () (error "cleanup")))
        (cons 'returned (lambda () (signal 'quit nil)))
        (cons 'throw (lambda () (throw 'benedict-distro-live-test-exit 'throw))))
  "Expected close outcomes and cleanup functions that produce them.")

(defconst benedict-distro-live-test--setup-cleanup-exits
  (list (cons 'error (lambda () (error "cleanup")))
        (cons 'error (lambda () (signal 'quit nil)))
        (cons 'throw (lambda () (throw 'benedict-distro-live-test-exit 'throw))))
  "Expected setup outcomes and cleanup functions that produce them.")

(defun benedict-distro-live-test--assert-cleanup-retired (session writer dir model)
  "Check SESSION and WRITER were retired under DIR, then resume with MODEL."
  (let ((id (benedict-session-id session)))
    (should (eq (benedict-store-state writer) 'closed))
    (should-not (benedict-store-for-session session))
    (should-not (benedict-store-live-session id dir))
    (benedict-store-close-session session)
    (let ((next (benedict-distro-resume-session
                 id :store-directory dir :model model :configure #'ignore)))
      (should-not (eq session next))
      (benedict-store-close-session next))))

(ert-deftest benedict-distro-live-close-cleanup-nonlocal-exits ()
  "Close retires the writer even when an earlier cleanup exits."
  (dolist (case benedict-distro-live-test--close-cleanup-exits)
    (benedict-test-with-clean-registries
      (benedict-test-with-manual-defer
        (benedict-test-with-store-dir dir
          (let* ((root (make-temp-file "benedict-root-" t))
                 (model (benedict-test-model))
                 (real-final (symbol-function 'benedict-compact-detach))
                 (session (benedict-distro-new-session
                           :store-directory dir :directory root :model model :configure #'ignore))
                 (writer (benedict-store-for-session session)) calls)
            (unwind-protect
                (progn
                  (cl-letf (((symbol-function 'benedict-retry-cancel)
                             (lambda (_) (push 'first calls) (funcall (cdr case))))
                            ((symbol-function 'benedict-compact-detach)
                             (lambda (s) (push 'last calls) (funcall real-final s))))
                    (should (eq (car case)
                                (benedict-distro-live-test--outcome
                                 (lambda () (benedict-store-close-session session))))))
                  (should (equal calls '(last first)))
                  (benedict-distro-live-test--assert-cleanup-retired session writer dir model))
              (delete-directory root t))))))))

(ert-deftest benedict-distro-live-failed-setup-cleanup-nonlocal-exits ()
  "Setup failure retires the writer even when an earlier cleanup exits."
  (dolist (case benedict-distro-live-test--setup-cleanup-exits)
    (benedict-test-with-clean-registries
      (benedict-test-with-manual-defer
        (benedict-test-with-store-dir dir
          (let* ((root (make-temp-file "benedict-root-" t))
                 (model (benedict-test-model))
                 (real-final (symbol-function 'benedict-compact-detach))
                 calls session writer)
            (unwind-protect
                (progn
                  (cl-letf (((symbol-function 'benedict-retry-cancel)
                             (lambda (_) (push 'first calls) (funcall (cdr case))))
                            ((symbol-function 'benedict-compact-detach)
                             (lambda (s) (push 'last calls) (funcall real-final s))))
                    (should (eq (car case)
                                (benedict-distro-live-test--outcome
                                 (lambda ()
                                   (benedict-distro-new-session
                                    :store-directory dir :directory root :model model
                                    :configure (lambda (s)
                                                 (setq session s writer (benedict-store-for-session s))
                                                 (error "setup failed"))))))))
                  (should (equal calls '(last first)))
                  (benedict-distro-live-test--assert-cleanup-retired session writer dir model))
              (delete-directory root t))))))))

(provide 'benedict-distro-live-test)
;;; benedict-distro-live-test.el ends here
