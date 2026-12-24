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
          (benedict-process--jobs (make-hash-table :test #'eq :weakness 'key))
          (benedict-process--counters (make-hash-table :test #'eq :weakness 'key)))
     (unwind-protect (progn ,@body)
       (maphash (lambda (_session jobs)
                  (maphash
                   (lambda (_id job)
                     (ignore-errors
                       (benedict-process-cancel
                        (benedict-process-job-session job)
                        (benedict-process-job-id job))))
                   jobs))
                benedict-process--jobs)
       ;; Allow group cancellation and its bounded escalation to run before
       ;; deleting fixture directories.
       (let ((limit (+ (float-time) 0.35)))
         (while (< (float-time) limit) (accept-process-output nil 0.02)))
       (delete-directory root t))))

(defun benedict-process-test-wait-until (predicate)
  "Service subprocess events until PREDICATE succeeds or fail promptly."
  (let ((limit (+ (float-time) 3)))
    (while (and (not (funcall predicate)) (< (float-time) limit))
      (accept-process-output nil 0.02))
    (should (funcall predicate))))

(defun benedict-process-test-dead-p (pid)
  "Report whether PID is no longer running, counting a zombie as dead."
  (let ((attributes (process-attributes pid)))
    (or (null attributes) (equal (alist-get 'state attributes) "Z"))))

(defun benedict-process-test-read-pid (file)
  "Read a decimal child PID greater than one from FILE, or signal `error'."
  (let* ((text (with-temp-buffer
                 (insert-file-contents file)
                 (buffer-string)))
         (pid (and (string-match-p "\\`[0-9]+\\'" text)
                   (string-to-number text))))
    (unless (and pid (> pid 1))
      (error "Invalid child PID in %s: %S" file text))
    pid))

(defun benedict-process-test-reject-pid (contents)
  "Assert CONTENTS cannot be assigned as a child PID or cause a signal."
  (let ((file (make-temp-file "benedict-process-pid-"))
        pid signals rejected)
    (unwind-protect
        (cl-letf (((symbol-function 'signal-process)
                   (lambda (&rest args) (push args signals))))
          (with-temp-file file (insert contents))
          (condition-case nil
              (setq pid (benedict-process-test-read-pid file))
            (error (setq rejected t)))
          (should-not pid)
          (should rejected)
          (should-not signals))
      (delete-file file))))

(ert-deftest benedict-process-test-pid-rejects-empty ()
  "An empty child PID file never assigns a signal target."
  (benedict-process-test-reject-pid ""))

(ert-deftest benedict-process-test-pid-rejects-zero ()
  "A zero child PID never assigns a signal target."
  (benedict-process-test-reject-pid "0"))

(ert-deftest benedict-process-test-pid-rejects-invalid-decimal ()
  "Only decimal PIDs greater than one can be assigned."
  (dolist (text '("1" "00" "-2" "+2" "2x" " 2" "2\n"))
    (benedict-process-test-reject-pid text))
  (let ((file (make-temp-file "benedict-process-pid-")))
    (unwind-protect
        (dolist (pid '(2 12345))
          (with-temp-file file (insert (number-to-string pid)))
          (should (= (benedict-process-test-read-pid file) pid)))
      (delete-file file))))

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

(ert-deftest benedict-process-job-lookup-survives-session-mutation ()
  "Session transcript, hook, and property changes cannot orphan an owned job."
  (benedict-process-test-with-storage
    (let* ((session (benedict-session-create))
           (result (benedict-process-start session :cwd default-directory
                                           :argv '("sh" "-c" "sleep 30")))
           (job-id (plist-get result :job-id))
           waited)
      (benedict-session-note session "Mutate the transcript")
      (benedict-session-put session :mutable-property '(changed state))
      (benedict-session-add-hook session 'benedict-entry-end-functions #'ignore 17)
      (setf (benedict-session-follow-up-queue session) '("later"))
      (should (equal (plist-get (benedict-process-inspect session job-id) :job-id)
                     job-id))
      (benedict-process-wait session job-id (lambda (value) (setq waited value)))
      (benedict-process-cancel session job-id)
      (benedict-process-test-wait-until (lambda () waited))
      (should (eq (plist-get waited :status) 'cancelled)))))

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

(ert-deftest benedict-artifacts-reject-cross-owner-symlink-leaves ()
  "A symlink cannot let one session read, append, or delete another's output."
  (benedict-process-test-with-storage
    (let* ((owner (benedict-session-create :id "artifact-owner-a"))
           (other (benedict-session-create :id "artifact-owner-b"))
           (artifact "private.log")
           (owner-path (progn
                         (benedict-artifacts-create owner artifact)
                         (benedict-artifacts-append owner artifact "private")
                         (benedict-artifacts--path owner artifact)))
           (other-path (benedict-artifacts--path other artifact)))
      (make-directory (file-name-directory other-path) t)
      (make-symbolic-link owner-path other-path)
      (should-error (benedict-artifacts-read other artifact)
                    :type 'benedict-artifacts-ownership)
      (should-error (benedict-artifacts-append other artifact "-changed")
                    :type 'benedict-artifacts-ownership)
      (should-error (benedict-artifacts-delete other artifact)
                    :type 'benedict-artifacts-ownership)
      (should (equal (plist-get (benedict-artifacts-read owner artifact) :content)
                     "private")))))

(ert-deftest benedict-artifacts-create-rejects-dangling-symlink ()
  "Creating through a dangling artifact symlink cannot write outside its owner."
  (benedict-process-test-with-storage
    (let* ((session (benedict-session-create :id "dangling-artifact-owner"))
           (artifact "output.log")
           (leaf (benedict-artifacts--path session artifact))
           (outside (expand-file-name "outside-owner.log"
                                      benedict-artifacts-directory)))
      (make-directory (file-name-directory leaf) t)
      (make-symbolic-link outside leaf)
      (should-error (benedict-artifacts-create session artifact)
                    :type 'benedict-artifacts-ownership)
      (should-not (file-exists-p outside))
      (should (file-symlink-p leaf)))))

(ert-deftest benedict-artifacts-rejects-symlinked-owner-directory ()
  "An owner directory cannot alias another session's canonical directory."
  (benedict-process-test-with-storage
    (let* ((owner (benedict-session-create :id "real-artifact-owner"))
           (other (benedict-session-create :id "linked-artifact-owner"))
           (artifact "output.log")
           (_ (benedict-artifacts-create owner artifact))
           (owner-directory (file-name-directory
                             (benedict-artifacts--path owner artifact)))
           (other-directory (file-name-directory
                             (benedict-artifacts--path other artifact))))
      (make-symbolic-link (directory-file-name owner-directory)
                          (directory-file-name other-directory))
      (should-error (benedict-artifacts-read other artifact)
                    :type 'benedict-artifacts-ownership)
      (should-error (benedict-artifacts-create other "new.log")
                    :type 'benedict-artifacts-ownership))))

(ert-deftest benedict-artifacts-rejects-cross-owner-hard-links ()
  "A multiply-linked leaf cannot alias or mutate another owner's artifact."
  (benedict-process-test-with-storage
    (let* ((owner (benedict-session-create :id "hardlink-owner-a"))
           (other (benedict-session-create :id "hardlink-owner-b"))
           (artifact "private.log")
           (_ (benedict-artifacts-create owner artifact))
           (_ (benedict-artifacts-append owner artifact "unchanged"))
           (owner-path (benedict-artifacts--path owner artifact))
           (other-path (benedict-artifacts--path other artifact)))
      (make-directory (file-name-directory other-path) t)
      (add-name-to-file owner-path other-path)
      (should-error (benedict-artifacts-read other artifact)
                    :type 'benedict-artifacts-ownership)
      (should-error (benedict-artifacts-append other artifact "-changed")
                    :type 'benedict-artifacts-ownership)
      (should-error (benedict-artifacts-delete other artifact)
                    :type 'benedict-artifacts-ownership)
      (should (equal (with-temp-buffer
                       (insert-file-contents owner-path)
                       (buffer-string))
                     "unchanged"))
      (delete-file other-path)
      (should (equal (plist-get (benedict-artifacts-read owner artifact) :content)
                     "unchanged")))))

(ert-deftest benedict-artifacts-rejects-dangling-owner-symlink ()
  "A dangling owner link is an ownership error for reads and creates."
  (benedict-process-test-with-storage
    (let* ((session (benedict-session-create :id "dangling-owner"))
           (owner-directory (file-name-directory
                             (benedict-artifacts--path session "output.log")))
           (outside (expand-file-name "missing-owner-target"
                                      benedict-artifacts-directory)))
      (make-directory benedict-artifacts-directory t)
      (make-symbolic-link outside (directory-file-name owner-directory))
      (should-error (benedict-artifacts-read session "output.log")
                    :type 'benedict-artifacts-ownership)
      (should-error (benedict-artifacts-create session "output.log")
                    :type 'benedict-artifacts-ownership)
      (should-not (file-exists-p outside)))))

(ert-deftest benedict-process-cancel-kills-descendant-process-group ()
  "Escalation kills a TERM-resistant descendant or reports unverifiable cleanup."
  (benedict-process-test-with-storage
    (let ((session (benedict-session-create)))
      ;; Repetition catches the completion-before-escalation race without
      ;; relying on a timing-sensitive trap marker.
      (dotimes (_ 3)
        (let* ((cwd (make-temp-file "benedict-process-tree-" t))
               (pid-file (expand-file-name "child.pid" cwd))
               (result (benedict-process-start
                        session :cwd cwd
                        :shell "sh -c 'trap \"\" TERM; exec >/dev/null 2>&1; while :; do sleep 1; done' & child=$!; printf %s \"$child\" > child.pid.tmp && mv child.pid.tmp child.pid && wait"))
               (job-id (plist-get result :job-id))
               pid)
          (unwind-protect
              (progn
                (benedict-process-test-wait-until
                 (lambda () (file-exists-p pid-file)))
                (setq pid (benedict-process-test-read-pid pid-file))
                (let ((cancelled (benedict-process-cancel session job-id)))
                  (pcase (plist-get cancelled :tree-cleanup)
                    ('process-group
                     ;; Main termination and stderr EOF happen before this
                     ;; TERM-resistant descendant receives escalated KILL.
                     (benedict-process-test-wait-until
                      (lambda ()
                        (plist-get (benedict-process-inspect session job-id)
                                   :handles-closed)))
                     (benedict-process-test-wait-until
                      (lambda () (benedict-process-test-dead-p pid))))
                    ('unverifiable
                     (should (eq (plist-get result :tree-cleanup-capability)
                                 'unverifiable)))))
                (ignore-errors (signal-process pid 'SIGKILL)))
            (ignore-errors (benedict-process-cancel session job-id))
            (when pid (ignore-errors (signal-process pid 'SIGKILL)))
            (delete-directory cwd t)))))))

(ert-deftest benedict-process-terminal-waits-for-complete-stderr ()
  "Terminal publication includes all high-volume stderr and remains stable."
  (benedict-process-test-with-storage
    (let* ((session (benedict-session-create))
           (expected (make-string 20000 ?x))
           (result (benedict-process-start
                    session :cwd default-directory
                    :shell "i=0; while [ $i -lt 20000 ]; do printf x >&2; i=$((i+1)); done"))
           (job-id (plist-get result :job-id)))
      (benedict-process-test-wait-until
       (lambda () (not (eq (plist-get (benedict-process-inspect session job-id)
                                      :status)
                           'running))))
      (let* ((terminal (benedict-process-inspect session job-id))
             (artifact (plist-get terminal :stderr-artifact))
             (full (plist-get (benedict-artifacts-read session artifact) :content)))
        (should (plist-get terminal :handles-closed))
        (should (plist-get terminal :stderr-truncated))
        (should (equal full expected))
        (accept-process-output nil 0.1)
        (should (equal (plist-get (benedict-artifacts-read session artifact) :content)
                       full))))))

(ert-deftest benedict-process-detach-forces-validated-group-cleanup ()
  "Detach synchronously escalates a verified group before forgetting its job."
  (benedict-process-test-with-storage
    (let* ((session (benedict-session-create))
           (cwd (make-temp-file "benedict-process-detach-tree-" t))
           (pid-file (expand-file-name "child.pid" cwd))
           (result (benedict-process-start
                    session :cwd cwd
                    :shell "sh -c 'trap \"\" TERM; exec >/dev/null 2>&1; while :; do sleep 1; done' & child=$!; printf %s \"$child\" > child.pid.tmp && mv child.pid.tmp child.pid && wait"))
           (job-id (plist-get result :job-id))
           pid)
      (unwind-protect
          (progn
            (benedict-process-test-wait-until (lambda () (file-exists-p pid-file)))
            (setq pid (benedict-process-test-read-pid pid-file))
            (benedict-process-detach session)
            (should-error (benedict-process-inspect session job-id)
                          :type 'benedict-process-unknown)
            (when (eq (plist-get result :tree-cleanup-capability) 'process-group)
              (benedict-process-test-wait-until
               (lambda () (benedict-process-test-dead-p pid)))))
        (when pid (ignore-errors (signal-process pid 'SIGKILL)))
        (delete-directory cwd t)))))

(ert-deftest benedict-process-deferred-completed-wait-is-invalidated ()
  "Detach between completed wait registration and timer delivery suppresses it."
  (benedict-process-test-with-storage
    (let* ((session (benedict-session-create))
           (result (benedict-process-start session :cwd default-directory
                                           :argv '("sh" "-c" "exit 0")))
           (job-id (plist-get result :job-id))
           called)
      (benedict-process-test-wait-until
       (lambda () (eq (plist-get (benedict-process-inspect session job-id) :status)
                      'exited)))
      (benedict-process-wait session job-id (lambda (_value) (setq called t)))
      (benedict-process-detach session)
      (accept-process-output nil 0.05)
      (should-not called))))

(ert-deftest benedict-process-abort-invalidates-pending-and-old-run-waits ()
  "Abort suppresses pending and deferred old callbacks while cancellation finishes."
  (benedict-process-test-with-storage
    (let* ((session (benedict-session-create))
           (result (benedict-process-start session :cwd default-directory
                                           :argv '("sh" "-c" "sleep 0.2")))
           (job-id (plist-get result :job-id))
           calls)
      (benedict-process-wait session job-id (lambda (_value) (push 'pending calls)))
      (benedict-hook-run session 'benedict-state-change-functions
                         'tool-wait 'stopping)
      ;; A later run changes state again; no callback captured by the aborted
      ;; run may become relevant to it.
      (benedict-hook-run session 'benedict-state-change-functions
                         'idle 'provider-wait)
      (benedict-process-test-wait-until
       (lambda () (eq (plist-get (benedict-process-inspect session job-id) :status)
                      'cancelled)))
      (accept-process-output nil 0.1)
      (should-not calls))))

(ert-deftest benedict-process-explicit-cancel-delivers-waiter ()
  "An ordinary explicit cancellation still completes its registered waiter."
  (benedict-process-test-with-storage
    (let* ((session (benedict-session-create))
           (result (benedict-process-start session :cwd default-directory
                                           :argv '("sh" "-c" "sleep 30")))
           (job-id (plist-get result :job-id))
           waited)
      (benedict-process-wait session job-id (lambda (value) (setq waited value)))
      (benedict-process-cancel session job-id)
      (benedict-process-test-wait-until (lambda () waited))
      (should (eq (plist-get waited :status) 'cancelled))
      (should (plist-get waited :handles-closed)))))

(ert-deftest benedict-process-wait-tool-reports-missing-artifact ()
  "The asynchronous wait tool completes with a structured inspection error."
  (benedict-process-test-with-storage
    (let* ((session (benedict-session-create))
           (started (benedict-process-start session :cwd default-directory
                                            :argv '("sh" "-c" "sleep 0.05")))
           (job-id (plist-get started :job-id))
           (invocation
            (benedict-invocation-create
             :id "wait-missing" :name 'process-wait
             :arguments (list :job_id job-id)))
           result)
      (let ((benedict-current-session session))
        (benedict-tool-execute invocation (lambda (value) (setq result value))))
      (benedict-artifacts-delete session (plist-get started :stdout-artifact))
      (benedict-process-test-wait-until (lambda () result))
      (should (benedict-tool-result-value-error-p result))
      (should (eq (plist-get (benedict-tool-result-value-meta result) :condition)
                  'benedict-artifacts-missing)))))

(ert-deftest benedict-process-waiters-are-failure-isolated ()
  "A throwing waiter cannot suppress a later waiter for the same terminal job."
  (benedict-process-test-with-storage
    (let* ((session (benedict-session-create))
           (started (benedict-process-start session :cwd default-directory
                                            :argv '("sh" "-c" "sleep 0.05")))
           (job-id (plist-get started :job-id))
           received
           (inhibit-message t))
      ;; Waiters are consumed in list order.  Register the receiver first so
      ;; the throwing waiter is delivered first and exercises isolation.
      (benedict-process-wait session job-id (lambda (value) (setq received value)))
      (benedict-process-wait session job-id
                             (lambda (_value) (error "Injected waiter failure")))
      (benedict-process-test-wait-until (lambda () received))
      (should (eq (plist-get received :status) 'exited)))))

(ert-deftest benedict-process-start-failure-cleans-handles-and-artifacts ()
  "A missing executable leaves neither registered handles nor artifacts."
  (benedict-process-test-with-storage
    (let* ((session (benedict-session-create :id "failed-process-start"))
           (before (process-list)))
      (should-error
       (benedict-process-start session :cwd default-directory
                               :argv '("benedict-command-that-does-not-exist"))
       :type 'benedict-process-error)
      (accept-process-output nil 0.05)
      (should (= (hash-table-count benedict-process--jobs) 0))
      (should (equal (process-list) before))
      (let ((owner-directory
             (expand-file-name (benedict-session-id session)
                               (benedict-artifacts--root))))
        (should (or (not (file-directory-p owner-directory))
                    (null (directory-files owner-directory nil
                                           directory-files-no-dot-files-regexp))))))))

(ert-deftest benedict-process-second-artifact-failure-rolls-back-setup ()
  "Failure creating stderr removes stdout and first-start lifecycle hooks."
  (benedict-process-test-with-storage
    (let* ((session (benedict-session-create :id "failed-second-artifact"))
           (original (symbol-function 'benedict-artifacts-create))
           (calls 0))
      (cl-letf (((symbol-function 'benedict-artifacts-create)
                 (lambda (owner artifact-id)
                   (cl-incf calls)
                   (if (= calls 2)
                       (signal 'benedict-artifacts-error '("injected stderr failure"))
                     (funcall original owner artifact-id)))))
        (should-error
         (benedict-process-start session :cwd default-directory
                                 :argv '("sh" "-c" "exit 0"))
         :type 'benedict-process-error))
      (should (= calls 2))
      (should (= (hash-table-count benedict-process--jobs) 0))
      (should-not (memq #'benedict-process--on-run-end
                        (benedict-session-local-hook-functions
                         session 'benedict-run-end-functions)))
      (should-not (memq #'benedict-process--on-state-change
                        (benedict-session-local-hook-functions
                         session 'benedict-state-change-functions)))
      (let ((owner-directory
             (expand-file-name (benedict-session-id session)
                               (benedict-artifacts--root))))
        (should (or (not (file-directory-p owner-directory))
                    (null (directory-files owner-directory nil
                                           directory-files-no-dot-files-regexp))))))))

(ert-deftest benedict-process-post-create-artifact-signals-roll-back-files ()
  "An artifact creator that writes then signals leaves no staged setup behind."
  (benedict-process-test-with-storage
    (dolist (fail-at '(1 2))
      (let* ((session (benedict-session-create
                       :id (format "post-create-failure-%d" fail-at)))
             (original (symbol-function 'benedict-artifacts-create))
             (calls 0))
        (cl-letf (((symbol-function 'benedict-artifacts-create)
                   (lambda (owner artifact-id)
                     (cl-incf calls)
                     (prog1 (funcall original owner artifact-id)
                       (when (= calls fail-at)
                         (signal 'benedict-artifacts-error
                                 '("injected post-create failure")))))))
          (should-error
           (benedict-process-start session :cwd default-directory
                                   :argv '("sh" "-c" "exit 0"))
           :type 'benedict-process-error))
        (should (= calls fail-at))
        (should (= (hash-table-count benedict-process--jobs) 0))
        (should-not (benedict-session-local-hook-functions
                     session 'benedict-run-end-functions))
        (should-not (benedict-session-local-hook-functions
                     session 'benedict-state-change-functions))
        (let ((owner-directory
               (expand-file-name (benedict-session-id session)
                                 (benedict-artifacts--root))))
          (should (or (not (file-directory-p owner-directory))
                      (null (directory-files owner-directory nil
                                             directory-files-no-dot-files-regexp)))))))))

(ert-deftest benedict-process-start-collision-preserves-existing-artifact ()
  "Rollback never removes an artifact that existed before the start attempt."
  (benedict-process-test-with-storage
    (let* ((session (benedict-session-create :id "artifact-collision"))
           (artifact "job-fixed-stdout.log"))
      (benedict-artifacts-create session artifact)
      (benedict-artifacts-append session artifact "owned-before-start")
      (cl-letf (((symbol-function 'benedict-process--next-id)
                 (lambda (_session) "job-fixed")))
        (should-error
         (benedict-process-start session :cwd default-directory
                                 :argv '("sh" "-c" "exit 0"))
         :type 'benedict-process-error))
      (should (equal (plist-get (benedict-artifacts-read session artifact) :content)
                     "owned-before-start"))
      (should (= (hash-table-count benedict-process--jobs) 0))
      (should-not (benedict-session-local-hook-functions
                   session 'benedict-run-end-functions)))))

(ert-deftest benedict-process-post-spawn-failure-kills-validated-tree ()
  "Rollback kills a resistant spawned tree before dropping handles and state."
  (benedict-process-test-with-storage
    (let* ((session (benedict-session-create :id "post-spawn-failure"))
           (cwd (make-temp-file "benedict-process-post-spawn-" t))
           (pid-file (expand-file-name "child.pid" cwd))
           (before (process-list))
           descendant verified)
      (unwind-protect
          (let ((benedict-process--after-spawn-function
                 (lambda (job)
                   (setq verified (and (benedict-process-job-process-group job) t))
                   (benedict-process-test-wait-until
                    (lambda () (file-exists-p pid-file)))
                   (setq descendant (benedict-process-test-read-pid pid-file))
                   (signal 'error '("injected post-spawn failure")))))
            (should-error
             (benedict-process-start
              session :cwd cwd
              :shell "sh -c 'trap \"\" TERM HUP; exec >/dev/null 2>&1; while :; do sleep 1; done' & child=$!; printf %s \"$child\" > child.pid.tmp && mv child.pid.tmp child.pid && wait")
             :type 'benedict-process-error)
            (should descendant)
            (when verified
              (benedict-process-test-wait-until
               (lambda () (benedict-process-test-dead-p descendant))))
            (should (= (hash-table-count benedict-process--jobs) 0))
            (should (equal (process-list) before))
            (should-not (benedict-session-local-hook-functions
                         session 'benedict-run-end-functions))
            (let ((owner-directory
                   (expand-file-name (benedict-session-id session)
                                     (benedict-artifacts--root))))
              (should (or (not (file-directory-p owner-directory))
                          (null (directory-files
                                 owner-directory nil
                                 directory-files-no-dot-files-regexp))))))
        (when descendant (ignore-errors (signal-process descendant 'SIGKILL)))
        (delete-directory cwd t)))))

(ert-deftest benedict-process-term-failure-still-runs-kill-fallback ()
  "A TERM delivery error cannot prevent the guarded KILL escalation attempt."
  (benedict-process-test-with-storage
    (let* ((session (benedict-session-create))
           (result (benedict-process-start session :cwd default-directory
                                           :argv '("sh" "-c" "sleep 30")))
           (job-id (plist-get result :job-id))
           (original (symbol-function 'signal-process))
           kill-attempted)
      (if (eq (plist-get result :tree-cleanup-capability) 'process-group)
          (cl-letf (((symbol-function 'signal-process)
                     (lambda (target signal &optional remote)
                       (cond
                        ((eq signal 'SIGTERM)
                         (signal 'error '("injected TERM failure")))
                        ((eq signal 'SIGKILL)
                         (setq kill-attempted t)
                         (funcall original target signal remote))
                        (t (funcall original target signal remote))))))
            (benedict-process-cancel session job-id)
            (benedict-process-test-wait-until (lambda () kill-attempted)))
        (should (eq (plist-get result :tree-cleanup-capability) 'unverifiable))))))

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
