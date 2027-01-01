;;; benedict-api-openai-responses-test.el --- Tests for the Responses adapter  -*- lexical-binding: t; -*-

;;; Commentary:

;; The adapter is tested by replaying the recorded fixtures in
;; `test/fixtures/' through the same path `benedict-api-stream' takes: the SSE
;; framer delivers events to the parser, and the parser returns the normalized
;; event vocabulary the kernel understands.  No socket is opened and no
;; credential is read — the fixtures are real captured bytes,
;; and asserting on the events they produce is what keeps the adapter working
;; after the wire format changes, without spending tokens.
;;
;; The tool-call fixture opens a function_call while a message is still
;; streaming.  A single current-block pointer would mix their content, so
;; the parser must key block state by `output_index'.
;;
;; Request bodies are round-tripped through `json-serialize' rather than
;; compared as plists: `equal' cannot tell us whether a value will serialize
;; as intended (nil becomes {}, not null).

;;; Code:

(require 'ert)
(require 'json)
(require 'test-helper)

;;;; Fixture replay

(defun benedict-api-openai-responses-test--replay (fixture-name)
  "Return the normalized events from replaying FIXTURE-NAME through the adapter."
  (let ((parser (benedict-api-openai-responses--make-parser))
        (events nil))
    (let ((framer (benedict-http-sse-parser
                   (lambda (type data)
                     (let ((result (funcall parser
                                            (list :event type :data data))))
                       (setq events (append events result)))))))
      (funcall framer (benedict-test-fixture-contents fixture-name))
      (funcall framer nil))
    events))

(defun benedict-api-openai-responses-test--events-of-type (events type)
  "Return the members of EVENTS whose `:type' is TYPE."
  (seq-filter (lambda (e) (eq (plist-get e :type) type)) events))

(defun benedict-api-openai-responses-test--terminal (events)
  "Require exactly one successful terminal event at the end of EVENTS."
  (let ((done (car (last events))))
    (should (eq (plist-get done :type) :done))
    (should (equal (benedict-api-openai-responses-test--events-of-type events :done)
                   (list done)))
    (should-not (benedict-api-openai-responses-test--events-of-type events :error))
    done))

(defun benedict-api-openai-responses-test--end (events index)
  "Return the block end at INDEX in EVENTS."
  (seq-find (lambda (event) (and (eq (plist-get event :type) :block-end)
                                 (equal (plist-get event :index) index)))
            events))

