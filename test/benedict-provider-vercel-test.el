;;; benedict-provider-vercel-test.el --- Tests for the Vercel AI Gateway provider  -*- lexical-binding: t; -*-

;;; Commentary:

;; The provider is a catalog over the Responses adapter — a dozen lines of
;; identity plus a catalog function.  The catalog function is where the
;; interesting behavior lives: parsing the gateway's `/v1/models' response,
;; converting per-token pricing to per-million, filtering non-language models,
;; caching to disk, and falling back to a hardcoded list when the network is
;; unavailable.
;;
;; See SPEC-001 7.6 and D21.

;;; Code:

(require 'ert)
(require 'json)
(require 'test-helper)

;;;; Helpers

(defun benedict-provider-vercel-test--fixture-body ()
  "Return the contents of the recorded models fixture as an HTTP result plist."
  (list :status 200
        :headers '(("content-type" . "application/json"))
        :body (benedict-test-fixture-contents "vercel-ai-gateway-models.json")))

(defmacro benedict-provider-vercel-test--with-reply (reply calls &rest body)
  "Evaluate BODY with an isolated cache and REPLY for CALLS catalog requests."
  (declare (indent 2) (debug (form form body)))
  (let ((requests (make-symbol "requests"))
        (auth (make-symbol "auth"))
        (result (make-symbol "result")))
    `(benedict-test-with-clean-registries
       (benedict-test-with-temp-cache
         (setenv "HOME" (xdg-cache-home))
         (setenv "XDG_CONFIG_HOME" (expand-file-name "config" (xdg-cache-home)))
         (setenv "XDG_DATA_HOME" (expand-file-name "data" (xdg-cache-home)))
         (setenv "AI_GATEWAY_API_KEY" nil)
         (let ((,requests nil) (,auth 0) (,result ,reply))
           (cl-letf (((symbol-function 'benedict-http-request-sync)
                      (lambda (url &rest options)
                        (push (list url (plist-get options :method)) ,requests)
                        ,result))
                     ((symbol-function 'benedict-auth-resolve)
                      (lambda (_provider callback)
                        (cl-incf ,auth)
                        (funcall callback nil '(:error "fixture credential unavailable"
                                                :reason missing)))))
             (benedict-test-with-quiet-log ,@body))
           (should (zerop ,auth))
           (should (equal ,requests (make-list ,calls
                                              '("https://ai-gateway.vercel.sh/v1/models"
                                                "GET")))))))))

(defun benedict-provider-vercel-test--models (&optional force)
  "Enumerate the registered Vercel provider, optionally with FORCE."
  (benedict-provider-models (benedict-provider-get 'vercel-ai-gateway) force))

(defun benedict-provider-vercel-test--assert-controls (models)
  "Check reasoning and output controls advertised by MODELS."
  (should (seq-some #'benedict-model-reasoning-p models))
  (should (seq-some (lambda (model) (not (benedict-model-reasoning-p model))) models))
  (dolist (model models)
    (ert-info ((benedict-model-id model))
      (let ((compat (benedict-model-compat model)))
        (if (benedict-model-reasoning-p model)
            (should (equal (plist-get compat :reasoning-controls)
                           '(provider-default none minimal low medium high xhigh max)))
          (should-not (plist-member compat :reasoning-controls)))
        (if (string-prefix-p "openai/gpt-5" (benedict-model-id model))
            (should (equal (plist-get compat :output-controls) '(low medium high)))
          (should-not (plist-member compat :output-controls)))))))

(ert-deftest benedict-provider-vercel-catalog-advertises-controls-by-capability ()
  "Parsed models advertise reasoning controls only when tagged for reasoning."
  (benedict-provider-vercel-test--with-reply (benedict-provider-vercel-test--fixture-body) 1
    (benedict-provider-vercel-test--assert-controls (benedict-provider-vercel-test--models t))))

(ert-deftest benedict-provider-vercel-fallback-advertises-controls-by-capability ()
  "Built-in models advertise controls consistent with their capabilities."
  (benedict-provider-vercel-test--with-reply '(:error "fixture failure") 1
    (benedict-provider-vercel-test--assert-controls (benedict-provider-vercel-test--models t))))

(ert-deftest benedict-provider-vercel-nonreasoning-gpt5-keeps-output-controls ()
  "A GPT-5 without a reasoning tag advertises output but not reasoning controls."
  (benedict-provider-vercel-test--with-reply
      '(:status 200 :body "{\"data\":[{\"type\":\"language\",\"id\":\"openai/gpt-5-nonreasoning\"}]}") 1
    (let* ((model (car (benedict-provider-vercel-test--models t)))
           (compat (benedict-model-compat model)))
      (should-not (benedict-model-reasoning-p model))
      (should-not (plist-member compat :reasoning-controls))
      (should (equal (plist-get compat :output-controls) '(low medium high))))))

;;;; Recorded catalog

(ert-deftest benedict-provider-vercel-parses-language-models-from-the-catalog ()
  "The public catalog returns language models with their metadata."
  (benedict-provider-vercel-test--with-reply (benedict-provider-vercel-test--fixture-body) 1
    (let ((models (benedict-provider-vercel-test--models t)))
      (should (>= (length models) 4))
      (dolist (model models)
        (should (eq (benedict-model-provider model) 'vercel-ai-gateway))
        (should (eq (benedict-model-api model) 'openai-responses))))))

(ert-deftest benedict-provider-vercel-filters-out-non-language-models ()
  "An embedding model in the catalog is not returned (SPEC-001 7.6)."
  (benedict-provider-vercel-test--with-reply (benedict-provider-vercel-test--fixture-body) 1
    (should-not (seq-some (lambda (model) (string-search "embedding" (benedict-model-id model)))
                         (benedict-provider-vercel-test--models t)))))

(ert-deftest benedict-provider-vercel-sets-reasoning-p-from-tags ()
  "The `reasoning' tag sets `reasoning-p'."
  (benedict-provider-vercel-test--with-reply (benedict-provider-vercel-test--fixture-body) 1
    (let ((model (benedict-model-resolve "vercel-ai-gateway/deepseek/deepseek-v4-flash-0731")))
      (should (benedict-model-reasoning-p model)))))

(ert-deftest benedict-provider-vercel-sets-input-modalities-from-catalog ()
  "The catalog's `modalities.input' becomes the model's `input-modalities'."
  (benedict-provider-vercel-test--with-reply (benedict-provider-vercel-test--fixture-body) 1
    (let ((model (benedict-model-resolve "vercel-ai-gateway/openai/gpt-5")))
      (should (equal (benedict-model-input-modalities model) '(text image pdf))))))

(ert-deftest benedict-provider-vercel-converts-per-token-to-per-million ()
  "Pricing strings are multiplied by 1e6 at parse time (SPEC-001 7.6)."
  (benedict-provider-vercel-test--with-reply (benedict-provider-vercel-test--fixture-body) 1
    (let* ((model (benedict-model-resolve "vercel-ai-gateway/deepseek/deepseek-v4-flash-0731"))
           (cost (benedict-model-cost model)))
      (should (equal (plist-get cost :input) 0.13))
      (should (equal (plist-get cost :output) 0.26))
      (should (equal (plist-get cost :cache-read) 0.028)))))

(ert-deftest benedict-provider-vercel-falls-back-when-fetch-fails ()
  "A cold failed refresh returns built-in models even when forced."
  (benedict-provider-vercel-test--with-reply '(:error "fixture failure" :reason process) 1
    (should (equal (benedict-provider-vercel-test--models t)
                   benedict-provider-vercel--fallback-models))
    (should-not (file-exists-p (benedict-provider-vercel-test--cache-path)))))

(ert-deftest benedict-provider-vercel-fallback-models-have-correct-provider-and-api ()
  "Fallback models are over vercel-ai-gateway / openai-responses."
  (benedict-provider-vercel-test--with-reply '(:error "fixture failure" :reason process) 1
    (dolist (model (benedict-provider-vercel-test--models))
      (should (eq (benedict-model-provider model) 'vercel-ai-gateway))
      (should (eq (benedict-model-api model) 'openai-responses)))))

(ert-deftest benedict-provider-vercel-caches-a-fetched-catalog ()
  "A cold catalog fetch is published and the next call reads it without fetching."
  (benedict-provider-vercel-test--with-reply (benedict-provider-vercel-test--fixture-body) 1
    (let ((first (benedict-provider-vercel-test--models)))
      (should first)
      (should (file-exists-p (benedict-provider-vercel-test--cache-path)))
      (should (equal first (benedict-provider-vercel-test--models))))))

(ert-deftest benedict-provider-vercel-is-registered ()
  "The provider is registered under `vercel-ai-gateway'."
  (benedict-test-with-clean-registries
    (should (benedict-provider-get 'vercel-ai-gateway))))

(ert-deftest benedict-provider-vercel-resolves-a-model-from-the-fallback ()
  "A failed catalog request on a cold cache still resolves a built-in model."
  (benedict-provider-vercel-test--with-reply '(:error "fixture failure" :reason process) 1
    (let ((model (benedict-model-resolve "vercel-ai-gateway/deepseek/deepseek-v4-flash-0731")))
      (should (equal (benedict-model-id model) "deepseek/deepseek-v4-flash-0731"))
      (should (eq (benedict-model-provider model) 'vercel-ai-gateway))
      (should (eq (benedict-model-api model) 'openai-responses)))))

;;;; Provider boundary and refresh policy

(defun benedict-provider-vercel-test--cache-path ()
  "Return the path of the compatible historical cache fixture."
  (expand-file-name "benedict/models/vercel-ai-gateway.eld" (xdg-cache-home)))

(defun benedict-provider-vercel-test--seed-cache (fetched models)
  "Seed a historical cache with FETCHED and MODELS, returning its bytes."
  (let ((file (benedict-provider-vercel-test--cache-path))
        (print-circle t))
    (make-directory (file-name-directory file) t)
    (with-temp-file file
      (prin1 (list :fetched fetched :models models) (current-buffer)))
    (benedict-provider-vercel-test--cache-bytes)))

(defun benedict-provider-vercel-test--cache-bytes ()
  "Return the literal bytes of the catalog cache."
  (with-temp-buffer
    (insert-file-contents-literally (benedict-provider-vercel-test--cache-path))
    (buffer-string)))

(defun benedict-provider-vercel-test--cached-model (id &rest slots)
  "Construct a historical Vercel record named ID, overriding SLOTS."
  (apply #'benedict-model-create :id id
         (append slots '(:provider vercel-ai-gateway :api openai-responses))))

(ert-deftest benedict-provider-vercel-normalizes-legacy-cached-controls ()
  "Fresh and stale cached models advertise current controls without rewriting the cache."
  (dolist (stale '(nil t))
    (ert-info ((format "Stale cache: %S" stale))
      (benedict-provider-vercel-test--with-reply '(:error "fixture failure") (if stale 1 0)
        (let* ((models
                (list (benedict-provider-vercel-test--cached-model
                       "anthropic/claude-sonnet-4.5" :reasoning-p t
                       :compat '(:supports-tools t))
                      (benedict-provider-vercel-test--cached-model
                       "openai/gpt-5" :reasoning-p t
                       :compat '(:reasoning-controls (minimal low medium high)
                                 :output-controls (low medium high) :supports-tools nil))
                      (benedict-provider-vercel-test--cached-model
                       "openai/gpt-5-no-reasoning" :reasoning-p nil
                       :compat '(:reasoning-controls (low high) :supports-tools t))
                      (benedict-provider-vercel-test--cached-model
                       "other/plain" :reasoning-p nil
                       :compat '(:output-controls (low high) :supports-tools t))))
               (bytes (benedict-provider-vercel-test--seed-cache
                       (+ (float-time) (if stale -90000 0)) models))
               (actual (benedict-provider-vercel-test--models)))
          (should (equal (mapcar #'benedict-model-id actual) (mapcar #'benedict-model-id models)))
          (benedict-provider-vercel-test--assert-controls actual)
          (dolist (model actual)
            (should (plist-member (benedict-model-compat model) :supports-tools)))
          (should (equal (mapcar (lambda (model)
                                   (plist-get (benedict-model-compat model) :supports-tools))
                                 actual)
                         '(t nil t t)))
          (should (equal bytes (benedict-provider-vercel-test--cache-bytes))))))))

(ert-deftest benedict-provider-vercel-quarantines-wire-rows-before-resolution ()
  "Bad sibling rows do not prevent direct resolution or enter the cache."
  (benedict-provider-vercel-test--with-reply
      '(:status 200 :body
        "{\"data\":[{\"type\":\"language\",\"id\":\"secret-zero\",\"max_tokens\":0},
                  {\"type\":\"language\",\"name\":\"secret-missing-id\"},
                  {\"type\":\"language\",\"id\":\"secret-modality\",\"modalities\":{\"input\":[7]}},
                  {\"type\":\"language\",\"id\":\"secret-unknown\",\"modalities\":{\"input\":[\"vercel-secret-new-kind-331\"]}},
                  {\"type\":\"language\",\"id\":\"openai/gpt-5\",\"name\":\"Healthy favorite\",\"max_tokens\":2048},
                  {\"type\":\"language\",\"id\":\"openai/gpt-5\",\"max_tokens\":4096}]}") 1
    (let ((diagnostics nil)
          (benedict-log-level 'warn)
          (benedict-log-echo-level nil))
      (cl-letf (((symbol-function 'benedict-log-record)
                 (lambda (_level text) (push text diagnostics))))
        (let ((model (benedict-model-resolve "vercel-ai-gateway/openai/gpt-5")))
          (should (equal (benedict-model-name model) "Healthy favorite"))
          (should (= (benedict-model-max-tokens model) 2048)))
        (should (equal (mapcar #'benedict-model-id (benedict-provider-vercel-test--models))
                       '("openai/gpt-5")))
        (should-error (benedict-model-resolve "vercel-ai-gateway/secret-zero")
                      :type 'benedict-model-unknown))
      (let ((log (string-join diagnostics "\n")))
        (dolist (reason '("invalid-id" "invalid-max-tokens" "invalid-modalities" "duplicate-id"))
          (should (string-search reason log)))
        (should-not (string-search "secret-" log)))
      (should-not (intern-soft "vercel-secret-new-kind-331"))
      (should-not (string-search "secret-" (benedict-provider-vercel-test--cache-bytes))))))

(ert-deftest benedict-provider-vercel-invalid-prices-do-not-become-free-models ()
  "Malformed rates are not misread as zero or cached alongside valid prices."
  (benedict-provider-vercel-test--with-reply
      '(:status 200 :body
        "{\"data\":[{\"type\":\"language\",\"id\":\"bad\",\"pricing\":{\"input\":\"not-a-rate\"}},
                  {\"type\":\"language\",\"id\":\"free\",\"pricing\":{\"input\":\"0\"}}]}") 1
    (let ((models (benedict-provider-vercel-test--models)))
      (should (equal (mapcar #'benedict-model-id models) '("free")))
      (should (equal (benedict-model-cost (car models)) '(:input 0.0))))))

(ert-deftest benedict-provider-vercel-does-not-hide-programming-errors ()
  "A defect in model construction propagates instead of returning fallback."
  (benedict-provider-vercel-test--with-reply
      '(:status 200 :body "{\"data\":[{\"type\":\"language\",\"id\":\"healthy\"}]}") 1
    (cl-letf (((symbol-function 'benedict-model-create)
               (lambda (&rest _) (signal 'arith-error '("fixture programming error")))))
      (should-error (benedict-provider-vercel-test--models) :type 'arith-error))))

(ert-deftest benedict-provider-vercel-does-not-fetch-when-cache-is-fresh ()
  "A fresh valid cache bypasses transport and retains the original bytes."
  (benedict-provider-vercel-test--with-reply '(:error "fixture failure") 0
    (let* ((model (benedict-provider-vercel-test--cached-model "cache-only"))
           (bytes (benedict-provider-vercel-test--seed-cache (float-time) (list model))))
      (should (equal (benedict-provider-vercel-test--models) (list model)))
      (should (equal bytes (benedict-provider-vercel-test--cache-bytes))))))

(ert-deftest benedict-provider-vercel-fresh-cache-omits-invalid-legacy-rows ()
  "Healthy records survive invalid cached ownership, limits and cyclic metadata."
  (benedict-provider-vercel-test--with-reply '(:error "fixture failure") 0
    (let* ((cycle (list 'text))
           (valid (benedict-provider-vercel-test--cached-model "healthy" :max-tokens 7)))
      (setcdr cycle cycle)
      (let ((bytes (benedict-provider-vercel-test--seed-cache
                    (float-time)
                    (list #s(benedict-model "short")
                          (benedict-provider-vercel-test--cached-model "healthy" :max-tokens 0)
                          (benedict-provider-vercel-test--cached-model "wrong-owner" :provider 'fake)
                          (benedict-provider-vercel-test--cached-model "wrong-api" :api 'fake)
                          (benedict-provider-vercel-test--cached-model "cyclic" :input-modalities cycle)
                          (benedict-provider-vercel-test--cached-model "bad-compat" :compat '(:supports-tools no))
                          (benedict-provider-vercel-test--cached-model "decorated" :name (propertize "name" 'face 'bold))
                          valid (benedict-provider-vercel-test--cached-model "healthy" :max-tokens 8)))))
        (should (equal (benedict-provider-vercel-test--models) (list valid)))
        (should (= (benedict-model-max-tokens
                    (benedict-model-resolve "vercel-ai-gateway/healthy")) 7))
        (should (equal bytes (benedict-provider-vercel-test--cache-bytes)))))))

(ert-deftest benedict-provider-vercel-cache-read-does-not-dispatch-hash-tests ()
  "A serialized hash table cannot call a registered hash function during read."
  (benedict-provider-vercel-test--with-reply '(:error "fixture failure") 0
    (let* ((name 'benedict-provider-vercel-test--cache-hash)
           (valid (benedict-provider-vercel-test--cached-model "cache-only"))
           (calls 0))
      (cl-letf (((symbol-plist name) nil))
        (define-hash-table-test name #'equal (lambda (key) (cl-incf calls) (sxhash-equal key)))
        (let ((table (make-hash-table :test name)))
          (puthash "fixture" 1 table)
          (benedict-provider-vercel-test--seed-cache (float-time) (list valid table)))
        (setq calls 0)
        (should (equal (benedict-provider-vercel-test--models) (list valid)))
        (should (zerop calls))))))

(ert-deftest benedict-provider-vercel-refresh-failure-keeps-cache-bytes ()
  "A failed refresh keeps usable old choices, including on forced refresh."
  (dolist (case '((stale nil) (fresh t) (stale t) (future nil)))
    (ert-info ((format "Refresh case %S" case))
      (benedict-provider-vercel-test--with-reply '(:error "secret-transport-body" :reason process) 1
        (let* ((fetched (+ (float-time) (pcase (car case) ('stale -90000) ('future 90000) (_ 0))))
               (valid (benedict-provider-vercel-test--cached-model "cache-only"))
               (bytes (benedict-provider-vercel-test--seed-cache fetched (list valid))))
          (should (equal (benedict-provider-vercel-test--models (cadr case)) (list valid)))
          (should (equal bytes (benedict-provider-vercel-test--cache-bytes))))))))

(ert-deftest benedict-provider-vercel-bad-refresh-does-not-replace-cache ()
  "Reject empty, non-2xx, malformed, and wholly unusable responses."
  (dolist (reply '((:status 200 :body "{\"data\":[]}")
                   (:status 200 :body "{\"data\":{\"secret\":true}}")
                   (:status 200 :body "{secret-invalid-json")
                   (:status 200 :body "{\"data\":[{\"type\":\"language\",\"id\":\"bad\",\"max_tokens\":0}]}")
                   (:status 503 :body "{\"data\":[{\"type\":\"language\",\"id\":\"secret-valid-looking\"}]}")
                   (:body "{\"data\":[{\"type\":\"language\",\"id\":\"secret-valid-looking\"}]}")))
    (ert-info ((format "Fixture status %S" (plist-get reply :status)))
      (benedict-provider-vercel-test--with-reply reply 1
        (let* ((valid (benedict-provider-vercel-test--cached-model "cache-only"))
               (bytes (benedict-provider-vercel-test--seed-cache (float-time) (list valid)))
               (diagnostics nil)
               (benedict-log-level 'warn)
               (benedict-log-echo-level nil))
          (cl-letf (((symbol-function 'benedict-log-record)
                     (lambda (_level text) (push text diagnostics))))
            (should (equal (benedict-provider-vercel-test--models t) (list valid))))
          (should (equal bytes (benedict-provider-vercel-test--cache-bytes)))
          (should-not (string-search "secret" (string-join diagnostics "\n"))))))))

(ert-deftest benedict-provider-vercel-unusable-cache-and-fetch-use-built-ins ()
  "Bad timestamps, cached rows, or cyclic snapshots cannot masquerade as fresh."
  (dolist (cache '(unknown-time invalid-models cyclic-list corrupt-file invalid-reader-record))
    (ert-info ((symbol-name cache))
      (benedict-provider-vercel-test--with-reply '(:status 200 :body "{\"data\":[]}") 1
        (let* ((valid (benedict-provider-vercel-test--cached-model "cache-only"))
               (models (list valid))
               (fetched (float-time)))
          (pcase cache
            ('unknown-time (setq fetched 'unknown))
            ('invalid-models (setq models (list (benedict-provider-vercel-test--cached-model "bad" :max-tokens 0))))
            ('cyclic-list (setcdr models models)))
          (benedict-provider-vercel-test--seed-cache fetched models)
          (when (memq cache '(corrupt-file invalid-reader-record))
            (with-temp-file (benedict-provider-vercel-test--cache-path)
              (insert (if (eq cache 'corrupt-file) "(unclosed-legacy-cache"
                        "#s(hash-table data (1))"))))
          (should (equal (benedict-model-id
                          (benedict-model-resolve "vercel-ai-gateway/openai/gpt-5"))
                         "openai/gpt-5")))))))

(ert-deftest benedict-provider-vercel-deep-json-uses-fallback ()
  "A JSON parser depth limit does not escape the public resolver."
  (let ((reply (list :status 200 :body (concat (make-string 16384 ?\[)
                                               "0" (make-string 16384 ?\])))))
    (benedict-provider-vercel-test--with-reply reply 1
      (should (equal (benedict-model-id
                      (benedict-model-resolve "vercel-ai-gateway/openai/gpt-5"))
                     "openai/gpt-5")))))

(ert-deftest benedict-provider-vercel-successful-refresh-replaces-without-merging ()
  "A successful stale refresh publishes only fetched usable models."
  (benedict-provider-vercel-test--with-reply
      '(:status 200 :body "{\"data\":[{\"type\":\"language\",\"id\":\"new-only\"}]}") 1
    (let ((old (benedict-provider-vercel-test--cached-model "old-only")))
      (benedict-provider-vercel-test--seed-cache (- (float-time) 90000) (list old))
      (should (equal (mapcar #'benedict-model-id (benedict-provider-vercel-test--models)) '("new-only")))
      (should (equal (mapcar #'benedict-model-id (benedict-provider-vercel-test--models)) '("new-only")))
      (should-error (benedict-model-resolve "vercel-ai-gateway/old-only") :type 'benedict-model-unknown))))

(ert-deftest benedict-provider-vercel-publishes-complete-cache-via-rename ()
  "A failed publication preserves the old file and only cleans its scratch file."
  (benedict-provider-vercel-test--with-reply
      '(:status 200 :body "{\"data\":[{\"type\":\"language\",\"id\":\"new-only\"}]}") 2
    (let* ((old (benedict-provider-vercel-test--cached-model "old-only"))
           (bytes (benedict-provider-vercel-test--seed-cache (float-time) (list old)))
           (file (benedict-provider-vercel-test--cache-path))
           (other (make-temp-file (expand-file-name ".other-writer-" (file-name-directory file))))
           (attempt nil))
      (cl-letf (((symbol-function 'rename-file)
                 (lambda (source target &optional replace)
                   (setq attempt (list source target replace
                                       (benedict-provider-vercel-test--cache-bytes)
                                       (with-temp-buffer
                                         (insert-file-contents source)
                                         (read (current-buffer)))))
                   (signal 'file-error '("fixture publication failed")))))
        (should (equal (mapcar #'benedict-model-id (benedict-provider-vercel-test--models t)) '("new-only"))))
      (should attempt)
      (should (equal (seq-take (cdr attempt) 3) (list file t bytes)))
      (should (numberp (plist-get (nth 4 attempt) :fetched)))
      (should (equal (mapcar #'benedict-model-id (plist-get (nth 4 attempt) :models))
                     '("new-only")))
      (should (equal (file-name-directory (car attempt)) (file-name-directory file)))
      (should-not (equal (car attempt) file))
      (should-not (file-exists-p (car attempt)))
      (should (file-exists-p other))
      (should (equal bytes (benedict-provider-vercel-test--cache-bytes)))
      (should (equal (benedict-provider-vercel-test--models) (list old)))
      (should (equal (mapcar #'benedict-model-id (benedict-provider-vercel-test--models t)) '("new-only")))
      (should (equal (mapcar #'benedict-model-id (benedict-provider-vercel-test--models)) '("new-only"))))))

(provide 'benedict-provider-vercel-test)

;;; benedict-provider-vercel-test.el ends here
