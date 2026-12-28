;;; benedict-distro.el --- First-party Benedict distribution  -*- lexical-binding: t; -*-

;; Author: Scott Trinh <scott@scotttrinh.com>
;; Version: 0.1.0
;; Package-Requires: ((emacs "31.1") (benedict "0.1.0") (benedict-approvals "0.1.0") (benedict-artifacts "0.1.0") (benedict-budget "0.1.0") (benedict-compact "0.1.0") (benedict-eval "0.1.0") (benedict-files "0.1.0") (benedict-introspect "0.1.0") (benedict-models "0.1.0") (benedict-process "0.1.0") (benedict-recovery "0.1.0") (benedict-retry "0.1.0") (benedict-project "0.1.0") (benedict-store "0.1.0") (benedict-workspace "0.1.0") (benedict-ui "0.1.0") (benedict-headless "0.1.0"))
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
(require 'benedict-workspace)
(require 'benedict-ui)
(require 'benedict-headless)
(benedict-workspace-register-extension
 'compact #'benedict-compact-attach #'benedict-compact-detach)
(benedict-workspace-register-extension
 'process #'benedict-process-attach #'benedict-process-detach)
(benedict-workspace-register-extension
 'approvals #'benedict-approvals-attach #'benedict-approvals-detach)
(benedict-workspace-register-extension
 'models #'benedict-models-attach #'benedict-models-detach)
(benedict-workspace-register-extension
 'skills #'benedict-skills-attach #'benedict-skills-detach)

(defconst benedict-distro-default-extensions
  '((compact . nil) (process . nil) (approvals . nil) (models . nil) (skills . nil))
  "Named A1--B1 extensions attached by the default distro constructor.

Structured files and introspection register ordinary tools when loaded;
project context and persistence are intrinsic to `benedict-workspace-create'.")

(defconst benedict-distro-coding-tools
  '(artifact-read describe edit-file list-skills load-skill process-cancel
    process-inspect process-start process-wait read-file read-skill-resource
    search write-file)
  "Explicit tool IDs offered by the `coding' profile.")

(defun benedict-distro--coding-tools ()
  "Return the tools in the coding profile."
  (copy-sequence benedict-distro-coding-tools))

(defun benedict-distro--coding-with-eval-tools ()
  "Return the coding profile tools plus `eval-elisp'."
  (cons 'eval-elisp (benedict-distro--coding-tools)))

(benedict-workspace-register-tool-profile 'coding #'benedict-distro--coding-tools)
(benedict-workspace-register-tool-profile 'coding-with-eval #'benedict-distro--coding-with-eval-tools)

(defconst benedict-distro-default-system-prompt
  "You work inside a live Emacs image.  eval-elisp evaluates in that image.  Use introspection tools to learn the live API.  Changes can live in the session, the image, or on disk; choose the appropriate scope for the task.  Inspect relevant code and rules, preserve user edits, prefer structured tools, verify changes, and report what remains unverified."
  "Default instruction for a new distro project session.")

(defun benedict-distro--assemble (workspace)
  "Attach distro runtime context to WORKSPACE and return it."
  (let ((session (benedict-workspace-session workspace)))
    (benedict-compact-attach session)
    (benedict-budget-attach session)
    (when (and (not (benedict-session-get session :benedict-eval-context))
               (cl-some (lambda (tool) (eq (benedict-tool-id tool) 'eval-elisp))
                        (benedict-session-tool-list session)))
      (benedict-eval-attach session :project-root (benedict-workspace-root workspace))))
  workspace)

;;;###autoload
(cl-defun benedict-distro-new-project-session
    (&key directory model (tool-profile 'coding)
          (system-prompt benedict-distro-default-system-prompt))
  "Create a documented default project workspace and return it.

DIRECTORY and MODEL are passed to `benedict-workspace-create'.  TOOL-PROFILE
defaults to `coding'; select `coding-with-eval' to include `eval-elisp'.
SYSTEM-PROMPT defaults to
`benedict-distro-default-system-prompt'; an explicit value, including nil,
replaces it.  The selected tools determine whether a project-root eval context
is attached.  The default visibly assembles project/store recovery, retry,
structured files and introspection, processes, approvals, model controls, Agent
Skills, and the finite `benedict-budget-tool-turn-limit'.  After a tool-turn
stop, submit new user input; a nil-input retry does not replenish it.  The
context budget also checks each prepared request; start a fresh session or
select a larger model if it is exhausted.  See `benedict-budget-estimate',
`benedict-budget-output-reserve', `benedict-budget-context-fallback-window',
and `benedict-budget-soft-ratio' for the estimate and overrides.
Signal `benedict-error' when the configured tool-turn limit is invalid."
  (benedict-budget-limit)
  (benedict-retry-http-install)
  (benedict-distro--assemble
   (benedict-workspace-create
    :directory directory :model model :tool-profile tool-profile
    :system-prompt system-prompt :extensions benedict-distro-default-extensions)))

;;;###autoload
(cl-defun benedict-distro-resume-project-session (session-id &key directory tip)
  "Resume SESSION-ID after installing the distro's runtime policy.
DIRECTORY selects the store and TIP selects a snapshot position.  Live
workspaces take precedence over TIP.  Restore the recorded prompt and attach
project-root eval context when eval is selected.  Attach the configurable
`benedict-budget-tool-turn-limit' even to workspaces created before the policy;
its count follows the selected transcript branch.  Preserve an existing eval
context on a live workspace.  Signal `benedict-error' for an invalid tool-turn
limit; propagate workspace and store conditions."
  (benedict-budget-limit)
  (benedict-retry-http-install)
  (benedict-distro--assemble
   (benedict-workspace-resume session-id :directory directory :tip tip)))
(provide 'benedict-distro)
;;; benedict-distro.el ends here
