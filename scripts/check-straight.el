;;; check-straight.el --- Offline Doom declaration and Straight smoke test -*- lexical-binding: t; -*-

;;; Commentary:
;; From the checkout, with Emacs 31.1 and local Doom, Straight and vui sources:
;; emacs -Q --batch -L /path/to/vui.el -l /path/to/straight.el/straight.el \
;;   -l scripts/check-straight.el /path/to/doom/lisp/doom-packages.el
;; Exercise the actual declaration macro without booting Doom or loading init.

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
                  ((symbol-function 'doom-context-p) (lambda (_) t)))
          (load (expand-file-name "examples/doom/packages.el")))
        (cl-assert (assq 'vui doom-packages))
        (straight-override-recipe '(vui :type built-in))
        (straight-use-package
         `(benedict-distro :local-repo ,default-directory :inherit nil
                           ,@(plist-get (cdr (assq 'benedict-distro doom-packages)) :recipe)))
        (cl-assert (equal (straight--get-dependencies "benedict-distro") '("emacs" "vui")))
        (dolist (fn '(benedict-chat-new-project-session benedict-chat-resume-project-session
                      benedict-distro-new-session benedict-distro-resume-session))
          (cl-assert (autoloadp (symbol-function fn)))
          (message "Straight autoload: %s" fn))
        (require 'benedict-distro)
        (require 'benedict-vercel))
    (straight--transaction-finalize)
    (delete-directory straight-base-dir t)))

(provide 'check-straight)
;;; check-straight.el ends here
