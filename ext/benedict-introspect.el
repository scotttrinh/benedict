;;; benedict-introspect.el --- Bounded live API introspection  -*- lexical-binding: t; -*-

;; Author: Scott Trinh <scott@scotttrinh.com>
;; Version: 0.1.0
;; Package-Requires: ((emacs "29.1") (benedict "0.1.0"))
;; Keywords: tools, help, ai

;;; Commentary:
;; Function and variable documentation from the running image, returned as
;; bounded data rather than through Help buffers.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'benedict)
(require 'benedict-tool)

(define-error 'benedict-introspect-error "Benedict introspection error" 'benedict-error)

(defcustom benedict-introspect-max-documentation 12000
  "Maximum characters returned from one documentation string."
  :type 'integer :group 'benedict)

(defcustom benedict-introspect-max-apropos-results 100
  "Maximum symbols returned by one apropos query."
  :type 'integer :group 'benedict)

(defun benedict-introspect--bounded (text limit)
  "Return TEXT bounded to LIMIT characters and whether it was truncated."
  (let ((text (or text "")))
    (cons (if (> (length text) limit) (substring text 0 limit) text)
          (> (length text) limit))))

(defun benedict-introspect-function (name)
  "Return a bounded documentation plist for function symbol NAME.
Signal `benedict-introspect-error' when NAME is not a defined function."
  (let ((symbol (if (symbolp name) name (intern-soft name))))
    (unless (and symbol (fboundp symbol))
      (signal 'benedict-introspect-error (list "Unknown function" name)))
    (pcase-let ((`(,doc . ,truncated)
                 (benedict-introspect--bounded
                  (documentation symbol t) benedict-introspect-max-documentation)))
      (list :kind 'function :name (symbol-name symbol)
            :arguments (prin1-to-string (help-function-arglist symbol t))
            :documentation doc :truncated truncated))))

(defun benedict-introspect-variable (name)
  "Return a bounded documentation plist for variable symbol NAME.
Signal `benedict-introspect-error' when NAME is not a defined variable."
  (let ((symbol (if (symbolp name) name (intern-soft name))))
    (unless (and symbol (boundp symbol))
      (signal 'benedict-introspect-error (list "Unknown variable" name)))
    (pcase-let ((`(,doc . ,truncated)
                 (benedict-introspect--bounded
                  (documentation-property symbol 'variable-documentation t)
                  benedict-introspect-max-documentation)))
      (list :kind 'variable :name (symbol-name symbol)
            :custom-type (when (custom-variable-p symbol)
                           (prin1-to-string (get symbol 'custom-type)))
            :documentation doc :truncated truncated))))

(cl-defun benedict-introspect-apropos (pattern &key kind
                                               (max-results benedict-introspect-max-apropos-results))
  "Return symbols matching regexp PATTERN as a bounded result plist.

KIND is nil, `function', or `variable'.  MAX-RESULTS must be positive.  Each
match reports which requested kinds it satisfies.  Signal
`benedict-introspect-error' for invalid input."
  (unless (and (stringp pattern) (memq kind '(nil function variable))
               (integerp max-results) (> max-results 0))
    (signal 'benedict-introspect-error (list "Invalid apropos query")))
  (condition-case error (string-match-p pattern "")
    (invalid-regexp (signal 'benedict-introspect-error (list (error-message-string error)))))
  (let* ((predicate (pcase kind ('function #'fboundp) ('variable #'boundp) (_ nil)))
         (symbols (apropos-internal pattern predicate))
         (truncated (> (length symbols) max-results))
         (selected (cl-subseq symbols 0 (min max-results (length symbols)))))
    (list :pattern pattern :kind kind :count (length selected) :truncated truncated
          :matches (mapcar (lambda (symbol)
                             (list :name (symbol-name symbol)
                                   :function (and (fboundp symbol) t)
                                   :variable (and (boundp symbol) t)))
                           selected))))

(defun benedict-introspect--handler (invocation)
  "Run the describe or apropos request in INVOCATION."
  (condition-case error
      (let* ((kind-name (benedict-tool-arg invocation :kind))
             (kind (and kind-name (intern kind-name)))
             (name (benedict-tool-arg invocation :name))
             (pattern (benedict-tool-arg invocation :pattern))
             (value (if pattern
                        (benedict-introspect-apropos
                         pattern :kind kind
                         :max-results (or (benedict-tool-arg invocation :max_results)
                                          benedict-introspect-max-apropos-results))
                      (pcase kind
                        ('function (benedict-introspect-function name))
                        ('variable (benedict-introspect-variable name))
                        (_ (signal 'benedict-introspect-error
                                   (list "Describe requires function or variable kind")))))))
        (benedict-tool-result :content (prin1-to-string value) :meta value))
    (error (benedict-tool-result-error (error-message-string error)))))

(benedict-deftool describe
  :label "Describe Emacs API"
  :description "Inspect the live Emacs image. Give name and kind for function/variable documentation, or pattern and optional kind for bounded apropos matches."
  :parameters '((kind :type string :enum ("function" "variable"))
                (name :type string) (pattern :type string) (max_results :type integer))
  :sync t :handler #'benedict-introspect--handler)

(provide 'benedict-introspect)
;;; benedict-introspect.el ends here
