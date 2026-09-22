;;; benedict-skills-test.el --- Agent Skill behavior  -*- lexical-binding: t; -*-

;;; Commentary:
;; Outside-in coverage for B1 discovery, loading, persistence, and policy.

;;; Code:

(require 'ert)
(require 'test-helper)

(defun benedict-skills-test--write-skill (base name description body)
  "Write skill NAME below BASE with DESCRIPTION and BODY, returning its dir."
  (let ((directory (expand-file-name name base)))
    (make-directory directory t)
    (write-region (format "---\ndescription: %s\n---\n%s" description body)
                  nil (expand-file-name "SKILL.md" directory) nil 'silent)
    directory))

(cl-defmacro benedict-skills-test--with-directories ((root user) &rest body)
  "Create temporary ROOT and USER skill trees, evaluate BODY, then remove them."
  (declare (indent 1) (debug ((symbolp symbolp) body)))
  `(let ((,root (file-name-as-directory (make-temp-file "benedict-skill-project-" t)))
         (,user (file-name-as-directory (make-temp-file "benedict-skill-user-" t))))
     (unwind-protect (progn ,@body)
       (delete-directory ,root t)
       (delete-directory ,user t))))

(defun benedict-skills-test--session (root user)
  "Return a session attached to ROOT and USER skill directories."
  (let ((session (benedict-session-create)))
    (benedict-session-put session :benedict-project-root root)
    (benedict-skills-attach session root (list :user-directory user))
    session))

(ert-deftest benedict-skills-discovers-project-and-user-with-stable-collisions ()
  "Project definitions win by default while explicit user selection remains possible."
  (benedict-skills-test--with-directories (root user)
    (let ((project (expand-file-name ".agents/skills/" root)))
      (benedict-skills-test--write-skill project "shared" "project copy" "PROJECT")
      (benedict-skills-test--write-skill user "shared" "user copy" "USER")
      (benedict-skills-test--write-skill user "personal" "personal work" "PERSONAL")
      (let* ((session (benedict-skills-test--session root user))
             (listed (benedict-skills-list session)))
        (should (equal (mapcar (lambda (item)
                                (list (plist-get item :name) (plist-get item :source)))
                              listed)
                       '(("shared" project) ("personal" user))))
        (should (string-match-p "PROJECT"
                                (benedict-skill-body
                                 (benedict-skills-load session "shared"))))
        (should (string-match-p "USER"
                                (benedict-skill-body
                                 (benedict-skills-load session "shared" 'user))))))))

(ert-deftest benedict-skills-reports-malformed-and-refreshes-new-entries ()
  "Malformed definitions stay visible as diagnostics and refresh finds additions."
  (benedict-skills-test--with-directories (root user)
    (let* ((project (expand-file-name ".agents/skills/" root))
           (broken (expand-file-name "broken" project))
           (session (benedict-skills-test--session root user)))
      (make-directory broken t)
      (write-region "# missing front matter" nil (expand-file-name "SKILL.md" broken)
                    nil 'silent)
      (should-not (benedict-skills-list session))
      (should (string-match-p "front matter"
                              (plist-get (car (benedict-skills-errors session)) :message)))
      (benedict-skills-test--write-skill user "later" "added later" "BODY")
      (should (equal (plist-get (car (benedict-skills-list session)) :name) "later")))))

(ert-deftest benedict-skills-discovery-does-not-read-instruction-bodies ()
  "Catalog refresh uses only the bounded front-matter reader."
  (benedict-skills-test--with-directories (root user)
    (benedict-skills-test--write-skill user "lazy" "discover cheaply"
                                       (make-string 50000 ?x))
    (let ((session (benedict-session-create))
          body-read)
      (benedict-session-put session :benedict-project-root root)
      (benedict-session-put session :benedict-skills-user-directory user)
      (cl-letf (((symbol-function 'benedict-skills--read-text)
                 (lambda (_file) (setq body-read t) (error "body read"))))
        (should (equal (plist-get (car (benedict-skills-list session)) :name)
                       "lazy"))
        (should-not (benedict-skill-identity
                     (car (plist-get (benedict-skills--state session) :skills)))))
      (should-not body-read))))

(ert-deftest benedict-skills-resources-are-relative-and-contained ()
  "Supporting resources resolve inside their selected skill directory only."
  (benedict-skills-test--with-directories (root user)
    (let* ((directory (benedict-skills-test--write-skill
                       user "helper" "has resources" "BODY"))
           (resource (expand-file-name "references/example.txt" directory))
           (outside (expand-file-name "outside.txt" user))
           (session (benedict-skills-test--session root user)))
      (make-directory (file-name-directory resource) t)
      (write-region "inside" nil resource nil 'silent)
      (write-region "outside" nil outside nil 'silent)
      (should (equal (benedict-skills-resource-path session "helper"
                                                    "references/example.txt")
                     (file-truename resource)))
      (should-error (benedict-skills-resource-path session "helper" "../outside.txt")
                    :type 'benedict-skills-resource-error))))

(ert-deftest benedict-skills-loading-keeps-bundled-lisp-inert ()
  "Loading instructions never evaluates adjacent Lisp or instruction forms."
  (benedict-skills-test--with-directories (root user)
    (let* ((directory (benedict-skills-test--write-skill
                       user "inert" "do not execute"
                       "(setq benedict-skills-test--executed t)"))
           (benedict-skills-test--executed nil)
           (session (benedict-skills-test--session root user)))
      (write-region "(setq benedict-skills-test--executed t)" nil
                    (expand-file-name "script.el" directory) nil 'silent)
      (benedict-skills-load session "inert")
      (should-not benedict-skills-test--executed))))

(ert-deftest benedict-skills-resume-reloads-changed-instructions-visibly ()
  "A resumed selection records and uses current instructions when bytes changed."
  (benedict-test-with-clean-registries
    (benedict-test-with-store-dir store-dir
      (benedict-skills-test--with-directories (root user)
        (let* ((project (expand-file-name ".agents/skills/" root))
               (directory (benedict-skills-test--write-skill
                           project "changing" "changes" "OLD"))
               (model (benedict-provider-fake-model (benedict-provider-fake-script nil)))
               (benedict-workspace-extension-assemblers nil))
          (benedict-workspace-register-extension
           'skills #'benedict-skills-attach #'benedict-skills-detach)
          (let* ((workspace (benedict-workspace-create
                             :directory root :model model
                             :extensions (list (cons 'skills
                                                     (list :user-directory user)))))
                 (session (benedict-workspace-session workspace))
                 (id (benedict-session-id session)))
            (benedict-skills-load session "changing")
            (write-region "---\ndescription: changes\n---\nNEW" nil
                          (expand-file-name "SKILL.md" directory) nil 'silent)
            (let* ((resumed (benedict-workspace-resume id))
                   (again (benedict-workspace-session resumed))
                   (notes (seq-filter
                           (lambda (entry)
                             (benedict-entry-meta-get entry :benedict-skill))
                           (benedict-session-path again))))
              (should (= (length notes) 2))
              (should (string-match-p "Reloaded changed Skill instructions"
                                      (benedict-entry-text (car (last notes)))))
              (should (string-match-p "NEW"
                                      (benedict-skill-body
                                       (car (benedict-skills-selected again))))))))))))

(ert-deftest benedict-skills-prepare-drops-invalid-selection-and-can-restore-it ()
  "Deleted or malformed skills leave active context in the same request."
  (benedict-skills-test--with-directories (root user)
    (let* ((directory (benedict-skills-test--write-skill
                       user "volatile" "may change" "BODY"))
           (file (expand-file-name "SKILL.md" directory))
           (session (benedict-skills-test--session root user)))
      (benedict-skills-load session "volatile")
      (cl-labels ((prepare ()
                    (let ((benedict-current-session session) result)
                      (benedict-skills--prepare
                       (list :entries (benedict-session-path session))
                       (lambda (request) (setq result request)) #'ignore)
                      result)))
        (delete-file file)
        (let ((request (prepare)))
          (should-not (benedict-skills-selected session))
          (should-not (seq-some #'benedict-skills--origin
                                (plist-get request :entries))))
        (write-region "not front matter" nil file nil 'silent)
        (let ((request (prepare)))
          (should-not (benedict-skills-selected session))
          (should-not (seq-some #'benedict-skills--origin
                                (plist-get request :entries))))
        (write-region "---\ndescription: may change\n---\nRESTORED" nil file nil 'silent)
        (let ((request (prepare)))
          (should (= (length (benedict-skills-selected session)) 1))
          (should (seq-some #'benedict-skills--origin
                            (plist-get request :entries)))
          (should (string-match-p "RESTORED"
                                  (benedict-skill-body
                                   (car (benedict-skills-selected session))))))))))

(ert-deftest benedict-skills-resource-read-is-classified-for-terminal-approval ()
  "A user skill resource is reviewed as its exact outside-root path."
  (benedict-skills-test--with-directories (root user)
    (let* ((directory (benedict-skills-test--write-skill
                       user "external" "outside resource" "BODY"))
           (resource (expand-file-name "data.txt" directory))
           (session (benedict-skills-test--session root user)) routed)
      (write-region "secret" nil resource nil 'silent)
      (let* ((benedict-current-session session)
             (invocation (benedict-invocation-create
                          :name 'read-skill-resource
                          :arguments '(:name "external" :relative "data.txt")
                          :tool (benedict-tool-get 'read-skill-resource))))
        (benedict-skills--route-resource invocation (lambda (value) (setq routed value))))
      (let* ((state (benedict-approvals--state-create
                     :root (file-name-as-directory (file-truename root))))
             (classification (benedict-approvals--classification routed state)))
        (should (eq (car classification) 'outside-root))
        (should (equal (cadr classification) (file-truename resource)))))))

(provide 'benedict-skills-test)
;;; benedict-skills-test.el ends here
