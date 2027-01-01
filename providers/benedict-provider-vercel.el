;;; benedict-provider-vercel.el --- Vercel AI Gateway provider  -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Scott Trinh

;; Author: Scott Trinh <scott@scotttrinh.com>
;; Keywords: tools, convenience, ai
;; URL: https://github.com/scotttrinh/benedict

;; This file is not part of GNU Emacs.

;;; Commentary:

;; A service, not a protocol.  Vercel AI Gateway speaks the OpenAI Responses
;; API across its whole catalog (SPEC-001 7.4, D1), so this file is a dozen
;; lines of identity plus a catalog function.  The wire adapter lives in
;; `benedict-api-openai-responses'; this file says who the service is, where
;; it is, how to authenticate, and what it offers.
;;
;; The catalog is resolved at runtime with an on-disk cache rather than
;; generated at build time, because Benedict has no build step (P8).  The
;; cache lives at `~/.cache/benedict/models/vercel-ai-gateway.eld' with a
;; 24-hour TTL.  A failed refresh keeps usable cached models, even if stale;
;; when no usable cache exists, a small built-in list keeps resolution offline.
;;
;; Two things the Vercel catalog made concrete (SPEC-001 7.6):
;;
;;   - Catalog rates are per token, as strings; model records are per million.
;;     Conversion happens at parse time, so nothing downstream knows which
;;     unit it is holding.
;;   - Catalog resolution is the one place a blocking request is acceptable,
;;     because `benedict-model-resolve' is synchronous and the transport is
;;     not.  A fresh cache avoids that request unless refresh is forced.

;;; Code:

(require 'cl-lib)
(require 'seq)
(require 'subr-x)
(require 'json)
(require 'xdg)
(require 'benedict-provider)
(require 'benedict-http)
(require 'benedict-log)
(require 'benedict-auth)
(require 'benedict-api-openai-responses)

;;;; Configuration

(defconst benedict-provider-vercel--base-url "https://ai-gateway.vercel.sh/v1"
  "The gateway's API root.")

(defconst benedict-provider-vercel--catalog-ttl 86400
  "Seconds a cached catalog is fresh before it is re-fetched.
24 hours; the catalog changes rarely and the fetch is blocking.")

(defconst benedict-provider-vercel--catalog-timeout 10
  "Seconds to wait for the gateway's model list before falling back.")

;;;; The fallback catalog

;; Known-good model ids with enough metadata to be usable when the network is
;; unavailable.  Pricing is omitted from the fallback; it is a convenience for
;; offline use, not a billing source.

(defconst benedict-provider-vercel--reasoning-controls
  '(provider-default none minimal low medium high xhigh max)
  "Reasoning effort choices exposed by the gateway.")

(defconst benedict-provider-vercel--fallback-models
  (list
   (benedict-model-create
    :id "deepseek/deepseek-v4-flash-0731"
    :name "DeepSeek V4 Flash 0731"
    :provider 'vercel-ai-gateway
    :api 'openai-responses
    :context-window 1000000
    :max-tokens 384000
    :reasoning-p t
    :input-modalities '(text)
    :cost '(:input 0.13 :output 0.26 :cache-read 0.028)
    :compat (list :reasoning-controls benedict-provider-vercel--reasoning-controls))
   (benedict-model-create
    :id "openai/gpt-5"
    :name "GPT-5"
    :provider 'vercel-ai-gateway
    :api 'openai-responses
    :context-window 400000
    :max-tokens 128000
    :reasoning-p t
    :input-modalities '(text image)
    :cost '(:input 1.25 :output 10.0 :cache-read 0.125)
    :compat (list :reasoning-controls benedict-provider-vercel--reasoning-controls
                  :output-controls '(low medium high)))
   (benedict-model-create
    :id "anthropic/claude-sonnet-4.5"
    :name "Claude Sonnet 4.5"
    :provider 'vercel-ai-gateway
    :api 'openai-responses
    :context-window 1000000
    :max-tokens 64000
    :reasoning-p t
    :input-modalities '(text image)
    :compat (list :reasoning-controls benedict-provider-vercel--reasoning-controls))
   (benedict-model-create
    :id "alibaba/qwen3-coder"
    :name "Qwen3 Coder 480B A35B Instruct"
    :provider 'vercel-ai-gateway
    :api 'openai-responses
    :context-window 262144
    :max-tokens 65536
    :input-modalities '(text)))
  "Models used when the catalog cannot be fetched or read.")

;;;; Catalog record validation

(defconst benedict-provider-vercel--model-size (length (benedict-model-create))
  "Size of a complete `benedict-model' record in this Emacs image.")

