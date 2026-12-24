;;; benedict-distro.el --- First-party Benedict distribution  -*- lexical-binding: t; -*-

;; Author: Scott Trinh <scott@scotttrinh.com>
;; Version: 0.1.0
;; Package-Requires: ((emacs "31.1") (benedict "0.1.0") (benedict-approvals "0.1.0") (benedict-artifacts "0.1.0") (benedict-eval "0.1.0") (benedict-files "0.1.0") (benedict-introspect "0.1.0") (benedict-models "0.1.0") (benedict-process "0.1.0") (benedict-recovery "0.1.0") (benedict-retry "0.1.0") (benedict-skills "0.1.0") (benedict-store "0.1.0") (benedict-workspace "0.1.0") (benedict-ui "0.1.0") (benedict-headless "0.1.0"))
;; Keywords: tools, convenience, ai
;; URL: https://github.com/scotttrinh/benedict

;;; Commentary:
;; Convenience dependency bundle and explicit default project constructor.

;;; Code:
(require 'cl-lib)
(require 'benedict-artifacts)
(require 'benedict-approvals)
(require 'benedict-eval)
(require 'benedict-files)
(require 'benedict-introspect)
(require 'benedict-models)
(require 'benedict-process)
(require 'benedict-recovery)
(require 'benedict-retry)
(require 'benedict-skills)
(require 'benedict-store)
(require 'benedict-workspace)
(require 'benedict-ui)
(require 'benedict-headless)
(benedict-workspace-register-extension
 'process #'benedict-process-attach #'benedict-process-detach)
(benedict-workspace-register-extension
 'approvals #'benedict-approvals-attach #'benedict-approvals-detach)
(benedict-workspace-register-extension
 'models #'benedict-models-attach #'benedict-models-detach)
(benedict-workspace-register-extension
 'skills #'benedict-skills-attach #'benedict-skills-detach)

(defconst benedict-distro-default-extensions
  '((process . nil) (approvals . nil) (models . nil) (skills . nil))
  "Named A1--B1 extensions attached by the default distro constructor.

Structured files and introspection register ordinary tools when loaded;
project context and persistence are intrinsic to `benedict-workspace-create'.")

;;;###autoload
(cl-defun benedict-distro-new-project-session
    (&key directory model (tool-profile 'all) system-prompt)
  "Create a documented default project workspace and return it.

DIRECTORY and MODEL are passed to `benedict-workspace-create'.  TOOL-PROFILE
defaults to `all'.  SYSTEM-PROMPT is optional.  The default visibly assembles
project/store recovery, retry, structured files and introspection, processes,
approvals, model controls, and Agent Skills from milestones A1--B1."
  (benedict-retry-install)
  (benedict-workspace-create
   :directory directory :model model :tool-profile tool-profile
   :system-prompt system-prompt :extensions benedict-distro-default-extensions))

;;;###autoload
(cl-defun benedict-distro-resume-project-session (session-id &key directory tip)
  "Resume SESSION-ID after installing the distro's runtime policy.
DIRECTORY selects the store and TIP selects a snapshot position.  Live
workspaces take precedence over TIP.  Propagate workspace and store conditions."
  (benedict-retry-install)
  (benedict-workspace-resume session-id :directory directory :tip tip))
(provide 'benedict-distro)
;;; benedict-distro.el ends here
