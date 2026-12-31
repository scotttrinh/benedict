;;; benedict-process-yield-edge-test.el --- Process yield lifecycle edges  -*- lexical-binding: t; -*-

;;; Commentary:
;; Behavioral checks for failed yield setup and cancellation during a yield.

;;; Code:

(require 'test-helper)
(require 'benedict-process)

(defconst benedict-process-yield-edge-test--tool (benedict-tool-get 'process-start))

(defun benedict-process-yield-edge-test--wait (predicate seconds)
  "Service process events until PREDICATE succeeds or SECONDS elapse."
  (let ((deadline (+ (float-time) seconds)))
    (while (and (not (funcall predicate)) (< (float-time) deadline))
      (accept-process-output nil 0.02))
    (funcall predicate)))

(ert-deftest benedict-process-yield-edge-timer-setup-failure-cleans-job ()
  "A failed yield timer returns an error without a live child or waiter."
  (benedict-test-with-clean-registries
    (benedict-tool-register benedict-process-yield-edge-test--tool)
    (let* ((benedict-process--jobs (make-hash-table :test #'eq :weakness 'key))
           (benedict-process--counters (make-hash-table :test #'eq :weakness 'key))
           (session (benedict-session-create))
           (invocation (benedict-invocation-create
                        :id "timer-failure" :name 'process-start
                        :arguments (list :argv ["sh" "-c" "exec sleep 30"]
                                         :yield_ms 1000)))
           (make-process-original (symbol-function 'make-process))
           process job timer-attempted result (calls 0))
      (unwind-protect
          (progn
            (let ((benedict-current-session session))
              (cl-letf (((symbol-function 'make-process)
                         (lambda (&rest args)
                           (setq process (apply make-process-original args))))
                        ((symbol-function 'run-at-time)
                         (lambda (&rest _args)
                           (setq timer-attempted t)
                           (benedict-process--map-session
                            session (lambda (candidate) (setq job candidate)))
                           (error "injected yield timer failure"))))
                (benedict-tool-execute
                 invocation (lambda (value) (cl-incf calls) (setq result value)))))
            (should timer-attempted)
            (should (= calls 1))
            (should (benedict-tool-result-value-error-p result))
            (should (string-match-p "injected yield timer failure"
                                    (benedict-tool-result-value-content result)))
            (when process
              (should (benedict-process-yield-edge-test--wait
                       (lambda () (not (process-live-p process))) 1)))
            (when job
              (should-not (benedict-process-job-waiters job))
              (should-not (benedict-process-job-yield-timers job))))
        (benedict-process-detach session)))))

(ert-deftest benedict-process-yield-edge-cancel-retires-yield-deadline ()
  "Cancellation still completes a pending start if escaped stderr stays open."
  (benedict-test-with-clean-registries
    (benedict-tool-register benedict-process-yield-edge-test--tool)
    (let* ((benedict-process--jobs (make-hash-table :test #'eq :weakness 'key))
           (benedict-process--counters (make-hash-table :test #'eq :weakness 'key))
           (session (benedict-session-create))
           (directory (make-temp-file "benedict-yield-edge-" t))
           (pid-file (expand-file-name "child-pid" directory))
           (program (concat "$|=1; my $p=fork(); die 'fork' unless defined $p; "
                            "if (!$p) { POSIX::setsid() >= 0 or die 'setsid'; "
                            "open(my $f, '>', $ARGV[0]) or die 'pidfile'; "
                            "print $f $$; close($f); print qq(ready\\n); "
                            "sleep 10; exit 0; } sleep 10;"))
           (invocation (benedict-invocation-create
                        :id "cancel-yield" :name 'process-start
                        :arguments (list :argv (vector "perl" "-MPOSIX" "-e" program pid-file)
                                         :yield_ms 1000)))
           (run-at-time-original (symbol-function 'run-at-time))
           timers job result (calls 0) child-pid child-killed)
      (unwind-protect
          (progn
            (let ((benedict-current-session session))
              (cl-letf (((symbol-function 'run-at-time)
                         (lambda (&rest args)
                           (let ((timer (apply run-at-time-original args)))
                             (push timer timers)
                             timer))))
                (benedict-tool-execute
                 invocation (lambda (value) (cl-incf calls) (setq result value)))))
            (benedict-process--map-session session (lambda (candidate) (setq job candidate)))
            (should job)
            (should (benedict-process-yield-edge-test--wait
                     (lambda () (and (file-exists-p pid-file)
                                     (string-match-p "ready" (benedict-process-job-stdout job))))
                     3))
            (setq child-pid
                  (with-temp-buffer
                    (insert-file-contents pid-file)
                    (let ((text (buffer-string)))
                      (should (string-match-p "\\`[0-9]+\\'" text))
                      (string-to-number text))))
            (should (> child-pid 1))
            (should-not result)
            (benedict-process-cancel session (benedict-process-job-id job))
            (should (benedict-process-yield-edge-test--wait (lambda () result) 1.5))
            (should-not (benedict-tool-result-value-error-p result))
            (let ((meta (benedict-tool-result-value-meta result)))
              (should (equal (plist-get meta :job-id) (benedict-process-job-id job)))
              (should (memq (plist-get meta :status) '(running exited signaled cancelled))))
            (should (process-attributes child-pid))
            (should (benedict-process-yield-edge-test--wait
                     (lambda () (benedict-process-job-main-completed job)) 1))
            (should-not (benedict-process-job-stderr-completed job))
            (signal-process child-pid 'SIGKILL)
            (setq child-killed t)
            (should (benedict-process-yield-edge-test--wait
                     (lambda () (benedict-process-job-completed job)) 1))
            (benedict-process-yield-edge-test--wait (lambda () nil) 1.1)
            (should (= calls 1))
            (should-not (benedict-process-job-yield-timers job))
            (should-not (benedict-process-job-wait-timers job))
            (dolist (timer timers)
              (should-not (memq timer timer-list))
              (should-not (memq timer timer-idle-list))))
        (unless child-pid
          (when (file-exists-p pid-file)
            (setq child-pid
                  (with-temp-buffer
                    (insert-file-contents pid-file)
                    (let ((text (buffer-string)))
                      (and (string-match-p "\\`[0-9]+\\'" text)
                           (string-to-number text)))))))
        (when (and child-pid (> child-pid 1) (not child-killed))
          (ignore-errors (signal-process child-pid 'SIGKILL)))
        (benedict-process-detach session)
        (delete-directory directory t)))))

(ert-deftest benedict-process-yield-edge-reentrant-waiter-delivers-once ()
  "Terminal publication retires yield timers before invoking other waiters."
  (benedict-test-with-clean-registries
    (benedict-tool-register benedict-process-yield-edge-test--tool)
    (let* ((benedict-process--jobs (make-hash-table :test #'eq :weakness 'key))
           (benedict-process--counters (make-hash-table :test #'eq :weakness 'key))
           (session (benedict-session-create))
           (invocation (benedict-invocation-create
                        :id "reentrant-yield" :name 'process-start
                        :arguments (list :argv ["sh" "-c" "IFS= read -r line; printf done"]
                                         :yield_ms 400)))
           (calls 0) result job timer waiter-called timer-retired)
      (unwind-protect
          (progn
            (let ((benedict-current-session session))
              (benedict-tool-execute
               invocation (lambda (value) (cl-incf calls) (setq result value))))
            (benedict-process--map-session session (lambda (candidate) (setq job candidate)))
            (should job)
            (should-not result)
            (should (= (length (benedict-process-job-yield-timers job)) 1))
            (setq timer (caar (benedict-process-job-yield-timers job)))
            (should (timerp timer))
            (should (memq timer timer-list))
            ;; Regular waiters are delivered before the older yield waiter.
            (benedict-process-wait
             session (benedict-process-job-id job)
             (lambda (_value)
               (setq waiter-called t
                     timer-retired (not (memq timer timer-list)))
               (let ((deadline (+ (float-time) 0.6)))
                 (while (< (float-time) deadline)
                   (accept-process-output nil 0.02)))))
            (process-send-string (benedict-process-job-process job) "go\n")
            (should (benedict-process-yield-edge-test--wait
                     (lambda () (and waiter-called result)) 2))
            (should-not (benedict-tool-result-value-error-p result))
            (should (= calls 1))
            (should timer-retired)
            (should-not (benedict-process-job-yield-timers job))
            (should (eq (plist-get (benedict-tool-result-value-meta result) :status)
                        'exited)))
        (benedict-process-detach session)))))

(ert-deftest benedict-process-yield-edge-stale-timer-cannot-deliver-twice ()
  "An already-dispatched yield timer is inert after terminal delivery."
  (benedict-test-with-clean-registries
    (benedict-tool-register benedict-process-yield-edge-test--tool)
    (let* ((benedict-process--jobs (make-hash-table :test #'eq :weakness 'key))
           (benedict-process--counters (make-hash-table :test #'eq :weakness 'key))
           (session (benedict-session-create))
           (invocation (benedict-invocation-create
                        :id "stale-yield" :name 'process-start
                        :arguments (list :argv ["sh" "-c" "IFS= read -r line; printf done"]
                                         :yield_ms 1000)))
           (calls 0) result job timer function args)
      (unwind-protect
          (progn
            (let ((benedict-current-session session))
              (benedict-tool-execute
               invocation (lambda (value) (cl-incf calls) (setq result value))))
            (benedict-process--map-session session (lambda (candidate) (setq job candidate)))
            (should job)
            (should (= (length (benedict-process-job-yield-timers job)) 1))
            (setq timer (caar (benedict-process-job-yield-timers job)))
            (should (timerp timer))
            (setq function (timer--function timer) args (timer--args timer))
            (should (functionp function))
            (process-send-string (benedict-process-job-process job) "go\n")
            (should (benedict-process-yield-edge-test--wait (lambda () result) 0.8))
            (should-not (benedict-tool-result-value-error-p result))
            (should (eq (plist-get (benedict-tool-result-value-meta result) :status)
                        'exited))
            (should (= calls 1))
            (should-not (memq timer timer-list))
            (apply function args)
            (should (= calls 1)))
        (benedict-process-detach session)))))

(ert-deftest benedict-process-yield-edge-cancel-reentrant-abort-invalidates-waiter ()
  "An abort during cancellation cannot revive the removed start waiter."
  (benedict-test-with-clean-registries
    (benedict-tool-register benedict-process-yield-edge-test--tool)
    (let* ((benedict-process--jobs (make-hash-table :test #'eq :weakness 'key))
           (benedict-process--counters (make-hash-table :test #'eq :weakness 'key))
           (session (benedict-session-create))
           (invocation (benedict-invocation-create
                        :id "abort-during-cancel" :name 'process-start
                        :arguments (list :argv ["sh" "-c" "exec sleep 30"]
                                         :yield_ms 1000)))
           (calls 0) result job group generation injected)
      (unwind-protect
          (progn
            (let ((benedict-current-session session))
              (benedict-tool-execute
               invocation (lambda (value) (cl-incf calls) (setq result value))))
            (benedict-process--map-session session (lambda (candidate) (setq job candidate)))
            (should job)
            (should-not result)
            (should (= (length (benedict-process-job-yield-timers job)) 1))
            (setq group (benedict-process-job-process-group job)
                  generation (benedict-process-job-generation job))
            ;; A synthetic group makes this scheduling race portable; all
            ;; signals are intercepted and no synthetic target is signaled.
            (unless group (setf (benedict-process-job-process-group job) 99999999))
            (cl-letf (((symbol-function 'signal-process)
                       (lambda (_target signal &optional _remote)
                         (when (and (eq signal 'SIGTERM) (not injected))
                           (setq injected t)
                           (benedict-hook-run session 'benedict-state-change-functions
                                              'tool-wait 'stopping)))))
              (benedict-process-cancel session (benedict-process-job-id job))
              (should injected)
              (should (> (benedict-process-job-generation job) generation))
              (let ((deadline (+ (float-time) 0.3)))
                (while (< (float-time) deadline)
                  (accept-process-output nil 0.02)))
              (should (= calls 0))
              (should-not result)))
        (when job (setf (benedict-process-job-process-group job) group))
        (benedict-process-detach session)))))

(ert-deftest benedict-process-yield-edge-invalidation-during-timer-registration ()
  "Invalidation while arming a deadline cannot install stale runtime state."
  (benedict-test-with-clean-registries
    (benedict-tool-register benedict-process-yield-edge-test--tool)
    (let* ((benedict-process--jobs (make-hash-table :test #'eq :weakness 'key))
           (benedict-process--counters (make-hash-table :test #'eq :weakness 'key))
           (session (benedict-session-create))
           (invocation (benedict-invocation-create
                        :id "abort-arm" :name 'process-start
                        :arguments (list :argv ["sh" "-c" "exec sleep 30"]
                                         :yield_ms 300)))
           (original (symbol-function 'run-at-time))
           (calls 0) job timer injected)
      (unwind-protect
          (progn
            (let ((benedict-current-session session))
              (cl-letf (((symbol-function 'run-at-time)
                         (lambda (&rest args)
                           (if injected
                               (apply original args)
                             (setq injected t)
                             (benedict-process--map-session
                              session (lambda (candidate) (setq job candidate)))
                             (benedict-hook-run session 'benedict-state-change-functions
                                                'tool-wait 'stopping)
                             (setq timer (apply original args))))))
                (benedict-tool-execute invocation (lambda (_) (cl-incf calls)))))
            (should injected)
            (should job)
            (should (timerp timer))
            (should-not (memq timer timer-list))
            (should-not (benedict-process-job-yield-timers job))
            (should-not (benedict-process-job-waiters job))
            (benedict-process-yield-edge-test--wait (lambda () nil) 0.4)
            (should (= calls 0)))
        (when (timerp timer) (cancel-timer timer))
        (benedict-process-detach session)))))

(ert-deftest benedict-process-yield-edge-invalidation-during-inspection ()
  "Invalidation during inspection prevents delivery of its stale result."
  (benedict-test-with-clean-registries
    (benedict-tool-register benedict-process-yield-edge-test--tool)
    (let* ((benedict-process--jobs (make-hash-table :test #'eq :weakness 'key))
           (benedict-process--counters (make-hash-table :test #'eq :weakness 'key))
           (session (benedict-session-create))
           (invocation (benedict-invocation-create
                        :id "abort-inspect" :name 'process-start
                        :arguments (list :argv ["sh" "-c" "exec sleep 30"]
                                         :yield_ms 0)))
           (original (symbol-function 'benedict-process-inspect))
           (inspections 0) (calls 0) injected)
      (unwind-protect
          (progn
            (let ((benedict-current-session session))
              (cl-letf (((symbol-function 'benedict-process-inspect)
                         (lambda (&rest args)
                           (let ((value (apply original args)))
                             (cl-incf inspections)
                             (when (and (= inspections 2) (not injected))
                               (setq injected t)
                               (benedict-hook-run session 'benedict-state-change-functions
                                                  'tool-wait 'stopping))
                             value))))
                (benedict-tool-execute invocation (lambda (_) (cl-incf calls)))))
            (should injected)
            (benedict-process-yield-edge-test--wait (lambda () nil) 0.1)
            (should (= calls 0)))
        (benedict-process-detach session)))))

(ert-deftest benedict-process-yield-edge-completion-during-timer-registration ()
  "Completion during deadline setup delivers promptly and leaves no stale timer."
  (benedict-test-with-clean-registries
    (benedict-tool-register benedict-process-yield-edge-test--tool)
    (let* ((benedict-process--jobs (make-hash-table :test #'eq :weakness 'key))
           (benedict-process--counters (make-hash-table :test #'eq :weakness 'key))
           (session (benedict-session-create))
           (invocation (benedict-invocation-create
                        :id "complete-arm" :name 'process-start
                        :arguments (list :argv ["sh" "-c" "IFS= read -r line; printf done"]
                                         :yield_ms 1200)))
           (original (symbol-function 'run-at-time))
           (calls 0) result job timer injected finished-before-return)
      (unwind-protect
          (progn
            (let ((benedict-current-session session))
              (cl-letf (((symbol-function 'run-at-time)
                         (lambda (&rest args)
                           (if injected
                               (apply original args)
                             (setq injected t)
                             (benedict-process--map-session
                              session (lambda (candidate) (setq job candidate)))
                             (process-send-string (benedict-process-job-process job) "go\n")
                             (setq finished-before-return
                                   (benedict-process-yield-edge-test--wait
                                    (lambda () (benedict-process-job-completed job)) 1))
                             (setq timer (apply original args))))))
                (benedict-tool-execute
                 invocation (lambda (value) (cl-incf calls) (setq result value)))))
            (should injected)
            (should finished-before-return)
            (should (timerp timer))
            (should (benedict-process-yield-edge-test--wait (lambda () result) 0.4))
            (should-not (benedict-tool-result-value-error-p result))
            (should (eq (plist-get (benedict-tool-result-value-meta result) :status)
                        'exited))
            (should (equal (plist-get (benedict-tool-result-value-meta result) :stdout)
                           "done"))
            (should (= calls 1))
            (should-not (memq timer timer-list))
            (should-not (benedict-process-job-yield-timers job))
            (should-not (benedict-process-job-waiters job)))
        (when (timerp timer) (cancel-timer timer))
        (benedict-process-detach session)))))

(ert-deftest benedict-process-yield-edge-synchronous-timer-during-registration ()
  "A timer firing before registration returns delivers once without stale state."
  (benedict-test-with-clean-registries
    (benedict-tool-register benedict-process-yield-edge-test--tool)
    (let* ((benedict-process--jobs (make-hash-table :test #'eq :weakness 'key))
           (benedict-process--counters (make-hash-table :test #'eq :weakness 'key))
           (session (benedict-session-create))
           (invocation (benedict-invocation-create
                        :id "sync-arm" :name 'process-start
                        :arguments (list :argv ["sh" "-c" "exec sleep 30"]
                                         :yield_ms 1200)))
           (original (symbol-function 'run-at-time))
           (calls 0) result job timer injected)
      (unwind-protect
          (progn
            (let ((benedict-current-session session))
              (cl-letf (((symbol-function 'run-at-time)
                         (lambda (&rest args)
                           (if injected
                               (apply original args)
                             (setq injected t)
                             (benedict-process--map-session
                              session (lambda (candidate) (setq job candidate)))
                             (setq timer (apply original args))
                             (apply (timer--function timer) (timer--args timer))
                             timer))))
                (benedict-tool-execute
                 invocation (lambda (value) (cl-incf calls) (setq result value)))))
            (should injected)
            (should job)
            (should (timerp timer))
            (should (benedict-process-yield-edge-test--wait (lambda () result) 0.4))
            (should-not (benedict-tool-result-value-error-p result))
            (should (eq (plist-get (benedict-tool-result-value-meta result) :status)
                        'running))
            (should (= calls 1))
            (should-not (memq timer timer-list))
            (should-not (benedict-process-job-yield-timers job))
            (should-not (benedict-process-job-waiters job)))
        (when (timerp timer) (cancel-timer timer))
        (benedict-process-detach session)))))

(ert-deftest benedict-process-yield-edge-cancel-during-timer-registration ()
  "Cancellation during deadline setup completes start despite pending stderr."
  (benedict-test-with-clean-registries
    (benedict-tool-register benedict-process-yield-edge-test--tool)
    (let* ((benedict-process--jobs (make-hash-table :test #'eq :weakness 'key))
           (benedict-process--counters (make-hash-table :test #'eq :weakness 'key))
           (session (benedict-session-create))
           (invocation (benedict-invocation-create
                        :id "cancel-arm" :name 'process-start
                        :arguments (list :argv ["sh" "-c" "exec sleep 30"]
                                         :yield_ms 1200)))
           (original (symbol-function 'run-at-time))
           (calls 0) result job timer injected generation)
      (unwind-protect
          (cl-letf (((symbol-function 'benedict-process--stderr-sentinel) #'ignore))
            (let ((benedict-current-session session))
              (cl-letf (((symbol-function 'run-at-time)
                         (lambda (&rest args)
                           (if injected
                               (apply original args)
                             (setq injected t)
                             (benedict-process--map-session
                              session (lambda (candidate) (setq job candidate)))
                             (setq generation (benedict-process-job-generation job))
                             (benedict-process-cancel session (benedict-process-job-id job))
                             (setq timer (apply original args))))))
                (benedict-tool-execute
                 invocation (lambda (value) (cl-incf calls) (setq result value)))))
            (should injected)
            (should job)
            (should (timerp timer))
            (should (= generation (benedict-process-job-generation job)))
            (should (benedict-process-job-cancel-requested job))
            (should (benedict-process-yield-edge-test--wait
                     (lambda () (benedict-process-job-main-completed job)) 0.8))
            (should-not (benedict-process-job-stderr-completed job))
            (should (benedict-process-yield-edge-test--wait (lambda () result) 0.3))
            (should-not (benedict-tool-result-value-error-p result))
            (should (memq (plist-get (benedict-tool-result-value-meta result) :status)
                          '(running cancelled)))
            (should (= calls 1))
            (should-not (memq timer timer-list))
            (should-not (benedict-process-job-yield-timers job))
            (should-not (benedict-process-job-waiters job))
            (benedict-process-yield-edge-test--wait (lambda () nil) 1.3)
            (should (= calls 1)))
        (when (timerp timer) (cancel-timer timer))
        (benedict-process-detach session)))))

(provide 'benedict-process-yield-edge-test)
;;; benedict-process-yield-edge-test.el ends here
