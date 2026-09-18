;;; benedict-distro.el --- First-party Benedict distribution  -*- lexical-binding: t; -*-

;; Author: Scott Trinh <scott@scotttrinh.com>
;; Version: 0.1.0
;; Package-Requires: ((emacs "29.1") (benedict "0.1.0") (benedict-approvals "0.1.0") (benedict-artifacts "0.1.0") (benedict-eval "0.1.0") (benedict-files "0.1.0") (benedict-introspect "0.1.0") (benedict-process "0.1.0") (benedict-recovery "0.1.0") (benedict-retry "0.1.0") (benedict-store "0.1.0") (benedict-workspace "0.1.0") (benedict-ui "0.1.0") (benedict-headless "0.1.0"))
;; Keywords: tools, convenience, ai
;; URL: https://github.com/scotttrinh/benedict

;;; Commentary:
;; Convenience dependency bundle.  Requiring it does not install policies.

;;; Code:
(require 'benedict-artifacts)
(require 'benedict-approvals)
(require 'benedict-eval)
(require 'benedict-files)
(require 'benedict-introspect)
(require 'benedict-process)
(require 'benedict-recovery)
(require 'benedict-retry)
(require 'benedict-store)
(require 'benedict-workspace)
(require 'benedict-ui)
(require 'benedict-headless)
(benedict-workspace-register-extension
 'process #'benedict-process-attach #'benedict-process-detach)
(benedict-workspace-register-extension
 'approvals #'benedict-approvals-attach #'benedict-approvals-detach)
(provide 'benedict-distro)
;;; benedict-distro.el ends here
