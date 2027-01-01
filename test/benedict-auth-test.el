;;; benedict-auth-test.el --- Tests for the credential store  -*- lexical-binding: t; -*-

;;; Commentary:

;; Every test here points `benedict-auth-file' at a temporary directory before
;; it does anything else.  A suite that reads the developer's real credentials
;; would pass on one machine, and a suite that WROTE them would be a bug worth
;; more than the test.

;;; Code:

(require 'ert)
(require 'test-helper)

(defmacro benedict-auth-test--with-file (&rest body)
  "Evaluate BODY with the credential file inside a fresh temporary directory.

The file's parent directories do not exist yet, so the code under test is
the thing that creates them -- which is what makes the mode assertions
mean anything.  Logging is off: these tests are not about it, and the
unparsable-file case logs at a level that would otherwise print."
  (declare (indent 0) (debug body))
  (let ((root (make-symbol "root")))
    `(let* ((,root (file-name-as-directory (make-temp-file "benedict-auth-" t)))
            (benedict-auth-file
             (expand-file-name "config/benedict/auth.json" ,root))
            (benedict-log-level nil)
            (benedict-log-echo-level nil))
       (unwind-protect (progn ,@body)
         (delete-directory ,root t)))))

(defmacro benedict-auth-test--with-provider (auth &rest body)
  "Register a provider whose `:auth' is AUTH, evaluate BODY, then remove it."
  (declare (indent 1) (debug (form body)))
  `(unwind-protect
       (progn
         (benedict-defprovider benedict-test-auth-provider
           :name "Auth test provider"
           :base-url "https://example.invalid/v1"
           :api 'benedict-test-auth-api
           :auth ,auth)
         ,@body)
     (benedict-provider-unregister 'benedict-test-auth-provider)))

(defmacro benedict-auth-test--with-environment (settings &rest body)
  "Evaluate BODY with SETTINGS, a list of \"NAME=VALUE\" strings, in the environment.
`process-environment' is rebound rather than mutated, so nothing leaks
into the next test or into the process that runs the suite."
  (declare (indent 1) (debug (form body)))
  `(let ((process-environment (append ,settings process-environment)))
     ,@body))

(defun benedict-auth-test--write (json)
  "Write JSON, a string, to the credential file, creating its directory."
  (let ((directory (file-name-directory benedict-auth-file)))
    (unless (file-directory-p directory)
      (make-directory directory t)))
  (write-region json nil benedict-auth-file nil 'silent))

(defun benedict-auth-test--resolve (provider)
  "Resolve PROVIDER and return the (AUTH ERROR) list its callback received."
  (let ((received 'never-called))
    (benedict-auth-resolve provider
                           (lambda (auth error) (setq received (list auth error))))
    received))

(defconst benedict-auth-test-legacy-json
  "{\"benedict-test-auth-provider\":{\"legacy\":{\"scopes\":[\"one\",\"two\"],\
\"verified\":true,\"active\":false,\"revoked\":null}}}"
  "An untagged entry with several JSON types that must survive a write.")

;;;; API key round trip

(ert-deftest benedict-auth-stores-a-key-and-resolves-it ()
  "Storing an API key and resolving the provider yields that key."
  (benedict-auth-test--with-file
    (benedict-auth-test--with-provider
        (benedict-auth-env-api-key :name "Test key" :env '("BENEDICT_TEST_KEY"))
      (benedict-auth-set-api-key 'benedict-test-auth-provider "sk-stored")
      (should (equal (benedict-auth-credential-api-key
                      (benedict-auth-read 'benedict-test-auth-provider))
                     "sk-stored"))
      (should (equal (benedict-auth-test--resolve 'benedict-test-auth-provider)
                     '((:api-key "sk-stored") nil))))))

;;;; The file on disk

(ert-deftest benedict-auth-writes-the-file-unreadable-to-anyone-else ()
  "A credential file readable by other users is a leaked credential."
  (benedict-auth-test--with-file
    (benedict-auth-set-api-key 'benedict-test-auth-provider "sk-secret")
    (should (equal (file-modes benedict-auth-file) #o600))
    (should (equal (file-modes (file-name-directory benedict-auth-file)) #o700))))

(ert-deftest benedict-auth-modify-is-given-the-current-credential ()
  "The read half of read-modify-write happens inside the lock, not before it."
  (benedict-auth-test--with-file
    (let ((seen 'never-called))
      (benedict-auth-set-api-key 'benedict-test-auth-provider "first")
      (benedict-auth-modify 'benedict-test-auth-provider
                            (lambda (current)
                              (setq seen current)
                              (benedict-auth-api-key-credential "second")))
      (should (equal (benedict-auth-credential-api-key seen) "first"))
      (should (equal (benedict-auth-credential-api-key
                      (benedict-auth-read 'benedict-test-auth-provider))
                     "second")))))

(ert-deftest benedict-auth-modify-passes-the-new-credential-to-its-callback ()
  (benedict-auth-test--with-file
    (let ((received 'never-called))
      (benedict-auth-set-api-key 'benedict-test-auth-provider "sk-1"
                                 (lambda (credential) (setq received credential)))
      (should (equal (benedict-auth-credential-api-key received) "sk-1")))))

(ert-deftest benedict-auth-delete-removes-only-its-own-entry ()
  (benedict-auth-test--with-file
    (benedict-auth-set-api-key 'one "sk-one")
    (benedict-auth-set-api-key 'two "sk-two")
    (benedict-auth-delete 'one)
    (should-not (benedict-auth-read 'one))
    (should (equal (benedict-auth-credential-api-key (benedict-auth-read 'two))
                   "sk-two"))))

(ert-deftest benedict-auth-read-returns-nil-for-a-provider-with-nothing-stored ()
  (benedict-auth-test--with-file
    (should-not (benedict-auth-read 'benedict-test-auth-provider))
    (should-not (benedict-auth-list))))

;;;; Entries this version does not understand

(ert-deftest benedict-auth-preserves-entries-it-does-not-understand ()
  "Updates to one provider preserve unrelated entries and their JSON types."
  (benedict-auth-test--with-file
    (benedict-auth-test--write benedict-auth-test-legacy-json)
    (let ((expected '(:legacy (:scopes ["one" "two"] :verified t
                              :active :false :revoked :null))))
      (benedict-auth-set-api-key 'another "sk-new")
      (should (equal (benedict-auth-read 'benedict-test-auth-provider) expected))
      (benedict-auth-delete 'another)
      (should (equal (benedict-auth-read 'benedict-test-auth-provider) expected)))))

(ert-deftest benedict-auth-ignores-an-entry-in-a-shape-it-does-not-know ()
  "An unreadable entry is not a credential, so it does not own its provider.

It cannot be used and it cannot be reported as a mismatch either, because
nothing here knows what it is.  Resolution therefore continues to the
environment, and never signals."
  (benedict-auth-test--with-file
    (benedict-auth-test--write benedict-auth-test-legacy-json)
    (should-not (benedict-auth-credential-type
                 (benedict-auth-read 'benedict-test-auth-provider)))
    (benedict-auth-test--with-provider
        (benedict-auth-env-api-key :name "Gemini key" :env '("BENEDICT_TEST_KEY"))
      (benedict-auth-test--with-environment '("BENEDICT_TEST_KEY=sk-env")
        (should (equal (benedict-auth-test--resolve 'benedict-test-auth-provider)
                       '((:api-key "sk-env") nil)))))))

(ert-deftest benedict-auth-list-reports-what-it-cannot-read ()
  "An entry with no recognizable type is listed with a nil type, not hidden.
A credential the user believes is stored, and that nothing can use, is
worth being able to see."
  (benedict-auth-test--with-file
    (benedict-auth-test--write benedict-auth-test-legacy-json)
    (should (equal (benedict-auth-list)
                   '((:provider benedict-test-auth-provider :type nil))))))

;;;; Listing leaks nothing

(ert-deftest benedict-auth-list-shows-no-secrets ()
  "`benedict-auth-list' is the safe half of the store, and has to stay safe.
Its output is meant for a user, a frontend, or a model."
  (benedict-auth-test--with-file
    (benedict-auth-set-api-key 'one "sk-do-not-print-me")
    (benedict-auth-modify 'two (lambda (_) '(:type "other" :secret "hidden")))
    (should (equal (benedict-auth-list)
                   '((:provider one :type api-key)
                     (:provider two :type nil))))))

