;;; milestone-a-dogfood.el --- Reproduce PLAN-002 Milestone A  -*- lexical-binding: t; -*-

;;; Commentary:
;; Run from the repository root with:
;;   nix develop -c emacs -Q --batch -l scripts/milestone-a-dogfood.el
;; This is deliberately outside ERT because it invokes the complete test suite.

;;; Code:
(require 'cl-lib)
(require 'seq)

(defconst milestone-a-root
  (file-name-as-directory
   (expand-file-name (or (locate-dominating-file load-file-name "Eask")
                         default-directory))))
(dolist (directory '("core" "support" "api" "providers" "ext" "ui" "distro"))
  (add-to-list 'load-path (expand-file-name directory milestone-a-root)))
(dolist (directory (file-expand-wildcards
                    (expand-file-name ".eask/*/elpa/*" (getenv "HOME")) t))
  (when (file-directory-p directory) (add-to-list 'load-path directory)))
(dolist (directory (file-expand-wildcards
                    (expand-file-name ".eask/*/elpa/*" milestone-a-root) t))
  (when (file-directory-p directory) (add-to-list 'load-path directory)))

(require 'benedict-distro)
(require 'benedict-provider-fake)

(defun milestone-a--drain-session (session)
  "Wait until SESSION becomes idle."
  (while (not (eq (benedict-session-state session) 'idle))
    (accept-process-output nil 0.02)))

(defun milestone-a--wait-job (session inspection)
  "Wait for SESSION job described by INSPECTION and return final inspection."
  (let ((id (plist-get inspection :job-id)) final)
    (benedict-process-wait session id (lambda (value) (setq final value)))
    (while (null final) (accept-process-output nil 0.05))
    final))

(defvar milestone-a--sanitize-roots nil)

(defun milestone-a--bounded (text)
  "Return a bounded, path-sanitized version of TEXT."
  (let ((clean (or text "")))
    (dolist (pair milestone-a--sanitize-roots)
      (setq clean (replace-regexp-in-string
                   (regexp-quote (car pair)) (cdr pair) clean t t)))
    (setq clean (replace-regexp-in-string "/private<work>/" "<work>/" clean t t)
          clean (replace-regexp-in-string
                 "<home>/github\\.com/[^/]+/benedict/daily-driver/?"
                 "<repo>/" clean t)
          clean (replace-regexp-in-string
                 "warning: Git tree '[^']+' has uncommitted changes\n" "" clean)
          clean (replace-regexp-in-string
                 "Ran \\([0-9]+\\) tests in [0-9.]+ seconds" "Ran \\1 tests" clean))
    (substring clean 0 (min 1200 (length clean)))))

(defun milestone-a--write (path value)
  "Print VALUE readably to PATH."
  (with-temp-file path
    (let ((print-length nil) (print-level nil)) (prin1 value (current-buffer)))
    (insert "\n")))

(defun milestone-a--register (turns id)
  "Register and return fake model ID scripted with TURNS."
  (benedict-provider-fake-model (benedict-provider-fake-script turns) :id id))

(defun milestone-a--image-two (store directory result-path session-id)
  "Resume SESSION-ID from STORE in a second image and write RESULT-PATH."
  (let* ((benedict-store-directory store)
         (model (milestone-a--register '(((:text "Continued after restart.")))
                                       "dogfood-b")))
    (ignore model)
    (let* ((workspace (benedict-distro-resume-project-session session-id))
           (session (benedict-workspace-session workspace)))
      (benedict-session-submit session "Continue on the switched model.")
      (milestone-a--drain-session session)
      (let ((assistant (car (last (benedict-session-path session)))))
        (milestone-a--write
         result-path
         (list :image "image-2" :directory (file-name-nondirectory
                                             (directory-file-name directory))
               :model (benedict-models-spec (benedict-session-model session))
               :issues (benedict-workspace-issues workspace)
               :assistant (benedict-entry-text assistant)
               :origin (benedict-entry-origin assistant))))
      (benedict-store-close (benedict-store-for-session session)
                            (benedict-session-head session)))))

(defun milestone-a--image-one ()
  "Run image one, launch image two, and generate checkpoint evidence."
  (let* ((work (make-temp-file "benedict-milestone-a-" t))
         (store (expand-file-name "store/" work))
         (project (expand-file-name "project/" work))
         (result (expand-file-name "image-two.sexp" work))
         (evidence-dir (expand-file-name "docs/milestone-a-dogfood/" milestone-a-root))
         (evidence (expand-file-name "checkpoint.sexp" evidence-dir))
         (fixture (expand-file-name "dogfood-extension.el" project))
         (content ";;; dogfood-extension.el --- Dogfood fixture  -*- lexical-binding: t; -*-\n(provide 'dogfood-extension)\n;;; dogfood-extension.el ends here\n")
         (benedict-store-directory store)
         (milestone-a--sanitize-roots
          `((,milestone-a-root . "<repo>/")
            (,(file-name-as-directory work) . "<work>/")
            (,(file-name-as-directory (getenv "HOME")) . "<home>/")))
         (script `(((:tool-call write-file
                    (:path ,fixture :content ,content :expected_identity "missing")))
                   ((:text "Extension implemented."))))
         (first (milestone-a--register script "dogfood-a"))
         (second (milestone-a--register nil "dogfood-b"))
         (benedict-distro-default-extensions
          '((process . nil) (approvals . ((write . allow))) (models . nil))))
    (make-directory project t)
    (with-file-modes #o700 (make-directory store t))
    (unwind-protect
        (let* ((workspace (benedict-distro-new-project-session
                           :directory project :model first))
               (session (benedict-workspace-session workspace)))
          (benedict-session-submit session "Implement a small extension.")
          (milestone-a--drain-session session)
          (let* ((tool-entry (seq-find (lambda (entry)
                                         (eq (benedict-entry-role entry) 'tool-result))
                                       (benedict-session-path session)))
                 (diff (benedict-block-get (car (benedict-entry-content tool-entry))
                                           :content))
                 (test-job (milestone-a--wait-job
                            session (benedict-process-start
                                     session :cwd milestone-a-root
                                     :argv '("nix" "run" ".#test"))))
                 (lint-job (milestone-a--wait-job
                            session (benedict-process-start
                                     session :cwd milestone-a-root
                                     :argv '("nix" "run" ".#lint")))))
            (unless (and (zerop (plist-get test-job :exit-status))
                         (zerop (plist-get lint-job :exit-status)))
              (error "Milestone commands failed: %S %S" test-job lint-job))
            (benedict-models-switch session second)
            (benedict-store-close (benedict-store-for-session session)
                                  (benedict-session-head session))
            (let* ((note (car (last (benedict-session-path session))))
                   (session-id (benedict-session-id session))
                   (emacs (expand-file-name invocation-name invocation-directory))
                   (status (call-process
                            emacs nil nil nil "-Q" "--batch"
                            "-l" load-file-name "--eval"
                            (format "(milestone-a--image-two %S %S %S %S)"
                                    store project result session-id))))
              (unless (and (integerp status) (zerop status) (file-exists-p result))
                (error "Second image failed: %S" status))
              (let ((image-two (with-temp-buffer
                                 (insert-file-contents result)
                                 (read (current-buffer)))))
                (milestone-a--write
                 evidence
                 (list :format 1 :generated-by "scripts/milestone-a-dogfood.el"
                       :session-id "sanitized"
                       :images '((:id "image-1") (:id "image-2" :separate-process t))
                       :structured-edit
                       (list :tool 'write-file :path "dogfood-extension.el"
                             :disk-match (equal (with-temp-buffer
                                                  (insert-file-contents fixture)
                                                  (buffer-string)) content)
                             :result-diff (milestone-a--bounded diff))
                       :processes
                       (cl-mapcar (lambda (job alias)
                                 (list :job-id alias
                                       :command (plist-get job :command)
                                       :status (plist-get job :status)
                                       :exit-status (plist-get job :exit-status)
                                       :stdout-artifact (concat alias "-stdout.log")
                                       :stderr-artifact (concat alias "-stderr.log")
                                       :stdout (milestone-a--bounded
                                                (plist-get job :stdout))
                                       :stderr (milestone-a--bounded
                                                (plist-get job :stderr))))
                               (list test-job lint-job) '("job-1" "job-2"))
                       :switch (benedict-entry-meta-get note :benedict-model-switch)
                       :resume image-two))))))
      (delete-directory work t))))

(when noninteractive
  (unless (member "--eval" command-line-args)
    (milestone-a--image-one)))

(provide 'milestone-a-dogfood)
;;; milestone-a-dogfood.el ends here
