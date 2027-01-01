;;; benedict-process.el --- Asynchronous project processes  -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Scott Trinh
;; Author: Scott Trinh <scott@scotttrinh.com>
;; Version: 0.1.0
;; Package-Requires: ((emacs "29.1") (benedict "0.1.0") (benedict-recovery "0.1.0"))
;; Keywords: tools, processes, ai
;; URL: https://github.com/scotttrinh/benedict

;;; Commentary:
;; Start, inspect, wait for, and cancel subprocesses without blocking Emacs.
;; Each output stream is retained as a bounded in-memory tail.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'benedict-core)
(require 'benedict-tool)
(require 'benedict-recovery)

(define-error 'benedict-process-error "Benedict process error" 'benedict-error)
(define-error 'benedict-process-unknown "Unknown Benedict process job"
  'benedict-process-error)

(defcustom benedict-process-max-output-characters 32768
  "Maximum characters retained from the end of each process output stream."
  :type 'natnum :group 'benedict)

(defcustom benedict-process-default-yield-ms 10000
  "Milliseconds process-start waits for completion by default; zero returns immediately."
  :type 'natnum :group 'benedict)

(defcustom benedict-process-cancel-settle-ms 200
  "Milliseconds process-cancel waits asynchronously for exit after signalling."
  :type 'natnum :group 'benedict)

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
  (stdout "" :documentation "Bounded tail of standard output.")
  (stderr "" :documentation "Bounded tail of standard error.")
  (stdout-truncated nil :documentation "Non-nil when older standard output was discarded.")
  (stderr-truncated nil :documentation "Non-nil when older standard error was discarded.")
  (status 'running :documentation "One of `running', `exited', `signaled', or `cancelled'.")
  (exit-status nil :documentation "Integer exit status after completion.")
  (main-completed nil :documentation "Non-nil after the main process terminated.")
  (stderr-completed nil :documentation "Non-nil after the stderr pipe reached EOF.")
  (completed nil :documentation "Non-nil after main termination and stderr EOF.")
  (cancel-requested nil :documentation "Non-nil after cancellation was requested.")
  (generation 0 :documentation "Token invalidating old sentinels and waiters.")
  (waiters nil :documentation "Pending guarded completion callbacks.")
  (wait-timers nil :documentation "Deferred terminal callback timers.")
  (yield-timers nil :documentation "Pending process-start yield timers paired with waiters.")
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

(defun benedict-process--append (job stream chunk)
  "Append CHUNK to JOB's STREAM, discarding its oldest excess characters."
  (when (eq job (benedict-process--lookup (benedict-process-job-session job)
                                          (benedict-process-job-id job)))
    (let* ((text (concat (if (eq stream 'stdout)
                             (benedict-process-job-stdout job)
                           (benedict-process-job-stderr job))
                         chunk))
           (excess (- (length text) (max 0 benedict-process-max-output-characters))))
      (when (> excess 0)
        (setq text (substring text excess))
        (if (eq stream 'stdout)
            (setf (benedict-process-job-stdout-truncated job) t)
          (setf (benedict-process-job-stderr-truncated job) t)))
      (if (eq stream 'stdout)
          (setf (benedict-process-job-stdout job) text)
        (setf (benedict-process-job-stderr job) text)))))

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
      (when (benedict-process--current-p job generation)
        (condition-case error
            (funcall callback value)
          (error
           (message "Benedict process waiter failed: %s"
                    (error-message-string error))))))))

(defun benedict-process--notify-waiters (job)
  "Consume and safely call JOB's waiters exactly once."
  (benedict-process--cancel-yield-timers job)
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

(defun benedict-process--validate-cwd (cwd &optional base)
  "Return CWD as an absolute directory or signal `benedict-process-error'.
When CWD is relative and BASE is non-nil, resolve CWD from BASE."
  (let ((path (file-name-as-directory (expand-file-name cwd base))))
    (unless (file-directory-p path)
      (signal 'benedict-process-error (list "Working directory does not exist" path)))
    path))

(cl-defun benedict-process-start (session &key cwd argv shell)
  "Start a process owned by SESSION and return its initial inspection.
CWD defaults to SESSION's project root or `default-directory'.  Exactly one of
ARGV, a nonempty list or vector of strings, or SHELL, a command string, must
be supplied.
ARGV executes directly.  SHELL is explicitly labelled shell mode.  The
environment is inherited for execution but is neither returned nor recorded.
With an attached recovery journal, a pending job identity is published before
spawning and a terminal note is published on completion.  Recovery never recreates a job;
a missing terminal note leaves its state unknown.  Publication failure blocks
spawning and retires the writer.  Signal `benedict-process-error' for invalid
input or start failure."
  (setq cwd (or cwd (benedict-session-get session :benedict-project-root)
                default-directory))
  (unless (and (stringp cwd) (not (eq (null argv) (null shell)))
               (or (null argv)
                   (and (or (vectorp argv) (proper-list-p argv))
                        (> (length argv) 0) (seq-every-p #'stringp argv)))
               (or (null shell) (and (stringp shell) (not (string-empty-p shell)))))
    (signal 'benedict-process-error (list "Supply exactly one of nonempty argv or shell")))
  (let* ((cwd (benedict-process--validate-cwd
               cwd (benedict-session-get session :benedict-project-root)))
         (argv (and argv (append argv nil)))
         (id (benedict-process--next-id session))
         (mode (if argv 'argv 'shell))
         (command (or argv (list shell-file-name shell-command-switch shell)))
         (job (benedict-process--job-create
               :id id :session session :cwd cwd :mode mode
               :command (if argv (mapcar #'copy-sequence argv)
                          (copy-sequence shell))
               :started-at (float-time)))
         (had-run-hook (memq #'benedict-process--on-run-end
                             (benedict-session-local-hook-functions
                              session 'benedict-run-end-functions)))
         (had-state-hook (memq #'benedict-process--on-state-change
                               (benedict-session-local-hook-functions
                                session 'benedict-state-change-functions)))
         registered journaled stderr-pipe process)
      (condition-case error
          (progn
            (benedict-process-attach session)
            (benedict-recovery-record-if-enabled session 'process id 'pending)
            (setq journaled t)
            (benedict-process--install session id job)
            (setq registered t)
            (let ((default-directory cwd))
            (setq stderr-pipe
                  (make-pipe-process
                 :name (format "benedict-%s-stderr" id) :buffer nil :noquery t
                 :filter (lambda (_process chunk)
                           (benedict-process--append job 'stderr chunk))
                 :sentinel (lambda (pipe event)
                             (benedict-process--stderr-sentinel job pipe event))))
            (setq process
                  (make-process
                 :name (format "benedict-%s" id) :command command
                 :connection-type 'pipe :noquery t :stderr stderr-pipe
                 :filter (lambda (_process chunk)
                           (benedict-process--append job 'stdout chunk))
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

(defun benedict-process-inspect (session job-id)
  "Return structured current state and bounded output for SESSION's JOB-ID.
The result includes status, exit status, execution metadata, stdout/stderr
text and truncation flags, tree-cleanup capability, and whether terminal
process endpoints have closed.  Output retains the most recent characters.
Signal `benedict-process-unknown' when no current-image handle exists."
  (let ((job (benedict-process--get session job-id)))
    (list :job-id job-id :status (if (benedict-process-job-completed job)
                                     (benedict-process-job-status job) 'running)
          :exit-status (benedict-process-job-exit-status job)
          :cwd (benedict-process-job-cwd job) :mode (benedict-process-job-mode job)
          :command (let ((command (benedict-process-job-command job)))
                     (if (listp command) (mapcar #'copy-sequence command)
                       (copy-sequence command)))
          :started-at (benedict-process-job-started-at job)
          :ended-at (benedict-process-job-ended-at job)
          :tree-cleanup-capability
          (if (benedict-process-job-process-group job) 'process-group 'unverifiable)
          :handles-closed (and (benedict-process-job-completed job)
                               (null (benedict-process-job-process job))
                               (null (benedict-process-job-stderr-process job)))
          :stdout (copy-sequence (benedict-process-job-stdout job))
          :stderr (copy-sequence (benedict-process-job-stderr job))
          :stdout-truncated (benedict-process-job-stdout-truncated job)
          :stderr-truncated (benedict-process-job-stderr-truncated job))))

(defun benedict-process--schedule-delivery (job callback &optional generation)
  "Schedule guarded CALLBACK delivery of JOB's inspection at GENERATION."
  (let ((generation (or generation (benedict-process-job-generation job)))
        timer fired)
    (when (benedict-process--current-p job generation)
      (setq timer
            (run-at-time
             0 nil
             (lambda ()
               (setq fired t)
               (setf (benedict-process-job-wait-timers job)
                     (delq timer (benedict-process-job-wait-timers job)))
               (benedict-process--deliver job generation callback))))
      (if (and (not fired) (benedict-process--current-p job generation))
          (push timer (benedict-process-job-wait-timers job))
        (cancel-timer timer)))))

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

(defun benedict-process--wait-or-yield (session job-id milliseconds callback &optional wait-after-cancel)
  "Call CALLBACK with JOB-ID's completed inspection or after MILLISECONDS.
SESSION owns the job.  A zero timeout returns its inspection immediately.
When WAIT-AFTER-CANCEL is non-nil, wait up to MILLISECONDS even if
cancellation has already been requested."
  (let* ((job (benedict-process--get session job-id))
         (generation (benedict-process-job-generation job))
         timer waiter entry delivered)
    (cond
     ((zerop milliseconds)
      (benedict-process--deliver job generation callback))
     ((benedict-process-job-completed job)
      (benedict-process--schedule-delivery job callback))
     (t
      (setq waiter
            (cons generation
                  (lambda (value)
                    (unless delivered
                      (setq delivered t)
                      (when timer (cancel-timer timer))
                      (setf (benedict-process-job-yield-timers job)
                            (delq entry (benedict-process-job-yield-timers job)))
                      (funcall callback value)))))
      (setq timer
            (run-at-time
             (/ milliseconds 1000.0) nil
             (lambda ()
               (setf (benedict-process-job-yield-timers job)
                     (delq entry (benedict-process-job-yield-timers job))
                     (benedict-process-job-waiters job)
                     (delq waiter (benedict-process-job-waiters job)))
               (benedict-process--deliver job generation (cdr waiter)))))
      (setq entry (cons timer waiter))
      (cond
       ((or delivered (not (benedict-process--current-p job generation)))
        (cancel-timer timer))
       ((or (benedict-process-job-completed job)
            (and (not wait-after-cancel)
                 (benedict-process-job-cancel-requested job)))
        (cancel-timer timer)
        (benedict-process--schedule-delivery job (cdr waiter) generation))
       (t
        (push waiter (benedict-process-job-waiters job))
        (push entry (benedict-process-job-yield-timers job))))))))

(defun benedict-process--cancel-yield-timers (job &optional deliver)
  "Cancel JOB's yield deadlines and return their waiters when DELIVER."
  (let ((entries (prog1 (benedict-process-job-yield-timers job)
                   (setf (benedict-process-job-yield-timers job) nil)))
        waiters)
    (dolist (entry entries)
      (cancel-timer (car entry))
      (when deliver
        (let ((waiter (cdr entry)))
          (setf (benedict-process-job-waiters job)
                (delq waiter (benedict-process-job-waiters job)))
          (push waiter waiters))))
    waiters))

(defun benedict-process-cancel (session job-id)
  "Cancel SESSION's JOB-ID and its subprocess group, returning inspection.
When startup verified a dedicated POSIX group, the signal includes descendants.
Other jobs report cleanup as unverifiable in the returned plist.
Repeated cancellation is harmless.  Signal `benedict-process-unknown' when
the session has no current-image handle."
  (let* ((job (benedict-process--get session job-id))
         (process (benedict-process-job-process job))
         (group (benedict-process-job-process-group job))
         yield-waiters)
    (unless (benedict-process-job-completed job)
      (setf (benedict-process-job-cancel-requested job) t)
      (setq yield-waiters (benedict-process--cancel-yield-timers job t))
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
        (error (when (process-live-p process) (delete-process process))))
      (dolist (waiter yield-waiters)
        (condition-case nil
            (benedict-process--schedule-delivery job (cdr waiter) (car waiter))
          (error (benedict-process--deliver job (car waiter) (cdr waiter))))))
    (append (benedict-process-inspect session job-id)
            (list :tree-cleanup (if group 'process-group 'unverifiable)))))

(defun benedict-process-cancel-async (session job-id callback &optional settle-ms)
  "Cancel SESSION's JOB-ID and asynchronously await settlement for SETTLE-MS.
Initiate cancellation via `benedict-process-cancel', then wait asynchronously
up to SETTLE-MS (defaulting to `benedict-process-cancel-settle-ms') for the
process sentinel to settle.  Call CALLBACK once with the settled inspection
plist augmented with `:tree-cleanup' and `:cancel-requested' t when still
running after the settle window.  When inspection fails, CALLBACK receives
`(:error CONDITION-DATA)'.  Return JOB-ID.  Signal `benedict-process-unknown'
when SESSION has no current-image handle."
  (let* ((cancelled (benedict-process-cancel session job-id))
         (tree-cleanup (plist-get cancelled :tree-cleanup))
         (timeout (if (null settle-ms) benedict-process-cancel-settle-ms settle-ms))
         (job (benedict-process--get session job-id))
         (wrap (lambda (value)
                 (funcall callback
                          (if (plist-get value :error)
                              value
                            (append value
                                    (list :tree-cleanup tree-cleanup)
                                    (when (eq (plist-get value :status) 'running)
                                      (list :cancel-requested t))))))))
    (if (or (benedict-process-job-completed job) (zerop timeout))
        (benedict-process--schedule-delivery job wrap)
      (benedict-process--wait-or-yield session job-id timeout wrap t))
    job-id))

(defun benedict-process--invalidate-waiters (job)
  "Invalidate JOB's deferred wait callbacks and cancel their timers."
  (cl-incf (benedict-process-job-generation job))
  (benedict-process--cancel-yield-timers job)
  (setf (benedict-process-job-waiters job) nil)
  (dolist (timer (benedict-process-job-wait-timers job))
    (cancel-timer timer))
  (setf (benedict-process-job-wait-timers job) nil))

(defun benedict-process--discard (job)
  "Invalidate JOB, kill its owned processes, and remove its identity."
  (benedict-process--invalidate-waiters job)
  (when (or (not (benedict-process-job-completed job))
            (benedict-process-job-kill-timer job))
    (benedict-process--force-kill job))
  (benedict-process--remove (benedict-process-job-session job)
                            (benedict-process-job-id job))
  (dolist (handle (list (benedict-process-job-process job)
                        (benedict-process-job-stderr-process job)))
    (when (processp handle) (ignore-errors (delete-process handle))))
  (setf (benedict-process-job-process job) nil
        (benedict-process-job-stderr-process job) nil))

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
      (benedict-process--discard job)))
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
  :description "Start a process with argv for direct execution or shell for shell mode. Cwd defaults to the session project root. Wait asynchronously up to yield_ms (zero returns immediately); returns the finished inspection or a running job id for process-wait, process-inspect, or process-cancel. Cancellation can end the wait early. Output exceeding the in-memory window is truncated from the beginning, keeping the latest output."
  :parameters '((cwd :type string)
                (argv :type array :items (:type string)) (shell :type string)
                (yield_ms :type integer :minimum 0))
  :handler (lambda (invocation done)
             (condition-case error
                 (let* ((session benedict-current-session)
                        (yield-ms (or (benedict-tool-arg invocation :yield_ms)
                                      benedict-process-default-yield-ms)))
                   (unless (and (integerp yield-ms) (>= yield-ms 0))
                     (signal 'benedict-process-error
                             (list "yield_ms must be a non-negative integer")))
                   (let ((started (benedict-process-start
                                   session
                                   :cwd (benedict-tool-arg invocation :cwd)
                                   :argv (benedict-tool-arg invocation :argv)
                                   :shell (benedict-tool-arg invocation :shell))))
                     (condition-case condition
                         (benedict-process--wait-or-yield
                          session (plist-get started :job-id) yield-ms
                          (lambda (value)
                            (if-let ((error (plist-get value :error)))
                                (funcall done (benedict-process--error-result error))
                              (funcall done (benedict-process--result value)))))
                       (error
                        (benedict-process--discard
                         (benedict-process--get session (plist-get started :job-id)))
                        (condition-case nil
                            (benedict-recovery-record-if-enabled
                             session 'process (plist-get started :job-id) 'failed)
                          (error nil))
                        (signal (car condition) (cdr condition))))))
               (error (funcall done (benedict-process--error-result error))))))

(benedict-deftool process-inspect :label "Inspect process"
  :description "Inspect a session-owned process without waiting. Output exceeding the in-memory window is truncated from the beginning, keeping the latest output."
  :parameters '((job_id :type string :required t)) :sync t
  :handler (lambda (invocation)
             (condition-case error
                 (benedict-process--result
                  (benedict-process-inspect benedict-current-session
                                            (benedict-tool-arg invocation :job_id)))
               (error (benedict-process--error-result error)))))

(benedict-deftool process-wait :label "Wait for process"
  :description "Wait asynchronously for a session-owned process; Emacs remains responsive. Output exceeding the in-memory window is truncated from the beginning, keeping the latest output."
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

(defun benedict-process--omit-key (plist key)
  "Return a shallow copy of PLIST without KEY and its value."
  (let (result)
    (while plist
      (let ((k (pop plist))
            (v (pop plist)))
        (unless (eq k key)
          (setq result (cons v (cons k result))))))
    (nreverse result)))

(benedict-deftool process-cancel :label "Cancel process"
  :description "Cancel a session-owned process and its subprocess group on supported POSIX platforms, waiting briefly for exit."
  :parameters '((job_id :type string :required t))
  :handler (lambda (invocation done)
             (condition-case error
                 (benedict-process-cancel-async
                  benedict-current-session (benedict-tool-arg invocation :job_id)
                  (lambda (value)
                    (if-let ((error (plist-get value :error)))
                        (funcall done (benedict-process--error-result error))
                      (funcall done (benedict-process--result
                                     (benedict-process--omit-key value :command))))))
               (error (funcall done (benedict-process--error-result error))))))

(provide 'benedict-process)
;;; benedict-process.el ends here
