;;; benedict-chat-blocks.el --- Content block renderers for the chat UI  -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Scott Trinh

;;; Commentary:

;; One renderer per content block type of SPEC-001 4.5: `text', `thinking',
;; `image', `tool-call', and `tool-result'.  Blocks arrive as typed plists, so
;; there is no normalization layer here and there must not be one -- the
;; pre-reset frontend spent roughly a hundred and eighty lines tolerating alists,
;; vectors, bare strings, and three different spellings of the type key, all of
;; which SPEC-001's data model exists to make unnecessary.
;;
;; TWO SHAPES OF RENDERER, and which one a block gets is a performance decision,
;; not a stylistic one:
;;
;; - A block whose text GROWS token by token renders as a plain CONTENT vnode.
;;   Its stream node then takes `vui-stream-append-to', which inserts only the
;;   new characters and marks only those dirty, so a delta costs O(delta) no
;;   matter how long the message or the transcript has become.  `text' is the
;;   case that matters, and it has TWO vnodes for that reason: deltas arrive
;;   through `benedict-chat-streaming-text-vnode', which is plain text and so
;;   invisible to Markdown fontification, and the block is re-rendered once
;;   through `benedict-chat-text-vnode' when it closes.
;;
;; - A block that is INTERACTIVE or changes wholesale renders as a COMPONENT,
;;   which becomes a stream row owning its own region and its own state.  Its
;;   updates cost O(that block) and leave everything around it untouched.
;;   `thinking' and the two tool blocks are these.
;;
;; Collapse state lives in the component, once.  Three pre-reset components took
;; a `collapsed' prop AND declared a `collapsed' state slot with the same
;; meaning, which is precisely why collapse state and the root's idea of it could
;; disagree after a re-render.  Here `vui-collapsible' owns it in uncontrolled
;; mode and nothing above reads it back.

;;; Code:

(require 'ansi-color)
(require 'benedict)
(require 'benedict-message)
(require 'vui)
(require 'vui-components)
(require 'benedict-chat-widgets)

(defcustom benedict-chat-thinking-summary-width 60
  "Characters of reasoning shown on a collapsed thinking block's header."
  :type 'integer
  :group 'benedict-chat)

(defcustom benedict-chat-tool-result-summary-width 60
  "Characters of output shown on a collapsed tool result's header."
  :type 'integer
  :group 'benedict-chat)

(defcustom benedict-chat-max-block-length 20000
  "Characters rendered before elision, except for expandable tool results."
  :type 'integer
  :group 'benedict-chat)

;;;; Text

(defun benedict-chat-text-vnode (block &optional assistant)
  "Return a content vnode for a finished `text' BLOCK.
Mark ASSISTANT text as eligible for project-reference navigation.

