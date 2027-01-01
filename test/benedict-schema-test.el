;;; benedict-schema-test.el --- Tests for the parameter DSL compiler  -*- lexical-binding: t; -*-

;;; Commentary:

;; Every fixture is asserted twice: once against the expected plist, and once
;; through `json-serialize' to the expected JSON.  The second assertion is the
;; one that earns its keep -- a symbol where a string belongs, or a list where a
;; vector belongs, produces a plist that satisfies `equal' and then signals at
;; request time, a long way from here.

;;; Code:

(require 'ert)
(require 'benedict-schema)

(defconst benedict-schema-test-cases
  '(("a required and an optional parameter"
     ((form :type string :required t :description "A single Emacs Lisp form.")
      (quiet :type boolean))
     (:type "object"
      :properties (:form (:type "string" :description "A single Emacs Lisp form.")
                   :quiet (:type "boolean"))
      :required ["form"])
     "{\"type\":\"object\",\"properties\":{\"form\":{\"type\":\"string\",\"description\":\"A single Emacs Lisp form.\"},\"quiet\":{\"type\":\"boolean\"}},\"required\":[\"form\"]}")

    ("no parameters at all"
     ()
     (:type "object" :properties nil)
     "{\"type\":\"object\",\"properties\":{}}")

    ("nothing required omits the key entirely"
     ((path :type string))
     (:type "object" :properties (:path (:type "string")))
     "{\"type\":\"object\",\"properties\":{\"path\":{\"type\":\"string\"}}}")

    ("required preserves declaration order"
     ((b :type string :required t)
      (a :type string)
      (c :type integer :required t))
     (:type "object"
      :properties (:b (:type "string") :a (:type "string") :c (:type "integer"))
      :required ["b" "c"])
     "{\"type\":\"object\",\"properties\":{\"b\":{\"type\":\"string\"},\"a\":{\"type\":\"string\"},\"c\":{\"type\":\"integer\"}},\"required\":[\"b\",\"c\"]}")

    ("enum members given as symbols become strings"
     ((mode :type string :enum (fast slow)))
     (:type "object" :properties (:mode (:type "string" :enum ["fast" "slow"])))
     "{\"type\":\"object\",\"properties\":{\"mode\":{\"type\":\"string\",\"enum\":[\"fast\",\"slow\"]}}}")

    ("enum given as a vector of strings and numbers"
     ((level :type number :enum ["low" 2]))
     (:type "object" :properties (:level (:type "number" :enum ["low" 2])))
     "{\"type\":\"object\",\"properties\":{\"level\":{\"type\":\"number\",\"enum\":[\"low\",2]}}}")

    ("array of scalars"
     ((tags :type array :items (:type string)))
     (:type "object" :properties (:tags (:type "array" :items (:type "string"))))
     "{\"type\":\"object\",\"properties\":{\"tags\":{\"type\":\"array\",\"items\":{\"type\":\"string\"}}}}")

    ("array of objects, with the object's own required array"
     ((edits :type array
             :required t
             :items (:type object
                     :properties ((old :type string :required t)
                                  (new :type string :required t)))))
     (:type "object"
      :properties (:edits (:type "array"
                           :items (:type "object"
                                   :properties (:old (:type "string")
                                                :new (:type "string"))
                                   :required ["old" "new"])))
      :required ["edits"])
     "{\"type\":\"object\",\"properties\":{\"edits\":{\"type\":\"array\",\"items\":{\"type\":\"object\",\"properties\":{\"old\":{\"type\":\"string\"},\"new\":{\"type\":\"string\"}},\"required\":[\"old\",\"new\"]}}},\"required\":[\"edits\"]}")

    ("nested object required does not escape to the top level"
     ((config :type object
              :properties ((host :type string :required t)
                           (port :type integer))))
     (:type "object"
      :properties (:config (:type "object"
                            :properties (:host (:type "string")
                                         :port (:type "integer"))
                            :required ["host"])))
     "{\"type\":\"object\",\"properties\":{\"config\":{\"type\":\"object\",\"properties\":{\"host\":{\"type\":\"string\"},\"port\":{\"type\":\"integer\"}},\"required\":[\"host\"]}}}")

    ("an object with no declared properties is unconstrained"
     ((bag :type object))
     (:type "object" :properties (:bag (:type "object")))
     "{\"type\":\"object\",\"properties\":{\"bag\":{\"type\":\"object\"}}}")

    ("unrecognized keys pass through in declaration order"
     ((limit :type integer :minimum 1 :maximum 100)
      (name :type string :minLength 3))
     (:type "object"
      :properties (:limit (:type "integer" :minimum 1 :maximum 100)
                   :name (:type "string" :minLength 3)))
     "{\"type\":\"object\",\"properties\":{\"limit\":{\"type\":\"integer\",\"minimum\":1,\"maximum\":100},\"name\":{\"type\":\"string\",\"minLength\":3}}}")

    ("eval-elisp required argument"
     ((form :type string :required t :description "A single Emacs Lisp form."))
     (:type "object" :properties (:form (:type "string" :description "A single Emacs Lisp form."))
      :required ["form"])
     "{\"type\":\"object\",\"properties\":{\"form\":{\"type\":\"string\",\"description\":\"A single Emacs Lisp form.\"}},\"required\":[\"form\"]}")

    ("boolean defaults"
     ((strict :type boolean :default :false) (loose :type boolean :default t))
     (:type "object" :properties (:strict (:type "boolean" :default :false)
                                  :loose (:type "boolean" :default t)))
     "{\"type\":\"object\",\"properties\":{\"strict\":{\"type\":\"boolean\",\"default\":false},\"loose\":{\"type\":\"boolean\",\"default\":true}}}"))
  "Fixtures of (LABEL PARAMETERS EXPECTED-PLIST EXPECTED-JSON).")

(ert-deftest benedict-schema-compiles-and-serializes-fixtures ()
  "Each compiled plist has the expected shape and JSON representation."
  (pcase-dolist (`(,label ,parameters ,expected ,json) benedict-schema-test-cases)
    (ert-info (label)
      (let* ((schema (benedict-schema-compile parameters))
             (serialized (benedict-schema-serialize schema)))
        (should (equal schema expected))
        (should (equal serialized json))
        (should (json-parse-string serialized))))))

(ert-deftest benedict-schema-fragment-compiles-a-bare-node ()
  (should (equal (benedict-schema-compile-fragment '(:type string))
                 '(:type "string")))
  (should (equal (benedict-schema-compile-fragment
                  '(:type array :items (:type integer)))
                 '(:type "array" :items (:type "integer")))))

;;;; Rejected input

(ert-deftest benedict-schema-rejects-invalid-parameters ()
  (pcase-dolist (`(,label ,parameters)
                 '(("missing type" ((a :description "no type")))
                   ("unknown type" ((a :type int)))
                   ("string type" ((a :type "string")))
                   ("not a list" not-a-list)
                   ("malformed parameter" ("name" :type string))
                   ("missing value" ((a :type string :required)))
                   ("array without items" ((tags :type array)))
                   ("items on string" ((a :type string :items (:type string))))
                   ("properties on string" ((a :type string :properties ((b :type string)))))
                   ("nil enum" ((a :type string :enum (nil))))
                   ("nested enum" ((a :type string :enum ((nested list)))))))
    (ert-info (label)
      (should-error (benedict-schema-compile parameters) :type 'benedict-schema-error))))

(provide 'benedict-schema-test)

;;; benedict-schema-test.el ends here
