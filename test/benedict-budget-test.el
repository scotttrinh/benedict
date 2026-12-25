;;; benedict-budget-test.el --- Tool turn budget end-to-end  -*- lexical-binding: t; -*-

;;; Code:
(require 'ert)
(require 'test-helper)
(require 'benedict-distro)

(ert-deftest benedict-budget-distro-stops-and-new-input-continues ()
  "A distro workspace stops before the next request and accepts new input."
  (benedict-test-with-clean-registries
    (benedict-test-with-store-dir store-dir
      (benedict-test-with-manual-defer
        (let* ((root (make-temp-file "benedict-budget-" t))
               (benedict-budget-tool-turn-limit 2)
               (script (benedict-provider-fake-script
                        '(((:tool-call budget-test-tool nil))
                          ((:tool-call budget-test-tool nil))
                          ((:text "continued")))))
               (model (benedict-provider-fake-model script :id "budget-test"))
               workspace)
          (unwind-protect
              (progn
                (benedict-deftool budget-test-tool :parameters nil :sync t
                  :handler (lambda (_) (benedict-tool-result :content "ok")))
                (benedict-workspace-register-tool-profile 'budget-test (lambda () '(budget-test-tool)))
                (setq workspace (benedict-distro-new-project-session
                                 :directory root :model model :tool-profile 'budget-test))
                (let* ((session (benedict-workspace-session workspace))
                       (collect (benedict-headless-run session "go")))
                  (benedict-test-drain)
                  (should (= 2 (length (benedict-provider-fake-requests script))))
                  (should (string-match-p "tool.*limit" (benedict-session-stop-reason session)))
                  (should (string-match-p "[Ss]ubmit" (funcall collect)))
                  (benedict-session-submit session nil)
                  (benedict-test-drain)
                  (should (= 2 (length (benedict-provider-fake-requests script))))
                  (should (eq 'benedict-budget-exhausted
                              (car (benedict-session-last-error session))))
                  (should-not (benedict-retry-pending-p session))
                  (benedict-session-submit session "continue")
                  (benedict-test-drain)
                  (should (= 3 (length (benedict-provider-fake-requests script))))
                  (should-not (benedict-session-stop-reason session))))
            (when workspace (benedict-workspace-close workspace))
            (benedict-headless-uninstall)
            (delete-directory root t)))))))

(ert-deftest benedict-budget-delivered-steering-resets-without-stale-stop ()
  "Steering delivered at the limit gets a fresh budget and no stale reason."
  (dolist (method '(steer follow-up))
    (benedict-test-with-clean-registries
      (benedict-test-with-store-dir store-dir
        (benedict-test-with-manual-defer
          (let* ((root (make-temp-file "benedict-budget-steer-" t))
                 (benedict-budget-tool-turn-limit 1)
                 (script (benedict-provider-fake-script
                          '(((:tool-call budget-test-tool nil)) ((:text "ok")))))
                 (model (benedict-provider-fake-model script :id "budget-steer"))
                 workspace)
            (unwind-protect
                (progn
                  (benedict-deftool budget-test-tool :parameters nil :sync t
                    :handler (lambda (_) (benedict-tool-result :content "ok")))
                  (benedict-workspace-register-tool-profile 'budget-test (lambda () '(budget-test-tool)))
                  (setq workspace (benedict-distro-new-project-session
                                   :directory root :model model :tool-profile 'budget-test))
                  (let* ((session (benedict-workspace-session workspace))
                         (collect (benedict-headless-run session "go")))
                    (pcase method
                      ('steer (benedict-session-steer session "steering"))
                      ('follow-up (benedict-session-follow-up session "follow-up")))
                    (benedict-test-drain)
                    (should (= 2 (length (benedict-provider-fake-requests script))))
                    (should-not (benedict-session-stop-reason session))
                    (should-not (string-match-p "tool turn limit" (funcall collect)))
                    (should (= 0 (benedict-budget-tool-turn-count session)))))
              (when workspace (benedict-workspace-close workspace))
              (benedict-headless-uninstall)
              (delete-directory root t))))))))

(ert-deftest benedict-budget-resume-keeps-transcript-budget ()
  "Closing and resuming a distro workspace does not replenish its budget."
  (benedict-test-with-clean-registries
    (benedict-test-with-store-dir store-dir
      (benedict-test-with-manual-defer
        (let* ((root (make-temp-file "benedict-budget-resume-" t))
               (benedict-budget-tool-turn-limit 1)
               (script (benedict-provider-fake-script
                        '(((:tool-call budget-test-tool nil)) ((:text "continued")))))
               (model (benedict-provider-fake-model script :id "budget-resume"))
               workspace)
          (unwind-protect
              (progn
                (benedict-deftool budget-test-tool :parameters nil :sync t
                  :handler (lambda (_) (benedict-tool-result :content "ok")))
                (benedict-workspace-register-tool-profile 'budget-test (lambda () '(budget-test-tool)))
                (setq workspace (benedict-distro-new-project-session
                                 :directory root :model model :tool-profile 'budget-test))
                (let* ((session (benedict-workspace-session workspace))
                       (id (benedict-session-id session)))
                  (benedict-session-submit session "go")
                  (benedict-test-drain)
                  (should (= 1 (length (benedict-provider-fake-requests script))))
                  (benedict-workspace-close workspace)
                  (setq workspace (benedict-distro-resume-project-session id))
                  (setq session (benedict-workspace-session workspace))
                  (benedict-session-submit session nil)
                  (benedict-test-drain)
                  (should (= 1 (length (benedict-provider-fake-requests script))))
                  (should (eq 'benedict-budget-exhausted (car (benedict-session-last-error session))))
                  (benedict-session-submit session "continue")
                  (benedict-test-drain)
                  (should (= 2 (length (benedict-provider-fake-requests script))))))
            (when workspace (benedict-workspace-close workspace))
            (delete-directory root t)))))))

(ert-deftest benedict-budget-rejects-invalid-limits ()
  "Invalid limits cannot create a store or alter a live workspace on resume."
  (benedict-test-with-clean-registries
    (benedict-test-with-store-dir store-dir
      (let* ((root (make-temp-file "benedict-budget-invalid-" t))
             (model (benedict-provider-fake-model
                     (benedict-provider-fake-script nil) :id "budget-invalid"))
             workspace)
        (unwind-protect
            (progn
              (benedict-workspace-register-tool-profile 'budget-test (lambda () nil))
              (dolist (limit '(nil 0 -1 1.5 "2"))
                (let ((benedict-budget-tool-turn-limit limit))
                  (should-error (benedict-distro-new-project-session
                                 :directory root :model model :tool-profile 'budget-test)
                                :type 'benedict-error)
                  (should-not (directory-files store-dir nil directory-files-no-dot-files-regexp))))
              (setq workspace (benedict-distro-new-project-session
                               :directory root :model model :tool-profile 'budget-test))
              (let* ((session (benedict-workspace-session workspace))
                     (id (benedict-session-id session))
                     (head (benedict-session-head session))
                     (files (directory-files-recursively store-dir ".")))
                (dolist (limit '(nil 0 -1 1.5 "2"))
                  (let ((benedict-budget-tool-turn-limit limit))
                    (should-error (benedict-distro-resume-project-session id)
                                  :type 'benedict-error)
                    (should (equal head (benedict-session-head session)))
                    (should (equal files (directory-files-recursively store-dir ".")))))
                (should (eq workspace (benedict-distro-resume-project-session id)))))
          (when workspace (benedict-workspace-close workspace))
          (delete-directory root t))))))

(ert-deftest benedict-budget-counts-turns-not-tool-calls ()
  "Several calls in one turn consume one unit, for small configured limits."
  (dolist (limit '(1 2 3))
    (benedict-test-with-clean-registries
      (benedict-test-with-manual-defer
        (let* ((benedict-budget-tool-turn-limit limit)
               (turn '((:tool-call budget-test-tool nil :id "a")
                       (:tool-call budget-test-tool nil :id "b")))
               (session (benedict-test-session
                         (append (make-list limit turn) '(((:text "unexpected"))))
                         :tools nil)))
          (benedict-deftool budget-test-tool :parameters nil :sync t
            :handler (lambda (_) (benedict-tool-result :content "ok")))
          (setf (benedict-session-tool-selection session) '(budget-test-tool))
          (benedict-budget-attach session)
          (benedict-session-submit session "go")
          (benedict-test-drain)
          (let ((script (benedict-provider-fake-script-of (benedict-session-model session))))
            (should (= limit (length (benedict-provider-fake-requests script)))))
          (should (= limit (benedict-budget-tool-turn-count session)))
          (should (string-match-p "tool turn limit" (benedict-session-stop-reason session))))))))

(ert-deftest benedict-budget-automatic-retry-does-not-reset ()
  "A retry between tool turns does not grant another budget."
  (benedict-test-with-clean-registries
    (benedict-test-with-store-dir store-dir
      (benedict-test-with-manual-defer
        (let* ((root (make-temp-file "benedict-budget-retry-" t))
               (benedict-budget-tool-turn-limit 2)
               (benedict-retry-policy-function (lambda (&rest _) 1))
               (script (benedict-provider-fake-script
                        '(((:tool-call budget-test-tool nil))
                          ((:error :reason error :message "transient"))
                          ((:tool-call budget-test-tool nil))
                          ((:text "unexpected")))))
               (model (benedict-provider-fake-model script :id "budget-retry"))
               timers workspace)
          (cl-letf (((symbol-function 'run-at-time)
                     (lambda (_delay _repeat callback &rest _args)
                       (let ((timer (list callback))) (push timer timers) timer)))
                    ((symbol-function 'cancel-timer) (lambda (_timer) nil)))
            (unwind-protect
                (progn
                  (benedict-deftool budget-test-tool :parameters nil :sync t
                    :handler (lambda (_) (benedict-tool-result :content "ok")))
                  (benedict-workspace-register-tool-profile 'budget-test (lambda () '(budget-test-tool)))
                  (setq workspace (benedict-distro-new-project-session
                                   :directory root :model model :tool-profile 'budget-test))
                  (let ((session (benedict-workspace-session workspace)))
                    (benedict-session-submit session "go")
                    (benedict-test-drain)
                    (should (benedict-retry-pending-p session))
                    (funcall (caar timers))
                    (benedict-test-drain)
                    (should (= 3 (length (benedict-provider-fake-requests script))))
                    (should (= 2 (benedict-budget-tool-turn-count session)))
                    (should (string-match-p "tool turn limit" (benedict-session-stop-reason session)))
                    (should-not (benedict-retry-pending-p session))))
              (when workspace (benedict-workspace-close workspace))
              (delete-directory root t))))))))

(provide 'benedict-budget-test)
;;; benedict-budget-test.el ends here
