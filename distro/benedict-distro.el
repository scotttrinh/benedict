;;; benedict-distro.el --- First-party Benedict distribution  -*- lexical-binding: t; -*-

;; Author: Scott Trinh <scott@scotttrinh.com>
;; Version: 0.1.0
;; Package-Requires: ((emacs "31.1") (benedict "0.1.0") (benedict-approvals "0.1.0") (benedict-artifacts "0.1.0") (benedict-budget "0.1.0") (benedict-compact "0.1.0") (benedict-eval "0.1.0") (benedict-files "0.1.0") (benedict-introspect "0.1.0") (benedict-models "0.1.0") (benedict-process "0.1.0") (benedict-recovery "0.1.0") (benedict-retry "0.1.0") (benedict-project "0.1.0") (benedict-store "0.1.0") (benedict-ui "0.1.0") (benedict-headless "0.1.0"))
;; Keywords: tools, convenience, ai
;; URL: https://github.com/scotttrinh/benedict

;;; Commentary:
;; Convenience dependency bundle and explicit default project constructor.

;;; Code:
(require 'cl-lib)
(require 'benedict-artifacts)
(require 'benedict-approvals)
(require 'benedict-budget)
(require 'benedict-compact)
(require 'benedict-eval)
(require 'benedict-files)
(require 'benedict-introspect)
(require 'benedict-models)
(require 'benedict-process)
(require 'benedict-recovery)
(require 'benedict-retry-http)
(require 'benedict-skills)
(require 'benedict-store)
(require 'benedict-ui)
(require 'benedict-headless)
(defconst benedict-distro-coding-tools
  '(artifact-read describe edit-file list-skills load-skill process-cancel
    process-inspect process-start process-wait read-file read-skill-resource
    search write-file)
  "Explicit tool IDs offered by the `coding' profile.")

(defun benedict-distro--coding-tools ()
  "Return the tools in the coding profile."
  (copy-sequence benedict-distro-coding-tools))

(defconst benedict-distro-default-system-prompt
  "You work inside a live Emacs image.  eval-elisp evaluates in that image.  Use introspection tools to learn the live API.  Changes can live in the session, the image, or on disk; choose the appropriate scope for the task.  Inspect relevant code and rules, preserve user edits, prefer structured tools, verify changes, and report what remains unverified."
  "Default instruction for a new distro project session.")

(defconst benedict-distro-configurations
  '((coding . benedict-distro-coding)
    (coding-with-eval . benedict-distro-coding-with-eval))
  "Convenient names for first-party session configuration functions.")

(defun benedict-distro--model (model)
  "Return already resolved MODEL without calling a provider catalog."
  (unless (benedict-model-p model)
    (signal 'benedict-error (list "Select a resolved model object before construction" model)))
  model)

(defun benedict-distro--configuration (configure)
  "Return CONFIGURE's current function, resolving first-party names."
  (let ((function (or (alist-get configure benedict-distro-configurations) configure)))
    (unless (functionp function)
      (signal 'benedict-error (list "Invalid session configuration" configure)))
    function))

(defun benedict-distro--validate-configuration (configure)
  "Validate known CONFIGURE prerequisites without opening a writer."
  (when (memq configure '(benedict-distro-coding benedict-distro-coding-with-eval))
    (benedict-budget-limit)))

(defun benedict-distro-coding (session)
  "Mutate SESSION to install the first-party coding tools and policies.

The session's project association must already be bound.  Attach approvals,
project instructions, skills, model controls, process lifecycle, compact and
budget policy.  Return SESSION.  Signal `benedict-tool-unknown' if a tool is
unregistered, `benedict-project-error' for invalid project instructions,
`benedict-approvals-error' for an invalid policy, or `benedict-error' for an
invalid budget; propagate other extension and file conditions."
  (let ((root (benedict-session-get session :benedict-project-root)))
    (setf (benedict-session-tool-selection session) (benedict-distro--coding-tools))
    (benedict-tool-resolve (benedict-session-tool-selection session))
    (benedict-compact-attach session)
    (benedict-process-attach session)
    (benedict-approvals-attach session root)
    (benedict-models-attach session root nil)
    (benedict-skills-attach session root nil)
    (benedict-project-attach-instructions session root)
    (benedict-budget-attach session))
  session)

(defun benedict-distro-coding-with-eval (session)
  "Mutate SESSION with coding policies and the explicitly selected eval tool.
Return SESSION.  Signal `benedict-eval-error' for an invalid eval root and
propagate conditions documented by `benedict-distro-coding'."
  (benedict-distro-coding session)
  (push 'eval-elisp (benedict-session-tool-selection session))
  (benedict-tool-resolve (benedict-session-tool-selection session))
  (benedict-eval-attach session :project-root
                        (or (benedict-session-get session :benedict-project-root)
                            default-directory))
  session)

(defun benedict-distro--cleanup (session)
  "Retire SESSION's first-party external resources, even after partial setup."
  (let ((cleanups (list #'benedict-retry-cancel #'benedict-eval-detach
                        (lambda (s) (benedict-skills-detach s nil nil))
                        (lambda (s) (benedict-models-detach s nil nil))
                        #'benedict-approvals-detach #'benedict-process-detach
                        #'benedict-compact-detach)))
    (cl-labels ((next ()
                  (when cleanups
                    (let ((cleanup (pop cleanups)))
                      (unwind-protect
                          (condition-case nil (funcall cleanup session)
                            ((error quit) nil))
                        (next))))))
      (next))))

(defun benedict-distro--finish (session)
  "Install shared retry for SESSION or retire it on a nonlocal exit."
  (let (complete)
    (unwind-protect
        (progn
          (benedict-retry-http-install)
          (setq complete t)
          session)
      (unless complete
        (condition-case nil (benedict-store-close-session session)
          ((error quit) nil))))))

(defun benedict-distro--setup (session root history configure)
  "Bind ROOT and HISTORY to SESSION, then call CONFIGURE once."
  (benedict-project-bind session root history t)
  (benedict-session-put session :benedict-unknown-tool-calls
                        (benedict-recovery-unknown-tool-calls session history))
  (benedict-session-put session :benedict-unknown-operations
                        (benedict-recovery-unknown-operations session history))
  ;; A global run-start observer can fail before the session-local guard runs.
  (let* ((epoch (benedict-session-terminal-epoch session))
         attempted
         (guard (lambda (_session)
                  (setq attempted t)
                  (signal 'benedict-error (list "Session configuration must not start a run")))))
    (benedict-session-add-hook session 'benedict-run-start-functions guard most-negative-fixnum)
    (unwind-protect
        (funcall configure session)
      (benedict-session-remove-hook session 'benedict-run-start-functions guard))
    (unless (and (not attempted)
                 (= epoch (benedict-session-terminal-epoch session))
                 (eq (benedict-session-state session) 'idle)
                 (null (benedict-session-run session))
                 (not (benedict-session-queued-p session)))
      (signal 'benedict-error (list "Session configuration must not start or queue work")))))

;;;###autoload
(cl-defun benedict-distro-new-session
    (&key store-directory directory model
          (system-prompt benedict-distro-default-system-prompt)
          (configure 'coding))
  "Create a stored kernel session using today's configuration.
STORE-DIRECTORY selects persistence; DIRECTORY selects a project and defaults
to `default-directory'.  MODEL must be an already resolved `benedict-model';
use `benedict-models-read' or resolve a name before calling this constructor.
SYSTEM-PROMPT replaces the default even when explicitly nil.  CONFIGURE is a
session function or a name in `benedict-distro-configurations'; it defaults to
`coding'.  It must configure only, without starting a run or queuing input.
No chat buffer is opened or request dispatched by the constructor.  Return the
session.  Signal `benedict-error' for invalid MODEL or CONFIGURE, or if CONFIGURE
starts or queues work; signal `benedict-project-error' for a missing project or
`benedict-store-error' for persistence failure.  Propagate setup conditions."
  (let* ((root (benedict-project-root directory))
         (model (benedict-distro--model model))
         (configure (benedict-distro--configuration configure)))
    (benedict-distro--validate-configuration configure)
    (let ((session (benedict-store-new-session
                    :directory store-directory :model model :system-prompt system-prompt
                    :setup (lambda (session) (benedict-distro--setup session root nil configure))
                    :cleanup #'benedict-distro--cleanup)))
      (benedict-distro--finish session))))

;;;###autoload
(cl-defun benedict-distro-resume-session
    (id &key store-directory tip (directory nil directory-supplied-p) model
        (system-prompt benedict-distro-default-system-prompt) (configure 'coding))
  "Resume stored conversation ID as a kernel session under current behavior.
STORE-DIRECTORY selects persistence and TIP chooses a validated branch.  Live
sessions are returned unchanged before validating other options.  Otherwise an
omitted DIRECTORY uses the selected branch's project; explicit nil detaches,
and a directory relocates it.  A missing recorded root requires an explicit
choice and signals `benedict-project-error' before writing.  MODEL,
SYSTEM-PROMPT and CONFIGURE have the meanings of `benedict-distro-new-session'.
Historical configuration and grants are not restored.  Signal
`benedict-store-choice-required' for an ambiguous or interrupted history,
`benedict-store-error' for damaged history, and `benedict-error' for invalid
current configuration; propagate setup conditions."
  (let (root history function configured)
    (let ((session
           (benedict-store-resume-session
            id :directory store-directory :tip tip :model model :system-prompt system-prompt
            :prepare (lambda (transcript)
                       (setq history (benedict-store-transcript-history transcript)
                             root (if directory-supplied-p
                                      (and directory (benedict-project-root directory))
                                    (benedict-project-history-root history)))
                       (when (and root (not (file-directory-p root)))
                         (signal 'benedict-project-error
                                 (list "Project root is missing; relocate or detach" root)))
                       (setq function (benedict-distro--configuration configure))
                       (benedict-distro--model model)
                       (benedict-distro--validate-configuration function))
            :setup (lambda (session)
                     (benedict-distro--setup session root history function)
                     (setq configured t))
            :cleanup #'benedict-distro--cleanup)))
      (if configured (benedict-distro--finish session) session))))

(provide 'benedict-distro)
;;; benedict-distro.el ends here
