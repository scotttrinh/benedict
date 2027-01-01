;;; benedict-chat.el --- Chat buffer frontend for Benedict  -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Scott Trinh

;;; Commentary:

;; The chat frontend: a buffer, a mode, the commands, and the bridge from the
;; kernel's hooks to the buffer.  This is the only file in `ui/' that knows a
;; session exists.
;;
;; It is built entirely on SPEC-001 4.1 and 4.4 -- the published API and the
;; documented hooks -- which is Phase 5's actual exit criterion.  If something
;; here ever needs a private kernel accessor, that is a finding about the kernel
;; API and the API is what grows.
;;
;; THE BRIDGE.  The kernel emits `(SESSION ENTRY INDEX DELTA)' as a message
;; streams, and SPEC-001 4.3 asks a frontend to re-render the referenced block
;; rather than accumulate deltas itself.  `vui-stream' is how that is honoured:
;;
;;   entry-start   the streaming entry -> append its header, open no blocks yet
;;   entry-update  block INDEX -> `vui-stream-append-to' (O(delta)) for text,
;;                 `vui-stream-update' (O(block)) for a component row
;;   entry-end     render the text blocks as Markdown -- they are whole
;;                 now, and only now -- then finalize every node of that
;;                 entry, releasing its markers
;;   head-change   a fork moved head -> rebuild the transcript wholesale
;;
;; A node per BLOCK, not per entry, because block indexes interleave: SPEC-001
;; 7.4.1 records adapters opening a `function_call' item while a `message' item
;; is still streaming.  Keying on INDEX makes that a lookup instead of a special
;; case, and `vui-stream-open' hands back a ref that stays valid "even as tool
;; cards and later messages land underneath".
;;
;; Finalizing at entry end is load-bearing, not tidiness: a live node holds
;; buffer markers, and every later append pays for every marker still live.
;; Finalizing bounds the live set by concurrency instead of by transcript length.
;;
;; WHAT DOES NOT HAPPEN HERE.  Nothing calls `vui-set-state', and nothing
;; re-renders the root after mount except a deliberate rebuild.  See
;; `benedict-chat-render' for why a root re-render is destructive to a live
;; stream.  Because the stream functions write to the buffer directly rather than
;; scheduling a render, they are safe to call from a kernel hook running on a
;; timer, with no `vui-async-callback' wrapper -- which is the bulk of the
;; complexity the pre-reset bridge carried.
;;
;; TWO WAYS TO DESTROY THIS BUFFER, both of which look innocent:
;;
;; - `vui-flush-sync' reads `vui--root-instance', which is BUFFER-LOCAL, so
;;   calling it inside a chat buffer forces a root re-render even though the
;;   name suggests it merely settles pending work.  Never call it here.  Nothing
;;   needs it: stream writes are synchronous, so the buffer is current as soon as
;;   a handler returns.
;;
;; - `vui-refresh', which `vui-mode' binds to \\`g', schedules the same root
;;   re-render.  `benedict-chat-mode-map' shadows it with
;;   `benedict-chat-revert'.
;;
;; Both cost the whole transcript AND silently drop every component row, which
;; is a rendering bug no assertion about buffer TEXT would catch -- the content
;; items are faithfully re-emitted.  That combination is how the pre-reset
;; frontend held a green suite while being unusable by hand.

;;; Code:

