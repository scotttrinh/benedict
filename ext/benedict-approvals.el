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
  root policy grants pending records presenter next-id)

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
  (or (equal path (directory-file-name root))
      (file-in-directory-p path root)))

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

(defun benedict-approvals--canonical-invocation (invocation)
  "Return (INVOCATION RAW-PATH PATH-KEY) with its target canonicalized."
  (if-let ((key (benedict-approvals--path-key invocation)))
      (let* ((raw (benedict-tool-arg invocation key))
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
                 ((memq name '(write-file edit-file process-cancel)) 'write)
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
  (secure-hash
   'sha256
   (prin1-to-string
    (list (benedict-invocation-name invocation)
          (and (benedict-invocation-tool invocation)
               (benedict-tool-id (benedict-invocation-tool invocation)))
          (benedict-invocation-arguments invocation) category target))))

(defun benedict-approvals--policy (state category)
  "Return STATE's action for CATEGORY."
  (or (alist-get category (benedict-approvals--state-policy state) nil nil #'eq)
      'ask))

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

(defun benedict-approvals--guard (session invocation)
  "Run execution guards for SESSION and INVOCATION, aborting on error."
  (condition-case condition
      (benedict-hook-run session 'benedict-tool-execution-guard-functions invocation)
    (error
     (benedict-session-abort session)
     (signal (car condition) (cdr condition)))))

(defun benedict-approvals--dispatch (invocation next)
  "Authorize final INVOCATION asynchronously, then call NEXT once."
  (let* ((session benedict-current-session)
         (state (benedict-session-get session benedict-approvals--property)))
    (if (or (null state) (benedict-invocation-blocked-p invocation))
        (funcall next invocation)
      (pcase-let* ((`(,reviewed ,raw-path ,path-key)
                    (benedict-approvals--canonical-invocation invocation))
                   (`(,category ,target ,base-category)
                    (benedict-approvals--classification reviewed state))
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
        (pcase action
          ('allow (funcall next reviewed))
          ('deny (funcall next (benedict-tool-blocked
                                reviewed (format "Approval policy denied %s" category))))
          (_
           (let* ((run (benedict-session-run session))
                  (generation (benedict-run-generation run))
                  (id (format "approval-%s-%d" (benedict-generate-session-id)
                              (cl-incf (benedict-approvals--state-next-id state))))
                  (request (benedict-approval-request--create
                            :id id :session-id (benedict-session-id session)
                            :child-id (benedict-session-get session :benedict-child-id)
                            :tool (and (benedict-invocation-tool invocation)
                                       (benedict-tool-id (benedict-invocation-tool invocation)))
                            :category category :target target :fingerprint fingerprint
                            :summary (format "%s requests %s on %s"
                                             (or (and (benedict-invocation-tool invocation)
                                                      (benedict-tool-id
                                                       (benedict-invocation-tool invocation)))
                                                 (benedict-invocation-name invocation))
                                             category target)))
                  (active t)
                  (respond
                   (lambda (response-id decision)
                     (when (and active (equal response-id id)
                                (gethash id (benedict-approvals--state-pending state)))
                       ;; Validation may re-enter Emacs and abort this run.  It
                       ;; must finish before the final ownership check and before
                       ;; any audit or grant mutation.
                       (let* ((target-matches
                               (or (null path-key)
                                   (condition-case nil
                                       (equal target (benedict-approvals--canonical raw-path))
                                     (error nil))))
                              (fingerprint-matches
                               (equal fingerprint
                                      (benedict-approvals--fingerprint
                                       reviewed category target)))
                              (valid
                               (and active
                                    (gethash id
                                             (benedict-approvals--state-pending state))
                                    (benedict-approvals--run-current-p session run generation))))
                         (when valid
                           (benedict-approvals--guard session reviewed)
                           (when (and active
                                      (gethash id (benedict-approvals--state-pending state))
                                      (benedict-approvals--run-current-p session run generation))
                             (setq active nil)
                             (remhash id (benedict-approvals--state-pending state))
                             (let* ((approved
                                     (and target-matches fingerprint-matches
                                          (memq decision '(allow-once allow-session))))
                                    (outcome
                                     (cond ((not target-matches) 'deny-target-changed)
                                           ((not fingerprint-matches)
                                            'deny-invocation-changed)
                                           (approved decision)
                                           (t 'deny))))
                               (condition-case condition
                                   (benedict-recovery-record-if-enabled
                                    session 'approval id outcome)
                                 (error
                                  (benedict-session-abort session)
                                  (signal (car condition) (cdr condition))))
                               (when (benedict-approvals--run-current-p session run generation)
                                 (benedict-approvals--guard session reviewed)
                                 (when (benedict-approvals--run-current-p session run generation)
                                   (when (and approved (eq decision 'allow-session))
                                     (puthash grant-key t
                                              (benedict-approvals--state-grants state)))
                                   (benedict-approvals--record state request outcome)
                                   (if approved
                                       (funcall next reviewed)
                                     (funcall
                                      next
                                      (benedict-tool-blocked
                                       reviewed
                                       (cond
                                        ((not target-matches)
                                         "Approved target changed before execution")
                                        ((not fingerprint-matches)
                                         "Approved invocation changed before execution")
                                        (t "Approval denied")))))))))))))))
             (benedict-recovery-record-if-enabled session 'approval id 'pending)
             (puthash id (list :request request :cancel nil :invalidate
                               (lambda () (setq active nil)))
                      (benedict-approvals--state-pending state))
             (if-let ((presenter (benedict-approvals--state-presenter state)))
                 (let ((cancel (funcall presenter request respond)))
                   (if-let ((pending
                             (gethash id (benedict-approvals--state-pending state))))
                       (setf (plist-get pending :cancel) cancel)
                     (when (functionp cancel)
                       (funcall cancel))))
               (funcall respond id 'deny)))))))))

(defun benedict-approvals--cancel-pending (session state)
  "Invalidate and remove every pending prompt in STATE for SESSION."
  (let (pending)
    (maphash (lambda (_id request) (push request pending))
             (benedict-approvals--state-pending state))
    (clrhash (benedict-approvals--state-pending state))
    (dolist (request pending)
      (funcall (plist-get request :invalidate)))
    (dolist (request pending)
      (condition-case nil
          (benedict-recovery-record-if-enabled
           session 'approval (benedict-approval-request-id (plist-get request :request))
           'cancelled)
        (error nil)))
    (dolist (request pending)
      (when-let ((cancel (plist-get request :cancel)))
        (funcall cancel)))))

(defun benedict-approvals--run-end (session)
  "Remove each pending approval request for SESSION after run termination."
  (when-let ((state (benedict-session-get session benedict-approvals--property)))
    (benedict-approvals--cancel-pending session state)))

(defun benedict-approvals--state-change (session _old new)
  "Cancel SESSION's pending requests synchronously when NEW is `stopping'."
  (when (eq new 'stopping)
    (benedict-approvals--run-end session)))

(cl-defun benedict-approvals-attach
    (session root &optional settings presenter)
  "Attach approval policy to SESSION at ROOT and return SESSION.

SETTINGS is an alist from categories to `allow', `ask', or `deny'.  Defaults
allow reads within ROOT and ask for writes, processes, shell, unrestricted
eval, outside-root targets, and unknown capabilities.  PRESENTER is an async
function of (REQUEST RESPOND), returning an optional cancellation thunk.
RESPOND accepts the request id and `allow-once', `allow-session', or `deny'.
Without a presenter an asked operation receives an immediate structured denial.
In a durable workspace, pending requests and terminal decisions are published as
inert notes before presentation and execution.  Grants are image-local and
are never restored on resume; a publication failure prevents authorization.

Arbitrary eval and shell grants trust the executed program; they do not confine
it.  Signal `benedict-approvals-error' for invalid configuration."
  (let* ((root (file-name-as-directory (benedict-approvals--canonical root)))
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
    (benedict-session-set-terminal-hook
     session 'benedict-tool-dispatch-functions #'benedict-approvals--dispatch)
    (benedict-session-put session benedict-approvals--property state)
    (benedict-session-add-hook session 'benedict-run-end-functions
                               #'benedict-approvals--run-end most-positive-fixnum)
    (benedict-session-add-hook session 'benedict-state-change-functions
                               #'benedict-approvals--state-change most-positive-fixnum)
    session))

(defun benedict-approvals-detach (session &optional _root _settings)
  "Detach approval policy from SESSION, cancel pending requests, and return t."
  (when-let ((state (benedict-session-get session benedict-approvals--property)))
    (benedict-approvals--cancel-pending session state))
  (benedict-session-clear-terminal-hook
   session 'benedict-tool-dispatch-functions #'benedict-approvals--dispatch)
  (benedict-session-remove-hook session 'benedict-run-end-functions
                                #'benedict-approvals--run-end)
  (benedict-session-remove-hook session 'benedict-state-change-functions
                                #'benedict-approvals--state-change)
  (benedict-session-put session benedict-approvals--property nil)
  t)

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
