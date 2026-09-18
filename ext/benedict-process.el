;;; benedict-process.el --- Asynchronous project processes  -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Scott Trinh
;; Author: Scott Trinh <scott@scotttrinh.com>
;; Version: 0.1.0
;; Package-Requires: ((emacs "29.1") (benedict "0.1.0") (benedict-artifacts "0.1.0"))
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
  (cwd nil :documentation "Absolute working directory captured at start.")
  (mode nil :documentation "Execution mode, either `argv' or `shell'.")
  (command nil :documentation "Argv list or explicitly labelled shell string.")
  (stdout-artifact nil :documentation "Owner-checked stdout artifact id.")
  (stderr-artifact nil :documentation "Owner-checked stderr artifact id.")
  (status 'running :documentation "One of `running', `exited', `signaled', or `cancelled'.")
  (exit-status nil :documentation "Integer exit status after completion.")
  (completed nil :documentation "Non-nil once the sentinel consumed completion.")
  (cancel-requested nil :documentation "Non-nil after cancellation was requested.")
  (generation 0 :documentation "Token invalidating old sentinels and waiters.")
  (waiters nil :documentation "Pending guarded completion callbacks.")
  (started-at nil :documentation "Floating-point start time.")
  (ended-at nil :documentation "Floating-point completion time."))

