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

(defun benedict-project--advance-history-association (association entry)
  "Return ASSOCIATION advanced by ENTRY without accessing the filesystem.
ASSOCIATION has `:seen', `:project-event', and `:root' fields.  An explicit
project event permanently supersedes legacy roots, including when nil or invalid."
  (if (benedict-entry-meta-member entry :benedict-project-association)
      (list :seen t :project-event t :root
            (benedict-project--history-root-value
             (benedict-entry-meta-get entry :benedict-project-association)))
    (let ((legacy (benedict-entry-meta-get entry :benedict-workspace)))
      (if (and (not (plist-get association :project-event)) (proper-list-p legacy)
               (plist-member legacy :root))
          (list :seen t :project-event nil :root
                (benedict-project--history-root-value (plist-get legacy :root)))
        association))))

(defun benedict-project--history-association (path)
  "Return (PROJECT-EVENT-P . ROOT) for chronological history PATH."
  (let (association)
    (dolist (entry path)
      (setq association (benedict-project--advance-history-association association entry)))
    (cons (plist-get association :project-event) (plist-get association :root))))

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
  "Return applicable AGENTS.md file pairs from ROOT outward to PATH.

Each pair holds the discovery path and the validated canonical path.  The root
file comes first.  A nested file applies to its directory and every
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
           files)
      (dolist (part parts)
        (setq cursor (file-name-as-directory (expand-file-name part cursor)))
        (setq directories (append directories (list cursor))))
      (dolist (dir directories files)
        (let ((candidate (expand-file-name "AGENTS.md" dir)))
          (when (file-regular-p candidate)
            (setq candidate (file-truename candidate))
            (when (benedict-project--path-in-root-p candidate root)
              (setq files (append files (list (cons (expand-file-name "AGENTS.md" dir)
                                                    candidate)))))))))))

