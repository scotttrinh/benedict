;;; generate-recipes.el --- Generate Straight and Doom package declarations  -*- lexical-binding: t; -*-

;;; Commentary:
;; Batch entry point:
;;   emacs -Q --batch -L packages -l scripts/generate-recipes.el \
;;     -f benedict-recipes-generate
;;
;; Generates `doom/packages.el' and `examples/straight/packages.el' from
;; `packages/benedict-packages.el' so split Straight recipes cannot drift from
;; the package manifest.

;;; Code:

(require 'cl-lib)
(require 'seq)
(require 'benedict-packages)

(defconst benedict-recipes-repo "scotttrinh/benedict"
  "GitHub repository slug used in generated Straight recipes.")

(defconst benedict-recipes-branch "first-release"
  "Git branch used in generated Straight recipes.")

(defconst benedict-recipes-vui-repo "d12frosted/vui.el"
  "GitHub repository slug for `vui'.")

(defconst benedict-recipes-vui-pin "9101db52a29c4276b45f85e63924008f0e41c39c"
  "Pinned commit for `vui' v1.3.0.")

(defconst benedict-recipes-root
  (file-name-as-directory
   (expand-file-name ".." (file-name-directory (or load-file-name buffer-file-name))))
  "Repository root captured while this generator is loaded.")

(defun benedict-recipes--spec (name)
  "Return the manifest spec for package NAME."
  (assq name benedict-packages))

(defun benedict-recipes--dependency-closure (name)
  "Return manifest specs for NAME and its internal dependencies in manifest order."
  (let ((wanted (list name))
        (changed t))
    (while changed
      (setq changed nil)
      (dolist (pkg (copy-sequence wanted))
        (dolist (req (plist-get (cdr (benedict-recipes--spec pkg)) :requires))
          (when (and (benedict-recipes--spec (car req))
                     (not (memq (car req) wanted)))
            (push (car req) wanted)
            (setq changed t)))))
    (seq-filter (lambda (spec) (memq (car spec) wanted))
                benedict-packages)))

(defun benedict-recipes--format-files (files indent)
  "Format FILES as an Elisp list string with continuation lines at INDENT."
  (if (= (length files) 1)
      (format "(%S)" (car files))
    (concat "("
            (mapconcat (lambda (f) (format "%S" f))
                       files
                       (concat "\n" (make-string (1+ indent) ?\s)))
            ")")))

(defun benedict-recipes--format-doom-package (spec &optional indent)
  "Format manifest SPEC as a Doom `package!' declaration at INDENT."
  (let* ((pad (make-string (or indent 0) ?\s))
         (name (car spec))
         (files (plist-get (cdr spec) :files))
         (files-col (+ (or indent 0) 18)))
    (format "%s(package! %s\n%s  :recipe (:host github :repo %S :branch %S\n%s           :files %s))"
            pad name pad
            benedict-recipes-repo benedict-recipes-branch
            pad (benedict-recipes--format-files files files-col))))

(defun benedict-recipes--format-straight-package (spec)
  "Format manifest SPEC as a `straight-use-package' declaration."
  (let ((name (car spec))
        (files (plist-get (cdr spec) :files)))
    (format "(straight-use-package\n '(%s :type git :host github :repo %S :branch %S\n   :files %s))"
            name benedict-recipes-repo benedict-recipes-branch
            (benedict-recipes--format-files files 10))))

(defun benedict-recipes-render-doom-packages ()
  "Render `doom/packages.el' from `benedict-packages'."
  (let* ((distro-specs (benedict-recipes--dependency-closure 'benedict-distro))
         (distro-names (mapcar #'car distro-specs))
         (vercel-specs (seq-remove (lambda (spec) (memq (car spec) distro-names))
                                   (benedict-recipes--dependency-closure 'benedict-vercel))))
    (concat
     ";; -*- no-byte-compile: t; lexical-binding: t; -*-\n"
     ";;; tools/benedict/packages.el\n"
     ";; Generated from packages/benedict-packages.el by scripts/generate-recipes.el.\n"
     ";; Do not edit by hand.\n\n"
     (format "(package! vui\n  :recipe (:host github :repo %S)\n  :pin %S)\n\n"
             benedict-recipes-vui-repo benedict-recipes-vui-pin)
     (mapconcat (lambda (spec) (benedict-recipes--format-doom-package spec 0))
                distro-specs "\n\n")
     "\n\n(when (modulep! +vercel)\n"
     (mapconcat (lambda (spec) (benedict-recipes--format-doom-package spec 2))
                vercel-specs "\n\n")
     ")\n")))

(defun benedict-recipes-render-straight-packages ()
  "Render `examples/straight/packages.el' from `benedict-packages'."
  (let* ((distro-specs (benedict-recipes--dependency-closure 'benedict-distro))
         (distro-names (mapcar #'car distro-specs))
         (vercel-specs (seq-remove (lambda (spec) (memq (car spec) distro-names))
                                   (benedict-recipes--dependency-closure 'benedict-vercel))))
    (concat
     ";;; packages.el --- Straight declarations for Benedict  -*- lexical-binding: t; -*-\n"
     ";; Generated from packages/benedict-packages.el by scripts/generate-recipes.el.\n"
     ";; Copy all declarations for the full distro + Vercel provider, or any valid\n"
     ";; dependency subset (for example, just `benedict' for the headless kernel).\n\n"
     (format ";; vui v1.3.0 (%s)\n(straight-use-package\n '(vui :type git :host github :repo %S))\n\n"
             benedict-recipes-vui-pin benedict-recipes-vui-repo)
     (mapconcat #'benedict-recipes--format-straight-package distro-specs "\n\n")
     "\n\n;; Optional: Vercel AI Gateway provider\n"
     (mapconcat #'benedict-recipes--format-straight-package vercel-specs "\n\n")
     "\n")))

(defun benedict-recipes-generate (&optional root)
  "Write generated Doom and Straight recipe files under ROOT."
  (let* ((base (file-name-as-directory (or root benedict-recipes-root)))
         (doom-file (expand-file-name "doom/packages.el" base))
         (straight-file (expand-file-name "examples/straight/packages.el" base)))
    (make-directory (file-name-directory doom-file) t)
    (with-temp-file doom-file
      (insert (benedict-recipes-render-doom-packages)))
    (make-directory (file-name-directory straight-file) t)
    (with-temp-file straight-file
      (insert (benedict-recipes-render-straight-packages)))))

(provide 'generate-recipes)
;;; generate-recipes.el ends here
