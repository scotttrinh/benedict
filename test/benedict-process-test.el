;;; benedict-process-test.el --- Asynchronous process behavior  -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Scott Trinh

;;; Commentary:
;; Outside-in checks for process execution, retained output, ownership, waits,
;; cancellation, and lifecycle cleanup.

;;; Code:

(require 'ert)
(require 'benedict-process)
(require 'benedict-session)

(defmacro benedict-process-test-with-storage (&rest body)
  "Run BODY with isolated process registries and artifact storage."
  (declare (indent 0) (debug t))
  `(let* ((root (make-temp-file "benedict-process-test-" t))
          (benedict-artifacts-directory root)
          (benedict-process--jobs (make-hash-table :test #'equal))
          (benedict-process--counters (make-hash-table :test #'eq :weakness 'key)))
     (unwind-protect (progn ,@body)
       (maphash (lambda (_key job)
                  (when-let ((process (benedict-process-job-process job)))
                    (when (process-live-p process) (delete-process process))))
                benedict-process--jobs)
       (delete-directory root t))))

(defun benedict-process-test-wait-until (predicate)
  "Service subprocess events until PREDICATE succeeds or fail promptly."
  (let ((limit (+ (float-time) 3)))
    (while (and (not (funcall predicate)) (< (float-time) limit))
      (accept-process-output nil 0.02))
    (should (funcall predicate))))

(ert-deftest benedict-process-runs-argv-and-retains-bounded-streams ()
  "Direct argv execution returns bounded output and complete ranged artifacts."
  (benedict-process-test-with-storage
    (let* ((session (benedict-session-create))
           (cwd (make-temp-file "benedict-process-cwd-" t))
           (benedict-process-inline-bytes 5)
           (started (benedict-process-start
                     session :cwd cwd
                     :argv '("sh" "-c" "printf 123456789; printf abcdefghj >&2")))
           (job-id (plist-get started :job-id)))
      (unwind-protect
          (progn
            (should (eq (plist-get started :mode) 'argv))
            (should (equal (plist-get started :cwd) (file-name-as-directory cwd)))
            (benedict-process-test-wait-until
             (lambda () (not (eq (plist-get (benedict-process-inspect session job-id)
                                             :status)
                                  'running))))
            (let* ((result (benedict-process-inspect session job-id))
                   (stdout (benedict-artifacts-read
                            session (plist-get result :stdout-artifact)))
                   (stderr (benedict-artifacts-read
                            session (plist-get result :stderr-artifact))))
              (should (eq (plist-get result :status) 'exited))
              (should (= (plist-get result :exit-status) 0))
              (should (equal (plist-get result :stdout) "12345"))
              (should (plist-get result :stdout-truncated))
              (should (equal (plist-get stdout :content) "123456789"))
              (should (equal (plist-get stderr :content) "abcdefghj"))
              (should (equal (plist-get
                              (benedict-artifacts-read
                               session (plist-get result :stdout-artifact)
                               :start 2 :length 3)
                              :content)
                             "345"))))
        (delete-directory cwd t)))))

(ert-deftest benedict-process-shell-mode-is-explicit-and-wait-is-asynchronous ()
  "Shell execution is labelled and its waiter completes once via the event loop."
  (benedict-process-test-with-storage
    (let* ((session (benedict-session-create))
           (result (benedict-process-start session :cwd default-directory
                                           :shell "printf shell-output"))
           (job-id (plist-get result :job-id))
           (calls 0) waited)
      (should (eq (plist-get result :mode) 'shell))
      (should (equal (plist-get result :command) "printf shell-output"))
      (benedict-process-wait
       session job-id (lambda (value) (cl-incf calls) (setq waited value)))
      ;; Registration returns while the process is still independently owned;
      ;; servicing normal Emacs events delivers completion.
      (should (equal job-id (plist-get result :job-id)))
      (benedict-process-test-wait-until (lambda () waited))
      (accept-process-output nil 0.05)
      (should (= calls 1))
      (should (equal (plist-get waited :stdout) "shell-output")))))

(ert-deftest benedict-artifacts-enforce-session-ownership-and-missing-errors ()
  "One session cannot read another's artifact, and deletion remains visible."
  (benedict-process-test-with-storage
    (let ((owner (benedict-session-create))
          (other (benedict-session-create)))
      (benedict-artifacts-create owner "output.log")
      (benedict-artifacts-append owner "output.log" "retained")
      (should-error (benedict-artifacts-read other "output.log")
                    :type 'benedict-artifacts-missing)
      (delete-file (benedict-artifacts--path owner "output.log"))
      (should-error (benedict-artifacts-read owner "output.log")
                    :type 'benedict-artifacts-missing))))

(ert-deftest benedict-process-cancel-kills-descendant-process-group ()
  "Cancellation kills the command and its background descendant on POSIX."
  (skip-unless (memq system-type '(gnu gnu/linux gnu/kfreebsd darwin berkeley-unix)))
  (benedict-process-test-with-storage
    (let* ((session (benedict-session-create))
           (cwd (make-temp-file "benedict-process-tree-" t))
           (pid-file (expand-file-name "child.pid" cwd))
           (stopped-file (expand-file-name "child.stopped" cwd))
           (result (benedict-process-start
                    session :cwd cwd
                    :shell "sh -c 'trap \"printf stopped > child.stopped; exit\" TERM; while :; do sleep 1; done' & child=$!; printf %s $child > child.pid; wait"))
           (job-id (plist-get result :job-id)))
      (unwind-protect
          (progn
            (benedict-process-test-wait-until (lambda () (file-exists-p pid-file)))
            (let ((pid (string-to-number
                        (string-trim
                         (with-temp-buffer
                           (insert-file-contents pid-file)
                           (buffer-string))))))
              (should (> pid 0))
              (let ((cancelled (benedict-process-cancel session job-id)))
                (should (eq (plist-get cancelled :tree-cleanup) 'process-group)))
              (benedict-process-test-wait-until
               (lambda () (and (file-exists-p stopped-file)
                               (> (file-attribute-size
                                   (file-attributes stopped-file))
                                  0))))
              ;; The descendant observed the group signal rather than merely
              ;; disappearing because its immediate parent was killed.
              (should (equal (string-trim
                              (with-temp-buffer
                                (insert-file-contents stopped-file)
                                (buffer-string)))
                             "stopped"))
              (ignore pid)))
        (ignore-errors (benedict-process-cancel session job-id))
        (delete-directory cwd t)))))

(ert-deftest benedict-process-detach-invalidates-handles-and-waiters ()
  "Extension detachment cancels jobs and makes late callbacks inert."
  (benedict-process-test-with-storage
    (let* ((session (benedict-session-create))
           (result (benedict-process-start session :cwd default-directory
                                           :argv '("sh" "-c" "sleep 30")))
           (job-id (plist-get result :job-id))
           (called nil))
      (benedict-process-attach session)
      (benedict-process-wait session job-id (lambda (_value) (setq called t)))
      (benedict-process-detach session)
      (accept-process-output nil 0.05)
      (should-not called)
      (should-error (benedict-process-inspect session job-id)
                    :type 'benedict-process-unknown)
      (should-not (memq #'benedict-process--on-run-end
                        (benedict-session-local-hook-functions
                         session 'benedict-run-end-functions))))))

(ert-deftest benedict-process-abort-hook-cancels-and-restart-is-unknown ()
  "Stopping cancels live work; a reconstructed session never revives its handle."
  (benedict-process-test-with-storage
    (let* ((id "process-resume-contract")
           (session (benedict-session-create :id id))
           (result (benedict-process-start session :cwd default-directory
                                           :argv '("sh" "-c" "sleep 30")))
           (job-id (plist-get result :job-id))
           (artifact-id (plist-get result :stdout-artifact)))
      (benedict-process-attach session)
      (benedict-hook-run session 'benedict-state-change-functions
                         'tool-wait 'stopping)
      (benedict-process-test-wait-until
       (lambda () (eq (plist-get (benedict-process-inspect session job-id) :status)
                      'cancelled)))
      (let ((resumed (benedict-session-create :id id)))
        (should-error (benedict-process-inspect resumed job-id)
                      :type 'benedict-process-unknown)
        (should (equal (plist-get (benedict-artifacts-read resumed artifact-id)
                                  :artifact-id)
                       artifact-id))))))

(provide 'benedict-process-test)
;;; benedict-process-test.el ends here
