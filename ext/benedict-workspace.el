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
(require 'subr-x)
(require 'benedict-core)
(require 'benedict-provider)
(require 'benedict-tool)
(require 'benedict-project)
(require 'benedict-recovery)
(require 'benedict-store)

(define-error 'benedict-workspace-error "Benedict workspace error" 'benedict-error)
(define-error 'benedict-workspace-config-error
  "Invalid Benedict workspace configuration" 'benedict-workspace-error)
(define-error 'benedict-workspace-recovery-required
  "Benedict workspace recovery is required" 'benedict-workspace-error)
(define-error 'benedict-workspace-choice-required
  "Benedict workspace continuation requires a tip choice" 'benedict-workspace-error)

(defconst benedict-workspace-config-version 1
  "Current durable workspace configuration version.")

(defconst benedict-workspace--config-keys
  '(:version :root :model :tool-profile :extensions :system-prompt
    :parent-id :child-ids)
  "Complete set of keys accepted in workspace configuration version 1.")

(defvar benedict-workspace-tool-profiles
  '((all . benedict-workspace--all-tools))
  "Alist mapping durable tool profile names to resolver functions.
Each function receives no arguments and returns tool ids or tool objects.")

(defvar benedict-workspace-extension-assemblers nil
  "Alist mapping durable extension names to attachment descriptors.")

(cl-defstruct (benedict-workspace-extension
               (:constructor benedict-workspace-extension--create) (:copier nil))
  "Current-image operations for one durable extension name."
  (attach nil :documentation "Function of SESSION, ROOT, and SETTINGS.")
  (detach nil :documentation "Optional rollback function of SESSION, ROOT, and SETTINGS."))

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
  "Register RESOLVER under durable tool profile NAME and return NAME.
Signal `benedict-workspace-error' when NAME or RESOLVER is invalid."
  (unless (and (symbolp name) (functionp resolver))
    (signal 'benedict-workspace-error (list "Invalid tool profile" name resolver)))
  (setf (alist-get name benedict-workspace-tool-profiles nil nil #'eq) resolver)
  name)

(defun benedict-workspace-register-extension (name assembler &optional cleanup)
  "Register ASSEMBLER and optional CLEANUP under extension NAME.
ASSEMBLER and CLEANUP receive SESSION, ROOT, and durable SETTINGS.  CLEANUP
must undo ASSEMBLER's external attachments when later assembly fails.  Session
hooks and properties are rolled back by the workspace itself.  Return NAME.
Signal `benedict-workspace-error' when an argument is invalid."
  (unless (and (symbolp name) (functionp assembler)
               (or (null cleanup) (functionp cleanup)))
    (signal 'benedict-workspace-error
            (list "Invalid extension registration" name assembler cleanup)))
  (setf (alist-get name benedict-workspace-extension-assemblers nil nil #'eq)
        (benedict-workspace-extension--create :attach assembler :detach cleanup))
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
  (unless (and (proper-list-p config)
               (cl-evenp (length config))
               (let ((keys nil)
                     (rest config))
                 (while rest
                   (push (pop rest) keys)
                   (pop rest))
                 (and (not (seq-difference keys benedict-workspace--config-keys))
                      (not (seq-difference benedict-workspace--config-keys keys))
                      (= (length keys) (length (delete-dups (copy-sequence keys))))))
               (eql (plist-get config :version) benedict-workspace-config-version)
               (stringp (plist-get config :root))
               (benedict-workspace--durable-data-p (plist-get config :root))
               (file-name-absolute-p (plist-get config :root))
               (stringp (plist-get config :model))
               (benedict-workspace--durable-data-p (plist-get config :model))
               (not (string-empty-p (plist-get config :model)))
               (symbolp (plist-get config :tool-profile))
               (proper-list-p (plist-get config :extensions))
               (or (null (plist-get config :system-prompt))
                   (and (stringp (plist-get config :system-prompt))
                        (benedict-workspace--durable-data-p
                         (plist-get config :system-prompt))))
               (or (null (plist-get config :parent-id))
                   (and (stringp (plist-get config :parent-id))
                        (benedict-workspace--durable-data-p
                         (plist-get config :parent-id))))
               (proper-list-p (plist-get config :child-ids))
               (seq-every-p (lambda (id)
                              (and (stringp id)
                                   (benedict-workspace--durable-data-p id)))
                            (plist-get config :child-ids))
               (benedict-workspace--extensions-safe-p
                (plist-get config :extensions)))
    (signal 'benedict-workspace-config-error (list config)))
  config)

(defun benedict-workspace--durable-data-p (value &optional seen)
  "Return non-nil when VALUE is inert persistence-safe data.

SEEN tracks containers so cyclic configuration is rejected.  Function values,
including function symbols, and image-local objects such as buffers, markers,
processes, windows, overlays, and hash tables are not durable configuration."
  (let ((seen (or seen (make-hash-table :test #'eq))))
    (cond
     ((null value) t)
     ((stringp value)
      (equal-including-properties value (substring-no-properties value)))
     ((or (numberp value) (characterp value)) t)
     ((symbolp value) (not (functionp value)))
     ((or (functionp value) (bufferp value) (markerp value) (processp value)
          (windowp value) (overlayp value) (hash-table-p value)) nil)
     ((or (consp value) (vectorp value))
      (if (gethash value seen)
          nil
        (puthash value t seen)
        (if (consp value)
            (and (benedict-workspace--durable-data-p (car value) seen)
                 (benedict-workspace--durable-data-p (cdr value) seen))
          (seq-every-p (lambda (item)
                         (benedict-workspace--durable-data-p item seen))
                       value))))
     (t nil))))

(defun benedict-workspace--extensions-safe-p (extensions)
  "Return non-nil when EXTENSIONS is a unique named durable alist."
  (let (names valid)
    (setq valid t)
    (dolist (extension extensions valid)
      (let ((name (car-safe extension)))
        (unless (and (consp extension) (symbolp name) (not (keywordp name))
                     (not (memq name names))
                     (benedict-workspace--durable-data-p (cdr extension)))
          (setq valid nil))
        (push name names)))))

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
            (setq tools (benedict-tool-resolve (funcall resolver)))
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
    (dolist (extension (plist-get config :extensions))
      (unless (benedict-workspace-extension-p
               (alist-get (car extension) benedict-workspace-extension-assemblers
                          nil nil #'eq))
        (push (benedict-workspace--issue
               'extension (car extension)
               (format "Extension %s is not registered" (car extension))
               'disable-extension 'replace-extension 'browse-history)
              issues)))
    (list model tools (nreverse issues))))

(defun benedict-workspace--assemble-extensions (session config issues)
  "Attach CONFIG's extensions to SESSION and return assembly result.
The result is a plist with `:issues' and successfully `:attached' configuration
entries.  On failure, cleanup and session hook/property rollback have already
run, and ATTACHED is nil."
  (let ((saved-hooks (copy-tree (benedict-session-hooks session)))
        (saved-terminal-hooks (copy-tree (benedict-session-terminal-hooks session)))
        (saved-properties (copy-tree (benedict-session-properties session)))
        attached failure)
    (catch 'failed
      (dolist (extension (plist-get config :extensions))
        (let* ((name (car extension))
               (settings (cdr extension))
               (descriptor (alist-get name benedict-workspace-extension-assemblers
                                      nil nil #'eq)))
          (condition-case error
              (benedict-project-with-root (plist-get config :root)
                (funcall (benedict-workspace-extension-attach descriptor)
                         session (plist-get config :root) settings)
                (push extension attached))
            (error
             (setq failure (cons name error))
             (throw 'failed nil))))))
    (when failure
      (dolist (extension attached)
        (when-let* ((descriptor
                     (alist-get (car extension) benedict-workspace-extension-assemblers
                                nil nil #'eq))
                    (cleanup (benedict-workspace-extension-detach descriptor)))
          (ignore-errors
            (benedict-project-with-root (plist-get config :root)
              (funcall cleanup session (plist-get config :root) (cdr extension))))))
      (setf (benedict-session-hooks session) saved-hooks
            (benedict-session-terminal-hooks session) saved-terminal-hooks
            (benedict-session-properties session) saved-properties)
      (push (benedict-workspace--issue
             'extension (car failure)
             (format "Extension %s could not attach: %s"
                     (car failure) (error-message-string (cdr failure)))
             'disable-extension 'replace-extension 'browse-history)
            issues))
    (list :issues issues :attached (and (null failure) (nreverse attached)))))

(defun benedict-workspace--cleanup-extensions (session root extensions)
  "Detach EXTENSIONS from SESSION at ROOT in reverse configuration order."
  (dolist (extension (reverse extensions))
    (when-let* ((descriptor
                 (alist-get (car extension) benedict-workspace-extension-assemblers
                            nil nil #'eq))
                (cleanup (benedict-workspace-extension-detach descriptor)))
      (ignore-errors
        (benedict-project-with-root root
          (funcall cleanup session root (cdr extension)))))))

(defun benedict-workspace--prepare-request (request next fail)
  "Gate and root-bind workspace REQUEST before calling NEXT or FAIL."
  (let ((issues (benedict-session-get benedict-current-session
                                      :benedict-recovery-issues))
        (root (benedict-session-get benedict-current-session
                                    :benedict-project-root)))
    (if issues
        (funcall fail
                 (cons 'benedict-workspace-recovery-required
                       (mapcar (lambda (issue) (plist-get issue :message)) issues)))
      (benedict-project-with-root root
        (funcall next request))))
  nil)

(defun benedict-workspace--dispatch-in-root (invocation next)
  "Dispatch INVOCATION through NEXT with the workspace root as cwd."
  (benedict-project-with-root
      (benedict-session-get benedict-current-session :benedict-project-root)
    (funcall next invocation)))

(defun benedict-workspace--attach-runtime (session root issues unknown)
  "Attach ROOT, ISSUES, UNKNOWN recovery state and operation hooks to SESSION."
  (benedict-session-put session :benedict-project-root root)
  (benedict-session-put session :benedict-recovery-issues issues)
  (benedict-session-put session :benedict-unknown-tool-calls unknown)
  (benedict-session-put session :benedict-workspace nil)
  (benedict-session-add-hook session 'benedict-request-prepare-functions
                             #'benedict-workspace--prepare-request most-positive-fixnum)
  (benedict-session-add-hook session 'benedict-tool-dispatch-functions
                             #'benedict-workspace--dispatch-in-root most-positive-fixnum)
  session)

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
         (_ (benedict-workspace--validate-config config))
         (resolved (benedict-workspace--resolve config))
         (issues (nth 2 resolved)))
    (when issues (signal 'benedict-workspace-error issues))
    (let* ((store (benedict-store-create))
           (session (benedict-session-create :transcript (benedict-store-transcript store)
                                             :model (car resolved)
                                             :tools (cadr resolved)
                                             :system-prompt system-prompt)))
      (benedict-store-install)
      (benedict-store-attach session store)
      (benedict-session-note session "Project session configuration"
                             (list :benedict-workspace config))
      (setq issues (plist-get (benedict-workspace--assemble-extensions
                               session config nil) :issues))
      (when issues (signal 'benedict-workspace-error issues))
      (benedict-workspace--attach-runtime session root nil nil)
      (benedict-project-attach-instructions session root)
      (let ((workspace (benedict-workspace--make
                        :session session :root root :configuration config
                        :issues nil :unknown-tool-calls nil)))
        (benedict-session-put session :benedict-workspace workspace)
        workspace))))

(cl-defun benedict-workspace-resume (session-id &key directory tip)
  "Reconstruct SESSION-ID from its page history and return a workspace.

DIRECTORY selects the store directory, not the recorded project root.  TIP
explicitly selects a snapshot position.  Without TIP, require one sealed tip;
otherwise signal `benedict-workspace-choice-required' with the available tips.
Missing roots, models, profiles, and extensions become actionable issues.
Recorded forms are never evaluated and unknown calls are not replayed.  Signal
`benedict-workspace-config-error' when no supported configuration exists, and
propagate store conditions for unreadable or invalid histories."
  (let* ((tips (benedict-store-snapshot-tips
                (benedict-store-snapshot session-id :directory directory)))
         (tip (or tip (if (and (= (length tips) 1)
                                (benedict-store-tip-sealed (car tips)))
                           (car tips)
                         (signal 'benedict-workspace-choice-required (list tips)))))
         (transcript (benedict-store-load session-id :directory directory :tip tip))
         (probe (benedict-session-create :transcript transcript))
         (config (benedict-workspace--validate-config
                  (or (benedict-workspace-configuration-for-session probe)
                      (signal 'benedict-workspace-config-error
                              (list "No workspace configuration" session-id)))))
         (resolved (benedict-workspace--resolve config))
         (issues (nth 2 resolved))
         (root (plist-get config :root))
         (store (benedict-store-continue tip))
         (session (benedict-session-create :transcript (benedict-store-transcript store)
                                           :model (car resolved)
                                           :tools (cadr resolved)
                                           :system-prompt (plist-get config :system-prompt))))
    (unless (file-directory-p root)
      (push (benedict-workspace--issue
             'root root (format "Project root no longer exists: %s" root)
             'choose-root 'browse-history)
            issues))
    (benedict-store-install)
    (benedict-store-attach session store)
    (unless issues
      (setq issues (plist-get (benedict-workspace--assemble-extensions
                               session config issues) :issues)))
    (let ((unknown (benedict-recovery-unknown-tool-calls session)))
      (setq issues (nreverse issues))
      (benedict-workspace--attach-runtime session root issues unknown)
      (unless issues
        (benedict-project-attach-instructions session root))
      (let ((workspace (benedict-workspace--make
                        :session session :root root :configuration config
                        :issues issues :unknown-tool-calls unknown)))
        (benedict-session-put session :benedict-workspace workspace)
        workspace))))

(defun benedict-workspace-repair (workspace &rest replacements)
  "Mutate WORKSPACE using durable REPLACEMENTS and return WORKSPACE.

REPLACEMENTS is a plist accepting `:root', `:model', `:tool-profile',
`:system-prompt', and `:extensions'.  Omitted fields keep their recorded
values; supplying an empty extension list removes every configured extension.
The candidate is fully
validated and resolved before any assembler runs.  On success, mutate the
workspace and its session, persist the repaired versioned configuration as a
new note on the active branch, and lift the submission gate.  Signal
`benedict-workspace-recovery-required' when WORKSPACE has no active recovery
issues.  Signal `benedict-workspace-error' without changing WORKSPACE when
reconstruction is not successful."
  (unless (benedict-workspace-issues workspace)
    (signal 'benedict-workspace-recovery-required
            (list "Workspace has no active recovery issues")))
  (let* ((old (benedict-workspace-configuration workspace))
         (config (copy-tree old)))
    (dolist (key '(:root :model :tool-profile :system-prompt :extensions))
      (when (plist-member replacements key)
        (setq config (plist-put config key (copy-tree (plist-get replacements key))))))
    (when (plist-member replacements :root)
      (setq config (plist-put config :root
                              (file-name-as-directory
                               (expand-file-name (plist-get replacements :root))))))
    (when (plist-member replacements :model)
      (setq config (plist-put config :model
                              (benedict-workspace--model-spec
                               (plist-get replacements :model)))))
    (benedict-workspace--validate-config config)
    (let* ((root (plist-get config :root))
           (resolved (benedict-workspace--resolve config))
           (issues (nth 2 resolved))
           (session (benedict-workspace-session workspace))
           (old-head (benedict-session-head session))
           (old-model (benedict-session-model session))
           (old-tools (benedict-session-tool-selection session))
           (old-prompt (benedict-session-system-prompt session))
           (old-hooks (copy-tree (benedict-session-hooks session)))
           (old-terminal-hooks (copy-tree (benedict-session-terminal-hooks session)))
           (old-properties (copy-tree (benedict-session-properties session)))
           (old-root (benedict-workspace-root workspace))
           (old-config (benedict-workspace-configuration workspace))
           (old-issues (benedict-workspace-issues workspace))
           attached)
      (unless (file-directory-p root)
        (push (benedict-workspace--issue
               'root root (format "Project root does not exist: %s" root)
               'choose-root 'browse-history)
              issues))
      (when issues (signal 'benedict-workspace-error (nreverse issues)))
      (setf (benedict-session-model session) (car resolved)
            (benedict-session-tool-selection session) (cadr resolved)
            (benedict-session-system-prompt session) (plist-get config :system-prompt))
      ;; Assemblers inspect candidate state, but the old recovery issues remain
      ;; installed until the candidate note is durably written.
      (benedict-session-put session :benedict-project-root root)
      (condition-case error
          (let ((assembly (benedict-workspace--assemble-extensions session config nil)))
            (setq issues (plist-get assembly :issues)
                  attached (plist-get assembly :attached))
            (when issues (signal 'benedict-workspace-error (nreverse issues)))
            ;; Reinsert after every candidate hook, at final depth.  Keep the
            ;; old gate while the note passes through persistence observers.
            (benedict-workspace--attach-runtime
             session root old-issues (benedict-workspace-unknown-tool-calls workspace))
            (benedict-project-attach-instructions session root)
            (benedict-session-note session "Repaired project session configuration"
                                   (list :benedict-workspace config))
            (setf (benedict-workspace-root workspace) root
                  (benedict-workspace-configuration workspace) config
                  (benedict-workspace-issues workspace) nil)
            (benedict-workspace--attach-runtime
             session root nil (benedict-workspace-unknown-tool-calls workspace))
            (benedict-session-put session :benedict-workspace workspace)
            workspace)
        (error
         (benedict-workspace--cleanup-extensions session root attached)
         (setf (benedict-session-model session) old-model
               (benedict-session-tool-selection session) old-tools
               (benedict-session-system-prompt session) old-prompt
               (benedict-session-hooks session) old-hooks
               (benedict-session-terminal-hooks session) old-terminal-hooks
               (benedict-session-properties session) old-properties
               (benedict-workspace-root workspace) old-root
               (benedict-workspace-configuration workspace) old-config
               (benedict-workspace-issues workspace) old-issues)
         (unless (equal (benedict-session-head session) old-head)
           (benedict-session-fork session old-head))
         (signal (car error) (cdr error)))))))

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
                                     t "\\.\\(?:eld\\|pages\\)\\'" t)))
      (condition-case nil
          (let* ((transcript (if (string-suffix-p ".pages" file)
                                 (benedict-store-load (file-name-base file) :directory directory)
                               (benedict-store-load-file file)))
                 (session (benedict-session-create :transcript transcript))
                 (config (when-let* ((candidate
                                      (benedict-workspace-configuration-for-session
                                       session)))
                           (benedict-workspace--validate-config candidate)))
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