(defconst benedict-provider-vercel--modalities
  '(("text" . text) ("image" . image) ("pdf" . pdf))
  "Gateway input modalities understood by the catalog adapter.")

(defconst benedict-provider-vercel--price-fields
  '(("input" . :input) ("output" . :output)
    ("input_cache_read" . :cache-read) ("input_cache_write" . :cache-write))
  "Gateway pricing fields and their model metadata keys.")

(defun benedict-provider-vercel--plain-text-p (value)
  "Return non-nil if VALUE is a string without text properties."
  (and (stringp value)
       (equal-including-properties value (substring-no-properties value))))

(defun benedict-provider-vercel--optional-limit-p (value)
  "Return non-nil if VALUE is absent or a positive integer token limit."
  (or (null value) (and (integerp value) (> value 0))))

(defun benedict-provider-vercel--finite-rate-p (value)
  "Return non-nil if VALUE is a finite, nonnegative rate."
  (and (numberp value) (<= 0 value) (< value 1.0e+INF)))

(defun benedict-provider-vercel--plist-p (value)
  "Return non-nil if VALUE is a finite, even-length list with keyword keys."
  (let ((size (proper-list-p value)))
    (and size (cl-evenp size)
         (cl-loop for (key _) on value by #'cddr always (keywordp key)))))

(defun benedict-provider-vercel--compat-p (compat)
  "Return non-nil if COMPAT has valid catalog capability declarations."
  (and (benedict-provider-vercel--plist-p compat)
       (cl-loop for (key value) on compat by #'cddr
                always (pcase key
                         (:supports-tools (memq value '(nil t)))
                         ((or :reasoning-controls :output-controls)
                          (and (proper-list-p value)
                               (seq-every-p #'symbolp value)))
                         (_ nil)))))

(defun benedict-provider-vercel--model-compat (id reasoning-p compat)
  "Return COMPAT with control declarations derived from ID and REASONING-P."
  (append (cl-loop for (key value) on compat by #'cddr
                   unless (memq key '(:reasoning-controls :output-controls))
                   append (list key value))
          (when reasoning-p
            (list :reasoning-controls benedict-provider-vercel--reasoning-controls))
          (when (and (stringp id) (string-prefix-p "openai/gpt-5" id))
            '(:output-controls (low medium high)))))

(defun benedict-provider-vercel--model-problem (model)
  "Return a fixed reason for rejecting MODEL, or nil if it is usable."
  (cond
   ((not (and (benedict-model-p model)
              (= (length model) benedict-provider-vercel--model-size))) 'invalid-record)
   ((not (and (eq (benedict-model-provider model) 'vercel-ai-gateway)
              (eq (benedict-model-api model) 'openai-responses))) 'invalid-origin)
   ((not (and (benedict-provider-vercel--plain-text-p (benedict-model-id model))
              (not (string-blank-p (benedict-model-id model))))) 'invalid-id)
   ((not (or (null (benedict-model-name model))
             (benedict-provider-vercel--plain-text-p (benedict-model-name model)))) 'invalid-name)
   ((not (benedict-provider-vercel--optional-limit-p (benedict-model-context-window model)))
    'invalid-context)
   ((not (benedict-provider-vercel--optional-limit-p (benedict-model-max-tokens model)))
    'invalid-max-tokens)
   ((not (memq (benedict-model-reasoning-p model) '(nil t))) 'invalid-reasoning)
   ((let ((modalities (benedict-model-input-modalities model)))
      (not (and (proper-list-p modalities)
                (seq-every-p (lambda (kind)
                               (rassq kind benedict-provider-vercel--modalities))
                             modalities)))) 'invalid-modalities)
   ((let ((cost (benedict-model-cost model)))
      (not (and (benedict-provider-vercel--plist-p cost)
                (cl-loop for (key rate) on cost by #'cddr
                         always (and (rassq key benedict-provider-vercel--price-fields)
                                     (benedict-provider-vercel--finite-rate-p rate))))))
    'invalid-pricing)
   ((not (benedict-provider-vercel--compat-p (benedict-model-compat model)))
    'invalid-capabilities)
   ((benedict-model-meta model) 'invalid-record)))

(defun benedict-provider-vercel--decode-cached-model (model)
  "Mutate MODEL's controls after validation, or return its rejection reason."
  (or (benedict-provider-vercel--model-problem model)
      (progn
        (setf (benedict-model-compat model)
              (benedict-provider-vercel--model-compat
               (benedict-model-id model) (benedict-model-reasoning-p model)
               (benedict-model-compat model)))
        model)))

(defun benedict-provider-vercel--usable-models (rows decode source)
  "Decode ROWS, retaining the first usable model of each id.
DECODE returns a model, nil to skip, or a fixed reason symbol.  Log
counts by reason and SOURCE without printing any raw row data."
  (let ((seen (make-hash-table :test #'equal)) models rejected)
    (seq-doseq (row rows)
      (let ((result (funcall decode row)))
        (when (benedict-model-p result)
          (let ((id (benedict-model-id result)))
            (if (gethash id seen)
                (setq result 'duplicate-id)
              (puthash id t seen)
              (push result models)
              (setq result nil))))
        (when result
          (cl-incf (alist-get result rejected 0)))))
    (dolist (entry rejected)
      (benedict-log-warn "Vercel catalog: ignored %d %s row(s): %s"
        (cdr entry) source (car entry)))
    (nreverse models)))

;;;; Cache

(defun benedict-provider-vercel--cache-file ()
  "Return the current XDG cache path for the gateway catalog."
  (expand-file-name "benedict/models/vercel-ai-gateway.eld" (xdg-cache-home)))

(defun benedict-provider-vercel--read-cache ()
  "Return a validated cache snapshot including stale data, or nil."
  (let ((file (benedict-provider-vercel--cache-file)))
    (when (file-readable-p file)
      (let ((data (condition-case nil
                      (with-temp-buffer
                        (let ((coding-system-for-read 'utf-8-emacs-unix))
                          (insert-file-contents file))
                        ;; The reader can call custom hash tests when decoding tables.
                        ;; Catalog snapshots need records, but never hash tables.
                        (let ((read-circle t)
                              (read-symbol-shorthands '(("hash-table" . "benedict-cache-invalid"))))
                          (condition-case nil (read (current-buffer)) (error nil))))
                    (file-error nil))))
        (if (and (benedict-provider-vercel--plist-p data)
                 (benedict-provider-vercel--finite-rate-p (plist-get data :fetched))
                 (proper-list-p (plist-get data :models)))
            (when-let* ((models
                         (benedict-provider-vercel--usable-models
                          (plist-get data :models)
                          #'benedict-provider-vercel--decode-cached-model
                          'cached)))
              (list :fetched (plist-get data :fetched) :models models))
          (benedict-log-warn "Vercel catalog: ignored invalid cache snapshot; refreshing")
          nil)))))

(defun benedict-provider-vercel--write-cache (models)
  "Publish MODELS as a complete cache snapshot; ignore filesystem failures."
  (let* ((file (benedict-provider-vercel--cache-file))
         (directory (file-name-directory file))
         temporary)
    (unwind-protect
        (condition-case nil
            (progn
              (make-directory directory t)
              (setq temporary (make-temp-file (expand-file-name ".vercel-models-" directory)))
              (with-temp-buffer
                (let ((coding-system-for-write 'utf-8-emacs-unix)
                      (print-length nil)
                      (print-level nil)
                      (print-circle t))
                  (prin1 (list :fetched (float-time) :models models) (current-buffer))
                  (write-region (point-min) (point-max) temporary nil 'silent)))
              (rename-file temporary file t)
              (setq temporary nil))
          (file-error nil))
      (when temporary
        (condition-case nil (delete-file temporary) (file-error nil))))))

;;;; Fetching

(defun benedict-provider-vercel--fetch-catalog ()
  "Fetch usable gateway models without resolving credentials."
  (let* ((result (benedict-http-request-sync
                  (concat benedict-provider-vercel--base-url "/models")
                  :method "GET"
                  :timeout benedict-provider-vercel--catalog-timeout))
         (status (plist-get result :status)))
    (if (and (not (plist-member result :error))
             (integerp status) (<= 200 status) (< status 300))
        (benedict-provider-vercel--parse-catalog (plist-get result :body))
      (benedict-log-warn "Vercel catalog: refresh request failed; using available fallback")
      nil)))

(defun benedict-provider-vercel--catalog (&optional force)
  "Return usable gateway models, trying a fetch first if FORCE is non-nil.
Normally a fresh cache avoids a fetch.  If refresh fails or yields no usable
rows, return valid cached models (even when stale), then built-in models."
  (let* ((snapshot (benedict-provider-vercel--read-cache))
         (cached (plist-get snapshot :models))
         (age (and cached (- (float-time) (plist-get snapshot :fetched)))))
    (if (and (not force) age (<= 0 age) (< age benedict-provider-vercel--catalog-ttl))
        cached
      (if-let* ((models (benedict-provider-vercel--fetch-catalog)))
          (progn (benedict-provider-vercel--write-cache models) models)
        (or cached benedict-provider-vercel--fallback-models)))))

;;;; Parsing the catalog

(defun benedict-provider-vercel--parse-catalog (body)
  "Return the usable language models decoded from BODY."
  (let* ((json (and (stringp body)
                    (condition-case nil
                        (json-parse-string body :object-type 'hash-table
                                           :null-object nil :false-object :false)
                      (json-error nil))))
         (rows (and (hash-table-p json) (gethash "data" json))))
    (if (vectorp rows)
        (benedict-provider-vercel--usable-models
         rows #'benedict-provider-vercel--parse-model 'response)
      (benedict-log-warn "Vercel catalog: ignored invalid models response; using available fallback")
      nil)))

(defun benedict-provider-vercel--parse-model (entry)
  "Decode ENTRY to a model, nil for non-language, or a fixed rejection reason."
  (let ((type (and (hash-table-p entry) (gethash "type" entry))))
    (cond
     ((not (and (stringp type) (not (string-blank-p type)))) 'invalid-record)
     ((not (equal type "language")) nil)
     (t
      (let* ((id (gethash "id" entry))
             (tags (gethash "tags" entry))
             (modalities (gethash "modalities" entry))
             (input (and (hash-table-p modalities) (gethash "input" modalities)))
             (cost (benedict-provider-vercel--parse-cost (gethash "pricing" entry))))
        (cond
         ((not (or (null tags) (and (vectorp tags) (seq-every-p #'stringp tags))))
          'invalid-tags)
         ((not (and (or (null modalities) (hash-table-p modalities))
                    (or (null input)
                        (and (vectorp input)
                             (seq-every-p (lambda (kind)
                                            (assoc kind benedict-provider-vercel--modalities))
                                          input))))) 'invalid-modalities)
         ((eq cost 'invalid-pricing) cost)
         (t
          (let* ((reasoning-p (and tags (seq-contains-p tags "reasoning") t))
                 (model (benedict-model-create
                         :id id :name (gethash "name" entry)
                         :provider 'vercel-ai-gateway :api 'openai-responses
                         :context-window (gethash "context_window" entry)
                         :max-tokens (gethash "max_tokens" entry)
                         :reasoning-p reasoning-p
                         :input-modalities
                         (seq-map (lambda (kind)
                                    (cdr (assoc kind benedict-provider-vercel--modalities)))
                                  input)
                         :cost cost
                         :compat (benedict-provider-vercel--model-compat id reasoning-p nil))))
            (or (benedict-provider-vercel--model-problem model) model)))))))))

(defun benedict-provider-vercel--parse-cost (pricing)
  "Convert known PRICING fields from per token to per million.
Return `invalid-pricing' if a declared rate cannot be represented."
  (cond
   ((null pricing) nil)
   ((not (hash-table-p pricing)) 'invalid-pricing)
   (t
    (catch 'invalid-pricing
      (let (cost)
        (dolist (field benedict-provider-vercel--price-fields cost)
          (when-let* ((raw (gethash (car field) pricing)))
            (let ((rate (and (stringp raw)
                             (string-match-p
                              "\\`[0-9]+\\(?:\\.[0-9]+\\)?\\(?:[eE][+-]?[0-9]+\\)?\\'" raw)
                             (* (string-to-number raw) 1000000.0))))
              (unless (benedict-provider-vercel--finite-rate-p rate)
                (throw 'invalid-pricing 'invalid-pricing))
              (setq cost (nconc cost (list (cdr field) rate)))))))))))

;;;; Registration

(benedict-defprovider vercel-ai-gateway
  :name "Vercel AI Gateway"
  :base-url benedict-provider-vercel--base-url
  :api 'openai-responses
  :auth (benedict-auth-env-api-key
         :name "Vercel AI Gateway API key"
         :env '("AI_GATEWAY_API_KEY"))
  :models #'benedict-provider-vercel--catalog)

(provide 'benedict-provider-vercel)

;;; benedict-provider-vercel.el ends here
