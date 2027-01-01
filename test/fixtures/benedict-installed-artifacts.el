;;; benedict-installed-artifacts.el --- Fresh-process artifact controls -*- lexical-binding: t; -*-

;;; Code:

(require 'seq)

(let ((builtin-lisp (file-name-directory (locate-library "simple"))))
  (setq load-path
        (seq-filter (lambda (dir)
                      (and dir (or (file-equal-p dir builtin-lisp)
                                   (file-in-directory-p dir builtin-lisp))))
                    load-path)))

(require 'ert)
(require 'package)
(require 'treesit)
(load (expand-file-name "benedict-installed-coding.el" (file-name-directory load-file-name)) nil t)
(load (expand-file-name "benedict-installed-g2.el" (file-name-directory load-file-name)) nil t)

(setq user-emacs-directory (expand-file-name "emacs/" (getenv "HOME"))
      package-user-dir (expand-file-name "elpa/" user-emacs-directory)
      package-directory-list nil
      package-archives nil
      package-check-signature nil)
(package-initialize)

(defun benedict-installed-artifacts--header-text ()
  "Return this buffer's header text with its properties."
  ;; `format-mode-line' returns an empty string in batch Emacs.
  (if noninteractive
      (mapconcat (lambda (part) (if (stringp part) part " ")) header-line-format "")
    (format-mode-line header-line-format nil (selected-window) (current-buffer))))

(defun benedict-installed-artifacts--header-help ()
  "Return every tooltip in this buffer's header line."
  (let ((text (benedict-installed-artifacts--header-text)) (pos 0) help)
    (while (< pos (length text))
      (when-let* ((tip (get-text-property pos 'help-echo text))) (push tip help))
      (setq pos (next-single-property-change pos 'help-echo text (length text))))
    (string-join (nreverse help) "\n")))

(defun benedict-installed-artifacts--path (feature)
  "Assert that FEATURE was located and loaded from the local package directory."
  (let ((library-file (locate-library (symbol-name feature)))
        (loaded-file
         (car (seq-find (lambda (record) (member (cons 'provide feature) (cdr record)))
                        load-history))))
    (should library-file)
    (should (file-in-directory-p library-file package-user-dir))
    (should loaded-file)
    (should (file-equal-p library-file loaded-file))
    (message "Installed artifact %s: %s" feature (file-truename library-file))))

(defun benedict-installed-artifacts-kernel (artifact)
  "Install ARTIFACT alone and exercise its session constructor."
  (should-not (locate-library "benedict-core"))
  (package-install-file artifact)
  (require 'benedict-core)
  (dolist (symbol '(benedict-chat-revert benedict-chat-open-reference
                    benedict-chat-send benedict-chat-abort benedict-chat-compact
                    benedict-chat-retry benedict-chat-switch-model
                    benedict-chat-set-model-control benedict-chat-next-sibling
                    benedict-chat-previous-sibling benedict-chat-new-project-session
                    benedict-chat-resume-project-session benedict-chat-repair-workspace
                    benedict-chat-attach-region benedict-chat-attach-buffer
                    benedict-chat-attach-diagnostics benedict-chat-list-skills
                    benedict-chat-load-skill benedict-distro-new-session
                    benedict-distro-resume-session))
    (should-not (fboundp symbol)))
  (defun benedict-chat-new-project-session () (interactive) 'user-command)
  (should (eq (call-interactively #'benedict-chat-new-project-session) 'user-command))
  (let ((session (benedict-session-create :id "artifact")))
    (should (equal (benedict-session-id session) "artifact"))
    (should-not (benedict-session-path session)))
  (mapc #'benedict-installed-artifacts--path '(benedict benedict-core))
  (dolist (library '("benedict-http" "benedict-transport" "benedict-chat"
                     "benedict-ui" "benedict-distro" "vui"))
    (should-not (locate-library library))))

(defun benedict-installed-artifacts-store (artifacts)
  "Install ARTIFACTS alone and round-trip a session without the distro."
  (mapc #'package-install-file artifacts)
  (require 'benedict-store)
  (let* ((directory (make-temp-file "installed-store-" t))
         (session (benedict-store-new-session :directory directory :system-prompt "first"))
         (id (benedict-session-id session)))
    (unwind-protect
        (progn
          (benedict-session-note session "stored")
          (benedict-store-close-session session)
          (should (equal (mapcar (lambda (snapshot)
                                   (benedict-store-tip-session-id
                                    (car (benedict-store-snapshot-tips snapshot))))
                                 (benedict-store-list directory))
                         (list id)))
          (let ((resumed (benedict-store-resume-session id :directory directory
                                                         :system-prompt "second")))
            (should (equal (benedict-session-system-prompt resumed) "second"))
            (should (equal (mapcar #'benedict-entry-text (benedict-session-path resumed))
                           '("stored")))
            (benedict-store-close-session resumed))
          (mapc #'benedict-installed-artifacts--path '(benedict benedict-recovery benedict-store))
          (dolist (library '("benedict-workspace" "benedict-project" "benedict-distro"))
            (should-not (locate-library library))))
      (delete-directory directory t))))

(defun benedict-installed-artifacts-models (artifacts &optional headless)
  "Install ARTIFACTS and switch without workspace, via HEADLESS when non-nil."
  (mapc #'package-install-file artifacts)
  (require 'benedict-models)
  (when headless (require 'benedict-headless))
  (should-not (locate-library "benedict-workspace"))
  (should-not (featurep 'benedict-workspace))
  (let* ((old (benedict-model-create :id "old" :provider 'fixture :api 'fixture))
         (new (benedict-model-create :id "new" :provider 'fixture :api 'fixture))
         (session (benedict-session-create :model old)))
    (if headless
        (should (eq new (plist-get (benedict-headless-switch-model session new) :model)))
      (should (eq new (benedict-models-switch session new))))
    (should (eq new (benedict-session-model session)))
    (let ((note (car (last (benedict-session-path session)))))
      (should (equal (benedict-entry-meta-get note :benedict-model-switch)
                     '(:from "fixture/old" :to "fixture/new")))
      (should-not (benedict-entry-meta-get note :benedict-workspace))))
  (mapc #'benedict-installed-artifacts--path '(benedict benedict-retry benedict-models)))

(defun benedict-installed-artifacts-project (artifacts)
  "Install only ARTIFACTS and exercise project instructions and skills."
  (mapc #'package-install-file artifacts)
  (require 'benedict-project)
  (require 'benedict-skills)
  (mapc #'benedict-installed-artifacts--path '(benedict benedict-project benedict-skills))
  (should (file-equal-p (file-name-directory (locate-library "benedict-project"))
                        (file-name-directory (locate-library "benedict-skills"))))
  (dolist (library '("benedict-compact" "benedict-store" "benedict-recovery"))
    (should-not (locate-library library)))
  (should-not (package-installed-p 'benedict-skills))
  (let* ((root (file-name-as-directory default-directory))
         (user (expand-file-name "user-skills/" user-emacs-directory))
         (project-skill (expand-file-name ".agents/skills/shared/" root))
         (user-skill (expand-file-name "shared/" user))
         (nested (expand-file-name "src/code.el" root))
         (session (benedict-session-create)))
    (dolist (directory (list project-skill user-skill (file-name-directory nested)))
      (make-directory directory t))
    (dolist (item `((,(expand-file-name "AGENTS.md" root) . "root rule")
                    (,(expand-file-name "src/AGENTS.md" root) . "nested rule")
                    (,nested . "code")
                    (,(expand-file-name "SKILL.md" project-skill) . "---\ndescription: project\n---\nPROJECT")
                    (,(expand-file-name "SKILL.md" user-skill) . "---\ndescription: user\n---\nUSER")
                    (,(expand-file-name "reference.txt" project-skill) . "resource")))
      (write-region (cdr item) nil (car item) nil 'silent))
    (benedict-project-bind session root)
    (should-not (benedict-session-get session :benedict-recovery-journal))
    (let ((noncontext (benedict-session-note session "not context")))
      (should-not (memq noncontext (benedict-project--context-history session))))
    (benedict-project-attach-instructions session root)
    (should (equal (mapcar (lambda (record) (plist-get record :text))
                           (benedict-project-refresh-instructions session nested))
                   '("root rule" "nested rule")))
    (should (eq (plist-get (benedict-project-check-mutation session nested) :status)
                'instructions-changed))
    (benedict-skills-attach session root (list :user-directory user))
    (should (equal (benedict-skills-list session)
                   '((:name "shared" :description "project" :source project))))
    (let ((skill (benedict-skills-load session "shared")))
      (should (eq (benedict-skill-source skill) 'project))
      (should (string-match-p "PROJECT" (benedict-skill-body skill))))
    (let ((count (length (benedict-session-path session))))
      (benedict-skills-load session "shared")
      (benedict-project-refresh-instructions session nested)
      (should (= count (length (benedict-session-path session)))))
    (should (equal (benedict-skills-resource-path session "shared" "reference.txt")
                   (file-truename (expand-file-name "reference.txt" project-skill))))
    (should-error (benedict-skills-resource-path session "shared" "../escape")
                  :type 'benedict-skills-resource-error)
    (make-symbolic-link (expand-file-name "AGENTS.md" root)
                        (expand-file-name "escape" project-skill))
    (should-error (benedict-skills-resource-path session "shared" "escape")
                  :type 'benedict-skills-resource-error)
    (should (string-match-p "USER" (benedict-skill-body
                                    (benedict-skills-load session "shared" 'user))))
    (should-not (featurep 'benedict-compact))
    (should-not (featurep 'benedict-store))))

(defun benedict-installed-artifacts-install (vui-source artifacts)
  "Install VUI-SOURCE and local ARTIFACTS in dependency order."
  (should-not (locate-library "vui"))
  (should-not (locate-library "benedict-distro"))
  (package-install-file vui-source)
  (should (package-installed-p 'vui '(1 3 0)))
  (mapc #'package-install-file artifacts))

(defun benedict-installed-artifacts-autoload-chat (resume)
  "Start or RESUME a chat through installed package autoloads."
  (require 'benedict-core)
  (dolist (pair '((benedict-chat-new-project-session . "benedict-chat")
                  (benedict-chat-resume-project-session . "benedict-chat")
                  (benedict-distro-new-session . "benedict-distro")
                  (benedict-distro-resume-session . "benedict-distro")))
    (should (autoloadp (symbol-function (car pair))))
    (should (equal (nth 1 (symbol-function (car pair))) (cdr pair))))
  (should-not (featurep 'benedict-chat))
  (should-not (featurep 'benedict-distro))
  (should-not (locate-library "benedict-workspace"))
  (require 'benedict-fake)
  (let* ((model (benedict-provider-fake-model
                 (benedict-provider-fake-script '(((:text "autoload reply"))))
                 :id "autoload-model"))
         (id-file (expand-file-name "autoload-session-id" user-emacs-directory))
         (session (if resume
                      (benedict-chat-resume-project-session
                       (with-temp-buffer (insert-file-contents id-file) (buffer-string)) :model model)
                    (benedict-chat-new-project-session default-directory model))))
    (should (featurep 'benedict-chat))
    (should (featurep 'benedict-distro))
    (should-not (featurep 'benedict-workspace))
    (should-not (fboundp 'benedict-chat-repair-workspace))
    (should (buffer-live-p (benedict-chat-buffer-for-session session)))
    (if resume
        (should (equal (benedict-session-id session)
                       (with-temp-buffer (insert-file-contents id-file) (buffer-string))))
      (with-temp-file id-file (insert (benedict-session-id session))))
    (benedict-store-close-session session)))

(defun benedict-installed-artifacts--select-model ()
  "Load the separately installed fake provider and register a scripted model."
  (require 'benedict-distro)
  (require 'benedict-ui)
  (dolist (pair '((benedict-entry-start-functions . benedict-chat-on-entry-start)
                  (benedict-entry-update-functions . benedict-chat-on-entry-update)
                  (benedict-entry-end-functions . benedict-chat-on-entry-end)
                  (benedict-head-change-functions . benedict-chat-on-head-change)
                  (benedict-state-change-functions . benedict-chat-on-state-change)
                  (benedict-retry-pending-change-functions . benedict-chat-on-retry-pending-change)
                  (benedict-tool-start-functions . benedict-chat-on-tool-start)
                  (benedict-tool-end-functions . benedict-chat-on-tool-end)))
    (should-not (memq (cdr pair) (symbol-value (car pair)))))
  (should-not (benedict-provider-list))
  (should (package-installed-p 'benedict-fake))
  (should-not (featurep 'benedict-fake))
  (should-not (featurep 'benedict-provider-fake))
  (require 'benedict-fake)
  (should (equal (mapcar #'benedict-provider-id (benedict-provider-list)) '(fake)))
  (benedict-provider-fake-model
   (benedict-provider-fake-script
    '(((:type :start)
       (:type :block-start :index 0 :block-type text)
       (:type :block-delta :index 0 :delta "This is **installed")
       (:type :block-delta :index 0 :delta "-bold**.")
       (:type :block-end :index 0)
       (:type :done :reason stop))))
   :id "installed-artifacts"))

(defun benedict-installed-artifacts--send-and-check (session buffer prompt)
  "Send PROMPT through BUFFER for SESSION and check incremental rendering."
  (let* ((queue nil)
         (benedict-core-defer-function
          (lambda (thunk) (setq queue (append queue (list thunk))))))
    (with-current-buffer buffer (benedict-chat-send prompt))
    (let ((marker (with-current-buffer buffer
                    (goto-char (point-min))
                    (should (search-forward prompt nil t))
                    (copy-marker (match-beginning 0))))
          (steps 0))
      (while (and queue (< steps 100)
                  (not (with-current-buffer buffer
                         (string-search "This is **installed"
                                        (buffer-substring-no-properties marker (point-max))))))
        (funcall (pop queue))
        (cl-incf steps))
      (with-current-buffer buffer
        (let ((turn (buffer-substring-no-properties marker (point-max))))
          (should (string-search "This is **installed" turn))
          (should-not (string-search "This is **installed-bold**." turn))))
      (should-not (eq (benedict-session-state session) 'idle))
      (while (and queue (< steps 100))
        (funcall (pop queue))
        (cl-incf steps))
      (should-not queue)
      (should (eq (benedict-session-state session) 'idle))
      (should (eq 'stop (benedict-entry-meta-get
                         (car (last (benedict-session-path session))) :stop-reason)))
      (with-current-buffer buffer
        (should (string-search "This is **installed-bold**."
                               (buffer-substring-no-properties marker (point-max))))
        (should (string-search "assistant" (buffer-string)))
        (should (string-prefix-p "Idle" (benedict-installed-artifacts--header-help)))
        (should (equal prompt (buffer-substring-no-properties
                               marker (+ marker (length prompt))))))
      (set-marker marker nil))))

(defun benedict-installed-artifacts--approved-eval (session buffer root call-id)
  "Approve CALL-ID through BUFFER and check SESSION evaluates at ROOT."
  (let* ((script (benedict-provider-fake-script
                  `(((:tool-call eval-elisp (:form "default-directory") :id ,call-id))
                    ((:text "eval completed")))))
         (queue nil)
         (benedict-core-defer-function
          (lambda (thunk) (setq queue (append queue (list thunk)))))
         (default-directory temporary-file-directory)
         (previous-path (benedict-session-path session))
         (steps 0))
    (should-not (seq-some (lambda (entry)
                            (seq-some (lambda (result)
                                        (equal (plist-get result :id) call-id))
                                      (benedict-entry-tool-results entry)))
                          previous-path))
    (setcar (cdr (memq :script (benedict-model-meta (benedict-session-model session))))
            script)
    (with-current-buffer buffer (benedict-chat-send "Evaluate project directory"))
    (while (and queue (< steps 100))
      (funcall (pop queue))
      (cl-incf steps))
    (should-not queue)
    (should (eq (benedict-session-state session) 'tool-wait))
    (let (review)
      (with-current-buffer buffer
        (should (string-search "Tool: eval-elisp" (buffer-string)))
        (should (string-search "Session grant scope:" (buffer-string)))
        (goto-char (point-min))
        (should (search-forward "Review details" nil t))
        (cl-letf (((symbol-function 'pop-to-buffer)
                   (lambda (shown &rest _) (setq review (get-buffer shown)))))
          (button-activate (button-at (match-beginning 0)))))
      (should (buffer-live-p review))
      (with-current-buffer review
        (should (string-search "default-directory" (buffer-string)))
        (should (string-search "authority of the current Emacs image" (buffer-string))))
      (should (eq (benedict-session-state session) 'tool-wait))
      (with-current-buffer buffer
        (goto-char (point-min))
        (should (search-forward "Approve once" nil t))
        (button-activate (button-at (match-beginning 0))))
      (should-not (buffer-live-p review)))
    (while (and queue (< steps 200))
      (funcall (pop queue))
      (cl-incf steps))
    (should-not queue)
    (should (eq (benedict-session-state session) 'idle))
    (let* ((requests (benedict-provider-fake-requests script))
           (request (car (last requests)))
           (results (apply #'append
                           (mapcar #'benedict-entry-tool-results
                                   (plist-get request :entries)))))
      (should (seq-some (lambda (result)
                          (and (equal (plist-get result :id) call-id)
                               (eq (plist-get result :name) 'eval-elisp)
                               (not (plist-get result :error-p))
                               (equal (plist-get result :content) (prin1-to-string root))))
                        results)))
    (with-current-buffer buffer
      (should (string-search "→ eval-elisp" (buffer-string)))
      (should (string-search "eval completed" (buffer-string))))))

(defun benedict-installed-artifacts--restricted-and-prompts (model root)
  "Check MODEL and ROOT with local profiles and explicit prompt choices."
  (dolist (prompt '("explicit instructions" nil))
    (let* ((workspace (benedict-distro-new-session
                       :directory root :model model :configure (lambda (s)
                         (benedict-distro-coding s)
                         (setf (cl-struct-slot-value 'benedict-session 'tool-selection s) '(describe)))
                       :system-prompt prompt))
           (session workspace)
           (buffer (benedict-chat-for-session session))
           (script (benedict-provider-fake-script '(((:text "restricted")))))
           (queue nil)
           (benedict-core-defer-function
            (lambda (thunk) (setq queue (append queue (list thunk)))))
           (steps 0))
      (should (equal (benedict-session-system-prompt session) prompt))
      (setcar (cdr (memq :script (benedict-model-meta model))) script)
      (with-current-buffer buffer (benedict-chat-send "Restricted prompt"))
      (while (and queue (< steps 100))
        (funcall (pop queue))
        (cl-incf steps))
      (should-not queue)
      (let* ((request (benedict-provider-fake-last-request script))
             (tool-ids (mapcar #'benedict-tool-id (plist-get request :tools))))
        (should (memq 'describe tool-ids))
        (should-not (memq 'eval-elisp tool-ids))
        (should (equal (plist-get request :system-prompt) prompt)))
      (should-not (benedict-session-get session :benedict-eval-context))
      (benedict-store-close-session workspace)
      (let* ((resumed (benedict-chat-resume-project-session
                       (benedict-session-id session) :model model :system-prompt prompt
                       :configure (lambda (s) (benedict-distro-coding s)
                                    (setf (cl-struct-slot-value 'benedict-session 'tool-selection s) '(describe)))))
             (restored resumed))
        (should (equal (benedict-session-system-prompt restored) prompt))
        (should-not (benedict-session-get restored :benedict-eval-context))
        (setcar (cdr (memq :script (benedict-model-meta model)))
                (setq script (benedict-provider-fake-script '(((:text "restricted again"))))))
        (with-current-buffer (benedict-chat-buffer-for-session restored)
          (benedict-chat-send "Restricted resume"))
        (while (and queue (< steps 200))
          (funcall (pop queue))
          (cl-incf steps))
        (should-not queue)
        (let* ((request (benedict-provider-fake-last-request script))
               (tool-ids (mapcar #'benedict-tool-id (plist-get request :tools))))
          (should (memq 'describe tool-ids))
          (should-not (memq 'eval-elisp tool-ids))
          (should (equal (plist-get request :system-prompt) prompt)))
        (benedict-store-close-session resumed)))))

(defvar benedict-installed-artifacts--queue nil
  "Deferred work for the installed HTTP retry test.")

(defun benedict-installed-artifacts--drain ()
  "Run deferred thunks to quiescence."
  (let ((steps 0))
    (while (and benedict-installed-artifacts--queue (< steps 200))
      (funcall (pop benedict-installed-artifacts--queue))
      (cl-incf steps))
    (should-not benedict-installed-artifacts--queue)))

(defun benedict-installed-artifacts--http-result (call status body)
  "Deliver STATUS and BODY through the captured HTTP process CALL."
  (let ((config (with-temp-buffer
                  (insert-file-contents (nth 2 (plist-get call :command)))
                  (buffer-string))))
    (should (string-match "--dump-header \"\\([^\"]+\\)\"" config))
    (with-temp-file (match-string 1 config)
      (insert (format "HTTP/1.1 %d test\r\nRetry-After: 7\r\n\r\n" status))))
  (funcall (plist-get call :filter) 'installed-process body)
  (funcall (plist-get call :sentinel) 'installed-process "finished"))

(defvar benedict-installed-artifacts--calls nil
  "Captured HTTP process calls for retry scenarios.")
(defvar benedict-installed-artifacts--timers nil
  "Captured timers for retry scenarios.")
(defvar benedict-installed-artifacts--cancelled nil
  "Cancelled timers for retry scenarios.")

(defun benedict-installed-artifacts--retry-header (buffer)
  "Return the tooltips of BUFFER's header line."
  (with-current-buffer buffer (benedict-installed-artifacts--header-help)))

(defun benedict-installed-artifacts--retry-failure (session buffer status)
  "Submit through BUFFER and deliver STATUS to SESSION."
  (with-current-buffer buffer (benedict-chat-send "Try the gateway"))
  (benedict-installed-artifacts--drain)
  (should (= (length benedict-installed-artifacts--calls) 1))
  (benedict-installed-artifacts--http-result
   (car benedict-installed-artifacts--calls) status
   "{\"error\":{\"message\":\"gateway failure\"}}")
  (benedict-installed-artifacts--drain)
  (should (eq (benedict-session-state session) 'idle))
  (should (eq (benedict-entry-meta-get
               (car (last (benedict-session-path session))) :stop-reason) 'error))
  (with-current-buffer buffer
    (should (string-search "gateway failure" (buffer-string)))))

(defun benedict-installed-artifacts--retry-success (workspace)
  "Check that a retry in WORKSPACE is visible and then completes."
  (let* ((session workspace)
         (buffer (benedict-chat-buffer-for-session session)))
    (benedict-installed-artifacts--retry-failure session buffer 429)
    (should (benedict-retry-pending-p session))
    (should (string-search "Retry pending" (benedict-installed-artifacts--retry-header buffer)))
    (should (= (length benedict-installed-artifacts--timers) 1))
    (should (= (plist-get (car benedict-installed-artifacts--timers) :delay) 7))
    (funcall (plist-get (car benedict-installed-artifacts--timers) :callback))
    (benedict-installed-artifacts--drain)
    (should (= (length benedict-installed-artifacts--calls) 2))
    (benedict-installed-artifacts--http-result
     (car benedict-installed-artifacts--calls) 200
     (concat "event: response.output_item.added\ndata: {\"output_index\":0,\"item\":{\"type\":\"message\"}}\n\n"
             "event: response.output_text.delta\ndata: {\"output_index\":0,\"delta\":\"retry succeeded\"}\n\n"
             "event: response.output_item.done\ndata: {\"output_index\":0,\"item\":{\"type\":\"message\"}}\n\n"
             "event: response.completed\ndata: {\"response\":{}}\n\n"))
    (benedict-installed-artifacts--drain)
    (let ((assistants (seq-filter #'benedict-entry-assistant-p
                                  (benedict-session-path session))))
      (should (= (length assistants) 2))
      (should (eq (benedict-entry-meta-get (car assistants) :stop-reason) 'error))
      (should (equal (benedict-entry-text (cadr assistants)) "retry succeeded")))
    (with-current-buffer buffer
      (should (string-search "gateway failure" (buffer-string)))
      (should (string-search "retry succeeded" (buffer-string))))
    (should-not (benedict-retry-pending-p session))
    (should-not (string-search "Retry pending" (benedict-installed-artifacts--retry-header buffer)))))

(defun benedict-installed-artifacts--retry-unauthorized (workspace)
  "Check WORKSPACE does not retry an authentication failure."
  (let ((session workspace)
        (buffer (benedict-chat-buffer-for-session workspace)))
    (benedict-installed-artifacts--retry-failure session buffer 401)
    (should-not (benedict-retry-pending-p session))
    (should-not benedict-installed-artifacts--timers)
    (should-not (string-search "Retry pending" (benedict-installed-artifacts--retry-header buffer)))
    (should (= (length benedict-installed-artifacts--calls) 1))))

(defun benedict-installed-artifacts--retry-abort (workspace)
  "Check chat abort cancels WORKSPACE's pending retry."
  (let ((session workspace)
        (buffer (benedict-chat-buffer-for-session workspace)))
    (benedict-installed-artifacts--retry-failure session buffer 429)
    (should (benedict-retry-pending-p session))
    (let ((timer (car benedict-installed-artifacts--timers))
          (pending-header (benedict-installed-artifacts--retry-header buffer)))
      (with-current-buffer buffer (call-interactively #'benedict-chat-abort))
      (should-not (benedict-retry-pending-p session))
      (should (memq timer benedict-installed-artifacts--cancelled))
      (should (string-search "Retry pending" pending-header))
      (should-not (string-search "Retry pending" (benedict-installed-artifacts--retry-header buffer)))
      (funcall (plist-get timer :callback))
      (benedict-installed-artifacts--drain)
      (should (= (length benedict-installed-artifacts--calls) 1)))))

(defun benedict-installed-artifacts--retry-close (workspace)
  "Check closing WORKSPACE cancels its pending retry."
  (let ((session workspace)
        (buffer (benedict-chat-buffer-for-session workspace)))
    (benedict-installed-artifacts--retry-failure session buffer 429)
    (should (benedict-retry-pending-p session))
    (let ((timer (car benedict-installed-artifacts--timers)))
      (benedict-store-close-session workspace)
      (should-not (benedict-retry-pending-p session))
      (should (memq timer benedict-installed-artifacts--cancelled))
      (should-not (string-search "Retry pending" (benedict-installed-artifacts--retry-header buffer)))
      (funcall (plist-get timer :callback))
      (benedict-installed-artifacts--drain)
      (should (= (length benedict-installed-artifacts--calls) 1)))))

(defun benedict-installed-artifacts--retry-case (scenario)
  "Run installed SCENARIO after both create and resume, without network access."
  (let* ((process-environment (copy-sequence process-environment))
         (model (benedict-model-create :id "offline/model" :name "Offline"
                                       :provider 'vercel-ai-gateway
                                       :api 'openai-responses))
         (benedict-http-timeout nil))
    (setenv "AI_GATEWAY_API_KEY" "offline-test-key")
    (cl-letf (((symbol-function 'benedict-provider-vercel--catalog)
               (lambda (&optional _) (list model)))
              ((symbol-function 'benedict-http-request-sync)
               (lambda (&rest _) (error "Unexpected network request"))))
      (dolist (mode '(create resume))
        (benedict-retry-http-uninstall)
        (let* ((workspace (benedict-chat-new-project-session default-directory model))
               (session workspace))
          (when (eq mode 'resume)
            (benedict-store-close-session workspace)
            (benedict-retry-http-uninstall)
            (setq workspace (benedict-chat-resume-project-session
                             (benedict-session-id session) :model model))
            (setq session workspace))
          (let ((benedict-installed-artifacts--queue nil)
                (benedict-core-defer-function
                 (lambda (thunk)
                   (setq benedict-installed-artifacts--queue
                         (append benedict-installed-artifacts--queue (list thunk)))))
                (benedict-installed-artifacts--calls nil)
                (benedict-installed-artifacts--timers nil)
                (benedict-installed-artifacts--cancelled nil))
            (cl-letf (((symbol-function 'benedict-http-available-p) (lambda () t))
                      ((symbol-function 'make-process)
                       (lambda (&rest args) (push args benedict-installed-artifacts--calls)
                         'installed-process))
                      ((symbol-function 'process-send-string) #'ignore)
                      ((symbol-function 'process-live-p) (lambda (_) nil))
                      ((symbol-function 'process-status) (lambda (_) 'exit))
                      ((symbol-function 'process-exit-status) (lambda (_) 0))
                      ((symbol-function 'run-at-time)
                       (lambda (delay _repeat callback &rest _)
                         (let ((timer (list :delay delay :callback callback)))
                           (push timer benedict-installed-artifacts--timers) timer)))
                      ((symbol-function 'cancel-timer)
                       (lambda (timer) (push timer benedict-installed-artifacts--cancelled))))
              (unwind-protect (funcall scenario workspace)
                (benedict-store-close-session workspace)
                (benedict-retry-http-uninstall)))))))))

(ert-deftest benedict-installed-artifacts-http-retry-success ()
  (benedict-installed-artifacts--retry-case #'benedict-installed-artifacts--retry-success))
(ert-deftest benedict-installed-artifacts-http-retry-unauthorized ()
  (benedict-installed-artifacts--retry-case #'benedict-installed-artifacts--retry-unauthorized))
(ert-deftest benedict-installed-artifacts-http-retry-abort ()
  (benedict-installed-artifacts--retry-case #'benedict-installed-artifacts--retry-abort))
(ert-deftest benedict-installed-artifacts-http-retry-close ()
  (benedict-installed-artifacts--retry-case #'benedict-installed-artifacts--retry-close))

(defun benedict-installed-artifacts-http-retry ()
  "Run installed gateway retry scenarios as isolated ERT tests."
  (require 'benedict-distro)
  (require 'benedict-vercel)
  (ert-run-tests-batch-and-exit "^benedict-installed-artifacts-http-retry-"))

(defconst benedict-installed-artifacts--coding-tools
  '(artifact-read describe edit-file list-skills load-skill process-cancel
    process-inspect process-start process-wait read-file read-skill-resource
    search write-file))

(defun benedict-installed-artifacts--profile-request (workspace model kind prompt)
  "Check the outgoing request for WORKSPACE, MODEL, KIND and PROMPT."
  (let* ((session workspace)
         (buffer (benedict-chat-for-session session))
         (script (benedict-provider-fake-script '(((:text "profile checked")))))
         (benedict-installed-artifacts--queue nil)
         (benedict-core-defer-function
          (lambda (thunk)
            (setq benedict-installed-artifacts--queue
                  (append benedict-installed-artifacts--queue (list thunk))))))
    (setcar (cdr (memq :script (benedict-model-meta model))) script)
    (with-current-buffer buffer (benedict-chat-send "Check profile"))
    (benedict-installed-artifacts--drain)
    (let* ((request (benedict-provider-fake-last-request script))
           (ids (sort (mapcar #'benedict-tool-id (plist-get request :tools))
                      (lambda (a b) (string< (symbol-name a) (symbol-name b)))))
           (actual-prompt (plist-get request :system-prompt)))
      (unless (eq prompt 'default)
        (should (equal actual-prompt (benedict-session-system-prompt session))))
      (should (equal ids (sort (append benedict-installed-artifacts--coding-tools
                                       (when (eq kind 'eval) '(eval-elisp)))
                               (lambda (a b) (string< (symbol-name a) (symbol-name b))))))
      (should-not (memq 'unrelated-fixture ids))
      (let ((start (benedict-tool-description
                    (seq-find (lambda (tool) (eq (benedict-tool-id tool) 'process-start))
                              (plist-get request :tools)))))
        (dolist (term '("process-wait" "process-inspect"))
          (should (string-search term start))))
      (dolist (id '(edit-file write-file))
        (let ((description (benedict-tool-description
                            (seq-find (lambda (tool) (eq (benedict-tool-id tool) id))
                                      (plist-get request :tools)))))
          (dolist (term '("stale" "read" "reconsider"))
            (should (string-search term description)))))
      (if (eq prompt 'default)
          (progn
            (should (stringp actual-prompt))
            (dolist (term '("benedict" "emacs" "working directory" "model" "platform"
                            "inspect" "code" "rules" "preserve" "user edits" "tools" "verif" "unverified"))
              (should (string-match-p (regexp-quote term) (downcase actual-prompt)))))
        (should (equal actual-prompt prompt))))))

(defun benedict-installed-artifacts--profile-cases (model resume)
  "Exercise installed profiles with MODEL; RESUME restores saved sessions."
  (benedict-tool-register
   (benedict-tool-create :id 'unrelated-fixture :description "Unrelated"
                         :parameters nil :sync t :handler #'ignore))
  (let* ((file (expand-file-name "profile-cases" user-emacs-directory))
         (cases '((distro default) (chat default) (eval default)
                  (distro "replacement instructions") (distro nil)))
         (ids (when resume (with-temp-buffer (insert-file-contents file) (read (current-buffer)))))
         saved)
    (dolist (case cases)
      (let* ((kind (car case)) (prompt (cadr case))
             (record (when resume (pop ids)))
             (workspace
              (if resume
                  (apply #'benedict-chat-resume-project-session (car record)
                         :model model
                         (unless (eq prompt 'default) (list :system-prompt prompt)))
                (pcase kind
                  ('chat (benedict-chat-new-project-session default-directory model))
                  ('eval (benedict-distro-new-session :directory default-directory
                                                      :model model :configure 'coding-with-eval))
                  (_ (if (eq prompt 'default)
                         (benedict-distro-new-session :directory default-directory :model model)
                       (benedict-distro-new-session :directory default-directory :model model
                                                  :system-prompt prompt))))))
             (session workspace))
        (when resume
          (should (equal (benedict-session-system-prompt session) (cdr record))))
        (push (cons (benedict-session-id session) (benedict-session-system-prompt session)) saved)
        (benedict-installed-artifacts--profile-request workspace model (if resume 'distro kind) prompt)
        (when (and (eq kind 'eval) (not resume))
          (let ((context (benedict-session-get session :benedict-eval-context)))
            (should context)
            (should (eq workspace (benedict-chat-resume-project-session
                                   (benedict-session-id session))))
            (should (eq context (benedict-session-get session :benedict-eval-context))))
          (benedict-installed-artifacts--approved-eval
           session (benedict-chat-for-session session) (benedict-session-get workspace :benedict-project-root)
           (if resume "profile-resumed-eval" "profile-created-eval")))
        (benedict-store-close-session workspace)))
    (unless resume (with-temp-file file (prin1 (nreverse saved) (current-buffer))))))

(defun benedict-installed-artifacts--failed-process (model)
  "Inspect a real failed process through an installed default chat with MODEL."
  (let* ((workspace (benedict-chat-new-project-session default-directory model))
         (session workspace)
         (buffer (benedict-chat-buffer-for-session session))
         (root (benedict-session-get workspace :benedict-project-root))
         (gate (expand-file-name "release-job" root))
         (command (concat "while [ ! -f " (shell-quote-argument gate)
                          " ]; do sleep 0.05; done; "
                          "printf PRIVATE-COMMAND; head -c 40000 /dev/zero | tr '\\000' x; "
                          "printf END-OF-FAILURE; exit 17"))
         (script (benedict-provider-fake-script
                  `(((:tool-call process-start (:cwd ,root :shell ,command :yield_ms 0)))
                    ((:text "Started.")))))
         (benedict-installed-artifacts--queue nil)
         (benedict-core-defer-function
          (lambda (thunk)
            (setq benedict-installed-artifacts--queue
                  (append benedict-installed-artifacts--queue (list thunk)))))
         (original-make-process (symbol-function 'make-process))
         (launches 0))
    (unwind-protect
        (cl-letf (((symbol-function 'make-process)
                   (lambda (&rest args)
                     (cl-incf launches)
                     (apply original-make-process args))))
          (setcar (cdr (memq :script (benedict-model-meta model))) script)
          (with-current-buffer buffer
            (should (string-search root (benedict-installed-artifacts--header-help)))
            (should (string-search (benedict-model-id model) (benedict-installed-artifacts--header-text)))
            (benedict-chat-send "Run the command"))
          (benedict-installed-artifacts--drain)
          (with-current-buffer buffer
            (should (string-search "⚠ 1" (benedict-installed-artifacts--header-text)))
            (should-not (string-search "PRIVATE-COMMAND" (buffer-string)))
            (goto-char (point-min))
            (should (search-forward "Approve once" nil t))
            (button-activate (button-at (match-beginning 0))))
          (benedict-installed-coding--wait session)
          (should (= launches 1))
          (let* ((result (seq-find (lambda (block) (eq (plist-get block :name) 'process-start))
                                   (apply #'append (mapcar #'benedict-entry-tool-results
                                                           (benedict-session-path session)))))
                 (job (plist-get (car (read-from-string (plist-get result :content))) :job-id)))
            (should (stringp job))
            (should (eq (plist-get (benedict-process-inspect session job) :status) 'running))
            (setq script (benedict-provider-fake-script
                          `(((:tool-call process-wait (:job_id ,job)))
                            ((:text "Finished.")))))
            (setcar (cdr (memq :script (benedict-model-meta model))) script)
            (with-current-buffer buffer (benedict-chat-send "Wait for the job"))
            (benedict-installed-artifacts--drain)
            (with-current-buffer buffer
              (should (string-search (concat "Running process-wait " job)
                                     (benedict-installed-artifacts--header-help)))
              (should-not (string-search "PRIVATE-COMMAND" (buffer-string))))
            (with-temp-file gate (insert "go"))
            (let ((steps 0))
              (while (and (< steps 200) (not (eq (benedict-session-state session) 'idle)))
                (accept-process-output nil 0.05)
                (benedict-installed-artifacts--drain)
                (cl-incf steps)))
            (should (eq (benedict-session-state session) 'idle))
            (let* ((result (seq-find (lambda (block) (eq (plist-get block :name) 'process-wait))
                                     (apply #'append (mapcar #'benedict-entry-tool-results
                                                             (benedict-session-path session)))))
                   (value (car (read-from-string (plist-get result :content))))
                   (stdout (plist-get value :stdout)))
              (should (= (plist-get value :exit-status) 17))
              (should (plist-get value :stdout-truncated))
              (should (string-suffix-p "END-OF-FAILURE" stdout))
              (should-not (string-search "PRIVATE-COMMAND" stdout))
              (should-not (plist-member value :stdout-artifact))
              (should-not (plist-member value :stderr-artifact)))
            (with-current-buffer buffer
              (should (string-search "exit 17" (buffer-string)))
              (should-not (string-search "END-OF-FAILURE" (buffer-string)))
              (goto-char (point-min))
              (should (search-forward "✗ process-wait" nil t))
              (let ((vui-render-delay nil)) (should (vui-activate (match-beginning 0))))
              (should (string-search "exit 17" (buffer-string)))
              (should (string-search "stdout (tail truncated)" (buffer-string)))
              (should-not (string-search ":exit-status" (buffer-string)))
              (should (string-search "END-OF-FAILURE" (buffer-string)))
              (should-not (string-search "View full stdout" (buffer-string)))
              (should-not (string-search "View full stderr" (buffer-string))))
            (should (= launches 1))))
      (benedict-store-close-session workspace)
      (when (file-exists-p gate) (delete-file gate)))))

(defun benedict-installed-artifacts--navigation (session buffer model root)
  "Follow a streamed reference in installed SESSION and BUFFER at ROOT using MODEL."
  (let* ((target (expand-file-name "installed-nav.el" root))
         (script (benedict-provider-fake-script
                  '(((:type :start)
                     (:type :block-start :index 0 :block-type text)
                     (:type :block-delta :index 0 :delta "See installed-")
                     (:type :block-delta :index 0 :delta "nav.el:2")
                     (:type :block-end :index 0)
                     (:type :done :reason stop)))))
         (queue nil)
         (benedict-core-defer-function
          (lambda (thunk) (setq queue (append queue (list thunk)))))
         (steps 0))
    (with-temp-file target (insert "first\nsecond\n"))
    (setcar (cdr (memq :script (benedict-model-meta model))) script)
    (with-current-buffer buffer
      (setq default-directory temporary-file-directory)
      (benedict-chat-send "Find the file"))
    (while (and queue (< steps 100))
      (funcall (pop queue))
      (cl-incf steps))
    (should-not queue)
    (should (eq (benedict-session-state session) 'idle))
    (should-not (get-file-buffer target))
    (unwind-protect
        (save-window-excursion
          (switch-to-buffer buffer)
          (dolist (redraw '(nil t))
            (when redraw (benedict-chat-revert))
            (goto-char (point-min))
            (should (search-forward "installed-nav.el:2" nil t))
            (backward-char 1)
            (call-interactively (key-binding (kbd "C-c C-o")))
            (should (file-equal-p buffer-file-name target))
            (should (= (line-number-at-pos) 2))
            (switch-to-buffer buffer)))
      (when-let ((visited (get-file-buffer target))) (kill-buffer visited)))))

(defun benedict-installed-artifacts--budget-configure (session)
  "Configure SESSION with the installed budget test tool."
  (benedict-distro-coding session)
  (setf (cl-struct-slot-value 'benedict-session 'tool-selection session)
        '(installed-budget-tool)))

(defun benedict-installed-artifacts-budget ()
  "Exercise the installed distro's budget through chat, then resume headlessly."
  (let* ((model (benedict-installed-artifacts--select-model))
         (benedict-budget-tool-turn-limit 1)
         (script (benedict-provider-fake-script
                  '(((:tool-call installed-budget-tool nil)) ((:text "continued")))))
         (queue nil)
         (benedict-core-defer-function
          (lambda (thunk) (setq queue (append queue (list thunk)))))
         workspace)
    (setcar (cdr (memq :script (benedict-model-meta model))) script)
    (benedict-deftool installed-budget-tool :parameters nil :sync t
      :handler (lambda (_) (benedict-tool-result :content "ok")))
    (setq workspace (benedict-distro-new-session
                     :directory default-directory :model model :configure #'benedict-installed-artifacts--budget-configure))
    (let* ((session workspace)
           (id (benedict-session-id session))
           (buffer (benedict-chat-for-session session)))
      (with-current-buffer buffer (benedict-chat-send "go"))
      (let ((steps 0))
        (while (and queue (< steps 200)) (funcall (pop queue)) (cl-incf steps))
        (should-not queue))
      (should (= 1 (length (benedict-provider-fake-requests script))))
      (with-current-buffer buffer
        (goto-char (point-min))
        (should (search-forward "Deny" nil t))
        (button-activate (button-at (match-beginning 0))))
      (let ((steps 0))
        (while (and queue (< steps 200)) (funcall (pop queue)) (cl-incf steps))
        (should-not queue))
      (with-current-buffer buffer
        (should (string-match-p "Stopped: tool turn limit.*submit new user input" (benedict-installed-artifacts--header-help))))
      (benedict-store-close-session workspace)
      (setq workspace (benedict-distro-resume-session id :model model :configure #'benedict-installed-artifacts--budget-configure))
      (setq session workspace)
      (let ((collect (benedict-headless-run session nil)))
        (let ((steps 0))
          (while (and queue (< steps 200)) (funcall (pop queue)) (cl-incf steps))
          (should-not queue))
        (should (= 1 (length (benedict-provider-fake-requests script))))
        (should (string-match-p "submit new user input" (funcall collect))))
      (benedict-session-submit session "continue")
      (let ((steps 0))
        (while (and queue (< steps 200)) (funcall (pop queue)) (cl-incf steps))
        (should-not queue))
      (should (= 2 (length (benedict-provider-fake-requests script))))
      (benedict-store-close-session workspace))
    (let* ((benedict-budget-output-reserve 10)
           (blocked-script (benedict-provider-fake-script '(((:text "unexpected")))))
           (small (benedict-provider-fake-model blocked-script :id "installed-small"
                                               :context-window 100))
           (blocked (benedict-distro-new-session
                     :directory default-directory :model small :configure #'benedict-installed-artifacts--budget-configure))
           (session blocked)
           (buffer (benedict-chat-for-session session)))
      (with-current-buffer buffer (benedict-chat-send (make-string 500 ?x)))
      (let ((steps 0))
        (while (and queue (< steps 200)) (funcall (pop queue)) (cl-incf steps))
        (should-not queue))
      (should-not (benedict-provider-fake-requests blocked-script))
      (with-current-buffer buffer
        (goto-char (point-min))
        (should (search-forward "Context estimate:" nil t))
        (should (search-forward "fresh session" nil t)))
      (should (eq 'benedict-budget-context-exhausted
                  (car (benedict-session-last-error session))))
      (should-not (benedict-retry-pending-p session))
      (benedict-store-close-session blocked))
    (let* ((benedict-budget-output-reserve 10)
           (quiet-script (benedict-provider-fake-script
                          '(((:text "first reply") (:done :reason stop :usage (:input 12 :output 3)))
                            ((:text "second reply") (:done :reason stop :usage (:input 20 :output 4)))
                            ((:text "third reply"))
                            ((:text "fourth reply")))))
           (large (benedict-provider-fake-model quiet-script :id "installed-large"
                                                :context-window 1000000))
           (quiet (benedict-distro-new-session
                   :directory default-directory :model large :configure #'benedict-installed-artifacts--budget-configure))
           (session quiet)
           (buffer (benedict-chat-for-session session)))
      (dolist (input '("first" "second"))
        (with-current-buffer buffer (benedict-chat-send input))
        (let ((steps 0))
          (while (and queue (< steps 200)) (funcall (pop queue)) (cl-incf steps))
          (should-not queue)))
      (should (= 2 (length (benedict-provider-fake-requests quiet-script))))
      (should (benedict-budget-session-estimate session))
      (should-not (seq-some (lambda (entry)
                              (string-match-p "Context estimate:" (benedict-entry-text entry)))
                            (benedict-session-path session)))
      (dolist (request (benedict-provider-fake-requests quiet-script))
        (should-not (seq-some (lambda (entry)
                                (string-match-p "Context estimate:" (benedict-entry-text entry)))
                              (plist-get request :entries))))
      (with-current-buffer buffer
        (should-not (string-match-p "Context estimate:" (buffer-string)))
        (should (string-match-p "Last turn: 20 input, 0 cache read, 4 output" (benedict-installed-artifacts--header-help))))
      (let ((benedict-budget-soft-ratio 0.000001))
        (dolist (input '("third" "fourth"))
          (with-current-buffer buffer (benedict-chat-send input))
          (let ((steps 0))
            (while (and queue (< steps 200)) (funcall (pop queue)) (cl-incf steps))
            (should-not queue))))
      (should (= 4 (length (benedict-provider-fake-requests quiet-script))))
      (should (= 1 (seq-count (lambda (entry)
                                (string-match-p "warning:" (benedict-entry-text entry)))
                              (benedict-session-path session))))
      (with-current-buffer buffer
        (should (string-match-p "warning:.*fresh session" (buffer-string))))
      (benedict-store-close-session quiet))
    (benedict-installed-artifacts--path 'benedict-budget)))

(defun benedict-installed-artifacts--compact-setup (turns)
  "Register the small model and tool profile with scripted TURNS."
  (let* ((script (benedict-provider-fake-script turns))
         (model (benedict-provider-fake-model script :id "installed-compact-small"
                                              :context-window 5000)))
    (benedict-deftool installed-compact-tool :parameters nil :sync t
      :handler (lambda (_) (benedict-tool-result :content "compact tool result")))
    (cons model script)))

(defun benedict-installed-artifacts--branch-record (entries)
  "Return stable IDs, roles and contents from ENTRIES."
  (mapcar (lambda (entry)
            (list (benedict-entry-id entry) (benedict-entry-role entry)
                  (benedict-entry-content entry)))
          entries))

(defun benedict-installed-artifacts-compact-start ()
  "Switch an installed chat to a smaller model and compact its history."
  (benedict-installed-artifacts--select-model)
  (let* ((root default-directory)
         (skill-dir (expand-file-name ".agents/skills/installed-helper" root))
         (big-script (benedict-provider-fake-script
                      '(((:text "old response one")) ((:text "old response two"))
                        ((:tool-call installed-compact-tool nil :id "installed-pair"))
                        ((:text "recent tool response")))))
         (big (benedict-provider-fake-model big-script :id "installed-compact-big"
                                            :context-window 20000))
         (small-and-script (benedict-installed-artifacts--compact-setup
                            '(((:text "cancelled summary")) ((:text "FIXTURE SUMMARY")))))
         (small (car small-and-script))
         (script (cdr small-and-script))
         (benedict-budget-output-reserve 100)
         (benedict-compact-preserve-entries 6)
         (benedict-installed-artifacts--queue nil)
         (benedict-core-defer-function
          (lambda (thunk) (setq benedict-installed-artifacts--queue
                                (append benedict-installed-artifacts--queue (list thunk))))))
    (with-temp-file (expand-file-name "AGENTS.md" root) (insert "INSTALLED PROJECT RULE"))
    (make-directory skill-dir t)
    (with-temp-file (expand-file-name "SKILL.md" skill-dir)
      (insert "---\ndescription: installed helper\n---\nINSTALLED SKILL RULE"))
    (let* ((workspace (benedict-distro-new-session
                       :directory root :model big :configure (lambda (s)
                         (benedict-distro-coding s)
                         (setf (cl-struct-slot-value 'benedict-session 'tool-selection s) '(installed-compact-tool)))
                       :system-prompt nil))
           (session workspace)
           (buffer (benedict-chat-for-session session)))
      (benedict-skills-load session "installed-helper")
      (dolist (prompt (list (make-string 8000 ?a) (make-string 8000 ?b) "use the tool"))
        (with-current-buffer buffer (benedict-chat-send prompt))
        (benedict-installed-artifacts--drain))
      (with-current-buffer buffer
        (goto-char (point-min))
        (should (search-forward "Deny" nil t))
        (button-activate (button-at (match-beginning 0))))
      (benedict-installed-artifacts--drain)
      (should (= 4 (length (benedict-provider-fake-requests big-script))))
      (with-current-buffer buffer (benedict-chat-switch-model small))
      (should (eq small (benedict-session-model session)))
      (with-current-buffer buffer (benedict-chat-send (concat "continue after switch " (make-string 8000 ?c))))
      (benedict-installed-artifacts--drain)
      (should-not (benedict-provider-fake-requests script))
      (should (eq 'benedict-budget-context-exhausted
                  (car (benedict-session-last-error session))))
      (should (> (plist-get (benedict-budget-session-estimate session) :total) 5000))
      (should-not (benedict-retry-pending-p session))
      (with-current-buffer buffer
        (should (string-search "context limit reached" (buffer-string))))
      (let* ((head (benedict-session-head session))
             (old (benedict-installed-artifacts--branch-record (benedict-session-path session)))
             (pair (seq-filter
                    (lambda (entry)
                      (or (seq-some (lambda (block) (equal (plist-get block :id) "installed-pair"))
                                    (benedict-entry-tool-calls entry))
                          (seq-some (lambda (block) (equal (plist-get block :id) "installed-pair"))
                                    (benedict-entry-tool-results entry))))
                    (benedict-session-path session))))
        (should (equal '(assistant tool-result) (mapcar #'benedict-entry-role pair)))
        (with-current-buffer buffer
          (benedict-chat-compact)
          (benedict-chat-abort))
        (benedict-installed-artifacts--drain)
        (should (equal head (benedict-session-head session)))
        (should (equal old (benedict-installed-artifacts--branch-record
                            (benedict-session-path session))))
        (with-current-buffer buffer (benedict-chat-compact))
        (benedict-installed-artifacts--drain)
        (should (= 2 (length (benedict-provider-fake-requests script))))
        (dolist (request (benedict-provider-fake-requests script))
          (should-not (plist-get request :tools))
          (should (<= (plist-get (benedict-budget-estimate request) :total) 5000)))
        (should-not (equal head (benedict-session-head session)))
        (with-temp-file (expand-file-name "compact-state" user-emacs-directory)
          (prin1 (list (benedict-session-id session) head old
                       (benedict-installed-artifacts--branch-record pair))
                 (current-buffer))))
      (benedict-store-close-session workspace))
    (mapc #'benedict-installed-artifacts--path
          '(benedict-compact benedict-budget benedict-chat benedict-provider-fake))))

(defun benedict-installed-artifacts-compact-resume ()
  "Resume the compacted installed chat and inspect its next request and old branch."
  (benedict-installed-artifacts--select-model)
  (let* ((small-and-script (benedict-installed-artifacts--compact-setup '(((:text "resumed")))))
         (small (car small-and-script))
         (script (cdr small-and-script))
         (benedict-budget-output-reserve 100)
         (benedict-installed-artifacts--queue nil)
         (benedict-core-defer-function
          (lambda (thunk) (setq benedict-installed-artifacts--queue
                                (append benedict-installed-artifacts--queue (list thunk)))))
         (saved (with-temp-buffer
                  (insert-file-contents (expand-file-name "compact-state" user-emacs-directory))
                  (read (current-buffer))))
         (workspace (benedict-chat-resume-project-session
                     (nth 0 saved) :model small :system-prompt nil
                     :configure (lambda (s) (benedict-distro-coding s)
                                  (setf (cl-struct-slot-value 'benedict-session 'tool-selection s)
                                        '(installed-compact-tool)))))
         (session workspace))
    (should (eq small (benedict-session-model session)))
    (should (equal (nth 2 saved)
                   (benedict-installed-artifacts--branch-record
                    (benedict-transcript-path (benedict-session-transcript session) (nth 1 saved)))))
    (with-current-buffer (benedict-chat-buffer-for-session session)
      (benedict-chat-send "continue after restart"))
    (benedict-installed-artifacts--drain)
    (should (= 1 (length (benedict-provider-fake-requests script))))
    (let* ((request (benedict-provider-fake-last-request script))
           (entries (plist-get request :entries))
           (records (benedict-installed-artifacts--branch-record entries))
           (texts (mapcar #'benedict-entry-text entries)))
      (should (<= (plist-get (benedict-budget-estimate request) :total) 5000))
      (should (= 1 (cl-count "FIXTURE SUMMARY" texts :test #'equal)))
      (should-not (member (make-string 8000 ?a) texts))
      (should (= 1 (cl-count "recent tool response" texts :test #'equal)))
      (dolist (rule '("INSTALLED PROJECT RULE" "INSTALLED SKILL RULE"))
        (with-temp-buffer
          (insert (mapconcat #'identity texts "\n"))
          (should (= 1 (how-many (regexp-quote rule) (point-min) (point-max))))))
      (should (equal (nth 3 saved)
                     (seq-filter (lambda (record) (member (car record)
                                                          (mapcar #'car (nth 3 saved))))
                                 records))))
    (benedict-session-fork session (nth 1 saved))
    (should (equal (nth 2 saved)
                   (benedict-installed-artifacts--branch-record (benedict-session-path session))))
    (benedict-store-close-session workspace)))

(defun benedict-installed-artifacts-start ()
  "Create a project chat and send a message through the installed commands."
  (let* ((model (benedict-installed-artifacts--select-model))
         (workspace (benedict-chat-new-project-session default-directory model))
         (session workspace)
         (buffer (benedict-chat-buffer-for-session session)))
    (should (eq model (benedict-session-model session)))
    (should (buffer-live-p buffer))
    (should (eq workspace (benedict-chat-resume-project-session
                           (benedict-session-id session))))
    (should (eq buffer (benedict-chat-buffer-for-session session)))
    (benedict-installed-artifacts--send-and-check session buffer "Installed test prompt")
    (should (equal (benedict-entry-text (car (last (benedict-session-path session))))
                   "This is **installed-bold**."))
    (let ((prompt (plist-get (benedict-provider-fake-last-request
                               (benedict-provider-fake-script-of model)) :system-prompt)))
      (should (stringp prompt))
      (dolist (term '("Benedict" "Emacs" "Working directory" "Model" "Platform"))
        (should (string-search term prompt)))
      (should-not (string-search "eval-elisp" prompt)))
    (benedict-installed-artifacts--navigation session buffer model (benedict-session-get workspace :benedict-project-root))
    (benedict-installed-artifacts--profile-cases model nil)
    (benedict-installed-artifacts--failed-process model)
    (should-not (benedict-session-get session :benedict-eval-context))
    (benedict-installed-artifacts--restricted-and-prompts model (benedict-session-get workspace :benedict-project-root))
    (let* ((store (benedict-store-for-session session))
           (page-dir (benedict-store-file store)))
      (should (file-directory-p page-dir))
      (should (file-exists-p (expand-file-name "root.page" page-dir)))
      (should (file-in-directory-p page-dir (getenv "XDG_DATA_HOME")))
      (benedict-store-close-session workspace))
    (with-temp-file (expand-file-name "session-id" user-emacs-directory)
      (insert (benedict-session-id session)))))

(defun benedict-installed-artifacts-resume (grammars)
  "Resume the installed chat and check Markdown with the provisioned GRAMMARS."
  (setq treesit-extra-load-path grammars)
  (should (treesit-ready-p '(markdown markdown-inline) t))
  (let* ((model (benedict-installed-artifacts--select-model))
         (id (with-temp-buffer
               (insert-file-contents (expand-file-name "session-id" user-emacs-directory))
               (buffer-string)))
         (workspace (benedict-chat-resume-project-session id :model model))
         (session workspace))
    (should (equal (benedict-session-id session) id))
    (should (eq (benedict-session-model session) model))
    (with-current-buffer (benedict-chat-buffer-for-session session)
      (goto-char (point-min))
      (should (search-forward "Installed test prompt" nil t))
      (should (search-forward "installed-bold" nil t))
      (should (memq 'markdown-ts-bold
                    (ensure-list (get-text-property (match-beginning 0) 'face)))))
    (benedict-installed-artifacts--send-and-check
     session (benedict-chat-buffer-for-session session) "Resumed test prompt")
    (let ((prompt (plist-get (benedict-provider-fake-last-request
                               (benedict-provider-fake-script-of model)) :system-prompt)))
      (should (stringp prompt))
      (dolist (term '("Benedict" "Emacs" "Working directory" "Model" "Platform"))
        (should (string-search term prompt)))
      (should-not (string-search "eval-elisp" prompt)))
    (benedict-installed-artifacts--profile-cases model t)
    (benedict-store-close-session workspace)
    (let* ((tip (car (benedict-store-snapshot-tips (benedict-store-snapshot id))))
           (left (benedict-store-continue tip))
           (right (benedict-store-continue tip)))
      (dolist (case `((,left . "installed left") (,right . "installed right")))
        (let ((store (car case)))
          (benedict-store-append
           store (benedict-transcript-append
                  (benedict-store-transcript store)
                  (benedict-entry-create :role 'user :content (cdr case))))
          (benedict-store-close store)))))
  (should-not (featurep 'markdown-mode))
  (mapc #'benedict-installed-artifacts--path
        '(benedict-distro benedict-ui benedict-chat benedict-fake benedict-provider-fake vui)))

(defun benedict-installed-artifacts-choice ()
  "Choose a divergent installed conversation after a separate process restarts."
  (let* ((model (benedict-installed-artifacts--select-model))
         (id (with-temp-buffer
               (insert-file-contents (expand-file-name "session-id" user-emacs-directory))
               (buffer-string)))
         (tips (benedict-store-snapshot-tips (benedict-store-snapshot id)))
         (page-dir (benedict-store--page-directory id (benedict-store--directory)))
         (before (directory-files page-dir nil "\\`[^.]"))
         (answers (list id "Cancel")) workspace)
    (should (= (length tips) 2))
    (should (member id (benedict-chat--conversation-ids default-directory)))
    (cl-letf (((symbol-function 'benedict-models-read) (lambda (&rest _) model))
              ((symbol-function 'display-buffer) (lambda (&rest _) nil))
              ((symbol-function 'pop-to-buffer) (lambda (buffer &rest _) buffer))
              ((symbol-function 'completing-read)
               (lambda (prompt collection predicate require-match &rest _)
                 (when (string-prefix-p "Resume session:" prompt)
                   (should require-match)
                   (should (member id (all-completions "" collection predicate)))
                   (should (test-completion id collection predicate))
                   (should-not (test-completion "not-a-session" collection predicate)))
                 (let ((answer (pop answers)))
                   (if (eq answer 'tip) (caar collection) answer)))))
      (should-not (call-interactively #'benedict-chat-resume-project-session))
      (should (equal before (directory-files page-dir nil "\\`[^.]")))
      (setq answers (list id "Continue" 'tip))
      (setq workspace (call-interactively #'benedict-chat-resume-project-session)))
    (should (benedict-session-p workspace))
    (benedict-store-close-session workspace)
    (should (= (length (benedict-store-snapshot-tips (benedict-store-snapshot id))) 2))
    (mapc #'benedict-installed-artifacts--path '(benedict-store benedict-chat))))

(provide 'benedict-installed-artifacts)
;;; benedict-installed-artifacts.el ends here
