;;; benedict-auth.el --- Credential store and resolution  -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Scott Trinh

;; Author: Scott Trinh <scott@scotttrinh.com>
;; Version: 0.1.0
;; Package-Requires: ((emacs "29.1") (benedict "0.1.0") (benedict-transport "0.1.0"))
;; Keywords: tools, convenience, ai
;; URL: https://github.com/scotttrinh/benedict

;; This file is not part of GNU Emacs.

;;; Commentary:

;; Where credentials live, and how a provider's credential becomes the three
;; values a request needs.
;;
;; Resolved auth has at most three fields:
;;
;;   (:api-key "..." :headers (("X-Foo" . "bar")) :base-url "https://...")
;;
;; `benedict-auth-check-value' rejects other fields as provider configuration.
;;
;; Note what is NOT here: nothing builds an `Authorization' header.  Which
;; header carries a key, and in what form, is a property of the WIRE PROTOCOL,
;; not of the credential -- Anthropic wants `x-api-key', OpenAI wants a bearer,
;; Google wants a query parameter.  The adapter reads `:api-key' and decides.
;; A credential that needs extra headers of its own supplies them through
;; `:headers', which is a different claim and a rarer one.
;;
;; A tagged credential owns its provider.  Falling back to the environment
;; after a stored credential fails could silently switch accounts.  Untagged
;; entries are ignored during resolution but preserved when writing.

;;; Code:

(require 'cl-lib)
(require 'seq)
(require 'subr-x)
(require 'xdg)
(require 'benedict)
(require 'benedict-log)
(require 'benedict-provider)

;;;; Errors

(define-error 'benedict-auth-error
  "Benedict authentication error"
  'benedict-error)

(define-error 'benedict-auth-locked
  "Could not lock the Benedict credential file"
  'benedict-auth-error)

(define-error 'benedict-auth-invalid-value
  "Not a Benedict auth value"
  'benedict-auth-error)

;;;; Configuration

(defcustom benedict-auth-file nil
  "File holding Benedict credentials, or nil for the standard location.

When nil, resolved at call time to \"benedict/auth.json\" under
`xdg-config-home' -- normally ~/.config/benedict/auth.json.  Resolved at
call time rather than at load time so that XDG_CONFIG_HOME can change
after Emacs starts, and so a test can redirect writes without reloading.

The file is written mode 600 and its directory mode 700."
  :type '(choice (const :tag "XDG config directory" nil) file)
  :group 'benedict)

