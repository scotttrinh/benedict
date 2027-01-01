;;; benedict-approvals.el --- Session-scoped tool approval policy  -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Scott Trinh
;; Author: Scott Trinh <scott@scotttrinh.com>
;; Version: 0.1.0
;; Package-Requires: ((emacs "29.1") (benedict "0.1.0") (benedict-recovery "0.1.0"))
;; Keywords: tools, convenience, ai
;; URL: https://github.com/scotttrinh/benedict

;;; Commentary:
;; Approval is a session-local dispatch filter.  It mediates cooperating tools;
;; unrestricted Elisp and shell grants trust that code and are not confinement.

;;; Code:

(require 'cl-lib)
(require 'seq)
(require 'subr-x)
(require 'benedict)
(require 'benedict-session)
(require 'benedict-tool)
(require 'benedict-core)
(require 'benedict-recovery)

(declare-function benedict-files-review "benedict-files" (invocation))
(declare-function benedict-project-check-mutation "benedict-project" (session path))

(define-error 'benedict-approvals-error "Benedict approval error" 'benedict-error)

(defconst benedict-approvals--property :benedict-approvals
  "Session property containing private approval state.")

(cl-defstruct (benedict-approval-request
               (:constructor benedict-approval-request--create) (:copier nil))
  "A frontend-safe request for one exact tool operation."
  (id nil :documentation "Opaque request id; responses must repeat it.")
  (session-id nil :documentation "Identity of the requesting session.")
  (child-id nil :documentation "Optional durable child identity.")
  (tool nil :documentation "Final routed tool id.")
  (category nil :documentation "Policy category being requested.")
  (target nil :documentation "Canonical target path or a non-secret summary.")
  (fingerprint nil :documentation "SHA-256 identity of the exact private invocation snapshot.")
  (summary nil :documentation "Short presentation text without file contents or commands."))

(cl-defstruct (benedict-approvals--state
               (:constructor benedict-approvals--state-create) (:copier nil))
  root policy grants pending records presenter next-id pending-file-grant execution-check in-flight)

(cl-defstruct (benedict-approvals--execution
               (:constructor benedict-approvals--execution-create) (:copier nil))
  invocation raw-path path-key target fingerprint category request run generation decision grant-key)

(defun benedict-approvals--canonical (path)
  "Return canonical absolute PATH, resolving existing symlinks and ancestors."
  (unless (and (stringp path) (file-name-absolute-p path))
    (signal 'benedict-approvals-error (list "Approval path must be absolute" path)))
  (condition-case error
      (file-truename (expand-file-name path))
    (file-error
     (signal 'benedict-approvals-error (list (error-message-string error) path)))))

(defun benedict-approvals--inside-p (path root)
  "Return non-nil when canonical PATH is ROOT or lies below it."
  (and root
       (or (equal path (directory-file-name root))
           (file-in-directory-p path root))))

(defun benedict-approvals--effective-name (invocation)
  "Return the final routed tool name for INVOCATION."
  (or (and (benedict-invocation-tool invocation)
           (benedict-tool-id (benedict-invocation-tool invocation)))
      (benedict-invocation-name invocation)))

(defun benedict-approvals--path-key (invocation)
  "Return the path argument key for final INVOCATION, or nil."
  (let ((name (benedict-approvals--effective-name invocation)))
    (and (memq name '(read-file search write-file edit-file process-start
                      read-skill-resource))
         (if (eq name 'process-start) :cwd :path))))

(defun benedict-approvals--resolve-raw-path (raw state)
  "Resolve relative RAW against the session project root or STATE root."
  (if (and (stringp raw) (not (file-name-absolute-p raw)))
      (let ((base (or (and benedict-current-session
                           (benedict-session-get benedict-current-session
                                                 :benedict-project-root))
                      (and state (benedict-approvals--state-root state)))))
        (if (and (stringp base) (file-name-absolute-p base))
            (expand-file-name raw base)
          raw))
    raw))

(defun benedict-approvals--canonical-invocation (invocation &optional state)
  "Return (INVOCATION RAW-PATH PATH-KEY) with its target canonicalized.
Relative paths resolve against the session project root or STATE root."
  (if-let ((key (benedict-approvals--path-key invocation)))
      (let* ((raw (benedict-approvals--resolve-raw-path
                   (or (benedict-tool-arg invocation key)
                       (and (or (eq key :cwd)
                                (eq (benedict-approvals--effective-name invocation) 'search))
                            (or (benedict-session-get benedict-current-session
                                                      :benedict-project-root)
                                default-directory)))
                   state))
             (canonical (benedict-approvals--canonical raw))
             (arguments (copy-sequence (benedict-invocation-arguments invocation))))
        (list (benedict-invocation-with invocation
                                        :arguments (plist-put arguments key canonical))
              raw key))
    (list invocation nil nil)))

(defun benedict-approvals--classification (invocation state)
  "Return (CATEGORY TARGET BASE-CATEGORY) for final INVOCATION under STATE."
  (let* ((name (benedict-approvals--effective-name invocation))
         (root (benedict-approvals--state-root state))
         (path-key (benedict-approvals--path-key invocation))
         (path (and path-key
                    (benedict-approvals--canonical
                     (benedict-tool-arg invocation path-key))))
         (outside (and path (not (benedict-approvals--inside-p path root)))))
    (let ((base (cond
                 ((memq name '(read-file search describe process-inspect process-wait
                               read-skill-resource list-skills)) 'read)
                 ((memq name '(write-file edit-file)) 'write)
                ((eq name 'process-cancel) 'process)
                 ((eq name 'process-start)
                  (if (benedict-tool-arg invocation :shell) 'shell 'process))
                 ((eq name 'eval-elisp) 'unrestricted-eval)
                 (t 'other))))
      (list (if outside 'outside-root base)
            (or path (if (eq base 'unrestricted-eval)
                         "running Emacs image" (symbol-name name)))
            base))))

(defun benedict-approvals--fingerprint (invocation category target)
  "Return an identity for exact final INVOCATION, CATEGORY, and TARGET."
  (let ((print-length nil) (print-level nil) (print-circle t)
        (print-quoted t) (print-gensym t) (print-continuous-numbering nil)
        (print-number-table nil) (print-symbols-bare nil)
        (print-integers-as-characters nil) (print-charset-text-property t)
        (print-unreadable-function nil)
        (print-escape-newlines t) (print-escape-control-characters t)
        (print-escape-nonascii nil) (print-escape-multibyte nil)
        (float-output-format nil))
    (secure-hash
     'sha256
     (prin1-to-string
      (list (benedict-invocation-name invocation)
            (and (benedict-invocation-tool invocation)
                 (benedict-tool-id (benedict-invocation-tool invocation)))
            (benedict-invocation-arguments invocation) category target)))))

(defun benedict-approvals--policy (state category)
  "Return STATE's action for CATEGORY."
  (or (alist-get category (benedict-approvals--state-policy state) nil nil #'eq)
      'ask))

(defun benedict-approvals--operation-details (request)
  "Return non-secret operation note metadata for approval REQUEST."
  (list :tool (benedict-approval-request-tool request)
        :category (benedict-approval-request-category request)))

(defun benedict-approvals--record (state request decision)
  "Append sanitized REQUEST DECISION to STATE."
  (push (list :request-id (benedict-approval-request-id request)
              :session-id (benedict-approval-request-session-id request)
              :child-id (benedict-approval-request-child-id request)
              :tool (benedict-approval-request-tool request)
              :category (benedict-approval-request-category request)
              :target (benedict-approval-request-target request)
              :decision decision :time (float-time))
        (benedict-approvals--state-records state)))

(defun benedict-approvals--run-current-p (session run generation)
  "Return non-nil when SESSION still owns RUN and GENERATION while waiting."
  (and (eq run (benedict-session-run session))
       (= generation (benedict-run-generation run))
       (eq (benedict-session-state session) 'tool-wait)))

(defun benedict-approvals--owned-p (session state run generation)
  "Return non-nil if STATE still owns SESSION's waiting RUN and GENERATION.
Abort the run if its approval state was replaced."
  (when (benedict-approvals--run-current-p session run generation)
    (if (eq state (benedict-session-get session benedict-approvals--property))
        t
      (benedict-session-abort session)
      nil)))

(defun benedict-approvals--guard (session invocation)
  "Run execution guards for SESSION and INVOCATION, aborting on error."
  (let* ((run (benedict-session-run session))
         (generation (and run (benedict-run-generation run))))
    (condition-case condition
        (benedict-hook-run session 'benedict-tool-execution-guard-functions invocation)
      (error
       (when (and run (benedict-approvals--run-current-p session run generation))
         (benedict-session-abort session))
       (signal (car condition) (cdr condition))))))

(defun benedict-approvals--file-check (invocation)
  "Validate INVOCATION's structured file version.
Return nil when valid or when INVOCATION is not a checked `write-file' or
`edit-file' call carrying `:expected_identity'.  Otherwise return a cons
`(CONDITION . REASON)' whose REASON contains no file contents."
  (when (and (memq (benedict-approvals--effective-name invocation) '(write-file edit-file))
             (benedict-tool-arg invocation :expected_identity))
    (condition-case err
        (progn (benedict-files-review invocation) nil)
      (benedict-files-error (cons (car err) (error-message-string err)))
      (error (cons (car err) "File validation failed")))))

(defun benedict-approvals--file-block-reason (file-error)
  "Return a model-safe denial message for FILE-ERROR from file validation."
  (if (eq (car file-error) 'benedict-files-stale)
      "Approved file changed before execution"
    (cdr file-error)))

(defun benedict-approvals--validate-execution (execution check-file)
  "Return nil if EXECUTION is valid, or (OUTCOME . REASON).
When CHECK-FILE is non-nil, also validate the structured file identity."
  (let* ((invocation (benedict-approvals--execution-invocation execution))
         (raw-path (benedict-approvals--execution-raw-path execution))
         (path-key (benedict-approvals--execution-path-key execution))
         (target (benedict-approvals--execution-target execution))
         (fingerprint (benedict-approvals--execution-fingerprint execution))
         (category (benedict-approvals--execution-category execution))
         (target-matches
          (or (null path-key)
              (condition-case nil
                  (equal target (benedict-approvals--canonical raw-path))
                (error nil))))
         (fingerprint-matches
          (equal fingerprint (benedict-approvals--fingerprint invocation category target)))
         (file-error (and check-file (benedict-approvals--file-check invocation))))
    (cond ((not target-matches)
           (cons 'deny-target-changed "Approved target changed before execution"))
          ((not fingerprint-matches)
           (cons 'deny-invocation-changed "Approved invocation changed before execution"))
          (file-error (cons 'deny-file-changed
                            (benedict-approvals--file-block-reason file-error))))))

(defun benedict-approvals--inspect-current-p (session state id pending)
  "Return non-nil if SESSION's PENDING ID in STATE still matches its fingerprint."
  (and (eq state (benedict-session-get session benedict-approvals--property))
       (eq pending (gethash id (benedict-approvals--state-pending state)))
       (condition-case nil
           (equal (plist-get pending :fingerprint)
                  (benedict-approvals--fingerprint
                   (plist-get pending :invocation)
                   (plist-get pending :category) (plist-get pending :target)))
         (error nil))
       (eq state (benedict-session-get session benedict-approvals--property))
       (eq pending (gethash id (benedict-approvals--state-pending state)))
       (benedict-approvals--run-current-p
        session (plist-get pending :run) (plist-get pending :generation))))

(defun benedict-approvals--review-argv (argv)
  "Return copied ARGV strings, or a placeholder for an unrepresentable value."
  (let ((copied (condition-case nil
                    (when (and (or (vectorp argv) (proper-list-p argv))
                               (seq-every-p #'stringp argv))
                      (cons t (mapcar #'copy-sequence argv)))
                  (error nil))))
    (if copied
        (cdr copied)
      (list (copy-sequence "<malformed argv; original input not displayed>")))))

(defun benedict-approvals-inspect (session request)
  "Return a private review of SESSION's pending REQUEST, or nil if inactive.
REQUEST is the request object supplied to the trusted local presenter, or its id.
The returned plist can contain complete commands, forms, and file contents; do
not put it in records, diagnostics, or the conversation.  `:grant-scope' gives
category, base category, and target.  Process reviews contain `:cwd', `:argv'
as a list of copied strings, and `:shell'.  An argv that is not a list or vector
of strings is represented by a labelled placeholder, not its original value;
the invocation is unchanged.  Eval reviews contain `:form' and `:authority'.
File reviews contain a complete `:diff', zero-based character `:offset', and exact `:removed'
and `:inserted' strings, or `:unavailable' t with a `:reason' string (without
file contents) if the checked edit cannot run.
The diff uses quoted Emacs Lisp strings, where `\\n' marks a newline.  Return
nil if the invocation no longer matches its pending fingerprint.  The review
itself does not authorize execution."
  (let* ((state (benedict-session-get session benedict-approvals--property))
         (id (if (benedict-approval-request-p request)
                 (benedict-approval-request-id request) request))
         (pending (and state (gethash id (benedict-approvals--state-pending state))))
         (shown (plist-get pending :request)))
    (when (and pending (or (not (benedict-approval-request-p request))
                           (eq request shown))
               (benedict-approvals--inspect-current-p session state id pending))
      (let* ((invocation (plist-get pending :invocation))
             (name (benedict-approvals--effective-name invocation))
             (target (plist-get pending :target))
             (review
              (append (list :tool name :target (copy-sequence target)
                            :grant-scope (list :category (plist-get pending :category)
                                               :base-category (plist-get pending :base-category)
                                               :target (copy-sequence target)))
                      (pcase name
                        ('process-start
                         (list :cwd (copy-sequence (benedict-tool-arg invocation :cwd))
                               :argv (benedict-approvals--review-argv (benedict-tool-arg invocation :argv))
                               :shell (when-let ((shell (benedict-tool-arg invocation :shell)))
                                        (copy-sequence shell))))
                        ('eval-elisp
                         (list :form (when-let ((form (benedict-tool-arg invocation :form)))
                                       (copy-sequence form))
                               :authority "Runs with the authority of the current Emacs image"))
                        ((or 'write-file 'edit-file)
                         (condition-case err (benedict-files-review invocation)
                           (benedict-files-error
                            (list :unavailable t :reason (error-message-string err)))
                           (error
                            (list :unavailable t :reason "File validation failed"))))))))
        (when (benedict-approvals--inspect-current-p session state id pending)
          review)))))

(defun benedict-approvals--publish-decision (session request outcome run generation)
  "Publish REQUEST's OUTCOME for SESSION, aborting RUN on failure."
  (condition-case condition
      (benedict-recovery-record-if-enabled
       session 'approval (benedict-approval-request-id request) outcome
       (benedict-approvals--operation-details request))
    (error
     (when (benedict-approvals--run-current-p session run generation)
       (benedict-session-abort session))
     (signal (car condition) (cdr condition)))))

(defun benedict-approvals--respond (session state pending execution next preflight-eligible)
  "Resolve PENDING under STATE for SESSION using EXECUTION and NEXT.
PREFLIGHT-ELIGIBLE controls whether file checks also run on declines."
  (let* ((request (benedict-approvals--execution-request execution))
         (id (benedict-approval-request-id request))
         (run (benedict-approvals--execution-run execution))
         (generation (benedict-approvals--execution-generation execution))
         (invocation (benedict-approvals--execution-invocation execution))
         (decision (benedict-approvals--execution-decision execution))
         (decision-allows (memq decision '(allow-once allow-session))))
    (cl-block nil
      (unless (and (benedict-approvals--owned-p session state run generation)
                   (eq pending (gethash id (benedict-approvals--state-pending state))))
        (cl-return))
      (let ((validation-error
             (benedict-approvals--validate-execution
              execution (or preflight-eligible decision-allows))))
        (unless (and (benedict-approvals--owned-p session state run generation)
                     (eq pending (gethash id (benedict-approvals--state-pending state))))
          (cl-return))
        (benedict-approvals--guard session invocation)
        (unless (and (benedict-approvals--owned-p session state run generation)
                     (eq pending (gethash id (benedict-approvals--state-pending state))))
          (cl-return))
        (remhash id (benedict-approvals--state-pending state))
        (let* ((approved
                (and (null validation-error)
                     (not (and (eq decision 'allow-session)
                               (memq (benedict-approvals--effective-name invocation)
                                     '(write-file edit-file))
                               (not (benedict-tool-arg invocation :expected_identity))))
                     decision-allows))
               (outcome (cond (validation-error (car validation-error))
                              (approved decision)
                              (t 'deny))))
          (benedict-approvals--publish-decision session request outcome run generation)
          (unless (benedict-approvals--owned-p session state run generation) (cl-return))
          (benedict-approvals--guard session invocation)
          (unless (benedict-approvals--owned-p session state run generation) (cl-return))
          (when approved
            (setq validation-error (benedict-approvals--validate-execution execution t))
            (unless (benedict-approvals--owned-p session state run generation) (cl-return))
            (when validation-error
              (setq approved nil outcome (car validation-error))
              (benedict-approvals--publish-decision session request outcome run generation)
              (unless (benedict-approvals--owned-p session state run generation) (cl-return))))
          (when (and approved (eq decision 'allow-session)
                     (memq (benedict-approvals--effective-name invocation)
                           '(write-file edit-file)))
            (setf (benedict-approvals--state-pending-file-grant state) execution))
          (benedict-approvals--record state request outcome)
          (when approved
            (setf (benedict-approvals--state-execution-check state) execution
                  (benedict-approvals--state-in-flight state) invocation))
          (funcall next
                   (if approved invocation
                     (benedict-tool-blocked
                      invocation (if validation-error (cdr validation-error)
                                   "Approval denied")))))))))

(defun benedict-approvals--dispatch (invocation next)
  "Authorize final INVOCATION asynchronously, then call NEXT once."
  (let* ((session benedict-current-session)
         (state (benedict-session-get session benedict-approvals--property))
         (run (benedict-session-run session))
         (generation (and run (benedict-run-generation run))))
    (cl-block nil
      (when (or (null state) (benedict-invocation-blocked-p invocation))
        (cl-return (funcall next invocation)))
      (let ((resolved
             (condition-case err
                 (pcase-let* ((`(,reviewed ,raw-path ,path-key)
                               (benedict-approvals--canonical-invocation invocation state))
                              (`(,category ,target ,base-category)
                               (benedict-approvals--classification reviewed state)))
                   (list :ok reviewed raw-path path-key category target base-category))
               (benedict-approvals-error
                (list :error (error-message-string err))))))
        (unless (benedict-approvals--owned-p session state run generation) (cl-return))
        (when (eq (car resolved) :error)
          (cl-return (funcall next (benedict-tool-blocked invocation (cadr resolved)))))
        (pcase-let* ((`(,_ ,reviewed ,raw-path ,path-key ,category ,target ,base-category)
                      resolved)
                     (fingerprint (benedict-approvals--fingerprint reviewed category target))
                     (grant-key (list category base-category target))
                     (action (if (gethash grant-key
                                          (benedict-approvals--state-grants state))
                                 'allow
                               (let ((base-action
                                      (benedict-approvals--policy state base-category))
                                     (outside-action
                                      (and (eq category 'outside-root)
                                           (benedict-approvals--policy state 'outside-root))))
                                 (cond ((memq 'deny (list base-action outside-action)) 'deny)
                                       ((memq 'ask (list base-action outside-action)) 'ask)
                                       (t 'allow))))))
          (unless (benedict-approvals--owned-p session state run generation) (cl-return))
          (pcase action
            ('allow
             (setf (benedict-approvals--state-in-flight state) reviewed)
             (funcall next reviewed))
            ('deny (funcall next (benedict-tool-blocked
                                  reviewed (format "Approval policy denied %s" category))))
            (_
             (let* ((preflight-eligible
                     (and (eq category 'write)
                          (eq (benedict-approvals--policy state 'read) 'allow)
                          (memq (benedict-approvals--effective-name reviewed)
                                '(write-file edit-file))
                          (benedict-tool-arg reviewed :expected_identity)
                          t))
                    (instruction-block
                     (when (and preflight-eligible
                                (fboundp 'benedict-project-check-mutation))
                       (condition-case err
                           (when-let ((reconsider
                                       (benedict-project-check-mutation session target)))
                             (list :block (prin1-to-string reconsider)))
                         (error (list :block (error-message-string err))))))
                    (run-still-current
                     (or (not preflight-eligible)
                         (benedict-approvals--run-current-p session run generation)))
                    (state-still-current
                     (or (not preflight-eligible)
                         (eq state (benedict-session-get session benedict-approvals--property))))
                    (preflight-error
                     (when (and preflight-eligible
                                run-still-current
                                state-still-current
                                (null instruction-block))
                       (prog1 (benedict-approvals--file-check reviewed)
                         (setq run-still-current
                               (benedict-approvals--run-current-p session run generation)
                               state-still-current
                               (eq state (benedict-session-get session benedict-approvals--property)))))))
               (cond
                ((not run-still-current) nil)
                ((not state-still-current)
                 (funcall next (benedict-tool-blocked
                                reviewed "Approval state changed before prompt")))
                (instruction-block
                 (funcall next (benedict-tool-blocked
                                reviewed (plist-get instruction-block :block))))
                (preflight-error
                 (funcall next (benedict-tool-blocked
                                reviewed (cdr preflight-error))))
                (t
                 (let* ((id (format "approval-%s-%d" (benedict-generate-session-id)
                                    (cl-incf (benedict-approvals--state-next-id state))))
                        (request (benedict-approval-request--create
                                  :id id :session-id (benedict-session-id session)
                                  :child-id (benedict-session-get session :benedict-child-id)
                                  :tool (and (benedict-invocation-tool invocation)
                                             (benedict-tool-id (benedict-invocation-tool invocation)))
                                  :category category :target (copy-sequence target)
                                  :fingerprint (copy-sequence fingerprint)
                                  :summary (format "%s requests %s on %s"
                                                   (or (and (benedict-invocation-tool invocation)
                                                            (benedict-tool-id
                                                             (benedict-invocation-tool invocation)))
                                                       (benedict-invocation-name invocation))
                                                   category target)))
                        (respond
                         (lambda (response-id decision)
                           (when (equal response-id id)
                             (when-let ((pending (gethash id (benedict-approvals--state-pending state))))
                               (benedict-approvals--respond
                                session state pending
                                (benedict-approvals--execution-create
                                 :invocation reviewed :raw-path raw-path :path-key path-key
                                 :target target :fingerprint fingerprint :category category
                                 :request request :run run :generation generation
                                 :decision decision :grant-key grant-key)
                                next preflight-eligible))))))
                   (benedict-recovery-record-if-enabled
                    session 'approval id 'pending
                    (benedict-approvals--operation-details request))
                   (when (benedict-approvals--owned-p session state run generation)
                     (puthash id (list :request request :cancel nil :invocation reviewed
                                       :fingerprint (copy-sequence fingerprint)
                                       :category category :target (copy-sequence target)
                                       :run run :generation generation :base-category base-category)
                              (benedict-approvals--state-pending state))
                     (if-let ((presenter (benedict-approvals--state-presenter state)))
                         (let ((cancel (funcall presenter request respond)))
                           (if-let ((pending
                                     (and (benedict-approvals--owned-p session state run generation)
                                          (gethash id (benedict-approvals--state-pending state)))))
                               (setf (plist-get pending :cancel) cancel)
                             (when (functionp cancel)
                               (funcall cancel))))
                       (funcall respond id 'deny))))))))))))))

(defun benedict-approvals--cancel-pending (session state)
  "Invalidate and remove every pending prompt in STATE for SESSION."
  (let (pending)
    (maphash (lambda (_id request) (push request pending))
             (benedict-approvals--state-pending state))
    (clrhash (benedict-approvals--state-pending state))
    (dolist (request pending)
      (condition-case nil
          (benedict-recovery-record-if-enabled
           session 'approval (benedict-approval-request-id (plist-get request :request))
           'cancelled
           (benedict-approvals--operation-details (plist-get request :request)))
        (error nil)))
    (dolist (request pending)
      (when-let ((cancel (plist-get request :cancel)))
        (funcall cancel)))))

(defun benedict-approvals--execution-guard (session invocation)
  "Revalidate SESSION's approved INVOCATION immediately before its handler."
  (when-let* ((state (benedict-session-get session benedict-approvals--property))
              (check (benedict-approvals--state-execution-check state)))
    (when (eq invocation (benedict-approvals--execution-invocation check))
      (let* ((run (benedict-approvals--execution-run check))
             (generation (benedict-approvals--execution-generation check))
             (decision (benedict-approvals--execution-decision check))
             (grant-key (benedict-approvals--execution-grant-key check))
             (request (benedict-approvals--execution-request check))
             (validation-error (benedict-approvals--validate-execution check t)))
        (when (benedict-approvals--owned-p session state run generation)
          (if (not (eq check (benedict-approvals--state-execution-check state)))
              (benedict-session-abort session)
            (setf (benedict-approvals--state-execution-check state) nil)
            (if (null validation-error)
                (when (and (eq decision 'allow-session)
                           (not (memq (benedict-approvals--effective-name invocation)
                                      '(write-file edit-file))))
                  (puthash grant-key t (benedict-approvals--state-grants state)))
              (let ((outcome (car validation-error)))
                (benedict-approvals--record state request outcome)
                (unwind-protect
                    (benedict-recovery-record-if-enabled
                     session 'approval (benedict-approval-request-id request) outcome
                     (benedict-approvals--operation-details request))
                  (when (benedict-approvals--run-current-p session run generation)
                    (benedict-session-abort session)))))))))))

(defun benedict-approvals--tool-end (session invocation result)
  "Install SESSION's pending file grant when INVOCATION yields a successful RESULT."
  (when-let ((state (benedict-session-get session benedict-approvals--property)))
    (when (eq invocation (benedict-approvals--state-in-flight state))
      (setf (benedict-approvals--state-in-flight state) nil))
    (when-let ((grant (benedict-approvals--state-pending-file-grant state)))
      (when (eq invocation (benedict-approvals--execution-invocation grant))
        (setf (benedict-approvals--state-pending-file-grant state) nil)
        (when (and (not (benedict-tool-result-value-error-p result))
                   (benedict-approvals--run-current-p
                    session (benedict-approvals--execution-run grant)
                    (benedict-approvals--execution-generation grant)))
          (puthash (benedict-approvals--execution-grant-key grant) t
                   (benedict-approvals--state-grants state)))))))

(defun benedict-approvals--run-end (session)
  "Remove pending approvals and unearned file grants for SESSION."
  (when-let ((state (benedict-session-get session benedict-approvals--property)))
    (setf (benedict-approvals--state-pending-file-grant state) nil
          (benedict-approvals--state-execution-check state) nil
          (benedict-approvals--state-in-flight state) nil)
    (benedict-approvals--cancel-pending session state)))

(defun benedict-approvals--state-change (session _old new)
  "Cancel SESSION's pending requests synchronously when NEW is `stopping'."
  (when (eq new 'stopping)
    (benedict-approvals--run-end session)))

(cl-defun benedict-approvals-attach
    (session root &optional settings presenter)
  "Attach approval policy to SESSION at ROOT and return SESSION.

ROOT may be nil for a detached session, in which case every path is outside.
SETTINGS is an alist from categories to `allow', `ask', or `deny'.  Defaults
allow reads within ROOT and ask for writes, processes, shell, unrestricted
eval, outside-root targets, and unknown capabilities.  PRESENTER is an async
function of (REQUEST RESPOND), returning an optional cancellation thunk.
RESPOND accepts the request id and `allow-once', `allow-session', or `deny'.
Without a presenter an asked operation receives an immediate structured denial.
With an attached recovery journal, pending requests and terminal decisions are
published as inert notes before presentation and execution.  Grants are image-local and
are never restored on resume; a publication failure prevents authorization.
A structured file session grant becomes effective only after the approved file
operation succeeds.  A trusted presenter may call `benedict-approvals-inspect'
while the request is pending; it must not persist or log the private review.
Replacing an attached policy while a tool waits aborts the current run.

Arbitrary eval and shell grants trust the executed program; they do not confine
it.  Signal `benedict-approvals-error' for invalid configuration or reentrant replacement."
  (let* ((previous (benedict-session-get session benedict-approvals--property))
         (run (benedict-session-run session))
         (generation (and run (benedict-run-generation run)))
         (root (and root (file-name-as-directory (benedict-approvals--canonical root))))
         (policy (append settings
                         '((read . allow) (write . ask) (process . ask)
                           (shell . ask) (unrestricted-eval . ask)
                           (outside-root . ask) (other . ask))))
         (state (benedict-approvals--state-create
                 :root root :policy policy :grants (make-hash-table :test #'equal)
                 :pending (make-hash-table :test #'equal) :records nil
                 :presenter presenter :next-id 0)))
    (dolist (entry settings)
      (unless (and (consp entry) (symbolp (car entry))
                   (memq (cdr entry) '(allow ask deny)))
        (signal 'benedict-approvals-error (list "Invalid approval setting" entry))))
    (unless (and (eq previous (benedict-session-get session benedict-approvals--property))
                 (eq run (benedict-session-run session))
                 (or (null run) (= generation (benedict-run-generation run))))
      (signal 'benedict-approvals-error (list "Approval state or run changed during attach")))
    (when (and previous (eq (benedict-session-state session) 'tool-wait))
      (benedict-session-abort session)
      (unless (and (eq previous (benedict-session-get session benedict-approvals--property))
                   (eq run (benedict-session-run session)))
        (signal 'benedict-approvals-error (list "Approval state or run changed during attach"))))
    (when (and previous (eq (benedict-session-state session) 'stopping)
               (> (hash-table-count (benedict-approvals--state-pending previous)) 0))
      (benedict-approvals--cancel-pending session previous)
      (unless (and (eq previous (benedict-session-get session benedict-approvals--property))
                   (eq run (benedict-session-run session)))
        (signal 'benedict-approvals-error (list "Approval state or run changed during attach"))))
    (benedict-session-set-terminal-hook
     session 'benedict-tool-dispatch-functions #'benedict-approvals--dispatch)
    (benedict-session-put session benedict-approvals--property state)
    (benedict-session-add-hook session 'benedict-tool-execution-guard-functions
                               #'benedict-approvals--execution-guard most-positive-fixnum)
    (benedict-session-add-hook session 'benedict-tool-end-functions
                               #'benedict-approvals--tool-end most-positive-fixnum)
    (benedict-session-add-hook session 'benedict-run-end-functions
                               #'benedict-approvals--run-end most-positive-fixnum)
    (benedict-session-add-hook session 'benedict-state-change-functions
                               #'benedict-approvals--state-change most-positive-fixnum)
    session))

(defun benedict-approvals-detach (session &optional _root _settings)
  "Detach approval policy from SESSION, cancel pending requests, and return t.
Abort a waiting run if it has a pending or in-flight approval.  A cancellation
error propagates after cleanup."
  (let* ((state (benedict-session-get session benedict-approvals--property))
         (run (benedict-session-run session))
         (generation (and run (benedict-run-generation run)))
         (active (and state
                      (or (benedict-approvals--state-in-flight state)
                          (benedict-approvals--state-execution-check state)
                          (> (hash-table-count (benedict-approvals--state-pending state)) 0))))
         completed cancel-error)
    (unwind-protect
        (condition-case condition
            (progn
              (when state (benedict-approvals--cancel-pending session state))
              (setq completed t))
          (error (setq cancel-error condition)))
      (condition-case condition
          (unwind-protect
              (when (and active run (benedict-approvals--run-current-p session run generation))
                (benedict-session-abort session))
            (when (eq state (benedict-session-get session benedict-approvals--property))
              (benedict-session-clear-terminal-hook
               session 'benedict-tool-dispatch-functions #'benedict-approvals--dispatch)
              (benedict-session-remove-hook session 'benedict-tool-execution-guard-functions
                                            #'benedict-approvals--execution-guard)
              (benedict-session-remove-hook session 'benedict-tool-end-functions
                                            #'benedict-approvals--tool-end)
              (benedict-session-remove-hook session 'benedict-run-end-functions
                                            #'benedict-approvals--run-end)
              (benedict-session-remove-hook session 'benedict-state-change-functions
                                            #'benedict-approvals--state-change)
              (benedict-session-put session benedict-approvals--property nil)))
        (error (when completed (signal (car condition) (cdr condition))))))
    (when cancel-error (signal (car cancel-error) (cdr cancel-error)))
    t))

(defun benedict-approvals-set-presenter (session presenter)
  "Set SESSION's async PRESENTER and return PRESENTER."
  (let ((state (or (benedict-session-get session benedict-approvals--property)
                   (signal 'benedict-approvals-error (list "Approvals not attached")))))
    (unless (or (null presenter) (functionp presenter))
      (signal 'benedict-approvals-error (list "Presenter is not a function")))
    (setf (benedict-approvals--state-presenter state) presenter)))

(defun benedict-approvals-records (session)
  "Return newest-first sanitized decision records for SESSION."
  (when-let ((state (benedict-session-get session benedict-approvals--property)))
    (copy-tree (benedict-approvals--state-records state))))

(provide 'benedict-approvals)
;;; benedict-approvals.el ends here
