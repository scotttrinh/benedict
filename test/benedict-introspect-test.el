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

(ert-deftest benedict-introspect-documentation-announces-truncation ()
  (let* ((benedict-introspect-max-documentation 10)
         (result (benedict-introspect-function 'benedict-tool-register)))
    (should (plist-get result :truncated))
    (should (= (length (plist-get result :documentation)) 10))))

(provide 'benedict-introspect-test)
;;; benedict-introspect-test.el ends here
