;;; benedict-models.el --- Session model selection policy  -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Scott Trinh
;; Author: Scott Trinh <scott@scotttrinh.com>
;; Version: 0.1.0
;; Package-Requires: ((emacs "29.1") (benedict "0.1.0") (benedict-retry "0.1.0") (benedict-workspace "0.1.0"))
;; Keywords: tools, convenience, ai
;; URL: https://github.com/scotttrinh/benedict

;;; Commentary:
;; Catalog discovery, favorites, capability-aware session switching, and
;; provider-declared request controls.  Switching remains extension policy;
;; canonical transcript lowering already belongs to the API layer.

;;; Code:

(require 'cl-lib)
(require 'seq)
(require 'subr-x)
(require 'benedict-message)
(require 'benedict-provider)
(require 'benedict-session)
(require 'benedict-retry)
(require 'benedict-workspace)

(define-error 'benedict-models-error "Benedict model selection error" 'benedict-error)
(define-error 'benedict-models-incompatible
  "Benedict model is incompatible with the session" 'benedict-models-error)
(define-error 'benedict-models-control-unsupported
  "Benedict model does not support the requested control" 'benedict-models-error)

(defgroup benedict-models nil
  "Model selection for Benedict sessions."
  :group 'benedict)

(defcustom benedict-models-favorites nil
  "Preferred provider-prefixed model names offered first during completion.

Missing favorites remain configured but are omitted until available again."
  :type '(repeat string)
  :group 'benedict-models)

(defun benedict-models-spec (model)
  "Return MODEL's durable provider-prefixed name."
  (format "%s/%s" (benedict-model-provider model) (benedict-model-id model)))

(defun benedict-models--validate-model (model)
  "Return MODEL after validating selection-relevant catalog metadata."
  (unless (and (benedict-model-p model)
               (stringp (benedict-model-id model))
               (not (string-empty-p (benedict-model-id model)))
               (symbolp (benedict-model-provider model))
               (symbolp (benedict-model-api model))
               (or (null (benedict-model-context-window model))
                   (and (integerp (benedict-model-context-window model))
                        (> (benedict-model-context-window model) 0)))
               (or (null (benedict-model-max-tokens model))
                   (and (integerp (benedict-model-max-tokens model))
                        (> (benedict-model-max-tokens model) 0)))
               (let ((modalities (benedict-model-input-modalities model)))
                 (and (proper-list-p modalities)
                      (seq-every-p #'symbolp modalities)))
               (let ((compat (benedict-model-compat model)))
                 (and (proper-list-p compat)
                      (cl-evenp (length compat))
                      (or (not (plist-member compat :supports-tools))
                          (memq (plist-get compat :supports-tools) '(nil t)))
                      (seq-every-p
                       (lambda (key)
                         (let ((values (plist-get compat key)))
                           (or (null values)
                               (and (proper-list-p values)
                                    (seq-every-p #'symbolp values)))))
                       '(:reasoning-controls :output-controls)))))
    (signal 'benedict-models-error (list "Invalid model catalog record" model)))
  model)

(defun benedict-models-catalog (&optional force)
  "Return every registered provider model, sorted by durable name.

When FORCE is non-nil, ask each provider to refresh its catalog.  Signal
`benedict-models-error' for malformed capability or context metadata."
  (let (models)
    (dolist (provider (benedict-provider-list))
      (dolist (model (benedict-provider-models provider force))
        (push (benedict-models--validate-model model) models)))
    (sort models (lambda (a b) (string< (benedict-models-spec a)
                                        (benedict-models-spec b))))))

(defun benedict-models-completion-table (&optional force)
  "Return (DISPLAY . MODEL) completion candidates, favorites first.
FORCE has the meaning documented by `benedict-models-catalog'."
  (let* ((pairs (mapcar (lambda (model)
                          (cons (benedict-models-spec model) model))
                        (benedict-models-catalog force)))
         (rank (lambda (pair)
                 (or (seq-position benedict-models-favorites (car pair) #'equal)
                     most-positive-fixnum))))
    (sort pairs (lambda (a b)
                  (let ((ar (funcall rank a)) (br (funcall rank b)))
                    (if (= ar br) (string< (car a) (car b)) (< ar br)))))))

(defun benedict-models-read (&optional prompt initial force)
  "Read and return a model using catalog completion.
PROMPT defaults to \"Model: \".  INITIAL is a provider-prefixed default.
When FORCE is non-nil, refresh provider catalogs first."
  (let* ((table (benedict-models-completion-table force))
         (choice (completing-read (or prompt "Model: ") table nil t nil nil initial)))
    (or (cdr (assoc choice table)) (benedict-model-resolve choice))))

(defun benedict-models-current (session)
  "Return SESSION's current model and most recent usage as a plist."
  (let* ((entry (seq-find #'benedict-entry-assistant-p
                          (reverse (benedict-session-path session))))
         (model (benedict-session-model session)))
    (list :model model :spec (and model (benedict-models-spec model))
          :usage (and entry (benedict-entry-meta-get entry :usage)))))

(defun benedict-models--validate-selection (session model)
  "Return MODEL when its declared capabilities can serve SESSION."
  (benedict-models--validate-model model)
  (when (and (benedict-session-tool-selection session)
             (eq (benedict-model-compat-get model :supports-tools 'unknown) nil))
    (signal 'benedict-models-incompatible
            (list (benedict-models-spec model) "does not support tools")))
  model)

(defun benedict-models--workspace-config (session model)
  "Return SESSION's workspace config updated for MODEL, or nil."
  (when-let* ((config (benedict-workspace-configuration-for-session session)))
    (plist-put config :model (benedict-models-spec model))))

(defun benedict-models--controls-for (session model)
  "Return SESSION controls that MODEL explicitly supports."
  (let ((controls (benedict-models-controls session)) kept)
    (dolist (family '(reasoning output))
      (let* ((value (plist-get controls (intern (format ":%s" family))))
             (key (if (eq family 'reasoning)
                      :reasoning-controls :output-controls)))
        (when (and value (member value (benedict-model-compat-get model key)))
          (setq kept (plist-put kept (intern (format ":%s" family)) value)))))
    kept))

(defun benedict-models-switch (session model)
  "Switch idle SESSION to MODEL, persist it, and return MODEL.

MODEL is a model record or provider-prefixed name.  Cancels a pending automatic
retry before changing the selection.  Appends a non-context transcript note so
the switch remains visible after restart.  Signal `user-error' when SESSION is
active and `benedict-models-incompatible' for unsupported capabilities."
  (unless (and (eq (benedict-session-state session) 'idle)
               (null (benedict-session-run session)))
    (user-error "Cannot switch models while the Benedict session is active"))
  (let* ((epoch (benedict-session-terminal-epoch session))
         (resolved (benedict-models--validate-selection
                    session (benedict-model-resolve model)))
         (old (benedict-session-model session))
         (config (benedict-models--workspace-config session resolved))
         (switch (list :from (and old (benedict-models-spec old))
                       :to (benedict-models-spec resolved))))
    ;; Catalog resolution and capability checks are provider/extension code and
    ;; may reenter the session.  Seal the idle run we validated before making
    ;; any visible or durable change.
    (unless (and (eq (benedict-session-state session) 'idle)
                 (null (benedict-session-run session))
                 (= epoch (benedict-session-terminal-epoch session)))
      (user-error "Cannot switch models while the Benedict session is active"))
    (benedict-retry-cancel session)
    (setf (benedict-session-model session) resolved)
    ;; A setting is meaningful only while the selected model advertises it.
    (benedict-session-put session :benedict-model-controls
                          (benedict-models--controls-for session resolved))
    (when config
      (when-let ((workspace (benedict-session-get session :benedict-workspace)))
        (setf (benedict-workspace-configuration workspace) config)))
    (benedict-session-note
     session
     (format "Switched model from %s to %s"
             (or (plist-get switch :from) "none") (plist-get switch :to))
     (append (when config (list :benedict-workspace config))
             (list :benedict-model-switch switch)))
    resolved))

(defun benedict-models-controls (session)
  "Return a copy of SESSION's provider-supported request controls."
  (copy-tree (benedict-session-get session :benedict-model-controls)))

(defun benedict-models-set-control (session family value)
  "Set SESSION control FAMILY to VALUE and return updated controls.

FAMILY is `reasoning' or `output'.  The model advertises accepted values via
`:reasoning-controls' or `:output-controls' in its effective compatibility
metadata.  Signal `benedict-models-control-unsupported' otherwise."
  (unless (memq family '(reasoning output))
    (signal 'benedict-models-control-unsupported (list family value)))
  (let* ((model (benedict-session-model session))
         (key (if (eq family 'reasoning) :reasoning-controls :output-controls))
         (supported (and model (benedict-model-compat-get model key))))
    (unless (and (proper-list-p supported) (member value supported))
      (signal 'benedict-models-control-unsupported
              (list (and model (benedict-models-spec model)) family value supported)))
    (let ((controls (plist-put (benedict-models-controls session)
                               (intern (format ":%s" family)) value)))
      (benedict-session-put session :benedict-model-controls controls)
      controls)))

(defun benedict-models--request-controls (request _model session)
  "Add SESSION's explicitly supported controls to REQUEST.
MODEL is accepted as the middle hook argument and intentionally unused."
  (let* ((request (copy-sequence request))
         (model (plist-get request :model))
         (controls (and (benedict-model-p model)
                        (benedict-models--controls-for session model))))
    (if controls
        (plist-put request :model-controls controls)
      (cl-remf request :model-controls)
      request)))

(defun benedict-models-attach (session _root _settings)
  "Attach provider-supported request controls to SESSION and return SESSION."
  (benedict-session-set-terminal-hook session 'benedict-request-filter-functions
                                      #'benedict-models--request-controls)
  session)

(defun benedict-models-detach (session _root _settings)
  "Detach model request controls from SESSION and return SESSION."
  (benedict-session-clear-terminal-hook session 'benedict-request-filter-functions
                                        #'benedict-models--request-controls)
  session)

(provide 'benedict-models)
;;; benedict-models.el ends here