;;;; Where a credential may come from, and in what order

(ert-deftest benedict-auth-consults-the-environment-only-when-nothing-is-stored ()
  (benedict-auth-test--with-file
    (benedict-auth-test--with-provider
        (benedict-auth-env-api-key :name "Test key" :env '("BENEDICT_TEST_KEY"))
      (benedict-auth-test--with-environment '("BENEDICT_TEST_KEY=sk-env")
        (should (equal (benedict-auth-test--resolve 'benedict-test-auth-provider)
                       '((:api-key "sk-env") nil)))
        (benedict-auth-set-api-key 'benedict-test-auth-provider "sk-stored")
        (should (equal (benedict-auth-test--resolve 'benedict-test-auth-provider)
                       '((:api-key "sk-stored") nil)))))))

(ert-deftest benedict-auth-reads-environment-variables-in-order ()
  "The first variable that is set and non-empty wins; an empty one is unset."
  (benedict-auth-test--with-file
    (benedict-auth-test--with-provider
        (benedict-auth-env-api-key :name "Test key"
                                   :env '("BENEDICT_TEST_FIRST"
                                          "BENEDICT_TEST_SECOND"))
      (benedict-auth-test--with-environment '("BENEDICT_TEST_FIRST=sk-first"
                                              "BENEDICT_TEST_SECOND=sk-second")
        (should (equal (car (benedict-auth-test--resolve
                             'benedict-test-auth-provider))
                       '(:api-key "sk-first"))))
      (benedict-auth-test--with-environment '("BENEDICT_TEST_FIRST="
                                              "BENEDICT_TEST_SECOND=sk-second")
        (should (equal (car (benedict-auth-test--resolve
                             'benedict-test-auth-provider))
                       '(:api-key "sk-second")))))))

(ert-deftest benedict-auth-does-not-fall-back-after-an-unusable-credential ()
  "Falling back after a tagged credential fails could switch accounts."
  (benedict-auth-test--with-file
    (benedict-auth-test--with-provider
        (benedict-auth-env-api-key :name "Test key" :env '("BENEDICT_TEST_KEY"))
      (benedict-auth-test--with-environment '("BENEDICT_TEST_KEY=sk-env")
        (dolist (entry '((:type "other" :secret "hidden") (:type "api_key" :key "")))
          (benedict-auth-modify 'benedict-test-auth-provider (lambda (_) entry))
          (pcase-let ((`(,auth ,error)
                       (benedict-auth-test--resolve 'benedict-test-auth-provider)))
            (should-not auth)
            (should (eq (plist-get error :reason) 'mismatch))))))))

(ert-deftest benedict-auth-reports-an-unparsable-file-rather-than-guessing ()
  "Credentials that exist and cannot be reached are not the same as none."
  (benedict-auth-test--with-file
    (benedict-auth-test--write "{ this is not json")
    (benedict-auth-test--with-provider
        (benedict-auth-env-api-key :name "Test key" :env '("BENEDICT_TEST_KEY"))
      (benedict-auth-test--with-environment '("BENEDICT_TEST_KEY=sk-env")
        (pcase-let ((`(,auth ,error)
                     (benedict-auth-test--resolve 'benedict-test-auth-provider)))
          (should-not auth)
          (should (eq (plist-get error :reason) 'unreadable))
          (should (string-match-p "auth.json" (plist-get error :error))))))
    ;; The reading half is quiet about it, so that a frontend listing
    ;; credentials does not signal on a file it did not write.
    (should-not (benedict-auth-read 'benedict-test-auth-provider))
    (should-not (benedict-auth-list))
    (should-error (benedict-auth-set-api-key 'another "sk-new")
                  :type 'benedict-auth-error)
    (should (equal (with-temp-buffer
                     (insert-file-contents benedict-auth-file)
                     (buffer-string))
                   "{ this is not json"))))

;;;; The resolution contract

(ert-deftest benedict-auth-reports-a-missing-credential-through-the-callback ()
  "Resolution never signals for a missing credential; its caller is a stream.

The message has to be actionable: it names the credential and the
environment variable, because the person reading it is being asked to
supply one."
  (benedict-auth-test--with-file
    (benedict-auth-test--with-provider
        (benedict-auth-env-api-key :name "Vercel AI Gateway API key"
                                   :env '("BENEDICT_TEST_KEY"))
      (pcase-let ((`(,auth ,error)
                   (benedict-auth-test--resolve 'benedict-test-auth-provider)))
        (should-not auth)
        (should (eq (plist-get error :reason) 'missing))
        (should (string-match-p "Vercel AI Gateway API key" (plist-get error :error)))
        (should (string-match-p "BENEDICT_TEST_KEY" (plist-get error :error)))))))

(ert-deftest benedict-auth-resolves-a-provider-that-needs-nothing ()
  "The fake provider authenticates nothing, and that is a success, not a gap."
  (benedict-auth-test--with-file
    (benedict-auth-test--with-provider nil
      (should (equal (benedict-auth-test--resolve 'benedict-test-auth-provider)
                     '(nil nil))))))

(ert-deftest benedict-auth-accepts-a-provider-struct-or-an-id ()
  (benedict-auth-test--with-file
    (benedict-auth-test--with-provider
        (benedict-auth-env-api-key :name "Test key" :env '("BENEDICT_TEST_KEY"))
      (benedict-auth-test--with-environment '("BENEDICT_TEST_KEY=sk-env")
        (should (equal (benedict-auth-test--resolve
                        (benedict-provider-get 'benedict-test-auth-provider))
                       (benedict-auth-test--resolve
                        'benedict-test-auth-provider)))))))

(ert-deftest benedict-auth-signals-for-a-provider-that-is-not-registered ()
  "An unregistered provider is a programming error, not a credential problem."
  (benedict-auth-test--with-file
    (should-error (benedict-auth-resolve 'benedict-test-no-such-provider #'ignore)
                  :type 'benedict-provider-unknown)))

;;;; The auth value type

(ert-deftest benedict-auth-refuses-a-value-with-a-fourth-field ()
  "Provider configuration does not belong in an auth value."
  (should (equal (benedict-auth-check-value '(:api-key "k")) '(:api-key "k")))
  (should (benedict-auth-check-value
           '(:api-key "k" :headers (("X-Foo" . "bar")) :base-url "https://x")))
  (should-error (benedict-auth-check-value '(:api-key "k" :organization "acme"))
                :type 'benedict-auth-invalid-value))

;;;; Locking

(ert-deftest benedict-auth-holds-the-lock-across-read-modify-write ()
  "The lock is held while FUNCTION runs."
  (benedict-auth-test--with-file
    (let ((lock (concat benedict-auth-file ".lock"))
          (held nil))
      (benedict-auth-modify 'benedict-test-auth-provider
                            (lambda (_current)
                              (setq held (file-directory-p lock))
                              (benedict-auth-api-key-credential "sk-1")))
      (should held)
      (should-not (file-exists-p lock)))))

(ert-deftest benedict-auth-releases-the-lock-when-modify-signals ()
  "A failed write must not leave the credentials permanently unwritable."
  (benedict-auth-test--with-file
    (let ((lock (concat benedict-auth-file ".lock")))
      (should-error (benedict-auth-modify 'benedict-test-auth-provider
                                          (lambda (_) (error "Update failed")))
                    :type 'error)
      (should-not (file-exists-p lock))
      (should-not (benedict-auth-read 'benedict-test-auth-provider)))))

(ert-deftest benedict-auth-signals-when-another-process-holds-the-lock ()
  (benedict-auth-test--with-file
    (let ((lock (concat benedict-auth-file ".lock"))
          (benedict-auth-lock-timeout 0.1))
      (make-directory lock t)
      (unwind-protect
          (should-error (benedict-auth-set-api-key 'benedict-test-auth-provider "x")
                        :type 'benedict-auth-locked)
        (delete-directory lock t)))))

(ert-deftest benedict-auth-breaks-a-lock-that-was-abandoned ()
  "An Emacs that died holding the lock must not wedge credentials forever."
  (benedict-auth-test--with-file
    (let ((lock (concat benedict-auth-file ".lock"))
          (benedict-auth-lock-timeout 0.1)
          (benedict-auth-lock-stale-seconds 60))
      (make-directory lock t)
      (set-file-times lock (time-subtract nil 3600))
      (benedict-auth-set-api-key 'benedict-test-auth-provider "sk-after")
      (should (equal (benedict-auth-credential-api-key
                      (benedict-auth-read 'benedict-test-auth-provider))
                     "sk-after"))
      (should-not (file-exists-p lock)))))

(provide 'benedict-auth-test)

;;; benedict-auth-test.el ends here
