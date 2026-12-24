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

(setq user-emacs-directory (expand-file-name "emacs/" (getenv "HOME"))
      package-user-dir (expand-file-name "elpa/" user-emacs-directory)
      package-directory-list nil
      package-archives nil
      package-check-signature nil)
(package-initialize)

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
  (let ((session (benedict-session-create :id "artifact")))
    (should (equal (benedict-session-id session) "artifact"))
    (should-not (benedict-session-path session)))
  (mapc #'benedict-installed-artifacts--path '(benedict benedict-core))
  (dolist (library '("benedict-http" "benedict-transport" "benedict-chat"
                     "benedict-ui" "benedict-distro" "vui"))
    (should-not (locate-library library))))

(defun benedict-installed-artifacts-install (vui-source artifacts)
  "Install VUI-SOURCE and local ARTIFACTS in dependency order."
  (should-not (locate-library "vui"))
  (should-not (locate-library "benedict-distro"))
  (package-install-file vui-source)
  (should (package-installed-p 'vui '(1 3 0)))
  (mapc #'package-install-file artifacts))

(defun benedict-installed-artifacts--select-model ()
  "Load the separately installed fake provider and register a scripted model."
  (require 'benedict-distro)
  (require 'benedict-ui)
  (dolist (pair '((benedict-entry-start-functions . benedict-chat-on-entry-start)
                  (benedict-entry-update-functions . benedict-chat-on-entry-update)
                  (benedict-entry-end-functions . benedict-chat-on-entry-end)
                  (benedict-head-change-functions . benedict-chat-on-head-change)
                  (benedict-state-change-functions . benedict-chat-on-state-change)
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
        (should (string-search "idle" header-line-format))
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
    (with-current-buffer buffer
      (goto-char (point-min))
      (should (search-forward "Approve once" nil t))
      (button-activate (button-at (match-beginning 0))))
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
  (benedict-workspace-register-tool-profile 'installed-no-eval (lambda () '(describe)))
  (dolist (prompt '("explicit instructions" nil))
    (let* ((workspace (benedict-distro-new-project-session
                       :directory root :model model :tool-profile 'installed-no-eval
                       :system-prompt prompt))
           (session (benedict-workspace-session workspace))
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
      (benedict-workspace-close workspace)
      (let* ((resumed (benedict-chat-resume-project-session (benedict-session-id session)))
             (restored (benedict-workspace-session resumed)))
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
        (benedict-workspace-close resumed)))))

(defun benedict-installed-artifacts-start ()
  "Create a project chat and send a message through the installed commands."
  (let* ((model (benedict-installed-artifacts--select-model))
         (spec (benedict-models-spec model))
         (workspace (benedict-chat-new-project-session default-directory spec))
         (session (benedict-workspace-session workspace))
         (buffer (benedict-chat-buffer-for-session session)))
    (should (eq model (benedict-session-model session)))
    (should (buffer-live-p buffer))
    (let ((context (benedict-session-get session :benedict-eval-context)))
      (should context)
      (should (eq workspace (benedict-chat-resume-project-session
                             (benedict-session-id session))))
      (should (eq buffer (benedict-chat-buffer-for-session session)))
      (should (eq context (benedict-session-get session :benedict-eval-context))))
    (benedict-installed-artifacts--send-and-check session buffer "Installed test prompt")
    (should (equal (benedict-entry-text (car (last (benedict-session-path session))))
                   "This is **installed-bold**."))
    (let ((prompt (benedict-session-system-prompt session)))
      (should (stringp prompt))
      (dolist (term '("Emacs" "eval-elisp" "introspection" "session" "image" "disk"))
        (should (string-search term prompt)))
      (should (equal prompt (plist-get (car (benedict-provider-fake-requests
                                            (benedict-provider-fake-script-of model)))
                                      :system-prompt))))
    (benedict-installed-artifacts--approved-eval
     session buffer (benedict-workspace-root workspace) "created-eval")
    (benedict-installed-artifacts--restricted-and-prompts model (benedict-workspace-root workspace))
    (let* ((store (benedict-store-for-session session))
           (page-dir (benedict-store-file store)))
      (should (file-directory-p page-dir))
      (should (file-exists-p (expand-file-name "root" page-dir)))
      (should (file-in-directory-p page-dir (getenv "XDG_DATA_HOME")))
      (benedict-workspace-close workspace))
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
         (workspace (benedict-chat-resume-project-session id))
         (session (benedict-workspace-session workspace)))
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
    (let ((prompt (benedict-session-system-prompt session)))
      (should (stringp prompt))
      (dolist (term '("Emacs" "eval-elisp" "introspection" "session" "image" "disk"))
        (should (string-search term prompt))))
    (benedict-installed-artifacts--approved-eval
     session (benedict-chat-buffer-for-session session)
     (benedict-workspace-root workspace) "resumed-eval")
    (benedict-workspace-close workspace)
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
  (benedict-installed-artifacts--select-model)
  (let* ((id (with-temp-buffer
               (insert-file-contents (expand-file-name "session-id" user-emacs-directory))
               (buffer-string)))
         (tips (benedict-store-snapshot-tips (benedict-store-snapshot id)))
         (page-dir (benedict-store--page-directory id (benedict-store--directory)))
         (before (directory-files page-dir nil "\\`[^.]"))
         (answers (list id "Cancel")) workspace)
    (should (= (length tips) 2))
    (should (= (length (benedict-workspace-summary-tips
                        (car (benedict-workspace-list default-directory)))) 2))
    (cl-letf (((symbol-function 'display-buffer) (lambda (&rest _) nil))
              ((symbol-function 'pop-to-buffer) (lambda (buffer &rest _) buffer))
              ((symbol-function 'completing-read)
               (lambda (_prompt collection &rest _)
                 (let ((answer (pop answers)))
                   (if (eq answer 'tip) (caar collection) answer)))))
      (should-not (call-interactively #'benedict-chat-resume-project-session))
      (should (equal before (directory-files page-dir nil "\\`[^.]")))
      (setq answers (list id "Continue" 'tip))
      (setq workspace (call-interactively #'benedict-chat-resume-project-session)))
    (should (benedict-workspace-p workspace))
    (benedict-workspace-close workspace)
    (should (= (length (benedict-store-snapshot-tips (benedict-store-snapshot id))) 2))
    (mapc #'benedict-installed-artifacts--path '(benedict-workspace benedict-store benedict-chat))))

(provide 'benedict-installed-artifacts)
;;; benedict-installed-artifacts.el ends here
