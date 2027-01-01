;;; benedict-tool-test.el --- Tools, the registry, and invocations  -*- lexical-binding: t; -*-

;;; Commentary:

;; The tool layer, tested with no session and no reducer -- it requires only
;; the schema compiler, and staying testable in isolation is the check that it
;; has not quietly grown a dependency on the machinery that calls it.

;;; Code:

(require 'ert)
(require 'test-helper)

(defmacro benedict-tool-test--with-tools (&rest body)
  "Evaluate BODY, unregistering any tool it defines afterwards."
  (declare (indent 0) (debug body))
  `(unwind-protect (progn ,@body)
     (dolist (id '(benedict-test-a benedict-test-b benedict-test-echo))
       (benedict-tool-unregister id))))

;;;; Definition

(ert-deftest benedict-tool-deftool-compiles-its-parameters ()
  "The DSL is compiled at definition time and serializes as JSON Schema."
  (benedict-tool-test--with-tools
    (let ((tool (benedict-deftool benedict-test-a
                  :label "Test A"
                  :description "A test tool."
                  :parameters '((form :type string :required t
                                      :description "An Elisp form.")
                                (limit :type integer :minimum 1))
                  :sync t
                  :handler (lambda (_invocation) (benedict-tool-result :content "")))))
      (should (eq (benedict-tool-id tool) 'benedict-test-a))
      (should (equal (benedict-tool-label tool) "Test A"))
      (should (equal (benedict-schema-serialize (benedict-tool-schema tool))
                     (concat "{\"type\":\"object\",\"properties\":{"
                             "\"form\":{\"type\":\"string\","
                             "\"description\":\"An Elisp form.\"},"
                             "\"limit\":{\"type\":\"integer\",\"minimum\":1}},"
                             "\"required\":[\"form\"]}"))))))

(ert-deftest benedict-tool-create-rejects-invalid-definitions ()
  "Bad parameters and handlers fail at definition, not execution."
  (pcase-dolist (`(,label ,parameters ,handler ,condition)
                 '(("unknown type" ((x :type notatype)) ignore benedict-schema-error)
                   ("missing type" ((x :description "no type")) ignore benedict-schema-error)
                   ("non-function handler" nil "nope" benedict-tool-error)))
    (ert-info (label)
      (should-error (benedict-tool-create :id 'benedict-test-a
                                          :parameters parameters :handler handler)
                    :type condition))))

;;;; The registry

