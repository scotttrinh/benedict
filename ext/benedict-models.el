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
(require 'benedict-log)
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

(defconst benedict-models--record-size (length (benedict-model-create))
  "Size of a complete `benedict-model' record in this Emacs image.")

(defun benedict-models--valid-compat-p (compat)
  "Return non-nil when COMPAT has usable selection flags."
  (let ((size (proper-list-p compat)))
    (and size (cl-evenp size)
         (cl-loop for (key value) on compat by #'cddr
                  always (and (keywordp key)
                              (pcase key
                                (:supports-tools (memq value '(nil t)))
                                ((or :reasoning-controls :output-controls)
                                 (and (proper-list-p value)
                                      (seq-every-p #'symbolp value)))
                                (_ t)))))))

(cl-defun benedict-models--model-problem (model &optional (expected-provider nil check-owner))
  "Return a fixed reason for rejecting MODEL, or nil if it is usable.
When EXPECTED-PROVIDER is supplied, require that MODEL belongs to it."
  (cond
   ((not (and (benedict-model-p model)
              (= (length model) benedict-models--record-size))) 'invalid-record)
   ((let ((id (benedict-model-id model)))
      (not (and (stringp id) (not (string-blank-p id))
                (equal-including-properties id (substring-no-properties id))))) 'invalid-id)
   ((let ((provider (benedict-model-provider model)))
      (not (and provider (symbolp provider)
                (let ((name (symbol-name provider)))
                  (and (not (string-blank-p name)) (not (string-search "/" name))
                       (eq provider (intern-soft name)))))))
    'invalid-provider)
   ((and check-owner (not (eq expected-provider (benedict-model-provider model))))
    'invalid-owner)
   ((let ((api (benedict-model-api model)))
      (not (and api (symbolp api) (not (string-blank-p (symbol-name api)))))) 'invalid-api)
   ((let ((window (benedict-model-context-window model)))
      (not (or (null window) (and (integerp window) (> window 0))))) 'invalid-context)
   ((let ((limit (benedict-model-max-tokens model)))
      (not (or (null limit) (and (integerp limit) (> limit 0))))) 'invalid-max-tokens)
   ((let ((modalities (benedict-model-input-modalities model)))
      (not (and (proper-list-p modalities) (seq-every-p #'symbolp modalities)))) 'invalid-modalities)
   ((not (benedict-models--valid-compat-p (benedict-model-compat model))) 'invalid-capabilities)))

(defun benedict-models-catalog (&optional force)
  "Return usable registered provider models, sorted by durable name.
When FORCE is non-nil, ask each provider to refresh.  Skip malformed results,
keeping the first usable record per provider and model id.  A callback
signaling `benedict-provider-error' does not discard other providers' models."
  (let (models rejected)
    (dolist (provider (benedict-provider-list))
      (let ((owner (benedict-provider-id provider))
            (rows (condition-case nil
                      (benedict-provider-models provider force)
                    (benedict-provider-error
                     (cl-incf (alist-get 'provider-error rejected 0))
                     nil))))
        (if (not (proper-list-p rows))
            (cl-incf (alist-get 'invalid-catalog rejected 0))
          (let ((seen (make-hash-table :test #'equal)))
            (dolist (model rows)
              (let ((problem (or (benedict-models--model-problem model owner)
                                 (and (gethash (benedict-model-id model) seen) 'duplicate-id))))
                (if problem
                    (cl-incf (alist-get problem rejected 0))
                  (puthash (benedict-model-id model) t seen)
                  (push model models))))))))
    (dolist (entry rejected)
      (benedict-log-warn "Benedict model catalog: ignored %d item(s): %s"
        (cdr entry) (car entry)))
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
  "Read and return an offered model using catalog completion.
PROMPT defaults to \"Model: \".  INITIAL is a provider-prefixed default.
When FORCE is non-nil, refresh provider catalogs first.  Signal `user-error'
if there are no providers, no usable models, or no offered choice was selected."
  (unless (benedict-provider-list)
    (user-error "No Benedict provider is registered.  Install and require benedict-vercel, or load another provider"))
  (let ((table (benedict-models-completion-table force)))
    (unless table
      (user-error "No usable Benedict models.  Try a catalog refresh or check your provider configuration"))
    (let ((choice (completing-read (or prompt "Model: ") table nil t nil nil initial)))
      (or (cdr (assoc choice table))
          (user-error "Choose one of the available Benedict models")))))

(defun benedict-models-current (session)
  "Return SESSION's current model and most recent usage as a plist."
  (let* ((entry (seq-find #'benedict-entry-assistant-p
                          (reverse (benedict-session-path session))))
         (model (benedict-session-model session)))
    (list :model model :spec (and model (benedict-models-spec model))
          :usage (and entry (benedict-entry-meta-get entry :usage)))))

(defun benedict-models--validate-selection (session model spec)
  "Return MODEL if valid for SESSION and consistent with string SPEC.
Signal `benedict-models-error' for invalid metadata or identity, or
`benedict-models-incompatible' for unsupported capabilities."
  (when-let* ((problem (or (benedict-models--model-problem model)
                           (and (stringp spec) (not (equal spec (benedict-models-spec model)))
                                'invalid-owner))))
    (signal 'benedict-models-error (list (format "Invalid model selection: %s" problem))))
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
active, `benedict-models-error' for invalid metadata or identity, and
`benedict-models-incompatible' for unsupported capabilities."
  (unless (and (eq (benedict-session-state session) 'idle)
               (null (benedict-session-run session)))
    (user-error "Cannot switch models while the Benedict session is active"))
  (let* ((epoch (benedict-session-terminal-epoch session))
         (resolved (benedict-models--validate-selection
                    session (benedict-model-resolve model) model))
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
