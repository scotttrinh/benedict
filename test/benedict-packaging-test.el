;;; benedict-packaging-test.el --- Installable package artifacts  -*- lexical-binding: t; -*-

;;; Code:

(require 'ert)
(require 'test-helper)
(require 'treesit)
(require 'benedict-packages)
(load (expand-file-name "scripts/build-packages.el" benedict-test-root) nil t)

(defun benedict-packaging-test--emacs (&rest arguments)
  "Run a fresh Emacs with ARGUMENTS and return (STATUS . OUTPUT)."
  (with-temp-buffer
    (let* ((process-environment
            (seq-remove (lambda (entry)
                          (string-match-p "\\`EMACS\\(?:NATIVE\\)?LOADPATH=" entry))
                        process-environment))
           (status (apply #'call-process
                          (expand-file-name invocation-name invocation-directory)
                          nil t nil "-Q" "--batch" arguments)))
      (cons status (buffer-string)))))

(defun benedict-packaging-test--should-succeed (result)
  "Assert fresh-process RESULT succeeded, displaying its output on failure."
  (ert-info ((cdr result)) (should (zerop (car result)))))

(defun benedict-packaging-test--spec (name)
  (assq name benedict-packages))

(defun benedict-packaging-test--dependency-closure (spec)
  "Return SPEC and its internal dependency specs in manifest order."
  (let ((wanted (list (car spec)))
        (changed t))
    (while changed
      (setq changed nil)
      (dolist (name (copy-sequence wanted))
        (dolist (requirement (plist-get (cdr (benedict-packaging-test--spec name))
                                        :requires))
          (when (and (benedict-packaging-test--spec (car requirement))
                     (not (memq (car requirement) wanted)))
            (push (car requirement) wanted)
            (setq changed t)))))
    (seq-filter (lambda (candidate) (memq (car candidate) wanted))
                benedict-packages)))

(ert-deftest benedict-packaging-manifest-matches-main-file-headers ()
  "Artifact dependency data and package headers must not drift."
  (dolist (spec benedict-packages)
    (let* ((name (symbol-name (car spec)))
           (main (seq-find
                  (lambda (relative) (equal (file-name-base relative) name))
                  (plist-get (cdr spec) :files))))
      (should main)
      (with-temp-buffer
        (insert-file-contents (expand-file-name main benedict-test-root))
        (let ((description (package-buffer-info)))
          (should (equal (package-desc-reqs description)
                         (mapcar (lambda (requirement)
                                   (list (car requirement)
                                         (version-to-list (cadr requirement))))
                                 (plist-get (cdr spec) :requires)))))))))

(defun benedict-packaging-test--installed-child (root form)
  "Evaluate FORM in a fresh child using the temporary directories under ROOT."
  (let ((process-environment (copy-sequence process-environment))
        (default-directory (expand-file-name "project/" root))
        (fixture (expand-file-name "benedict-installed-artifacts.el" root)))
    (make-directory default-directory t)
    (dolist (setting '(("HOME" . "home") ("XDG_CONFIG_HOME" . "config")
                       ("XDG_CACHE_HOME" . "cache") ("XDG_DATA_HOME" . "data")
                       ("XDG_STATE_HOME" . "state")))
      (let ((directory (expand-file-name (cdr setting) root)))
        (make-directory directory t)
        (setenv (car setting) directory)))
    (setenv "AI_GATEWAY_API_KEY" nil)
    (copy-file (expand-file-name "test/fixtures/benedict-installed-artifacts.el"
                                 benedict-test-root)
               fixture t)
    (copy-file (expand-file-name "test/fixtures/benedict-installed-coding.el"
                                 benedict-test-root)
               (expand-file-name "benedict-installed-coding.el" root) t)
    (copy-file (expand-file-name "test/fixtures/benedict-installed-g2.el"
                                 benedict-test-root)
               (expand-file-name "benedict-installed-g2.el" root) t)
    (let ((result (benedict-packaging-test--emacs "-l" fixture "--eval" (prin1-to-string form))))
      (benedict-packaging-test--should-succeed result)
      (dolist (line (split-string (cdr result) "\n" t))
        (when (string-prefix-p "Installed artifact " line)
          (message "%s" line))))))

(ert-deftest benedict-packaging-retired-workspace-not-in-manifest ()
  "No package artifact or declared source includes the retired workspace."
  (should-not (assq 'benedict-workspace benedict-packages))
  (dolist (spec benedict-packages)
    (should-not (eq 'benedict-workspace (plist-get (cdr spec) :feature)))
    (should-not (member "ext/benedict-workspace.el" (plist-get (cdr spec) :files)))
    (should-not (assq 'benedict-workspace (plist-get (cdr spec) :requires)))))

(ert-deftest benedict-packaging-retired-workspace-source-absent ()
  "The retired workspace implementation is absent from the checkout."
  (should-not (file-exists-p (expand-file-name "ext/benedict-workspace.el" benedict-test-root))))

(ert-deftest benedict-packaging-straight-bundle ()
  "The Doom declaration installs precisely distro plus the Vercel provider."
  (let* ((closure (delete-dups
                   (append (benedict-packaging-test--dependency-closure
                            (benedict-packaging-test--spec 'benedict-distro))
                           (benedict-packaging-test--dependency-closure
                            (benedict-packaging-test--spec 'benedict-vercel)))))
         (sources (cl-loop for spec in closure
                           append (plist-get (cdr spec) :files)))
         (recipe (with-temp-buffer
                   (insert-file-contents
                    (expand-file-name "recipes/benedict-distro" benedict-test-root))
                   (read (current-buffer))))
         (files (plist-get (cdr recipe) :files))
         (descriptor "recipes/benedict-distro-pkg.el"))
    (with-temp-buffer
      (insert-file-contents
       (expand-file-name "examples/doom/packages.el" benedict-test-root))
      (should (equal (seq-take (read (current-buffer)) 2) '(package! vui)))
      (let ((form (read (current-buffer))))
        (should (equal (seq-take form 2) '(package! benedict-distro)))
        (should (equal (eval (plist-get (cddr form) :recipe)
                             `((doom-user-dir . ,benedict-test-root)))
                       (cdr recipe)))))
    (should (eq (car recipe) 'benedict-distro))
    (should (equal (plist-get (cdr recipe) :repo) "scotttrinh/benedict"))
    (should (equal (plist-get (cdr recipe) :branch) "first-release"))
    (should (equal (sort (copy-sequence files) #'string<)
                   (sort (cons descriptor sources) #'string<)))
    (should (equal (length files)
                   (length (delete-dups (mapcar #'file-name-nondirectory files)))))
    (with-temp-buffer
      (insert-file-contents (expand-file-name descriptor benedict-test-root))
      (should (equal (nth 4 (read (current-buffer)))
                     '(quote ((emacs "31.1") (vui "1.3.0"))))))))

(ert-deftest benedict-packaging-distro-closure-excludes-workspace ()
  "The distro's installed dependency closure does not include workspace."
  (should-not (assq 'benedict-workspace
                    (benedict-packaging-test--dependency-closure
                     (benedict-packaging-test--spec 'benedict-distro)))))

(ert-deftest benedict-packaging-kernel-tar-installs-alone ()
  "The actual benedict artifact installs and loads with no sibling package."
  (let ((root (make-temp-file "benedict-installed-kernel-" t)))
    (unwind-protect
        (let ((artifact (benedict-package-build (benedict-packaging-test--spec 'benedict)
                                                (expand-file-name "tarballs" root))))
          (benedict-packaging-test--installed-child
           root `(benedict-installed-artifacts-kernel ,artifact)))
      (delete-directory root t))))

(ert-deftest benedict-packaging-store-lifecycle-installs-alone ()
  "Store lifecycle runs with only its declared installed dependencies."
  (let ((root (make-temp-file "benedict-installed-store-" t)))
    (unwind-protect
        (let ((artifacts
               (mapcar (lambda (spec)
                         (benedict-package-build spec (expand-file-name "tarballs" root)))
                       (benedict-packaging-test--dependency-closure
                        (benedict-packaging-test--spec 'benedict-store)))))
          (benedict-packaging-test--installed-child
           root `(benedict-installed-artifacts-store ',artifacts)))
      (delete-directory root t))))

(ert-deftest benedict-packaging-models-installs-without-workspace ()
  "Installed models switches independently of the workspace package."
  (let ((root (make-temp-file "benedict-installed-models-" t)))
    (unwind-protect
        (let ((artifacts
               (mapcar (lambda (spec)
                         (benedict-package-build spec (expand-file-name "tarballs" root)))
                       (benedict-packaging-test--dependency-closure
                        (benedict-packaging-test--spec 'benedict-models)))))
          (benedict-packaging-test--installed-child
           root `(benedict-installed-artifacts-models ',artifacts)))
      (delete-directory root t))))

(ert-deftest benedict-packaging-headless-installs-without-workspace ()
  "Installed headless model selection has no transitive workspace dependency."
  (let ((root (make-temp-file "benedict-installed-headless-" t)))
    (unwind-protect
        (let ((artifacts
               (mapcar (lambda (spec)
                         (benedict-package-build spec (expand-file-name "tarballs" root)))
                       (benedict-packaging-test--dependency-closure
                        (benedict-packaging-test--spec 'benedict-headless)))))
          (benedict-packaging-test--installed-child
           root `(benedict-installed-artifacts-models ',artifacts t)))
      (delete-directory root t))))

(ert-deftest benedict-packaging-project-installs-with-kernel-alone ()
  "Project instructions and skills work without compact or store installed."
  (let ((root (make-temp-file "benedict-installed-project-" t)))
    (unwind-protect
        (let ((artifacts
               (mapcar (lambda (name)
                         (benedict-package-build (benedict-packaging-test--spec name)
                                                 (expand-file-name "tarballs" root)))
                       '(benedict benedict-project))))
          (benedict-packaging-test--installed-child
           root `(benedict-installed-artifacts-project ',artifacts)))
      (delete-directory root t))))

(defun benedict-packaging-test--with-installed-distro (function)
  "Install artifacts in a disposable root and call FUNCTION with that root."
  (let* ((root (make-temp-file "benedict-installed-distro-" t))
         (vui-source (expand-file-name "vui" root))
         (output (expand-file-name "tarballs" root))
         (distro (benedict-packaging-test--spec 'benedict-distro))
         (fake (benedict-packaging-test--spec 'benedict-fake))
         (vercel (benedict-packaging-test--spec 'benedict-vercel)))
    (unwind-protect
        (progn
          (make-directory vui-source)
          ;; Nix supplies VUI as site Lisp, not as a package.el descriptor.
          (dolist (library '("vui.el" "vui-components.el"))
            (let ((file (locate-library library t)))
              (should file)
              (copy-file file (expand-file-name library vui-source))))
          (let ((artifacts
                 (mapcar (lambda (spec) (benedict-package-build spec output))
                         (seq-filter
                          (lambda (spec)
                            (or (memq spec (benedict-packaging-test--dependency-closure distro))
                                (memq spec (benedict-packaging-test--dependency-closure vercel))
                                (eq spec fake)))
                          benedict-packages))))
            (benedict-packaging-test--installed-child
             root `(benedict-installed-artifacts-install ,vui-source ',artifacts)))
          (funcall function root))
      (delete-directory root t))))

(defun benedict-packaging-test--file-bytes (directory)
  "Return DIRECTORY's sorted file names and literal contents."
  (mapcar (lambda (file)
            (cons (file-relative-name file directory)
                  (with-temp-buffer
                    (set-buffer-multibyte nil)
                    (insert-file-contents-literally file)
                    (buffer-string))))
          (sort (directory-files-recursively directory ".") #'string<)))

(ert-deftest benedict-packaging-installed-legacy-chat ()
  "Resume both captured branches through the installed chat, including choices."
  (benedict-test-with-clean-registries
    (benedict-packaging-test--with-installed-distro
     (lambda (root)
       (let* ((source (benedict-test-fixture "legacy-workspace/legacy-workspace.pages"))
              (before (benedict-packaging-test--file-bytes source)))
         (dolist (branch '(alpha beta))
           (let* ((store (expand-file-name (symbol-name branch) root))
                  (copy (expand-file-name "legacy-workspace.pages" store)))
             (make-directory store t)
             (set-file-modes store #o700)
             (copy-directory source copy)
             (set-file-modes copy #o700)
             (dolist (file (directory-files-recursively copy "."))
               (set-file-modes file #o600))
             (benedict-packaging-test--installed-child
              root `(benedict-installed-g2-legacy ,store ',branch nil))
             (benedict-packaging-test--installed-child
              root `(benedict-installed-g2-legacy ,store ',branch t))
             (dolist (entry before)
               (should (equal (cdr entry)
                              (cdr (assoc (car entry)
                                          (benedict-packaging-test--file-bytes copy))))))))
         (should (equal before (benedict-packaging-test--file-bytes source))))))))

(ert-deftest benedict-packaging-installed-selected-directory-and-local-function ()
  "An interactively selected directory and a local function survive installed restart."
  (benedict-test-with-clean-registries
    (benedict-packaging-test--with-installed-distro
     (lambda (root)
       (benedict-packaging-test--installed-child root '(benedict-installed-g2-directory nil))
       (benedict-packaging-test--installed-child root '(benedict-installed-g2-directory t))))))

(ert-deftest benedict-packaging-installed-chat-autoloads-new-and-resume ()
  "Package-owned autoloads start and resume a chat in separate clean images."
  (benedict-packaging-test--with-installed-distro
   (lambda (root)
     (benedict-packaging-test--installed-child
      root '(benedict-installed-artifacts-autoload-chat nil))
     (benedict-packaging-test--installed-child
      root '(benedict-installed-artifacts-autoload-chat t)))))

(ert-deftest benedict-packaging-installed-coding-workflow ()
  "A clean installed chat fixes, tests, interrupts and resumes without replay."
  (benedict-packaging-test--with-installed-distro
   (lambda (root)
     (benedict-packaging-test--installed-child root '(benedict-installed-artifacts-coding-start))
     (benedict-packaging-test--installed-child root '(benedict-installed-artifacts-coding-resume)))))

(ert-deftest benedict-packaging-installed-two-project-recovery ()
  "Two installed chats keep their profiles, approvals and resumed histories local."
  (benedict-packaging-test--with-installed-distro
   (lambda (root)
     (benedict-packaging-test--installed-child root '(benedict-installed-coding-dd2-start))
     (benedict-packaging-test--installed-child root '(benedict-installed-coding-dd2-resume)))))

(ert-deftest benedict-packaging-installed-compaction-survives-restart ()
  "An installed chat can compact after switching to a smaller model."
  (benedict-packaging-test--with-installed-distro
   (lambda (root)
     (benedict-packaging-test--installed-child
      root `(progn (setq treesit-extra-load-path ',treesit-extra-load-path)
                   (benedict-installed-artifacts-compact-start)))
     (benedict-packaging-test--installed-child
      root `(progn (setq treesit-extra-load-path ',treesit-extra-load-path)
                   (benedict-installed-artifacts-compact-resume))))))

(ert-deftest benedict-packaging-installed-distro-uses-explicit-provider ()
  "A fresh installation opens and resumes a project chat with an opted-in provider."
  (benedict-packaging-test--with-installed-distro
   (lambda (root)
     (benedict-packaging-test--installed-child root '(benedict-installed-artifacts-http-retry))
     (benedict-packaging-test--installed-child
      root `(progn (setq treesit-extra-load-path ',treesit-extra-load-path)
                   (benedict-installed-artifacts-budget)))
     (benedict-packaging-test--installed-child root '(benedict-installed-artifacts-start))
     (benedict-packaging-test--installed-child
      root `(benedict-installed-artifacts-resume ',treesit-extra-load-path))
     (benedict-packaging-test--installed-child root '(benedict-installed-artifacts-choice)))))

(defun benedict-packaging-test--artifact-check (spec)
  "Return the form a clean child Emacs evaluates for artifact SPEC."
  (let ((load-feature `(require ',(plist-get (cdr spec) :feature))))
    (if (not (eq (car spec) 'benedict-ui))
        load-feature
      `(progn
         ,load-feature
         (when (or (featurep 'benedict-artifacts) (benedict-tool-get 'artifact-read))
           (error "Loading the UI unexpectedly registered artifact-read"))
         (setq treesit-extra-load-path ',treesit-extra-load-path)
         (let ((session (benedict-session-create)))
           (benedict-session-append
            session (benedict-entry-create :role 'assistant :content "**styled**"))
           (with-current-buffer (benedict-chat-for-session session)
             (goto-char (point-min))
             (unless (and (search-forward "styled" nil t)
                          (memq 'markdown-ts-bold
                                (ensure-list
                                 (get-text-property (match-beginning 0) 'face)))
                          (not (featurep 'markdown-mode)))
               (error "Installed UI did not render Markdown"))))))))

(ert-deftest benedict-packaging-artifacts-load-from-declared-files ()
  "Every first-party feature loads from staged artifact contents only."
  (let ((output (make-temp-file "benedict-artifacts-" t))
        (unpacked (make-temp-file "benedict-unpacked-" t)))
    (unwind-protect
        (let ((directories nil))
          (dolist (spec benedict-packages)
            (let ((artifact (benedict-package-build spec output)))
              (should (zerop (call-process "tar" nil nil nil
                                           "-xf" artifact "-C" unpacked)))
              (push (cons (car spec)
                          (expand-file-name
                           (format "%s-%s" (car spec) benedict-package-version)
                           unpacked))
                    directories)))
          (dolist (spec benedict-packages)
            (let ((arguments nil)
                  (closure (benedict-packaging-test--dependency-closure spec)))
              (dolist (dependency closure)
                (setq arguments
                      (append arguments
                              (list "-L" (cdr (assq (car dependency) directories))))))
              (when (seq-some (lambda (dependency)
                                (assq 'vui (plist-get (cdr dependency) :requires)))
                              closure)
                (when-let* ((file (locate-library "vui")))
                  (setq arguments
                        (append arguments (list "-L" (file-name-directory file))))))
              (benedict-packaging-test--should-succeed
               (apply #'benedict-packaging-test--emacs
                      (append arguments
                              (list "--eval" (prin1-to-string
                                              (benedict-packaging-test--artifact-check
                                               spec)))))))))
      (delete-directory output t)
      (delete-directory unpacked t))))

(provide 'benedict-packaging-test)
;;; benedict-packaging-test.el ends here