(defcustom benedict-auth-lock-timeout 5
  "Seconds to wait for the credential file lock before giving up.
Exceeding it signals `benedict-auth-locked'.  The lock is held only
across a read-modify-write of a small file, so waiting this long means
another process is wedged rather than busy."
  :type 'number
  :group 'benedict)

(defcustom benedict-auth-lock-stale-seconds 60
  "Age in seconds at which a credential file lock is presumed abandoned.

An Emacs that crashed holding the lock would otherwise leave credentials
permanently unwritable."
  :type 'number
  :group 'benedict)

(defconst benedict-auth-value-keys '(:api-key :headers :base-url)
  "The only keys a resolved auth value may carry.
Anything else is provider configuration, not auth.")

;;;; Auth methods

;; What a provider declares in its `:auth' slot.  Opaque to the kernel, which
;; is why `benedict-provider' documents the slot as "interpreted by
;; `benedict-auth'" and never looks inside it.

(cl-defstruct (benedict-auth-method
               (:constructor benedict-auth-method-create)
               (:copier nil))
  "Where to look for a provider's credential."
  (kind 'api-key
        :documentation "Credential kind, defaulting to `api-key'; no other kind is supported.")
  (name nil
        :documentation "Human-readable name of the credential, for a login prompt.
Shown to a person: \"Vercel AI Gateway API key\", not a variable name.")
  (env nil
       :documentation "Environment variable names to consult, in order.
Consulted only when nothing is stored, and an empty value counts as
unset."))

;;;###autoload
(cl-defun benedict-auth-env-api-key (&key name env)
  "Return an auth method for a plain API key called NAME, found in ENV.

ENV is a list of environment variable names, consulted in order and only
when no credential is stored for the provider.  This is what a provider
puts in its `:auth' slot:

  (benedict-defprovider vercel-ai-gateway
    ...
    :auth (benedict-auth-env-api-key
           :name \"Vercel AI Gateway API key\"
           :env \\='(\"AI_GATEWAY_API_KEY\")))"
  (benedict-auth-method-create :kind 'api-key :name name :env env))

;;;; Credentials on disk

;; The stored shape:
;;
;;   {"vercel-ai-gateway": {"type": "api_key", "key": "..."}}
;;
;; Parsed as plists with keyword keys, so an entry written by a future version
;; keeps its unknown fields and is written back unchanged.  Null and false are
;; parsed to `:null' and `:false' for the same reason: a round trip through
;; this file must not quietly rewrite somebody else's entry.

(defun benedict-auth--file ()
  "Return the path of the credential file."
  (or benedict-auth-file
      (expand-file-name "benedict/auth.json" (xdg-config-home))))

(defun benedict-auth--read-file ()
  "Return every stored credential as a plist of provider keyword to credential.

Returns nil when the file does not exist, and the symbol `unreadable'
when it exists but does not parse.  The distinction matters: nothing
stored means the environment may speak, while a file that will not parse
means the user's credentials exist and cannot be reached, and quietly
falling back to an environment variable there is how a request ends up
authenticated as the wrong account."
  (let ((file (benedict-auth--file)))
    (when (file-exists-p file)
      (condition-case error
          (json-parse-string
           (with-temp-buffer
             (let ((coding-system-for-read 'utf-8))
               (insert-file-contents file))
             (buffer-string))
           :object-type 'plist :null-object :null :false-object :false)
        (error
         (benedict-log-error "auth: %s does not parse: %s"
           file (error-message-string error))
         'unreadable)))))

(defun benedict-auth--write-file (credentials)
  "Write CREDENTIALS to the credential file, replacing it.

Written through a temporary file in the same directory and renamed into
place, so a crash mid-write cannot leave a truncated credential file, and
so the secrets are never briefly world-readable: `make-temp-file' creates
mode 600 and the rename carries it over."
  (let* ((file (benedict-auth--file))
         (directory (benedict-auth--ensure-directory)))
    (let ((temporary (make-temp-file (expand-file-name "auth-" directory)))
          ;; Flush the new credentials before replacing the old file.
          (write-region-inhibit-fsync nil)
          (coding-system-for-write 'utf-8-unix))
      (unwind-protect
          (progn
            (write-region (json-serialize (or credentials '())
                                          :null-object :null :false-object :false)
                          nil temporary nil 'silent)
            (set-file-modes temporary #o600)
            (rename-file temporary file t)
            (setq temporary nil))
        (when temporary (ignore-errors (delete-file temporary)))))
    (set-file-modes file #o600)
    credentials))

(defun benedict-auth--ensure-directory ()
  "Create the credential file's directory if it does not exist.  Return it.

Created mode 700 when this function creates it, and left alone when it
already exists -- the directory may hold more than Benedict's file, and
tightening somebody else's configuration directory is not this function's
call to make.  The file's own 600 is the guarantee that matters."
  (let ((directory (file-name-directory (benedict-auth--file))))
    (unless (file-directory-p directory)
      (make-directory directory t)
      (set-file-modes directory #o700))
    directory))

(defun benedict-auth--key (provider-id)
  "Return the plist keyword PROVIDER-ID is stored under."
  (intern (concat ":" (symbol-name provider-id))))

;;;; Locking

(defmacro benedict-auth--with-lock (&rest body)
  "Evaluate BODY holding the credential file lock, and release it afterwards.

Signals `benedict-auth-locked' when the lock cannot be taken within
`benedict-auth-lock-timeout' seconds.  The lock is a directory because
`make-directory' either creates one or signals, atomically, on every
POSIX filesystem -- which a file plus a check is not."
  (declare (indent 0) (debug body))
  (let ((lock (make-symbol "lock")))
    `(let ((,lock (benedict-auth--acquire-lock)))
       (unwind-protect (progn ,@body)
         (ignore-errors (delete-directory ,lock t))))))

(defun benedict-auth--acquire-lock ()
  "Take the credential file lock and return its path.
Signal `benedict-auth-locked' on timeout."
  (benedict-auth--ensure-directory)
  (let* ((lock (concat (benedict-auth--file) ".lock"))
         (deadline (+ (float-time) benedict-auth-lock-timeout))
         (taken nil))
    (while (not taken)
      (condition-case nil
          (progn
            ;; Without PARENTS, and that is the whole mechanism: with it,
            ;; `make-directory' succeeds on a directory that already exists,
            ;; and the lock silently stops locking anything.
            (make-directory lock)
            (setq taken t))
        (file-already-exists
         (cond
          ((benedict-auth--lock-stale-p lock)
           (benedict-log-warn "auth: breaking a lock left behind at %s" lock)
           (ignore-errors (delete-directory lock t)))
          ((> (float-time) deadline)
           (signal 'benedict-auth-locked (list lock)))
          (t (sleep-for 0.05))))))
    lock))

(defun benedict-auth--lock-stale-p (lock)
  "Return non-nil when LOCK is old enough to have been abandoned."
  (when-let* ((attributes (file-attributes lock))
              (modified (file-attribute-modification-time attributes)))
    (> (float-time (time-subtract nil modified)) benedict-auth-lock-stale-seconds)))

;;;; Reading and writing credentials

(defun benedict-auth-read (provider-id)
  "Return the credential stored for PROVIDER-ID, or nil when there is none.

The credential is a plist in the stored shape, including its secret --
`:type', plus whatever that type carries.  An entry in a shape this
version does not recognize is returned as it stands rather than refused;
use `benedict-auth-credential-type' to ask whether it means anything.
Returns nil, never signals, when the file itself does not parse."
  (let ((credentials (benedict-auth--read-file)))
    (unless (eq credentials 'unreadable)
      (plist-get credentials (benedict-auth--key provider-id)))))

(defun benedict-auth-list ()
  "Return metadata for every stored credential, with NO secrets.

Each element is a plist of `:provider' and `:type'.  A nil type marks
an entry this version does not understand.

Safe to show a user or hand to a model; nothing in the result is secret."
  (let ((credentials (benedict-auth--read-file))
        (entries nil))
    (unless (eq credentials 'unreadable)
      (while credentials
        (let ((key (pop credentials))
              (credential (pop credentials)))
          (push (list :provider (intern (substring (symbol-name key) 1))
                      :type (benedict-auth-credential-type credential))
                entries))))
    (nreverse entries)))

(defun benedict-auth-modify (provider-id function &optional callback)
  "Replace PROVIDER-ID's credential with the result of calling FUNCTION on it.

FUNCTION receives the current credential, or nil when there is none, and
returns the new one; returning nil deletes the entry.  CALLBACK, when
given, is called with the new credential once it is on disk.  Returns the
new credential.

The read, call, and write happen under the same lock.  FUNCTION must be
quick and must not itself write credentials.  If it signals, the file is
left untouched.

Signals `benedict-auth-locked' on lock timeout or `benedict-auth-error'
if the existing credential file cannot be parsed."
  (let ((result
         (benedict-auth--with-lock
           (let* ((credentials (benedict-auth--read-file))
                  (_ (when (eq credentials 'unreadable)
                       (signal 'benedict-auth-error
                               (list "Cannot update unreadable credentials"
                                     (benedict-auth--file)))))
                  (key (benedict-auth--key provider-id))
                  (credential (funcall function (plist-get credentials key))))
             (benedict-auth--write-file
              (if credential
                  (plist-put credentials key credential)
                (benedict-auth--without credentials key)))
             credential))))
    (benedict-log-info "auth: %s credential for %s"
      (if result "stored" "removed") provider-id)
    (when callback (funcall callback result))
    result))

(defun benedict-auth-delete (provider-id)
  "Remove PROVIDER-ID's stored credential.  Return nil."
  (benedict-auth-modify provider-id #'ignore))

(defun benedict-auth--without (plist key)
  "Return PLIST with KEY and its value removed.  PLIST is not modified."
  (let ((result nil))
    (while plist
      (let ((this (pop plist))
            (value (pop plist)))
        (unless (eq this key)
          (setq result (append result (list this value))))))
    result))

;;;; Credential accessors

;; The stored spellings -- "api_key", "key" -- appear here and nowhere else, so
;; that the disk format has one definition rather than a dozen string literals
;; spread across providers.

(defun benedict-auth-credential-type (credential)
  "Return `api-key' if CREDENTIAL is tagged as an API key, otherwise nil."
  (when (and (listp credential) (equal (plist-get credential :type) "api_key"))
    'api-key))

(defun benedict-auth-credential-api-key (credential)
  "Return the API key in CREDENTIAL, or nil when it carries none."
  (when (eq (benedict-auth-credential-type credential) 'api-key)
    (let ((key (plist-get credential :key)))
      (and (stringp key) (not (string-empty-p key)) key))))

(defun benedict-auth-api-key-credential (key)
  "Return a storable credential holding the API key KEY."
  (list :type "api_key" :key key))

(defun benedict-auth-set-api-key (provider-id key &optional callback)
  "Store KEY as PROVIDER-ID's API key, replacing any credential it had.
CALLBACK is as `benedict-auth-modify'.  Returns the new credential."
  (benedict-auth-modify provider-id
                        (lambda (_current) (benedict-auth-api-key-credential key))
                        callback))

;;;; Resolution

(defun benedict-auth-resolve (provider callback)
  "Resolve PROVIDER's credential and call CALLBACK with the result.

PROVIDER is a `benedict-provider' or a provider id symbol.  CALLBACK is
called with two arguments, (AUTH ERROR):

  AUTH   a plist of `:api-key', `:headers', and `:base-url', any of
         which may be absent, or nil when PROVIDER needs no credentials.
  ERROR  nil, or a plist of `:error' and `:reason', where `:reason' is
         one of `missing', `unreadable', `mismatch', or `unsupported'.

CHECK ERROR FIRST.  An AUTH of nil with no ERROR is a provider that
authenticates nothing, such as the fake provider, and is a success.

CALLBACK is called before this function returns.

Never signals for a missing or unusable credential -- those arrive
through ERROR, so that a caller inside a stream has one failure path
rather than two.  Signals `benedict-provider-unknown' only when PROVIDER
names a provider that is not registered, which is a programming error."
  (let* ((provider (if (benedict-provider-p provider)
                       provider
                     (benedict-provider-get-or-signal provider)))
         (id (benedict-provider-id provider))
         (method (benedict-provider-auth provider)))
    (cond
     ((null method) (funcall callback nil nil))
     ((not (and (benedict-auth-method-p method)
                (eq (benedict-auth-method-kind method) 'api-key)))
      (funcall callback nil
               (benedict-auth--error
                'unsupported
                (format "Provider %s declares an auth method this version does not understand"
                        id))))
     (t (benedict-auth--resolve-api-key id method callback)))))

(defun benedict-auth--resolve-api-key (id method callback)
  "Resolve ID's API key under METHOD and call CALLBACK with (AUTH ERROR)."
  (let ((credentials (benedict-auth--read-file)))
    (if (eq credentials 'unreadable)
        ;; Deliberately NOT falling through to the environment: the user has
        ;; credentials, they are unreachable, and authenticating as whatever
        ;; happens to be exported is a worse outcome than saying so.
        (funcall callback nil
                 (benedict-auth--error
                  'unreadable
                  (format "%s does not parse; fix or remove it"
                          (benedict-auth--file))))
      (let* ((credential (plist-get credentials (benedict-auth--key id)))
             (type (and (listp credential) (plist-get credential :type)))
             (key (benedict-auth-credential-api-key credential)))
        (cond
         (key (funcall callback (benedict-auth--value :api-key key) nil))
         ;; A tagged credential owns the provider even if it is unusable.
         ((and (stringp type) (not (string-empty-p type)))
          (funcall callback nil
                   (benedict-auth--error
                    'mismatch
                    (format "The stored credential for %s is not a usable API key" id))))
         (t
          (when credential
            (benedict-log-warn
                "auth: ignoring the entry for %s; its shape is not one this version knows"
              id))
          (if-let* ((key (benedict-auth--from-environment method)))
              (funcall callback (benedict-auth--value :api-key key) nil)
            (funcall callback nil
                     (benedict-auth--error 'missing
                                           (benedict-auth--missing-message id method))))))))))

(defun benedict-auth--from-environment (method)
  "Return the first non-empty value of METHOD's environment variables, or nil."
  (seq-some (lambda (name)
              (let ((value (getenv name)))
                (and (stringp value) (not (string-empty-p value)) value)))
            (benedict-auth-method-env method)))

(defun benedict-auth--missing-message (id method)
  "Return the message for having found no credential for ID under METHOD."
  (let ((env (benedict-auth-method-env method)))
    (format "No %s. %s"
            (or (benedict-auth-method-name method)
                (format "credential for %s" id))
            (if env
                (format "Set %s, or store one with `benedict-auth-set-api-key'"
                        (string-join env " or "))
              "Store one with `benedict-auth-set-api-key'"))))

(defun benedict-auth--error (reason message)
  "Return the error plist for MESSAGE with REASON."
  (benedict-log-warn "auth: %s" message)
  (list :error message :reason reason))

(defun benedict-auth--value (&rest fields)
  "Return the auth value carrying FIELDS, checking that it is one.
Signal `benedict-auth-invalid-value' when FIELDS carries a key that is
not in `benedict-auth-value-keys'."
  (benedict-auth-check-value fields)
  fields)

(defun benedict-auth-check-value (auth)
  "Return AUTH, or signal `benedict-auth-invalid-value' when it is not one.

Only `:api-key', `:headers', and `:base-url' belong here.  Other
provider configuration belongs in the provider's `:meta' slot."
  (let ((rest auth))
    (while rest
      (let ((key (pop rest)))
        (pop rest)
        (unless (memq key benedict-auth-value-keys)
          (signal 'benedict-auth-invalid-value (list key auth))))))
  auth)

(provide 'benedict-auth)

;;; benedict-auth.el ends here
