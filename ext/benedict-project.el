;;; benedict-project.el --- Project identity for Benedict  -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Scott Trinh
;; Author: Scott Trinh <scott@scotttrinh.com>
;; Version: 0.1.0
;; Package-Requires: ((emacs "29.1") (benedict "0.1.0"))
;; Keywords: tools, convenience, ai
;; URL: https://github.com/scotttrinh/benedict

;;; Commentary:
;; Resolve one durable project root at session construction time.  Operations
;; use the captured root; they never infer it again from the current buffer.

;;; Code:

(require 'cl-lib)
(require 'project)
(require 'seq)
(require 'benedict)
(require 'benedict-message)
(require 'benedict-session)
(require 'benedict-core)

(declare-function benedict-compact-context-history "benedict-compact" (session))

(define-error 'benedict-project-error "Benedict project error" 'benedict-error)
(define-error 'benedict-project-context-too-large
  "Benedict project context exceeds its size limit" 'benedict-project-error)

(defcustom benedict-project-attachment-byte-limit (* 64 1024)
  "Largest editor snapshot Benedict will attach, measured in encoded bytes."
  :type 'integer
  :group 'benedict)

(defconst benedict-project--instructions-key :benedict-project-instructions
  "Session property holding project instruction runtime state.")

(defun benedict-project-root (&optional directory)
  "Return an absolute project root for DIRECTORY.

DIRECTORY defaults to `default-directory'.  When `project-current' finds a
project, return its root.  Otherwise DIRECTORY itself is the explicit fallback.
Signal `benedict-project-error' when the directory does not exist."
  (let ((directory (file-name-as-directory
                    (expand-file-name (or directory default-directory)))))
    (unless (file-directory-p directory)
      (signal 'benedict-project-error
              (list "Project directory does not exist" directory)))
    (file-name-as-directory
     (expand-file-name
      (if-let* ((project (project-current nil directory)))
          (project-root project)
        directory)))))

(defun benedict-project--history-root-value (value)
  "Return VALUE if it is an absolute root string, otherwise nil."
  (and (stringp value) (file-name-absolute-p value) value))

(defun benedict-project--history-association (path)
  "Return (PROJECT-EVENT-P . ROOT) for chronological history PATH."
  (let (project-event project-root legacy-root)
    (dolist (entry path)
      (when (benedict-entry-meta-member entry :benedict-project-association)
        (let ((root (benedict-entry-meta-get entry :benedict-project-association)))
          (setq project-event t
                project-root (benedict-project--history-root-value root))))
      (let ((legacy (benedict-entry-meta-get entry :benedict-workspace)))
        (when (and (proper-list-p legacy) (plist-member legacy :root))
          (let ((root (plist-get legacy :root)))
            (setq legacy-root (benedict-project--history-root-value root))))))
    (cons project-event (if project-event project-root legacy-root))))

(defun benedict-project-history-root (path)
  "Return the project root in selected chronological history PATH, or nil.

PATH is a list of transcript entries, not the whole transcript tree.  The last
project association event supersedes all legacy `:benedict-workspace' roots;
an explicit nil event detaches even if legacy metadata follows it.  Otherwise
use the last legacy root.  A non-string or relative root is treated as nil,
never as a reason to fall back to an older root.  Return missing roots unchanged without
consulting the filesystem or replaying configuration.  For compacted history,
PATH must include the validated source entries, in chronological order."
  (cdr (benedict-project--history-association path)))

(defun benedict-project-bind (session directory &optional history resolved-root-p)
  "Mutate SESSION by associating DIRECTORY, or detaching when it is nil.

Resolve a non-nil DIRECTORY with `benedict-project-root' and capture the result
in the `:benedict-project-root' session property.  If RESOLVED-ROOT-P is non-nil,
DIRECTORY is instead an already resolved absolute existing root, captured exactly
without project discovery.  Install project runtime
binding for request preparation and tool dispatch, including asynchronous
resumptions.  A detached session uses the operation caller's directory.  Append
a non-context project association note only when the association changes; an
initial explicit detach is recorded so legacy metadata cannot later take
precedence.  Return the root or nil.  HISTORY, when non-nil, is SESSION's selected chronological source
history; otherwise use `benedict-session-path'.  Pass validated source history
when the selected path contains compaction summaries, including without a writer.
When SESSION has a `:benedict-recovery-journal' callback, call it with
\(SESSION) to verify the current head and (SESSION ENTRY) after an append.
If history inspection, event creation, hooks or verification exit nonlocally,
discard SESSION and reload its published history;
further binding on it signals `benedict-project-error'.  Signal that condition
also if DIRECTORY does not exist, RESOLVED-ROOT-P is non-nil and DIRECTORY is
not absolute, or SESSION has an active run; entry hooks and the journal may
signal their own conditions."
  (unless (and (eq (benedict-session-state session) 'idle)
               (null (benedict-session-run session)))
    (signal 'benedict-project-error (list "Cannot bind a project during an active run")))
  (when (benedict-session-get session :benedict-project-bind-uncertain)
    (signal 'benedict-project-error (list "Project association is uncertain; reload")))
  (let ((root (and directory
                   (if resolved-root-p
                       (if (and (stringp directory) (file-name-absolute-p directory)
                                (file-directory-p directory))
                           directory
                         (signal 'benedict-project-error
                                 (list "Resolved project root is unavailable" directory)))
                     (benedict-project-root directory))))
        (verify (benedict-session-get session :benedict-recovery-journal)))
    (benedict-project-install-runtime session)
    (benedict-session-put session :benedict-project-bind-uncertain t)
    (when verify (funcall verify session))
    (let ((association (benedict-project--history-association
                        (or history (benedict-session-path session)))))
      (unless (and (equal root (cdr association)) (or root (car association)))
        (let ((entry (benedict-session-note session "Project association"
                                            (list :benedict-project-association root))))
          (when verify (funcall verify session entry)))))
    (benedict-session-put session :benedict-project-root root)
    (benedict-session-put session :benedict-project-bind-uncertain nil)
    root))

(defmacro benedict-project-with-root (root &rest body)
  "Evaluate BODY with `default-directory' bound to absolute ROOT.

This is the operation boundary for project work.  Signal
`benedict-project-error' when ROOT is unavailable."
  (declare (indent 1) (debug (form body)))
  `(let* ((captured-root (file-name-as-directory (expand-file-name ,root)))
          (default-directory
           (if (file-directory-p captured-root)
               captured-root
             (signal 'benedict-project-error
                     (list "Captured project root does not exist" captured-root)))))
     ,@body))

(defun benedict-project--runtime-root (session)
  "Return SESSION's root, refusing an uncertain association."
  (when (benedict-session-get session :benedict-project-bind-uncertain)
    (signal 'benedict-project-error (list "Project association is uncertain; reload")))
  (benedict-session-get session :benedict-project-root))

(defun benedict-project--operation-context (session next)
  "Call NEXT with SESSION's current project directory in effect."
  (let ((root (benedict-project--runtime-root session)))
    (if root
        (benedict-project-with-root root (funcall next))
      (funcall next))))

(defun benedict-project--prepare-request (request next _fail)
  "Continue REQUEST through NEXT in the captured project directory."
  (benedict-project--operation-context
   benedict-current-session (lambda () (funcall next request)))
  nil)

(defun benedict-project--dispatch-in-root (invocation next)
  "Continue INVOCATION through NEXT in the captured project directory."
  (benedict-project--operation-context
   benedict-current-session (lambda () (funcall next invocation))))

(defun benedict-project-install-runtime (session)
  "Mutate SESSION by installing project directory operation boundaries.

Install idempotently without changing or recording its association.  Operations
use `:benedict-project-root'; nil means no directory binding.  An unavailable
root or uncertain association signals `benedict-project-error' at the operation
boundary.  Normally `benedict-project-bind' installs this automatically.  Return
SESSION."
  (benedict-session-put session :benedict-project-runtime t)
  (benedict-session-add-hook session 'benedict-operation-context-functions
                             #'benedict-project--operation-context most-positive-fixnum)
  (benedict-session-add-hook session 'benedict-request-prepare-functions
                             #'benedict-project--prepare-request most-positive-fixnum)
  (benedict-session-add-hook session 'benedict-tool-dispatch-functions
                             #'benedict-project--dispatch-in-root most-positive-fixnum)
  session)

(defun benedict-project--canonical-path (path)
  "Return canonical PATH, preserving suffixes below its nearest existing node.

Resolve dangling symlinks through their declared targets.  For an ordinary
missing path, resolve the nearest existing ancestor and append every missing
component unchanged."
  (let ((cursor (directory-file-name (expand-file-name path))) suffix)
    (while (and (not (file-exists-p cursor))
                (not (file-symlink-p cursor)))
      (push (file-name-nondirectory cursor) suffix)
      (setq cursor (directory-file-name (file-name-directory cursor))))
    (setq cursor (file-truename cursor))
    (dolist (component suffix cursor)
      (setq cursor (expand-file-name component cursor)))))

(defun benedict-project--path-in-root-p (path root)
  "Return non-nil when canonical PATH is ROOT or lies below it."
  (let ((path (benedict-project--canonical-path path))
        (root (file-name-as-directory (file-truename root))))
    (or (equal (file-name-as-directory path) root)
        (file-in-directory-p path root))))

(defun benedict-project--instruction-files (root path)
  "Return applicable AGENTS.md files from ROOT outward to PATH.

The root file comes first.  A nested file applies to its directory and every
descendant, so later entries have more specific precedence.  Signal
`benedict-project-error' when PATH is outside ROOT."
  (let* ((root (file-name-as-directory (file-truename root)))
         (path (benedict-project--canonical-path path))
         (directory (if (file-directory-p path)
                        (file-name-as-directory path)
                      (file-name-directory path))))
    (unless (benedict-project--path-in-root-p path root)
      (signal 'benedict-project-error
              (list "Path is outside the captured project root" path root)))
    (let* ((relative (directory-file-name (file-relative-name directory root)))
           (parts (unless (member relative '("" "."))
                    (split-string relative "/" t)))
           (directories (list root))
           (cursor root)
           seen
           files)
      (dolist (part parts)
        (setq cursor (file-name-as-directory (expand-file-name part cursor)))
        (setq directories (append directories (list cursor))))
      (dolist (dir directories files)
        (let ((candidate (expand-file-name "AGENTS.md" dir)))
          (when (file-regular-p candidate)
            (setq candidate (file-truename candidate))
            (when (and (benedict-project--path-in-root-p candidate root)
                       (not (member candidate seen)))
              (push candidate seen)
              (setq files (append files (list candidate))))))))))

(defun benedict-project--read-instruction (path)
  "Return a persistence-safe instruction record for PATH."
  (let ((text (with-temp-buffer
                (insert-file-contents path)
                (buffer-substring-no-properties (point-min) (point-max)))))
    (list :path (file-truename path)
          :identity (secure-hash 'sha256 text)
          :text text)))

(defun benedict-project--state (session)
  "Return SESSION's instruction state, creating it when necessary."
  (or (benedict-session-get session benedict-project--instructions-key)
      (benedict-session-put
       session benedict-project--instructions-key
       (list :scope nil :active nil))))

(defun benedict-project--instruction-text (record)
  "Return the provider-facing note text for instruction RECORD."
  (format "Project instructions from %s:\n\n%s"
          (plist-get record :path) (plist-get record :text)))

(defun benedict-project--instruction-note (session record)
  "Append RECORD as an active instruction note to SESSION."
  (benedict-session-note
   session
   (benedict-project--instruction-text record)
   (list :context t
         :source 'benedict-project
         :benedict-project-instruction
         (list :path (plist-get record :path)
               :identity (plist-get record :identity)))))

(defun benedict-project--instruction-origin (entry)
  "Return ENTRY's project instruction origin metadata, or nil."
  (benedict-entry-meta-get entry :benedict-project-instruction))

(defun benedict-project--context-history (session)
  "Return SESSION's applicable context history in chronological order.
Use validated compaction history when the optional compact library is available;
otherwise use context entries on the ordinary session path.  Signal
`benedict-store-error' for invalid stored history rather than falling back to
unvalidated history."
  (if (require 'benedict-compact nil t)
      (benedict-compact-context-history session)
    (seq-filter #'benedict-entry-context-p (benedict-session-path session))))

(defun benedict-project--matching-note (session record)
  "Return SESSION's newest durable note matching instruction RECORD."
  (seq-find
   (lambda (entry)
     (let ((origin (benedict-project--instruction-origin entry)))
       (and origin
            (equal (plist-get origin :path) (plist-get record :path))
            (equal (plist-get origin :identity) (plist-get record :identity)))))
   (reverse (benedict-project--context-history session))))

(defun benedict-project-refresh-instructions (session &optional path)
  "Refresh SESSION's instructions for PATH and return applicable records.

PATH defaults to the captured project root.  The root AGENTS.md and only the
nested AGENTS.md files on PATH's ancestor chain are read.  Changed files are
appended as new durable context notes; superseded and removed notes remain in
history but are excluded from later provider context.  Instruction contents
are inert text: this function neither evaluates them nor changes permissions.
Signal `benedict-project-error' for a missing session root or out-of-root PATH."
  (let* ((root (or (benedict-session-get session :benedict-project-root)
                   (signal 'benedict-project-error
                           (list "Session has no captured project root"))))
         (target (or path root))
         (state (benedict-project--state session))
         (scope (benedict-project--canonical-path target))
         (records (mapcar #'benedict-project--read-instruction
                          (benedict-project--instruction-files root target)))
         (active (plist-get state :active)))
    ;; One active scope prevents instructions from a previously accessed
    ;; sibling from leaking into work on the current path.
    (setf (plist-get state :scope) scope)
    (let ((all records))
      (dolist (record records)
        (let ((old (seq-find
                    (lambda (item)
                      (equal (plist-get item :path) (plist-get record :path)))
                    active)))
          (unless (or (and old (equal (plist-get old :identity)
                                      (plist-get record :identity)))
                      (benedict-project--matching-note session record))
            (benedict-project--instruction-note session record))))
      (setf (plist-get state :active) all))
    (benedict-session-put session benedict-project--instructions-key state)
    records))

(defun benedict-project-record-access (session path)
  "Update SESSION's instruction scope for a structured access to PATH.

If project instructions are not attached, leave SESSION unchanged.  An access
outside the captured root selects only the root scope, never outside rules.
PATH may be a file or the requested directory of a search.  Signal
`benedict-project-error' if the captured project root is unavailable."
  (when (benedict-session-get session benedict-project--instructions-key)
    (let ((root (or (benedict-session-get session :benedict-project-root)
                    (signal 'benedict-project-error
                            (list "Session has no captured project root")))))
      (benedict-project-refresh-instructions
       session (if (benedict-project--path-in-root-p path root) path root)))))

(defun benedict-project-check-mutation (session path)
  "Refresh SESSION on a rules mismatch and return a reconsideration plist.

PATH is the final canonical target.  Outside-root targets use only root rules.
On mismatch, select the applicable scope for the next request; do not mutate
PATH.  Return nil when discovery is unattached or the sent rules match.  Signal
`benedict-project-error' if the captured project root is unavailable."
  (when (benedict-session-get session benedict-project--instructions-key)
    (let* ((root (or (benedict-session-get session :benedict-project-root)
                     (signal 'benedict-project-error
                             (list "Session has no captured project root"))))
           (scope (if (benedict-project--path-in-root-p path root) path root))
           (records (mapcar #'benedict-project--read-instruction
                            (benedict-project--instruction-files root scope)))
           (expected
            (mapcar (lambda (record)
                      (list (plist-get record :path) (plist-get record :identity)
                            (benedict-project--instruction-text record)))
                    records))
           (run (benedict-session-run session))
           (sent (and run
                      (delq nil
                            (mapcar (lambda (entry)
                                      (when-let* (((benedict-entry-context-p entry))
                                                  (origin (benedict-project--instruction-origin entry)))
                                        (list (plist-get origin :path)
                                              (plist-get origin :identity)
                                              (benedict-entry-text entry))))
                                    (benedict-run-request-entries run))))))
      (unless (and run (equal expected sent))
        (benedict-project-refresh-instructions session scope)
        (list :status 'instructions-changed :path path
              :instruction-paths (mapcar (lambda (record) (plist-get record :path)) records)
              :action "Reconsider the mutation after reading the project instructions in this request.")))))

(defun benedict-project-active-instructions (session &optional path)
  "Return active instruction records for SESSION, refreshing when PATH is given.

When PATH is non-nil, refresh and return only records applicable to that path.
Each returned plist contains `:path', `:identity', and the inert `:text'.
Signal `benedict-project-error' when PATH is outside the captured root."
  (copy-tree
   (if path
       (benedict-project-refresh-instructions session path)
     (plist-get (benedict-session-get session benedict-project--instructions-key) :active))))

(defun benedict-project--filter-instructions (entries session)
  "Replace project instruction notes in ENTRIES with SESSION's active set.

Active notes are emitted exactly once in root-to-nested record order, ahead of
ordinary conversation and attachment entries."
  (let* ((active (plist-get (benedict-session-get session benedict-project--instructions-key) :active))
         (ordinary (seq-remove #'benedict-project--instruction-origin entries))
         (seen nil)
         notes)
    (dolist (record active)
      (let ((key (cons (plist-get record :path)
                       (plist-get record :identity))))
        (unless (member key seen)
          (push key seen)
          (when-let* ((note (benedict-project--matching-note session record)))
            (setq notes (append notes (list note)))))))
    (append notes ordinary)))

(defun benedict-project--prepare-instructions (request next _fail)
  "Refresh known instruction scopes before continuing REQUEST through NEXT."
  (let* ((session benedict-current-session)
         (state (benedict-project--state session)))
    (if (plist-get state :scope)
        (benedict-project-refresh-instructions session (plist-get state :scope))
      (benedict-project-refresh-instructions session))
    ;; The kernel built REQUEST before asynchronous preparation began.  Replace
    ;; that snapshot so this very request sees an edit or removal just read.
    (setq request (copy-sequence request))
    (plist-put request :entries
               (benedict-project--filter-instructions
                (plist-get request :entries) session))
    (funcall next request))
  nil)

(defun benedict-project-attach-instructions (session root)
  "Mutate SESSION by attaching project instruction handling for ROOT.

For an absolute ROOT, initialize instructions and install refresh and context
filter hooks.  A nil ROOT filters historical project instructions without
performing discovery or enabling mutation checks.  Return SESSION.  No project
Lisp is loaded.  Signal `benedict-project-error' for a root mismatch or invalid
instruction scope; propagate file conditions."
  (when root
    (unless (equal (file-name-as-directory (file-truename root))
                   (file-name-as-directory
                    (file-truename
                     (or (benedict-session-get session :benedict-project-root) root))))
      (signal 'benedict-project-error (list "Session root mismatch" root))))
  (benedict-session-add-hook session 'benedict-context-filter-functions
                             #'benedict-project--filter-instructions)
  (if root
      (progn
        (benedict-session-add-hook session 'benedict-request-prepare-functions
                                   #'benedict-project--prepare-instructions -100)
        (benedict-project-refresh-instructions session root))
    (benedict-session-remove-hook session 'benedict-request-prepare-functions
                                  #'benedict-project--prepare-instructions)
    (benedict-session-put session benedict-project--instructions-key nil))
  session)

(defun benedict-project--check-snapshot-size (text limit)
  "Return TEXT when within LIMIT bytes, otherwise signal a size condition."
  (let ((bytes (string-bytes text)))
    (when (> bytes limit)
      (signal 'benedict-project-context-too-large (list bytes limit)))
    text))

(cl-defun benedict-project-attach-snapshot
    (session text &key source kind revision (byte-limit benedict-project-attachment-byte-limit))
  "Attach immutable TEXT to SESSION and return its durable context note.

SOURCE is the absolute source path, KIND identifies the snapshot type, and
REVISION identifies the editor revision from which it was copied.  The note
records a SHA-256 content identity and survives context compaction through its
`:context' metadata.  Signal `benedict-project-context-too-large' when TEXT
exceeds BYTE-LIMIT, or `benedict-project-error' when SOURCE is outside the
session project."
  (let* ((root (benedict-session-get session :benedict-project-root))
         (source (benedict-project--canonical-path source)))
    (unless (and root (benedict-project--path-in-root-p source root))
      (signal 'benedict-project-error
              (list "Attachment source is outside the session project" source root)))
    (benedict-project--check-snapshot-size text byte-limit)
    ;; Registering the path surfaces newly applicable nested instructions
    ;; before the scoped snapshot enters model context.
    (benedict-project-refresh-instructions session source)
    (let ((identity (secure-hash 'sha256 text)))
      (benedict-session-note
       session
       (format "Editor %s snapshot from %s (revision %s, sha256 %s):\n\n%s"
               (or kind 'content) source revision identity text)
       (list :context t :source 'benedict-project
             :benedict-editor-attachment
             (list :kind (or kind 'content) :path source :revision revision
                   :identity identity :bytes (string-bytes text)))))))

(provide 'benedict-project)
;;; benedict-project.el ends here