(defun benedict-project--read-instruction (file)
  "Return a persistence-safe record for FILE's discovery and canonical paths."
  (let ((text (with-temp-buffer
                (insert-file-contents (cdr file))
                (buffer-substring-no-properties (point-min) (point-max)))))
    (list :path (cdr file)
          :origin (car file)
          :identity (secure-hash 'sha256 text)
          :text text)))

(defun benedict-project--origin (record)
  "Return RECORD's discovery origin, including legacy records."
  (or (plist-get record :origin) (plist-get record :path)))

(defun benedict-project--same-instruction-p (first second)
  "Return non-nil when FIRST and SECOND identify the same instruction origin."
  (and (equal (benedict-project--origin first) (benedict-project--origin second))
       (equal (plist-get first :path) (plist-get second :path))
       (equal (plist-get first :identity) (plist-get second :identity))
       (equal (plist-get first :text) (plist-get second :text))))

(defun benedict-project--state (session)
  "Return SESSION's instruction state, creating it when necessary."
  (or (benedict-session-get session benedict-project--instructions-key)
      (benedict-session-put
       session benedict-project--instructions-key
       (list :attached t :scope nil :records nil))))

(defun benedict-project--context-history (session)
  "Return SESSION's applicable context history in chronological order.
Use validated compaction history when the optional compact library is available;
otherwise use context entries on the ordinary session path.  Signal
`benedict-store-error' for invalid stored history rather than falling back to
unvalidated history."
  (if (require 'benedict-compact nil t)
      (benedict-compact-context-history session)
    (seq-filter #'benedict-entry-context-p (benedict-session-path session))))

(defun benedict-project--scope-text (scope records &optional removed superseded)
  "Render active SCOPE and RECORDS, noting REMOVED and SUPERSEDED origins."
  (concat
   (format "Project instruction scope: %s\nThis replaces all earlier project instruction scopes. Only the rules below are active; omitted rules are no longer active."
           scope)
   (when removed
     (format "\n\nNo longer active (removed or outside scope): %s"
             (mapconcat #'identity removed ", ")))
   (when superseded
     (format "\n\nSuperseded by changed instructions: %s"
             (mapconcat #'identity superseded ", ")))
   (if records
       (mapconcat (lambda (record)
                    (format "\n\nProject instructions from %s:\n\n%s"
                            (plist-get record :path) (plist-get record :text)))
                  records "")
     "\n\nNo project instructions apply.")))

(defun benedict-project--compact-record (record)
  "Return RECORD without `:text', storing `:text-length' for version 4 events."
  (list :path (plist-get record :path)
        :origin (plist-get record :origin)
        :identity (plist-get record :identity)
        :text-length (length (plist-get record :text))))

(defun benedict-project--delta-prefix (removed superseded &optional removed-origins restored-origins)
  "Return the delta header prefix for REMOVED, SUPERSEDED, REMOVED-ORIGINS, and RESTORED-ORIGINS."
  (concat
   "Project instruction update: Rules apply only within the discovery directory and descendants, and wherever this file is linked as AGENTS.md."
   (when (or removed removed-origins)
     (format "\n\nNo longer active (removed): %s"
             (mapconcat #'identity
                        (delete-dups (append removed (mapcar (lambda (record) (plist-get record :origin))
                                                             removed-origins))) ", ")))
   (when superseded
     (format "\n\nSuperseded by changed instructions: %s" (mapconcat #'identity superseded ", ")))
   (when restored-origins
     (mapconcat (lambda (record)
                  (format "\n\nRestored instruction origin %s resolves to %s (sha256 %s)."
                          (benedict-project--origin record) (plist-get record :path)
                          (plist-get record :identity)))
                restored-origins ""))))

(defun benedict-project--delta-text (records removed superseded &optional removed-origins restored-origins)
  "Render RECORDS, REMOVED, SUPERSEDED, REMOVED-ORIGINS and RESTORED-ORIGINS."
  (concat
   (benedict-project--delta-prefix removed superseded removed-origins restored-origins)
   (mapconcat (lambda (record)
                (format "\n\nProject instructions from %s (discovered at %s):\n\n%s"
                        (plist-get record :path) (or (plist-get record :origin) (plist-get record :path))
                        (plist-get record :text)))
              records "")))

(defun benedict-project--hydrate-v4-records (content event)
  "Extract and verify version 4 records from CONTENT for EVENT.
Return `(t . RECORDS)' with `:text' hydrated when valid, or nil if invalid."
  (let* ((prefix (benedict-project--delta-prefix (plist-get event :removed)
                                                 (plist-get event :superseded)
                                                 (plist-get event :removed-origins)
                                                 (plist-get event :restored-origins)))
         (text (and (listp content) content
                    (eq (benedict-block-type (car content)) 'text)
                    (null (cdr content))
                    (benedict-block-get (car content) :text))))
    (when (and (stringp text) (string-prefix-p prefix text))
      (let ((pos (length prefix))
            (ok t)
            hydrated)
        (dolist (record (plist-get event :records))
          (when ok
            (let* ((path (plist-get record :path))
                   (origin (or (plist-get record :origin) path))
                   (identity (plist-get record :identity))
                   (len (plist-get record :text-length))
                   (header (and (stringp path) (stringp origin)
                                (format "\n\nProject instructions from %s (discovered at %s):\n\n"
                                        path origin)))
                   (end (and header (natnump len) (+ pos (length header) len))))
              (if (and header
                       (not (plist-member record :text))
                       (natnump len)
                       (stringp identity)
                       (<= end (length text))
                       (string= header (substring text pos (+ pos (length header)))))
                  (let ((extracted (substring text (+ pos (length header)) end)))
                    (if (equal identity (secure-hash 'sha256 extracted))
                        (progn
                          (push (list :path path
                                      :origin (plist-get record :origin)
                                      :identity identity
                                      :text extracted)
                                hydrated)
                          (setq pos end))
                      (setq ok nil)))
                (setq ok nil)))))
        (when (and ok (= pos (length text)))
          (let ((records (nreverse hydrated)))
            (when (equal content
                         (benedict-entry-normalize-content
                          (benedict-project--delta-text
                           records
                           (plist-get event :removed)
                           (plist-get event :superseded)
                           (plist-get event :removed-origins)
                           (plist-get event :restored-origins))))
              (cons t records))))))))

(defun benedict-project--scope-event (entry root)
  "Return ENTRY's valid instruction event for ROOT, or nil."
  (let* ((event (benedict-entry-meta-get entry :benedict-project-instruction-scope))
         (version (plist-get event :version)))
    (when (and (benedict-entry-note-p entry)
               (benedict-entry-context-p entry)
               (equal (plist-get event :root) root)
               (stringp (plist-get event :scope)))
      (if (eql version 4)
          (when-let* ((result (benedict-project--hydrate-v4-records
                               (benedict-entry-content entry) event)))
            (let ((copy (copy-sequence event)))
              (plist-put copy :records (cdr result))
              copy))
        (when (and (seq-every-p (lambda (record)
                                  (and (stringp (plist-get record :path))
                                       (stringp (plist-get record :text))
                                       (equal (plist-get record :identity)
                                              (secure-hash 'sha256 (plist-get record :text)))))
                                (plist-get event :records))
                   (equal (benedict-entry-content entry)
                          (benedict-entry-normalize-content
                           (if (memq version '(2 3))
                               (benedict-project--delta-text (plist-get event :records)
                                                             (plist-get event :removed)
                                                             (plist-get event :superseded)
                                                             (plist-get event :removed-origins)
                                                             (plist-get event :restored-origins))
                             (benedict-project--scope-text (plist-get event :scope)
                                                           (plist-get event :records)
                                                           (plist-get event :removed)
                                                           (plist-get event :superseded))))))
          event)))))

(defun benedict-project--seen-records (entries root &optional initial)
  "Reconstruct per-origin records in ENTRIES for ROOT, starting with INITIAL."
  (let ((records (copy-sequence initial)) (bodies (copy-sequence initial)))
    (dolist (entry entries records)
      (when (benedict-entry-meta-member entry :benedict-project-instruction-scope)
        (let ((event (benedict-project--scope-event entry root)))
          (if (not event)
              (setq records nil bodies nil)
            (unless (memq (plist-get event :version) '(2 3 4))
              (setq records nil bodies nil))
            (dolist (path (plist-get event :removed))
              (setq records (seq-remove (lambda (record) (equal path (plist-get record :path))) records)))
            (dolist (old (plist-get event :removed-origins))
              (setq records (seq-remove (lambda (record) (equal (benedict-project--origin old)
                                                               (benedict-project--origin record))) records)))
            (dolist (restored (plist-get event :restored-origins))
              (when-let* ((body (seq-find (lambda (record)
                                           (and (equal (plist-get record :path) (plist-get restored :path))
                                                (equal (plist-get record :identity) (plist-get restored :identity))))
                                         bodies)))
                (let ((record (copy-sequence body)))
                  (plist-put record :origin (benedict-project--origin restored))
                  (setq records (seq-remove (lambda (old) (equal (benedict-project--origin old)
                                                                (benedict-project--origin record))) records))
                  (setq records (append records (list record))))))
            (dolist (record (plist-get event :records))
              (push record bodies)
              (setq records (seq-remove (lambda (old) (equal (benedict-project--origin old)
                                                            (benedict-project--origin record))) records))
              (setq records (append records (list record))))))))))

(defun benedict-project--removed-records (entries root)
  "Reconstruct removed records in ENTRIES for ROOT, indexed by discovery origin."
  (let (active removed)
    (dolist (entry entries removed)
      (when-let* ((event (benedict-project--scope-event entry root)))
        (unless (memq (plist-get event :version) '(2 3 4)) (setq active nil removed nil))
        (dolist (path (plist-get event :removed))
          (let* ((old (or (seq-find (lambda (record) (equal path (plist-get record :path))) active)
                          (cdr (seq-find (lambda (item) (equal path (plist-get (cdr item) :path)))
                                         removed))))
                 (origin (or (plist-get old :origin) path)))
            (setq active (seq-remove (lambda (record) (equal path (plist-get record :path))) active))
            (setq removed (cons (cons origin old) (assoc-delete-all origin removed)))))
        (dolist (record (plist-get event :removed-origins))
          (let ((origin (benedict-project--origin record)))
            (setq active (seq-remove (lambda (old) (equal origin (benedict-project--origin old))) active))
            (setq removed (cons (cons origin record) (assoc-delete-all origin removed)))))
        (dolist (record (append (plist-get event :restored-origins) (plist-get event :records)))
          (let ((origin (benedict-project--origin record)))
            (setq active (cons record (seq-remove (lambda (old) (equal origin (benedict-project--origin old))) active)))
            (setq removed (assoc-delete-all origin removed))))))))

(defun benedict-project--origin-current-p (record)
  "Return non-nil if RECORD's discovery origin still resolves to its file."
  (let ((origin (benedict-project--origin record)))
    (and (file-regular-p origin)
         (equal (file-truename origin) (plist-get record :path)))))

(defun benedict-project--latest-scope (entries root)
  "Return ENTRIES' latest instruction scope for ROOT, or nil if invalid.
Do not fall back to an earlier scope when the latest event is invalid."
  (when-let* ((entry (seq-find
                      (lambda (item)
                        (benedict-entry-meta-get item :benedict-project-instruction-scope))
                      (reverse entries))))
    (benedict-project--scope-event entry root)))

(defun benedict-project--refresh-instructions (session path &optional sent head)
  "Refresh SESSION at PATH against SENT records and history after HEAD."
  (let* ((root (or (benedict-session-get session :benedict-project-root)
                   (signal 'benedict-project-error (list "Session has no captured project root"))))
         (root (file-name-as-directory (file-truename root)))
         (history (benedict-project--context-history session))
         (state (benedict-session-get session benedict-project--instructions-key))
         (target (or path (plist-get state :scope)
                     (plist-get (benedict-project--latest-scope history root) :scope) root))
         (canonical (benedict-project--canonical-path target))
         (scope (file-name-as-directory
                 (if (file-directory-p canonical) canonical (file-name-directory canonical))))
         (records (mapcar #'benedict-project--read-instruction
                          (benedict-project--instruction-files root target)))
         (subsequent (and sent (if head (cdr (seq-drop-while
                                              (lambda (entry) (not (equal (benedict-entry-id entry) head)))
                                              history)) history)))
         (seen (if sent (benedict-project--seen-records subsequent root (cdr sent))
                 (benedict-project--seen-records history root)))
         changes removed superseded)
    (dolist (old seen)
      (unless (benedict-project--origin-current-p old) (push old removed)))
    (dolist (record records)
      (let ((old (seq-find (lambda (item) (equal (benedict-project--origin item)
                                                 (benedict-project--origin record))) seen)))
        (unless (and old (benedict-project--same-instruction-p old record))
          (when old (push (benedict-project--origin old) superseded))
          (push record changes))))
    (setq changes (nreverse changes) removed (nreverse removed) superseded (nreverse superseded))
    (when state (setf (plist-get state :scope) scope (plist-get state :records) records))
    (when (or changes removed)
      (benedict-session-note
       session (benedict-project--delta-text changes nil superseded removed)
       (list :context t :source 'benedict-project
             :benedict-project-instruction-scope
             (list :version 4 :root root :scope scope
                   :records (mapcar #'benedict-project--compact-record changes)
                   :removed nil :removed-origins removed :superseded superseded))))
    records))

(defun benedict-project-refresh-instructions (session &optional path)
  "Mutate SESSION by refreshing PATH's instructions; return applicable records.

PATH defaults to the most recently accessed scope, or the captured root.  Publish
only newly discovered, changed, or removed files as contextual instruction
updates.  Instruction text is inert and does not grant permissions.  Refreshing
does not attach handling; use `benedict-project-attach-instructions' for that.
Signal `benedict-project-error' for a missing session root or out-of-root PATH."
  (benedict-project--refresh-instructions session path))

(defconst benedict-project--context-queue-key :benedict-project-context-queue
  "Session property holding ordered, run-local context publications.")

(defun benedict-project--queue-context (session owner-key function &rest args)
  "Queue FUNCTION and ARGS for SESSION while OWNER-KEY retains its state."
  (let* ((run (benedict-session-run session))
         (queue (or (benedict-session-get session benedict-project--context-queue-key)
                    (benedict-session-put session benedict-project--context-queue-key
                                          (list :run nil :events nil :generation 0)))))
    (unless (eq run (plist-get queue :run))
      (setf (plist-get queue :events) nil (plist-get queue :run) run))
    (push (list owner-key (benedict-session-get session owner-key) function args)
          (plist-get queue :events))))

(defun benedict-project--publish-context (session)
  "Publish SESSION's queued context events in discovery order."
  (let* ((queue (benedict-session-get session benedict-project--context-queue-key))
         (run (benedict-session-run session))
         (generation (plist-get queue :generation))
         (events (and run (eq run (plist-get queue :run))
                      (reverse (plist-get queue :events)))))
    (when events
      (setf (plist-get queue :events) nil)
      (unwind-protect
          (dolist (event events)
            (when (and (eq run (benedict-session-run session))
                       (equal generation (plist-get queue :generation))
                       (eq (nth 1 event) (benedict-session-get session (car event))))
              (apply (nth 2 event) session (nth 3 event))))
        (when (and (equal generation (plist-get queue :generation))
                   (null (plist-get queue :events)))
          (setf (plist-get queue :run) nil))))))

(defun benedict-project--context-after-results (session entry)
  "Publish queued context for SESSION after the final tool-result ENTRY."
  (let ((run (benedict-session-run session)))
    (when (and run (benedict-entry-tool-result-p entry)
               (null (benedict-run-pending-calls run)))
      (benedict-project--publish-context session))))

(defun benedict-project--context-forked (session _old _new)
  "Discard SESSION's pending context on an explicit branch change."
  (when-let* ((queue (benedict-session-get session benedict-project--context-queue-key)))
    (cl-incf (plist-get queue :generation))
    (setf (plist-get queue :events) nil (plist-get queue :run) nil))
  (when-let* ((state (benedict-session-get session benedict-project--instructions-key)))
    (setf (plist-get state :scope) nil (plist-get state :records) nil)))

(defun benedict-project--install-context-queue (session)
  "Install ordered context publication hooks on SESSION."
  (benedict-session-add-hook session 'benedict-entry-end-functions
                             #'benedict-project--context-after-results most-positive-fixnum)
  (benedict-session-add-hook session 'benedict-run-end-functions
                             #'benedict-project--publish-context most-positive-fixnum)
  (benedict-session-add-hook session 'benedict-head-change-functions
                             #'benedict-project--context-forked))

(defun benedict-project--publish-access (session path observed)
  "Publish SESSION's OBSERVED records for PATH and refresh the current files."
  (let* ((root (file-name-as-directory (file-truename (benedict-session-get session :benedict-project-root))))
         (scope (file-name-as-directory
                 (if (file-directory-p path) path (file-name-directory path))))
         (state (benedict-session-get session benedict-project--instructions-key))
         (queue (benedict-session-get session benedict-project--context-queue-key))
         (generation (plist-get queue :generation))
         (seen (benedict-project--seen-records (benedict-project--context-history session) root))
         changes superseded)
    (dolist (record observed)
      (let ((old (seq-find (lambda (item) (equal (benedict-project--origin item)
                                                 (benedict-project--origin record))) seen)))
        (unless (and old (benedict-project--same-instruction-p old record))
          (when old (push (benedict-project--origin old) superseded))
          (push record changes))))
    (setq changes (nreverse changes) superseded (nreverse superseded))
    (when changes
      (benedict-session-note
       session (benedict-project--delta-text changes nil superseded)
       (list :context t :source 'benedict-project
             :benedict-project-instruction-scope
             (list :version 4 :root root :scope scope
                   :records (mapcar #'benedict-project--compact-record changes)
                   :removed nil :removed-origins nil :superseded superseded))))
    (when (and (eq state (benedict-session-get session benedict-project--instructions-key))
               (equal generation (plist-get queue :generation)))
      (benedict-project-refresh-instructions session path))))

(defun benedict-project--select-instructions (session scope)
  "Select SCOPE for SESSION, queueing publication during a run."
  (if (benedict-session-run session)
      (let* ((root (benedict-session-get session :benedict-project-root))
             (records (mapcar #'benedict-project--read-instruction
                              (benedict-project--instruction-files root scope))))
        (benedict-project--queue-context session benedict-project--instructions-key
                                         #'benedict-project--publish-access scope records))
    (benedict-project-refresh-instructions session scope)))

(defun benedict-project--pending-instructions (session)
  "Return instruction observations queued for SESSION's current run."
  (let ((queue (benedict-session-get session benedict-project--context-queue-key)) result)
    (when (eq (benedict-session-run session) (plist-get queue :run))
      (dolist (event (reverse (plist-get queue :events)))
        (when (and (eq (nth 2 event) #'benedict-project--publish-access)
                   (eq (nth 1 event) (benedict-session-get session (car event))))
          (setq result (append result (cadr (nth 3 event)))))))
    result))

(defun benedict-project-record-access (session path)
  "Update SESSION's instruction scope for a structured access to PATH.

If project instructions are not attached, leave SESSION unchanged.  An access
outside the captured root selects only the root scope, never outside rules.
PATH may be a file or the requested directory of a search.  Signal
`benedict-project-error' if the captured project root is unavailable."
  (when (benedict-session-get session benedict-project--instructions-key)
    (let* ((root (or (benedict-session-get session :benedict-project-root)
                     (signal 'benedict-project-error
                             (list "Session has no captured project root"))))
           (scope (if (benedict-project--path-in-root-p path root) path root)))
      (benedict-project--select-instructions session scope))))

(defun benedict-project-check-mutation (session path)
  "Mutate SESSION on a rules mismatch and return a reconsideration plist.

PATH is the final canonical target.  Outside-root targets use only root rules.
Each applicable current rule must be present in the producing request's actual
context.  Stale removed rules must also be revoked there.  On mismatch publish
updates for the next request and leave PATH unchanged.  Return nil when discovery
is unattached or rules match.  Signal `benedict-project-error' if root is unavailable."
  (when (benedict-session-get session benedict-project--instructions-key)
    (let* ((root (or (benedict-session-get session :benedict-project-root)
                     (signal 'benedict-project-error (list "Session has no captured project root"))))
           (root (file-name-as-directory (file-truename root)))
           (scope (if (benedict-project--path-in-root-p path root) path root))
           (records (mapcar #'benedict-project--read-instruction
                            (benedict-project--instruction-files root scope)))
           (run (benedict-session-run session))
           (entries (and run (benedict-run-request-entries run)))
           (sent (and run (benedict-project--seen-records entries root)))
           (invalid (seq-some (lambda (entry)
                                (and (benedict-entry-meta-member entry :benedict-project-instruction-scope)
                                     (not (benedict-project--scope-event entry root))))
                              entries))
           (sent-removed (benedict-project--removed-records entries root))
           (history (benedict-project--context-history session))
           (head (and history (benedict-entry-id (car (last history)))))
           (pending (benedict-project--pending-instructions session))
           (missing-removed
            (seq-filter
             (lambda (old)
               (let* ((record (cdr old))
                      (origin (and record (or (plist-get record :origin) (car old)))))
                 (and origin (not (assoc (car old) sent-removed))
                      (not (seq-some (lambda (current) (equal (benedict-project--origin current) (car old))) records))
                      (benedict-project--path-in-root-p scope (file-name-directory origin)))))
             (benedict-project--removed-records history root)))
           (known (append (benedict-project--seen-records history root) sent))
           (stale (append
                   (seq-filter (lambda (record)
                                 (let ((origin (benedict-project--origin record)))
                                   (and (not (assoc origin sent-removed))
                                        (not (benedict-project--origin-current-p record))
                                        (benedict-project--path-in-root-p scope
                                         (file-name-directory origin)))))
                               known)
                   (seq-filter (lambda (record)
                                 (and (not (benedict-project--origin-current-p record))
                                      (benedict-project--path-in-root-p
                                       scope (file-name-directory (benedict-project--origin record)))))
                               pending))))
      (unless (and run (not stale) (not invalid) (not missing-removed)
                   (seq-every-p (lambda (record)
                                  (seq-some (lambda (old) (benedict-project--same-instruction-p old record))
                                            sent))
                                records))
        (when (and run invalid)
          (let* ((valid (seq-filter (lambda (entry) (benedict-project--scope-event entry root)) entries))
                 (prior (benedict-project--seen-records valid root)))
            (benedict-project--queue-context session benedict-project--instructions-key
                                             #'benedict-project--refresh-instructions scope (cons t prior)
                                             head)))
        (if run
            (benedict-project--queue-context session benedict-project--instructions-key
                                             #'benedict-project--refresh-instructions scope
                                             (cons t (seq-uniq (append stale (mapcar #'cdr missing-removed) sent)
                                                               (lambda (a b) (equal (benedict-project--origin a)
                                                                                     (benedict-project--origin b)))))
                                             head)
          (benedict-project--refresh-instructions session scope
                                                  (cons t (append stale (mapcar #'cdr missing-removed) sent))
                                                  head))
        (list :status 'instructions-changed :path path
              :instruction-paths (mapcar (lambda (record) (plist-get record :path)) records)
              :action "Reconsider the mutation after reading the project instructions in this request.")))))

(defun benedict-project-active-instructions (session &optional path)
  "Return active instruction records for SESSION, refreshing when PATH is given.

When PATH is non-nil, refresh and return only records applicable to that path.
Each returned plist contains canonical `:path', discovery `:origin', `:identity',
and the inert `:text'.
Signal `benedict-project-error' when PATH is outside the captured root."
  (copy-tree
   (if path
       (benedict-project-refresh-instructions session path)
     (when-let* ((state (benedict-session-get session benedict-project--instructions-key))
                 (root (benedict-session-get session :benedict-project-root)))
       (if (plist-get state :scope)
           (plist-get state :records)
           (let* ((history (benedict-project--context-history session))
                  (root (file-name-as-directory (file-truename root)))
                  (scope (plist-get (benedict-project--latest-scope history root) :scope)))
             (when scope
               (seq-filter (lambda (record)
                             (benedict-project--path-in-root-p
                              scope (file-name-directory (or (plist-get record :origin)
                                                             (plist-get record :path)))))
                           (benedict-project--seen-records history root)))))))))

(defun benedict-project--context-event-p (entry)
  "Return non-nil if ENTRY is a project-scope or skill event."
  (or (benedict-entry-meta-get entry :benedict-project-instruction-scope)
      (benedict-entry-meta-get entry :benedict-skill)
      (benedict-entry-meta-get entry :benedict-skill-revocation)))

(defun benedict-project--order-context-events (entries session)
  "Order project and skill events in ENTRIES by SESSION's source history."
  (let ((rank (make-hash-table :test #'equal)) (index 0) events)
    (dolist (entry (benedict-project--context-history session))
      (puthash (benedict-entry-id entry) index rank)
      (cl-incf index))
    (dolist (entry entries)
      (when (benedict-project--context-event-p entry) (push entry events)))
    (setq events (sort events (lambda (a b)
                                (< (gethash (benedict-entry-id a) rank most-positive-fixnum)
                                   (gethash (benedict-entry-id b) rank most-positive-fixnum)))))
    (mapcar (lambda (entry)
              (if (benedict-project--context-event-p entry) (pop events) entry))
            entries)))

(defun benedict-project--filter-instructions (entries session)
  "Remove disabled, legacy, and foreign project instructions from ENTRIES for SESSION."
  (let* ((root (and (benedict-session-get session benedict-project--instructions-key)
                    (benedict-session-get session :benedict-project-root)))
         (root (and root (file-name-as-directory (file-truename root)))))
    (seq-remove
     (lambda (entry)
       (or (benedict-entry-meta-member entry :benedict-project-instruction)
           (and (benedict-entry-meta-member entry :benedict-project-instruction-scope)
                (or (null root)
                    (not (equal root (plist-get
                                      (benedict-entry-meta-get entry :benedict-project-instruction-scope)
                                      :root)))))))
     entries)))

(defun benedict-project--prepare-instructions (request next _fail)
  "Refresh instruction scopes before continuing REQUEST through NEXT."
  (let* ((session benedict-current-session)
         (before (benedict-session-head session)))
    (when (benedict-session-get session benedict-project--instructions-key)
      (benedict-project--publish-context session)
      (when (benedict-session-get session benedict-project--instructions-key)
        (benedict-project-refresh-instructions session)))
    (if (not (benedict-session-get session benedict-project--instructions-key))
        (progn
          (setq request (copy-sequence request))
          (plist-put request :entries
                     (benedict-project--filter-instructions (plist-get request :entries) session)))
      (unless (equal before (benedict-session-head session))
        (let* ((path (benedict-session-path session))
               (new (if before
                        (cdr (seq-drop-while
                              (lambda (entry) (not (equal (benedict-entry-id entry) before)))
                              path))
                      path)))
          (setq request (copy-sequence request))
          (plist-put request :entries
                     (append (plist-get request :entries)
                             (seq-filter
                              (lambda (entry)
                                (and (benedict-entry-context-p entry)
                                     (benedict-project--context-event-p entry)))
                              new))))))
    (funcall next request))
  nil)

(defun benedict-project--guard-disabled-request (session request)
  "Reject REQUEST if SESSION was disabled after its context was built."
  (let ((run (benedict-session-run session)))
    (when (or (and run (equal (benedict-run-generation run)
                              (benedict-session-get session :benedict-project-disabled-generation)))
              (and (not (benedict-session-get session benedict-project--instructions-key))
                   (seq-some (lambda (entry)
                               (or (benedict-entry-meta-member entry :benedict-project-instruction)
                                   (benedict-entry-meta-member entry :benedict-project-instruction-scope)))
                             (plist-get request :entries))))
      (signal 'benedict-project-error
              (list "Project instructions were disabled during request preparation")))))

(defun benedict-project--clear-disabled-generation (session)
  "Clear SESSION's completed disabled-preparation generation."
  (when (benedict-session-get session :benedict-project-disabled-generation)
    (benedict-session-put session :benedict-project-disabled-generation nil)))

(defun benedict-project-attach-instructions (session root)
  "Mutate SESSION by attaching project instruction handling for ROOT.

For an absolute ROOT, initialize instructions and install refresh and context
filter hooks.  A nil ROOT filters all project instruction notes without
performing discovery or enabling mutation checks, even if SESSION retains a
project association.  A request whose preparation was underway when disabled
is rejected before dispatch, even if a later hook changes its entries.  A request
guard and run-end cleanup remain attached to enforce this boundary.  Return
SESSION.  No project Lisp is loaded.  Signal `benedict-project-error' for a root mismatch or invalid
instruction scope; propagate file conditions."
  (when root
    (unless (equal (file-name-as-directory (file-truename root))
                   (file-name-as-directory
                    (file-truename
                     (or (benedict-session-get session :benedict-project-root) root))))
      (signal 'benedict-project-error (list "Session root mismatch" root))))
  (benedict-session-add-hook session 'benedict-context-filter-functions
                             #'benedict-project--filter-instructions)
  (benedict-session-add-hook session 'benedict-context-filter-functions
                             #'benedict-project--order-context-events 100)
  (benedict-session-add-hook session 'benedict-request-execution-guard-functions
                             #'benedict-project--guard-disabled-request most-positive-fixnum)
  (benedict-session-add-hook session 'benedict-run-end-functions
                             #'benedict-project--clear-disabled-generation most-positive-fixnum)
  (if root
      (progn
        (benedict-project--state session)
        (benedict-session-add-hook session 'benedict-request-prepare-functions
                                   #'benedict-project--prepare-instructions -100)
        (benedict-project--install-context-queue session)
        (benedict-project-refresh-instructions session))
    (when-let* ((run (benedict-session-run session))
                ((benedict-run-preparation-active run)))
      (benedict-session-put session :benedict-project-disabled-generation
                            (benedict-run-generation run)))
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
`:context' metadata.  Refresh instructions for SOURCE only when instruction
handling is attached.  Signal `benedict-project-context-too-large' when TEXT
exceeds BYTE-LIMIT, or `benedict-project-error' when SOURCE is outside the
session project."
  (let* ((root (benedict-session-get session :benedict-project-root))
         (source (benedict-project--canonical-path source)))
    (unless (and root (benedict-project--path-in-root-p source root))
      (signal 'benedict-project-error
              (list "Attachment source is outside the session project" source root)))
    (benedict-project--check-snapshot-size text byte-limit)
    (when (benedict-session-get session benedict-project--instructions-key)
      (benedict-project-refresh-instructions session source))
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
