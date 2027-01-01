;;; benedict-introspect-test.el --- Live API introspection  -*- lexical-binding: t; -*-

;;; Code:
(require 'ert)
(require 'test-helper)
(require 'benedict-introspect)

(ert-deftest benedict-introspect-describes-live-functions-and-variables ()
  (let ((function (benedict-introspect-function "benedict-tool-register"))
        (variable (benedict-introspect-variable "benedict-tool-dispatch-functions")))
    (should (equal (plist-get function :kind) 'function))
    (should (string-match-p "registry" (plist-get function :documentation)))
    (should (equal (plist-get variable :kind) 'variable))
    (should (string-match-p "INVOCATION" (plist-get variable :documentation)))))

(ert-deftest benedict-introspect-apropos-is-bounded-and-typed ()
  (let ((result (benedict-introspect-apropos
                 "^benedict-tool-" :kind 'function :max-results 2)))
    (should (= (plist-get result :count) 2))
    (should (plist-get result :truncated))
    (should (seq-every-p (lambda (match) (plist-get match :function))
                         (plist-get result :matches)))))

(ert-deftest benedict-introspect-announces-field-truncation ()
  (ert-info ("documentation")
    (let* ((benedict-introspect-max-documentation 10)
           (result (benedict-introspect-function 'benedict-tool-register)))
      (should (plist-get result :truncated))
      (should (memq :documentation (plist-get result :truncated-fields)))
      (should (= (length (plist-get result :documentation)) 10))))
  (let* ((long (make-string 200 ?x))
         (argument (intern long))
         (function 'benedict-introspect-test--long-argument)
         (variable 'benedict-introspect-test--long-custom)
         (benedict-introspect-max-field-characters 20)
         (benedict-introspect-max-result-characters 45))
    (fset function (list 'lambda (list argument) "A documented function." argument))
    (set variable nil)
    (put variable 'variable-documentation "A documented variable.")
    (put variable 'standard-value '(nil))
    (put variable 'custom-type (list 'choice (list 'const long)))
    (unwind-protect
        (let ((function-result (benedict-introspect-function function))
              (variable-result (benedict-introspect-variable variable)))
          (ert-info ("arguments")
            (should (<= (length (plist-get function-result :arguments)) 20))
            (should (memq :arguments (plist-get function-result :truncated-fields))))
          (ert-info ("custom type")
            (should (<= (length (plist-get variable-result :custom-type)) 20))
            (should (memq :custom-type (plist-get variable-result :truncated-fields)))))
      (fmakunbound function)
      (makunbound variable)
      (mapc (lambda (property) (put variable property nil))
            '(variable-documentation standard-value custom-type)))))

(ert-deftest benedict-introspect-tool-has-structured-meta-and-error ()
  (let ((tool (benedict-tool-get 'describe)) result)
    (let ((invocation (benedict-invocation-create
                       :id "describe" :name 'describe
                       :arguments '(:kind "function" :name "benedict-tool-register")
                       :tool tool)))
      (funcall (benedict-tool-handler tool) invocation (lambda (value) (setq result value)))
      (should (eq (plist-get (benedict-tool-result-value-meta result) :kind) 'function)))
    (let ((invocation (benedict-invocation-create
                       :id "bad" :name 'describe
                       :arguments '(:kind "function" :name "not-a-function")
                       :tool tool)))
      (funcall (benedict-tool-handler tool) invocation (lambda (value) (setq result value)))
      (should (benedict-tool-result-value-error-p result))
      (should (eq (plist-get (benedict-tool-result-value-meta result) :condition)
                  'benedict-introspect-error)))))

(ert-deftest benedict-introspect-tool-bounds-serialized-escaped-content ()
  (let* ((name 'benedict-introspect-test--quote-heavy)
         (doc (mapconcat #'identity (make-list 100 "\\\"quoted\\\"") ""))
         (benedict-introspect-max-documentation 1000)
         (benedict-introspect-max-result-characters 80)
         (tool (benedict-tool-get 'describe)) result)
    (fset name (list 'lambda nil doc nil))
    (unwind-protect
        (let ((invocation (benedict-invocation-create
                           :id "quoted" :name 'describe
                           :arguments (list :kind "function" :name (symbol-name name))
                           :tool tool)))
          (funcall (benedict-tool-handler tool) invocation
                   (lambda (value) (setq result value)))
          (should (<= (length (benedict-tool-result-value-content result))
                      benedict-introspect-max-result-characters))
          (should (string-suffix-p "[truncated]"
                                   (benedict-tool-result-value-content result))))
      (fmakunbound name))))

(provide 'benedict-introspect-test)
;;; benedict-introspect-test.el ends here