(ert-deftest benedict-api-openai-responses-thinking-then-text ()
  "Reasoning identity, answer and usage survive normalization of one stream."
  (let* ((events (benedict-api-openai-responses-test--replay "openai-responses-text.sse"))
         (starts (benedict-api-openai-responses-test--events-of-type events :block-start))
         (sig (plist-get (benedict-api-openai-responses-test--end events 0) :signature))
         (done (benedict-api-openai-responses-test--terminal events)))
    (should (eq (plist-get (car events) :type) :start))
    (should (string-prefix-p "gen_" (plist-get (car events) :response-id)))
    (should (equal (mapcar (lambda (e) (list (plist-get e :index) (plist-get e :block-type)))
                           starts)
                   '((0 thinking) (1 text))))
    (should (string-prefix-p "rs_" (plist-get sig :item-id)))
    (should (equal (apply #'concat
                          (cl-loop for e in events
                                   when (and (eq (plist-get e :type) :block-delta)
                                             (equal (plist-get e :index) 1))
                                   collect (plist-get e :delta)))
                   "pong"))
    (should (eq (plist-get done :reason) 'stop))
    (should (equal (plist-get done :usage) '(:input 10 :output 39 :cache-read 0)))))

(ert-deftest benedict-api-openai-responses-interleaved-tool-call ()
  "Opening a call while text streams must not mix the two blocks."
  (let* ((events (benedict-api-openai-responses-test--replay "openai-responses-tool-call.sse"))
         (order (mapcar (lambda (e) (cons (plist-get e :type) (plist-get e :index))) events))
         (end (benedict-api-openai-responses-test--end events 2)))
    (should (< (seq-position order '(:block-start . 2))
               (seq-position order '(:block-end . 1))))
    (should (equal (plist-get end :arguments) '(:form "(+ 1 2)")))
    (should (string-prefix-p "call_" (plist-get end :id)))
    (should (eq (plist-get (benedict-api-openai-responses-test--terminal events) :reason)
                'tool-use))))

(ert-deftest benedict-api-openai-responses-reasoning-summary ()
  "Keep both encrypted reasoning and the provider's hyphenated call ID."
  (let* ((events (benedict-api-openai-responses-test--replay
                  "openai-responses-reasoning-summary.sse"))
         (sig (plist-get (benedict-api-openai-responses-test--end events 0) :signature))
         (call (seq-find (lambda (e) (eq (plist-get e :block-type) 'tool-call))
                         (benedict-api-openai-responses-test--events-of-type events :block-start))))
    (should (string-prefix-p "rs_" (plist-get sig :item-id)))
    (should (stringp (plist-get sig :encrypted-content)))
    (should (> (length (plist-get sig :encrypted-content)) 0))
    (should (string-prefix-p "call-" (plist-get call :id)))))

(ert-deftest benedict-api-openai-responses-tool-call-without-reasoning ()
  "Assemble character deltas without inventing a thinking block."
  (let* ((events (benedict-api-openai-responses-test--replay "openai-responses-no-reasoning.sse"))
         (starts (benedict-api-openai-responses-test--events-of-type events :block-start))
         (end (benedict-api-openai-responses-test--end events 0)))
    (should (length= starts 1))
    (should (eq (plist-get (car starts) :block-type) 'tool-call))
    (should (equal (plist-get end :arguments) '(:form "(+ 1 2)")))))

;;;;; The tool-result continuation fixture

(ert-deftest benedict-api-openai-responses-subtracts-cached-tokens-from-input ()
  "Usage subtracts `cached_tokens' from `input_tokens'.
The continuation fixture reports 468 input with 256 cached."
  (let ((done (benedict-api-openai-responses-test--terminal
               (benedict-api-openai-responses-test--replay
                "openai-responses-tool-result-continuation.sse"))))
    (should (equal (plist-get done :usage)
                   '(:input 212 :output 7 :cache-read 256)))))

;;;; Golden request bodies

(defun benedict-api-openai-responses-test--model ()
  "Return a model for the openai-responses API over the vercel-ai-gateway provider."
  (benedict-model-create
   :id "deepseek/deepseek-v4-flash-0731"
   :name "Test"
   :provider 'vercel-ai-gateway
   :api 'openai-responses))

(defun benedict-api-openai-responses-test--stream-json (controls)
  "Return the actual JSON sent by a stream with CONTROLS, without network access."
  (benedict-test-with-clean-registries
    (let (body)
      (cl-letf (((symbol-function 'benedict-auth-resolve)
                 (lambda (_provider callback) (funcall callback '(:api-key "test") nil)))
                ((symbol-function 'benedict-http-stream)
                 (lambda (_url &rest keys)
                   (setq body (plist-get keys :body))
                   #'ignore)))
        (benedict-api-stream (benedict-api-openai-responses-test--model)
                             (list :entries nil :model-controls controls) #'ignore))
      (should body)
      (json-parse-string body :object-type 'plist :null-object nil :false-object nil))))

(ert-deftest benedict-api-openai-responses-stream-omits-default-reasoning ()
  "An unset or provider-default effort sends no reasoning key."
  (dolist (controls '(nil (:reasoning provider-default :output low)
                      (:reasoning "provider-default" :output low)))
    (ert-info ((format "Controls %S" controls))
      (let ((json (benedict-api-openai-responses-test--stream-json controls)))
        (should-not (plist-member json :reasoning))
        (when controls
          (should (equal (plist-get json :text) '(:verbosity "low"))))))))

(ert-deftest benedict-api-openai-responses-stream-serializes-reasoning-levels ()
  "Each explicit reasoning level reaches the request as an effort string."
  (dolist (level '(none minimal low medium high xhigh max))
    (dolist (value (list level (symbol-name level)))
      (ert-info ((format "Reasoning %S" value))
        (let ((json (benedict-api-openai-responses-test--stream-json
                     (list :reasoning value :output 'medium))))
          (should (equal (plist-get json :reasoning)
                         (list :effort (symbol-name level))))
          (should (equal (plist-get json :text) '(:verbosity "medium"))))))))

(ert-deftest benedict-api-openai-responses-build-round-trips-through-json ()
  "The build output is valid JSON with the expected top-level keys.
Round-trip through `json-serialize', not plist comparison."
  (let* ((body (benedict-api-openai-responses--build
                (list :entries (list (benedict-test-entry 'user "Hello"))
                      :system-prompt "Be brief."
                      :tools nil)
                (benedict-api-openai-responses-test--model)))
         (json (json-parse-string body
                                  :object-type 'plist
                                  :null-object nil :false-object nil)))
    (should (equal (plist-get json :model) "deepseek/deepseek-v4-flash-0731"))
    (should (equal (plist-get json :instructions) "Be brief."))
    (should (eq (plist-get json :stream) t))
    (should-not (plist-get json :store))))

(ert-deftest benedict-api-openai-responses-build-omits-instructions-when-absent ()
  "No `:instructions' key when the request carries no system prompt."
  (let* ((body (benedict-api-openai-responses--build
                (list :entries (list (benedict-test-entry 'user "Hi"))
                      :tools nil)
                (benedict-api-openai-responses-test--model)))
         (json (json-parse-string body
                                  :object-type 'plist
                                  :null-object nil :false-object nil)))
    (should-not (plist-member json :instructions))))

(ert-deftest benedict-api-openai-responses-build-serializes-user-input-text ()
  "A user entry serializes as a message item with `input_text' content."
  (let* ((body (benedict-api-openai-responses--build
                (list :entries (list (benedict-test-entry 'user "Hello world"))
                      :tools nil)
                (benedict-api-openai-responses-test--model)))
         (json (json-parse-string body
                                  :object-type 'plist
                                  :null-object nil :false-object nil))
         (input (append (plist-get json :input) nil))
         (item (car input)))
    (should (equal (plist-get item :type) "message"))
    (should (equal (plist-get item :role) "user"))
    (let ((content (append (plist-get item :content) nil)))
      (should (equal (plist-get (car content) :type) "input_text"))
      (should (equal (plist-get (car content) :text) "Hello world")))))

;;;;; Reasoning continuity

(ert-deftest benedict-api-openai-responses-build-echoes-reasoning-signature ()
  "A same-origin thinking block's signature produces a reasoning input item.

The item carries the id and encrypted_content, which is what maintains
reasoning continuity across turns when `store' is false."
  (let* ((model (benedict-api-openai-responses-test--model))
         (entry (benedict-entry-create
                 :role 'assistant
                 :content (list (benedict-block-thinking
                                 "Let me think."
                                 :signature '(:item-id "rs_test123"
                                              :encrypted-content "enc-blob"))
                        (benedict-block-text "Answer."))
                 :meta (list :provider 'vercel-ai-gateway
                             :api 'openai-responses
                             :model "deepseek/deepseek-v4-flash-0731")))
         (body (benedict-api-openai-responses--build
                (list :entries (list entry)
                      :tools nil)
                model))
         (json (json-parse-string body
                                  :object-type 'plist
                                  :null-object nil :false-object nil))
         (input (append (plist-get json :input) nil))
         (reasoning (seq-find (lambda (item)
                                (equal (plist-get item :type) "reasoning"))
                              input)))
    (should reasoning)
    (should (equal (plist-get reasoning :id) "rs_test123"))
    (should (equal (plist-get reasoning :encrypted_content) "enc-blob"))))

;;;;; Tool call round-trip

(ert-deftest benedict-api-openai-responses-build-serializes-tool-call-and-result ()
  "A tool-call block and matching result serialize as function_call and output."
  (let* ((model (benedict-api-openai-responses-test--model))
         (assistant (benedict-entry-create
                     :role 'assistant
                     :content (list (benedict-block-text "")
                                    (benedict-block-tool-call
                                     "call_test123"
                                     'eval-elisp
                                     '(:form "(+ 1 2)")
                                     :signature "fc_item456"))
                     :meta (list :provider 'vercel-ai-gateway
                                 :api 'openai-responses
                                 :model "deepseek/deepseek-v4-flash-0731")))
         (result (benedict-entry-create
                  :role 'tool-result
                  :content (list (benedict-block-tool-result
                                  "call_test123"
                                  'eval-elisp
                                  "3"))))
         (body (benedict-api-openai-responses--build
                (list :entries (list assistant result)
                      :tools nil)
                model))
         (json (json-parse-string body
                                  :object-type 'plist
                                  :null-object nil :false-object nil))
         (input (append (plist-get json :input) nil))
         (call (seq-find (lambda (item)
                           (equal (plist-get item :type) "function_call"))
                         input))
         (output (seq-find (lambda (item)
                             (equal (plist-get item :type) "function_call_output"))
                           input)))
    (should call)
    (should (equal (plist-get call :id) "fc_item456"))
    (should (equal (plist-get call :call_id) "call_test123"))
    (should (equal (plist-get call :name) "eval-elisp"))
    (should output)
    (should (equal (plist-get output :call_id) "call_test123"))
    (should (equal (plist-get output :output) "3"))))

(ert-deftest benedict-api-openai-responses-build-serializes-non-ascii-tool-call-arguments ()
  "Tool-call arguments containing non-ASCII characters round-trip through JSON.
`json-serialize' returns a unibyte UTF-8 string, which the outer
`json-serialize' rejects with `json-value-p' unless decoded back to multibyte."
  (let* ((model (benedict-api-openai-responses-test--model))
         (pattern "a|✓|✗|⋯")
         (assistant (benedict-entry-create
                     :role 'assistant
                     :content (list (benedict-block-tool-call
                                     "call_unicode"
                                     'search
                                     (list :pattern pattern)
                                     :signature "fc_unicode"))
                     :meta (list :provider 'vercel-ai-gateway
                                 :api 'openai-responses
                                 :model "deepseek/deepseek-v4-flash-0731")))
         (result (benedict-entry-create
                  :role 'tool-result
                  :content (list (benedict-block-tool-result
                                  "call_unicode"
                                  'search
                                  "ok"))))
         (body (benedict-api-openai-responses--build
                (list :entries (list assistant result)
                      :tools nil)
                model))
         (json (json-parse-string body
                                  :object-type 'plist
                                  :null-object nil :false-object nil))
         (input (append (plist-get json :input) nil))
         (call (seq-find (lambda (item)
                           (equal (plist-get item :type) "function_call"))
                         input))
         (args (json-parse-string (plist-get call :arguments)
                                  :object-type 'plist
                                  :null-object nil :false-object nil)))
    (should call)
    (should (equal (plist-get args :pattern) pattern))))

(ert-deftest benedict-api-openai-responses-build-synthesizes-fc-id-for-foreign-call ()
  "A tool call with no signature (foreign, stripped by lowering) gets a
synthetic `fc_'-prefixed id derived from a hash of the call id."
  (let* ((model (benedict-model-create
                 :id "other/model"
                 :name "Other"
                 :provider 'other-provider
                 :api 'openai-responses))
         ;; This entry has a foreign origin, so lowering strips the signature.
         ;; But here we test the serializer directly: it should synthesize
         ;; an fc_ id when the signature is absent.
         (entry (benedict-entry-create
                 :role 'assistant
                 :content (list (benedict-block-tool-call
                                 "call_abc"
                                 'some-tool
                                 '(:x 1)))))
         (body (benedict-api-openai-responses--build
                (list :entries (list entry)
                      :tools nil)
                model))
         (json (json-parse-string body
                                  :object-type 'plist
                                  :null-object nil :false-object nil))
         (input (append (plist-get json :input) nil))
         (call (seq-find (lambda (item)
                           (equal (plist-get item :type) "function_call"))
                         input)))
    (should call)
    (should (string-prefix-p "fc_" (plist-get call :id)))
    (should (equal (plist-get call :call_id) "call_abc"))))

;;;;; Tools

(ert-deftest benedict-api-openai-responses-build-serializes-tools ()
  "Tools serialize as flat function definitions."
  (let* ((tool (benedict-tool-create
                :id 'eval-elisp
                :description "Evaluate elisp"
                :parameters '((form :type string :required t))
                :handler (lambda (_invocation))))
         (body (benedict-api-openai-responses--build
                (list :entries (list (benedict-test-entry 'user "Hi"))
                      :tools (list tool))
                (benedict-api-openai-responses-test--model)))
         (json (json-parse-string body
                                  :object-type 'plist
                                  :null-object nil :false-object nil))
         (tools (append (plist-get json :tools) nil))
         (fn (car tools)))
    (should (= (length tools) 1))
    (should (equal (plist-get fn :type) "function"))
    (should (equal (plist-get fn :name) "eval-elisp"))))

;;;; Endpoint and headers

(ert-deftest benedict-api-openai-responses-endpoint-appends-responses-path ()
  (should (equal (benedict-api-openai-responses--endpoint
                  nil '(:base-url "https://example.invalid/v1"))
                 "https://example.invalid/v1/responses")))

(ert-deftest benedict-api-openai-responses-headers-include-bearer-token ()
  (let ((headers (benedict-api-openai-responses--headers
                  nil '(:api-key "sk-test"))))
    (should (equal (cdr (assoc "Authorization" headers)) "Bearer sk-test"))
    (should (equal (cdr (assoc "content-type" headers)) "application/json"))))

;;;; Parser robustness

(ert-deftest benedict-api-openai-responses-parser-ignores-unknown-event-types ()
  "An unknown event type produces no events rather than signalling."
  (let ((parser (benedict-api-openai-responses--make-parser)))
    (should-not (funcall parser
                         (list :event "response.unknown_future_event"
                               :data "{\"type\":\"response.unknown_future_event\"}")))))

(ert-deftest benedict-api-openai-responses-parser-ignores-data-only-frame ()
  "A data-only SSE frame (nil event type) produces nothing."
  (let ((parser (benedict-api-openai-responses--make-parser)))
    (should-not (funcall parser (list :event nil :data "[DONE]")))))

(ert-deftest benedict-api-openai-responses-parser-ignores-malformed-json ()
  "Malformed JSON data does not signal; the parser returns nil."
  (let ((parser (benedict-api-openai-responses--make-parser)))
    (should-not (funcall parser
                         (list :event "response.created"
                               :data "not json at all")))))

(ert-deftest benedict-api-openai-responses-maps-declared-model-controls ()
  "Canonical reasoning and output controls map to Responses request fields."
  (let* ((model (benedict-test-model :id "controlled"))
         (body (json-parse-string
                (benedict-api-openai-responses--build
                 '(:entries nil :tools nil
                   :model-controls (:reasoning high :output low))
                 model)
                :object-type 'plist)))
    (should (equal (plist-get (plist-get body :reasoning) :effort) "high"))
    (should (equal (plist-get (plist-get body :text) :verbosity) "low"))))

(ert-deftest benedict-api-openai-responses-marks-overflow-code ()
  "A failed response with an overflow code is marked whatever its message."
  (let* ((parser (funcall (benedict-api-make-parser (benedict-api-get 'openai-responses))))
         (event (car (funcall parser
                              '(:event "response.failed"
                                :data "{\"response\":{\"error\":{\"code\":\"context_length_exceeded\",\"message\":\"Nope\"}}}")))))
    (should (equal "Nope" (plist-get event :message)))
    (should (benedict-provider-context-overflow-p
             (plist-get event :message) (plist-get event :error-data)))))

(provide 'benedict-api-openai-responses-test)

;;; benedict-api-openai-responses-test.el ends here
