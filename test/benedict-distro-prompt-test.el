;;; benedict-distro-prompt-test.el --- Outbound distro instructions  -*- lexical-binding: t; -*-

;;; Code:
(require 'ert)
(require 'test-helper)
(require 'benedict-distro)
(require 'benedict-api-openai-responses)

(defconst benedict-distro-prompt-test--tools (benedict-tool-list))

(defun benedict-distro-prompt-test--send (session script)
  "Submit through SESSION and return the serialized Responses body from SCRIPT."
  (benedict-session-submit session "Hello")
  (benedict-test-drain)
  (should-not (benedict-session-last-error session))
  (let ((request (benedict-provider-fake-last-request script)))
    (should request)
    (json-parse-string (benedict-api-openai-responses--build request (plist-get request :model))
                       :object-type 'plist :array-type 'list)))

(ert-deftest benedict-distro-prompt-wire-fresh-switch-resume ()
  "Fresh and resumed requests report their actual environment and offered tools."
  (benedict-test-with-clean-registries
    (dolist (tool benedict-distro-prompt-test--tools) (benedict-tool-register tool))
    (benedict-test-with-manual-defer
      (benedict-test-with-store-dir store
        (let* ((root (make-temp-file "benedict-prompt-" t))
               (script (benedict-provider-fake-script
                        '(((:text "one")) ((:text "two")) ((:text "three")))))
               (process-environment (copy-sequence process-environment))
               (rules (expand-file-name "benedict/AGENTS.md" root))
               (one (benedict-provider-fake-model script :id "model-one"))
               (two (benedict-provider-fake-model script :id "model-two"))
               session)
          (unwind-protect
              (progn
                (setenv "XDG_CONFIG_HOME" root)
                (make-directory (file-name-directory rules))
                (write-region "My global rule" nil rules nil 'silent)
                (setq session (benedict-distro-new-session :store-directory store :directory root :model one))
                (let* ((id (benedict-session-id session))
                       (body (benedict-distro-prompt-test--send session script))
                       (prompt (plist-get body :instructions))
                       (names (mapcar (lambda (tool) (plist-get tool :name)) (plist-get body :tools))))
                  (dolist (value (list (file-name-as-directory root) "model-one" (symbol-name system-type) emacs-version))
                    (should (string-search value prompt)))
                  (should (string-search "My global rule" prompt))
                  (delete-file rules)
                  (should (member "read-file" names))
                  (should-not (member "eval-elisp" names))
                  (should-not (string-search "eval-elisp" prompt))
                  (setf (benedict-session-model session) two)
                  (let ((prompt (plist-get (benedict-distro-prompt-test--send session script) :instructions)))
                    (should-not (string-search "My global rule" prompt))
                    (should (string-search "model-two" prompt))
                    (should-not (string-search "model-one" prompt)))
                  (benedict-store-close-session session)
                  (setq session (benedict-distro-resume-session id :store-directory store :model one :configure 'coding-with-eval))
                  (let* ((body (benedict-distro-prompt-test--send session script))
                         (names (mapcar (lambda (tool) (plist-get tool :name)) (plist-get body :tools))))
                    (should (string-search "model-one" (plist-get body :instructions)))
                    (should (string-search (file-name-as-directory root) (plist-get body :instructions)))
                    (should (member "eval-elisp" names)))))
            (when session (benedict-store-close-session session))
            (delete-directory root t)))))))

(ert-deftest benedict-distro-prompt-wire-replacements ()
  "Nil, text, functions, and the two default components replace instructions."
  (benedict-test-with-clean-registries
    (benedict-test-with-manual-defer
      (benedict-test-with-store-dir store
        (let* ((root (make-temp-file "benedict-prompt-" t))
               (script (benedict-provider-fake-script
                        '(((:text "one")) ((:text "two")) ((:text "three")) ((:text "four")) ((:text "five")))))
               (model (benedict-provider-fake-model script :id "replacement")) session)
          (unwind-protect
              (progn
                (should-not (benedict-session-system-prompt (benedict-session-create :model model)))
                (setq session (benedict-distro-new-session :store-directory store :directory root :model model
                                                           :configure #'ignore :system-prompt nil))
                (let ((id (benedict-session-id session)))
                  (should-not (plist-member (benedict-distro-prompt-test--send session script) :instructions))
                  (setf (benedict-session-system-prompt session) "Only this")
                  (should (equal "Only this" (plist-get (benedict-distro-prompt-test--send session script) :instructions)))
                  (setf (benedict-session-system-prompt session)
                        (lambda (request) (concat "Function: " (benedict-model-id (plist-get request :model)))))
                  (should (equal "Function: replacement" (plist-get (benedict-distro-prompt-test--send session script) :instructions)))
                  (benedict-store-close-session session)
                  (setq session (benedict-distro-resume-session id :store-directory store :model model :configure #'ignore :system-prompt nil))
                  (should-not (plist-member (benedict-distro-prompt-test--send session script) :instructions))
                  (benedict-store-close-session session)
                  (let ((benedict-distro-environment-prompt-function (lambda (_request) "ENV"))
                        (benedict-distro-coding-prompt "CODE"))
                    (setq session (benedict-distro-resume-session id :store-directory store :model model :configure #'ignore))
                    (should (equal "ENV\n\nCODE" (plist-get (benedict-distro-prompt-test--send session script) :instructions))))))
            (when session (benedict-store-close-session session))
            (delete-directory root t)))))))

(ert-deftest benedict-distro-prompt-wire-constructor-overrides-and-routing ()
  "Constructor overrides and request routing are reflected on the wire."
  (benedict-test-with-clean-registries
    (benedict-test-with-manual-defer
      (benedict-test-with-store-dir store
        (let* ((root (make-temp-file "benedict-prompt-" t))
               (script (benedict-provider-fake-script
                        '(((:text "one")) ((:text "two")) ((:text "three")))))
               (first (benedict-provider-fake-model script :id "first-model"))
               (routed (benedict-provider-fake-model script :id "routed-model")) session)
          (unwind-protect
              (progn
                (setq session (benedict-distro-new-session
                               :store-directory store :directory root :model first
                               :configure (lambda (s)
                                            (benedict-session-add-hook
                                             s 'benedict-request-filter-functions
                                             (lambda (request _model _session)
                                               (plist-put request :model routed))))))
                (let* ((id (benedict-session-id session))
                       (body (benedict-distro-prompt-test--send session script)))
                  (should (equal (plist-get body :model) "routed-model"))
                  (should (string-search "routed-model" (plist-get body :instructions)))
                  (benedict-store-close-session session)
                  (setq session (benedict-distro-resume-session
                                 id :store-directory store :model first :configure #'ignore
                                 :system-prompt "Explicit text"))
                  (should (equal (plist-get (benedict-distro-prompt-test--send session script)
                                            :instructions) "Explicit text"))
                  (benedict-store-close-session session)
                  (setq session (benedict-distro-resume-session
                                 id :store-directory store :model first :configure #'ignore
                                 :system-prompt (lambda (request)
                                                  (concat "Only " (benedict-model-id
                                                                   (plist-get request :model))))))
                  (should (equal (plist-get (benedict-distro-prompt-test--send session script)
                                            :instructions) "Only first-model"))))
            (when session (benedict-store-close-session session))
            (delete-directory root t)))))))

(ert-deftest benedict-distro-prompt-wire-request-filter-composes ()
  "Ordinary request filters receive text and can replace it without hidden text."
  (benedict-test-with-clean-registries
    (benedict-test-with-manual-defer
      (benedict-test-with-store-dir store
        (let* ((root (make-temp-file "benedict-prompt-" t))
               (script (benedict-provider-fake-script '(((:text "one")) ((:text "two")))))
               (model (benedict-provider-fake-model script :id "filter-model")) session)
          (unwind-protect
              (progn
                (setq session (benedict-distro-new-session
                               :store-directory store :directory root :model model
                               :configure (lambda (s)
                                            (benedict-session-add-hook
                                             s 'benedict-request-filter-functions
                                             (lambda (request _model _session)
                                               (let ((text (plist-get request :system-prompt)))
                                                 (unless (and (stringp text) (string-search "filter-model" text))
                                                   (error "Filter did not receive generated text"))
                                                 (plist-put request :system-prompt "FILTER ONLY")))))))
                (should (equal "FILTER ONLY" (plist-get (benedict-distro-prompt-test--send session script) :instructions)))
                (let ((id (benedict-session-id session)))
                  (benedict-store-close-session session)
                  (setq session (benedict-distro-resume-session
                                 id :store-directory store :model model
                                 :configure (lambda (s) (setf (benedict-session-system-prompt s) nil))))
                  (should-not (plist-member (benedict-distro-prompt-test--send session script) :instructions))))
            (when session (benedict-store-close-session session))
            (delete-directory root t)))))))

(ert-deftest benedict-distro-prompt-tool-selection-resolved-once ()
  "Generating a prompt does not evaluate dynamic tool selection twice."
  (benedict-test-with-clean-registries
    (benedict-test-with-manual-defer
      (benedict-test-with-store-dir store
        (let* ((root (make-temp-file "benedict-prompt-" t))
               (script (benedict-provider-fake-script '(((:text "one")))))
               (model (benedict-provider-fake-model script :id "once"))
               (calls 0) session)
          (unwind-protect
              (progn
                (setq session (benedict-distro-new-session
                               :store-directory store :directory root :model model
                               :configure (lambda (s)
                                            (setf (benedict-session-tool-selection s)
                                                  (lambda (_) (cl-incf calls) nil)))))
                (benedict-distro-prompt-test--send session script)
                (should (= calls 1)))
            (when session (benedict-store-close-session session))
            (delete-directory root t)))))))

(defun benedict-distro-prompt-test--routed-addition (placement)
  "Check serialized routed instructions with additive PLACEMENT."
  (benedict-test-with-clean-registries
    (benedict-test-with-manual-defer
      (benedict-test-with-store-dir store
        (let* ((root (make-temp-file "benedict-prompt-" t))
               (script (benedict-provider-fake-script '(((:text "done")))))
               (first (benedict-provider-fake-model script :id "first-model"))
               (routed (benedict-provider-fake-model script :id "routed-model"))
               (addition "User guidance mentioning first-model.\n") session)
          (unwind-protect
              (progn
                (setq session (benedict-distro-new-session
                               :store-directory store :directory root :model first
                               :configure (lambda (s)
                                            (benedict-session-add-hook
                                             s 'benedict-request-filter-functions
                                             (lambda (request _model _session)
                                               (let ((prompt (plist-get request :system-prompt)))
                                                 (setq request (plist-put request :model routed))
                                                 (plist-put request :system-prompt
                                                            (pcase placement
                                                              ('prepend (concat addition prompt))
                                                              ('append (concat prompt addition))
                                                              ('both (concat addition prompt addition))))))))))
                (let* ((body (benedict-distro-prompt-test--send session script))
                       (default-directory (file-name-as-directory root))
                       (generated (benedict-distro-default-prompt
                                   (list :model routed :session session)))
                       (expected (pcase placement
                                   ('prepend (concat addition generated))
                                   ('append (concat generated addition))
                                   ('both (concat addition generated addition)))))
                  (should (equal (plist-get body :model) "routed-model"))
                  (should (equal (plist-get body :instructions) expected))))
            (when session (benedict-store-close-session session))
            (delete-directory root t)))))))

(ert-deftest benedict-distro-prompt-wire-route-after-prepending ()
  "Prepending guidance does not leave the original model in generated text."
  (benedict-distro-prompt-test--routed-addition 'prepend))

(ert-deftest benedict-distro-prompt-wire-route-after-appending ()
  "Appending guidance does not leave the original model in generated text."
  (benedict-distro-prompt-test--routed-addition 'append))

(ert-deftest benedict-distro-prompt-wire-route-with-both-additions ()
  "Guidance on both sides of generated text stays unchanged after routing."
  (benedict-distro-prompt-test--routed-addition 'both))

(ert-deftest benedict-distro-prompt-wire-route-respects-wholesale-overrides ()
  "Routing never restores a replaced prompt, even when replacement is nil."
  (benedict-test-with-clean-registries
    (benedict-test-with-manual-defer
      (benedict-test-with-store-dir store
        (let* ((root (make-temp-file "benedict-prompt-" t))
               (script (benedict-provider-fake-script
                        '(((:text "one")) ((:text "two")) ((:text "three")))))
               (first (benedict-provider-fake-model script :id "first-model"))
               (routed (benedict-provider-fake-model script :id "routed-model"))
               (replacement "ONLY first-model") session)
          (unwind-protect
              (progn
                (setq session (benedict-distro-new-session
                               :store-directory store :directory root :model first
                               :configure (lambda (s)
                                            (benedict-session-add-hook
                                             s 'benedict-request-filter-functions
                                             (lambda (request _model _session)
                                               (setq request (plist-put request :model routed))
                                               (plist-put request :system-prompt replacement))))))
                (should (equal "ONLY first-model"
                               (plist-get (benedict-distro-prompt-test--send session script) :instructions)))
                (setq replacement nil)
                (should-not (plist-member (benedict-distro-prompt-test--send session script) :instructions))
                (setq replacement "Altered generated text: Model: first-model")
                (should (equal replacement
                               (plist-get (benedict-distro-prompt-test--send session script) :instructions))))
            (when session (benedict-store-close-session session))
            (delete-directory root t)))))))

(ert-deftest benedict-distro-prompt-wire-route-preserves-nil-generated-prompt ()
  "An absent generated prompt is not used as a marker to insert hidden text."
  (benedict-test-with-clean-registries
    (benedict-test-with-manual-defer
      (benedict-test-with-store-dir store
        (let* ((root (make-temp-file "benedict-prompt-" t))
               (script (benedict-provider-fake-script '(((:text "done")))))
               (first (benedict-provider-fake-model script :id "first-model"))
               (routed (benedict-provider-fake-model script :id "routed-model")) session)
          (unwind-protect
              (progn
                (setq session (benedict-distro-new-session
                               :store-directory store :directory root :model first
                               :system-prompt (lambda (context)
                                                (when (eq (plist-get context :model) routed)
                                                  "unexpected hidden text"))
                               :configure (lambda (s)
                                            (benedict-session-add-hook
                                             s 'benedict-request-filter-functions
                                             (lambda (request _model _session)
                                               (plist-put request :model routed))))))
                (should-not (plist-member (benedict-distro-prompt-test--send session script) :instructions)))
            (when session (benedict-store-close-session session))
            (delete-directory root t)))))))

(ert-deftest benedict-distro-prompt-wire-route-generator-removes-its-text ()
  "A routed generator returning nil leaves additive guidance intact."
  (benedict-test-with-clean-registries
    (benedict-test-with-manual-defer
      (benedict-test-with-store-dir store
        (let* ((root (make-temp-file "benedict-prompt-" t))
               (script (benedict-provider-fake-script '(((:text "one")) ((:text "two")))))
               (first (benedict-provider-fake-model script :id "first-model"))
               (routed (benedict-provider-fake-model script :id "routed-model"))
               (addition "User first-model") (add t) session)
          (unwind-protect
              (progn
                (setq session (benedict-distro-new-session
                               :store-directory store :directory root :model first
                               :system-prompt (lambda (context)
                                                (unless (eq (plist-get context :model) routed)
                                                  "Generated first-model"))
                               :configure (lambda (s)
                                            (benedict-session-add-hook
                                             s 'benedict-request-filter-functions
                                             (lambda (request _model _session)
                                               (setq request (plist-put request :model routed))
                                               (if add
                                                   (plist-put request :system-prompt
                                                              (concat addition (plist-get request :system-prompt)))
                                                 request))))))
                (should (equal addition
                               (plist-get (benedict-distro-prompt-test--send session script) :instructions)))
                (setq add nil)
                (should-not (plist-member (benedict-distro-prompt-test--send session script) :instructions)))
            (when session (benedict-store-close-session session))
            (delete-directory root t)))))))

(ert-deftest benedict-distro-prompt-wire-route-ambiguous-copy-stays-unchanged ()
  "Do not rewrite either copy when the generated span is ambiguous."
  (benedict-test-with-clean-registries
    (benedict-test-with-manual-defer
      (benedict-test-with-store-dir store
        (let* ((root (make-temp-file "benedict-prompt-" t))
               (script (benedict-provider-fake-script '(((:text "done")))))
               (first (benedict-provider-fake-model script :id "first-model"))
               (routed (benedict-provider-fake-model script :id "routed-model"))
               expected session)
          (unwind-protect
              (progn
                (setq session (benedict-distro-new-session
                               :store-directory store :directory root :model first
                               :configure (lambda (s)
                                            (benedict-session-add-hook
                                             s 'benedict-request-filter-functions
                                             (lambda (request _model _session)
                                               (setq expected (concat (plist-get request :system-prompt)
                                                                      "\nCOPY\n" (plist-get request :system-prompt))
                                                     request (plist-put request :model routed))
                                               (plist-put request :system-prompt expected))))))
                (let ((body (benedict-distro-prompt-test--send session script)))
                  (should (equal expected (plist-get body :instructions)))))
            (when session (benedict-store-close-session session))
            (delete-directory root t)))))))

(ert-deftest benedict-distro-prompt-wire-route-empty-source ()
  "An empty source is refreshed only when the whole prompt remains empty."
  (benedict-test-with-clean-registries
    (benedict-test-with-manual-defer
      (benedict-test-with-store-dir store
        (let* ((root (make-temp-file "benedict-prompt-" t))
               (script (benedict-provider-fake-script '(((:text "one")) ((:text "two")))))
               (first (benedict-provider-fake-model script :id "first-model"))
               (routed (benedict-provider-fake-model script :id "routed-model"))
               (override t) session)
          (unwind-protect
              (progn
                (setq session (benedict-distro-new-session
                               :store-directory store :directory root :model first
                               :system-prompt (lambda (context)
                                                (if (eq (plist-get context :model) routed)
                                                    "Routed text" ""))
                               :configure (lambda (s)
                                            (benedict-session-add-hook
                                             s 'benedict-request-filter-functions
                                             (lambda (request _model _session)
                                               (setq request (plist-put request :model routed))
                                               (if override
                                                   (plist-put request :system-prompt "Only first-model")
                                                 request))))))
                (should (equal "Only first-model"
                               (plist-get (benedict-distro-prompt-test--send session script) :instructions)))
                (setq override nil)
                (should (equal "Routed text"
                               (plist-get (benedict-distro-prompt-test--send session script) :instructions))))
            (when session (benedict-store-close-session session))
            (delete-directory root t)))))))

(provide 'benedict-distro-prompt-test)
;;; benedict-distro-prompt-test.el ends here
