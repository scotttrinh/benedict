;;; benedict-distro-safety-test.el --- Restored project boundaries  -*- lexical-binding: t; -*-

;;; Code:
(require 'ert)
(require 'test-helper)
(require 'benedict-distro)

(defconst benedict-distro-safety-test--tools (benedict-tool-list)
  "Tool objects loaded before test registry isolation.")

(defun benedict-distro-safety-test--register-tools ()
  "Register distro tools in the isolated registry."
  (dolist (tool benedict-distro-safety-test--tools)
    (benedict-tool-register tool)))

(defun benedict-distro-safety-test--skill (root body)
  "Write project skill with BODY below ROOT."
  (let ((directory (expand-file-name ".agents/skills/example" root)))
    (make-directory directory t)
    (write-region (concat "---\ndescription: example skill\n---\n" body)
                  nil (expand-file-name "SKILL.md" directory) nil 'silent)
    (write-region "resource" nil (expand-file-name "resource.txt" directory) nil 'silent)))

(ert-deftest benedict-distro-safety-restored-context ()
  "Detach and relocation omit old rules and skills, even after compaction."
  (dolist (compact '(nil t))
    (dolist (detached '(t nil))
      (benedict-test-with-clean-registries
        (benedict-distro-safety-test--register-tools)
        (benedict-test-with-manual-defer
          (benedict-test-with-store-dir store
            (let* ((root (make-temp-file "benedict-old-project-" t))
                   (replacement (make-temp-file "benedict-new-project-" t))
                   (user (make-temp-file "benedict-user-skills-" t))
                   (benedict-skills-user-directory user)
                   (script (benedict-provider-fake-script '(((:text "old reply")) ((:text "new reply")))))
                   (model (benedict-provider-fake-model script :id "context")) session id)
              (unwind-protect
                  (progn
                    (write-region "OLD-ROOT-RULE" nil (expand-file-name "AGENTS.md" root) nil 'silent)
                    (write-region "NEW-ROOT-RULE" nil (expand-file-name "AGENTS.md" replacement) nil 'silent)
                    (benedict-distro-safety-test--skill root "OLD-SKILL-BODY")
                    (benedict-distro-safety-test--skill replacement "NEW-SKILL-BODY")
                    (setq session (benedict-distro-new-session :store-directory store :directory root :model model)
                          id (benedict-session-id session))
                    (benedict-skills-load session "example" 'project)
                    (benedict-session-submit session "first")
                    (benedict-test-drain)
                    (let ((text (mapconcat #'benedict-entry-text
                                           (plist-get (benedict-provider-fake-last-request script) :entries) "\n")))
                      (should (string-match-p "OLD-ROOT-RULE" text))
                      (should (string-match-p "OLD-SKILL-BODY" text)))
                    (when compact
                      (let* ((writer (benedict-store-for-session session))
                             (path (benedict-session-path session))
                             (ids (mapcar #'benedict-entry-id path))
                             (notes (seq-filter (lambda (entry)
                                                  (and (benedict-entry-note-p entry)
                                                       (benedict-entry-context-p entry))) path)))
                        (should (= (length notes) 2))
                        (benedict-store-publish-summary
                         writer (copy-tree (benedict-store-cursor writer)) (benedict-session-head session)
                         ids nil (mapcar #'benedict-entry-id notes)
                         (benedict-entry-create :role 'note :content "summary"))))
                    (benedict-store-close-session session)
                    (let ((original (symbol-function 'benedict-project--instruction-files)))
                      (cl-letf (((symbol-function 'benedict-project--instruction-files)
                                 (lambda (&rest args)
                                   (when detached (error "detached discovery"))
                                   (apply original args))))
                        (setq session (benedict-distro-resume-session
                                       id :store-directory store :model model
                                       :directory (unless detached replacement)))
                        (when detached (should-not (benedict-project-active-instructions session)))
                        (should-not (benedict-skills-selected session))
                        (should-error (benedict-skills-resource-path session "example" "resource.txt" 'project)
                                      :type 'benedict-skills-resource-error)
                        (benedict-session-submit session "continue")
                        (benedict-test-drain)
                        (when detached
                          (should-not (benedict-project-record-access session (expand-file-name "file" root)))
                          (should-not (benedict-project-check-mutation session (expand-file-name "file" root))))))
                    (let ((text (mapconcat #'benedict-entry-text
                                           (plist-get (benedict-provider-fake-last-request script) :entries) "\n")))
                      (should-not (string-match-p "OLD-ROOT-RULE" text))
                      (should-not (string-match-p "OLD-SKILL-BODY" text))
                      (if detached
                          (should-not (string-match-p "NEW-ROOT-RULE" text))
                        (should (string-match-p "NEW-ROOT-RULE" text))))
                    (should-not (benedict-skills-selected session))
                    (should-error (benedict-skills-resource-path session "example" "resource.txt" 'project)
                                  :type 'benedict-skills-resource-error)
                    (benedict-store-close-session session))
                (delete-directory root t)
                (delete-directory replacement t)
                (delete-directory user t)))))))))

(ert-deftest benedict-distro-safety-saved-root-is-not-rediscovered ()
  "Resuming retains a saved standalone root after its parent becomes a project."
  (benedict-test-with-clean-registries
    (benedict-distro-safety-test--register-tools)
    (benedict-test-with-manual-defer
      (benedict-test-with-store-dir store
        (let* ((parent (file-name-as-directory (make-temp-file "benedict-parent-" t)))
               (root (expand-file-name "standalone/" parent))
               (outside (expand-file-name "other-file" parent))
               (script (benedict-provider-fake-script
                        `(((:tool-call read-file (:path ,outside))) ((:text "done")))))
               (model (benedict-provider-fake-model script :id "root"))
               (calls 0) session id head category)
          (unwind-protect
              (progn
                (make-directory root t)
                (write-region "outside" nil outside nil 'silent)
                (cl-letf (((symbol-function 'project-current)
                           (lambda (&rest _) (cl-incf calls) nil)))
                  (setq session (benedict-distro-new-session :store-directory store :directory root :model model)
                        id (benedict-session-id session))
                  (should (= calls 1)))
                (setq calls 0)
                (benedict-store-close-session session)
                (setq head (benedict-transcript-head (benedict-store-load id :directory store)))
                (cl-letf (((symbol-function 'project-current)
                           (lambda (&rest _) (cl-incf calls) (cons 'transient parent))))
                  (setq session (benedict-distro-resume-session id :store-directory store :model model))
                  (should (= calls 0))
                  (should (equal (benedict-session-get session :benedict-project-root) root))
                  (should (equal (benedict-session-head session) head))
                  (benedict-approvals-set-presenter
                   session (lambda (request respond)
                             (setq category (benedict-approval-request-category request))
                             (funcall respond (benedict-approval-request-id request) 'deny)))
                  (benedict-session-submit session "read outside")
                  (benedict-test-drain)
                  (should (eq category 'outside-root))
                  (should (= calls 0)))
                (benedict-store-close-session session)
                (setq head (benedict-transcript-head (benedict-store-load id :directory store)))
                (cl-letf (((symbol-function 'project-current)
                           (lambda (&rest _) (cl-incf calls) (cons 'transient parent))))
                  (setq session (benedict-distro-resume-session
                                 id :store-directory store :model model :directory root))
                  (should (= calls 1))
                  (should (equal (benedict-session-get session :benedict-project-root) parent))
                  (should-not (equal (benedict-session-head session) head))
                  (should (equal (benedict-project-history-root (benedict-session-path session)) parent)))
                (benedict-store-close-session session))
            (delete-directory parent t)))))))

(provide 'benedict-distro-safety-test)
;;; benedict-distro-safety-test.el ends here