(defvar benedict-process--jobs (make-hash-table :test #'equal)
  "Map (SESSION . JOB-ID) to live-image job records.")
(defvar benedict-process--counters (make-hash-table :test #'eq :weakness 'key)
  "Map session objects to their next job number.")

(defun benedict-process--key (session job-id)
  "Return the image-local lookup key for SESSION and JOB-ID."
  (cons session job-id))

(defun benedict-process--get (session job-id)
  "Return SESSION's JOB-ID or signal `benedict-process-unknown'."
  (or (gethash (benedict-process--key session job-id) benedict-process--jobs)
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
  (when (gethash (benedict-process--key
                  (benedict-process-job-session job)
                  (benedict-process-job-id job))
                 benedict-process--jobs)
    (benedict-artifacts-append (benedict-process-job-session job) artifact chunk)))

(defun benedict-process--notify-waiters (job)
  "Consume and call JOB's waiters exactly once."
  (let ((waiters (prog1 (benedict-process-job-waiters job)
                   (setf (benedict-process-job-waiters job) nil))))
    (dolist (waiter waiters)
      (when (= (car waiter) (benedict-process-job-generation job))
        (funcall (cdr waiter) (benedict-process-inspect
                               (benedict-process-job-session job)
                               (benedict-process-job-id job)))))))

(defun benedict-process--sentinel (job generation process _event)
  "Record PROCESS completion for JOB when GENERATION is current."
  (when (and (= generation (benedict-process-job-generation job))
             (not (benedict-process-job-completed job))
             (memq (process-status process) '(exit signal failed)))
    (setf (benedict-process-job-completed job) t
          (benedict-process-job-ended-at job) (float-time)
          (benedict-process-job-exit-status job) (process-exit-status process)
          (benedict-process-job-status job)
          (cond ((benedict-process-job-cancel-requested job) 'cancelled)
                ((eq (process-status process) 'exit) 'exited)
                (t 'signaled)))
    (benedict-process--notify-waiters job)))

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
Signal `benedict-process-error' for invalid input or start failure."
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
               :started-at (float-time))))
    ;; Public starts are safe even when a caller did not use workspace
    ;; assembly.  Registration is idempotent and keeps abort cleanup scoped.
    (benedict-process-attach session)
    (benedict-artifacts-create session stdout)
    (benedict-artifacts-create session stderr)
    (puthash (benedict-process--key session id) job benedict-process--jobs)
    (condition-case error
        (let* ((default-directory cwd)
               (stderr-pipe
                (make-pipe-process
                 :name (format "benedict-%s-stderr" id) :noquery t
                 :filter (lambda (_process chunk)
                           (benedict-process--append job stderr chunk))))
               (process
                (make-process
                 :name (format "benedict-%s" id) :command command
                 :connection-type 'pipe :noquery t :stderr stderr-pipe
                 :filter (lambda (_process chunk)
                           (benedict-process--append job stdout chunk))
                 :sentinel (lambda (process event)
                             (benedict-process--sentinel job 0 process event)))))
          (setf (benedict-process-job-process job) process
                (benedict-process-job-stderr-process job) stderr-pipe)
          ;; A very short-lived process may finish before registration.
          (when (memq (process-status process) '(exit signal failed))
            (benedict-process--sentinel job 0 process "already finished"))
          (benedict-process-inspect session id))
      (error
       (remhash (benedict-process--key session id) benedict-process--jobs)
       (signal 'benedict-process-error
               (list (error-message-string error) mode))))))

(defun benedict-process--inline (session artifact)
  "Return bounded inline data from SESSION's ARTIFACT."
  (benedict-artifacts-read session artifact :start 0
                           :length benedict-process-inline-bytes))

(defun benedict-process-inspect (session job-id)
  "Return structured current state and bounded output for SESSION's JOB-ID.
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
          :stdout-artifact (benedict-process-job-stdout-artifact job)
          :stderr-artifact (benedict-process-job-stderr-artifact job)
          :stdout (plist-get stdout :content) :stderr (plist-get stderr :content)
          :stdout-truncated (plist-get stdout :truncated)
          :stderr-truncated (plist-get stderr :truncated))))

(defun benedict-process-wait (session job-id callback)
  "Arrange to call CALLBACK with JOB-ID's inspection without blocking Emacs.
The callback is called once, immediately when the job is terminal or later from
the process sentinel.  Return JOB-ID.  Signal `benedict-process-unknown' when
SESSION does not own a current-image handle."
  (let ((job (benedict-process--get session job-id)))
    (if (benedict-process-job-completed job)
        (run-at-time 0 nil callback (benedict-process-inspect session job-id))
      (push (cons (benedict-process-job-generation job) callback)
            (benedict-process-job-waiters job)))
    job-id))

(defun benedict-process-cancel (session job-id)
  "Cancel SESSION's JOB-ID and its subprocess group, returning inspection.
On POSIX systems the group signal includes descendants.  Platforms without
POSIX process groups report cleanup as unverifiable in the returned plist.
Repeated cancellation is harmless.  Signal `benedict-process-unknown' when
the session has no current-image handle."
  (let* ((job (benedict-process--get session job-id))
         (process (benedict-process-job-process job))
         (supported (memq system-type '(gnu gnu/linux gnu/kfreebsd darwin berkeley-unix))))
    (unless (benedict-process-job-completed job)
      (setf (benedict-process-job-cancel-requested job) t)
      (condition-case nil
          (if supported
              (let ((group (- (process-id process))))
                ;; `make-process' gives a local subprocess its own process
                ;; group on supported POSIX builds.  A negative pid targets
                ;; that complete group through kill(2).
                (signal-process group 'SIGTERM)
                ;; Escalate from a later event-loop turn.  Retaining the
                ;; numeric group id still reaches descendants when the
                ;; immediate command exits first.
                (run-at-time
                 0.2 nil
                 (lambda (owned-group)
                   (ignore-errors
                     (signal-process owned-group 'SIGKILL)))
                 group))
            (delete-process process))
        (error (when (process-live-p process) (delete-process process)))))
    (append (benedict-process-inspect session job-id)
            (list :tree-cleanup (if supported 'process-group 'unverifiable)))))

(defun benedict-process-cancel-all (session)
  "Cancel every live process owned by SESSION and return the number requested."
  (let ((count 0))
    (maphash
     (lambda (key job)
       (when (and (eq (car key) session)
                  (not (benedict-process-job-completed job)))
         (cl-incf count)
         (ignore-errors (benedict-process-cancel session
                                                  (benedict-process-job-id job)))))
     benedict-process--jobs)
    count))

(defun benedict-process--on-run-end (session)
  "Cancel SESSION jobs when its run ended by abort."
  (when (eq (benedict-session-stop-reason session) 'aborted)
    (benedict-process-cancel-all session)))

(defun benedict-process--on-state-change (session _old new)
  "Cancel SESSION jobs immediately when NEW is `stopping'."
  (when (eq new 'stopping)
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
  (benedict-process-cancel-all session)
  (maphash
   (lambda (key job)
     (when (eq (car key) session)
       (cl-incf (benedict-process-job-generation job))
       (setf (benedict-process-job-waiters job) nil)
       (remhash key benedict-process--jobs)))
   benedict-process--jobs)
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
  :description "Start a nonblocking process with explicit cwd. Supply argv for direct execution or shell for explicitly labelled shell mode. Returns retained output artifact ids."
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
                  (lambda (value) (funcall done (benedict-process--result value))))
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

(declare-function benedict-workspace-register-extension "benedict-workspace"
                  (name assembler &optional cleanup))
(defun benedict-process--register-workspace-extension ()
  "Register the named process workspace attachment when available."
  (benedict-workspace-register-extension
   'process #'benedict-process-attach #'benedict-process-detach))
(if (featurep 'benedict-workspace)
    (benedict-process--register-workspace-extension)
  (with-eval-after-load 'benedict-workspace
    (benedict-process--register-workspace-extension)))

(provide 'benedict-process)
;;; benedict-process.el ends here
