;;; benedict-workspace.el --- Durable project session assembly  -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Scott Trinh
;; Author: Scott Trinh <scott@scotttrinh.com>
;; Version: 0.1.0
;; Package-Requires: ((emacs "29.1") (benedict "0.1.0") (benedict-compact "0.1.0") (benedict-project "0.1.0") (benedict-recovery "0.1.0") (benedict-retry "0.1.0") (benedict-store "0.1.0"))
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
(require 'benedict-compact)
(require 'benedict-provider)
(require 'benedict-tool)
(require 'benedict-project)
(require 'benedict-recovery)
(require 'benedict-retry)
(require 'benedict-store)

(define-error 'benedict-workspace-error "Benedict workspace error" 'benedict-error)
(define-error 'benedict-workspace-closed
  "Benedict workspace is closed" 'benedict-workspace-error)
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
  (unknown-tool-calls nil :documentation "Unanswered calls reported conservatively.")
  (unknown-operations nil :documentation "Unresolved approval and process identities; no live state is restored.")
  (closed nil :documentation "Non-nil once the workspace has been retired.")
  (key nil :documentation "Canonical store directory and session ID identifying this workspace.")
  (attached nil :documentation "Extension configurations attached to this workspace."))

(defvar benedict-workspace--live (make-hash-table :test #'equal)
  "Live workspaces indexed by canonical store directory and session ID.")

(defun benedict-workspace--key (directory session-id)
  "Return the canonical live registry key for DIRECTORY and SESSION-ID."
  (cons (directory-file-name
         (benedict-store--private-directory
          (or directory (benedict-store--directory)))) session-id))

(defun benedict-workspace--register (workspace store attached)
  "Register WORKSPACE using STORE and its ATTACHED extensions."
  (let ((key (benedict-workspace--key
              (file-name-directory (directory-file-name (benedict-store-file store)))
              (benedict-session-id (benedict-workspace-session workspace)))))
    (setf (benedict-workspace-key workspace) key
          (benedict-workspace-attached workspace) attached)
    (puthash key workspace benedict-workspace--live)
    workspace))

(defun benedict-workspace--abandon (session store root attached hooks terminal-hooks properties)
  "Unwind an incomplete SESSION and STORE, including ATTACHED extensions at ROOT."
  (unwind-protect
      (when session
        (unwind-protect
            (benedict-workspace--cleanup-extensions session root attached)
          (unwind-protect
              (benedict-store-detach session)
            (setf (benedict-session-hooks session) hooks
                  (benedict-session-terminal-hooks session) terminal-hooks
                  (benedict-session-properties session) properties))))
    (when (eq (benedict-store-state store) 'active)
      (unwind-protect
          (condition-case nil
              (benedict-store-close store)
            ((error quit) nil))
        (when (eq (benedict-store-state store) 'active)
          (setf (benedict-store-state store) 'failed))))))

(defun benedict-workspace-close (workspace)
  "Seal and detach idle WORKSPACE, mutating it and returning WORKSPACE.
A pending automatic retry is cancelled before sealing, even if sealing fails.
A retired session cannot dispatch again.  A stale or already closed workspace
is unchanged.  Signal
`benedict-workspace-error' if its session is busy; propagate store errors if
sealing fails.  Buffer death does not close a workspace."
  (let* ((key (benedict-workspace-key workspace))
         (session (benedict-workspace-session workspace)))
    (when (eq workspace (gethash key benedict-workspace--live))
      (unless (and (eq (benedict-session-state session) 'idle)
                   (null (benedict-session-run session)))
        (signal 'benedict-workspace-error (list "Workspace is busy" workspace)))
      (benedict-retry-cancel session)
      (let ((store (benedict-store-for-session session)))
        (unwind-protect
            (benedict-store-close store (benedict-session-head session))
          (unless (eq (benedict-store-state store) 'active)
            (setf (benedict-workspace-closed workspace) t)
            (unwind-protect
                (benedict-workspace--cleanup-extensions
                 session (benedict-workspace-root workspace)
                 (benedict-workspace-attached workspace))
              (setf (benedict-workspace-attached workspace) nil)
              (unwind-protect
                  (benedict-store-detach session)
                (when (eq workspace (gethash key benedict-workspace--live))
                  (remhash key benedict-workspace--live)))))))))
  workspace)

(cl-defstruct (benedict-workspace-summary (:constructor benedict-workspace-summary--make)
                                          (:copier nil))
  "Read-only metadata for one stored workspace."
  (session-id nil :documentation "Stored session id.")
  (root nil :documentation "Configured project root.")
  (modified nil :documentation "Log modification time as an Emacs time value.")
  (head nil :documentation "Active transcript head id.")
  (configuration nil :documentation "Latest active workspace configuration.")
  (tips nil :documentation "Matching maximal `benedict-store-tip' choices for this conversation."))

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

(defun benedict-workspace--configuration-from-history (transcript &optional head)
  "Return the latest workspace configuration in validated TRANSCRIPT at HEAD.
TRANSCRIPT must have been validated by the store.  Summary source history is
visited before the summary so compacting a configuration does not lose it."
  (let (configuration)
    (dolist (entry (benedict-compact--source-path transcript head))
      (when-let* ((config (benedict-entry-meta-get entry :benedict-workspace)))
        (setq configuration config)))
    (copy-tree configuration)))

(defun benedict-workspace-configuration-for-session (session)
  "Return SESSION's latest active durable workspace configuration, or nil.
For stored sessions, reconstruct it from validated summary source history.
Signal `benedict-store-error' for damaged published history."
  (let ((store (and (benedict-compact-summary-candidate-p session)
                    (benedict-store-for-session session))))
    (if (and (benedict-store-p store)
             (eq (benedict-store-transcript store) (benedict-session-transcript session)))
        (benedict-workspace--configuration-from-history
         (benedict-store-validated-transcript store) (benedict-session-head session))
      (when-let* ((entry (car (last (seq-filter
                                     (lambda (candidate)
                                       (benedict-entry-meta-get candidate :benedict-workspace))
                                     (benedict-session-path session))))))
        (copy-tree (benedict-entry-meta-get entry :benedict-workspace))))))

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
entries.  On failure or nonlocal exit, cleanup and session hook/property
rollback run before returning an issue or propagating the exit."
  (let ((saved-hooks (copy-tree (benedict-session-hooks session)))
        (saved-terminal-hooks (copy-tree (benedict-session-terminal-hooks session)))
        (saved-properties (copy-tree (benedict-session-properties session)))
        attached failure completed)
    (unwind-protect
        (progn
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
          (setq completed t))
      (unless (and completed (null failure))
        (unwind-protect
            (benedict-workspace--cleanup-extensions
             session (plist-get config :root) (reverse attached))
          (setf (benedict-session-hooks session) saved-hooks
                (benedict-session-terminal-hooks session) saved-terminal-hooks
                (benedict-session-properties session) saved-properties))))
    (when failure
      (push (benedict-workspace--issue
             'extension (car failure)
             (format "Extension %s could not attach: %s"
                     (car failure) (error-message-string (cdr failure)))
             'disable-extension 'replace-extension 'browse-history)
            issues))
    (list :issues issues :attached (and (null failure) (nreverse attached)))))

(defun benedict-workspace--cleanup-extensions (session root extensions)
  "Detach EXTENSIONS from SESSION at ROOT in reverse configuration order.
Attempt every callback, including when one exits nonlocally.  Ignore errors
and quits from individual cleanup callbacks."
  (let ((remaining (reverse extensions)))
    (cl-labels ((run-next ()
                  (when remaining
                    (let* ((extension (pop remaining))
                           (descriptor
                            (alist-get (car extension) benedict-workspace-extension-assemblers
                                       nil nil #'eq))
                           (cleanup (and descriptor
                                         (benedict-workspace-extension-detach descriptor))))
                      (unwind-protect
                          (when cleanup
                            (condition-case nil
                                (benedict-project-with-root root
                                  (funcall cleanup session root (cdr extension)))
                              ((error quit) nil)))
                        (run-next))))))
      (run-next))))

(defun benedict-workspace--prepare-request (request next fail)
  "Gate and root-bind workspace REQUEST before calling NEXT or FAIL."
  (let ((issues (benedict-session-get benedict-current-session
                                      :benedict-recovery-issues))
        (workspace (benedict-session-get benedict-current-session :benedict-workspace))
        (root (benedict-session-get benedict-current-session :benedict-project-root)))
    (cond
     ((and workspace (benedict-workspace-closed workspace))
      (funcall fail (list 'benedict-workspace-closed "Workspace is closed")))
     (issues
      (funcall fail
               (cons 'benedict-workspace-recovery-required
                     (mapcar (lambda (issue) (plist-get issue :message)) issues))))
     ((not (benedict-workspace--published-head-p benedict-current-session))
      (condition-case condition
          (benedict-workspace--verify-publication benedict-current-session)
        (error (funcall fail condition))))
     (t (benedict-project-with-root root (funcall next request)))))
  nil)

(defun benedict-workspace--published-head-p (session)
  "Return non-nil when SESSION's active head is published by a live writer."
  (let ((store (benedict-store-for-session session)))
    (and store (eq (benedict-store-state store) 'active)
         (equal (benedict-store-last-id store) (benedict-session-head session)))))

(defun benedict-workspace--verify-publication (session &optional entry)
  "Retire an uncertain SESSION writer and signal `benedict-store-error'.
When ENTRY is supplied, it must also remain on the published active path."
  (unless (and (benedict-workspace--published-head-p session)
               (or (null entry) (memq entry (benedict-session-path session))))
    (let ((store (benedict-store-for-session session)))
      (when (and store (eq (benedict-store-state store) 'active))
        (setf (benedict-store-state store) 'failed)))
    (signal 'benedict-store-error (list "Workspace publication is uncertain; reload"))))

(defun benedict-workspace--guard-intent (session _invocation)
  "Signal `benedict-store-error' unless SESSION published its original intent."
  (let* ((run (benedict-session-run session))
         (entry (and run (benedict-run-assistant-entry run)))
         (intent (and run (benedict-run-tool-intent run))))
    (benedict-workspace--verify-publication session)
    (unless (and entry intent
                 (equal (benedict-entry-id entry) (plist-get intent :entry-id))
                 (memq entry (benedict-session-path session))
                 (seq-some (lambda (call)
                             (and (equal (plist-get call :id) (plist-get intent :id))
                                  (eq (plist-get call :name) (plist-get intent :name))))
                           (benedict-entry-tool-calls entry)))
      (signal 'benedict-store-error (list "Tool intent is not on the published path")))))

(defun benedict-workspace--dispatch-in-root (invocation next)
  "Dispatch INVOCATION through NEXT with the workspace root as cwd."
  (benedict-workspace--guard-intent benedict-current-session invocation)
  (benedict-project-with-root
      (benedict-session-get benedict-current-session :benedict-project-root)
    (funcall next invocation)))

(defun benedict-workspace--attach-runtime (session root issues unknown)
  "Attach ROOT, ISSUES, UNKNOWN recovery state and operation hooks to SESSION."
  (benedict-session-put session :benedict-project-root root)
  (benedict-session-put session :benedict-recovery-issues issues)
  (benedict-session-put session :benedict-unknown-tool-calls unknown)
  (benedict-session-put session :benedict-recovery-journal #'benedict-workspace--verify-publication)
  (benedict-session-put session :benedict-workspace nil)
  (benedict-session-add-hook session 'benedict-request-prepare-functions
                             #'benedict-workspace--prepare-request most-positive-fixnum)
  (benedict-session-add-hook session 'benedict-tool-dispatch-functions
                             #'benedict-workspace--dispatch-in-root most-positive-fixnum)
  (benedict-session-set-terminal-hook session 'benedict-tool-execution-guard-functions
                                      #'benedict-workspace--guard-intent)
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
    (let ((store (benedict-store-create)) session attached completed
          hooks terminal-hooks properties)
      (unwind-protect
          (progn
            (setq session (benedict-session-create
                           :transcript (benedict-store-transcript store)
                           :model (car resolved) :tools (cadr resolved)
                           :system-prompt system-prompt)
                  hooks (copy-tree (benedict-session-hooks session))
                  terminal-hooks (copy-tree (benedict-session-terminal-hooks session))
                  properties (copy-tree (benedict-session-properties session)))
            (benedict-store-install)
            (benedict-store-attach session store)
            (benedict-session-put session :benedict-recovery-journal
                                  #'benedict-workspace--verify-publication)
            (let ((entry (benedict-session-note session "Project session configuration"
                                               (list :benedict-workspace config))))
              (benedict-workspace--verify-publication session entry))
            (let ((assembly (benedict-workspace--assemble-extensions session config nil)))
              (setq issues (plist-get assembly :issues)
                    attached (plist-get assembly :attached)))
            (when issues (signal 'benedict-workspace-error issues))
            (benedict-workspace--attach-runtime session root nil nil)
            (benedict-project-attach-instructions session root)
            (let ((workspace (benedict-workspace--make
                              :session session :root root :configuration config
                              :issues nil :unknown-tool-calls nil)))
              (benedict-session-put session :benedict-workspace workspace)
              (benedict-workspace--register workspace store attached)
              (setq completed t)
              workspace))
        (unless completed
          (benedict-workspace--abandon session store root attached
                                      hooks terminal-hooks properties))))))

(cl-defun benedict-workspace-resume (session-id &key directory tip)
  "Return the live workspace for SESSION-ID, or reconstruct its page history.
DIRECTORY selects the store directory, not the recorded project root.  Live
workspaces take precedence over TIP and snapshot discovery.  Otherwise TIP
selects a position; without it require one sealed tip with no unresolved calls,
approvals, or processes, or signal `benedict-workspace-choice-required' with
the snapshot tips as data.  Missing roots, models, profiles, and extensions
become actionable issues.  Recorded forms are never evaluated, unknown calls
are not replayed, and project changes remain shared across histories.  Signal `benedict-workspace-config-error' when
no supported configuration exists, and propagate store conditions for invalid
histories."
  (or (gethash (benedict-workspace--key directory session-id) benedict-workspace--live)
      (let* ((tips (benedict-store-snapshot-tips
                    (benedict-store-snapshot session-id :directory directory)))
             (tip (or tip
                      (if (and (= (length tips) 1)
                               (benedict-store-tip-sealed (car tips))
                               (let* ((history (benedict-store-load
                                                session-id :directory directory
                                                :tip (car tips)))
                                      (session (benedict-session-create :transcript history)))
                                 (and (null (benedict-recovery-unknown-tool-calls session))
                                      (null (benedict-recovery-unknown-operations session)))))
                          (car tips)
                        (signal 'benedict-workspace-choice-required (list tips)))))
             (transcript (benedict-store-load session-id :directory directory :tip tip))
             (config (benedict-workspace--validate-config
                      (or (benedict-workspace--configuration-from-history transcript)
                          (signal 'benedict-workspace-config-error
                                  (list "No workspace configuration" session-id)))))
             (resolved (benedict-workspace--resolve config))
             (issues (nth 2 resolved))
             (root (plist-get config :root))
             (store (benedict-store-continue tip))
             session attached completed hooks terminal-hooks properties)
        (unwind-protect
            (progn
              (setq session (benedict-session-create
                             :transcript (benedict-store-transcript store)
                             :model (car resolved) :tools (cadr resolved)
                             :system-prompt (plist-get config :system-prompt))
                    hooks (copy-tree (benedict-session-hooks session))
                    terminal-hooks (copy-tree (benedict-session-terminal-hooks session))
                    properties (copy-tree (benedict-session-properties session)))
              (unless (file-directory-p root)
                (push (benedict-workspace--issue
                       'root root (format "Project root no longer exists: %s" root)
                       'choose-root 'browse-history) issues))
              (benedict-store-install)
              (benedict-store-attach session store)
              (benedict-session-put session :benedict-recovery-journal
                                    #'benedict-workspace--verify-publication)
              (unless issues
                (let ((assembly (benedict-workspace--assemble-extensions session config issues)))
                  (setq issues (plist-get assembly :issues)
                        attached (plist-get assembly :attached))))
              (let ((unknown (benedict-recovery-unknown-tool-calls session))
                    (operations (benedict-recovery-unknown-operations session)))
                (setq issues (nreverse issues))
                (benedict-workspace--attach-runtime session root issues unknown)
                (benedict-session-put session :benedict-unknown-operations operations)
                (unless issues (benedict-project-attach-instructions session root))
                (let ((workspace (benedict-workspace--make
                                  :session session :root root :configuration config
                                  :issues issues :unknown-tool-calls unknown
                                  :unknown-operations operations)))
                  (benedict-session-put session :benedict-workspace workspace)
                  (benedict-workspace--register workspace store attached)
                  (setq completed t)
                  workspace)))
          (unless completed
            (benedict-workspace--abandon session store root attached
                                        hooks terminal-hooks properties))))))

(defun benedict-workspace-repair (workspace &rest replacements)
  "Mutate WORKSPACE using durable REPLACEMENTS and return WORKSPACE.

REPLACEMENTS is a plist accepting `:root', `:model', `:tool-profile',
`:system-prompt', and `:extensions'.  Omitted fields keep their recorded
values; supplying an empty extension list removes every configured extension.
The candidate is fully
validated and resolved before any assembler runs.  On success, mutate the
workspace and its session, persist the repaired versioned configuration as a
new note on the active branch, and lift the submission gate.  Signal
`benedict-workspace-closed' when WORKSPACE has been retired, or
`benedict-workspace-recovery-required' when it has no active recovery issues.
Signal `benedict-store-error' before assembly if its writer is retired or
uncertain; reload a selected snapshot instead.  Signal `benedict-workspace-error'
when reconstruction is not successful."
  (when (benedict-workspace-closed workspace)
    (signal 'benedict-workspace-closed (list "Workspace is closed")))
  (unless (benedict-workspace-issues workspace)
    (signal 'benedict-workspace-recovery-required
            (list "Workspace has no active recovery issues")))
  (benedict-workspace--verify-publication (benedict-workspace-session workspace))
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
           (old-attached (benedict-workspace-attached workspace))
           attached completed)
      (unless (file-directory-p root)
        (push (benedict-workspace--issue
               'root root (format "Project root does not exist: %s" root)
               'choose-root 'browse-history)
              issues))
      (when issues (signal 'benedict-workspace-error (nreverse issues)))
      (unwind-protect
          (progn
            (setf (benedict-session-model session) (car resolved)
                  (benedict-session-tool-selection session) (cadr resolved)
                  (benedict-session-system-prompt session) (plist-get config :system-prompt))
            (benedict-session-put session :benedict-project-root root)
            (let ((assembly (benedict-workspace--assemble-extensions session config nil)))
              (setq issues (plist-get assembly :issues)
                    attached (plist-get assembly :attached)))
            (when issues (signal 'benedict-workspace-error (nreverse issues)))
            (benedict-workspace--attach-runtime
             session root old-issues (benedict-workspace-unknown-tool-calls workspace))
            (benedict-project-attach-instructions session root)
            (let ((entry (benedict-session-note
                          session "Repaired project session configuration"
                          (list :benedict-workspace config))))
              (benedict-workspace--verify-publication session entry))
            (setf (benedict-workspace-root workspace) root
                  (benedict-workspace-configuration workspace) config
                  (benedict-workspace-issues workspace) nil
                  (benedict-workspace-attached workspace) attached)
            (benedict-workspace--attach-runtime
             session root nil (benedict-workspace-unknown-tool-calls workspace))
            (benedict-session-put session :benedict-workspace workspace)
            (setq completed t)
            workspace)
        (unless completed
          (unwind-protect
              (benedict-workspace--cleanup-extensions session root attached)
            (setf (benedict-session-model session) old-model
                  (benedict-session-tool-selection session) old-tools
                  (benedict-session-system-prompt session) old-prompt
                  (benedict-session-hooks session) old-hooks
                  (benedict-session-terminal-hooks session) old-terminal-hooks
                  (benedict-session-properties session) old-properties
                  (benedict-workspace-root workspace) old-root
                  (benedict-workspace-configuration workspace) old-config
                  (benedict-workspace-issues workspace) old-issues
                  (benedict-workspace-attached workspace) old-attached)
            (unless (equal (benedict-session-head session) old-head)
              (let ((store (benedict-store-for-session session)))
                (if (and store (eq (benedict-store-state store) 'active))
                    (condition-case nil
                        (benedict-session-fork session old-head)
                      ((error quit)
                       (benedict-transcript-fork (benedict-session-transcript session) old-head)))
                  (benedict-transcript-fork (benedict-session-transcript session) old-head))))))))))

(defun benedict-workspace-ready-p (workspace)
  "Return non-nil when WORKSPACE has a model, no issues, and a writable head.
A failed or uncertain writer is not ready; reopen from a snapshot to continue."
  (and (not (benedict-workspace-closed workspace))
       (null (benedict-workspace-issues workspace))
       (benedict-workspace--published-head-p (benedict-workspace-session workspace))
       (benedict-session-model (benedict-workspace-session workspace)) t))

(defun benedict-workspace-list (&optional root directory)
  "Return one summary per stored conversation, newest first.

Each summary contains matching maximal tips in its `tips' slot.  ROOT filters
by the configuration on each tip, not the conversation as a whole.  The other
summary fields describe its most recently modified matching tip; recency never
selects a continuation.  DIRECTORY selects the store directory.  Malformed and
unrelated logs are skipped so one damaged history does not hide the rest."
  (let ((wanted (and root (file-name-as-directory (expand-file-name root))))
        summaries)
    (dolist (file (when (file-directory-p (or directory (benedict-store--directory)))
                    (directory-files (or directory (benedict-store--directory))
                                     t "\\.pages\\'" t)))
      (condition-case nil
          (let ((id (file-name-base file)) matches)
            (dolist (tip (benedict-store-snapshot-tips
                          (benedict-store-snapshot id :directory directory)))
              (condition-case nil
                  (let* ((transcript (benedict-store-load id :directory directory :tip tip))
                         (config (when-let* ((candidate (benedict-workspace--configuration-from-history
                                                        transcript)))
                                   (benedict-workspace--validate-config candidate)))
                         (root (plist-get config :root)))
                    (when (and config (or (null wanted) (equal wanted root)))
                      (push (list tip config (benedict-store-tip-time tip)) matches)))
                (error nil)))
            (when matches
              (setq matches (sort matches (lambda (a b) (time-less-p (nth 2 b) (nth 2 a)))))
              (let* ((first (car matches)) (tip (car first)) (config (cadr first)))
                (push (benedict-workspace-summary--make
                       :session-id id :root (plist-get config :root)
                       :modified (nth 2 first) :head (benedict-store-tip-head tip)
                       :configuration config :tips (mapcar #'car matches))
                      summaries))))
        (error nil)))
    (sort summaries (lambda (a b) (time-less-p (benedict-workspace-summary-modified b)
                                               (benedict-workspace-summary-modified a))))))

(provide 'benedict-workspace)
;;; benedict-workspace.el ends here
