;;; benedict-boundaries-test.el --- Layer dependency boundaries  -*- lexical-binding: t; -*-

;;; Code:

(require 'ert)
(require 'cl-lib)

(defconst benedict-boundaries-layer-dependencies
  '(("core")
    ("support" "core")
    ("api" "core" "support")
    ("providers" "core" "support" "api")
    ("ext" "core" "support" "api" "providers")
    ("ui" "core" "support" "ext")
    ("distro" "core" "support" "api" "providers" "ext" "ui"))
  "Alist of LAYER to the layers LAYER may `require' from, itself excluded.

Dependency direction is strictly downward.  The kernel in core/ requires
nothing above it, so `benedict-core' plus a fake provider is a complete,
testable runtime with no tools and no UI.  ui/ deliberately cannot reach
api/ or providers/: a frontend that needs to know about a wire protocol
has found a hole in the kernel API, and the API is what should grow.")

(defun benedict-boundaries--files (layer)
  "Return the absolute paths of the Elisp files in LAYER."
  (let ((directory (expand-file-name layer benedict-test-root)))
    (when (file-directory-p directory)
      (directory-files directory t "\\.el\\'"))))

(defun benedict-boundaries--feature-layers ()
  "Return a hash table mapping each project feature symbol to its layer."
  (let ((table (make-hash-table :test #'eq)))
    (dolist (layer benedict-test-layers table)
      (dolist (file (benedict-boundaries--files layer))
        (puthash (intern (file-name-base file)) layer table)))))

(defun benedict-boundaries--walk (form collect)
  "Call COLLECT with the feature of every `require' form inside FORM.

Walks the whole tree rather than only top-level forms, so a `require'
tucked inside `eval-when-compile', `eval-and-compile',
`with-eval-after-load', or a conditional is found too.  Those are exactly
the places a boundary violation hides.

The traversal walks cons cells by hand rather than with `dolist' because
a source file is full of improper lists -- every alist literal ends in a
dotted pair -- and `dolist' signals on one.  A file containing an alist
would otherwise fail this test with a `wrong-type-argument' rather than
being checked."
  (when (consp form)
    (when (and (eq (car form) 'require)
               (consp (cadr form))
               (eq (car (cadr form)) 'quote))
      (funcall collect (cadr (cadr form))))
    (let ((rest form))
      (while (consp rest)
        (benedict-boundaries--walk (car rest) collect)
        (setq rest (cdr rest))))))

(defun benedict-boundaries--required-features (file)
  "Return the features FILE requires, in order."
  (with-temp-buffer
    (insert-file-contents file)
    (goto-char (point-min))
    (let ((features nil))
      (condition-case nil
          (while t
            (benedict-boundaries--walk
             (read (current-buffer))
             (lambda (feature) (push feature features))))
        (end-of-file nil))
      (nreverse features))))

(ert-deftest benedict-boundaries-requires-point-downward ()
  "No file may `require' a project feature from a layer above its own."
  (let ((feature-layers (benedict-boundaries--feature-layers)))
    (pcase-dolist (`(,layer . ,allowed) benedict-boundaries-layer-dependencies)
      (dolist (file (benedict-boundaries--files layer))
        (dolist (feature (benedict-boundaries--required-features file))
          (when-let* ((required-layer (gethash feature feature-layers)))
            (ert-info ((format "%s requires %s" (file-name-nondirectory file) feature))
              (should (member required-layer (cons layer allowed))))))))))

(defun benedict-boundaries--declarations (form)
  "Return libraries named in `declare-function' and `autoload' forms in FORM."
  (when (consp form)
    (let* ((library (when (memq (car form) '(declare-function autoload))
                      (nth 2 form)))
           (library (if (and (consp library) (eq (car library) 'quote))
                        (cadr library) library)))
      (append (when (or (stringp library) (symbolp library))
                (when library
                  (list (intern (file-name-base (format "%s" library))))))
              (benedict-boundaries--declarations (car form))
              (benedict-boundaries--declarations (cdr form))))))

(ert-deftest benedict-boundaries-declarations-find-nested-libraries ()
  (should (equal (benedict-boundaries--declarations
                  '(eval-when-compile
                     (declare-function example "benedict-chat.el")
                     (autoload 'other "benedict-distro" nil t)))
                 '(benedict-chat benedict-distro))))

(defun benedict-boundaries--buffer-declarations ()
  "Return declared library names from forms and inline autoload cookies."
  (let (libraries)
    (goto-char (point-min))
    (condition-case nil
        (while t
          (setq libraries (nconc libraries
                                 (benedict-boundaries--declarations
                                  (read (current-buffer))))))
      (end-of-file nil))
    (goto-char (point-min))
    (while (re-search-forward "^;;;###autoload[ \t]+\\((\\)" nil t)
      (goto-char (match-beginning 1))
      (setq libraries (nconc libraries
                             (benedict-boundaries--declarations
                              (read (current-buffer))))))
    libraries))

(ert-deftest benedict-boundaries-declarations-find-inline-autoload-cookie ()
  (with-temp-buffer
    (insert ";;;###autoload (autoload 'example \"benedict-chat\" nil t)\n")
    (should (equal (benedict-boundaries--buffer-declarations) '(benedict-chat)))))

(ert-deftest benedict-boundaries-kernel-does-not-declare-higher-layers ()
  "Kernel declarations and autoloads must not name higher-layer libraries."
  (let ((feature-layers (benedict-boundaries--feature-layers)))
    (dolist (file (benedict-boundaries--files "core"))
      (with-temp-buffer
        (insert-file-contents file)
        (dolist (feature (benedict-boundaries--buffer-declarations))
          (when-let* ((layer (gethash feature feature-layers)))
            (ert-info ((format "%s declares %s" file feature))
              (should (equal layer "core")))))))))

(ert-deftest benedict-boundaries-every-layer-is-covered ()
  "`benedict-boundaries-layer-dependencies' must not fall behind the tree."
  (should (equal (mapcar #'car benedict-boundaries-layer-dependencies)
                 benedict-test-layers)))

(ert-deftest benedict-boundaries-files-use-lexical-binding ()
  (dolist (layer benedict-test-layers)
    (dolist (file (benedict-boundaries--files layer))
      (ert-info ((file-name-nondirectory file))
        (with-temp-buffer
          (insert-file-contents file nil 0 500)
          (goto-char (point-min))
          (should (re-search-forward "-\\*-.*lexical-binding: *t.*-\\*-"
                                     (line-end-position) t)))))))

(ert-deftest benedict-boundaries-files-provide-their-own-feature ()
  "A file that does not `provide' its own name cannot be required by name."
  (dolist (layer benedict-test-layers)
    (dolist (file (benedict-boundaries--files layer))
      (ert-info ((file-name-nondirectory file))
        (with-temp-buffer
          (insert-file-contents file)
          (goto-char (point-min))
          (should (re-search-forward
                   (format "^(provide '%s)$" (regexp-quote (file-name-base file)))
                   nil t)))))))

(provide 'benedict-boundaries-test)

;;; benedict-boundaries-test.el ends here
