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
(require 'benedict-sources)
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

(defcustom benedict-distro-coding-prompt
  "Inspect relevant code and rules, preserve user edits, use available tools as appropriate, verify changes, and report what remains unverified."
  "Coding guidance included by `benedict-distro-default-prompt'."
  :type 'string :group 'benedict)

(defun benedict-distro-environment-prompt (request)
  "Return environment information for REQUEST in the current operation directory."
  (format "You are Benedict, an assistant running in Emacs.\nWorking directory: %s\nModel: %s\nPlatform: %s\nEmacs version: %s"
          default-directory (benedict-model-id (plist-get request :model))
          system-type emacs-version))

(defcustom benedict-distro-environment-prompt-function
  #'benedict-distro-environment-prompt
  "Function producing environment text for the default prompt.
Called with a context plist containing `:session', `:model' and `:entries' in
the current operation directory; return a string.  Replace this function to
control the entire environment section."
  :type 'function :group 'benedict)

(defun benedict-distro-default-prompt (request)
  "Return default system instructions for prompt context REQUEST.
Compose environment, coding guidance and the current user AGENTS.md.
Signal a file error if configured instructions cannot be read."
  (concat (funcall benedict-distro-environment-prompt-function request)
          "\n\n" benedict-distro-coding-prompt
          (when-let* ((rules (benedict-sources--user-instructions)))
            (concat "\n\nUser instructions:\n" rules))))

(defcustom benedict-distro-default-system-prompt #'benedict-distro-default-prompt
  "Default distro instructions: nil, a string, or a function of the request.
A function receives a plist with `:session', `:model' and `:entries' in the
project operation directory and must return a string or nil.  It may be called
again if request preparation routes to a different model and its generated text
remains uniquely identifiable in the filtered prompt.  Multiple copies are
filter-owned and are left unchanged.  Explicit constructor instructions
override this value."
  :type '(choice (const nil) string function) :group 'benedict)

(defun benedict-distro--prompt-context (entries session)
  "Mutate SESSION's generated instructions before request filters see ENTRIES."
  (let* ((state (benedict-session-get session :benedict-distro-prompt))
         (current (benedict-session-system-prompt session))
         (source (cond ((functionp current) current)
                       ((and state (equal current (plist-get state :text)))
                        (plist-get state :source)))))
    (if (not source)
        (benedict-session-put session :benedict-distro-prompt nil)
      (let* ((request (list :entries entries :model (benedict-session-model session)
                            :session session))
             (root (benedict-session-get session :benedict-project-root))
             (text (if root
                       (benedict-project-with-root root (funcall source request))
                     (funcall source request))))
        (setf (benedict-session-system-prompt session) text)
        (benedict-session-put session :benedict-distro-prompt
                              (list :source source :text text :model (plist-get request :model)))))
    entries))

(defun benedict-distro--prepare-prompt (request next _fail)
  "Refresh a unique generated span in REQUEST after routing, then call NEXT.
Leave nil, replacements and ambiguous copies unchanged."
  (let* ((session (plist-get request :session))
         (state (benedict-session-get session :benedict-distro-prompt))
         (generated (plist-get state :text))
         (prompt (plist-get request :system-prompt))
         (position (and (stringp generated) (stringp prompt)
                        (if (zerop (length generated))
                            (and (equal prompt generated) 0)
                          (string-search generated prompt)))))
    (when (and state position
               (not (eq (plist-get request :model) (plist-get state :model)))
               (or (zerop (length generated))
                   (not (string-search generated prompt (1+ position)))))
      (let ((updated (funcall (plist-get state :source)
                              (list :entries (plist-get request :entries)
                                    :model (plist-get request :model)
                                    :session session))))
        (setq request
              (plist-put (copy-sequence request) :system-prompt
                         (if (equal prompt generated)
                             updated
                           (concat (substring prompt 0 position) updated
                                   (substring prompt (+ position (length generated)))))))))
    (funcall next request))
  nil)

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
      (signal 'benedict-error (list "Session configuration must not start or queue work"))))
  (when (functionp (benedict-session-system-prompt session))
    (benedict-session-put session :benedict-distro-prompt
                          (list :source (benedict-session-system-prompt session) :text ""))
    (setf (benedict-session-system-prompt session) ""))
  (benedict-session-add-hook session 'benedict-context-filter-functions
                             #'benedict-distro--prompt-context most-positive-fixnum)
  (benedict-session-add-hook session 'benedict-request-prepare-functions
                             #'benedict-distro--prepare-prompt most-positive-fixnum))

;;;###autoload
(cl-defun benedict-distro-new-session
    (&key store-directory directory model
          (system-prompt benedict-distro-default-system-prompt)
          (configure 'coding))
  "Create a stored kernel session using today's configuration.
STORE-DIRECTORY selects persistence; DIRECTORY selects a project and defaults
to `default-directory'.  MODEL must be an already resolved `benedict-model';
use `benedict-models-read' or resolve a name before calling this constructor.
SYSTEM-PROMPT replaces the default even when explicitly nil.  It may be a string,
nil, or a function of a context plist containing `:session', `:model' and
`:entries', returning string or nil.  It can be called again if routing changes
the model and the generated text remains uniquely identifiable; ambiguous copies
are filter-owned.  No text is added to an explicit prompt.  CONFIGURE is a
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
