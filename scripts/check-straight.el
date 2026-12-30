;;; check-straight.el --- Offline Doom module and Straight smoke test -*- lexical-binding: t; -*-

;;; Commentary:
;; From the checkout, with Emacs 31.1 and local Doom, Straight and vui sources:
;; emacs -Q --batch -L /path/to/vui.el -l /path/to/straight.el/straight.el \
;;   -l scripts/check-straight.el /path/to/doom/lisp/doom-packages.el
;; Exercises the actual `package!' macro and split package dependency graph
;; without booting Doom or loading user init.

;;; Code:
(require 'cl-lib)
(require 'straight)
(require 'vui)
(defvar doom-user-dir)
(defvar doom-packages)
(defvar doom-disabled-packages)

(let ((doom-user-dir default-directory)
      (doom-packages nil)
      (doom-disabled-packages nil)
      (straight-base-dir (make-temp-file "benedict-straight-" t))
      (straight-use-symlinks nil)
      (straight-check-for-modifications nil)
      (straight-recipe-repositories nil))
  (unwind-protect
      (progn
        (with-temp-buffer
          (insert-file-contents (pop command-line-args-left))
          (search-forward "(cl-defmacro package!")
          (goto-char (match-beginning 0))
          (eval (read (current-buffer)) t))
        (cl-letf (((symbol-function 'dir!) (lambda () default-directory))
                  ((symbol-function 'doom-module-from-path) (lambda (_) nil))
                  ((symbol-function 'doom-context-p) (lambda (_) t))
                  ((symbol-function 'modulep!)
                   (cons 'macro (lambda (&rest args) (equal args '(+vercel))))))
          (load (expand-file-name "doom/packages.el")))
        (cl-assert (assq 'vui doom-packages))
        (straight-override-recipe '(vui :type built-in))
        (let ((benedict-decls
               (cl-remove-if (lambda (entry) (eq (car entry) 'vui))
                             (reverse doom-packages))))
          (cl-assert (= (length benedict-decls) 22))
          ;; Register all split recipes first so Straight resolves intra-repo
          ;; `Package-Requires' against the local checkout instead of MELPA.
          (dolist (entry benedict-decls)
            (straight-override-recipe
             `(,(car entry) :local-repo ,default-directory :type nil :inherit nil
               :files ,(plist-get (plist-get (cdr entry) :recipe) :files))))
          (dolist (entry benedict-decls)
            (straight-use-package (car entry)))
          (dolist (entry benedict-decls)
            (cl-assert (file-directory-p
                        (straight--build-dir (symbol-name (car entry)))))))
        (let ((distro-deps (straight--get-dependencies "benedict-distro")))
          (cl-assert (member "benedict" distro-deps))
          (cl-assert (member "benedict-ui" distro-deps))
          (cl-assert (not (member "benedict-vercel" distro-deps))))
        (let ((vercel-deps (straight--get-dependencies "benedict-vercel")))
          (cl-assert (member "benedict-openai-responses" vercel-deps)))
        (dolist (fn '(benedict-chat-new-project-session
                      benedict-chat-resume-project-session
                      benedict-distro-new-session
                      benedict-distro-resume-session))
          (cl-assert (autoloadp (symbol-function fn)))
          (message "Straight autoload: %s" fn))
        (require 'benedict-distro)
        (require 'benedict-vercel))
    (straight--transaction-finalize)
    (delete-directory straight-base-dir t)))

(provide 'check-straight)
;;; check-straight.el ends here
