;;; benedict-chat-header-test.el --- Interactive chat header line  -*- lexical-binding: t; -*-

;;; Commentary:

;; SPEC-004 section 2: the header line's status glyph, identity, badges,
;; model and effort controls, and context ring.

;;; Code:

(require 'ert)
(require 'cl-lib)
(require 'dom)
(require 'test-helper)
(require 'benedict-distro)
(require 'benedict-budget)

(defconst benedict-chat-header-test--levels
  '(provider-default none minimal low medium high xhigh max)
  "Every reasoning level the header distinguishes.")

(defconst benedict-chat-header-test--tools (benedict-tool-list)
  "Tools loaded by the distro, which reopening a session configures.")

(defmacro benedict-chat-header-test--with-chat (session-form &rest body)
  "Run BODY in BUFFER, the chat for SESSION from SESSION-FORM."
  (declare (indent 1) (debug t))
  `(benedict-test-with-clean-registries
     (benedict-test-with-manual-defer
       (let* ((session ,session-form)
              (buffer (benedict-chat-for-session session)))
         (unwind-protect (with-current-buffer buffer ,@body)
           (when (buffer-live-p buffer) (kill-buffer buffer)))))))

(defmacro benedict-chat-header-test--with-stored (turns &rest body)
  "Run BODY in BUFFER, the chat for a stored SESSION replaying TURNS."
  (declare (indent 1) (debug t))
  `(benedict-test-with-clean-registries
     (mapc #'benedict-tool-register benedict-chat-header-test--tools)
     (benedict-test-with-store-dir store
       (benedict-test-with-manual-defer
         (let* ((benedict-compact-preserve-entries 1)
                (session (benedict-distro-new-session
                          :store-directory store :directory nil :configure #'benedict-compact-attach
                          :system-prompt nil
                          :model (benedict-provider-fake-model
                                  (benedict-provider-fake-script ,turns)
                                  :context-window 100000)))
                (buffer (benedict-chat-for-session session)))
           (unwind-protect (with-current-buffer buffer ,@body)
             (when-let* ((live (benedict-store-live-session
                                (benedict-session-id session) store)))
               (ignore-errors (benedict-store-close-session live)))
             (when (buffer-live-p buffer) (kill-buffer buffer))))))))

(defmacro benedict-chat-header-test--graphic (&rest body)
  "Run BODY as though on a graphical frame with SVG support."
  (declare (indent 0) (debug t))
  `(cl-letf (((symbol-function 'display-graphic-p) (lambda (&rest _) t))
             ((symbol-function 'image-type-available-p) (lambda (type) (eq type 'svg))))
     ,@body))

(defun benedict-chat-header-test--reasoning-session ()
  "Return a session whose model declares every reasoning level."
  (benedict-session-create
   :id "thinker"
   :model (benedict-test-model
           :id "deep" :reasoning-p t
           :compat (list :reasoning-controls benedict-chat-header-test--levels))))

(defun benedict-chat-header-test--prop (segment prop)
  "Return PROP of SEGMENT."
  (get-text-property 0 prop segment))

(defun benedict-chat-header-test--help (segment)
  "Return SEGMENT's tooltip."
  (benedict-chat-header-test--prop segment 'help-echo))

(defun benedict-chat-header-test--face (segment)
  "Return SEGMENT's face."
  (benedict-chat-header-test--prop segment 'face))

(defun benedict-chat-header-test--binding (segment)
  "Return the command a click on SEGMENT runs, or nil."
  (when-let* ((map (benedict-chat-header-test--prop segment 'local-map)))
    (lookup-key map [header-line mouse-1])))

(defun benedict-chat-header-test--click (segment)
  "Click SEGMENT."
  (should (eq 'mode-line-highlight (benedict-chat-header-test--prop segment 'mouse-face)))
  (call-interactively (benedict-chat-header-test--binding segment)))

(defun benedict-chat-header-test--status ()
  "Return the status segment."
  (car (benedict-test-header-segments)))

(defun benedict-chat-header-test--find (regexp)
  "Return the first segment whose tooltip matches REGEXP, or nil."
  (seq-find (lambda (segment)
              (string-match-p regexp (benedict-chat-header-test--help segment)))
            (benedict-test-header-segments)))

(defun benedict-chat-header-test--effort ()
  "Return the effort segment, or nil."
  (benedict-chat-header-test--find "\\`Reasoning effort:"))

(defun benedict-chat-header-test--context ()
  "Return the context segment, or nil."
  (benedict-chat-header-test--find "\\`Context"))

(defun benedict-chat-header-test--svg (segment)
  "Return the parsed SVG SEGMENT displays."
  (let ((image (benedict-chat-header-test--prop segment 'display)))
    (should (eq 'image (car-safe image)))
    (should (eq 'svg (plist-get (cdr image) :type)))
    (with-temp-buffer
      (insert (plist-get (cdr image) :data))
      (libxml-parse-xml-region (point-min) (point-max)))))

(defun benedict-chat-header-test--usage (session &rest usage)
  "Append an assistant entry reporting USAGE to SESSION and redraw."
  (benedict-session-append
   session (benedict-test-entry 'assistant "reply" :usage usage))
  (benedict-chat-revert))

(defun benedict-chat-header-test--window-session (window)
  "Return a session whose model has a WINDOW-token context."
  (benedict-session-create
   :id "ctx" :model (benedict-test-model :context-window window)))

;;;; Layout and status

(ert-deftest benedict-chat-header-splits-identity-from-controls ()
  "Identity sits left of the right-align marker and controls right of it."
  (benedict-chat-header-test--with-chat (benedict-test-session nil :id "layout")
    (should (consp header-line-format))
    (let ((right (cl-member :eval header-line-format :key #'car-safe)))
      (should right)
      (let ((left (benedict-test-header
                   (butlast header-line-format (length right))))
            (right (benedict-test-header (cons "" (cdr right)))))
        (should (string-search "layout" left))
        (should-not (string-search "fake-model" left))
        (should (string-search "fake-model" right))))))

(ert-deftest benedict-chat-header-leaves-mode-line-alignment-alone ()
  "Drawing the header neither shadows nor changes the mode line's alignment."
  (benedict-chat-header-test--with-chat (benedict-test-session nil)
    (should-not (local-variable-p 'mode-line-format-right-align))
    (should (eq mode-line-format-right-align
                (default-value 'mode-line-format-right-align)))))

(defun benedict-chat-header-test--measure-alignment (suffixes)
  "Return (WIDTH . ROWS) for a chat whose mode line ends in each of SUFFIXES.
Each row holds the alignment column and trailing width of the mode line,
then the same for the header line."
  (require 'benedict-chat)
  (require 'benedict-provider-fake)
  (let* ((session (benedict-session-create
                   :id "align"
                   :model (benedict-provider-fake-model
                           (benedict-provider-fake-script nil))))
         (measure (lambda (construct)
                    (let* ((text (format-mode-line construct))
                           (pos (text-property-not-all 0 (length text) 'display nil text)))
                      (list (car (plist-get (cdr (get-text-property pos 'display text))
                                            :align-to))
                            (string-width (substring text (1+ pos))))))))
    (switch-to-buffer (benedict-chat-for-session session))
    (cons (window-pixel-width)
          (mapcar (lambda (suffix)
                    (setq-local mode-line-format
                                (list "" "mode" 'mode-line-format-right-align suffix))
                    (append (funcall measure mode-line-format)
                            (funcall measure header-line-format)))
                  suffixes))))

(defun benedict-chat-header-test--alignment-in-daemon (suffixes)
  "Run `benedict-chat-header-test--measure-alignment' on SUFFIXES.
`format-mode-line' renders nothing in batch Emacs, but does in a daemon."
  (let* ((dir (make-temp-file "bh" t))
         (out (expand-file-name "out" dir))
         (form `(condition-case err
                    (progn
                      (run-at-time 30 nil #'kill-emacs 1)
                      (setq load-path ',load-path)
                      (load ,(expand-file-name "test/benedict-chat-header-test.el"
                                               benedict-test-root)
                            nil t)
                      (let ((result (benedict-chat-header-test--measure-alignment
                                     ',suffixes)))
                        (write-region (prin1-to-string result) nil ,out nil 'silent))
                      (kill-emacs 0))
                  ((error quit)
                   (unwind-protect
                       (write-region (prin1-to-string (list 'error err)) nil ,out
                                     nil 'silent)
                     (kill-emacs 1))))))
    (unwind-protect
        (progn
          (call-process (expand-file-name invocation-name invocation-directory)
                        nil nil nil "-Q" (concat "--fg-daemon=" dir "/s")
                        "--eval" (let ((print-length nil) (print-level nil))
                                   (prin1-to-string form)))
          (should (file-exists-p out))
          (with-temp-buffer (insert-file-contents out) (read (current-buffer))))
      (delete-directory dir t))))

(ert-deftest benedict-chat-header-aligns-independently-of-mode-line ()
  "Header and mode line each end at the window edge whatever the other holds."
  (let* ((suffixes '("ab" "a much longer mode line suffix"))
         (result (if noninteractive
                     (benedict-chat-header-test--alignment-in-daemon suffixes)
                   (save-window-excursion
                     (unwind-protect
                         (benedict-chat-header-test--measure-alignment suffixes)
                       (when-let* ((buffer (get-buffer "*benedict: align*")))
                         (kill-buffer buffer)))))))
    (ert-info ((format "%S" result))
      (should (integerp (car result)))
      (should (equal (mapcar #'length suffixes) (mapcar #'cadr (cdr result))))
      (dolist (row (cdr result))
        (pcase-let ((`(,mode-at ,mode-width ,header-at ,header-width) row))
          (should (/= mode-width header-width))
          (should (= (car result) (+ mode-at mode-width)))
          (should (= (car result) (+ header-at header-width))))))))

(ert-deftest benedict-chat-header-idle-status ()
  "An idle session shows a quiet, inert status glyph."
  (benedict-chat-header-test--with-chat (benedict-test-session nil)
    (let ((status (benedict-chat-header-test--status)))
      (should (equal "○" status))
      (should (equal "Idle" (benedict-chat-header-test--help status)))
      (should (eq 'benedict-chat-status-idle (benedict-chat-header-test--face status)))
      (should-not (benedict-chat-header-test--binding status))
      (should-not (benedict-chat-header-test--prop status 'display)))))

(defun benedict-chat-header-test--working-tool ()
  "Register an asynchronous tool that never finishes."
  (benedict-deftool header-tool :description "Wait" :sync nil
    :parameters '((secret :type string :required t))
    :handler (lambda (_invocation _callback) nil)))

(defun benedict-chat-header-test--should-work (help)
  "Assert the shared working glyph with tooltip HELP."
  (let ((status (benedict-chat-header-test--status)))
    (should (equal "●" status))
    (should (= 1 (string-width status)))
    (should (eq 'benedict-chat-status-working (benedict-chat-header-test--face status)))
    (should (equal help (benedict-chat-header-test--help status)))
    (should (eq 'benedict-chat-abort (benedict-chat-header-test--binding status)))))

(ert-deftest benedict-chat-header-working-states-share-one-glyph ()
  "Every mid-run state keeps one glyph in place and explains itself on hover."
  (benedict-chat-header-test--with-chat
      (progn (benedict-chat-header-test--working-tool)
             (benedict-test-session '(((:tool-call header-tool (:secret "PRIVATE"))))
                                    :id "steady" :tools '(header-tool)))
    (let ((column (string-search "steady" (benedict-test-header)))
          seen)
      (benedict-session-add-hook
       session 'benedict-state-change-functions
       (lambda (_session _old new)
         (with-current-buffer buffer
           (push (cons new (benedict-test-header)) seen))))
      (benedict-chat-send "go")
      (should (eq 'provider-wait (benedict-session-state session)))
      (benedict-chat-header-test--should-work "Waiting for provider")
      (benedict-test-drain)
      (should (eq 'tool-wait (benedict-session-state session)))
      (benedict-chat-header-test--should-work "Running header-tool")
      (should-not (string-search "PRIVATE" (benedict-test-header-help)))
      (let ((header-line-format (list "" (cdr (assq 'tool-dispatch seen)))))
        (benedict-chat-header-test--should-work "Dispatching tools"))
      (let ((header-line-format (list "" (cdr (assq 'tool-wait seen)))))
        (benedict-chat-header-test--should-work "Waiting for tool"))
      (should (= column (string-search "steady" (benedict-test-header))))
      (benedict-chat-header-test--click (benedict-chat-header-test--status))
      (should (eq 'stopping (benedict-session-state session)))
      (benedict-chat-header-test--should-work "Stopping…")
      (should (= column (string-search "steady" (benedict-test-header))))
      (benedict-test-drain)
      (let ((status (benedict-chat-header-test--status)))
        (should (equal "✕" status))
        (should (equal "Stopped: aborted" (benedict-chat-header-test--help status)))
        (should (eq 'benedict-chat-status-exceptional
                    (benedict-chat-header-test--face status)))
        (should-not (benedict-chat-header-test--binding status)))
      (should (= column (string-search "steady" (benedict-test-header)))))))

(ert-deftest benedict-chat-header-pending-retry-is-working ()
  "A pending retry outranks the error that caused it; cancelling reveals it."
  (benedict-chat-header-test--with-chat
      (benedict-test-session '(((:error :reason error :message "failed"))))
    (let ((benedict-retry-policy-function (lambda (&rest _) 3600)))
      (benedict-retry-install)
      (benedict-chat-send "go")
      (benedict-test-drain)
      (should (benedict-retry-pending-p session))
      (benedict-chat-header-test--should-work "Retry pending")
      (benedict-chat-header-test--click (benedict-chat-header-test--status))
      (should-not (benedict-retry-pending-p session))
      (should (equal "Stopped: error"
                     (benedict-chat-header-test--help
                      (benedict-chat-header-test--status)))))))

(ert-deftest benedict-chat-header-closed-session-reopens-on-click ()
  "Closing a session marks it exceptional and a click reopens it."
  (benedict-chat-header-test--with-stored nil
    (benedict-store-close-session session)
    (run-hooks 'post-command-hook)
    (let ((status (benedict-chat-header-test--status)))
      (should (equal "✕" status))
      (should (eq 'benedict-chat-status-exceptional
                  (benedict-chat-header-test--face status)))
      (should (equal "Session closed (read-only) — click to reopen"
                     (benedict-chat-header-test--help status)))
      (should (eq 'benedict-chat-reopen (benedict-chat-header-test--binding status)))
      (benedict-chat-header-test--click status))
    (should-not (benedict-chat-buffer-for-session session))
    (should (equal "Idle" (benedict-chat-header-test--help
                           (benedict-chat-header-test--status))))))

;;;; Identity

(ert-deftest benedict-chat-header-project-and-title ()
  "The project basename and title show, explain, and act on their identity."
  (let ((root (file-name-as-directory (make-temp-file "header-project-" t))))
    (unwind-protect
        (benedict-chat-header-test--with-chat (benedict-test-session nil :id "sess-1")
          (let ((name (file-name-nondirectory (directory-file-name root))))
            (should-not (string-search "·" (benedict-test-header)))
            (benedict-session-put session :benedict-project-root root)
            (benedict-chat-revert)
            (should (string-search (concat name " · sess-1") (benedict-test-header)))
            (should-not (string-search root (benedict-test-header)))
            (pcase-let ((`(,_ ,project ,title) (benedict-test-header-segments)))
              (should (equal name project))
              (should (equal root (benedict-chat-header-test--help project)))
              (should (equal "sess-1" title))
              (should (string-search "sess-1" (benedict-chat-header-test--help title)))
              (let (opened)
                (cl-letf (((symbol-function 'dired)
                           (lambda (directory &rest _) (setq opened directory))))
                  (benedict-chat-header-test--click project))
                (should (equal root opened)))
              (should (eq 'benedict-chat-set-title
                          (benedict-chat-header-test--binding title)))
              (cl-letf (((symbol-function 'read-string) (lambda (&rest _) "100% done")))
                (benedict-chat-header-test--click title)))
            (should (string-search (concat name " · 100% done") (benedict-test-header)))
            (let ((help (benedict-chat-header-test--help
                         (nth 2 (benedict-test-header-segments)))))
              (should (string-search "100% done" help))
              (should (string-search "sess-1" help)))
            (delete-directory root t)
            (cl-letf (((symbol-function 'dired) (lambda (&rest _) (error "Opened"))))
              (should-error (benedict-chat-header-test--click
                             (nth 1 (benedict-test-header-segments)))
                            :type 'user-error))))
      (when (file-directory-p root) (delete-directory root t)))))

(ert-deftest benedict-chat-header-notes-internal-notes-on-hover ()
  "Shown internal notes are mentioned in a tooltip, not in the bar."
  (benedict-chat-header-test--with-chat (benedict-test-session nil)
    (should-not (string-search "Internal notes shown" (benedict-test-header-help)))
    (benedict-chat-toggle-internal-notes)
    (should (string-search "Internal notes shown" (benedict-test-header-help)))
    (should-not (string-search "notes" (benedict-test-header)))))

;;;; Badges

(ert-deftest benedict-chat-header-approval-badge ()
  "The approval badge appears only while approvals wait and jumps to them."
  (benedict-chat-header-test--with-chat
      (progn (benedict-chat-header-test--working-tool)
             (let ((session (benedict-test-session
                             '(((:tool-call header-tool (:secret "PRIVATE"))))
                             :tools '(header-tool))))
               (benedict-approvals-attach session "/tmp")
               session))
    (should-not (string-search "⚠" (benedict-test-header)))
    (benedict-chat-send "go")
    (benedict-test-drain)
    (let ((badge (benedict-chat-header-test--find "approval")))
      (should (equal "⚠ 1" badge))
      (should (eq 'benedict-chat-badge-approval (benedict-chat-header-test--face badge)))
      (should (equal "1 approval(s) pending — click to jump"
                     (benedict-chat-header-test--help badge)))
      (should-not (string-search "PRIVATE" (benedict-test-header-help)))
      (should-not (string-search "PRIVATE" (benedict-test-header)))
      (goto-char (point-min))
      (benedict-chat-header-test--click badge)
      (should (looking-at "\nApproval \\[")))
    (should (search-forward "Deny" nil t))
    (button-activate (button-at (match-beginning 0)))
    (should-not (string-search "⚠" (benedict-test-header)))))

(ert-deftest benedict-chat-header-queue-badge ()
  "The queue badge counts steer and follow-up messages without quoting them."
  (benedict-chat-header-test--with-chat (benedict-test-session '(((:text "ok"))))
    (benedict-chat-send "go")
    (should-not (string-search "⇥" (benedict-test-header)))
    (benedict-session-follow-up session "PRIVATE-FOLLOW")
    (benedict-chat-send "PRIVATE-STEER")
    (benedict-chat-send "PRIVATE-STEER-2")
    (let ((badge (benedict-chat-header-test--find "steer")))
      (should (equal "⇥ 3" badge))
      (should (eq 'benedict-chat-badge-queue (benedict-chat-header-test--face badge)))
      (should (equal "Queued: 2 steer, 1 follow-up — click to edit queue"
                     (benedict-chat-header-test--help badge)))
      (should-not (string-search "PRIVATE" (benedict-test-header-help)))
      (should (eq 'benedict-chat-edit-queue (benedict-chat-header-test--binding badge)))
      (save-window-excursion
        (benedict-chat-header-test--click badge)
        (let ((editor (current-buffer)))
          (unwind-protect
              (progn (should (eq 'benedict-chat-queue-mode major-mode))
                     (should (string-search "PRIVATE-FOLLOW" (buffer-string))))
            (when (eq major-mode 'benedict-chat-queue-mode) (kill-buffer editor))))))))

(defun benedict-chat-header-test--queue-badge ()
  "Return the queue badge's text and counted tooltip, or nil when hidden."
  (when-let* ((badge (benedict-chat-header-test--find "\\`Queued:")))
    (list (substring-no-properties badge)
          (string-remove-suffix " — click to edit queue"
                                (benedict-chat-header-test--help badge)))))

(ert-deftest benedict-chat-header-queue-badge-follows-queue-changes ()
  "Enqueueing, editing, joining, dropping, and discarding redraw the badge."
  (benedict-chat-header-test--with-chat (benedict-test-session nil)
    (with-temp-buffer (benedict-session-steer session "a"))
    (should (equal '("⇥ 1" "Queued: 1 steer, 0 follow-up")
                   (benedict-chat-header-test--queue-badge)))
    (benedict-session-follow-up session "b")
    (benedict-session-follow-up session "c")
    (should (equal '("⇥ 3" "Queued: 1 steer, 2 follow-up")
                   (benedict-chat-header-test--queue-badge)))
    (pcase-let ((`(,a ,b ,c) (mapcar (lambda (item) (plist-get item :id))
                                     (benedict-session-queue-list session))))
      (benedict-session-queue-apply
       session `((:op update :id ,a :content "a" :kind follow-up)))
      (should (equal '("⇥ 3" "Queued: 0 steer, 3 follow-up")
                     (benedict-chat-header-test--queue-badge)))
      (benedict-session-queue-apply session `((:op join :ids (,b ,c) :content "bc")))
      (should (equal '("⇥ 2" "Queued: 0 steer, 2 follow-up")
                     (benedict-chat-header-test--queue-badge)))
      (benedict-session-queue-apply session `((:op drop :id ,a)))
      (should (equal '("⇥ 1" "Queued: 0 steer, 1 follow-up")
                     (benedict-chat-header-test--queue-badge))))
    (benedict-session-abort session t)
    (should-not (benedict-chat-header-test--queue-badge))))

(ert-deftest benedict-chat-header-queue-badge-follows-drain ()
  "The drain notification itself redraws the badge."
  (benedict-chat-header-test--with-chat
      (benedict-test-session '(((:text "1")) ((:text "2")) ((:text "3"))))
    (benedict-chat-send "go")
    (benedict-session-steer session "a")
    (benedict-session-steer session "b")
    (should (equal '("⇥ 2" "Queued: 2 steer, 0 follow-up")
                   (benedict-chat-header-test--queue-badge)))
    ;; Leave only the queue handler, so no other hook can redraw the badge.
    (benedict-chat-uninstall)
    (add-hook 'benedict-queue-change-functions #'benedict-chat-on-queue-change)
    (let (seen)
      (benedict-session-add-hook
       session 'benedict-queue-change-functions
       (lambda (_)
         (push (with-current-buffer buffer (car (benedict-chat-header-test--queue-badge)))
               seen)))
      (benedict-test-drain)
      (should (equal '("⇥ 1" nil) (reverse seen))))))

(ert-deftest benedict-chat-header-uninstall-stops-following-queue ()
  "The queue handler is subscribed once and removed on uninstall."
  (benedict-chat-header-test--with-chat (benedict-test-session nil)
    (benedict-chat-install)
    (should (equal '(benedict-chat-on-queue-change) benedict-queue-change-functions))
    (should-not (benedict-chat-on-queue-change (benedict-session-create)))
    (benedict-chat-uninstall)
    (should-not benedict-queue-change-functions)
    (benedict-session-steer session "a")
    (should-not (benedict-chat-header-test--queue-badge))))

;;;; Model and effort

(ert-deftest benedict-chat-header-model-segment ()
  "The model segment names the model and switches it on click."
  (benedict-chat-header-test--with-chat (benedict-test-session nil)
    (let ((model (benedict-chat-header-test--find "\\`fake/fake-model\\'")))
      (should (equal "fake-model" model))
      (should (eq 'benedict-chat-switch-model (benedict-chat-header-test--binding model)))
      (let ((other (benedict-test-model :id "other-model")))
        (cl-letf (((symbol-function 'benedict-models-read) (lambda (&rest _) other)))
          (benedict-chat-header-test--click model)))
      (should (string-search "other-model" (benedict-test-header))))))

(ert-deftest benedict-chat-header-without-model ()
  "A session with no model omits the model and effort segments."
  (benedict-chat-header-test--with-chat (benedict-session-create :id "bare")
    (should (= 3 (length (benedict-test-header-segments))))
    (should (benedict-chat-header-test--context))))

(ert-deftest benedict-chat-header-effort-hidden-without-controls ()
  "Models without reasoning controls show no effort indicator."
  (benedict-chat-header-test--with-chat (benedict-test-session nil)
    (should-not (benedict-chat-header-test--effort))
    (should-not (string-match-p "[–○◔◑◕●☀]R" (benedict-test-header)))))

(ert-deftest benedict-chat-header-effort-levels-in-tty ()
  "Each reasoning level has its glyph and is redrawn as soon as it is set."
  (benedict-chat-header-test--with-chat (benedict-chat-header-test--reasoning-session)
    (should (equal "–R" (benedict-chat-header-test--effort)))
    (should (equal "Reasoning effort: provider-default (click to change)"
                   (benedict-chat-header-test--help (benedict-chat-header-test--effort))))
    (dolist (case '((provider-default "–R" benedict-chat-effort)
                    (none "–R" benedict-chat-effort)
                    (minimal "◔R" benedict-chat-effort)
                    (low "◔R" benedict-chat-effort)
                    (medium "◑R" benedict-chat-effort)
                    (high "◕R" benedict-chat-effort)
                    (xhigh "●R" benedict-chat-effort)
                    (max "☀R" benedict-chat-effort-max)))
      (benedict-chat-set-model-control 'reasoning (car case))
      (let ((effort (benedict-chat-header-test--effort)))
        (should (equal (cadr case) effort))
        (should (eq (nth 2 case) (benedict-chat-header-test--face effort)))
        (should (equal (format "Reasoning effort: %s (click to change)" (car case))
                       (benedict-chat-header-test--help effort)))))))

(ert-deftest benedict-chat-header-effort-click-asks-only-for-level ()
  "Clicking the effort indicator prompts once, for a reasoning level."
  (benedict-chat-header-test--with-chat (benedict-chat-header-test--reasoning-session)
    (let (offered)
      (cl-letf (((symbol-function 'completing-read)
                 (lambda (_prompt collection &rest _)
                   (push (all-completions "" collection) offered)
                   "high")))
        (benedict-chat-header-test--click (benedict-chat-header-test--effort)))
      (should (equal (list (mapcar #'symbol-name benedict-chat-header-test--levels))
                     offered))
      (should (equal '(:reasoning high) (benedict-models-controls session)))
      (should (equal "◕R" (benedict-chat-header-test--effort))))))

;;;; Context

(ert-deftest benedict-chat-header-context-glyphs-in-tty ()
  "The context glyph fills as usage approaches the window."
  (benedict-chat-header-test--with-chat (benedict-chat-header-test--window-session 1000)
    (dolist (case '((0 . "○C") (250 . "◔C") (500 . "◑C") (750 . "◕C")
                    (1000 . "●C") (4000 . "●C")))
      (benedict-chat-header-test--usage session :input (car case))
      (should (equal (cdr case) (benedict-chat-header-test--context))))))

(ert-deftest benedict-chat-header-context-threshold-faces ()
  "The context face follows the soft threshold and the 90% mark."
  (benedict-chat-header-test--with-chat (benedict-chat-header-test--window-session 1000)
    (dolist (case '((0.7 699 benedict-chat-context-ok)
                    (0.7 700 benedict-chat-context-warn)
                    (0.7 899 benedict-chat-context-warn)
                    (0.7 900 benedict-chat-context-high)
                    (300 299 benedict-chat-context-ok)
                    (300 300 benedict-chat-context-warn)))
      (let ((benedict-budget-soft-ratio (car case)))
        (benedict-chat-header-test--usage session :input (cadr case))
        (should (eq (nth 2 case) (benedict-chat-header-test--face
                                  (benedict-chat-header-test--context))))))))

(ert-deftest benedict-chat-header-context-tooltip ()
  "The context tooltip breaks down usage, totals, cost, and tool turns."
  (benedict-chat-header-test--with-chat (benedict-chat-header-test--window-session 100000)
    (let ((used (plist-get (benedict-budget-context-stats session) :used))
          (help (benedict-chat-header-test--help (benedict-chat-header-test--context))))
      (should (string-search (format "Context: %d / 100000 (0%%) (estimated)" used) help))
      (should-not (string-search "Last turn" help))
      (should-not (string-search "$" help)))
    (setf (benedict-model-cost (benedict-session-model session)) '(:input 1 :output 1))
    (benedict-chat-header-test--usage session :input 1000 :output 400)
    (benedict-chat-header-test--usage session :input 10000 :cache-read 5000 :output 1000)
    (let ((context (benedict-chat-header-test--context)))
      (should (equal '("Context: 16000 / 100000 (16%) (provider-reported)"
                       "Last turn: 10000 input, 5000 cache read, 1000 output"
                       "Session total: 11000 input, 5000 cache read, 1400 output"
                       "Estimated cost: $0.0124"
                       "Tool turns: 0/20")
                     (split-string (benedict-chat-header-test--help context) "\n")))
      (should (eq 'benedict-chat-compact (benedict-chat-header-test--binding context))))))

(ert-deftest benedict-chat-header-survives-unavailable-stats ()
  "Invalid budget settings or unreadable history leave the header usable."
  (benedict-chat-header-test--with-chat (benedict-test-session nil :id "sturdy")
    (let ((check (lambda ()
                   (benedict-chat-revert)
                   (should (string-search "sturdy" (benedict-test-header)))
                   (should (string-prefix-p
                            "Context unavailable"
                            (benedict-chat-header-test--help
                             (benedict-chat-header-test--context)))))))
      (let ((benedict-budget-soft-ratio 'half)) (funcall check))
      (cl-letf (((symbol-function 'benedict-budget-context-stats)
                 (lambda (_) (signal 'benedict-store-error '("gone")))))
        (funcall check)))))

(ert-deftest benedict-chat-header-follows-compaction ()
  "Compaction shows as working and its end redraws the smaller context."
  (benedict-chat-header-test--with-stored
      '(((:text "one") (:done :reason stop :usage (:input 50000 :output 0)))
        ((:text "two") (:done :reason stop :usage (:input 95000 :output 0)))
        ((:text "summary"))
        ((:text "never used")))
    (dolist (input '("first" "second"))
      (benedict-chat-send input)
      (benedict-test-drain))
    (should (equal "●C" (benedict-chat-header-test--context)))
    (should (eq 'benedict-chat-context-high
                (benedict-chat-header-test--face (benedict-chat-header-test--context))))
    (benedict-chat-header-test--click (benedict-chat-header-test--context))
    (should (benedict-compact-active-p session))
    (benedict-chat-header-test--should-work "Compacting history…")
    (benedict-test-drain)
    (should-not (benedict-compact-active-p session))
    (should (equal "Idle" (benedict-chat-header-test--help
                           (benedict-chat-header-test--status))))
    (let ((context (benedict-chat-header-test--context)))
      (should (equal "○C" context))
      (should (eq 'benedict-chat-context-ok (benedict-chat-header-test--face context)))
      (should (string-search "(estimated)" (benedict-chat-header-test--help context))))))

(ert-deftest benedict-chat-header-uninstall-stops-following-compaction ()
  "After uninstalling, compaction no longer redraws the header."
  (benedict-chat-header-test--with-stored
      '(((:text "one")) ((:text "two")) ((:text "summary")))
    (dolist (input '("first" "second"))
      (benedict-chat-send input)
      (benedict-test-drain))
    (benedict-chat-uninstall)
    (benedict-compact-start session #'ignore)
    (should (benedict-compact-active-p session))
    (should (equal "Idle" (benedict-chat-header-test--help
                           (benedict-chat-header-test--status))))
    (benedict-compact-cancel session)))

;;;; Graphical rendering

(defmacro benedict-chat-header-test--with-colors (colors &rest body)
  "Run BODY graphically with each (FACE COLOR) in COLORS applied."
  (declare (indent 1) (debug t))
  `(cl-letf (((symbol-function 'face-foreground)
              (lambda (face &rest _) (cadr (assq face ,colors)))))
     (benedict-chat-header-test--graphic ,@body)))

(defun benedict-chat-header-test--svg-data (segment)
  "Return the SVG source SEGMENT displays."
  (plist-get (cdr (benedict-chat-header-test--prop segment 'display)) :data))

(ert-deftest benedict-chat-header-status-svg-keeps-one-size ()
  "Graphical status icons differ by state but share one size."
  (benedict-chat-header-test--graphic
    (benedict-chat-header-test--with-chat (benedict-test-session '(((:text "ok"))))
      (let* ((size (lambda (svg) (list (dom-attr svg 'width) (dom-attr svg 'height))))
             (idle (benedict-chat-header-test--status))
             working stopped)
        (benedict-chat-send "go")
        (setq working (benedict-chat-header-test--status))
        (benedict-chat-header-test--click working)
        (benedict-test-drain)
        (setq stopped (benedict-chat-header-test--status))
        (should (= 3 (length (delete-dups
                              (mapcar #'benedict-chat-header-test--svg-data
                                      (list idle working stopped))))))
        (should (= 1 (length (delete-dups
                              (mapcar (lambda (s) (funcall size (benedict-chat-header-test--svg s)))
                                      (list idle working stopped))))))))))

(ert-deftest benedict-chat-header-effort-svg-lights-bars ()
  "Graphical effort bars light up with the level, in the accent color at max."
  (benedict-chat-header-test--with-colors
      '((benedict-chat-effort "#112233") (benedict-chat-effort-max "#aa00bb"))
    (benedict-chat-header-test--with-chat (benedict-chat-header-test--reasoning-session)
      (let* ((bars (lambda () (dom-by-tag (benedict-chat-header-test--svg
                                           (benedict-chat-header-test--effort))
                                          'rect)))
             (lit (lambda (color)
                    (seq-count (lambda (bar) (and (equal color (dom-attr bar 'fill))
                                                  (null (dom-attr bar 'fill-opacity))))
                               (funcall bars)))))
        (should (= 5 (length (funcall bars))))
        (dolist (bar (funcall bars))
          (should (equal "none" (dom-attr bar 'fill)))
          (should (dom-attr bar 'stroke)))
        (dolist (case '((none 0 "#112233") (minimal 1 "#112233") (low 2 "#112233")
                        (medium 3 "#112233") (high 4 "#112233") (xhigh 5 "#112233")
                        (max 5 "#aa00bb")))
          (benedict-chat-set-model-control 'reasoning (car case))
          (should (= 5 (length (funcall bars))))
          (should (= (cadr case) (funcall lit (nth 2 case)))))))))

(ert-deftest benedict-chat-header-context-svg-ring ()
  "The graphical ring grows with usage and takes the threshold color."
  (benedict-chat-header-test--with-colors
      '((benedict-chat-context-ok "#00aa00") (benedict-chat-context-warn "#aaaa00")
        (benedict-chat-context-high "#aa0000"))
    (benedict-chat-header-test--with-chat (benedict-chat-header-test--window-session 1000)
      (let (drawn)
        (dolist (case '((200 "#00aa00") (400 "#00aa00") (750 "#aaaa00") (950 "#aa0000")))
          (benedict-chat-header-test--usage session :input (car case))
          (let* ((context (benedict-chat-header-test--context))
                 (svg (benedict-chat-header-test--svg context))
                 (arc (car (dom-by-tag svg 'path))))
            (should (dom-by-tag svg 'circle))
            (should (equal (dom-attr svg 'width) (dom-attr svg 'height)))
            (should (equal (cadr case) (dom-attr arc 'stroke)))
            (should (eq 'benedict-chat-compact
                        (benedict-chat-header-test--binding context)))
            (push (dom-attr arc 'd) drawn)))
        (should (= 4 (length (delete-dups drawn))))))))

(ert-deftest benedict-chat-header-falls-back-without-svg ()
  "A graphical frame without SVG support uses the text glyphs."
  (cl-letf (((symbol-function 'display-graphic-p) (lambda (&rest _) t))
            ((symbol-function 'image-type-available-p) #'ignore))
    (benedict-chat-header-test--with-chat (benedict-chat-header-test--reasoning-session)
      (should (equal "–R" (benedict-chat-header-test--effort)))
      (dolist (segment (benedict-test-header-segments))
        (should-not (benedict-chat-header-test--prop segment 'display))))))

(provide 'benedict-chat-header-test)
;;; benedict-chat-header-test.el ends here
