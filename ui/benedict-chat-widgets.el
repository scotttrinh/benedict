;;; benedict-chat-widgets.el --- Faces and shared render pieces for the chat UI  -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Scott Trinh

;;; Commentary:

;; The presentational leaf of the chat frontend: faces, the markdown
;; fontification arrangement, and the small vnode builders that several block
;; renderers share.  Nothing here knows about sessions, entries, or hooks -- it
;; takes strings and returns vnodes, which is what makes it the one layer of the
;; frontend worth unit-testing directly.
;;
;; Markdown is parsed off-buffer, per complete text block.  Only faces are
;; copied to the transcript: its chrome, buttons, and open streams never
;; enter the Markdown parser.

;;; Code:

(require 'benedict)
(require 'vui)
(require 'markdown-ts-mode)

;;;; Customization

(defgroup benedict-chat nil
  "Chat frontend for Benedict."
  :group 'benedict
  :prefix "benedict-chat-")

(defface benedict-chat-user
  '((t :inherit font-lock-keyword-face :weight bold))
  "Face for the user role header."
  :group 'benedict-chat)

(defface benedict-chat-assistant
  '((t :inherit font-lock-function-name-face :weight bold))
  "Face for the assistant role header."
  :group 'benedict-chat)

(defface benedict-chat-note
  '((t :inherit font-lock-comment-face :slant italic))
  "Face for a `note' entry, which is record rather than conversation."
  :group 'benedict-chat)

(defface benedict-chat-badge
  '((t :inherit shadow :height 0.9))
  "Face for the origin badge: provider, api, and model."
  :group 'benedict-chat)

(defface benedict-chat-thinking
  '((t :inherit font-lock-comment-face :slant italic))
  "Face for reasoning content."
  :group 'benedict-chat)

(defface benedict-chat-tool
  '((t :inherit font-lock-builtin-face))
  "Face for a tool name."
  :group 'benedict-chat)

(defface benedict-chat-error
  '((t :inherit error))
  "Face for an errored tool result or a failed turn."
  :group 'benedict-chat)

(defface benedict-chat-branch
  '((t :inherit font-lock-constant-face :height 0.9))
  "Face for the branch affordance, as in \"2/3\"."
  :group 'benedict-chat)

(defface benedict-chat-status-idle
  '((t :inherit shadow))
  "Face for the header status glyph of an idle session."
  :group 'benedict-chat)

(defface benedict-chat-status-working
  '((t :inherit success))
  "Face for the header status glyph while a session works."
  :group 'benedict-chat)

(defface benedict-chat-status-exceptional
  '((t :inherit error))
  "Face for the header status glyph of a closed or stopped session."
  :group 'benedict-chat)

(defface benedict-chat-badge-approval
  '((t :inherit warning))
  "Face for the header badge counting pending approvals."
  :group 'benedict-chat)

(defface benedict-chat-badge-queue
  '((t :inherit font-lock-type-face))
  "Face for the header badge counting queued messages."
  :group 'benedict-chat)

(defface benedict-chat-effort
  '((t :inherit font-lock-function-name-face))
  "Face for the header reasoning effort indicator."
  :group 'benedict-chat)

(defface benedict-chat-effort-max
  '((t :inherit font-lock-keyword-face))
  "Face for the header reasoning effort indicator at `max'."
  :group 'benedict-chat)

(defface benedict-chat-context-ok
  '((t :inherit success))
  "Face for the header context ring below the soft threshold."
  :group 'benedict-chat)

(defface benedict-chat-context-warn
  '((t :inherit warning))
  "Face for the header context ring at or above the soft threshold."
  :group 'benedict-chat)

(defface benedict-chat-context-high
  '((t :inherit error))
  "Face for the header context ring at or above 90% of the window."
  :group 'benedict-chat)

;;;; Markdown

(defun benedict-chat--markdown-faces (content)
  "Return CONTENT with faces from `markdown-ts-mode' when both parsers exist."
  (if (string-empty-p content)
      content
    (with-temp-buffer
      (if (not (treesit-ready-p '(markdown markdown-inline) t))
          content
        (let ((rendered (copy-sequence content))
              (treesit-auto-install-grammar nil)
              (markdown-ts-inline-images nil)
              ;; A model-controlled fence label must not invoke an Emacs mode.
              (markdown-ts-fontify-code-blocks-natively nil)
              (markdown-ts-hide-markup nil))
          (insert (substring-no-properties content))
          (delay-mode-hooks (markdown-ts-mode))
          (font-lock-ensure)
          (let ((beg (point-min)))
            (while (< beg (point-max))
              (let ((end (next-single-property-change beg 'face nil (point-max))))
                (when-let* ((face (get-text-property beg 'face)))
                  (put-text-property (1- beg) (1- end) 'face face rendered))
                (setq beg end))))
          ;; Markdown stores the fenced code background face on an overlay.
          (dolist (overlay (overlays-in (point-min) (point-max)))
            (when-let* ((face (overlay-get overlay 'face)))
              (add-face-text-property (1- (overlay-start overlay))
                                      (1- (overlay-end overlay))
                                      face t rendered)))
          rendered)))))

(defun benedict-chat-body-text (content &rest props)
  "Return a text vnode for complete Markdown CONTENT with extra PROPS.

PROPS are passed to `vui-text'.  If the Markdown parsers are unavailable,
render CONTENT as plain text without downloading anything."
  (apply #'vui-text (benedict-chat--markdown-faces content) props))

;;;; Small shared vnodes

(defun benedict-chat-badge (text)
  "Return a badge vnode showing TEXT, or nil when TEXT is empty."
  (when (and text (not (string-empty-p text)))
    (vui-text text :face 'benedict-chat-badge)))

(defun benedict-chat-truncate (text limit)
  "Return TEXT shortened to LIMIT characters with an explicit elision marker.

The marker is deliberate: a silent truncation in a transcript reads as
the model having stopped early, which is a far more expensive confusion
than a visibly clipped line."
  (let ((text (or text "")))
    (if (<= (length text) limit)
        text
      (format "%s… (%d more characters)"
              (substring text 0 limit)
              (- (length text) limit)))))

(defun benedict-chat-one-line (text limit)
  "Return TEXT collapsed to a single line of at most LIMIT characters.
Used for collapsed summaries, where newlines would break the layout."
  (benedict-chat-truncate
   (string-trim (replace-regexp-in-string "[ \t\n\r]+" " " (or text "")))
   limit))

(provide 'benedict-chat-widgets)
;;; benedict-chat-widgets.el ends here
