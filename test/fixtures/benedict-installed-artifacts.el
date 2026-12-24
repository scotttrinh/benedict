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
  (should-not (benedict-provider-list))
  (should (package-installed-p 'benedict-fake))
  (should-not (featurep 'benedict-fake))
  (should-not (featurep 'benedict-provider-fake))
  (require 'benedict-fake)
  (should (equal (mapcar #'benedict-provider-id (benedict-provider-list)) '(fake)))
  (benedict-provider-fake-model
   (benedict-provider-fake-script '(((:text "This is **installed-bold**."))))
   :id "installed-artifacts"))

(defun benedict-installed-artifacts-start ()
  "Create a project chat and send a message through the installed commands."
  (let* ((model (benedict-installed-artifacts--select-model))
         (spec (benedict-models-spec model))
         (workspace (benedict-chat-new-project-session default-directory spec))
         (session (benedict-workspace-session workspace))
         (buffer (benedict-chat-buffer-for-session session))
         (queue nil)
         (benedict-core-defer-function
          (lambda (thunk) (setq queue (append queue (list thunk))))))
    (should (eq model (benedict-session-model session)))
    (should (buffer-live-p buffer))
    (with-current-buffer buffer (benedict-chat-send "Installed test prompt"))
    (cl-loop repeat 100 while queue do (funcall (pop queue)))
    (should-not queue)
    (should (eq (benedict-session-state session) 'idle))
    (should (equal (benedict-entry-text (car (last (benedict-session-path session))))
                   "This is **installed-bold**."))
    (let* ((store (benedict-store-for-session session))
           (page-dir (benedict-store-file store)))
      (should (file-directory-p page-dir))
      (should (file-exists-p (expand-file-name "root" page-dir)))
      (should (file-in-directory-p page-dir (getenv "XDG_DATA_HOME")))
      (benedict-store-close store (benedict-session-head session)))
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
    (benedict-store-close (benedict-store-for-session session)
                          (benedict-session-head session)))
  (should-not (featurep 'markdown-mode))
  (mapc #'benedict-installed-artifacts--path
        '(benedict-distro benedict-ui benedict-chat benedict-fake benedict-provider-fake vui)))

(provide 'benedict-installed-artifacts)
;;; benedict-installed-artifacts.el ends here
