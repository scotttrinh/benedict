;;; benedict-operation-context-test.el --- Operation context safety -*- lexical-binding: t; -*-

;;; Code:
(require 'test-helper)

(ert-deftest benedict-operation-context-returns-thunk-value ()
  "A wrapper's return value cannot replace the operation result."
  (benedict-test-with-clean-registries
    (let ((session (benedict-session-create)) (calls 0) expected)
      (benedict-session-add-hook
       session 'benedict-operation-context-functions
       (lambda (_session next)
         (should (equal expected (funcall next)))
         'ignored))
      (benedict-session-add-hook
       session 'benedict-operation-context-functions
       (lambda (_session next)
         (should (equal expected (funcall next)))
         nil))
      (dolist (value '((actual result) nil 17))
        (setq expected value)
        (should (equal expected
                       (benedict-hook-operation-context
                        session (lambda () (cl-incf calls) expected)))))
      (should (= calls 3)))))

(ert-deftest benedict-operation-context-nil-success-and-caught-duplicate ()
  "A nil result is successful and a caught duplicate never repeats THUNK."
  (benedict-test-with-clean-registries
    (let ((session (benedict-session-create)) (calls 0) caught)
      (benedict-session-add-hook
       session 'benedict-operation-context-functions
       (lambda (_session next)
         (funcall next)
         (condition-case nil (funcall next)
           (benedict-session-error (setq caught t)))
         'ignored))
      (should-not (benedict-hook-operation-context
                   session (lambda () (cl-incf calls) nil)))
      (should (= calls 1))
      (should caught))))

(ert-deftest benedict-operation-context-rejects-swallowed-nonlocal-next ()
  "Catching an incomplete NEXT cannot make the chain succeed."
  (dolist (exit '(error quit throw))
    (benedict-test-with-clean-registries
      (let ((session (benedict-session-create)) (calls 0) caught)
        (benedict-session-add-hook
         session 'benedict-operation-context-functions
         (lambda (_session next)
           (catch 'operation-context-inner
             (condition-case nil
                 (funcall next)
               ((error quit) (setq caught t))))))
        (benedict-session-add-hook
         session 'benedict-operation-context-functions
         (lambda (_session _next)
           (setq caught t)
           (pcase exit
             ('error (error "inner failure"))
             ('quit (signal 'quit nil))
             ('throw (throw 'operation-context-inner nil)))))
        (should-error (benedict-hook-operation-context session (lambda () (cl-incf calls)))
                      :type 'benedict-session-error)
        (should caught)
        (should (= calls 0))))))

(defun benedict-operation-context-test--exit (exit)
  "Exit nonlocally by EXIT for the operation context tests."
  (pcase exit
    ('quit (signal 'quit nil))
    ('throw (throw 'benedict-operation-context-test-exit 'throw))
    ('error (error "operation context failure"))))

(defun benedict-operation-context-test--resume (continuation)
  "Invoke CONTINUATION and return its nonlocal exit kind."
  (catch 'benedict-operation-context-test-exit
    (condition-case nil
        (progn (funcall continuation) 'returned)
      (quit 'quit))))

(ert-deftest benedict-operation-context-nonlocal-exits-after-preparation ()
  "Quit and throw before NEXT do not strand a resumed request."
  (dolist (exit '(quit throw))
    (benedict-test-with-clean-registries
      (benedict-test-with-manual-defer
        (let* ((script (benedict-provider-fake-script '(((:text "unexpected")))))
               (session (benedict-session-create :model (benedict-provider-fake-model script)))
               held)
          (benedict-session-set-terminal-hook
           session 'benedict-request-prepare-functions
           (lambda (request next _fail)
             (setq held (lambda () (funcall next request))) nil))
          (benedict-session-submit session "go")
          (benedict-test-run-until (lambda () held))
          (should (eq (benedict-session-state session) 'provider-wait))
          (benedict-session-add-hook
           session 'benedict-operation-context-functions
           (lambda (_session next) (funcall next)))
          (benedict-session-add-hook
           session 'benedict-operation-context-functions
           (lambda (_session _next) (benedict-operation-context-test--exit exit)))
          (should (eq exit (benedict-operation-context-test--resume held)))
          (benedict-test-drain)
          (should (eq (benedict-session-state session) 'idle))
          (should-not (benedict-session-run session))
          (should-not (benedict-provider-fake-requests script))
          (should (eq (car (benedict-session-last-error session)) 'benedict-session-error))
          (should (eq (benedict-session-stop-reason session) 'error))
          (funcall held)
          (benedict-test-drain)
          (should-not (benedict-provider-fake-requests script)))))))

(ert-deftest benedict-operation-context-nonlocal-exits-after-dispatch ()
  "Quit and throw before NEXT do not strand a resumed tool dispatch."
  (dolist (exit '(quit throw))
    (benedict-test-with-clean-registries
      (benedict-test-with-manual-defer
        (let* ((script (benedict-provider-fake-script '(((:tool-call context-effect nil)))))
               session held effects)
          (benedict-tool-register
           (benedict-tool-create :id 'context-effect :description "Record an effect."
                                 :parameters nil :sync t
                                 :handler (lambda (_) (setq effects t)
                                            (benedict-tool-result :content "ran"))))
          (setq session (benedict-session-create :model (benedict-provider-fake-model script)
                                                 :tools '(context-effect)))
          (benedict-session-set-terminal-hook
           session 'benedict-tool-dispatch-functions
           (lambda (invocation next) (setq held (lambda () (funcall next invocation)))))
          (benedict-session-submit session "go")
          (benedict-test-run-until (lambda () held))
          (should (eq (benedict-session-state session) 'tool-wait))
          (benedict-session-add-hook
           session 'benedict-operation-context-functions
           (lambda (_session next) (funcall next)))
          (benedict-session-add-hook
           session 'benedict-operation-context-functions
           (lambda (_session _next) (benedict-operation-context-test--exit exit)))
          (should (eq exit (benedict-operation-context-test--resume held)))
          (benedict-test-drain)
          (should (eq (benedict-session-state session) 'idle))
          (should-not (benedict-session-run session))
          (should-not effects)
          (should (eq (car (benedict-session-last-error session)) 'benedict-session-error))
          (should (eq (benedict-session-stop-reason session) 'error))
          (funcall held)
          (benedict-test-drain)
          (should-not effects))))))

(ert-deftest benedict-operation-context-error-fails-once ()
  "Ordinary errors still reach the owning chain's failure callback once."
  (benedict-test-with-clean-registries
    (let ((session (benedict-session-create)) failures)
      (benedict-session-add-hook
       session 'benedict-operation-context-functions
       (lambda (_session _next) (benedict-operation-context-test--exit 'error)))
      (benedict-hook-prepare session nil (lambda (_) (error "unexpected operation"))
                             (lambda (condition) (push condition failures)))
      (should (= 1 (length failures)))
      (should (eq (caar failures) 'error))
      (setq failures nil)
      (benedict-hook-dispatch session nil (lambda (_) (error "unexpected operation"))
                              nil (lambda (condition) (push condition failures)))
      (should (= 1 (length failures)))
      (should (eq (caar failures) 'error)))))

(ert-deftest benedict-operation-context-nonlocal-exit-does-not-fail-replacement ()
  "An invalidated continuation cannot fail a replacement run during cleanup."
  (dolist (stage '(prepare dispatch))
    (dolist (exit '(quit throw))
      (benedict-test-with-clean-registries
        (benedict-test-with-manual-defer
          (let* ((script (benedict-provider-fake-script
                          (if (eq stage 'prepare)
                              '(((:text "replacement")))
                            '(((:tool-call context-replaced nil)) ((:text "replacement"))))))
                 session held wrapper)
            (benedict-tool-register
             (benedict-tool-create :id 'context-replaced :description "Never execute."
                                   :parameters nil :sync t
                                   :handler (lambda (_) (error "old handler ran"))))
            (setq session (benedict-session-create :model (benedict-provider-fake-model script)
                                                   :tools '(context-replaced)))
            (if (eq stage 'prepare)
                (benedict-session-set-terminal-hook
                 session 'benedict-request-prepare-functions
                 (lambda (request next _fail) (setq held (lambda () (funcall next request))) nil))
              (benedict-session-set-terminal-hook
               session 'benedict-tool-dispatch-functions
               (lambda (invocation next) (setq held (lambda () (funcall next invocation))))))
            (benedict-session-submit session "old")
            (benedict-test-run-until (lambda () held))
            (setq wrapper
                  (lambda (_session _next)
                    (benedict-session-remove-hook session 'benedict-operation-context-functions wrapper)
                    (if (eq stage 'prepare)
                        (benedict-session-clear-terminal-hook
                         session 'benedict-request-prepare-functions
                         (cdr (assq 'benedict-request-prepare-functions
                                    (benedict-session-terminal-hooks session))))
                      (benedict-session-clear-terminal-hook
                       session 'benedict-tool-dispatch-functions
                       (cdr (assq 'benedict-tool-dispatch-functions
                                  (benedict-session-terminal-hooks session)))))
                    (benedict-session-abort session)
                    (benedict-test-drain)
                    (benedict-session-submit session "replacement")
                    (benedict-operation-context-test--exit exit)))
            (benedict-session-add-hook session 'benedict-operation-context-functions wrapper)
            (should (eq exit (benedict-operation-context-test--resume held)))
            (benedict-test-drain)
            (should (eq (benedict-session-state session) 'idle))
            (should-not (benedict-session-last-error session))
            (should-not (benedict-session-stop-reason session))
            (should (equal (benedict-entry-text (car (last (benedict-session-path session))))
                           "replacement"))
            (should (= (length (benedict-provider-fake-requests script))
                       (if (eq stage 'prepare) 1 2)))))))))

(ert-deftest benedict-operation-context-nonlocal-exit-preserves-writer ()
  "A managed writer seals a failed request or unanswered tool without effects."
  (dolist (stage '(prepare dispatch))
    (dolist (exit '(quit throw))
      (benedict-test-with-clean-registries
        (benedict-test-with-manual-defer
          (benedict-test-with-store-dir directory
            (let* ((script (benedict-provider-fake-script
                            (if (eq stage 'prepare)
                                '(((:text "not sent")))
                              '(((:tool-call context-stored nil))))))
                   session held effect)
              (benedict-tool-register
               (benedict-tool-create :id 'context-stored :description "Record an effect."
                                     :parameters nil :sync t
                                     :handler (lambda (_) (setq effect t)
                                                (benedict-tool-result :content "ran"))))
              (setq session (benedict-store-new-session
                             :directory directory :model (benedict-provider-fake-model script)
                             :tools '(context-stored)))
              (let ((id (benedict-session-id session))
                    (store (benedict-store-for-session session)))
                (if (eq stage 'prepare)
                    (benedict-session-set-terminal-hook
                     session 'benedict-request-prepare-functions
                     (lambda (request next _fail)
                       (setq held (lambda () (funcall next request))) nil))
                  (benedict-session-set-terminal-hook
                   session 'benedict-tool-dispatch-functions
                   (lambda (invocation next) (setq held (lambda () (funcall next invocation))))))
                (benedict-session-submit session "go")
                (benedict-test-run-until (lambda () held))
                (benedict-session-add-hook
                 session 'benedict-operation-context-functions
                 (lambda (_session _next) (benedict-operation-context-test--exit exit)))
                (should (eq exit (benedict-operation-context-test--resume held)))
                (benedict-test-drain)
                (should (eq (benedict-session-state session) 'idle))
                (should-not effect)
                (should (eq (benedict-store-state store) 'active))
                (benedict-store-verify-publication session)
                (benedict-store-close-session session)
                (let* ((history (benedict-store-load id :directory directory))
                       (inspected (benedict-session-create :transcript history)))
                  (should (= (length (benedict-recovery-unknown-tool-calls inspected))
                             (if (eq stage 'dispatch) 1 0))))))))))))

(provide 'benedict-operation-context-test)
;;; benedict-operation-context-test.el ends here
