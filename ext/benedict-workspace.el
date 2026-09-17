;;; benedict-workspace.el --- Durable project session assembly  -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Scott Trinh
;; Author: Scott Trinh <scott@scotttrinh.com>
;; Version: 0.1.0
;; Package-Requires: ((emacs "29.1") (benedict "0.1.0") (benedict-project "0.1.0") (benedict-recovery "0.1.0") (benedict-store "0.1.0"))
;; Keywords: tools, convenience, ai
;; URL: https://github.com/scotttrinh/benedict

;;; Commentary:
;; One explicit constructor assembles new and resumed project sessions.  Logs
;; contain versioned data names, never closures or forms to evaluate.

;;; Code:

(require 'cl-lib)
(require 'seq)
(require 'benedict-core)
(require 'benedict-provider)
(require 'benedict-tool)
(require 'benedict-project)
(require 'benedict-recovery)
(require 'benedict-store)

(define-error 'benedict-workspace-error "Benedict workspace error" 'benedict-error)
(define-error 'benedict-workspace-config-error
  "Invalid Benedict workspace configuration" 'benedict-workspace-error)

(defconst benedict-workspace-config-version 1
  "Current durable workspace configuration version.")

(defvar benedict-workspace-tool-profiles
  '((all . benedict-workspace--all-tools))
  "Alist mapping durable tool profile names to resolver functions.
Each function receives no arguments and returns tool ids or tool objects.")

(defvar benedict-workspace-extension-assemblers nil
  "Alist mapping durable extension names to assembler functions.
Each function receives SESSION, absolute ROOT, and persistence-safe SETTINGS.")

(cl-defstruct (benedict-workspace (:constructor benedict-workspace--make)
                                  (:copier nil))
  "A reconstructed project conversation and its recovery state."
  (session nil :documentation "Fresh executable `benedict-session'.")
  (root nil :documentation "Absolute configured project root, possibly missing.")
  (configuration nil :documentation "Versioned persistence-safe configuration plist.")
  (issues nil :documentation "Actionable reconstruction issue plists.")
  (unknown-tool-calls nil :documentation "Unanswered calls reported conservatively."))

(cl-defstruct (benedict-workspace-summary (:constructor benedict-workspace-summary--make)
                                          (:copier nil))
  "Read-only metadata for one stored workspace."
  (session-id nil :documentation "Stored session id.")
  (root nil :documentation "Configured project root.")
  (modified nil :documentation "Log modification time as an Emacs time value.")
  (head nil :documentation "Active transcript head id.")
  (configuration nil :documentation "Latest active workspace configuration."))

(defun benedict-workspace--all-tools ()
  "Return the current live tool registry selection."
  (mapcar #'benedict-tool-id (benedict-tool-list)))

(defun benedict-workspace-register-tool-profile (name resolver)
  "Register RESOLVER under durable tool profile NAME and return NAME."
  (unless (and (symbolp name) (functionp resolver))
    (signal 'benedict-workspace-error (list "Invalid tool profile" name resolver)))
  (setf (alist-get name benedict-workspace-tool-profiles nil nil #'eq) resolver)
  name)

(defun benedict-workspace-register-extension (name assembler)
  "Register ASSEMBLER under durable extension NAME and return NAME."
  (unless (and (symbolp name) (functionp assembler))
    (signal 'benedict-workspace-error (list "Invalid extension assembler" name assembler)))
  (setf (alist-get name benedict-workspace-extension-assemblers nil nil #'eq) assembler)
  name)

(defun benedict-workspace--model-spec (model)
  "Return MODEL's durable provider-prefixed name."
  (if (stringp model) model
    (format "%s/%s" (benedict-model-provider model) (benedict-model-id model))))

(defun benedict-workspace--config-entry (session)
  "Return the latest workspace configuration entry on SESSION's active path."
  (car (last (seq-filter
              (lambda (entry)
                (plist-get (benedict-entry-meta entry) :benedict-workspace))
              (benedict-session-path session)))))

(defun benedict-workspace-configuration-for-session (session)
  "Return SESSION's latest active durable workspace configuration, or nil."
  (when-let* ((entry (benedict-workspace--config-entry session)))
    (copy-tree (plist-get (benedict-entry-meta entry) :benedict-workspace))))

(defun benedict-workspace--validate-config (config)
  "Return CONFIG when its version and data shape are supported."
  (unless (and (listp config)
               (eql (plist-get config :version) benedict-workspace-config-version)
               (stringp (plist-get config :root))
               (stringp (plist-get config :model))
               (symbolp (plist-get config :tool-profile))
               (listp (plist-get config :extensions)))
    (signal 'benedict-workspace-config-error (list config)))
  config)

(defun benedict-workspace--issue (kind value message &rest actions)
  "Return an actionable recovery issue for KIND, VALUE, MESSAGE, and ACTIONS."
  (list :kind kind :value value :message message :actions actions))

(defun benedict-workspace--resolve (config)
  "Resolve CONFIG against current registries as (MODEL TOOLS ISSUES)."
  (let (model tools issues)
    (condition-case error
        (setq model (benedict-model-resolve (plist-get config :model)))
      (error
       (push (benedict-workspace--issue
              'model (plist-get config :model)
              (format "Model %s is unavailable: %s"
                      (plist-get config :model) (error-message-string error))
              'choose-model 'browse-history)
             issues)))
    (if-let* ((resolver (alist-get (plist-get config :tool-profile)
                                   benedict-workspace-tool-profiles nil nil #'eq)))
        (condition-case error
            (setq tools (funcall resolver))
          (error
           (push (benedict-workspace--issue
                  'tools (plist-get config :tool-profile)
                  (format "Tool profile %s cannot be resolved: %s"
                          (plist-get config :tool-profile) (error-message-string error))
                  'choose-tool-profile 'browse-history)
                 issues)))
      (push (benedict-workspace--issue
             'tools (plist-get config :tool-profile)
             (format "Tool profile %s is not registered" (plist-get config :tool-profile))
             'choose-tool-profile 'browse-history)
            issues))
    (list model tools (nreverse issues))))

(defun benedict-workspace--assemble-extensions (session config issues)
  "Attach CONFIG's named extensions to SESSION and return updated ISSUES."
  (dolist (extension (plist-get config :extensions) issues)
    (let* ((name (car-safe extension))
           (settings (cdr-safe extension))
           (assembler (alist-get name benedict-workspace-extension-assemblers
                                 nil nil #'eq)))
      (if assembler
          (condition-case error
              (funcall assembler session (plist-get config :root) settings)
            (error
             (push (benedict-workspace--issue
                    'extension name
                    (format "Extension %s could not attach: %s"
                            name (error-message-string error))
                    'disable-extension 'browse-history)
                   issues)))
        (push (benedict-workspace--issue
               'extension name (format "Extension %s is not registered" name)
               'disable-extension 'browse-history)
              issues)))))

(cl-defun benedict-workspace-create (&key directory model (tool-profile 'all)
                                          extensions system-prompt)
  "Create and durably configure a project workspace.

DIRECTORY is resolved once through `project.el', with the directory itself as
fallback.  MODEL is a model or durable model spec.  TOOL-PROFILE and EXTENSIONS
are registry names resolved in the current image.  SYSTEM-PROMPT is sent with
each request and restored on resume.  The store is attached before the
configuration note, which is the session's first entry.  Signal
`benedict-workspace-error' when required configuration cannot be assembled."
  (let* ((root (benedict-project-root directory))
         (config (list :version benedict-workspace-config-version
                       :root root :model (benedict-workspace--model-spec model)
                       :tool-profile tool-profile :extensions (copy-tree extensions)
                       :system-prompt system-prompt
                       :parent-id nil :child-ids nil))
         (resolved (benedict-workspace--resolve config))
         (issues (nth 2 resolved)))
    (when issues (signal 'benedict-workspace-error issues))
    (let* ((session (benedict-session-create :model (car resolved)
                                             :tools (cadr resolved)
                                             :system-prompt system-prompt))
           (store (benedict-store-open (benedict-session-id session))))
      (benedict-store-install)
      (benedict-store-attach session store)
      (benedict-session-note session "Project session configuration"
                             (list :benedict-workspace config))
      (setq issues (benedict-workspace--assemble-extensions session config nil))
      (when issues (signal 'benedict-workspace-error issues))
      (benedict-session-put session :benedict-project-root root)
      (benedict-workspace--make :session session :root root
                                :configuration config :issues nil
                                :unknown-tool-calls nil))))

(cl-defun benedict-workspace-resume (session-id &key directory)
  "Reconstruct SESSION-ID from its log and return a workspace.

DIRECTORY selects the store directory, not the recorded project root.  Missing
roots, models, profiles, and extensions become actionable issues; the returned
session remains usable for browsing.  Recorded forms are never evaluated and
unknown tool calls are reported without replay."
  (let* ((transcript (benedict-store-load session-id :directory directory))
         (probe (benedict-session-create :transcript transcript))
         (config (benedict-workspace--validate-config
                  (or (benedict-workspace-configuration-for-session probe)
                      (signal 'benedict-workspace-config-error
                              (list "No workspace configuration" session-id)))))
         (resolved (benedict-workspace--resolve config))
         (issues (nth 2 resolved))
         (root (plist-get config :root))
         (session (benedict-session-create :transcript transcript
                                           :model (car resolved)
                                           :tools (cadr resolved)
                                           :system-prompt (plist-get config :system-prompt)))
         (store (benedict-store-open session-id :directory directory)))
    (unless (file-directory-p root)
      (push (benedict-workspace--issue
             'root root (format "Project root no longer exists: %s" root)
             'choose-root 'browse-history)
            issues))
    (benedict-store-install)
    (benedict-store-attach session store)
    (setq issues (benedict-workspace--assemble-extensions session config issues))
    (benedict-session-put session :benedict-project-root root)
    (let ((unknown (benedict-recovery-unknown-tool-calls session)))
      (setq issues (nreverse issues))
      (benedict-session-put session :benedict-recovery-issues issues)
      (benedict-session-put session :benedict-unknown-tool-calls unknown)
      (benedict-workspace--make :session session :root root :configuration config
                                :issues issues
                                :unknown-tool-calls unknown))))

(defun benedict-workspace-ready-p (workspace)
  "Return non-nil when WORKSPACE can submit another turn."
  (and (null (benedict-workspace-issues workspace))
       (benedict-session-model (benedict-workspace-session workspace)) t))

(defun benedict-workspace-list (&optional root directory)
  "Return stored workspace summaries, newest first.

When ROOT is non-nil, include only sessions configured for that canonical
project root.  DIRECTORY selects the store directory.  Malformed and unrelated
logs are skipped so one damaged history does not hide the rest."
  (let ((wanted (and root (file-name-as-directory (expand-file-name root))))
        summaries)
    (dolist (file (when (file-directory-p (or directory (benedict-store--directory)))
                    (directory-files (or directory (benedict-store--directory))
                                     t "\\.eld\\'" t)))
      (condition-case nil
          (let* ((transcript (benedict-store-load-file file))
                 (session (benedict-session-create :transcript transcript))
                 (config (benedict-workspace-configuration-for-session session))
                 (configured-root (and config (plist-get config :root))))
            (when (and config (or (null wanted) (equal wanted configured-root)))
              (push (benedict-workspace-summary--make
                     :session-id (benedict-session-id session)
                     :root configured-root :modified (file-attribute-modification-time
                                                       (file-attributes file))
                     :head (benedict-session-head session) :configuration config)
                    summaries)))
        (error nil)))
    (sort summaries (lambda (a b) (time-less-p (benedict-workspace-summary-modified b)
                                               (benedict-workspace-summary-modified a))))))

(provide 'benedict-workspace)
;;; benedict-workspace.el ends here
