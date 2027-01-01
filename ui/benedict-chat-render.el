;;; benedict-chat-render.el --- Root component and entry chrome for the chat UI  -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Scott Trinh

;;; Commentary:

;; The root component and the per-entry chrome around the blocks of
;; `benedict-chat-blocks'.
;;
;; THE ROOT RENDERS THE STREAM AND NOTHING ELSE, and that is a hard constraint
;; rather than a minimalist preference.  Re-rendering a root re-emits every
;; content item the stream holds -- O(transcript) -- and `vui--stream-render'
;; deliberately SKIPS component rows, because a full re-emit cannot reproduce an
;; inline instance.  So a root re-render mid-conversation would both cost the
;; whole transcript and silently drop every tool card and reasoning section from
;; the buffer.
;;
;; The consequence: after mount, nothing may re-render the root until the
;; transcript is rebuilt wholesale (a fork).  Anything that changes on every turn
;; -- run state, model, token usage -- therefore lives in the HEADER LINE, which
;; Emacs redraws on its own and which no part of vui is involved in.  That is not
;; a workaround; a status readout is what a header line is for.
;;
;; The stream handle is created by the buffer and passed IN as a prop rather than
;; taken with `vui-use-stream'.  The bridge in `benedict-chat' owns the buffer's
;; lifetime anyway, and owning the handle too means it can append without waiting
;; for a render to hand it back.

;;; Code:

