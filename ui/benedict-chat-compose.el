;;; benedict-chat-compose.el --- Compose and queue editor buffers  -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Scott Trinh

;;; Commentary:

;; Two editable side buffers of a chat, both committed with C-c C-c and
;; abandoned with C-c C-k: one for writing a message, one for editing the
;; messages queued during a run.
;;
;; The queue editor works on a snapshot.  Each item's identity lives in text
;; properties on its read-only delimiter, never in the text itself, so editing
;; a body cannot confuse which item it belongs to.  Committing hands every edit
;; to `benedict-session-queue-apply' at once, which skips items the reducer
;; drained in the meantime.
;;
;; `benedict-chat' requires this file, so its functions are only declared here.

;;; Code:

(require 'cl-lib)
(require 'seq)
(require 'benedict-message)
(require 'benedict-session)
(require 'benedict-core)
(require 'benedict-store)
(require 'benedict-chat-widgets)

(declare-function benedict-chat--session-or-error "benedict-chat" ())
(declare-function benedict-chat--refresh-header "benedict-chat" (session))
(declare-function benedict-chat-buffer-for-session "benedict-chat" (session))

;;;; Shared buffer handling

(defvar-local benedict-chat-compose--session nil
  "The session this compose or queue buffer edits for.")

(defvar-local benedict-chat-compose--chat nil
  "The chat buffer this compose or queue buffer was opened from.")

(defun benedict-chat-compose--chat-session ()
  "Return the current chat buffer's session."
  ;; An autoloaded call arrives before `benedict-chat' is loaded.
  (require 'benedict-chat)
  (benedict-chat--session-or-error))

(defun benedict-chat-compose--check-open (session)
  "Return SESSION, or signal `user-error' when it is closed."
  (when (benedict-store-session-closed-p session)
    (user-error "Session is closed"))
  session)

(defun benedict-chat-compose--session-here ()
  "Return this side buffer's session, or signal `user-error'."
  (or benedict-chat-compose--session
      (user-error "This buffer belongs to no Benedict session")))

(defun benedict-chat-compose--other-kind (kind)
  "Return the queue kind opposite KIND."
  (if (eq kind 'steer) 'follow-up 'steer))

(defun benedict-chat-compose--open (name mode session setup &optional stale-p)
  "Show the buffer NAME in MODE for SESSION and return it.
SETUP, called in the buffer, fills it when it is new, belonged to another
session, or STALE-P returns non-nil there.  Otherwise its contents are kept."
  (let ((buffer (get-buffer-create name))
        (chat (current-buffer))
        (directory default-directory))
    (with-current-buffer buffer
      (unless (and (eq major-mode mode) (eq benedict-chat-compose--session session)
                   (not (and stale-p (funcall stale-p))))
        (funcall mode)
        (setq benedict-chat-compose--session session)
        (setq default-directory directory)
        (let ((inhibit-read-only t)) (erase-buffer))
        (funcall setup)
        (setq buffer-undo-list nil)
        (set-buffer-modified-p nil))
      (setq benedict-chat-compose--chat chat))
    (pop-to-buffer buffer)
    buffer))

(defun benedict-chat-compose--close (&optional refresh)
  "Kill this side buffer and return to its chat buffer, if that lives.
REFRESH non-nil also redraws the chat's header line."
  (let ((buffer (current-buffer))
        (chat benedict-chat-compose--chat)
        (session benedict-chat-compose--session))
    (if (eq buffer (window-buffer (selected-window)))
        (quit-window t)
      (kill-buffer buffer))
    (when (buffer-live-p chat)
      (when (and refresh (eq chat (benedict-chat-buffer-for-session session)))
        (with-current-buffer chat (benedict-chat--refresh-header session)))
      (if-let* ((window (get-buffer-window chat)))
          (select-window window)
        (switch-to-buffer chat)))))

;;;; Compose

(defvar-local benedict-chat-compose--kind 'steer
  "How this draft is queued during a run: `steer' or `follow-up'.")

(defvar benedict-chat-compose-mode-map
  (let ((map (make-sparse-keymap)))
    (define-key map (kbd "C-c C-c") #'benedict-chat-compose-commit)
    (define-key map (kbd "C-c C-k") #'benedict-chat-compose-cancel)
    (define-key map (kbd "C-c C-t") #'benedict-chat-compose-toggle-kind)
    map)
  "Keymap for `benedict-chat-compose-mode'.")

(defun benedict-chat-compose--draw-header ()
  "Show this draft's kind and the key hints in the header line."
  (setq header-line-format
        (list " " (propertize (format "[%s]" benedict-chat-compose--kind)
                              'face 'benedict-chat-badge-queue)
              "  C-c C-c send · C-c C-k cancel · C-c C-t toggle steer/follow-up"))
  (force-mode-line-update))

(define-derived-mode benedict-chat-compose-mode text-mode "Benedict-Compose"
  "Major mode for writing a message to a Benedict session.
\\[benedict-chat-compose-commit] sends the message,
\\[benedict-chat-compose-cancel] discards it, and
\\[benedict-chat-compose-toggle-kind] chooses whether a message sent during a
run steers the agent or follows up afterwards."
  (setq-local word-wrap t)
  (benedict-chat-compose--draw-header))

;;;###autoload
(defun benedict-chat-compose (&optional quick)
  "Open a buffer for writing a message to this chat's session.
Return that buffer.  A draft already open for the session is reused.
With a prefix argument QUICK, read the message in the minibuffer through
`benedict-chat-send' instead.  Signal `user-error' for a closed stored
session and `benedict-session-error' outside a chat buffer."
  (interactive "P")
  (let ((session (benedict-chat-compose--chat-session)))
    (if quick
        (call-interactively 'benedict-chat-send)
      (benedict-chat-compose--check-open session)
      (benedict-chat-compose--open
       (format "*benedict-compose: %s*" (benedict-session-id session))
       #'benedict-chat-compose-mode session #'ignore))))

(defun benedict-chat-compose-commit ()
  "Send this draft to its session and return to the chat buffer.
Surrounding whitespace is trimmed.  An idle session starts a run.  A running
session queues the message as steering, or as a follow-up when
`benedict-chat-compose-toggle-kind' chose that.  Signal `user-error', keeping
the draft, when it is blank or the session is closed.  Propagate
`benedict-session-error' from `benedict-session-submit'."
  (interactive)
  (let ((session (benedict-chat-compose--session-here))
        (text (string-trim (save-restriction
                             (widen)
                             (buffer-substring-no-properties (point-min) (point-max))))))
    (when (string-empty-p text) (user-error "Message is empty"))
    (benedict-chat-compose--check-open session)
    (if (and (eq benedict-chat-compose--kind 'follow-up)
             ;; The same test `benedict-session-submit' uses to queue.
             (or (not (eq (benedict-session-state session) 'idle))
                 (benedict-session-run session)))
        (benedict-session-follow-up session text)
      (benedict-session-submit session text))
    (benedict-chat-compose--close t)))

(defun benedict-chat-compose-cancel ()
  "Discard this draft and return to the chat buffer."
  (interactive)
  (benedict-chat-compose--close))

(defun benedict-chat-compose-toggle-kind ()
  "Switch this draft between steering and follow-up.  Return the new kind.
The choice matters only when the session is running at commit time."
  (interactive)
  (setq benedict-chat-compose--kind
        (benedict-chat-compose--other-kind benedict-chat-compose--kind))
  (benedict-chat-compose--draw-header)
  benedict-chat-compose--kind)

;;;; Queue editor

(defvar-local benedict-chat-queue--dropped nil
  "Ids of the items dropped in this queue buffer, oldest first.")

(defvar benedict-chat-queue-mode-map
  (let ((map (make-sparse-keymap)))
    (define-key map (kbd "C-c C-c") #'benedict-chat-queue-commit)
    (define-key map (kbd "C-c C-k") #'benedict-chat-queue-cancel)
    (define-key map (kbd "C-c C-d") #'benedict-chat-queue-drop)
    (define-key map (kbd "C-c C-j") #'benedict-chat-queue-join-next)
    (define-key map (kbd "C-c C-t") #'benedict-chat-queue-toggle-kind)
    map)
  "Keymap for `benedict-chat-queue-mode'.")

(defconst benedict-chat-queue--properties
  '(read-only front-sticky rear-nonsticky benedict-chat-queue-ids
              benedict-chat-queue-section benedict-chat-queue-preview
              benedict-chat-queue-kind benedict-chat-queue-original
              benedict-chat-queue-locked)
  "Text properties carried by delimiters.")

(define-derived-mode benedict-chat-queue-mode text-mode "Benedict-Queue"
  "Major mode for editing the messages queued on a Benedict session.
Each message sits below a read-only delimiter.  Edit its text in place;
emptying it drops the message.  \\[benedict-chat-queue-drop] drops the message
at point, \\[benedict-chat-queue-join-next] joins it with the next, and
\\[benedict-chat-queue-toggle-kind] switches it between steer and follow-up.
Nothing changes until \\[benedict-chat-queue-commit];
\\[benedict-chat-queue-cancel] abandons the edits."
  (setq-local word-wrap t)
  (setq header-line-format
        (concat " C-c C-c save · C-c C-k cancel · C-c C-d drop"
                " · C-c C-j join next · C-c C-t toggle kind"))
  ;; A copied delimiter must not come back as a second item.
  (setq-local yank-excluded-properties
              (append benedict-chat-queue--properties yank-excluded-properties)))

(defun benedict-chat-queue--text (content)
  "Return the text of queued CONTENT."
  (if (stringp content)
      (substring-no-properties content)
    (mapconcat (lambda (block) (substring-no-properties (or (plist-get block :text) "")))
               (benedict-blocks-of-type (benedict-entry-normalize-content content) 'text)
               "\n\n")))

(defun benedict-chat-queue--locked-p (content)
  "Return non-nil when queued CONTENT holds more than text."
  (and (not (stringp content))
       (not (seq-every-p #'benedict-block-text-p
                         (benedict-entry-normalize-content content)))))

(defun benedict-chat-queue--delimiter (ids kind original locked)
  "Return the read-only delimiter for an item of KIND holding IDS.
ORIGINAL is the content as queued.  LOCKED non-nil appends a read-only
preview of that content, marked apart from the delimiter itself."
  (let* ((label (concat (format "── %s" kind)
                        (when (cdr ids) (format " (%d joined)" (length ids)))
                        (when locked " (not editable)")
                        " ──\n"))
         ;; A fresh token keeps touching delimiters apart.
         (token (list 'section))
         (header (propertize label 'face 'benedict-chat-badge-queue
                             'read-only t 'rear-nonsticky t
                             'benedict-chat-queue-section token
                             'benedict-chat-queue-ids ids
                             'benedict-chat-queue-kind kind
                             'benedict-chat-queue-original original
                             'benedict-chat-queue-locked locked)))
    (if (not locked)
        header
      (concat header
              (propertize
               (concat (mapconcat
                        (lambda (block)
                          (if (benedict-block-text-p block)
                              (substring-no-properties (or (plist-get block :text) ""))
                            (format "[%s]" (benedict-block-type block))))
                        (benedict-entry-normalize-content original) "\n")
                       "\n")
               'face 'shadow 'read-only t 'rear-nonsticky t
               'benedict-chat-queue-preview token)))))

(defun benedict-chat-queue--run-end (pos property)
  "Return where the run of PROPERTY's value at POS ends."
  (next-single-property-change pos property nil (point-max)))

(defun benedict-chat-queue--body-start (pos)
  "Return where the body begins after the delimiter at POS and its preview."
  (let ((end (benedict-chat-queue--run-end pos 'benedict-chat-queue-section)))
    (if (get-text-property end 'benedict-chat-queue-preview)
        (benedict-chat-queue--run-end end 'benedict-chat-queue-preview)
      end)))

(defun benedict-chat-queue--guard-start ()
  "Forbid inserting text above the first delimiter."
  (when (get-text-property (point-min) 'benedict-chat-queue-ids)
    (let ((inhibit-read-only t))
      (put-text-property (point-min) (1+ (point-min)) 'front-sticky t))))

(defun benedict-chat-queue--fill (items)
  "Insert a delimited section for each of ITEMS."
  (dolist (item items)
    (let* ((content (plist-get item :content))
           (locked (benedict-chat-queue--locked-p content)))
      (insert (benedict-chat-queue--delimiter
               (list (plist-get item :id)) (plist-get item :kind) content locked))
      (unless locked (insert (benedict-chat-queue--text content) "\n"))
      (insert "\n")))
  (benedict-chat-queue--guard-start)
  (goto-char (benedict-chat-queue--body-start (point-min))))

(defun benedict-chat-queue--sections ()
  "Return this buffer's sections in order, as plists.
:start begins the delimiter, :body the body after it and any preview, and
:end ends the section at the next delimiter.  A body may be empty."
  (let ((pos (point-min)) sections)
    (while (< pos (point-max))
      (let* ((body (benedict-chat-queue--body-start pos))
             (end (or (text-property-not-all body (point-max)
                                             'benedict-chat-queue-section nil)
                      (point-max))))
        (push (list :start pos :body body :end end
                    :ids (get-text-property pos 'benedict-chat-queue-ids)
                    :kind (get-text-property pos 'benedict-chat-queue-kind)
                    :original (get-text-property pos 'benedict-chat-queue-original)
                    :locked (get-text-property pos 'benedict-chat-queue-locked))
              sections)
        (setq pos end)))
    (nreverse sections)))

(defun benedict-chat-queue--sections-from-point ()
  "Return the section at point and those after it, or signal `user-error'."
  (widen)
  (or (seq-drop-while (lambda (section)
                        (and (>= (point) (plist-get section :end))
                             (< (plist-get section :end) (point-max))))
                      (benedict-chat-queue--sections))
      (user-error "No queued message at point")))

(defun benedict-chat-queue--body (section)
  "Return SECTION's trimmed body."
  (string-trim (buffer-substring-no-properties (plist-get section :body)
                                               (plist-get section :end))))

(defmacro benedict-chat-queue--restructure (&rest body)
  "Run BODY with delimiters writable, then forget the undo history.
Undoing a structural change would disagree with the recorded drops."
  (declare (indent 0) (debug t))
  `(let ((inhibit-read-only t))
     ,@body
     (benedict-chat-queue--guard-start)
     (setq buffer-undo-list nil)
     (set-buffer-modified-p t)))

(defun benedict-chat-queue--redraw (section ids kind)
  "Replace SECTION's delimiter with one for IDS and KIND."
  (let ((start (plist-get section :start))
        (body (plist-get section :body)))
    (save-excursion
      (goto-char body)
      ;; Inserting first keeps point in the body below the new delimiter.
      (insert-before-markers
       (benedict-chat-queue--delimiter
        ids kind (plist-get section :original) (plist-get section :locked))))
    (delete-region start body)))

(defun benedict-chat-queue-drop ()
  "Remove the queued message at point from this buffer.
It leaves the session's queue on `benedict-chat-queue-commit'.  Signal
`user-error' when no message remains."
  (interactive)
  (let ((section (car (benedict-chat-queue--sections-from-point))))
    (setq benedict-chat-queue--dropped
          (append benedict-chat-queue--dropped (plist-get section :ids)))
    (benedict-chat-queue--restructure
      (delete-region (plist-get section :start) (plist-get section :end)))))

(defun benedict-chat-queue-join-next ()
  "Join the queued message at point with the one after it.
Their trimmed texts are separated by a blank line, and the result keeps the
first message's kind.  If any joined message drains before
`benedict-chat-queue-commit', the join is abandoned.  Signal `user-error' when there is no next message or
either one holds more than text."
  (interactive)
  (pcase-let ((`(,section ,next) (benedict-chat-queue--sections-from-point)))
    (unless next (user-error "No queued message after this one"))
    (when (or (plist-get section :locked) (plist-get next :locked))
      (user-error "Cannot join a message that holds more than text"))
    (let ((text (string-join (seq-remove #'string-empty-p
                                         (mapcar #'benedict-chat-queue--body
                                                 (list section next)))
                             "\n\n")))
      (benedict-chat-queue--restructure
        (delete-region (plist-get section :body) (plist-get next :end))
        (goto-char (plist-get section :body))
        (save-excursion (insert text "\n\n"))
        (benedict-chat-queue--redraw
         section (append (plist-get section :ids) (plist-get next :ids))
         (plist-get section :kind))))))

(defun benedict-chat-queue-toggle-kind ()
  "Switch the queued message at point between steer and follow-up.
Return the new kind.  Signal `user-error' when no message remains."
  (interactive)
  (let* ((section (car (benedict-chat-queue--sections-from-point)))
         (kind (benedict-chat-compose--other-kind (plist-get section :kind))))
    (benedict-chat-queue--restructure
      (benedict-chat-queue--redraw section (plist-get section :ids) kind))
    kind))

(defun benedict-chat-queue--drops (ids)
  "Return edits dropping IDS."
  (mapcar (lambda (id) (list :op 'drop :id id)) ids))

(defun benedict-chat-queue--broken-join (section pending)
  "Return the ids of joined SECTION that are missing from PENDING.
PENDING lists the ids still queued.  Return nil when SECTION is not a join
or its body is empty."
  (let ((ids (plist-get section :ids)))
    (when (and (cdr ids) (not (string-empty-p (benedict-chat-queue--body section))))
      (seq-remove (lambda (id) (member id pending)) ids))))

(defun benedict-chat-queue--edits (section)
  "Return the `benedict-session-queue-apply' edits SECTION stands for."
  (let ((ids (plist-get section :ids))
        (kind (plist-get section :kind))
        (original (plist-get section :original))
        (body (benedict-chat-queue--body section)))
    (cond
     ((plist-get section :locked)
      (unless (string-empty-p body)
        (user-error "Remove the text below the message that is not editable"))
      (list (list :op 'update :id (car ids) :content original :kind kind)))
     ((string-empty-p body) (benedict-chat-queue--drops ids))
     ((cdr ids) (list (list :op 'join :ids ids :content body :kind kind)))
     (t (list (list :op 'update :id (car ids)
                    :content (if (equal body (string-trim
                                              (benedict-chat-queue--text original)))
                                 original
                               body)
                    :kind kind))))))

(defun benedict-chat-queue-commit ()
  "Apply this buffer's edits to its session's queue and return to the chat.
Every edit is applied in one call to `benedict-session-queue-apply', whose
result is returned.  Emptied messages are dropped and untouched ones keep
their original content.  Messages drained while editing are skipped, never
queued again, and counted in the echo area.  A join that lost any of its
messages is abandoned whole, leaving its remaining messages as they were
queued, so that delivered text is never sent twice.  Signal `user-error'
when text was added below a message that is not editable."
  (interactive)
  (let* ((session (benedict-chat-compose--session-here))
         (sections (progn (widen) (benedict-chat-queue--sections)))
         (pending (mapcar (lambda (item) (plist-get item :id))
                          (benedict-session-queue-list session)))
         (edits (benedict-chat-queue--drops benedict-chat-queue--dropped))
         (broken 0)
         lost)
    (dolist (section sections)
      ;; The kernel would hand the whole joined text to the survivors.
      (if-let* ((drained (benedict-chat-queue--broken-join section pending)))
          (progn (cl-incf broken) (setq lost (append lost drained)))
        (setq edits (append edits (benedict-chat-queue--edits section)))))
    (let* ((result (benedict-session-queue-apply session edits))
           (drained (append (plist-get result :skipped-drained) lost))
           (skipped (length drained)))
      (setq result (plist-put result :skipped-drained drained))
      (benedict-chat-compose--close t)
      (if (> skipped 0)
          (message "Queue updated; %d %s already drained and skipped%s"
                   skipped (if (= skipped 1) "message was" "messages were")
                   (cond ((zerop broken) "")
                         ((= broken 1) "; 1 join not applied")
                         (t (format "; %d joins not applied" broken))))
        (message "Queue updated"))
      result)))

(defun benedict-chat-queue-cancel ()
  "Abandon this buffer's edits and return to the chat buffer."
  (interactive)
  (benedict-chat-compose--close))

;;;###autoload
(defun benedict-chat-edit-queue ()
  "Open a buffer for editing the messages queued on this chat's session.
Return that buffer.  An editor already open for the session is reused with
its unsaved edits, or refreshed when it has none.  Signal `user-error' when
nothing is queued and `benedict-session-error' outside a chat buffer."
  (interactive)
  (let* ((session (benedict-chat-compose--chat-session))
         (items (or (benedict-session-queue-list session)
                    (user-error "No queued messages"))))
    (benedict-chat-compose--open
     (format "*benedict-queue: %s*" (benedict-session-id session))
     #'benedict-chat-queue-mode session
     (lambda () (benedict-chat-queue--fill items))
     (lambda () (not (buffer-modified-p))))))

(provide 'benedict-chat-compose)
;;; benedict-chat-compose.el ends here