(require 'benedict)
(require 'benedict-message)
(require 'benedict-session)
(require 'benedict-core)
(require 'benedict-compact)
(require 'benedict-retry)
(require 'benedict-models)
(require 'benedict-project)
(require 'benedict-store)
(require 'benedict-skills)
(require 'benedict-approvals)
(require 'flymake)
(require 'vui)
(require 'benedict-chat-widgets)
(require 'benedict-chat-blocks)
(require 'benedict-chat-render)
(require 'benedict-chat-compose)

(declare-function benedict-distro-new-session "benedict-distro")
(declare-function benedict-distro-resume-session "benedict-distro")

;;;; Buffer-local state

(defvar-local benedict-chat--session nil
  "The `benedict-session' this buffer renders, or nil.")

(defvar-local benedict-chat--handle nil
  "The `vui-stream' handle owning this buffer's transcript region.")

(defvar-local benedict-chat--nodes nil
  "Hash table mapping a streaming entry to its block nodes.

Keyed on the entry OBJECT with `eq', because a streamed entry has no id
until it is appended -- `benedict-entry-start-functions' says so
explicitly.  Each value is itself a hash of block index to the
`vui-stream' node rendering that block.")

(defvar-local benedict-chat--active-tool nil
  "Safe summary of the current tool invocation, for the header line.")

(defvar-local benedict-chat--approval-prompts nil
  "Hash table of active approval prompt descriptors by request id.")

(defvar-local benedict-chat--header-closed nil
  "Non-nil when the header line was last drawn for a closed session.")

(defcustom benedict-chat-show-internal-notes nil
  "Non-nil to show internal bookkeeping notes in chat buffers by default.
`benedict-chat-toggle-internal-notes' overrides this setting in the current
chat buffer without changing the global default.  After changing the default,
use `benedict-chat-revert' to redraw existing buffers that inherit it."
  :type 'boolean
  :group 'benedict-chat)

(defvar benedict-chat--buffers
  (make-hash-table :test 'eq :weakness 'key)
  "Weak map from session to the buffer rendering it.

Weak on the key so that attaching a buffer never keeps a finished session
alive.  Handlers installed globally consult this and no-op for sessions
that never opted in, which is what lets two sessions coexist in one image
without their renderers interfering.")

;;;; Attachment

(defun benedict-chat-buffer-for-session (session)
  "Return the buffer rendering SESSION, or nil when it has none or it died."
  (when-let* ((buffer (gethash session benedict-chat--buffers)))
    (and (buffer-live-p buffer) buffer)))

(defun benedict-chat-attach (session buffer)
  "Attach BUFFER to SESSION and set its directory to the available project root.
Leave BUFFER's directory unchanged for rootless sessions or missing roots.
Return BUFFER."
  (when-let* ((root (benedict-session-get session :benedict-project-root))
              ((file-directory-p root)))
    (with-current-buffer buffer
      (setq-local default-directory (file-name-as-directory root))))
  (puthash session buffer benedict-chat--buffers)
  buffer)

(defun benedict-chat-detach (session)
  "Stop rendering SESSION and deny its visible approvals.
Return t when SESSION had a buffer."
  (when-let ((buffer (benedict-chat-buffer-for-session session)))
    (with-current-buffer buffer
      (when benedict-chat--approval-prompts
        (let (prompts)
          (maphash (lambda (_id prompt) (push prompt prompts))
                   benedict-chat--approval-prompts)
          (clrhash benedict-chat--approval-prompts)
          (dolist (prompt prompts)
            (when (plist-get prompt :active)
              (setf (plist-get prompt :active) nil)
              (benedict-chat--close-approval-review prompt)
              (funcall (plist-get prompt :respond)
                       (benedict-approval-request-id (plist-get prompt :request))
                       'deny)))))))
  (remhash session benedict-chat--buffers))

(defun benedict-chat--remove-approval-prompt (prompt)
  "Remove PROMPT's rendered region if it is live."
  (let ((start (plist-get prompt :start)) (end (plist-get prompt :end)))
    (when (and (marker-buffer start) (marker-buffer end))
      (with-current-buffer (marker-buffer start)
        (let ((inhibit-read-only t))
          (delete-region start end))))))

(defun benedict-chat--close-approval-review (prompt)
  "Destroy PROMPT's private review buffer, if present."
  (when-let* ((buffer (plist-get prompt :review-buffer)))
    (setf (plist-get prompt :review-buffer) nil)
    (when (buffer-live-p buffer) (kill-buffer buffer))))

(defun benedict-chat--unavailable-review-message (review)
  "Return the display message for an unavailable file REVIEW."
  (if-let* ((reason (plist-get review :reason)))
      (format "The checked edit is unavailable: %s\n"
              (substring-no-properties reason))
    "The checked edit is unavailable or stale.\n"))

(defun benedict-chat--open-approval-review (session prompt)
  "Display SESSION's current private review for active PROMPT."
  (unless (plist-get prompt :active)
    (user-error "Approval is no longer pending"))
  (benedict-chat--close-approval-review prompt)
  (let ((review (benedict-approvals-inspect session (plist-get prompt :request))))
    (unless review
      (when-let* ((chat (benedict-chat-buffer-for-session session)))
        (with-current-buffer chat
          (let ((inhibit-read-only t))
            (benedict-chat--render-approval-prompt prompt))))
      (user-error "Approval review is no longer available"))
    (let ((buffer (generate-new-buffer "*Benedict approval review*"))
          (print-length nil) (print-level nil) (print-circle t)
          (print-escape-newlines t))
      (setf (plist-get prompt :review-buffer) buffer)
      (with-current-buffer buffer
        (setq-local buffer-offer-save nil)
        (buffer-disable-undo)
        (insert (format "Tool: %s\nTarget: %s\n\n"
                        (plist-get review :tool)
                        (substring-no-properties (plist-get review :target))))
        (cond
         ((plist-get review :unavailable)
          (insert (benedict-chat--unavailable-review-message review)))
         ((plist-member review :diff)
          (insert "Diff:\n" (substring-no-properties (plist-get review :diff)) "\n"))
         ((plist-member review :cwd)
          (insert "Working directory: "
                  (substring-no-properties (plist-get review :cwd)) "\n")
          (if (plist-get review :shell)
              (insert "Shell:\n" (substring-no-properties (plist-get review :shell)) "\n")
            (insert "Exact argv (Lisp strings):\n"
                    (prin1-to-string (mapcar #'substring-no-properties
                                             (plist-get review :argv))) "\n")))
         ((plist-member review :form)
          (insert (plist-get review :authority) "\nForm:\n"
                  (substring-no-properties (or (plist-get review :form) "")) "\n"))
         (t (insert "No additional operation details are available.\n")))
        (goto-char (point-min))
        (special-mode)
        (setq-local buffer-offer-save nil)
        (buffer-disable-undo)
        (set-buffer-modified-p nil))
      (when (plist-get review :unavailable)
        (when-let* ((chat (benedict-chat-buffer-for-session session)))
          (with-current-buffer chat
            (let ((inhibit-read-only t))
              (benedict-chat--render-approval-prompt prompt)))))
      (pop-to-buffer buffer))))

(defun benedict-chat--render-approval-prompt (prompt)
  "Render active approval PROMPT at the end of the current chat buffer."
  (benedict-chat--remove-approval-prompt prompt)
  (let* ((request (plist-get prompt :request))
         (respond (plist-get prompt :respond))
         (session benedict-chat--session)
         (review (benedict-approvals-inspect session request))
         (scope (plist-get review :grant-scope))
         (start (make-marker)) (end (make-marker)))
    (setf (plist-get prompt :start) start (plist-get prompt :end) end)
    (goto-char (point-max))
    (set-marker start (point) (current-buffer))
    (insert (format "\nApproval [%s%s]\n"
                    (benedict-approval-request-session-id request)
                    (if-let ((child (benedict-approval-request-child-id request)))
                        (format "/child %s" child) "")))
    (if (not review)
        (insert "Review unavailable; this request is no longer current.\n")
      (insert (format "Tool: %s\nTarget: %s\nSession grant scope: category %s, base category %s, target %s\nApproval is not a sandbox.\n"
                      (plist-get review :tool)
                      (substring-no-properties (plist-get review :target))
                      (plist-get scope :category) (plist-get scope :base-category)
                      (substring-no-properties (plist-get scope :target))))
      (when (plist-get review :unavailable)
        (insert (benedict-chat--unavailable-review-message review)))
      (insert-text-button "Review details" 'follow-link t
                          'action (lambda (_button)
                                    (benedict-chat--open-approval-review session prompt)))
      (insert "  "))
    (dolist (choice (if (and review (not (plist-get review :unavailable)))
                        '(("Approve once" . allow-once)
                          ("Grant for session" . allow-session)
                          ("Deny" . deny))
                      '(("Deny" . deny))))
      (let ((decision (cdr choice)))
        (insert-text-button
         (car choice) 'follow-link t
         'action (lambda (_button)
                   (when (plist-get prompt :active)
                     (setf (plist-get prompt :active) nil)
                     (benedict-chat--close-approval-review prompt)
                     (remhash (benedict-approval-request-id request)
                              benedict-chat--approval-prompts)
                     (benedict-chat--remove-approval-prompt prompt)
                     (benedict-chat--refresh-header benedict-chat--session)
                     (funcall respond (benedict-approval-request-id request) decision))))
        (insert "  ")))
    (insert "\n")
    (set-marker end (point) (current-buffer))))

(defun benedict-chat--render-approval-prompts ()
  "Re-render every active approval prompt in the current chat buffer."
  (when benedict-chat--approval-prompts
    (maphash (lambda (_id prompt)
               (when (plist-get prompt :active)
                 (benedict-chat--render-approval-prompt prompt)))
             benedict-chat--approval-prompts)))

(defun benedict-chat--approval-presenter (session)
  "Return an asynchronous inline approval presenter for SESSION."
  (lambda (request respond)
    (if-let ((buffer (benedict-chat-buffer-for-session session)))
        (let ((prompt (list :request request :respond respond :active t
                            :review-buffer nil
                            :start (make-marker) :end (make-marker))))
          (with-current-buffer buffer
            (puthash (benedict-approval-request-id request) prompt
                     benedict-chat--approval-prompts)
            (let ((inhibit-read-only t))
              (benedict-chat--render-approval-prompt prompt)
              (benedict-chat--refresh-header session)))
          (lambda ()
            (when (plist-get prompt :active)
              (setf (plist-get prompt :active) nil)
              (benedict-chat--close-approval-review prompt)
              (when-let ((live-buffer (benedict-chat-buffer-for-session session)))
                (with-current-buffer live-buffer
                  (remhash (benedict-approval-request-id request)
                           benedict-chat--approval-prompts)
                  (benedict-chat--refresh-header session)))
              (benedict-chat--remove-approval-prompt prompt))))
      (funcall respond (benedict-approval-request-id request) 'deny)
      nil)))

(defmacro benedict-chat--in-buffer (session &rest body)
  "Evaluate BODY in SESSION's chat buffer, or do nothing when it has none."
  (declare (indent 1) (debug (form body)))
  `(when-let* ((buffer (benedict-chat-buffer-for-session ,session)))
     (with-current-buffer buffer
       (let ((inhibit-read-only t))
         ,@body))))

;;;; Node bookkeeping

(defun benedict-chat--node-table (entry)
  "Return the block-index-to-node table for ENTRY, creating it if needed.
MUTATES `benedict-chat--nodes'."
  (or (gethash entry benedict-chat--nodes)
      (puthash entry (make-hash-table :test 'eql) benedict-chat--nodes)))

(defun benedict-chat--node (entry index)
  "Return the stream node rendering ENTRY's block at INDEX, or nil."
  (when-let* ((table (gethash entry benedict-chat--nodes)))
    (gethash index table)))

(defconst benedict-chat--header-index -1
  "Node-table key for a streamed entry's header.

The header is a live node rather than static text because two of the
things it displays are unknown while the entry streams: its branch
position needs an id, and ids are minted at append time, and its stop
reason is only decided when the stream terminates.  Rendering it once at
entry start would permanently show neither.")

;;;; Rendering entries into the stream

(defun benedict-chat--tool-status (session call-id)
  "Return `done', `error', or nil for the tool call CALL-ID in SESSION.

Derived by pairing on the call id rather than read off the block: a
`tool-call' block carries no status, and D12 gives every call its own
`tool-result' entry, so the result is where the outcome lives."
  (let ((status nil))
    (dolist (entry (benedict-session-path session) status)
      (dolist (block (benedict-entry-tool-results entry))
        (when (equal (benedict-block-get block :id) call-id)
          (setq status (if (benedict-block-get block :error-p) 'error 'done)))))))

(defun benedict-chat--inspect-artifact (session artifact)
  "Display SESSION's retained ARTIFACT without launching a process."
  (require 'benedict-artifacts)
  (let ((result (condition-case err
                    (benedict-artifacts-read session artifact)
                  (benedict-artifacts-error
                   (user-error "Cannot read retained output: %s"
                               (error-message-string err))))))
    (benedict-chat--show-artifact-output (plist-get result :content))))

(defun benedict-chat--block-vnode (session block &optional assistant)
  "Return BLOCK's vnode for SESSION; ASSISTANT marks completed assistant text."
  (benedict-chat-block-vnode
   block
   (when (eq (benedict-block-type block) 'tool-call)
     (benedict-chat--tool-status session (benedict-block-get block :id)))
   (lambda (artifact) (benedict-chat--inspect-artifact session artifact))
   assistant session))

(defun benedict-chat--internal-note-p (entry)
  "Return non-nil when ENTRY is a bookkeeping note, not user-facing content."
  (and (benedict-entry-note-p entry)
       (seq-some (lambda (key) (benedict-entry-meta-member entry key))
                 '(:benedict-workspace :benedict-project-association
                   :benedict-operation :benedict-session-title))))

(defun benedict-chat--instruction-paths (entry)
  "Return labelled paths in project instruction ENTRY's stored metadata."
  (let* ((scope (benedict-entry-meta-get entry :benedict-project-instruction-scope))
         (legacy (benedict-entry-meta-get entry :benedict-project-instruction))
         paths)
    (when (proper-list-p scope)
      (dolist (pair '((:records . "Instructions")
                      (:removed-origins . "Removed")
                      (:restored-origins . "Restored")))
        (let ((records (plist-get scope (car pair))))
          (when (proper-list-p records)
            (dolist (record records)
              (when (proper-list-p record)
                (let ((path (or (plist-get record :origin) (plist-get record :path))))
                  (when (stringp path) (push (cons (cdr pair) path) paths))))))))
      (dolist (pair '((:removed . "Removed") (:superseded . "Superseded")))
        (let ((items (plist-get scope (car pair))))
          (when (proper-list-p items)
            (dolist (path items)
              (when (stringp path) (push (cons (cdr pair) path) paths)))))))
    (when (proper-list-p legacy)
      (when-let* ((path (plist-get legacy :path)) ((stringp path)))
        (push (cons "Instructions" path) paths)))
    (delete-dups (nreverse paths))))

(defun benedict-chat--open-instruction (session path)
  "Visit instruction PATH only if it is still a safe file in SESSION's root."
  (let* ((root (benedict-session-get session :benedict-project-root))
         (relative (and (stringp root) (file-name-absolute-p root)
                        (not (file-remote-p root))
                        (not (find-file-name-handler root 'file-truename))
                        (stringp path) (file-name-absolute-p path)
                        (not (file-remote-p path))
                        (not (find-file-name-handler path 'file-truename))
                        (condition-case nil
                            (let ((file-name-handler-alist nil))
                              (file-relative-name (file-truename path)
                                                  (file-name-as-directory (file-truename root))))
                          (file-error nil))))
         (target (and relative (benedict-chat--reference-target root relative))))
    (unless target (user-error "Project instruction file is unavailable or outside the project"))
    (find-file target)))

(defun benedict-chat--append-instruction-note (session entry)
  "Append a compact representation of project instruction ENTRY for SESSION."
  (let ((paths (benedict-chat--instruction-paths entry)))
    (vui-stream-append benedict-chat--handle (vui-text "Project instruction update"))
    (dolist (item paths)
      (let ((path (substring-no-properties (cdr item))))
        (vui-stream-append
         benedict-chat--handle
         (vui-fragment
          (vui-text (concat (car item) ": "))
          (vui-button (benedict-chat-one-line path 180)
            :on-click (lambda () (benedict-chat--open-instruction session path)))))))))

(defun benedict-chat--append-entry (session entry)
  "Append ENTRY of SESSION to the stream complete, as static content.

Skip hidden bookkeeping notes and summarize project instruction notes."
  (unless (and (benedict-chat--internal-note-p entry)
               (not benedict-chat-show-internal-notes))
    (vui-stream-append benedict-chat--handle
                       (benedict-chat-entry-header-vnode session entry))
    (if (and (benedict-entry-note-p entry)
             (or (benedict-entry-meta-member entry :benedict-project-instruction-scope)
                 (benedict-entry-meta-member entry :benedict-project-instruction)))
        (benedict-chat--append-instruction-note session entry)
      (dolist (block (benedict-entry-content entry))
        (vui-stream-append benedict-chat--handle
                           (benedict-chat--block-vnode
                            session block (benedict-entry-assistant-p entry)))))))

(defun benedict-chat--rebuild (session)
  "Rebuild this buffer's transcript from SESSION's current path.

MUTATES the buffer, the stream handle, and the node table.  Used when the
path changes wholesale -- a fork -- where there is no incremental answer
and a full rebuild is both correct and, being user-initiated, rare."
  (when benedict-chat--approval-prompts
    (maphash (lambda (_id prompt)
               (set-marker (plist-get prompt :start) nil)
               (set-marker (plist-get prompt :end) nil))
             benedict-chat--approval-prompts))
  (setq benedict-chat--handle (vui-make-stream "\n"))
  (clrhash benedict-chat--nodes)
  (vui-mount (vui-component 'benedict-chat-root :handle benedict-chat--handle)
             (buffer-name))
  (dolist (entry (benedict-session-path session))
    (benedict-chat--append-entry session entry))
  (when-let* ((entry (benedict-session-streaming-entry session)))
    (benedict-chat-on-entry-start session entry)
    (cl-loop for block in (benedict-entry-content entry)
             for index from 0
             when block do (benedict-chat-on-entry-update session entry index nil)))
  (when-let* ((calls (benedict-session-get session :benedict-unknown-tool-calls)))
    (vui-stream-append
     benedict-chat--handle
     (vui-text
      (concat "Unknown tool outcomes (not replayed):\n"
              (mapconcat
               (lambda (call)
                 (format "  • %s (%s): %s"
                         (plist-get call :name) (plist-get call :id)
                         (plist-get call :reason)))
               calls "\n") "\nProject changes are shared across histories.\n")
      :face 'warning)))
  (when-let* ((operations (benedict-session-get session :benedict-unknown-operations)))
    (vui-stream-append
     benedict-chat--handle
     (vui-text
      (concat "Unknown approvals and processes (not restored):\n"
              (mapconcat (lambda (operation)
                           (format "  • %s (%s): %s"
                                   (plist-get operation :kind) (plist-get operation :id)
                                   (plist-get operation :reason)))
                         operations "\n")
              "\nProject changes are shared across histories.\n")
      :face 'warning)))
  (benedict-chat--render-approval-prompts))

;;;; Hook handlers

(defun benedict-chat-on-entry-start (session entry)
  "Open ENTRY's region in SESSION's chat buffer.  Return nil.

Intended for `benedict-entry-start-functions', whose calling convention is
\(SESSION ENTRY) and whose return value is ignored.  Only a STREAMING
entry is opened here; every other kind is rendered whole at entry end,
because its content is already complete and rendering it twice would
merely flicker."
  (benedict-chat--in-buffer session
    (when (eq entry (benedict-session-streaming-entry session))
      (puthash benedict-chat--header-index
               (vui-stream-open benedict-chat--handle
                                (benedict-chat-entry-header-vnode session entry))
               (benedict-chat--node-table entry))))
  nil)

(defun benedict-chat-on-entry-update (session entry index delta)
  "Render ENTRY's block at INDEX after DELTA arrived.  Return nil.

Intended for `benedict-entry-update-functions', whose calling convention
is (SESSION ENTRY INDEX DELTA) and whose return value is ignored.  The
entry is already mutated, so the block is read from it rather than
reconstructed from DELTA -- except on the fast path, where DELTA is
exactly the text to append and appending it costs O(DELTA)."
  (benedict-chat--in-buffer session
    (when-let* ((blocks (benedict-entry-content entry))
                (block (nth index blocks)))
      (let ((table (benedict-chat--node-table entry))
            (node (benedict-chat--node entry index)))
        (cond
         ;; First sight of this block: open a node holding what it has so far.
         ((null node)
          (puthash index
                   (vui-stream-open
                    benedict-chat--handle
                    (if (benedict-chat-block-streams-p block)
                        (benedict-chat-streaming-text-vnode block)
                      (benedict-chat--block-vnode session block)))
                   table))
         ;; Growing text: append only the new characters.  This is the case
         ;; SPEC-001 4.3 is written for and the reason cost stays flat.
         ((and (benedict-chat-block-streams-p block)
               delta (not (string-empty-p delta)))
          (vui-stream-append-to node
                                (benedict-chat-streaming-delta-vnode delta)))
         ;; A component row: refresh the whole block.  A text block is not
         ;; refreshed here -- it is rewritten once at entry end, by
         ;; `benedict-chat--settle-text-blocks'.
         ((not (benedict-chat-block-streams-p block))
          (vui-stream-update node (benedict-chat--block-vnode session block)))))))
  nil)

(defun benedict-chat--settle-text-blocks (entry table)
  "Replace ENTRY's streamed text nodes in TABLE with formatted Markdown.

Mutate the chat buffer through `vui-stream-update'.  Text is inserted
plain while streaming, then fontified once when the entry ends."
  (let ((blocks (benedict-entry-content entry)))
    (maphash
     (lambda (index node)
       (when (>= index 0)
         (when-let* ((block (nth index blocks)))
           (when (benedict-chat-block-streams-p block)
             (vui-stream-update node (benedict-chat-text-vnode
                                      block (benedict-entry-assistant-p entry)))))))
     table)))

(defun benedict-chat-on-entry-end (session entry)
  "Finish ENTRY in SESSION's chat buffer.  Return nil.

Intended for `benedict-entry-end-functions', whose calling convention is
\(SESSION ENTRY) and whose return value is ignored.  Finalizes the nodes a
streamed entry opened, releasing their markers so later appends stop
paying for them; renders any other entry whole, since this is the first
point at which it exists in the transcript."
  (benedict-chat--in-buffer session
    (if-let* ((table (gethash entry benedict-chat--nodes)))
        (progn
          ;; Redraw the header now that the entry has been appended: this is
          ;; the first moment it has an id to find its siblings by, and the
          ;; first moment its stop reason is decided.
          (when-let* ((header (gethash benedict-chat--header-index table)))
            (vui-stream-update header
                               (benedict-chat-entry-header-vnode session entry)))
          ;; Before finalizing, while the nodes can still be written: the
          ;; text blocks are whole now, so this is when their markdown is.
          (benedict-chat--settle-text-blocks entry table)
          (maphash (lambda (_index node) (vui-stream-finalize node)) table)
          (remhash entry benedict-chat--nodes))
      (benedict-chat--append-entry session entry))
    (benedict-chat--refresh-header session))
  nil)

(defun benedict-chat-on-head-change (session _old new)
  "Rebuild SESSION's chat buffer after head moved to NEW.  Return nil.

Intended for `benedict-head-change-functions', whose calling convention is
\(SESSION OLD-ID NEW-ID) and whose return value is ignored.  This fires
only for moves no other hook reports -- in practice a fork -- where the
whole rendered path has changed."
  (benedict-chat--in-buffer session
    (benedict-chat--rebuild session)
    (benedict-chat--refresh-header session))
  nil)

(defun benedict-chat-on-state-change (session _old _new)
  "Redraw SESSION's header line for its new run state.  Return nil.

Intended for `benedict-state-change-functions', whose calling convention
is (SESSION OLD NEW) and whose return value is ignored."
  (benedict-chat--in-buffer session
    (when (memq _new '(stopping idle))
      (setq benedict-chat--active-tool nil))
    (benedict-chat--refresh-header session))
  nil)

(defun benedict-chat-on-retry-pending-change (session _pending)
  "Redraw SESSION's header when its automatic retry changes.  Return nil.
For `benedict-retry-pending-change-functions', called with (SESSION PENDING);
return values are ignored."
  (benedict-chat--in-buffer session
    (benedict-chat--refresh-header session))
  nil)

(defun benedict-chat-on-compact-state-change (session _active)
  "Redraw SESSION's header when compaction starts or ends.  Return nil.
For `benedict-compact-state-change-functions', called with (SESSION ACTIVE-P);
return values are ignored.  The redraw at the end shows the compacted context."
  (benedict-chat--in-buffer session
    (benedict-chat--refresh-header session))
  nil)

(defun benedict-chat-on-queue-change (session)
  "Redraw SESSION's header when its queued messages change.  Return nil.
For `benedict-queue-change-functions', called with (SESSION); return values
are ignored."
  (benedict-chat--in-buffer session
    (benedict-chat--refresh-header session))
  nil)

(defun benedict-chat--invocation-summary (invocation)
  "Return a compact summary of INVOCATION without private arguments."
  (let* ((name (benedict-invocation-name invocation))
         (key (cond ((memq name '(read-file search write-file edit-file)) :path)
                    ((eq name 'process-start) :cwd)
                    ((memq name '(process-wait process-inspect process-cancel)) :job_id)))
         (target (and key (benedict-tool-arg invocation key))))
    (concat (format "%s" name)
            (when (and (stringp target)
                       (or (not (eq key :job_id))
                           (string-match-p "\\`job-[[:alnum:]-]+\\'" target)))
              (format " %s" (benedict-chat-one-line target 100))))))

(defun benedict-chat-on-tool-start (session invocation)
  "Note that INVOCATION is running, for SESSION's header line.  Return nil.

Intended for `benedict-tool-start-functions', whose calling convention is
\(SESSION INVOCATION) and whose return value is ignored."
  (benedict-chat--in-buffer session
    (setq benedict-chat--active-tool (benedict-chat--invocation-summary invocation))
    (benedict-chat--refresh-header session))
  nil)

(defun benedict-chat-on-tool-end (session _invocation _result)
  "Clear SESSION's running-tool note.  Return nil.

Intended for `benedict-tool-end-functions', whose calling convention is
\(SESSION INVOCATION RESULT) and whose return value is ignored."
  (benedict-chat--in-buffer session
    (setq benedict-chat--active-tool nil)
    (benedict-chat--refresh-header session))
  nil)

(defun benedict-chat--pending-approvals ()
  "Return the start markers of this buffer's active approval prompts, in order."
  (let (markers)
    (when benedict-chat--approval-prompts
      (maphash (lambda (_id prompt)
                 (let ((start (plist-get prompt :start)))
                   (when (and (plist-get prompt :active) (marker-buffer start))
                     (push start markers))))
               benedict-chat--approval-prompts))
    (sort markers #'<)))

(defun benedict-chat--refresh-header (session)
  "Recompute the header line for SESSION in the current buffer."
  (setq benedict-chat--header-closed (and (benedict-store-session-closed-p session) t))
  (setq header-line-format
        (benedict-chat-header-line
         session
         :active-tool benedict-chat--active-tool
         :approvals (length (benedict-chat--pending-approvals))
         :internal-notes benedict-chat-show-internal-notes))
  (force-mode-line-update))

(defun benedict-chat--notice-closed-sessions ()
  "Redraw the header of every chat whose session was closed since it was drawn."
  ;; The store announces no closure, and any command may close a session.
  (maphash (lambda (session buffer)
             (when (and (buffer-live-p buffer)
                        (not (eq (and (benedict-store-session-closed-p session) t)
                                 (buffer-local-value 'benedict-chat--header-closed buffer)))
                        (eq session (buffer-local-value 'benedict-chat--session buffer)))
               (with-current-buffer buffer
                 (ignore-errors (benedict-chat--refresh-header session)))))
           benedict-chat--buffers))

;;;; Installation

;;;###autoload
(defun benedict-chat-install ()
  "Subscribe the chat renderer to the kernel's hooks.  Return t.

Idempotent, because `add-hook' with a named function is: calling this
twice, or reloading this file, subscribes nothing twice.  Installation is
a command rather than a bare `add-hook' at load time so that requiring
this file to reach a face or a helper does not quietly subscribe the
caller to every session in the image; handlers no-op for any session with
no attached buffer."
  (add-hook 'benedict-entry-start-functions #'benedict-chat-on-entry-start)
  (add-hook 'benedict-entry-update-functions #'benedict-chat-on-entry-update)
  (add-hook 'benedict-entry-end-functions #'benedict-chat-on-entry-end)
  (add-hook 'benedict-head-change-functions #'benedict-chat-on-head-change)
  (add-hook 'benedict-state-change-functions #'benedict-chat-on-state-change)
  (add-hook 'benedict-retry-pending-change-functions #'benedict-chat-on-retry-pending-change)
  (add-hook 'benedict-compact-state-change-functions #'benedict-chat-on-compact-state-change)
  (add-hook 'benedict-queue-change-functions #'benedict-chat-on-queue-change)
  (add-hook 'benedict-tool-start-functions #'benedict-chat-on-tool-start)
  (add-hook 'benedict-tool-end-functions #'benedict-chat-on-tool-end)
  (add-hook 'post-command-hook #'benedict-chat--notice-closed-sessions)
  t)

(defun benedict-chat-uninstall ()
  "Unsubscribe the chat renderer from the kernel's hooks.  Return t.
Does not detach any session or kill any buffer."
  (remove-hook 'benedict-entry-start-functions #'benedict-chat-on-entry-start)
  (remove-hook 'benedict-entry-update-functions #'benedict-chat-on-entry-update)
  (remove-hook 'benedict-entry-end-functions #'benedict-chat-on-entry-end)
  (remove-hook 'benedict-head-change-functions #'benedict-chat-on-head-change)
  (remove-hook 'benedict-state-change-functions #'benedict-chat-on-state-change)
  (remove-hook 'benedict-retry-pending-change-functions #'benedict-chat-on-retry-pending-change)
  (remove-hook 'benedict-compact-state-change-functions #'benedict-chat-on-compact-state-change)
  (remove-hook 'benedict-queue-change-functions #'benedict-chat-on-queue-change)
  (remove-hook 'benedict-tool-start-functions #'benedict-chat-on-tool-start)
  (remove-hook 'benedict-tool-end-functions #'benedict-chat-on-tool-end)
  (remove-hook 'post-command-hook #'benedict-chat--notice-closed-sessions)
  t)

;;;; Commands

(defun benedict-chat--reference-at-point ()
  "Return the complete assistant reference at point as (PATH . LINE), or nil."
  (when (get-text-property (point) 'benedict-chat-assistant-text)
    (let ((pos (point)) found)
      (save-excursion
        (beginning-of-line)
        (while (and (not found)
                    (re-search-forward "[^][(){}<>\"'` \t\n\r]+" (line-end-position) t))
          (when (and (<= (match-beginning 0) pos) (< pos (match-end 0))
                     (get-text-property (match-beginning 0) 'benedict-chat-assistant-text)
                     (not (text-property-not-all (match-beginning 0) (match-end 0)
                                                 'benedict-chat-assistant-text t)))
            (let ((token (match-string-no-properties 0)))
              (when (string-match "\\`\\([^:]+\\):\\([0-9]+\\)[.,;!?]*\\'" token)
                (setq found (cons (match-string 1 token)
                                  (string-to-number (match-string 2 token)))))))))
      found)))

(defun benedict-chat--reference-target (root path)
  "Return the safe canonical file for PATH under ROOT, or nil.
Do not invoke file-name handlers while resolving symlinks."
  (when (and (stringp root) (file-name-absolute-p root)
             (not (file-remote-p root))
             (not (find-file-name-handler root 'file-exists-p))
             (stringp path) (not (file-remote-p path))
             (not (file-name-absolute-p path))
             (not (string-prefix-p "~" path))
             (not (string-match-p "[:\0\n\r]" path))
             (not (member ".." (split-string path "/" t))))
    (condition-case nil
        (let ((target
               (let* ((file-name-handler-alist nil)
                      (base (file-name-as-directory (file-truename root)))
                      (file (file-truename (expand-file-name path base))))
                 (when (and (file-in-directory-p file base)
                            (file-regular-p file))
                   file))))
          (when (and target (not (file-remote-p target))
                     (not (find-file-name-handler target 'insert-file-contents)))
            target))
      (file-error nil))))

;;;###autoload
(defun benedict-chat-open-reference ()
  "Visit the existing project-relative assistant path:line at point.
Use the session's captured project root, not `default-directory'.
Lines must be positive fixnums and exist in the visited file.  Widen an
existing narrowed buffer if necessary to reach the absolute line, without
changing its contents.  Signal `user-error' if the reference or its target
is unsafe or unavailable, or the line is past the end of the file."
  (interactive)
  (let* ((reference (benedict-chat--reference-at-point))
         (root (and benedict-chat--session
                    (benedict-session-get benedict-chat--session :benedict-project-root)))
         (target (and reference (fixnump (cdr reference)) (> (cdr reference) 0)
                      (benedict-chat--reference-target root (car reference)))))
    (unless target (user-error "No safe project reference at point"))
    (find-file target)
    (let ((position (save-restriction
                      (widen)
                      (goto-char (point-min))
                      (unless (and (zerop (forward-line (1- (cdr reference))))
                                   (bolp))
                        (user-error "Project reference line is past end of file"))
                      (point))))
      (unless (<= (point-min) position (point-max)) (widen))
      (goto-char position))))

(defvar benedict-chat-mode-map
  (let ((map (make-sparse-keymap)))
    (define-key map (kbd "C-c C-s") #'benedict-chat-compose)
    (define-key map (kbd "C-c C-q") #'benedict-chat-edit-queue)
    (define-key map (kbd "C-c C-c") #'benedict-chat-abort)
    (define-key map (kbd "C-c C-r") #'benedict-chat-retry)
    (define-key map (kbd "C-c C-k") #'benedict-chat-compact)
    (define-key map (kbd "C-c C-o") #'benedict-chat-open-reference)
    (define-key map (kbd "C-c C-t") #'benedict-chat-toggle-internal-notes)
    (define-key map (kbd "C-c C-m") #'benedict-chat-switch-model)
    (define-key map (kbd "C-c C-n") #'benedict-chat-next-sibling)
    (define-key map (kbd "C-c C-p") #'benedict-chat-previous-sibling)
    ;; Shadow `vui-refresh'.  Its idea of a refresh is a root re-render, which
    ;; for a stream-backed buffer erases everything and re-emits only the
    ;; content items -- every tool card and reasoning section would vanish.
    ;; `benedict-chat-revert' rebuilds from the transcript instead.
    (define-key map (kbd "g") #'benedict-chat-revert)
    map)
  "Keymap for `benedict-chat-mode', consulted ahead of `vui-mode-map'.")

(define-derived-mode benedict-chat-mode vui-mode "Benedict"
  "Major mode for a Benedict chat transcript.

The buffer is read-only: input goes through \\[benedict-chat-compose], which
opens a compose buffer, or reads in the minibuffer with a prefix argument.
Sending during a run is not an error -- the kernel queues it as steering --
so one binding covers both cases.  Use \\[benedict-chat-edit-queue] to edit,
drop, or join queued messages.  Use
\\[benedict-chat-open-reference] on a completed assistant path:line to visit
an existing file under the captured project root.  Use
\\[benedict-chat-toggle-internal-notes] to show or hide bookkeeping notes."
  (setq-local word-wrap t)
  (setq-local truncate-lines nil)
  (setq-local benedict-chat--approval-prompts (make-hash-table :test #'equal))
  (add-hook 'kill-buffer-hook #'benedict-chat--on-kill nil t))

(defun benedict-chat--on-kill ()
  "Detach this chat's session before its buffer becomes invisible."
  (when benedict-chat--session
    (benedict-chat-detach benedict-chat--session)))

(defun benedict-chat--session-or-error ()
  "Return this buffer's session, or signal `benedict-session-error'."
  (or benedict-chat--session
      (signal 'benedict-session-error
              (list "Not a Benedict chat buffer" (current-buffer)))))

(defun benedict-chat--attachment-session ()
  "Return the sole live project chat session or prompt among several."
  (let (choices)
    (maphash
     (lambda (session buffer)
       (when (and (buffer-live-p buffer)
                  (benedict-session-get session :benedict-project-root))
         (push (cons (format "%s — %s"
                             (benedict-session-id session)
                             (benedict-session-get
                              session :benedict-project-root))
                     session)
               choices)))
     benedict-chat--buffers)
    (pcase choices
      ('nil (user-error "No live Benedict project chat"))
      (`((,_ . ,session)) session)
      (_ (cdr (assoc (completing-read "Attach to session: " choices nil t)
                     choices))))))

(defun benedict-chat--source-path (buffer)
  "Return BUFFER's absolute visited path or signal `user-error'."
  (or (buffer-file-name buffer)
      (user-error "The source buffer does not visit a file")))

;;;###autoload
(defun benedict-chat-attach-region (session buffer start end)
  "Attach BUFFER text between START and END to SESSION as a snapshot.

The selected text is copied immediately, including unsaved edits.
Interactively, use the active region in the current file buffer and select a
live project chat.  Signal `user-error' without a region, visited file, or live
project chat; propagate `benedict-project-error' and
`benedict-project-context-too-large' from snapshot attachment."
  (interactive
   (let ((buffer (current-buffer)))
     (unless (use-region-p) (user-error "No active region"))
     (list (benedict-chat--attachment-session) buffer
           (region-beginning) (region-end))))
  (let ((text (with-current-buffer buffer
                (buffer-substring-no-properties start end)))
        (revision (with-current-buffer buffer (buffer-chars-modified-tick))))
    (benedict-project-attach-snapshot
     session text :source (benedict-chat--source-path buffer)
     :kind 'region :revision revision)))

;;;###autoload
(defun benedict-chat-attach-buffer (session buffer)
  "Attach all visible text in BUFFER to SESSION as a snapshot.

Unsaved edits are included.  Interactively, attach the current file buffer to
a selected live project chat.  Signal `user-error' without a visited file or
live project chat; propagate `benedict-project-error' and
`benedict-project-context-too-large' from snapshot attachment."
  (interactive (list (benedict-chat--attachment-session) (current-buffer)))
  (let ((text (with-current-buffer buffer
                (buffer-substring-no-properties (point-min) (point-max))))
        (revision (with-current-buffer buffer (buffer-chars-modified-tick))))
    (benedict-project-attach-snapshot
     session text :source (benedict-chat--source-path buffer)
     :kind 'buffer :revision revision)))

;;;###autoload
(defun benedict-chat-attach-diagnostics (session buffer)
  "Attach current Flymake diagnostics in BUFFER to SESSION as a snapshot.

Each line records severity, source range, and diagnostic text.  Interactively,
use the current file buffer and select a live project chat.  Signal `user-error'
without a visited file or live project chat; propagate `benedict-project-error'
and `benedict-project-context-too-large' from snapshot attachment."
  (interactive (list (benedict-chat--attachment-session) (current-buffer)))
  (let* ((diagnostics (with-current-buffer buffer
                        (flymake-diagnostics (point-min) (point-max))))
         (text
          (if diagnostics
              (mapconcat
               (lambda (diagnostic)
                 (format "%s %d-%d: %s"
                         (flymake-diagnostic-type diagnostic)
                         (flymake-diagnostic-beg diagnostic)
                         (flymake-diagnostic-end diagnostic)
                         (substring-no-properties
                          (flymake-diagnostic-text diagnostic))))
               diagnostics "\n")
            "No diagnostics."))
         (revision (with-current-buffer buffer (buffer-chars-modified-tick))))
    (benedict-project-attach-snapshot
     session text :source (benedict-chat--source-path buffer)
     :kind 'diagnostics :revision revision)))

(defun benedict-chat--bind (session)
  "Bind the current chat buffer to SESSION and draw its transcript and header."
  (setq benedict-chat--session session)
  (setq benedict-chat--nodes (make-hash-table :test 'eq))
  (setq benedict-chat--active-tool nil)
  (benedict-chat-attach session (current-buffer))
  (when (benedict-session-get session :benedict-approvals)
    (benedict-approvals-set-presenter
     session (benedict-chat--approval-presenter session)))
  (let ((inhibit-read-only t))
    (benedict-chat--rebuild session))
  (benedict-chat--refresh-header session))

;;;###autoload
(defun benedict-chat-for-session (session)
  "Return a chat buffer rendering SESSION, creating and mounting it if needed.

MUTATES the global session-to-buffer map and subscribes the renderer
idempotently.  Renders whatever the session's transcript already holds,
so this is also how a resumed session is displayed."
  (benedict-chat-install)
  (let* ((existing (benedict-chat-buffer-for-session session))
         (ready (and existing
                     (with-current-buffer existing
                       (and (derived-mode-p 'benedict-chat-mode)
                            (eq benedict-chat--session session)))))
         (buffer (or existing
                     (generate-new-buffer (format "*benedict: %s*"
                                                  (benedict-session-id session))))))
    (unless ready
      (with-current-buffer buffer
        (benedict-chat-mode)
        (benedict-chat--bind session)))
    buffer))

(defun benedict-chat--titleable-session ()
  "Return this buffer's session, or signal `user-error' when it is closed."
  (let ((session (benedict-chat--session-or-error)))
    (when (benedict-store-session-closed-p session)
      (user-error "Session is closed"))
    session))

;;;###autoload
(defun benedict-chat-set-title (title)
  "Mutate this chat's session by setting its title to TITLE.
Interactively, edit the current title in the minibuffer.  Nil or a blank TITLE
clears it.  The title persists with the transcript.  Refresh the header line
and return the stored title, or nil when cleared.  Signal `user-error' for a
closed stored session, `benedict-session-error' outside a chat buffer, and
`wrong-type-argument' when TITLE is neither nil nor a string."
  (interactive
   (list (read-string "Session title: "
                      (benedict-session-title (benedict-chat--titleable-session)))))
  (let ((session (benedict-chat--titleable-session)))
    (prog1 (benedict-session-set-title session title)
      (benedict-chat--refresh-header session))))

;;;###autoload
(defun benedict-chat-toggle-internal-notes ()
  "Toggle visibility of bookkeeping notes in this chat buffer.
Rebuild the transcript without interrupting a live stream or pending approvals."
  (interactive)
  (benedict-chat--session-or-error)
  (setq-local benedict-chat-show-internal-notes (not benedict-chat-show-internal-notes))
  (benedict-chat-revert))

;;;###autoload
(defun benedict-chat-revert ()
  "Redraw this buffer from its session's current transcript path.

Bound to \\`g'.  Rebuilding from the transcript is the only correct way to
redraw a stream-backed buffer: `vui-refresh', which \\`g' would otherwise
run, re-renders the root, and a root re-render re-emits content items
while silently dropping every component row."
  (interactive)
  (let ((session (benedict-chat--session-or-error))
        (inhibit-read-only t))
    (benedict-chat--rebuild session)
    (benedict-chat--refresh-header session)))

;;;###autoload
(defun benedict-chat-send (text)
  "Submit TEXT to this buffer's session.

Interactively, reads TEXT in the minibuffer.  During a run the kernel
queues it as steering rather than starting a second run, so this is the
same command whether the agent is idle or working.  Signal `user-error'
for a closed stored session."
  (interactive (list (read-string "Benedict: ")))
  (let ((session (benedict-chat--session-or-error)))
    (when (benedict-store-session-closed-p session)
      (user-error "Session is closed"))
    (unless (string-empty-p (string-trim text))
      (prog1 (benedict-session-submit session text)
        (when (benedict-session-queued-p session)
          (benedict-chat--refresh-header session))))))

;;;###autoload
(defun benedict-chat-new-project-session (directory model &optional configure)
  "Create and display a stored session for DIRECTORY using resolved MODEL.
CONFIGURE is a current session configuration function or name, defaulting to
`coding'.  Interactively select DIRECTORY and MODEL.  Return the kernel session;
propagate conditions from `benedict-distro-new-session'."
  (interactive
   (list (read-directory-name "Project directory: " default-directory nil t)
         (benedict-models-read "Model: ")))
  (let* ((session (benedict-distro-new-session :directory directory :model model
                                              :configure (or configure 'coding)))
         (buffer (benedict-chat-for-session session)))
    (when (called-interactively-p 'interactive) (pop-to-buffer buffer))
    session))

(defun benedict-chat--choice-transcript (tip)
  "Load TIP without attaching a writer or assembling extensions."
  (benedict-store-load (benedict-store-tip-session-id tip)
                       :directory (benedict-store-tip-directory tip) :tip tip))

(defun benedict-chat--choice-details (tip transcript &optional competing)
  "Return display metadata for TIP and its TRANSCRIPT.
COMPETING means another maximal tip is present."
  (let* ((session (benedict-session-create :transcript transcript))
         (last-message (car (last (seq-filter
                                   (lambda (entry) (memq (benedict-entry-role entry)
                                                         '(user assistant)))
                                   (benedict-session-path session)))))
         (history (benedict-store-transcript-history transcript))
         (calls (benedict-recovery-unknown-tool-calls session history))
         (operations (benedict-recovery-unknown-operations session history)))
    (format "Page: %s  Head: %s\nTime: %s\nLast message: %s\nReason: %s%s%s\n"
            (car (benedict-store-tip-cursor tip)) (or (benedict-store-tip-head tip) "(empty)")
            (format-time-string "%Y-%m-%d %H:%M:%S %Z" (benedict-store-tip-time tip))
            (if last-message (benedict-entry-text last-message) "(none)")
            (if (benedict-store-tip-sealed tip) "sealed" "possibly still active (unsealed)")
            (if competing "; competing histories" "")
            (if (or calls operations)
                (format "; unknown calls: %S; unknown operations/approvals: %S" calls operations)
              ""))))

(defun benedict-chat--choice-insert-history (transcript &optional base)
  "Insert TRANSCRIPT entries not present in BASE, including their parent IDs."
  (dolist (entry (benedict-transcript-entries transcript))
    (unless (and base (benedict-transcript-entry base (benedict-entry-id entry)))
      (insert (format "\n%s  %s  parent: %s\n%s\n"
                      (benedict-entry-id entry) (benedict-entry-role entry)
                      (or (benedict-entry-parent entry) "(root)")
                      (benedict-entry-text entry))))))

(defun benedict-chat--choice-view (name text)
  "Display TEXT in a new read-only buffer named from NAME; return its window."
  (let ((buffer (generate-new-buffer name)))
    (with-current-buffer buffer
      (insert text)
      (goto-char (point-min))
      (special-mode))
    (display-buffer buffer)))

(defun benedict-chat--choice-read (prompt choices window)
  "Read PROMPT from CHOICES, making WINDOW scrollable from the minibuffer."
  (minibuffer-with-setup-hook
      (lambda () (setq minibuffer-scroll-window (and (window-live-p window) window)))
    (completing-read prompt choices nil t)))

(defun benedict-chat--choice-read-tip (tips prompt window)
  "Read one of TIPS with PROMPT, showing its page and head.
WINDOW is the view scrolled by `scroll-other-window' in the minibuffer."
  (let ((choices (mapcar (lambda (tip)
                           (cons (format "%s  head %s" (car (benedict-store-tip-cursor tip))
                                         (or (benedict-store-tip-head tip) "(empty)")) tip))
                         tips)))
    (cdr (assoc (benedict-chat--choice-read prompt choices window) choices))))

(defun benedict-chat--choose-continuation (id tips)
  "Interactively choose a continuation of ID from TIPS, or return nil on cancel."
  (let ((directory (benedict-store-tip-directory (car tips)))
        (overview (generate-new-buffer "*Benedict continuation choices*"))
        (view-window nil)
        (show-overview t)
        selected done)
    (unwind-protect
        (while (not done)
          (with-current-buffer overview
            (let ((inhibit-read-only t))
              (erase-buffer)
              (insert "Choose a continuation. Project changes are shared, not rolled back or isolated.\n"
                      "Unknown calls, approvals and processes are not retried or restored.\n"
                      "Use C-M-v to scroll the displayed view; choose Overview to return here.\n\n")
              (dolist (tip tips)
                (insert (benedict-chat--choice-details tip (benedict-chat--choice-transcript tip)
                                                       (> (length tips) 1)) "\n"))
              (goto-char (point-min))
              (special-mode)))
          (when show-overview
            (setq view-window (display-buffer overview)
                  show-overview nil))
          (pcase (benedict-chat--choice-read
                  "Continuation (C-M-v scrolls view): "
                  '("Continue" "Inspect" "Compare" "Overview" "Refresh" "Cancel") view-window)
            ("Overview" (setq show-overview t))
            ("Refresh" (setq tips (benedict-store-snapshot-tips
                                    (benedict-store-snapshot id :directory directory))
                             show-overview t))
            ("Cancel" (setq done t))
            ("Continue" (setq selected (benedict-chat--choice-read-tip tips "Continue tip: " view-window)
                              done t))
            ("Inspect"
             (when-let* ((tip (benedict-chat--choice-read-tip tips "Inspect tip: " view-window))
                         (transcript (benedict-chat--choice-transcript tip)))
               (setq view-window
                     (benedict-chat--choice-view
                      "*Benedict continuation preview*"
                      (with-temp-buffer
                        (insert (benedict-chat--choice-details tip transcript))
                        (benedict-chat--choice-insert-history transcript)
                        (buffer-string))))))
            ("Compare"
             (when-let* ((first (benedict-chat--choice-read-tip tips "First tip: " view-window))
                         (second (benedict-chat--choice-read-tip tips "Second tip: " view-window))
                         (common (benedict-store-common-history first second))
                         (left (benedict-chat--choice-transcript first))
                         (right (benedict-chat--choice-transcript second)))
               (setq view-window
                     (benedict-chat--choice-view
                      "*Benedict continuation comparison*"
                      (with-temp-buffer
                        (insert (format "Common cursor: %S  head: %s\n\nFirst:\n"
                                        (car common) (or (benedict-transcript-head (cdr common)) "(empty)")))
                        (insert (benedict-chat--choice-details first left))
                        (benedict-chat--choice-insert-history left (cdr common))
                        (insert "\nSecond:\n")
                        (insert (benedict-chat--choice-details second right))
                        (benedict-chat--choice-insert-history right (cdr common))
                        (buffer-string))))))))
      (when (buffer-live-p overview) (kill-buffer overview)))
    selected))

(defun benedict-chat--conversation-ids (&optional root directory)
  "Return conversation IDs in DIRECTORY by newest matching tip for ROOT.
A nil ROOT includes all histories.  Recency never selects a continuation."
  (let ((wanted (and root (file-name-as-directory (expand-file-name root)))) rows)
    (dolist (snapshot (benedict-store-list directory))
      (let (matches)
        (dolist (tip (benedict-store-snapshot-tips snapshot))
          (condition-case nil
              (let* ((transcript (benedict-store-load
                                  (benedict-store-tip-session-id tip)
                                  :directory directory :tip tip))
                     (history (benedict-store-transcript-history transcript))
                     (project-root (and wanted (benedict-project-history-root history))))
                (when (or (null wanted)
                          (and project-root
                               (equal wanted (file-name-as-directory
                                              (expand-file-name project-root)))))
                  (push (cons (benedict-store-tip-session-id tip)
                              (benedict-store-tip-time tip)) matches)))
            (error nil)))
        (when matches
          (push (car (sort matches (lambda (a b) (time-less-p (cdr b) (cdr a)))))
                rows))))
    (mapcar #'car (sort rows (lambda (a b) (time-less-p (cdr b) (cdr a)))))))

;;;###autoload
(cl-defun benedict-chat-resume-project-session
    (session-id &key model configure tip (directory nil directory-supplied-p)
                (system-prompt nil system-prompt-supplied-p))
  "Resume and display SESSION-ID under current MODEL and CONFIGURE.
MODEL must be a resolved model; CONFIGURE defaults to `coding'.  SYSTEM-PROMPT
replaces the default, including with nil.  TIP explicitly
selects a continuation.  Omitted DIRECTORY retains the recorded project; an
explicit nil detaches and a directory relocates.  Live sessions are returned
unchanged without prompting or reconfiguration.  Interactively choose a session,
inspect or compare interrupted histories, choose a missing-root resolution and
select a current model.  Return the kernel session, or nil on cancellation.
Propagate `benedict-store-choice-required', `benedict-project-error', and other
conditions from `benedict-distro-resume-session'."
  (interactive
   (let* ((root (ignore-errors (benedict-project-root default-directory)))
          (ids (or (and root (benedict-chat--conversation-ids root))
                   (benedict-chat--conversation-ids))))
     (unless ids (user-error "No stored Benedict project sessions"))
     (list (completing-read
            "Resume session: "
            (lambda (string predicate action)
              (if (eq action 'metadata)
                  '(metadata (display-sort-function . identity)
                             (cycle-sort-function . identity))
                (complete-with-action action ids string predicate)))
            nil t nil nil (car ids)))))
  (let* ((interactivep (called-interactively-p 'any))
         (live (benedict-store-live-session session-id))
         (selected tip) cancelled)
    (when (and interactivep (not live))
      (setq selected
            (condition-case condition
                (benedict-store-select-tip session-id nil tip)
              (benedict-store-choice-required
               (benedict-chat--choose-continuation session-id (cadr condition)))))
      (if (null selected)
          (setq cancelled t)
        (let* ((transcript (benedict-chat--choice-transcript selected))
               (root (benedict-project-history-root
                      (benedict-store-transcript-history transcript))))
          (when (and (not directory-supplied-p) root (not (file-directory-p root)))
            (pcase (completing-read
                    (format "Project %s is missing: " root)
                    '("Relocate" "Detach" "Cancel") nil t)
              ("Relocate" (setq directory (read-directory-name "Replacement project: " nil nil t)
                                directory-supplied-p t))
              ("Detach" (setq directory nil directory-supplied-p t))
              (_ (setq cancelled t)))))
        (unless cancelled
          (setq model (benedict-models-read "Model: ")))))
    (unless cancelled
      (let* ((args (append (list session-id :model model :configure (or configure 'coding)
                                 :tip selected)
                           (when directory-supplied-p (list :directory directory))
                           (when system-prompt-supplied-p (list :system-prompt system-prompt))))
             (session (or live (apply #'benedict-distro-resume-session args)))
             (buffer (benedict-chat-for-session session)))
        (when interactivep (pop-to-buffer buffer))
        session))))

(defun benedict-chat--check-reopen-root (root current)
  "Signal `user-error' unless project roots ROOT and CURRENT name one directory."
  (let ((normalize (lambda (directory)
                     (and directory
                          (file-name-as-directory (expand-file-name directory))))))
    (unless (equal (funcall normalize root) (funcall normalize current))
      (user-error "This session's project has changed; use %s to choose one"
                  'benedict-chat-resume-project-session))))

(defun benedict-chat--resume-closed (session)
  "Resume closed SESSION from its own store with its model and project root."
  (let* ((id (benedict-session-id session))
         (store-directory (car (benedict-session-get session :benedict-store-live-key)))
         (root (benedict-session-get session :benedict-project-root)))
    (if-let* ((live (benedict-store-live-session id store-directory)))
        (progn
          (benedict-chat--check-reopen-root
           root (benedict-session-get live :benedict-project-root))
          live)
        (let ((tip (benedict-store-select-tip id store-directory)))
          (benedict-chat--check-reopen-root
           root (benedict-project-history-root
                 (benedict-store-transcript-history
                  (benedict-chat--choice-transcript tip))))
          ;; An explicit directory reruns project discovery and may widen the root.
          (benedict-distro-resume-session
           id :store-directory store-directory :tip tip
           :model (benedict-session-model session))))))

;;;###autoload
(defun benedict-chat-reopen ()
  "Rebind this chat buffer to a live continuation of its closed stored session.
Resume the conversation's sealed tip from the same store, under the closed
session's model and project root, with the default distro configuration.  A
continuation that is already live is reused.  Redraw the transcript and header
line and return the live session.  Signal `user-error' when the session is not
closed, its live continuation is shown in another buffer, or that
continuation or the stored history has a different project root (use
`benedict-chat-resume-project-session' then).  Signal
`benedict-session-error' outside a chat buffer.  Propagate
`benedict-store-choice-required', `benedict-project-error', and other
conditions from `benedict-distro-resume-session', leaving this buffer unchanged."
  (interactive)
  (let ((session (benedict-chat--session-or-error)))
    (unless (benedict-store-session-closed-p session)
      (user-error "Session is not closed"))
    (let ((live (benedict-chat--resume-closed session)))
      (when (benedict-chat-buffer-for-session live)
        (user-error "Session is already open in another buffer"))
      (benedict-chat-detach session)
      (benedict-chat--bind live)
      live)))

;;;###autoload
(defun benedict-chat-abort ()
  "Abort this buffer's session and cancel pending compaction and retry.
Idempotent when the session is idle without pending work."
  (interactive)
  (let ((session (benedict-chat--session-or-error)))
    (benedict-compact-cancel session)
    (benedict-retry-cancel session)
    (benedict-session-abort session)))

;;;###autoload
(defun benedict-chat-compact ()
  "Summarize an idle chat's older history without removing its old branch.
Use \\[benedict-chat-abort] to cancel while the summary is being generated.
Signal `benedict-compact-error' when the session cannot be compacted."
  (interactive)
  (let ((session (benedict-chat--session-or-error)))
    (benedict-compact-start
     session (lambda (result)
               (pcase (car result)
                 ('success (message "Benedict compaction complete"))
                 ('cancelled (message "Benedict compaction cancelled"))
                 ('error (message "Benedict compaction failed: %S" (cadr result))))))
    (message "Benedict compaction started; C-c C-c cancels")))

;;;###autoload
(defun benedict-chat-retry ()
  "Retry this buffer's failed assistant attempt as a new visible run.

Bound to \\[benedict-chat-retry].  Signal `user-error' when the session is
active or its current head is not an errored assistant entry."
  (interactive)
  (benedict-retry-now (benedict-chat--session-or-error)))

;;;###autoload
(defun benedict-chat-switch-model (model)
  "Switch this idle chat session to MODEL and redraw its visible state.

Interactively, complete from registered provider catalogs with configured
favorites first.  Bound to \\[benedict-chat-switch-model]."
  (interactive
   (let* ((session (benedict-chat--session-or-error))
          (current (plist-get (benedict-models-current session) :spec)))
     (list (benedict-models-read "Switch model: " current))))
  (let ((session (benedict-chat--session-or-error)))
    (benedict-models-switch session model)
    (benedict-chat-revert)
    (message "Benedict now uses %s"
             (plist-get (benedict-models-current session) :spec))))

;;;###autoload
(defun benedict-chat-set-model-control (family value)
  "Set provider-supported control FAMILY to VALUE for this chat session.

Interactively, offer only controls declared by the current model.  FAMILY is
`reasoning' or `output'."
  (interactive
   (let* ((session (benedict-chat--session-or-error))
          (model (benedict-session-model session))
          (families
           (delq nil
                 (list (when (benedict-model-compat-get model :reasoning-controls)
                         'reasoning)
                       (when (benedict-model-compat-get model :output-controls)
                         'output))))
          (family (if families
                      (intern (completing-read "Control: " families nil t))
                    (user-error "This model declares no reasoning/output controls")))
          (key (if (eq family 'reasoning) :reasoning-controls :output-controls))
          (values (benedict-model-compat-get model key)))
     (list family (intern (completing-read "Value: " values nil t)))))
  (let ((session (benedict-chat--session-or-error)))
    (benedict-models-set-control session family value)
    (benedict-chat--refresh-header session))
  (message "Benedict %s control set to %s" family value))

(defun benedict-chat-set-reasoning-effort (level)
  "Set this chat session's reasoning effort to LEVEL and redraw the header.
Interactively, offer the levels the current model declares.  Signal
`user-error' interactively when it declares none, `benedict-session-error'
outside a chat buffer, and `benedict-models-control-unsupported' for an
unsupported LEVEL."
  (interactive
   (let* ((session (benedict-chat--session-or-error))
          (model (benedict-session-model session))
          (levels (and model (benedict-model-compat-get model :reasoning-controls)))
          (current (plist-get (benedict-models-controls session) :reasoning)))
     (unless levels (user-error "This model declares no reasoning controls"))
     (list (intern (completing-read "Reasoning effort: "
                                    (mapcar #'symbol-name levels) nil t nil nil
                                    (and current (symbol-name current)))))))
  (benedict-chat-set-model-control 'reasoning level))

(defun benedict-chat-open-project ()
  "Visit this chat session's project root in Dired.
Signal `user-error' when the session has no root or the directory is missing,
and `benedict-session-error' outside a chat buffer."
  (interactive)
  (let ((root (benedict-session-get (benedict-chat--session-or-error)
                                    :benedict-project-root)))
    (unless (and (stringp root) (file-directory-p root))
      (user-error "Project directory is unavailable"))
    (dired root)))

(defun benedict-chat-goto-approval ()
  "Move point to the first pending approval prompt in this chat buffer.
Signal `user-error' when none is pending and `benedict-session-error' outside
a chat buffer."
  (interactive)
  (benedict-chat--session-or-error)
  (goto-char (or (car (benedict-chat--pending-approvals))
                 (user-error "No approval is pending"))))

(defun benedict-chat-show-queue ()
  "Echo how many steer and follow-up messages this chat session has queued.
Signal `benedict-session-error' outside a chat buffer."
  (interactive)
  (message "%s" (or (benedict-chat--queue-summary (benedict-chat--session-or-error))
                    "No queued messages")))

(defun benedict-chat--cycle-sibling (step)
  "Move head to the sibling STEP positions from the entry at head.
STEP is 1 for the next sibling and -1 for the previous.  Wraps."
  (let* ((session (benedict-chat--session-or-error))
         (head (benedict-session-head session))
         (siblings (and head (benedict-session-siblings session head)))
         (ids (mapcar #'benedict-entry-id siblings)))
    (if (or (null ids) (< (length ids) 2))
        (message "No sibling branches here")
      (let* ((position (or (seq-position ids head) 0))
             (next (nth (mod (+ position step) (length ids)) ids)))
        (benedict-session-fork session next)
        (message "Branch %d/%d"
                 (1+ (mod (+ position step) (length ids)))
                 (length ids))))))

;;;###autoload
(defun benedict-chat-list-skills ()
  "Refresh and display skills available to the attached session."
  (interactive)
  (let* ((session (benedict-chat--session-or-error))
         (skills (benedict-skills-list session)))
    (if skills
        (message "%s"
                 (mapconcat
                  (lambda (skill)
                    (format "%s [%s] — %s"
                            (plist-get skill :name) (plist-get skill :source)
                            (plist-get skill :description)))
                  skills "\n"))
      (message "No Agent Skills found"))
    skills))

;;;###autoload
(defun benedict-chat-load-skill (name &optional source)
  "Explicitly load skill NAME from optional SOURCE into the attached session."
  (interactive
   (let* ((session (benedict-chat--session-or-error))
          (skills (benedict-skills-list session))
          (name (completing-read "Skill: "
                                 (mapcar (lambda (item) (plist-get item :name)) skills)
                                 nil t)))
     (list name nil)))
  (let ((skill (benedict-skills-load (benedict-chat--session-or-error) name source)))
    (message "Loaded skill %s from %s"
             (benedict-skill-name skill) (benedict-skill-source skill))
    skill))

;;;###autoload
(defun benedict-chat-next-sibling ()
  "Move the session head to the next sibling branch.

Mutates the attached session's transcript head and signals
`benedict-session-error' when called outside a Benedict chat buffer."
  (interactive)
  (benedict-chat--cycle-sibling 1))

;;;###autoload
(defun benedict-chat-previous-sibling ()
  "Move the session head to the previous sibling branch.

Mutates the attached session's transcript head and signals
`benedict-session-error' when called outside a Benedict chat buffer."
  (interactive)
  (benedict-chat--cycle-sibling -1))

(provide 'benedict-chat)
;;; benedict-chat.el ends here