Plain content rather than a component, deliberately: this is the block
that streams, and only a content node gets `vui-stream-append-to''s
O(delta) append.

Fontified as Markdown, so it is for a block that never streamed or has
finished streaming.  While it is still arriving,
`benedict-chat-streaming-text-vnode' is the one to use."
  (let ((text (substring-no-properties
               (benedict-chat-truncate (or (benedict-block-get block :text) "")
                                       benedict-chat-max-block-length))))
    (benedict-chat-body-text
     (if assistant (propertize text 'benedict-chat-assistant-text t) text))))

(defun benedict-chat-streaming-text-vnode (block)
  "Return a content vnode for a `text' BLOCK that has not closed yet.

Plain text, unlike `benedict-chat-text-vnode': fontifying after each
delta would repeatedly parse the entire block, including unfinished
constructs."
  (vui-text (benedict-chat-truncate (or (benedict-block-get block :text) "")
                                    benedict-chat-max-block-length)))

(defun benedict-chat-streaming-delta-vnode (delta)
  "Return a plain text vnode carrying DELTA, freshly arrived text.
The append-shaped counterpart of `benedict-chat-streaming-text-vnode'."
  (vui-text delta))

;;;; Image

(defun benedict-chat-image-vnode (block)
  "Return a placeholder vnode for an `image' BLOCK.

Images render as a note of their type and size rather than inline.  A
real image needs a display property whose height the stream's region
arithmetic would have to account for, which is a larger change than this
phase is scoped for."
  (vui-text (format "[image: %s, %d bytes]"
                    (or (benedict-block-get block :mime-type) "unknown")
                    (length (or (benedict-block-get block :data) "")))
            :face 'benedict-chat-badge))

;;;; Thinking

(vui-defcomponent benedict-chat-thinking-block (text redacted)
  "Render reasoning content, collapsed by default.

TEXT is the reasoning so far and REDACTED is non-nil for provider-opaque
ciphertext.  Collapsed is the right default because reasoning is usually
long, usually skimmed, and never the answer; the header carries enough of
it to decide whether to open."
  :render
  (if redacted
      ;; Redacted thinking has no text to show -- it is ciphertext only its
      ;; issuer can read.  Saying so beats an empty section.
      (vui-text "▶ Reasoning (redacted by the provider)"
                :face 'benedict-chat-thinking)
    (let ((text (or text "")))
      (vui-collapsible
       :title (format "Reasoning — %s"
                      (benedict-chat-one-line
                       text benedict-chat-thinking-summary-width))
       :title-face 'benedict-chat-thinking
       :initially-expanded nil
       (vui-text (benedict-chat-truncate text benedict-chat-max-block-length)
                 :face 'benedict-chat-thinking)))))

;;;; Tool call

(defun benedict-chat--format-arguments (arguments)
  "Return ARGUMENTS, a decoded plist, as a readable one-per-line string."
  (if (null arguments)
      ""
    (let ((lines nil)
          (rest arguments))
      (while rest
        (let ((key (pop rest))
              (value (pop rest)))
          (push (format "%s: %s"
                        (substring (symbol-name key) 1)
                        (if (stringp value) value (prin1-to-string value)))
                lines)))
      (string-join (nreverse lines) "\n"))))

(vui-defcomponent benedict-chat-tool-call-block (name arguments arguments-json status)
  "Render a tool invocation.

NAME is the tool symbol, ARGUMENTS the decoded plist, and ARGUMENTS-JSON
the raw partial JSON the kernel keeps on the block while it streams.
STATUS is `running', `done', `error', or nil.

ARGUMENTS-JSON is display state and is rendered verbatim, never parsed:
mid-stream it is by definition incomplete, and the adapter is what
guarantees the kernel only ever sees valid JSON once the block closes."
  :render
  (let ((body (if arguments
                  (benedict-chat--format-arguments arguments)
                (or arguments-json ""))))
    (vui-collapsible
     :title (format "%s %s"
                    (pcase status
                      ('running "⋯")
                      ('error "✗")
                      ('done "✓")
                      (_ "•"))
                    name)
     :title-face (if (eq status 'error) 'benedict-chat-error 'benedict-chat-tool)
     :initially-expanded nil
     (vui-text (benedict-chat-truncate body benedict-chat-max-block-length)))))

;;;; Tool result

(defun benedict-chat--result-text (content)
  "Return CONTENT, a tool result's payload, as a string.
CONTENT is a string, or a list of content blocks when the result carries
structure; anything else is printed rather than dropped."
  (cond
   ((stringp content) content)
   ((null content) "")
   ((listp content)
    (string-join
     (mapcar (lambda (block)
               (if (and (listp block) (benedict-block-text-p block))
                   (or (benedict-block-get block :text) "")
                 (prin1-to-string block)))
             content)
     "\n"))
   (t (prin1-to-string content))))

(defun benedict-chat--result-plist (text)
  "Read a single serialized keyword plist from TEXT, or return nil."
  (condition-case nil
      (let* ((read-eval nil)
             (read-circle nil)
             (parsed (read-from-string text))
             (value (car parsed)))
        (when (and (string-match-p "\\`[[:space:]]*\\'" (substring text (cdr parsed)))
                   (proper-list-p value) (cl-evenp (length value))
                   (cl-loop for (key _value) on value by #'cddr
                            always (keywordp key)))
          value))
    (error nil)))

(defun benedict-chat--instruction-change-result (name text)
  "Return NAME's structured instruction-change refusal from TEXT, or nil."
  (when (memq name '(edit-file write-file))
    (let ((data (benedict-chat--result-plist text)))
      (when (and (eq (plist-get data :status) 'instructions-changed)
                 (stringp (plist-get data :path))
                 (stringp (plist-get data :action))
                 (proper-list-p (plist-get data :instruction-paths))
                 (cl-every #'stringp (plist-get data :instruction-paths)))
        data))))

(defun benedict-chat--search-result-p (data)
  "Return non-nil when DATA is a valid compact or legacy search result plist."
  (and (stringp (plist-get data :pattern))
       (integerp (plist-get data :count))
       (cond
        ((plist-member data :files)
         (let ((files (plist-get data :files)))
           (and (proper-list-p files)
                (cl-every (lambda (entry)
                            (and (proper-list-p entry)
                                 (stringp (plist-get entry :path))
                                 (proper-list-p (plist-get entry :matches))
                                 (cl-every (lambda (match)
                                             (and (proper-list-p match)
                                                  (integerp (plist-get match :line))
                                                  (stringp (plist-get match :text))))
                                           (plist-get entry :matches))))
                          files))))
        ((plist-member data :matches)
         (let ((matches (plist-get data :matches)))
           (and (proper-list-p matches)
                (cl-every (lambda (match)
                            (and (proper-list-p match)
                                 (stringp (plist-get match :path))
                                 (stringp (plist-get match :text))))
                          matches)))))))

(defun benedict-chat--parse-read-result (text)
  "Parse a header+verbatim `read-file' result from TEXT, or return nil.
The format is a single-line keyword plist header without `:content', followed
by \"\\n---\\n\" and the raw file content verbatim."
  (when-let* ((nl (string-search "\n" text))
              ((<= (+ nl 5) (length text)))
              ((equal (substring text nl (+ nl 5)) "\n---\n"))
              (header (benedict-chat--result-plist (substring text 0 nl)))
              ((not (plist-member header :content))))
    (append header (list :content (substring text (+ nl 5))))))

(defun benedict-chat--file-result (name text)
  "Return NAME's validated serialized file result from TEXT, or nil.
For `read-file', accepts both the header+verbatim format and legacy
single-plist results from saved sessions."
  (let ((data (if (eq name 'read-file)
                  (or (benedict-chat--parse-read-result text)
                      (benedict-chat--result-plist text))
                (benedict-chat--result-plist text))))
    (when (and data (stringp (plist-get data :path))
               (pcase name
                 ('read-file (and (stringp (plist-get data :content))
                                  (integerp (plist-get data :start-line))
                                  (integerp (plist-get data :end-line))))
                 ((or 'edit-file 'write-file) (stringp (plist-get data :diff)))
                 ('search (benedict-chat--search-result-p data))))
      data)))

(defun benedict-chat--process-result (name text)
  "Return structured process inspection from NAME and TEXT, or nil."
  (when (memq name '(process-start process-wait process-inspect process-cancel))
    (let ((value (benedict-chat--result-plist text)))
      (when (and (stringp (plist-get value :job-id))
                 (cl-every (lambda (key)
                             (let ((field (plist-get value key)))
                               (or (null field) (stringp field))))
                           '(:stdout :stderr)))
        value))))

(defun benedict-chat--snapshot (title text mode)
  "Display frozen TEXT in a new read-only buffer titled TITLE using MODE."
  (let ((buffer (generate-new-buffer (format "*Benedict %s*" title))))
    (with-current-buffer buffer
      (insert text)
      (funcall mode)
      (goto-char (point-min))
      (setq buffer-read-only t)
      (set-buffer-modified-p nil))
    (pop-to-buffer buffer)))

(defun benedict-chat--open-result-file (path line)
  "Visit the local result PATH and its positive LINE, when available."
  (unless (and (stringp path) (file-name-absolute-p path)
               (not (file-remote-p path))
               (not (find-file-name-handler path 'insert-file-contents))
               (file-regular-p path))
    (user-error "Result file is unavailable or not local"))
  (find-file path)
  (when (and (fixnump line) (> line 0))
    (widen)
    (goto-char (point-min))
    (forward-line (1- line))))

(defun benedict-chat--result-display-path (path root)
  "Return PATH relative to ROOT when both resolve inside the local project."
  (if (and (stringp path) (stringp root)
           (file-name-absolute-p path) (file-name-absolute-p root)
           (not (file-remote-p path)) (not (file-remote-p root))
           (not (find-file-name-handler path 'file-truename))
           (not (find-file-name-handler root 'file-truename)))
      (condition-case nil
          (let* ((file-name-handler-alist nil)
                 (base (file-name-as-directory (file-truename root)))
                 (file (file-truename path)))
            (if (string-prefix-p base file) (file-relative-name file base) path))
        (file-error path))
    path))

(defun benedict-chat--search-snapshot (result)
  "Format the captured matches and truncation information in RESULT.
Supports both the compact grouped `:files' format and the legacy flat
`:matches' format."
  (let ((lines
         (if (plist-member result :files)
             (cl-loop for entry in (plist-get result :files)
                      for path = (plist-get entry :path)
                      nconc (mapcar (lambda (match)
                                      (format "%s:%s:%s: %s%s"
                                              path
                                              (plist-get match :line)
                                              (or (plist-get match :column) 0)
                                              (or (plist-get match :text) "")
                                              (if (plist-get match :text-truncated) " [truncated]" "")))
                                    (plist-get entry :matches)))
           (mapcar (lambda (match)
                     (format "%s:%s:%s: %s%s"
                             (plist-get match :path)
                             (plist-get match :line)
                             (or (plist-get match :column) 0)
                             (or (plist-get match :text) "")
                             (if (plist-get match :text-truncated) " [truncated]" "")))
                   (plist-get result :matches)))))
    (concat
     (string-join lines "\n")
     (if (plist-get result :truncated)
         (format "\n[Search truncated: %s]" (plist-get result :truncation-reasons)) ""))))

(defvar benedict-chat--live-output-buffer nil
  "The single buffer owned by the process output viewer.")
(defvar-local benedict-chat--live-output-timer nil)
(defvar-local benedict-chat--live-output-session nil)
(defvar-local benedict-chat--live-output-job nil)
(defvar-local benedict-chat--live-output-snapshot nil)

(defun benedict-chat--live-output-stop ()
  "Cancel the current live output buffer's refresh timer."
  (when (timerp benedict-chat--live-output-timer)
    (cancel-timer benedict-chat--live-output-timer))
  (setq benedict-chat--live-output-timer nil))

(defun benedict-chat--output-buffer ()
  "Return the owned output viewer, creating it without clobbering other buffers."
  (unless (buffer-live-p benedict-chat--live-output-buffer)
    (when (get-buffer "*benedict-output*")
      (user-error "Buffer *benedict-output* is already in use"))
    (setq benedict-chat--live-output-buffer (generate-new-buffer "*benedict-output*"))
    (with-current-buffer benedict-chat--live-output-buffer
      (special-mode)
      (add-hook 'kill-buffer-hook #'benedict-chat--live-output-stop nil t)))
  benedict-chat--live-output-buffer)

(defun benedict-chat--show-artifact-output (text)
  "Display retained output TEXT in the shared viewer, stopping any live tail."
  (let ((buffer (benedict-chat--output-buffer)))
    (with-current-buffer buffer
      (benedict-chat--live-output-stop)
      (setq benedict-chat--live-output-session nil
            benedict-chat--live-output-job nil
            benedict-chat--live-output-snapshot nil)
      (let ((inhibit-read-only t) (ansi-color-context-region nil))
        (erase-buffer)
        (insert text)
        (ansi-color-apply-on-region (point-min) (point-max))
        (goto-char (point-min))
        (set-buffer-modified-p nil)))
    (pop-to-buffer buffer)))

(defun benedict-chat--live-output-refresh (buffer)
  "Refresh BUFFER from its session's current process inspection."
  (when (buffer-live-p buffer)
    (with-current-buffer buffer
      (let ((inhibit-read-only t)
            (at-end (= (point) (point-max)))
            (position (point)))
        (let* ((inspection (condition-case err
                               (cons (benedict-process-inspect benedict-chat--live-output-session
                                                               benedict-chat--live-output-job) nil)
                             (error (cons nil (error-message-string err)))))
               (result (or (car inspection) benedict-chat--live-output-snapshot))
               (status (plist-get result :status)))
          (erase-buffer)
          (when (cdr inspection)
            (insert (format "Live output unavailable: %s\nShowing saved snapshot.\n\n"
                            (cdr inspection))))
          (insert (format "Job %s: %s%s\n\n" benedict-chat--live-output-job status
                          (if (integerp (plist-get result :exit-status))
                              (format " (exit %d)" (plist-get result :exit-status)) "")))
          (dolist (stream '(("stdout" :stdout :stdout-truncated)
                            ("stderr" :stderr :stderr-truncated)))
            (insert (format "%s%s:\n" (car stream)
                            (if (plist-get result (nth 2 stream)) " (tail truncated)" "")))
            (let ((start (point)) (ansi-color-context-region nil))
              (insert (or (plist-get result (nth 1 stream)) ""))
              (ansi-color-apply-on-region start (point)))
            (insert "\n"))
          (unless (and (car inspection) (eq status 'running))
            (benedict-chat--live-output-stop)))
        (goto-char (if at-end (point-max) (min position (point-max))))
        (set-buffer-modified-p nil)))))

(defun benedict-chat--show-live-output (session job-id snapshot)
  "Display SESSION's JOB-ID in one viewer, falling back to SNAPSHOT."
  (require 'benedict-process)
  (let ((buffer (benedict-chat--output-buffer)))
    (with-current-buffer buffer
      (benedict-chat--live-output-stop)
      (setq benedict-chat--live-output-session session
            benedict-chat--live-output-job job-id
            benedict-chat--live-output-snapshot snapshot)
      (setq benedict-chat--live-output-timer
            (run-at-time 0.5 0.5 #'benedict-chat--live-output-refresh (current-buffer)))
      (benedict-chat--live-output-refresh (current-buffer)))
    (pop-to-buffer buffer)))

(vui-defcomponent benedict-chat-tool-result-block (name content error-p inspect-artifact session)
  "Render a tool result for NAME, collapsed by default.

CONTENT is the payload and ERROR-P marks a failed tool invocation.
A process result can also report a nonzero job exit despite a successful tool
invocation.  INSPECT-ARTIFACT displays an owned retained output by id."
  :render
  (let* ((text (benedict-chat--result-text content))
         (process-tool (memq name '(process-start process-wait process-inspect process-cancel)))
         (process (and (not error-p) (benedict-chat--process-result name text)))
         (file-tool (memq name '(read-file edit-file write-file search)))
         (data (and (not error-p) file-tool (benedict-chat--file-result name text)))
         (instruction-change (and error-p (benedict-chat--instruction-change-result name text)))
         (path (plist-get (or data instruction-change) :path))
         (root (and session (benedict-session-get session :benedict-project-root)))
         (display-path (benedict-chat--result-display-path path root))
         (instruction-summary
          (when instruction-change
            (format "Instructions changed; file not modified — %s — %s"
                    (benedict-chat-one-line display-path 500)
                    (benedict-chat-one-line (plist-get instruction-change :action) 500))))
         (exit-status (plist-get process :exit-status))
         (job-id (plist-get process :job-id))
         (status (plist-get process :status))
         (failed (or error-p (and (integerp exit-status) (not (zerop exit-status)))))
         (summary
          (cond
           (instruction-change instruction-summary)
           (error-p (benedict-chat-one-line text benedict-chat-tool-result-summary-width))
           (process-tool
            (if process
                (format "%s %s%s"
                        (if (string-match-p "\\`job-[[:alnum:]-]+\\'" job-id)
                            (benedict-chat-one-line job-id 80) "job")
                        (if (memq status '(running exited signaled cancelled)) status 'unknown)
                        (concat (if (integerp exit-status) (format " exit %d" exit-status) "")
                                (if (or (plist-get process :stdout-truncated)
                                        (plist-get process :stderr-truncated))
                                    " (tail truncated)" "")))
              "result"))
           ((and data (eq name 'read-file) (stringp path))
            (format "%s lines %s–%s%s" display-path (plist-get data :start-line)
                    (plist-get data :end-line) (if (plist-get data :truncated) " (truncated)" "")))
           ((and data (memq name '(write-file edit-file)) (stringp path))
            (format "%s — %s" display-path (if (plist-get data :changed) "changed" "unchanged")))
           ((and data (eq name 'search))
            (format "%s matches%s — %s in %s" (or (plist-get data :count) 0)
                    (if (plist-get data :truncated) " (truncated)" "")
                    (benedict-chat-one-line (or (plist-get data :pattern) "") 60)
                    (or display-path "")))
           ((and file-tool (string-prefix-p "(:" text)) "unrecognized result")
           (t (benedict-chat-one-line text benedict-chat-tool-result-summary-width))))
         (body
          (cond
           (instruction-change
            (format "Instructions changed; file not modified — %s\n%s"
                    display-path (plist-get instruction-change :action)))
           (process (format "Status: %s%s\nstdout%s:\n%s\nstderr%s:\n%s"
                            status (if (integerp exit-status) (format " (exit %d)" exit-status) "")
                            (if (plist-get process :stdout-truncated) " (tail truncated)" "")
                            (ansi-color-filter-apply (or (plist-get process :stdout) ""))
                            (if (plist-get process :stderr-truncated) " (tail truncated)" "")
                            (ansi-color-filter-apply (or (plist-get process :stderr) ""))))
           ((and data (eq name 'read-file) (stringp (plist-get data :content)))
            (plist-get data :content))
           ((and data (memq name '(write-file edit-file)) (stringp (plist-get data :diff)))
            (plist-get data :diff))
           ((and data (eq name 'search))
            (benedict-chat--search-snapshot data))
           ((and (or file-tool process-tool) (not error-p) (string-prefix-p "(:" text))
            "Unrecognized structured result.")
           (t text))))
    (vui-collapsible
     :title (format "%s %s — %s" (if failed "✗" "→") name summary)
     :title-face (if failed 'benedict-chat-error 'benedict-chat-tool)
     :initially-expanded nil
     (vui-text body :face (and failed 'benedict-chat-error))
     (when (and (or data instruction-change)
                (memq name '(read-file write-file edit-file)) (stringp path))
       (vui-fragment (vui-newline)
                     (vui-button "Open file"
                       :on-click (lambda () (benedict-chat--open-result-file
                                             path (plist-get data :start-line))))))
     (when instruction-change
       (apply #'vui-fragment
              (mapcar
               (lambda (instruction-path)
                 (vui-fragment
                  (vui-newline)
                  (vui-button (format "Open instructions: %s"
                                      (benedict-chat--result-display-path instruction-path root))
                    :on-click (lambda () (benedict-chat--open-result-file instruction-path nil)))))
               (plist-get instruction-change :instruction-paths))))
     (when (and data (memq name '(write-file edit-file)) (stringp (plist-get data :diff)))
       (vui-fragment (vui-newline)
                     (vui-button "View diff"
                       :on-click (lambda () (benedict-chat--snapshot
                                             "diff" (plist-get data :diff) #'diff-mode)))))
     (when (and data (eq name 'search))
       (vui-fragment (vui-newline)
                     (vui-button "View search results"
                       :on-click (lambda () (require 'grep)
                                   (benedict-chat--snapshot
                                    "search" (benedict-chat--search-snapshot data) #'grep-mode)))))
     (when (and session process)
       (vui-fragment (vui-newline)
                     (vui-button "View live output"
                       :on-click (lambda () (benedict-chat--show-live-output session job-id process)))))
     (when (and inspect-artifact process)
       (apply #'vui-fragment
              (delq nil
                    (mapcar
                     (lambda (stream)
                       (let ((id (plist-get process (cdr stream))))
                         (when (and (stringp id)
                                    (string-match-p "\\`[A-Za-z0-9][A-Za-z0-9._-]*\\'" id))
                           (vui-fragment
                            (vui-newline)
                            (vui-button (format "View full %s" (car stream))
                              :on-click (lambda () (funcall inspect-artifact id)))))))
                     '(("stdout" . :stdout-artifact) ("stderr" . :stderr-artifact)))))))))

;;;; Dispatch

(defun benedict-chat-block-vnode (block &optional status inspect-artifact assistant session)
  "Return the vnode rendering BLOCK, with STATUS for a `tool-call'.
INSPECT-ARTIFACT, when non-nil, displays a retained artifact by id.
ASSISTANT marks completed assistant text for project-reference navigation.
SESSION supplies context for process and file result viewers.

The result is a CONTENT vnode for a `text' block and a COMPONENT vnode
for the rest; `benedict-chat-block-streams-p' is the predicate that tells
callers which they are holding without re-dispatching on the type."
  (pcase (benedict-block-type block)
    ('text (benedict-chat-text-vnode block assistant))
    ('image (benedict-chat-image-vnode block))
    ('thinking
     (vui-component 'benedict-chat-thinking-block
       :text (benedict-block-get block :thinking)
       :redacted (benedict-block-get block :redacted)))
    ('tool-call
     (vui-component 'benedict-chat-tool-call-block
       :name (benedict-block-get block :name)
       :arguments (benedict-block-get block :arguments)
       :arguments-json (benedict-block-get block :arguments-json)
       :status status))
    ('tool-result
     (vui-component 'benedict-chat-tool-result-block
       :name (benedict-block-get block :name)
       :content (benedict-block-get block :content)
       :error-p (benedict-block-get block :error-p)
       :inspect-artifact inspect-artifact
       :session session))
    (_ (vui-text (format "[unrenderable block: %s]"
                         (benedict-block-type block))
                 :face 'benedict-chat-badge))))

(defun benedict-chat-block-streams-p (block)
  "Return non-nil when BLOCK renders as a content vnode that can grow.

Such a block's stream node takes `vui-stream-append-to' and costs
O(delta) per token; every other block is a component row and is refreshed
with `vui-stream-update' instead."
  (eq (benedict-block-type block) 'text))

(provide 'benedict-chat-blocks)
;;; benedict-chat-blocks.el ends here
