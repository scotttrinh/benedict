;;; benedict-distro-setup-test.el --- Configuration cannot dispatch  -*- lexical-binding: t; -*-

;;; Code:
(require 'ert)
(require 'test-helper)
(require 'benedict-distro)

(ert-deftest benedict-distro-setup-new-cannot-drain-a-run ()
  "A configuration callback cannot dispatch a run and then return idle."
  (benedict-test-with-clean-registries
    (benedict-test-with-manual-defer
      (benedict-test-with-store-dir store
        (let* ((root (make-temp-file "benedict-setup-" t))
               (script (benedict-provider-fake-script '(((:text "unexpected")))))
               (model (benedict-provider-fake-model script :id "setup-new"))
               session writer)
          (unwind-protect
              (progn
                (should-error
                 (benedict-distro-new-session
                  :store-directory store :directory root :model model
                  :configure (lambda (current)
                               (setq session current writer (benedict-store-for-session current))
                               (condition-case nil
                                   (progn (benedict-session-submit current "go")
                                          (benedict-test-drain))
                                 (error nil))))
                 :type 'benedict-error)
                (benedict-test-drain)
                (should session)
                (should-not (benedict-provider-fake-requests script))
                (should-not (benedict-store-for-session session))
                (should-not (benedict-session-local-hook-functions session 'benedict-run-start-functions))
                (should-not (gethash (benedict-store--session-key store (benedict-session-id session))
                                     benedict-store--live))
                (should-not (eq (benedict-store-state writer) 'active)))
            (delete-directory root t)))))))

(ert-deftest benedict-distro-setup-resume-cannot-drain-a-run ()
  "A resumed configuration cannot dispatch a run and then return idle."
  (benedict-test-with-clean-registries
    (benedict-test-with-manual-defer
      (benedict-test-with-store-dir store
        (let* ((root (make-temp-file "benedict-setup-" t))
               (script (benedict-provider-fake-script '(((:text "unexpected")))))
               (model (benedict-provider-fake-model script :id "setup-resume"))
               session writer id)
          (unwind-protect
              (progn
                (setq session (benedict-distro-new-session
                               :store-directory store :directory root :model model :configure #'ignore)
                      id (benedict-session-id session))
                (benedict-store-close-session session)
                (setq session nil)
                (should-error
                 (benedict-distro-resume-session
                  id :store-directory store :model model
                  :configure (lambda (current)
                               (setq session current writer (benedict-store-for-session current))
                               (condition-case nil
                                   (progn (benedict-session-submit current "go")
                                          (benedict-test-drain))
                                 (error nil))))
                 :type 'benedict-error)
                (benedict-test-drain)
                (should session)
                (should-not (benedict-provider-fake-requests script))
                (should-not (benedict-store-for-session session))
                (should-not (benedict-session-local-hook-functions session 'benedict-run-start-functions))
                (should-not (gethash (benedict-store--session-key store id) benedict-store--live))
                (should-not (eq (benedict-store-state writer) 'active)))
            (delete-directory root t)))))))

(ert-deftest benedict-distro-setup-global-observer-failure-still-rejects ()
  "An earlier global observer cannot hide a failed setup-time run attempt."
  (benedict-test-with-clean-registries
    (benedict-test-with-manual-defer
      (benedict-test-with-store-dir store
        (let* ((root (make-temp-file "benedict-setup-" t))
               (script (benedict-provider-fake-script '(((:text "unexpected")))))
               (model (benedict-provider-fake-model script :id "setup-observer"))
               session writer)
          (unwind-protect
              (progn
                (add-hook 'benedict-run-start-functions (lambda (_) (error "global observer")))
                (should-error
                 (benedict-distro-new-session
                  :store-directory store :directory root :model model
                  :configure (lambda (current)
                               (setq session current writer (benedict-store-for-session current))
                               (condition-case nil
                                   (progn (benedict-session-submit current "go")
                                          (benedict-test-drain))
                                 (error nil))))
                 :type 'benedict-error)
                (benedict-test-drain)
                (should-not (benedict-provider-fake-requests script))
                (should-not (benedict-store-for-session session))
                (should-not (eq (benedict-store-state writer) 'active)))
            (delete-directory root t)))))))

(ert-deftest benedict-distro-setup-preserves-user-hook-and-normal-runs ()
  "The temporary guard is gone after setup, preserving configured hooks."
  (benedict-test-with-clean-registries
    (benedict-test-with-manual-defer
      (benedict-test-with-store-dir store
        (let* ((root (make-temp-file "benedict-setup-" t))
               (script (benedict-provider-fake-script '(((:text "normal")))))
               (model (benedict-provider-fake-model script :id "setup-normal"))
               (calls 0) (hook (lambda (_) (cl-incf calls))) session)
          (unwind-protect
              (progn
                (setq session (benedict-distro-new-session
                               :store-directory store :directory root :model model
                               :configure (lambda (current)
                                            (benedict-session-add-hook current 'benedict-run-start-functions hook))))
                (should (equal (benedict-session-local-hook-functions session 'benedict-run-start-functions)
                               (list hook)))
                (benedict-session-submit session "normal")
                (benedict-test-drain)
                (should (= calls 1))
                (should (= (length (benedict-provider-fake-requests script)) 1))
                (benedict-store-close-session session))
            (delete-directory root t)))))))

(provide 'benedict-distro-setup-test)
;;; benedict-distro-setup-test.el ends here