(require 'cl-lib)
(require 'color)
(require 'svg)
(require 'benedict)
(require 'benedict-message)
(require 'benedict-session)
(require 'benedict-budget)
(require 'benedict-compact)
(require 'benedict-models)
(require 'benedict-retry)
(require 'benedict-store)
(require 'vui)
(require 'benedict-chat-widgets)
(require 'benedict-chat-blocks)

;;;; The root

(vui-defcomponent benedict-chat-root (handle)
  "Render the transcript stream anchored by HANDLE.

Deliberately has no state and no other children: see this file's
commentary for why a root re-render is destructive to a live stream."
  :render
  (vui-stream handle))

;;;; Entry chrome

(defun benedict-chat--role-face (entry)
  "Return the face for ENTRY's role header."
  (pcase (benedict-entry-role entry)
    ('user 'benedict-chat-user)
    ('assistant 'benedict-chat-assistant)
    ('note 'benedict-chat-note)
    (_ 'benedict-chat-badge)))

(defun benedict-chat--role-label (entry)
  "Return the display label for ENTRY's role."
  (pcase (benedict-entry-role entry)
    ('user "you")
    ('assistant "assistant")
    ('tool-result "tool")
    ('note "note")
    (role (format "%s" role))))

(defun benedict-chat--origin-label (entry)
  "Return ENTRY's model as a badge string, or nil when it has no origin.
Assistant entries carry provider, api, and model in meta, and a
transcript may mix several models, so the badge is what makes a change of
model legible when reading back."
  (let ((origin (benedict-entry-origin entry)))
    (when-let* ((model (plist-get origin :model)))
      (format "  %s" model))))

(defun benedict-chat--branch-label (session entry)
  "Return a branch affordance for ENTRY in SESSION, or nil when it is unique.

The label reads \"[2/3]\": ENTRY is the second of three siblings sharing a
parent.  Computed when the entry is rendered, so it is accurate as of the
last rebuild of the transcript -- which is exactly when a fork happens,
since a fork rebuilds the stream."
  (when-let* ((id (benedict-entry-id entry)))
    (let* ((siblings (benedict-session-siblings session id))
           (total (length siblings)))
      (when (> total 1)
        (let ((position (1+ (or (seq-position
                                 (mapcar #'benedict-entry-id siblings) id)
                                0))))
          (format "  [%d/%d]" position total))))))

(defun benedict-chat-entry-header-vnode (session entry)
  "Return the header vnode for ENTRY in SESSION.

Static content: role, origin badge, and branch affordance.  Appended to
the stream once and never updated, which is what lets it be a content
vnode rather than a row."
  (let ((stop-reason (benedict-entry-meta-get entry :stop-reason)))
    (apply
     #'vui-fragment
     (delq nil
           (list
            (vui-text (benedict-chat--role-label entry)
                      :face (benedict-chat--role-face entry))
            (when-let* ((origin (benedict-chat--origin-label entry)))
              (benedict-chat-badge origin))
            (when-let* ((branch (benedict-chat--branch-label session entry)))
              (vui-text branch :face 'benedict-chat-branch))
            ;; An errored or aborted turn is real history and the UI shows it;
            ;; only the lowering pass skips it.  Saying so on the header is
            ;; what keeps a short reply from reading as a complete one.
            (when (memq stop-reason '(error aborted))
              (vui-text (format "  (%s: %s)" stop-reason
                                (or (benedict-entry-meta-get entry :error-message)
                                    "no message"))
                        :face 'benedict-chat-error))
            (when (benedict-session-entry-overflow-p entry)
              (vui-text "  The provider refused this request as too large; compact the session with M-x benedict-chat-compact, start a fresh session or select a larger model."
                        :face 'benedict-chat-error)))))))

;;;; Header line

(defun benedict-chat--header-text (value)
  "Return VALUE as one line of literal text for a mode-line construct."
  (replace-regexp-in-string
   "%" "%%"
   (replace-regexp-in-string "[[:cntrl:]]+" " "
                             (substring-no-properties (format "%s" value)) t t)
   t t))

(defun benedict-chat--header-segment (text help &optional face command image)
  "Return a header segment showing TEXT with tooltip HELP and FACE.
COMMAND, when non-nil, runs on a click.  IMAGE, when non-nil, replaces TEXT."
  (let ((segment (propertize (benedict-chat--header-text text)
                             'help-echo (substring-no-properties help))))
    (when face (put-text-property 0 (length segment) 'face face segment))
    (when image (put-text-property 0 (length segment) 'display image segment))
    (when command
      (let ((map (make-sparse-keymap)))
        ;; Header clicks do not select their window, and COMMAND acts on the
        ;; current buffer.
        (define-key map [header-line down-mouse-1] #'mouse-select-window)
        (define-key map [header-line mouse-1] command)
        (add-text-properties 0 (length segment)
                             (list 'local-map map 'mouse-face 'mode-line-highlight)
                             segment)))
    segment))

;;;;; Icons

(defun benedict-chat--svg-p ()
  "Return non-nil when header icons can be drawn as SVG."
  (and (display-graphic-p) (image-type-available-p 'svg)))

(defun benedict-chat--svg-color (face)
  "Return FACE's foreground as an SVG color."
  (let ((color (face-foreground face nil 'default)))
    (cond
     ((or (not (stringp color)) (string-prefix-p "unspecified" color)) "currentColor")
     ((string-match-p "\\`#[[:xdigit:]]\\{6\\}\\'" color) color)
     (t (if-let* ((rgb (ignore-errors (color-name-to-rgb color))))
            (apply #'color-rgb-to-hex (append rgb '(2)))
          "currentColor")))))

(defun benedict-chat--svg-canvas ()
  "Return a square SVG canvas with 24x24 coordinates sized to one line."
  (let ((size (max 12 (frame-char-height))))
    (svg-create size size :viewBox "0 0 24 24")))

(defun benedict-chat--svg-image (svg)
  "Return SVG as an image for the header line."
  (svg-image svg :ascent 'center :scale 1))

(defun benedict-chat--status-svg (state color)
  "Return the status icon for STATE drawn in COLOR."
  (let ((svg (benedict-chat--svg-canvas)))
    (pcase state
      ('idle (svg-circle svg 12 12 7 :fill-color "none"
                         :stroke-color color :stroke-width 2.5))
      ('working (svg-circle svg 12 12 8 :fill-color color))
      ('exceptional
       (svg-line svg 5 5 19 19 :stroke-color color :stroke-width 3.5
                 :stroke-linecap "round")
       (svg-line svg 19 5 5 19 :stroke-color color :stroke-width 3.5
                 :stroke-linecap "round")))
    (benedict-chat--svg-image svg)))

(defun benedict-chat--effort-svg (lit color)
  "Return five signal bars in COLOR, the first LIT filled.
A nil LIT draws every bar as a dim outline."
  (let ((svg (benedict-chat--svg-canvas)))
    (dotimes (i 5)
      (let* ((height (+ 6 (* 3.5 i))) (x (+ 1 (* 4.6 i))) (y (- 21 height)))
        (cond ((null lit)
               (svg-rectangle svg (+ x 0.5) y 2.6 height :fill-color "none"
                              :stroke-color color :stroke-width 1
                              :stroke-opacity 0.6))
              ((< i lit)
               (svg-rectangle svg x y 3.4 height :fill-color color))
              (t
               (svg-rectangle svg x y 3.4 height :fill-color color
                              :fill-opacity 0.25)))))
    (benedict-chat--svg-image svg)))

(defun benedict-chat--context-svg (ratio color)
  "Return a progress ring in COLOR filled clockwise to RATIO."
  (let ((svg (benedict-chat--svg-canvas)) (radius 9))
    (svg-circle svg 12 12 radius :fill-color "none" :stroke-color color
                :stroke-width 4 :stroke-opacity 0.25)
    (cond
     ((>= ratio 1)
      (svg-circle svg 12 12 radius :fill-color "none" :stroke-color color
                  :stroke-width 4))
     ((> ratio 0)
      (let* ((angle (* 2 float-pi ratio))
             (x (+ 12 (* radius (sin angle))))
             (y (- 12 (* radius (cos angle)))))
        (svg-node svg 'path
                  :d (format "M 12 3 A %d %d 0 %d 1 %.2f %.2f"
                             radius radius (if (> ratio 0.5) 1 0) x y)
                  :fill-color "none" :stroke-color color :stroke-width 4))))
    (benedict-chat--svg-image svg)))

;;;;; Status

(defun benedict-chat--working-detail (session active-tool)
  "Describe what SESSION is doing, or return nil when it is not working.
ACTIVE-TOOL names the running tool."
  (pcase (benedict-session-state session)
    ('provider-wait "Waiting for provider")
    ('stopping "Stopping…")
    ((and (or 'tool-dispatch 'tool-wait) state)
     (cond (active-tool (concat "Running " active-tool))
           ((eq state 'tool-dispatch) "Dispatching tools")
           (t "Waiting for tool")))
    (_ (cond ((benedict-compact-active-p session) "Compacting history…")
             ((benedict-retry-pending-p session) "Retry pending")))))

(defun benedict-chat--status-segment (session active-tool)
  "Return SESSION's status glyph.  ACTIVE-TOOL names the running tool."
  (pcase-let ((`(,state ,glyph ,face ,help ,command)
               (cond
                ((benedict-store-session-closed-p session)
                 '(exceptional "✕" benedict-chat-status-exceptional
                               "Session closed (read-only) — click to reopen"
                               benedict-chat-reopen))
                ((when-let* ((detail (benedict-chat--working-detail session active-tool)))
                   (list 'working "●" 'benedict-chat-status-working detail
                         'benedict-chat-abort)))
                ((when-let* ((reason (benedict-session-stop-reason session)))
                   (list 'exceptional "✕" 'benedict-chat-status-exceptional
                         (format "Stopped: %s" reason))))
                (t '(idle "○" benedict-chat-status-idle "Idle")))))
    (benedict-chat--header-segment
     glyph help face command
     (and (benedict-chat--svg-p)
          (benedict-chat--status-svg state (benedict-chat--svg-color face))))))

;;;;; Identity

(defun benedict-chat--project-segment (root)
  "Return the segment naming project ROOT."
  (let ((name (file-name-nondirectory (directory-file-name root))))
    (benedict-chat--header-segment (if (string-empty-p name) root name) root
                                   nil 'benedict-chat-open-project)))

(defun benedict-chat--title-segment (session internal-notes)
  "Return SESSION's title segment.
INTERNAL-NOTES non-nil mentions in the tooltip that such notes are shown."
  (let ((title (benedict-session-title session))
        (id (benedict-session-id session)))
    (benedict-chat--header-segment
     (or title id)
     (concat (when title (format "%s\n" title))
             (format "Session ID: %s" id)
             (when internal-notes "\nInternal notes shown"))
     nil 'benedict-chat-set-title)))

;;;;; Controls and metrics

(defun benedict-chat--queue-summary (session)
  "Describe how many messages SESSION has queued, or return nil for none."
  (let ((count (benedict-session-queue-count session)))
    (when (> (plist-get count :total) 0)
      (format "Queued: %d steer, %d follow-up"
              (plist-get count :steer) (plist-get count :follow-up)))))

(defconst benedict-chat--effort-levels
  '((none 0 "–") (minimal 1 "◔") (low 2 "◔") (medium 3 "◑")
    (high 4 "◕") (xhigh 5 "●") (max 5 "☀"))
  "Reasoning levels with their lit bar count and text glyph.")

(defun benedict-chat--effort-segment (session controls)
  "Return SESSION's effort indicator, given the model's reasoning CONTROLS."
  (let* ((chosen (plist-get (benedict-models-controls session) :reasoning))
         (level (if (memq chosen controls) chosen 'provider-default))
         (known (assq level benedict-chat--effort-levels))
         (face (if (eq level 'max) 'benedict-chat-effort-max 'benedict-chat-effort)))
    (benedict-chat--header-segment
     (concat (or (nth 2 known) "–") "R")
     (format "Reasoning effort: %s (click to change)" level)
     face 'benedict-chat-set-reasoning-effort
     (and (benedict-chat--svg-p)
          (benedict-chat--effort-svg (nth 1 known) (benedict-chat--svg-color face))))))

(defun benedict-chat--usage-breakdown (stats prefix)
  "Describe the usage components in STATS whose keys start with PREFIX."
  (let ((amount (lambda (key) (or (plist-get stats (intern (concat prefix key))) 0))))
    (concat (format "%d input, %d cache read, " (funcall amount "input")
                    (funcall amount "cache-read"))
            (when (> (funcall amount "cache-write") 0)
              (format "%d cache write, " (funcall amount "cache-write")))
            (format "%d output" (funcall amount "output")))))

(defun benedict-chat--context-help (stats)
  "Return the tooltip describing context STATS."
  (let ((provider (eq (plist-get stats :source) 'provider)))
    (string-join
     (delq nil
           (list (format "Context: %d / %d (%d%%) (%s)%s"
                         (plist-get stats :used) (plist-get stats :window)
                         (round (* 100 (plist-get stats :ratio)))
                         (if provider "provider-reported" "estimated")
                         (if (plist-get stats :unknown-window-p)
                             " (window unknown; fallback)" ""))
                 (when provider
                   (concat "Last turn: " (benedict-chat--usage-breakdown stats ":")))
                 (concat "Session total: "
                         (benedict-chat--usage-breakdown stats ":total-"))
                 (when-let* ((cost (plist-get stats :cost)))
                   (format "Estimated cost: $%.4f" cost))
                 (format "Tool turns: %d/%d" (plist-get stats :tool-turns)
                         (plist-get stats :tool-turn-limit))))
     "\n")))

(defun benedict-chat--context-face (stats)
  "Return the threshold face for context STATS."
  (let ((used (plist-get stats :used)))
    (cond ((>= used (* 0.9 (plist-get stats :window))) 'benedict-chat-context-high)
          ((>= used (plist-get stats :soft-threshold)) 'benedict-chat-context-warn)
          (t 'benedict-chat-context-ok))))

(defun benedict-chat--context-segment (session)
  "Return SESSION's context ring, or a placeholder when stats are unavailable."
  (condition-case err
      (let* ((stats (benedict-budget-context-stats session))
             (ratio (plist-get stats :ratio))
             (face (benedict-chat--context-face stats))
             (quarter (max 0 (min 4 (floor (+ 0.5 (* 4 ratio)))))))
        (benedict-chat--header-segment
         (concat (aref ["○" "◔" "◑" "◕" "●"] quarter) "C")
         (benedict-chat--context-help stats) face 'benedict-chat-compact
         (and (benedict-chat--svg-p)
              (benedict-chat--context-svg ratio (benedict-chat--svg-color face)))))
    (error
     (benedict-chat--header-segment
      "?C" (concat "Context unavailable: "
                   (benedict-chat-one-line (error-message-string err) 200))
      'shadow 'benedict-chat-compact))))

(defun benedict-chat--header-right-align (suffix)
  "Return the spacer that right-aligns SUFFIX in the header line."
  ;; The built-in construct only measures `mode-line-format'.
  (let ((mode-line-format (list 'mode-line-format-right-align suffix)))
    (format-mode-line mode-line-format-right-align)))

(cl-defun benedict-chat-header-line (session &key active-tool approvals internal-notes)
  "Return the `header-line-format' construct for SESSION.

The left side holds a fixed-width status glyph, the project, and the session
title.  The right-aligned side holds badges for pending approvals and queued
messages, the model, the reasoning effort, and a context ring.  Its spacer
uses `mode-line-format-right-align' without changing the buffer's mode line.
Segments explain themselves through `help-echo' and bind a left click in
their `local-map'.  Icons are SVG images on graphical frames and text glyphs
otherwise.  Failure to compute context statistics
yields a placeholder instead of signalling.

ACTIVE-TOOL is a safe summary of the running tool, APPROVALS the number of
pending approval prompts, and INTERNAL-NOTES non-nil when bookkeeping notes
are shown."
  (let* ((root (benedict-session-get session :benedict-project-root))
         (model (benedict-session-model session))
         (controls (and model (benedict-model-compat-get model :reasoning-controls)))
         (queue (benedict-chat--queue-summary session))
         (right
          (delq nil
                (list
                 (when (and approvals (> approvals 0))
                   (benedict-chat--header-segment
                    (format "⚠ %d" approvals)
                    (format "%d approval(s) pending — click to jump" approvals)
                    'benedict-chat-badge-approval 'benedict-chat-goto-approval))
                 (when queue
                   (benedict-chat--header-segment
                    (format "⇥ %d" (plist-get (benedict-session-queue-count session)
                                              :total))
                    (concat queue " — click to edit queue")
                    'benedict-chat-badge-queue 'benedict-chat-edit-queue))
                 (when model
                   (benedict-chat--header-segment
                    (benedict-model-id model) (benedict-models-spec model)
                    nil 'benedict-chat-switch-model))
                 (when (and controls (proper-list-p controls))
                   (benedict-chat--effort-segment session controls))
                 (benedict-chat--context-segment session))))
         (suffix (concat (mapconcat #'identity right "  ") " ")))
    (append
     (list "" " " (benedict-chat--status-segment session active-tool) "  ")
     (when (stringp root) (list (benedict-chat--project-segment root) " · "))
     (list (benedict-chat--title-segment session internal-notes)
           `(:eval (benedict-chat--header-right-align ,suffix))
           suffix))))

(provide 'benedict-chat-render)
;;; benedict-chat-render.el ends here
