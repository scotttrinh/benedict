;;; benedict-introspect.el --- Bounded live API introspection  -*- lexical-binding: t; -*-

;; Author: Scott Trinh <scott@scotttrinh.com>
;; Version: 0.1.0
;; Package-Requires: ((emacs "29.1") (benedict "0.1.0"))
;; Keywords: tools, help, ai
;; URL: https://github.com/scotttrinh/benedict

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

(defcustom benedict-introspect-max-field-characters 2000
  "Maximum characters returned in any non-documentation introspection field."
  :type 'integer :group 'benedict)

(defcustom benedict-introspect-max-result-characters 12000
  "Maximum aggregate string characters returned by one introspection call."
  :type 'integer :group 'benedict)

(defun benedict-introspect--bounded (text limit)
  "Return TEXT bounded to LIMIT characters and whether it was truncated."
  (let ((text (or text "")))
    (cons (if (> (length text) limit) (substring text 0 limit) text)
          (> (length text) limit))))

(defun benedict-introspect--fields (fields)
  "Bound string FIELDS and return (FIELDS TRUNCATED-FIELDS).
FIELDS is a plist.  Documentation uses its dedicated bound; every other field
uses `benedict-introspect-max-field-characters'.  The aggregate string budget
is `benedict-introspect-max-result-characters'."
  (let ((remaining benedict-introspect-max-result-characters)
        result truncated)
    (while fields
      (let* ((key (pop fields)) (value (pop fields))
             (limit (min remaining
                         (if (eq key :documentation)
                             benedict-introspect-max-documentation
                           benedict-introspect-max-field-characters))))
        (if (stringp value)
            (pcase-let ((`(,shown . ,cut) (benedict-introspect--bounded value limit)))
              (setq remaining (- remaining (length shown)))
              (setq result (append result (list key shown)))
              (when cut (push key truncated)))
          (setq result (append result (list key value))))))
    (list result (nreverse truncated))))

(defun benedict-introspect-function (name)
  "Return a bounded documentation plist for function symbol NAME.
Signal `benedict-introspect-error' when NAME is not a defined function."
  (let ((symbol (cond ((symbolp name) name)
                      ((stringp name) (intern-soft name)))))
    (unless (and symbol (fboundp symbol))
      (signal 'benedict-introspect-error (list "Unknown function" name)))
    (pcase-let ((`(,fields ,truncated)
                 (benedict-introspect--fields
                  (list :name (symbol-name symbol)
                        :arguments (prin1-to-string (help-function-arglist symbol t))
                        :documentation (documentation symbol t)))))
      (append (list :kind 'function) fields
              (list :truncated (and truncated t) :truncated-fields truncated)))))

(defun benedict-introspect-variable (name)
  "Return a bounded documentation plist for variable symbol NAME.
Signal `benedict-introspect-error' when NAME is not a defined variable."
  (let ((symbol (cond ((symbolp name) name)
                      ((stringp name) (intern-soft name)))))
    (unless (and symbol (boundp symbol))
      (signal 'benedict-introspect-error (list "Unknown variable" name)))
    (pcase-let ((`(,fields ,truncated)
                 (benedict-introspect--fields
                  (list :name (symbol-name symbol)
                        :custom-type (when (custom-variable-p symbol)
                                       (prin1-to-string (get symbol 'custom-type)))
                        :documentation
                        (documentation-property symbol 'variable-documentation t)))))
      (append (list :kind 'variable) fields
              (list :truncated (and truncated t) :truncated-fields truncated)))))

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
         (truncated-fields (when (> (length symbols) max-results) '(matches)))
         (remaining benedict-introspect-max-result-characters)
         matches)
    (pcase-let ((`(,shown . ,cut)
                 (benedict-introspect--bounded
                  pattern (min remaining benedict-introspect-max-field-characters))))
      (setq pattern shown remaining (- remaining (length shown)))
      (when cut (push :pattern truncated-fields)))
    (catch 'full
      (dolist (symbol (seq-take symbols max-results))
        (when (zerop remaining)
          (cl-pushnew 'total truncated-fields) (throw 'full nil))
        (pcase-let ((`(,name . ,cut)
                      (benedict-introspect--bounded
                       (symbol-name symbol)
                       (min remaining benedict-introspect-max-field-characters))))
          (setq remaining (- remaining (length name)))
          (when cut (cl-pushnew 'name truncated-fields))
          (push (list :name name :function (and (fboundp symbol) t)
                      :variable (and (boundp symbol) t)) matches))))
    (setq matches (nreverse matches))
    (list :pattern pattern :kind kind :count (length matches)
          :truncated (and truncated-fields t)
          :truncated-fields (nreverse truncated-fields) :matches matches)))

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
        (let* ((serialized (prin1-to-string value))
               (marker "[truncated]")
               (content
                (if (> (length serialized) benedict-introspect-max-result-characters)
                    (concat
                     (substring serialized 0
                                (max 0 (- benedict-introspect-max-result-characters
                                          (length marker))))
                     (substring marker 0
                                (min (length marker)
                                     benedict-introspect-max-result-characters)))
                  serialized)))
          (benedict-tool-result :content content :meta value)))
    (error (benedict-tool-result-error (error-message-string error)
                                       (list :condition (car error))))))

(benedict-deftool describe
  :label "Describe Emacs API"
  :description "Inspect the live Emacs image. Give name and kind for function/variable documentation, or pattern and optional kind for bounded apropos matches."
  :parameters '((kind :type string :enum ("function" "variable"))
                (name :type string) (pattern :type string) (max_results :type integer))
  :sync t :handler #'benedict-introspect--handler)

(provide 'benedict-introspect)
;;; benedict-introspect.el ends here
