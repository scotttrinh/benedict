;;; benedict-process.el --- Asynchronous project processes  -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Scott Trinh
;; Author: Scott Trinh <scott@scotttrinh.com>
;; Version: 0.1.0
;; Package-Requires: ((emacs "29.1") (benedict "0.1.0") (benedict-artifacts "0.1.0") (benedict-recovery "0.1.0"))
;; Keywords: tools, processes, ai
;; URL: https://github.com/scotttrinh/benedict

;;; Commentary:
;; Start, inspect, wait for, and cancel subprocesses without blocking Emacs.
;; Full stdout and stderr are retained as session-owned artifacts.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'benedict-artifacts)
(require 'benedict-core)
(require 'benedict-tool)
(require 'benedict-recovery)

(define-error 'benedict-process-error "Benedict process error" 'benedict-error)
(define-error 'benedict-process-unknown "Unknown Benedict process job"
  'benedict-process-error)

(defcustom benedict-process-inline-bytes 8192
  "Maximum bytes of each output stream returned inline."
  :type 'integer :group 'benedict)

(cl-defstruct (benedict-process-job (:constructor benedict-process--job-create)
                                    (:copier nil))
  "One extension-owned asynchronous process."
  (id nil :documentation "Stable session-local job id string.")
  (session nil :documentation "Owning `benedict-session'.")
  (process nil :documentation "Immediate subprocess handle, never persisted.")
  (stderr-process nil :documentation "Pipe receiving standard error.")
  (process-group nil :documentation "Validated dedicated POSIX process group id.")
  (cwd nil :documentation "Absolute working directory captured at start.")
  (mode nil :documentation "Execution mode, either `argv' or `shell'.")
  (command nil :documentation "Argv list or explicitly labelled shell string.")
  (stdout-artifact nil :documentation "Owner-checked stdout artifact id.")
  (stderr-artifact nil :documentation "Owner-checked stderr artifact id.")
  (status 'running :documentation "One of `running', `exited', `signaled', or `cancelled'.")
  (exit-status nil :documentation "Integer exit status after completion.")
  (main-completed nil :documentation "Non-nil after the main process terminated.")
  (stderr-completed nil :documentation "Non-nil after the stderr pipe reached EOF.")
  (completed nil :documentation "Non-nil after main termination and stderr EOF.")
  (cancel-requested nil :documentation "Non-nil after cancellation was requested.")
  (generation 0 :documentation "Token invalidating old sentinels and waiters.")
  (waiters nil :documentation "Pending guarded completion callbacks.")
  (wait-timers nil :documentation "Deferred terminal callback timers.")
  (kill-timer nil :documentation "Pending process-group escalation timer.")
  (cleanup-generation 0 :documentation "Token guarding process-group escalation.")
  (started-at nil :documentation "Floating-point start time.")
  (ended-at nil :documentation "Floating-point completion time."))

(defvar benedict-process--jobs (make-hash-table :test #'eq :weakness 'key)
  "Map session identity to an equal-tested table of job ids and records.")
(defvar benedict-process--counters (make-hash-table :test #'eq :weakness 'key)
  "Map session objects to their next job number.")
(defvar benedict-process--after-spawn-function nil
  "Test seam called with a job after spawning and group validation.")

(defun benedict-process--session-jobs (session &optional create)
  "Return SESSION's identity-owned job table, creating it when CREATE."
  (or (gethash session benedict-process--jobs)
      (when create
        (let ((table (make-hash-table :test #'equal)))
          (puthash session table benedict-process--jobs)
          table))))

(defun benedict-process--lookup (session job-id)
  "Return SESSION's JOB-ID record, or nil."
  (when-let ((table (benedict-process--session-jobs session)))
    (gethash job-id table)))

(defun benedict-process--install (session job-id job)
  "Install JOB under SESSION and JOB-ID and return JOB."
  (puthash job-id job (benedict-process--session-jobs session t))
  job)

(defun benedict-process--remove (session job-id)
  "Remove SESSION's JOB-ID and its empty identity table."
  (when-let ((table (benedict-process--session-jobs session)))
    (remhash job-id table)
    (when (= (hash-table-count table) 0)
      (remhash session benedict-process--jobs))))

(defun benedict-process--map-session (session function)
  "Call FUNCTION with each job owned by SESSION."
  (when-let ((table (benedict-process--session-jobs session)))
    (maphash (lambda (_id job) (funcall function job)) table)))

(defun benedict-process--get (session job-id)
  "Return SESSION's JOB-ID or signal `benedict-process-unknown'."
  (or (benedict-process--lookup session job-id)
      (signal 'benedict-process-unknown
              (list job-id "No live handle exists; resumed jobs have unknown state"))))

(defun benedict-process--next-id (session)
  "Return a stable unused job id for SESSION."
  (let ((number (1+ (gethash session benedict-process--counters 0))))
    (puthash session number benedict-process--counters)
    (format "job-%06d-%s" number
            (substring (secure-hash
                        'sha256
                        (format "%s-%s-%s" (benedict-session-id session)
                                number (float-time)))
                       0 12))))

(defun benedict-process--append (job artifact chunk)
  "Append CHUNK to JOB's ARTIFACT, ignoring output after detachment."
  (when (benedict-process--lookup (benedict-process-job-session job)
                                  (benedict-process-job-id job))
    (benedict-artifacts-append (benedict-process-job-session job) artifact chunk)))

(defun benedict-process--current-p (job generation)
  "Return non-nil when JOB is still installed at GENERATION."
  (and (= generation (benedict-process-job-generation job))
       (eq job (benedict-process--lookup (benedict-process-job-session job)
                                         (benedict-process-job-id job)))))

(defun benedict-process--deliver (job generation callback)
  "Safely call CALLBACK for JOB when identity and GENERATION remain current.
CALLBACK receives either a normal inspection plist or a plist whose `:error'
value is inspection condition data.  Callback failures are logged and never
escape into a process sentinel or timer."
  (when (benedict-process--current-p job generation)
    (let ((value
           (condition-case error
               (benedict-process-inspect (benedict-process-job-session job)
                                         (benedict-process-job-id job))
             (error (list :error error)))))
      (condition-case error
          (funcall callback value)
        (error
         (message "Benedict process waiter failed: %s"
                  (error-message-string error)))))))

(defun benedict-process--notify-waiters (job)
  "Consume and safely call JOB's waiters exactly once."
  (let ((waiters (prog1 (benedict-process-job-waiters job)
                   (setf (benedict-process-job-waiters job) nil))))
    (dolist (waiter waiters)
      (benedict-process--deliver job (car waiter) (cdr waiter)))))

(defun benedict-process--finalize (job)
  "Publish JOB's terminal state after the main process and stderr both close."
  (when (and (benedict-process-job-main-completed job)
             (benedict-process-job-stderr-completed job)
             (not (benedict-process-job-completed job)))
    (setf (benedict-process-job-completed job) t
          (benedict-process-job-ended-at job) (float-time)
          (benedict-process-job-status job)
          (cond ((benedict-process-job-cancel-requested job) 'cancelled)
                ((eq (benedict-process-job-status job) 'exited) 'exited)
                (t 'signaled)))
    (dolist (process (list (benedict-process-job-process job)
                           (benedict-process-job-stderr-process job)))
      (when (processp process) (delete-process process)))
    (setf (benedict-process-job-process job) nil
          (benedict-process-job-stderr-process job) nil)
    (condition-case condition
        (benedict-recovery-record-if-enabled
         (benedict-process-job-session job) 'process (benedict-process-job-id job)
         (benedict-process-job-status job))
      (error (message "Benedict process terminal record failed: %s"
                      (error-message-string condition))))
    (benedict-process--notify-waiters job)))

(defun benedict-process--sentinel (job process _event)
  "Record main PROCESS termination for JOB once."
  (when (and (eq job (benedict-process--lookup
                      (benedict-process-job-session job)
                      (benedict-process-job-id job)))
             (not (benedict-process-job-main-completed job))
             (memq (process-status process) '(exit signal failed)))
    (setf (benedict-process-job-main-completed job) t
          (benedict-process-job-exit-status job) (process-exit-status process)
          (benedict-process-job-status job)
          (if (eq (process-status process) 'exit) 'exited 'signaled))
    (benedict-process--finalize job)))

(defun benedict-process--stderr-sentinel (job process _event)
  "Record stderr PROCESS EOF for JOB once and attempt finalization."
  (when (and (eq job (benedict-process--lookup
                      (benedict-process-job-session job)
                      (benedict-process-job-id job)))
             (not (benedict-process-job-stderr-completed job))
             (memq (process-status process) '(closed exit signal failed)))
    (setf (benedict-process-job-stderr-completed job) t)
    (benedict-process--finalize job)))

(defun benedict-process--group (process)
  "Return PROCESS's validated dedicated POSIX process group, or nil."
  (when (memq system-type '(gnu gnu/linux gnu/kfreebsd darwin berkeley-unix))
    (let* ((pid (process-id process))
           (attributes (and (integerp pid) (process-attributes pid)))
           (group (alist-get 'pgrp attributes))
           (emacs-group (alist-get 'pgrp (process-attributes (emacs-pid)))))
      (when (and (integerp group) (= group pid)
                 (or (not (integerp emacs-group)) (/= group emacs-group)))
        group))))

(defun benedict-process--force-kill (job)
  "Synchronously kill JOB's validated process group and retire escalation."
  (when-let ((timer (benedict-process-job-kill-timer job)))
    (cancel-timer timer))
  (setf (benedict-process-job-kill-timer job) nil)
  (cl-incf (benedict-process-job-cleanup-generation job))
  (when-let ((group (benedict-process-job-process-group job)))
    (ignore-errors (signal-process (- group) 'SIGKILL))))

(defun benedict-process--validate-cwd (cwd)
  "Return CWD as an absolute directory or signal `benedict-process-error'."
  (let ((path (file-name-as-directory (expand-file-name cwd))))
    (unless (file-directory-p path)
      (signal 'benedict-process-error (list "Working directory does not exist" path)))
    path))

(cl-defun benedict-process-start (session &key cwd argv shell)
  "Start a process owned by SESSION and return its initial inspection.
CWD is required and captured explicitly.  Exactly one of ARGV, a nonempty list
whose elements are strings, or SHELL, a command string, must be supplied.
ARGV executes directly.  SHELL is explicitly labelled shell mode.  The
environment is inherited for execution but is neither returned nor recorded.
In a durable workspace, a pending job identity is published before spawning and
a terminal note is published on completion.  Recovery never recreates a job;
a missing terminal note leaves its state unknown.  Publication failure blocks
spawning and retires the writer.  Signal `benedict-process-error' for invalid
input or start failure."
  (unless (and (stringp cwd) (not (eq (null argv) (null shell)))
               (or (null argv)
                   (and (consp argv) (seq-every-p #'stringp argv)))
               (or (null shell) (and (stringp shell) (not (string-empty-p shell)))))
    (signal 'benedict-process-error (list "Supply cwd and exactly one of argv or shell")))
  (let* ((cwd (benedict-process--validate-cwd cwd))
         (id (benedict-process--next-id session))
         (stdout (concat id "-stdout.log"))
         (stderr (concat id "-stderr.log"))
         (mode (if argv 'argv 'shell))
         (command (or argv (list shell-file-name shell-command-switch shell)))
         (job (benedict-process--job-create
               :id id :session session :cwd cwd :mode mode
               :command (or (and argv (copy-sequence argv)) shell)
               :stdout-artifact stdout :stderr-artifact stderr
               :started-at (float-time)))
         (had-run-hook (memq #'benedict-process--on-run-end
                             (benedict-session-local-hook-functions
                              session 'benedict-run-end-functions)))
         (had-state-hook (memq #'benedict-process--on-state-change
                               (benedict-session-local-hook-functions
                                session 'benedict-state-change-functions)))
         (stdout-path (benedict-artifacts--path session stdout))
         (stderr-path (benedict-artifacts--path session stderr))
         (stdout-existed (file-exists-p stdout-path))
         (stderr-existed (file-exists-p stderr-path))
         stdout-attempted stderr-attempted registered journaled stderr-pipe process)
      (condition-case error
          (progn
            ;; Public starts are safe even when a caller did not use workspace
            ;; assembly.  The entire attachment and artifact setup is rolled
            ;; back when no job can be returned.
            (benedict-process-attach session)
            (benedict-recovery-record-if-enabled session 'process id 'pending)
            (setq journaled t stdout-attempted t)
            (benedict-artifacts-create session stdout)
            (setq stderr-attempted t)
            (benedict-artifacts-create session stderr)
            (benedict-process--install session id job)
            (setq registered t)
            (let ((default-directory cwd))
            (setq stderr-pipe
                  (make-pipe-process
                 :name (format "benedict-%s-stderr" id) :noquery t
                 :filter (lambda (_process chunk)
                           (benedict-process--append job stderr chunk))
                 :sentinel (lambda (pipe event)
                             (benedict-process--stderr-sentinel job pipe event))))
            (setq process
                  (make-process
                 :name (format "benedict-%s" id) :command command
                 :connection-type 'pipe :noquery t :stderr stderr-pipe
                 :filter (lambda (_process chunk)
                           (benedict-process--append job stdout chunk))
                 :sentinel (lambda (process event)
                             (benedict-process--sentinel job process event)))))
            (setf (benedict-process-job-process job) process
                  (benedict-process-job-stderr-process job) stderr-pipe
                  (benedict-process-job-process-group job)
                  (benedict-process--group process))
            (when benedict-process--after-spawn-function
              (funcall benedict-process--after-spawn-function job))
            ;; Very short-lived processes can terminate during construction.
            (when (memq (process-status process) '(exit signal failed))
              (benedict-process--sentinel job process "already finished"))
            (when (memq (process-status stderr-pipe) '(closed exit signal failed))
              (benedict-process--stderr-sentinel job stderr-pipe "already closed"))
            (benedict-process-inspect session id))
        (error
         ;; Once a child exists, remove its validated tree before discarding
         ;; the identity which guards asynchronous cleanup.
         (when (and registered (processp process))
           (benedict-process--force-kill job))
         (dolist (handle (list process stderr-pipe))
           (when (processp handle) (ignore-errors (delete-process handle))))
         (when registered
           (benedict-process--remove session id))
         ;; A start that never returned no useful artifact handles.  Remove
         ;; both empty/partial files rather than leaving unreachable output.
         (when (and stdout-attempted (not stdout-existed)
                    (file-exists-p stdout-path))
           (ignore-errors (benedict-artifacts-delete session stdout)))
         (when (and stderr-attempted (not stderr-existed)
                    (file-exists-p stderr-path))
           (ignore-errors (benedict-artifacts-delete session stderr)))
         (unless had-run-hook
           (benedict-session-remove-hook session 'benedict-run-end-functions
                                         #'benedict-process--on-run-end))
         (unless had-state-hook
           (benedict-session-remove-hook session 'benedict-state-change-functions
                                         #'benedict-process--on-state-change))
         (when journaled
           (condition-case nil
               (benedict-recovery-record-if-enabled session 'process id 'failed)
             (error nil)))
         (signal 'benedict-process-error
                 (list (error-message-string error) mode))))))

(defun benedict-process--inline (session artifact)
  "Return bounded inline data from SESSION's ARTIFACT."
  (benedict-artifacts-read session artifact :start 0
                           :length benedict-process-inline-bytes))

(defun benedict-process-inspect (session job-id)
  "Return structured current state and bounded output for SESSION's JOB-ID.
The result includes status, exit status, execution metadata, stdout/stderr
artifact ids and bounded text, truncation flags, tree-cleanup capability, and
whether terminal process endpoints have closed.
Signal `benedict-process-unknown' when no current-image handle exists."
  (let* ((job (benedict-process--get session job-id))
         (stdout (benedict-process--inline session
                                           (benedict-process-job-stdout-artifact job)))
         (stderr (benedict-process--inline session
                                           (benedict-process-job-stderr-artifact job))))
    (list :job-id job-id :status (benedict-process-job-status job)
          :exit-status (benedict-process-job-exit-status job)
          :cwd (benedict-process-job-cwd job) :mode (benedict-process-job-mode job)
          :command (copy-tree (benedict-process-job-command job))
          :started-at (benedict-process-job-started-at job)
          :ended-at (benedict-process-job-ended-at job)
          :tree-cleanup-capability
          (if (benedict-process-job-process-group job) 'process-group 'unverifiable)
          :handles-closed (and (benedict-process-job-completed job)
                               (null (benedict-process-job-process job))
                               (null (benedict-process-job-stderr-process job)))
          :stdout-artifact (benedict-process-job-stdout-artifact job)
          :stderr-artifact (benedict-process-job-stderr-artifact job)
          :stdout (plist-get stdout :content) :stderr (plist-get stderr :content)
          :stdout-truncated (plist-get stdout :truncated)
          :stderr-truncated (plist-get stderr :truncated))))

(defun benedict-process--schedule-delivery (job callback)
  "Schedule guarded CALLBACK delivery for terminal JOB."
  (let* ((generation (benedict-process-job-generation job))
         timer)
    (setq timer
          (run-at-time
           0 nil
           (lambda ()
             (setf (benedict-process-job-wait-timers job)
                   (delq timer (benedict-process-job-wait-timers job)))
             (benedict-process--deliver job generation callback))))
    (push timer (benedict-process-job-wait-timers job))))

(defun benedict-process--schedule-kill (job group)
  "Schedule one guarded KILL fallback for JOB's validated GROUP."
  (unless (benedict-process-job-kill-timer job)
    (let ((generation (benedict-process-job-cleanup-generation job)))
      (setf (benedict-process-job-kill-timer job)
            (run-at-time
             0.2 nil
             (lambda (owned-job owned-group owned-generation)
               (when (and
                      (= owned-generation
                         (benedict-process-job-cleanup-generation owned-job))
                      (eq owned-job
                          (benedict-process--lookup
                           (benedict-process-job-session owned-job)
                           (benedict-process-job-id owned-job)))
                      (= owned-group
                         (or (benedict-process-job-process-group owned-job) -1)))
                 (setf (benedict-process-job-kill-timer owned-job) nil)
                 (cl-incf (benedict-process-job-cleanup-generation owned-job))
                 (ignore-errors (signal-process (- owned-group) 'SIGKILL))))
             job group generation)))))

(defun benedict-process-wait (session job-id callback)
  "Arrange to call CALLBACK with JOB-ID's inspection without blocking Emacs.
The callback is called once, immediately when the job is terminal or later from
the process sentinel.  When terminal inspection fails, CALLBACK instead receives
`(:error CONDITION-DATA)'.  One callback's signal is logged and cannot prevent
other waiters from running.  Return JOB-ID.  Signal `benedict-process-unknown'
when SESSION does not own a current-image handle."
  (let ((job (benedict-process--get session job-id)))
    (if (benedict-process-job-completed job)
        (benedict-process--schedule-delivery job callback)
      (push (cons (benedict-process-job-generation job) callback)
            (benedict-process-job-waiters job)))
    job-id))

(defun benedict-process-cancel (session job-id)
  "Cancel SESSION's JOB-ID and its subprocess group, returning inspection.
When startup verified a dedicated POSIX group, the signal includes descendants.
Other jobs report cleanup as unverifiable in the returned plist.
Repeated cancellation is harmless.  Signal `benedict-process-unknown' when
the session has no current-image handle."
  (let* ((job (benedict-process--get session job-id))
         (process (benedict-process-job-process job))
         (group (benedict-process-job-process-group job)))
    (unless (benedict-process-job-completed job)
      (setf (benedict-process-job-cancel-requested job) t)
      (condition-case nil
          (if group
              (progn
                ;; Arm fallback first.  TERM itself can fail even though the
                ;; validated group remains alive and still requires cleanup.
                (benedict-process--schedule-kill job group)
                ;; The guarded timer still reaches descendants if the
                ;; immediate command exits before escalation.
                (signal-process (- group) 'SIGTERM))
            (delete-process process))
        (error (when (process-live-p process) (delete-process process)))))
    (append (benedict-process-inspect session job-id)
            (list :tree-cleanup (if group 'process-group 'unverifiable)))))

(defun benedict-process--invalidate-waiters (job)
  "Invalidate JOB's deferred wait callbacks and cancel their timers."
  (cl-incf (benedict-process-job-generation job))
  (setf (benedict-process-job-waiters job) nil)
  (dolist (timer (benedict-process-job-wait-timers job))
    (cancel-timer timer))
  (setf (benedict-process-job-wait-timers job) nil))

(defun benedict-process-cancel-all (session)
  "Cancel every live process owned by SESSION and return the number requested."
  (let ((count 0))
    (benedict-process--map-session
     session
     (lambda (job)
       (when (not (benedict-process-job-completed job))
         (cl-incf count)
         (ignore-errors (benedict-process-cancel session
                                                  (benedict-process-job-id job))))))
    count))

(defun benedict-process--on-run-end (session)
  "Cancel SESSION jobs when its run ended by abort."
  (when (eq (benedict-session-stop-reason session) 'aborted)
    (benedict-process--map-session session #'benedict-process--invalidate-waiters)
    (benedict-process-cancel-all session)))

(defun benedict-process--on-state-change (session _old new)
  "Cancel SESSION jobs immediately when NEW is `stopping'."
  (when (eq new 'stopping)
    (benedict-process--map-session session #'benedict-process--invalidate-waiters)
    (benedict-process-cancel-all session)))

(defun benedict-process-attach (session &optional _root _settings)
  "Attach named process lifecycle hooks to SESSION and return SESSION."
  (benedict-session-add-hook session 'benedict-run-end-functions
                             #'benedict-process--on-run-end)
  (benedict-session-add-hook session 'benedict-state-change-functions
                             #'benedict-process--on-state-change)
  session)

(defun benedict-process-detach (session &optional _root _settings)
  "Cancel and invalidate SESSION jobs, remove hooks, and return SESSION."
  (let (jobs)
    (benedict-process--map-session session (lambda (job) (push job jobs)))
    ;; Invalidate first: cancellation can synchronously run sentinels, and a
    ;; close operation must never deliver a callback retained by the old owner.
    (dolist (job jobs) (benedict-process--invalidate-waiters job))
    (benedict-process-cancel-all session)
    (dolist (job jobs)
       ;; Detachment removes the identity needed by an asynchronous escalation,
       ;; so complete it synchronously before dropping the job.
       (benedict-process--force-kill job)
       (dolist (handle (list (benedict-process-job-process job)
                             (benedict-process-job-stderr-process job)))
         (when (processp handle) (ignore-errors (delete-process handle))))
       (setf (benedict-process-job-process job) nil
             (benedict-process-job-stderr-process job) nil)
       (benedict-process--remove session (benedict-process-job-id job))))
  (benedict-session-remove-hook session 'benedict-run-end-functions
                                #'benedict-process--on-run-end)
  (benedict-session-remove-hook session 'benedict-state-change-functions
                                #'benedict-process--on-state-change)
  session)

(defun benedict-process--result (value)
  "Return VALUE as structured tool output."
  (benedict-tool-result :content (prin1-to-string value) :meta value))

(defun benedict-process--error-result (error)
  "Return ERROR as a structured failed tool result."
  (benedict-tool-result-error (error-message-string error)
                              (list :condition (car error))))

(benedict-deftool process-start :label "Start process"
  :description "Start a nonblocking process with explicit cwd. Supply argv for direct execution or shell for explicitly labelled shell mode. Returns a job id and retained output artifact ids. Use process-wait or process-inspect to follow the job instead of starting it again."
  :parameters '((cwd :type string :required t)
                (argv :type array :items (:type string)) (shell :type string))
  :sync t
  :handler (lambda (invocation)
             (condition-case error
                 (benedict-process--result
                  (benedict-process-start
                   benedict-current-session
                   :cwd (benedict-tool-arg invocation :cwd)
                   :argv (benedict-tool-arg invocation :argv)
                   :shell (benedict-tool-arg invocation :shell)))
               (error (benedict-process--error-result error)))))

(benedict-deftool process-inspect :label "Inspect process"
  :description "Inspect a session-owned process without waiting. Returns status, exit status, bounded stdout/stderr, and full artifact ids."
  :parameters '((job_id :type string :required t)) :sync t
  :handler (lambda (invocation)
             (condition-case error
                 (benedict-process--result
                  (benedict-process-inspect benedict-current-session
                                            (benedict-tool-arg invocation :job_id)))
               (error (benedict-process--error-result error)))))

(benedict-deftool process-wait :label "Wait for process"
  :description "Wait asynchronously for a session-owned process; Emacs remains responsive."
  :parameters '((job_id :type string :required t))
  :handler (lambda (invocation done)
             (condition-case error
                 (benedict-process-wait
                  benedict-current-session (benedict-tool-arg invocation :job_id)
                  (lambda (value)
                    (if-let ((error (plist-get value :error)))
                        (funcall done (benedict-process--error-result error))
                      (funcall done (benedict-process--result value)))))
               (error (funcall done (benedict-process--error-result error))))))

(benedict-deftool process-cancel :label "Cancel process"
  :description "Cancel a session-owned process and its subprocess group on supported POSIX platforms."
  :parameters '((job_id :type string :required t)) :sync t
  :handler (lambda (invocation)
             (condition-case error
                 (benedict-process--result
                  (benedict-process-cancel benedict-current-session
                                           (benedict-tool-arg invocation :job_id)))
               (error (benedict-process--error-result error)))))

(provide 'benedict-process)
;;; benedict-process.el ends here