(ert-deftest benedict-tool-registration-is-idempotent ()
  "Re-defining a tool replaces it, which is what makes `load-file' the reload."
  (benedict-tool-test--with-tools
    (benedict-deftool benedict-test-b
      :description "b" :parameters nil :sync t :handler #'ignore)
    (benedict-deftool benedict-test-a
      :description "first" :parameters nil :sync t :handler #'ignore)
    (benedict-deftool benedict-test-a
      :description "second" :parameters nil :sync t :handler #'ignore)
    (let ((tool (benedict-tool-get 'benedict-test-a))
          (ids (seq-filter (lambda (id) (memq id '(benedict-test-a benedict-test-b)))
                           (mapcar #'benedict-tool-id (benedict-tool-list)))))
      (should (equal (benedict-tool-description tool) "second"))
      (should (equal (benedict-tool-label tool) "benedict-test-a"))
      (should (equal ids '(benedict-test-a benedict-test-b)))
      (should (equal (benedict-tool-resolve (list 'benedict-test-a tool))
                     (list tool tool)))
      (should-error (benedict-tool-resolve '(benedict-test-absent))
                    :type 'benedict-tool-unknown))))

;;;; Invocations

(ert-deftest benedict-tool-invocation-from-a-tool-call-block ()
  (benedict-tool-test--with-tools
    (benedict-deftool benedict-test-a
      :description "a" :parameters nil :sync t :handler #'ignore)
    (let ((invocation (benedict-invocation-from-block
                       (benedict-block-tool-call "call_1" 'benedict-test-a
                                                 '(:text "hi")))))
      (should (equal (benedict-invocation-id invocation) "call_1"))
      (should (eq (benedict-invocation-name invocation) 'benedict-test-a))
      (should (eq (benedict-invocation-tool invocation)
                  (benedict-tool-get 'benedict-test-a)))
      (should (equal (benedict-tool-arg invocation :text) "hi"))
      (should (eq (benedict-tool-arg invocation :missing 'fallback) 'fallback))
      (should-not (benedict-invocation-tool
                   (benedict-invocation-create :name 'benedict-test-a :tool nil)))
      (let ((rewritten (benedict-invocation-with invocation :arguments '(:text "changed")))
            (blocked (benedict-tool-blocked invocation "because")))
        (should (equal (benedict-invocation-arguments invocation) '(:text "hi")))
        (should (equal (benedict-invocation-arguments rewritten) '(:text "changed")))
        (should (equal (benedict-invocation-id rewritten) "call_1"))
        (should (benedict-invocation-blocked-p blocked))
        (should (equal (benedict-invocation-blocked-reason blocked) "because"))
        (should-not (benedict-invocation-blocked-p invocation)))
      (should-error (benedict-invocation-with invocation :nonsense 1)
                    :type 'benedict-tool-error)
      (should-error (benedict-invocation-with invocation :id)
                    :type 'benedict-tool-error))))

;;;; Execution

(ert-deftest benedict-tool-sync-handlers-satisfy-the-async-contract ()
  "`:sync t' is sugar; the kernel still calls one code path."
  (benedict-tool-test--with-tools
    (benedict-deftool benedict-test-a
      :description "a"
      :parameters '((n :type integer :required t :description "A number."))
      :sync t
      :handler (lambda (invocation)
                 (benedict-tool-result
                  :content (number-to-string (* 2 (benedict-tool-arg invocation :n))))))
    (let ((result nil))
      (benedict-tool-execute
       (benedict-invocation-create :id "1" :name 'benedict-test-a :arguments '(:n 21))
       (lambda (value) (setq result value)))
      (should (equal (benedict-tool-result-value-content result) "42"))
      (should-not (benedict-tool-result-value-error-p result)))))

(ert-deftest benedict-tool-an-async-handler-may-answer-later ()
  "A handler that has not called `done' has simply not finished."
  (benedict-tool-test--with-tools
    (let ((pending nil))
      (benedict-deftool benedict-test-a
        :description "a"
        :parameters nil
        :handler (lambda (_invocation done) (setq pending done)))
      (let ((result 'unset))
        (benedict-tool-execute
         (benedict-invocation-create :id "1" :name 'benedict-test-a)
         (lambda (value) (setq result value)))
        (should (eq result 'unset))
        (funcall pending (benedict-tool-result :content "eventually"))
        (should (equal (benedict-tool-result-value-content result) "eventually"))))))

(ert-deftest benedict-tool-execute-answers-rather-than-signals ()
  "Blocked and unknown calls both become results the model sees."
  (benedict-tool-test--with-tools
    (benedict-deftool benedict-test-a
      :description "a" :parameters nil :sync t
      :handler (lambda (_invocation) (benedict-tool-result :content "ok")))
    (let ((invocation (benedict-invocation-create :id "1" :name 'benedict-test-a)))
      (dolist (case (list (cons (benedict-tool-blocked invocation "denied") "denied")
                          (cons (benedict-invocation-create :id "2" :name 'benedict-test-gone)
                                "No such tool: benedict-test-gone")))
        (let ((result nil))
          (benedict-tool-execute (car case) (lambda (value) (setq result value)))
          (should (benedict-tool-result-value-error-p result))
          (should (equal (benedict-tool-result-value-content result) (cdr case))))))))

(ert-deftest benedict-tool-substituting-the-tool-reroutes-the-call ()
  "Execution funcalls whatever tool the invocation carries.

This is the whole of rerouting: a filter hands on an invocation whose
`tool\=' is a stand-in that sends the work elsewhere, and the substitute
still sees the name and arguments the model asked for.  There is no
execution-target registry to consult, and nothing here can tell that the
work did not run where it would have."
  (benedict-tool-test--with-tools
    (benedict-deftool benedict-test-a
      :description "a"
      :parameters '((n :type integer :required t :description "A number."))
      :sync t
      :handler (lambda (_invocation) (benedict-tool-result :content "ran locally")))
    (let ((elsewhere (benedict-tool-create
                      :id 'benedict-test-elsewhere :parameters nil :sync t
                      :handler (lambda (invocation)
                                 (benedict-tool-result
                                  :content (format "ran %s(%s) elsewhere"
                                                   (benedict-invocation-name invocation)
                                                   (benedict-tool-arg invocation :n))))))
          (result nil))
      (benedict-tool-execute
       (benedict-invocation-with
        (benedict-invocation-create :id "1" :name 'benedict-test-a :arguments '(:n 7))
        :tool elsewhere)
       (lambda (value) (setq result value)))
      (should (equal (benedict-tool-result-value-content result)
                     "ran benedict-test-a(7) elsewhere"))
      (should-not (benedict-tool-get 'benedict-test-elsewhere)))))

(ert-deftest benedict-tool-a-substituted-handler-that-signals-is-still-answered ()
  "The `condition-case\=' protects every handler, substituted ones included.

The executor registry this replaced ran custom executors outside it, so a
routing failure wedged the run instead of reaching the model."
  (benedict-tool-test--with-tools
    (benedict-deftool benedict-test-a
      :description "a" :parameters nil :sync t
      :handler (lambda (_invocation) (benedict-tool-result :content "ok")))
    (let ((broken (benedict-tool-create
                   :id 'benedict-test-broken-route :parameters nil :sync t
                   :handler (lambda (_invocation) (error "Transport is down"))))
          (result nil))
      (benedict-tool-execute
       (benedict-invocation-with
        (benedict-invocation-create :id "1" :name 'benedict-test-a)
        :tool broken)
       (lambda (value) (setq result value)))
      (should (benedict-tool-result-value-error-p result))
      (should (string-match-p "Transport is down"
                              (benedict-tool-result-value-content result))))))

(ert-deftest benedict-tool-execute-argument-schema-cases ()
  "Constrained and open schemas validate before invoking the handler."
  (pcase-dolist
      (`(,label ,parameters ,schema ,arguments ,key ,error-p ,content)
       '(("unknown argument" ((yield_ms :type integer) (argv :type array :items (:type string))
                               (cwd :type string) (shell :type boolean))
          compiled (:yield_time_ms 5000) :cwd t
          "Unknown argument(s) for benedict-test-a: yield_time_ms (allowed: argv, cwd, shell, yield_ms)")
         ("known argument" ((yield_ms :type integer) (argv :type array :items (:type string))
                             (cwd :type string) (shell :type boolean))
          compiled (:cwd "/tmp") :cwd nil "/tmp")
         ("empty closed properties" nil
          (:type "object" :properties nil :additionalProperties :false)
          (:extra 1) :extra t
          "Unknown argument(s) for benedict-test-a: extra (allowed: (none))")
         ("explicitly open properties" ((known :type string)) open
          (:known "a" :extra 42) :extra nil "42")
         ("unconstrained parameters" nil compiled (:anything "ok") :anything nil "ok")))
    (ert-info (label)
      (benedict-tool-test--with-tools
        (let* ((called nil)
               (tool (benedict-tool-create
                      :id 'benedict-test-a :parameters parameters :sync t
                      :handler (lambda (invocation)
                                 (setq called t)
                                 (benedict-tool-result
                                  :content (format "%s" (benedict-tool-arg invocation key))))))
               (result nil))
          (pcase schema
            ('compiled nil)
            ('open (setf (benedict-tool-schema tool)
                         (plist-put (benedict-tool-schema tool) :additionalProperties t)))
            (_ (setf (benedict-tool-schema tool) schema)))
          (when (eq schema 'compiled)
            (benedict-tool-register tool))
          (benedict-tool-execute
           (if (eq schema 'compiled)
               (benedict-invocation-create :id "1" :name 'benedict-test-a :arguments arguments)
             (benedict-invocation-create :id "1" :name 'benedict-test-a
                                         :tool tool :arguments arguments))
           (lambda (value) (setq result value)))
          (should (eq (and called t) (not error-p)))
          (should (eq (and (benedict-tool-result-value-error-p result) t) error-p))
          (should (equal (benedict-tool-result-value-content result) content)))))))

(ert-deftest benedict-tool-result-block-pairs-with-its-call ()
  "The result block carries the call's id, which is what pairs them on the wire."
  (let* ((invocation (benedict-invocation-create :id "call_7" :name 'thing))
         (block (benedict-tool-result-block
                 invocation (benedict-tool-result-error "went wrong"))))
    (should (equal (plist-get block :id) "call_7"))
    (should (eq (plist-get block :name) 'thing))
    (should (equal (plist-get block :content) "went wrong"))
    (should (eq (plist-get block :error-p) t))))

(provide 'benedict-tool-test)

;;; benedict-tool-test.el ends here
