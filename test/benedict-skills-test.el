;;; benedict-skills-test.el --- Agent Skill behavior  -*- lexical-binding: t; -*-

;;; Commentary:
;; Outside-in coverage for B1 discovery, loading, persistence, and policy.

;;; Code:

(require 'ert)
(require 'test-helper)
(require 'benedict-distro)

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
      (cl-letf (((symbol-function 'benedict-skills--read-snapshot)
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
      (benedict-skills-load session "helper")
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
               (configure (lambda (session)
                            (benedict-skills-attach session root
                                                    (list :user-directory user)))))
          (let* ((session (benedict-distro-new-session
                           :directory root :model model :configure configure))
                 (id (benedict-session-id session)))
            (benedict-skills-load session "changing")
            (benedict-store-close-session session)
            (write-region "---\ndescription: changes\n---\nNEW" nil
                          (expand-file-name "SKILL.md" directory) nil 'silent)
            (let* ((again (benedict-distro-resume-session id :model model
                                                           :configure configure))
                   (notes (seq-filter
                           (lambda (entry)
                             (benedict-entry-meta-get entry :benedict-skill))
                           (benedict-session-path again))))
              (should (= (length notes) 2))
              (should (string-match-p "Reloaded changed Skill instructions"
                                      (benedict-entry-text (car (last notes)))))
              (should (string-match-p "NEW"
                                      (benedict-skill-body
                                       (car (benedict-skills-selected again)))))
              (let* ((selected (car (benedict-skills-selected again)))
                     (decoded (benedict-skill-body selected))
                     (identity (benedict-skill-identity selected))
                     (coding-system-for-write 'utf-8-dos))
                (write-region decoded nil (expand-file-name "SKILL.md" directory)
                              nil 'silent)
                (benedict-store-close-session again)
                (let* ((encoded-session (benedict-distro-resume-session
                                         id :model model :configure configure))
                       (encoded (car (benedict-skills-selected encoded-session))))
                  (should (equal (benedict-skill-body encoded) decoded))
                  (should-not (equal (benedict-skill-identity encoded) identity))
                  (should (string-match-p
                           "Reloaded changed Skill instructions"
                           (benedict-entry-text
                            (car (last (seq-filter
                                        (lambda (entry)
                                          (benedict-entry-meta-get entry
                                                                   :benedict-skill))
                                        (benedict-session-path encoded-session)))))))
                  (benedict-store-close-session encoded-session))
                (cl-letf (((symbol-function 'benedict-skills--read-snapshot)
                           (lambda (_file) (signal 'file-error '("unreadable")))))
                  (let ((unreadable-session (benedict-distro-resume-session
                                             id :model model :configure configure)))
                    (should-not (benedict-skills-selected unreadable-session))
                    (let* ((entries (benedict-skills--filter
                                     (benedict-session-path unreadable-session)
                                     unreadable-session))
                           (last-event (car (last (seq-filter #'benedict-skills--origin entries)))))
                      (should (plist-get (benedict-skills--origin last-event) :inactive))
                      (should (string-match-p "no longer active" (benedict-entry-text last-event))))
                    (benedict-store-close-session unreadable-session)))))))))))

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
          (should (plist-get (benedict-skills--origin
                              (car (last (plist-get request :entries)))) :inactive)))
        (write-region "not front matter" nil file nil 'silent)
        (let ((request (prepare)))
          (should-not (benedict-skills-selected session))
          (should (plist-get (benedict-skills--origin
                              (car (last (plist-get request :entries)))) :inactive)))
        (write-region "---\ndescription: may change\n---\nRESTORED" nil file nil 'silent)
        (let ((request (prepare)))
          (should (= (length (benedict-skills-selected session)) 1))
          (should (seq-some #'benedict-skills--origin
                            (plist-get request :entries)))
          (should (string-match-p "RESTORED"
                                  (benedict-skill-body
                                   (car (benedict-skills-selected session))))))
        (cl-letf (((symbol-function 'benedict-skills--read-snapshot)
                   (lambda (_file) (signal 'file-error '("unreadable")))))
          (let ((request (prepare)))
            (should-not (benedict-skills-selected session))
            (should (plist-get (benedict-skills--origin
                                (car (last (plist-get request :entries)))) :inactive))))
        (should (= (length (benedict-skills-selected session)) 0))
        (prepare)
        (should (= (length (benedict-skills-selected session)) 1))))))

(ert-deftest benedict-skills-load-body-and-identity-share-one-snapshot ()
  "A rewrite after the one read cannot mix old body with new identity."
  (benedict-skills-test--with-directories (root user)
    (let* ((old "---\ndescription: coherent\n---\nOLD")
           (new "---\ndescription: coherent\n---\nNEW")
           (directory (benedict-skills-test--write-skill
                       user "coherent" "coherent" "OLD"))
           (file (file-truename (expand-file-name "SKILL.md" directory)))
           (session (benedict-skills-test--session root user))
           (original (symbol-function 'insert-file-contents-literally))
           (reads 0))
      (cl-letf (((symbol-function 'insert-file-contents-literally)
                 (lambda (path &optional visit beg end replace)
                   (prog1 (funcall original path visit beg end replace)
                     (when (and (equal path file) (null beg) (null end))
                       (cl-incf reads)
                       (write-region new nil file nil 'silent))))))
        (let ((skill (benedict-skills-load session "coherent")))
          (should (= reads 1))
          (should (equal (benedict-skill-body skill) old))
          (should (equal (benedict-skill-identity skill)
                         (secure-hash 'sha256 old)))))
      (let ((skill (benedict-skills-load session "coherent")))
        (should (equal (benedict-skill-body skill) new))
        (should (equal (benedict-skill-identity skill)
                       (secure-hash 'sha256 new)))))))

(ert-deftest benedict-skills-load-decoded-instructions-without-text-properties ()
  "Decoding a non-UTF-8 skill does not attach charset properties to the body."
  (benedict-skills-test--with-directories (root user)
    (let ((coding-system-for-write 'iso-2022-jp)
          (session (benedict-skills-test--session root user)))
      (benedict-skills-test--write-skill user "japanese" "instructions" "日本")
      (let ((body (benedict-skill-body (benedict-skills-load session "japanese"))))
        (should (equal-including-properties
                 body "---\ndescription: instructions\n---\n日本"))))))

(ert-deftest benedict-skills-resource-tool-decodes-utf-16-with-bom ()
  "The resource tool uses normal Emacs file decoding for a UTF-16 resource."
  (benedict-test-with-clean-registries
    (benedict-skills-test--with-directories (root user)
      (let* ((directory (benedict-skills-test--write-skill
                         user "encoded" "read encoded data" "BODY"))
             (resource (expand-file-name "data.txt" directory))
             (session (benedict-skills-test--session root user))
             (benedict-current-session session)
             result)
        (let ((coding-system-for-write 'utf-16le-with-signature))
          (write-region "日本" nil resource nil 'silent))
        (benedict-skills-load session "encoded")
        (benedict-tool-execute
         (benedict-invocation-create
          :name 'read-skill-resource :tool (benedict-tool-get 'read-skill-resource)
          :arguments (list :name "encoded" :relative "data.txt"
                           :path (file-truename resource)))
         (lambda (value) (setq result value)))
        (should (equal-including-properties
                 (plist-get (benedict-tool-result-value-meta result) :content) "日本"))))))

(ert-deftest benedict-skills-resource-read-is-classified-for-terminal-approval ()
  "A user skill resource is reviewed as its exact outside-root path."
  (benedict-skills-test--with-directories (root user)
    (let* ((directory (benedict-skills-test--write-skill
                       user "external" "outside resource" "BODY"))
           (resource (expand-file-name "data.txt" directory))
           (session (benedict-skills-test--session root user)) routed)
      (write-region "secret" nil resource nil 'silent)
      (benedict-skills-load session "external")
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

(ert-deftest benedict-skills-resources-require-current-active-selection ()
  "Direct and routed resource access reject unselected and stale skills."
  (benedict-skills-test--with-directories (root user)
    (let* ((directory (benedict-skills-test--write-skill
                       user "guarded" "guard resources" "BODY"))
           (file (expand-file-name "SKILL.md" directory))
           (resource (expand-file-name "data.txt" directory))
           (session (benedict-skills-test--session root user)))
      (write-region "data" nil resource nil 'silent)
      (should-error (benedict-skills-resource-path session "guarded" "data.txt")
                    :type 'benedict-skills-resource-error)
      (let ((benedict-current-session session) routed)
        (benedict-skills--route-resource
         (benedict-invocation-create
          :name 'read-skill-resource
          :arguments '(:name "guarded" :relative "data.txt"))
         (lambda (value) (setq routed value)))
        (should (benedict-invocation-blocked-p routed)))
      (benedict-skills-load session "guarded")
      (should (equal (benedict-skills-resource-path session "guarded" "data.txt")
                     (file-truename resource)))
      (delete-file file)
      (should-error (benedict-skills-resource-path session "guarded" "data.txt")
                    :type 'benedict-skills-resource-error)
      (let ((benedict-current-session session) routed)
        (benedict-skills--route-resource
         (benedict-invocation-create
          :name 'read-skill-resource
          :arguments '(:name "guarded" :relative "data.txt"))
         (lambda (value) (setq routed value)))
        (should (benedict-invocation-blocked-p routed))))))

(ert-deftest benedict-skills-front-matter-read-stops-at-body-boundary ()
  "Discovery reads exactly through the closing delimiter and honors its limit."
  (benedict-skills-test--with-directories (root user)
    (let* ((header "---\ndescription: bounded\n---\n")
           (directory (expand-file-name "bounded" user))
           (file (expand-file-name "SKILL.md" directory))
           (original (symbol-function 'insert-file-contents-literally))
           ends)
      (make-directory directory t)
      (write-region (concat header "BODY-MUST-NOT-BE-READ") nil file nil 'silent)
      (let ((benedict-skills-front-matter-byte-limit (string-bytes header)))
        (cl-letf (((symbol-function 'insert-file-contents-literally)
                   (lambda (filename &optional visit beg end replace)
                     (when (equal filename (file-truename file)) (push end ends))
                     (funcall original filename visit beg end replace))))
          (should (equal (benedict-skills--read-front-matter (file-truename file))
                         header))))
      (should (= (apply #'max ends) (string-bytes header))))))

(ert-deftest benedict-skills-front-matter-rejects-unterminated-and-oversized ()
  "A missing close or a close beyond the hard header bound is malformed."
  (benedict-skills-test--with-directories (_root user)
    (let* ((directory (expand-file-name "broken" user))
           (file (expand-file-name "SKILL.md" directory)))
      (make-directory directory t)
      (write-region "---\ndescription: never closes\n" nil file nil 'silent)
      (let ((benedict-skills-front-matter-byte-limit 64))
        (should-error (benedict-skills--read-front-matter file)
                      :type 'benedict-skills-malformed))
      (write-region "---\ndescription: header is too large\n---\n" nil file nil 'silent)
      (let ((benedict-skills-front-matter-byte-limit 20))
        (should-error (benedict-skills--read-front-matter file)
                      :type 'benedict-skills-malformed)))))

(ert-deftest benedict-skills-wire-preserves-prefix-across-direct-selection ()
  "A direct skill selection appends to serialized conversation input."
  (benedict-test-with-clean-registries
    (benedict-skills-test--with-directories (root user)
      (benedict-skills-test--write-skill user "helper" "help" "HELPER-BODY")
      (let* ((script (benedict-provider-fake-script '(((:text "first answer"))
                                                       ((:text "second answer")))))
             (session (benedict-session-create :model (benedict-provider-fake-model script))))
        (benedict-session-put session :benedict-project-root root)
        (benedict-skills-attach session root (list :user-directory user))
        (benedict-test-with-manual-defer
          (benedict-session-submit session "first")
          (benedict-test-drain)
          (benedict-skills-load session "helper")
          (benedict-session-submit session "second")
          (benedict-test-drain))
        (should-not (benedict-session-last-error session))
        (let* ((requests (benedict-provider-fake-requests script))
               (bodies (mapcar (lambda (request)
                                 (json-parse-string
                                  (benedict-api-openai-responses--build
                                   request (plist-get request :model))
                                  :object-type 'plist :array-type 'list)) requests))
               (first (plist-get (car bodies) :input))
               (second (plist-get (cadr bodies) :input)))
          (should (= (length bodies) 2))
          (should (equal first (seq-take second (length first))))
          (should (string-match-p "HELPER-BODY" (prin1-to-string second))))))))

(ert-deftest benedict-skills-wire-refreshes-edit-removal-and-source-switch ()
  "Edits, removals, and explicit source changes append without duplicates."
  (benedict-test-with-clean-registries
    (benedict-skills-test--with-directories (root user)
      (let* ((project (expand-file-name ".agents/skills" root))
             (directory (benedict-skills-test--write-skill project "shared" "help" "PROJECT-OLD"))
             (file (expand-file-name "SKILL.md" directory))
             (script (benedict-provider-fake-script
                      '(((:text "1")) ((:text "2")) ((:text "3")) ((:text "4"))
                        ((:text "5")) ((:text "6")) ((:text "7")))))
             (session (benedict-session-create :model (benedict-provider-fake-model script))))
        (benedict-skills-test--write-skill user "shared" "help" "USER-NEW")
        (benedict-session-put session :benedict-project-root root)
        (benedict-skills-attach session root (list :user-directory user))
        (benedict-skills-load session "shared")
        (benedict-test-with-manual-defer
          (dolist (step '(first unchanged edit remove missing user again))
            (pcase step
              ('edit (write-region "---\ndescription: help\n---\nPROJECT-NEW" nil file nil 'silent))
              ('remove (delete-file file))
              ('user (benedict-skills-load session "shared" 'user)))
            (benedict-session-submit session (symbol-name step))
            (benedict-test-drain)))
        (should-not (benedict-session-last-error session))
        (let* ((requests (benedict-provider-fake-requests script))
               (bodies (mapcar (lambda (request)
                                 (json-parse-string
                                  (benedict-api-openai-responses--build request (plist-get request :model))
                                  :object-type 'plist :array-type 'list)) requests)))
          (should (equal (mapcar (lambda (request)
                                   (length (seq-filter #'benedict-skills--origin
                                                       (plist-get request :entries)))) requests)
                         '(1 1 2 3 3 4 4)))
          (cl-loop for (first second) on bodies while second do
                   (should (equal (plist-get first :input)
                                  (seq-take (plist-get second :input)
                                            (length (plist-get first :input)))))
                   (should (equal (plist-get first :tools) (plist-get second :tools))))
          (should (string-match-p "supersede" (prin1-to-string (nth 2 bodies))))
          (should (string-match-p "no longer active" (prin1-to-string (nth 3 bodies))))
          (should (string-match-p "USER-NEW" (prin1-to-string (nth 5 bodies)))))))))

(ert-deftest benedict-skills-only-revokes-user-skill-shadowed-by-foreign-project ()
  "A skill-only session keeps a filtered project selection from reviving user text."
  (benedict-test-with-clean-registries
    (benedict-skills-test--with-directories (root user)
      (let* ((project (expand-file-name ".agents/skills" root))
             (user-directory (benedict-skills-test--write-skill user "shared" "user" "USER-OLD"))
             (script (benedict-provider-fake-script '(((:text "first")) ((:text "second")))))
             (session (benedict-session-create :model (benedict-provider-fake-model script))))
        (benedict-skills-test--write-skill project "shared" "project" "PROJECT-SECRET")
        (write-region "resource" nil (expand-file-name "reference" user-directory) nil 'silent)
        (benedict-session-put session :benedict-project-root root)
        (benedict-skills-attach session root (list :user-directory user))
        (benedict-skills-load session "shared" 'user)
        (benedict-skills-load session "shared" 'project)
        (benedict-session-put session :benedict-project-root nil)
        (should-not (benedict-session-get session :benedict-project-instructions))
        (benedict-test-with-manual-defer
          (dolist (prompt '("first" "second"))
            (benedict-session-submit session prompt)
            (benedict-test-drain)
            (should-not (benedict-session-last-error session))
            (should-not (benedict-skills-selected session))
            (should-error (benedict-skills-resource-path session "shared" "reference" 'user)
                          :type 'benedict-skills-resource-error)
            (let* ((request (benedict-provider-fake-last-request script))
                   (wire (benedict-api-openai-responses--build request (plist-get request :model))))
              (should (string-match-p "USER-OLD" wire))
              (should (string-match-p "Skill shared is no longer selected" wire))
              (should-not (string-match-p "PROJECT-SECRET" wire))
              (should-not (string-match-p (regexp-quote (file-truename root)) wire))
              (should (= 1 (cl-count-if
                            (lambda (entry)
                              (benedict-entry-meta-get entry :benedict-skill-revocation))
                            (plist-get request :entries)))))))))))

(ert-deftest benedict-skills-reconciles-final-filtered-chronology ()
  "Filtering or rewriting a revocation cannot reactivate old instructions."
  (dolist (mode '(remove tamper strip move-start move-end))
    (benedict-test-with-clean-registries
      (benedict-skills-test--with-directories (root user)
      (let* ((other (file-name-as-directory (make-temp-file "benedict-skill-filter-other-" t)))
             (script (benedict-provider-fake-script
                      '(((:text "first")) ((:text "second")) ((:text "third"))
                        ((:tool-call load-skill (:name "shared") :id "one")
                         (:tool-call load-skill (:name "helper") :id "two"))
                        ((:text "done")))))
             (session (benedict-session-create :model (benedict-provider-fake-model script)
                                               :tools benedict-skills-test--tools)))
        (unwind-protect
            (progn
              (benedict-skills-test--write-skill user "helper" "helper" "HELPER")
              (benedict-skills-test--write-skill (expand-file-name ".agents/skills" root)
                                                 "shared" "a" "A-OLD")
              (benedict-skills-test--write-skill (expand-file-name ".agents/skills" other)
                                                 "shared" "b" "B-SECRET")
              (benedict-project-bind session root nil t)
              (benedict-skills-attach session root (list :user-directory user))
              (benedict-skills-load session "shared" 'project)
              (benedict-project-bind session other nil t)
              (benedict-skills-load session "shared" 'project)
              (benedict-project-bind session root nil t)
              (benedict-test-with-manual-defer
                (benedict-session-submit session "first")
                (benedict-test-drain)
                (let* ((first (benedict-provider-fake-last-request script))
                       (first-wire (benedict-api-openai-responses--build first (plist-get first :model)))
                       (previous-input (plist-get (json-parse-string first-wire :object-type 'plist :array-type 'list)
                                                  :input))
                       (revocation (seq-find (lambda (entry)
                                               (benedict-entry-meta-get entry :benedict-skill-revocation))
                                             (plist-get first :entries))))
                  (should revocation)
                  (benedict-session-add-hook
                   session 'benedict-context-filter-functions
                   (lambda (entries _session)
                     (if (memq mode '(move-start move-end))
                         (let ((marker (seq-find (lambda (entry)
                                                  (benedict-entry-meta-get entry :benedict-skill-revocation))
                                                entries))
                               (ordinary (seq-remove (lambda (entry)
                                                       (benedict-entry-meta-get entry :benedict-skill-revocation))
                                                     entries)))
                           (if (eq mode 'move-start) (append (list marker) ordinary)
                             (append ordinary (list marker))))
                       (delq nil
                             (mapcar (lambda (entry)
                                       (if (not (benedict-entry-meta-get entry :benedict-skill-revocation))
                                           entry
                                         (pcase mode
                                           ('remove nil)
                                           ('tamper (benedict-entry-with entry :content "rewritten"))
                                           ('strip (benedict-entry-with-meta entry :benedict-skill-revocation nil)))))
                                     entries)))) 200)
                  (dolist (prompt '("second" "third"))
                    (benedict-session-submit session prompt)
                    (benedict-test-drain)
                    (should-not (benedict-session-last-error session))
                    (let* ((request (benedict-provider-fake-last-request script))
                           (wire (benedict-api-openai-responses--build request (plist-get request :model)))
                           (input (plist-get (json-parse-string wire :object-type 'plist :array-type 'list) :input)))
                      (should (equal previous-input (seq-take input (length previous-input))))
                      (setq previous-input input)
                      (should (string-match-p "A-OLD" wire))
                      (should (string-match-p "Skill shared is no longer selected" wire))
                      (should-not (string-match-p "B-SECRET" wire))
                      (should (= 1 (cl-count (benedict-entry-id revocation)
                                             (plist-get request :entries)
                                             :key #'benedict-entry-id :test #'equal)))
                      (should (= 1 (cl-count-if
                                    (lambda (entry)
                                      (benedict-entry-meta-get entry :benedict-skill-revocation))
                                    (benedict-session-path session))))))
                  (when (eq mode 'remove)
                    (benedict-session-submit session "reselect with two calls")
                    (benedict-test-drain)
                    (should-not (benedict-session-last-error session))
                    (let* ((requests (benedict-provider-fake-requests script))
                           (before (nth 3 requests))
                           (after (nth 4 requests))
                           (before-wire (benedict-api-openai-responses--build before (plist-get before :model)))
                           (after-wire (benedict-api-openai-responses--build after (plist-get after :model)))
                           (before-input (plist-get (json-parse-string before-wire :object-type 'plist :array-type 'list) :input))
                           (after-input (plist-get (json-parse-string after-wire :object-type 'plist :array-type 'list) :input))
                           (outputs (seq-filter (lambda (item)
                                                  (equal (plist-get item :type) "function_call_output"))
                                                after-input)))
                      (should (= 5 (length requests)))
                      (should (string-match-p "Skill shared is no longer selected" (prin1-to-string (nth 2 before-input))))
                      (should (equal before-input (seq-take after-input (length before-input))))
                      (should (equal (mapcar (lambda (item) (plist-get item :call_id)) outputs) '("one" "two")))
                      (should (equal (sort (mapcar #'benedict-skill-name (benedict-skills-selected session)) #'string<)
                                     '("helper" "shared")))
                      (should-not (string-match-p "B-SECRET" after-wire))
                      (should-not (string-match-p "No result provided" after-wire)))))))
          (delete-directory other t)))))))

(ert-deftest benedict-skills-ambiguous-filters-do-not-move-user-content ()
  "Reordered or ID-colliding user entries cannot be silently moved or removed."
  (dolist (mode '(reordered collision unanchored partially-unanchored))
    (benedict-test-with-clean-registries
      (benedict-skills-test--with-directories (root user)
        (let* ((other (file-name-as-directory (make-temp-file "benedict-skill-ambiguous-" t)))
               (script (benedict-provider-fake-script '(((:text "first")) ((:text "must not dispatch")))))
               (session (benedict-session-create :model (benedict-provider-fake-model script))))
          (unwind-protect
              (progn
                (benedict-skills-test--write-skill (expand-file-name ".agents/skills" root)
                                                   "shared" "a" "A-OLD")
                (benedict-skills-test--write-skill (expand-file-name ".agents/skills" other)
                                                   "shared" "b" "B-SECRET")
                (benedict-project-bind session root nil t)
                (benedict-skills-attach session root (list :user-directory user))
                (benedict-skills-load session "shared" 'project)
                (benedict-project-bind session other nil t)
                (benedict-skills-load session "shared" 'project)
                (benedict-project-bind session root nil t)
                (benedict-test-with-manual-defer
                  (benedict-session-submit session "first user")
                  (benedict-test-drain)
                  (benedict-session-add-hook
                   session 'benedict-context-filter-functions
                   (lambda (entries _session)
                     (pcase mode
                       ('reordered
                        (reverse (seq-remove (lambda (entry)
                                               (benedict-entry-meta-get entry :benedict-skill-revocation))
                                             entries)))
                       ('collision
                        (mapcar (lambda (entry)
                                  (if (benedict-entry-meta-get entry :benedict-skill-revocation)
                                      (benedict-entry-with entry :role 'user :content "USER-CONTENT")
                                    entry)) entries))
                       ('unanchored
                        (mapcar (lambda (entry) (benedict-entry-with entry :id nil))
                                (seq-remove (lambda (entry)
                                              (benedict-entry-meta-get entry :benedict-skill-revocation))
                                            entries)))
                       ('partially-unanchored
                        (mapcar (lambda (entry)
                                  (if (equal (benedict-entry-text entry) "first user")
                                      (benedict-entry-with entry :id nil) entry))
                                (seq-remove (lambda (entry)
                                              (benedict-entry-meta-get entry :benedict-skill-revocation))
                                            entries))))) 200)
                  (benedict-session-submit session "second user")
                  (benedict-test-drain))
                (should (= 1 (length (benedict-provider-fake-requests script))))
                (should (eq (car (benedict-session-last-error session)) 'benedict-skills-error))
                (should (equal (mapcar #'benedict-entry-text
                                       (seq-filter #'benedict-entry-user-p (benedict-session-path session)))
                               '("first user" "second user"))))
            (delete-directory other t)))))))

(ert-deftest benedict-skills-safe-filter-reordering-preserves-user-order ()
  "Restoration preserves a filter's same-side user ordering and later prefixes."
  (benedict-test-with-clean-registries
    (benedict-skills-test--with-directories (root user)
      (let* ((other (file-name-as-directory (make-temp-file "benedict-skill-reorder-" t)))
             (script (benedict-provider-fake-script
                      '(((:text "first")) ((:text "second")) ((:text "third")))))
             (session (benedict-session-create :model (benedict-provider-fake-model script))))
        (unwind-protect
            (progn
              (benedict-skills-test--write-skill (expand-file-name ".agents/skills" root)
                                                 "shared" "a" "A-OLD")
              (benedict-skills-test--write-skill (expand-file-name ".agents/skills" other)
                                                 "shared" "b" "B-SECRET")
              (benedict-project-bind session root nil t)
              (benedict-skills-attach session root (list :user-directory user))
              (benedict-skills-load session "shared" 'project)
              (benedict-project-bind session other nil t)
              (benedict-skills-load session "shared" 'project)
              (benedict-project-bind session root nil t)
              (let ((one (benedict-session-append session (benedict-entry-create :role 'user :content "BEFORE-ONE")))
                    (two (benedict-session-append session (benedict-entry-create :role 'user :content "BEFORE-TWO"))))
                (benedict-test-with-manual-defer
                  (benedict-session-submit session "first")
                  (benedict-test-drain)
                  (benedict-session-add-hook
                   session 'benedict-context-filter-functions
                   (lambda (entries _session)
                     (mapcar (lambda (entry)
                               (cond ((equal (benedict-entry-id entry) (benedict-entry-id one)) two)
                                     ((equal (benedict-entry-id entry) (benedict-entry-id two)) one)
                                     (t entry)))
                             (seq-remove (lambda (entry)
                                           (benedict-entry-meta-get entry :benedict-skill-revocation))
                                         entries))) 200)
                  (dolist (prompt '("second" "third"))
                    (benedict-session-submit session prompt)
                    (benedict-test-drain)))
                (should-not (benedict-session-last-error session))
                (let* ((requests (benedict-provider-fake-requests script))
                       (wires (mapcar (lambda (request)
                                        (benedict-api-openai-responses--build request (plist-get request :model)))
                                      requests))
                       (second (plist-get (json-parse-string (nth 1 wires) :object-type 'plist :array-type 'list) :input))
                       (third (plist-get (json-parse-string (nth 2 wires) :object-type 'plist :array-type 'list) :input)))
                  (should (= 3 (length requests)))
                  (should (< (string-match "BEFORE-TWO" (nth 1 wires))
                             (string-match "BEFORE-ONE" (nth 1 wires))
                             (string-match "Skill shared is no longer selected" (nth 1 wires))))
                  (should (equal second (seq-take third (length second)))))))
          (delete-directory other t))))))

(ert-deftest benedict-skills-empty-filtered-context-needs-no-revocation ()
  "An empty filtered context remains empty without changing the transcript."
  (benedict-test-with-clean-registries
    (benedict-skills-test--with-directories (root user)
      (let* ((script (benedict-provider-fake-script '(((:text "done")))))
             (session (benedict-session-create :model (benedict-provider-fake-model script))))
        (benedict-project-bind session root nil t)
        (benedict-skills-attach session root (list :user-directory user))
        (benedict-skills--publish-revocation session "absent")
        (should-not (benedict-skills--reconcile-request-entries session nil))
        (benedict-session-add-hook session 'benedict-context-filter-functions
                                   (lambda (_entries _session) nil) 200)
        (benedict-test-with-manual-defer
          (benedict-session-submit session "retained user input")
          (benedict-test-drain))
        (should-not (benedict-session-last-error session))
        (let* ((request (benedict-provider-fake-last-request script))
               (wire (benedict-api-openai-responses--build request (plist-get request :model)))
               (body (json-parse-string wire :object-type 'plist :array-type 'list)))
          (should-not (plist-get body :input))
          (should (seq-some (lambda (entry)
                              (equal (benedict-entry-text entry) "retained user input"))
                            (benedict-session-path session))))))))

(ert-deftest benedict-skills-intact-revocation-preserves-request-entries ()
  "An intact correctly placed revocation does not rebuild or reorder ENTRIES."
  (benedict-test-with-clean-registries
    (benedict-skills-test--with-directories (root user)
      (let* ((other (file-name-as-directory (make-temp-file "benedict-skill-intact-" t)))
             (session (benedict-session-create)))
        (unwind-protect
            (progn
              (benedict-skills-test--write-skill (expand-file-name ".agents/skills" root)
                                                 "shared" "a" "A-OLD")
              (benedict-skills-test--write-skill (expand-file-name ".agents/skills" other)
                                                 "shared" "b" "B-SECRET")
              (benedict-project-bind session root nil t)
              (benedict-skills-attach session root (list :user-directory user))
              (benedict-skills-load session "shared" 'project)
              (benedict-project-bind session other nil t)
              (benedict-skills-load session "shared" 'project)
              (benedict-project-bind session root nil t)
              (benedict-skills--publish-revocation session "shared")
              (let ((entries (benedict-skills--filter
                              (seq-filter #'benedict-entry-context-p (benedict-session-path session))
                              session)))
                (should (eq entries (benedict-skills--reconcile-request-entries session entries)))))
          (delete-directory other t))))))

(ert-deftest benedict-skills-tool-boundary-check-handles-reordered-pairs ()
  "Neither normal nor reversed call/result pairs may straddle a restored note."
  (let* ((call (benedict-entry-create :role 'assistant
                                      :content (list (benedict-block-tool-call "call" 'read-file nil))))
         (result (benedict-entry-create :role 'tool-result
                                       :content (list (benedict-block-tool-result "call" 'read-file "REAL")))))
    (dolist (entries (list (list call result) (list result call)))
      (should (benedict-skills--tool-boundary-safe-p entries 0))
      (should-not (benedict-skills--tool-boundary-safe-p entries 1))
      (should (benedict-skills--tool-boundary-safe-p entries 2)))
    (let ((pairs (list call result call result)))
      (should (benedict-skills--tool-boundary-safe-p pairs 0))
      (should-not (benedict-skills--tool-boundary-safe-p pairs 1))
      (should (benedict-skills--tool-boundary-safe-p pairs 2))
      (should-not (benedict-skills--tool-boundary-safe-p pairs 3))
      (should (benedict-skills--tool-boundary-safe-p pairs 4)))
    (should (benedict-skills--tool-boundary-safe-p (list call call result) 1))
    (let ((private-note (benedict-entry-create :role 'note :content "not sent")))
      (should-not (benedict-skills--tool-boundary-safe-p (list call private-note result) 2)))
    (let ((multiple (benedict-entry-create
                     :role 'assistant
                     :content (list (benedict-block-tool-call "call" 'read-file nil)
                                    (benedict-block-tool-call "other" 'read-file nil))))
          (other (benedict-entry-create
                  :role 'tool-result
                  :content (list (benedict-block-tool-result "other" 'read-file "REAL")))))
      (should-not (benedict-skills--tool-boundary-safe-p (list multiple result other) 2))
      (should (benedict-skills--tool-boundary-safe-p (list multiple result other) 3)))))

(ert-deftest benedict-skills-revocation-restoration-refuses-split-tool-pair ()
  "A historic split pair is never split by restoration of a revocation."
  (benedict-test-with-clean-registries
    (benedict-skills-test--with-directories (root user)
      (let* ((other (file-name-as-directory (make-temp-file "benedict-skill-split-" t)))
             (session (benedict-session-create)))
        (unwind-protect
            (progn
              (benedict-skills-test--write-skill (expand-file-name ".agents/skills" root)
                                                 "shared" "a" "A-OLD")
              (benedict-skills-test--write-skill (expand-file-name ".agents/skills" other)
                                                 "shared" "b" "B-SECRET")
              (benedict-project-bind session root nil t)
              (benedict-skills-attach session root (list :user-directory user))
              (benedict-skills-load session "shared" 'project)
              (benedict-project-bind session other nil t)
              (benedict-skills-load session "shared" 'project)
              (benedict-project-bind session root nil t)
              (benedict-session-append session
                                       (benedict-entry-create
                                        :role 'assistant
                                        :content (list (benedict-block-tool-call "call" 'read-file nil))))
              (benedict-skills--publish-revocation session "shared")
              (benedict-session-append session
                                       (benedict-entry-create
                                        :role 'tool-result
                                        :content (list (benedict-block-tool-result "call" 'read-file "REAL"))))
              (let* ((entries (seq-remove (lambda (entry)
                                            (benedict-entry-meta-get entry :benedict-skill-revocation))
                                          (benedict-skills--filter
                                           (seq-filter #'benedict-entry-context-p (benedict-session-path session))
                                           session)))
                     (ids (mapcar #'benedict-entry-id entries)))
                (should-error (benedict-skills--reconcile-request-entries session entries)
                              :type 'benedict-skills-error)
                (should (equal ids (mapcar #'benedict-entry-id entries)))))
          (delete-directory other t))))))

(ert-deftest benedict-skills-filtered-selection-cannot-send-a-different-active-origin ()
  "Filtering the current selection cannot make old or missing context authoritative."
  (dolist (mode '(current all tampered))
    (benedict-test-with-clean-registries
      (benedict-skills-test--with-directories (root user)
      (let* ((directory (benedict-skills-test--write-skill
                         (expand-file-name ".agents/skills" root) "shared" "a" "A-OLD"))
             (file (expand-file-name "SKILL.md" directory))
             (script (benedict-provider-fake-script '(((:text "must not dispatch")))))
             (session (benedict-session-create :model (benedict-provider-fake-model script))))
        (benedict-project-bind session root nil t)
        (benedict-skills-attach session root (list :user-directory user))
        (benedict-skills-load session "shared" 'project)
        (write-region "---\ndescription: a\n---\nA-NEW" nil file nil 'silent)
        (benedict-skills-load session "shared" 'project)
        (let ((current (benedict-session-head session)))
          (benedict-session-add-hook
           session 'benedict-context-filter-functions
           (lambda (entries _session)
             (if (eq mode 'tampered)
                 (mapcar (lambda (entry)
                           (if (equal (benedict-entry-id entry) current)
                               (benedict-entry-with entry :content "incorrect instructions")
                             entry)) entries)
               (seq-remove (lambda (entry)
                             (if (eq mode 'all)
                                 (benedict-skills--origin entry)
                               (equal (benedict-entry-id entry) current))) entries))) 200)
          (benedict-test-with-manual-defer
            (benedict-session-submit session "continue")
            (benedict-test-drain))
          (should-not (benedict-provider-fake-requests script))
          (should (eq (car (benedict-session-last-error session)) 'benedict-skills-error))))))))

(ert-deftest benedict-skills-late-preparation-cannot-revive-or-expose-foreign-skills ()
  "Reject requests that later hooks make inconsistent or expose foreign events."
  (dolist (mode '(remove-revocation tamper-revocation strip-revocation add-foreign add-foreign-stripped))
    (benedict-test-with-clean-registries
      (benedict-skills-test--with-directories (root user)
        (let* ((other (file-name-as-directory (make-temp-file "benedict-skill-late-other-" t)))
               (script (benedict-provider-fake-script '(((:text "must not dispatch")))))
               (session (benedict-session-create :model (benedict-provider-fake-model script))))
          (unwind-protect
              (progn
                (benedict-skills-test--write-skill (expand-file-name ".agents/skills" root)
                                                   "shared" "a" "A-OLD")
                (benedict-skills-test--write-skill (expand-file-name ".agents/skills" other)
                                                   "shared" "b" "B-SECRET")
                (benedict-project-bind session root nil t)
                (benedict-skills-attach session root (list :user-directory user))
                (benedict-skills-load session "shared" 'project)
                (benedict-project-bind session other nil t)
                (benedict-skills-load session "shared" 'project)
                (let ((foreign (car (last (benedict-session-path session)))))
                  (benedict-project-bind session root nil t)
                  (benedict-session-add-hook
                   session 'benedict-request-prepare-functions
                   (lambda (request next _fail)
                     (setq request (copy-sequence request))
                     (plist-put request :entries
                                (pcase mode
                                  ('remove-revocation
                                   (seq-remove (lambda (entry)
                                                 (benedict-entry-meta-get entry :benedict-skill-revocation))
                                               (plist-get request :entries)))
                                  ((or 'tamper-revocation 'strip-revocation)
                                   (mapcar (lambda (entry)
                                             (if (not (benedict-entry-meta-get entry :benedict-skill-revocation))
                                                 entry
                                               (if (eq mode 'tamper-revocation)
                                                   (benedict-entry-with entry :content "rewritten")
                                                 (benedict-entry-with-meta entry :benedict-skill-revocation nil))))
                                           (plist-get request :entries)))
                                  ('add-foreign (append (plist-get request :entries) (list foreign)))
                                  ('add-foreign-stripped
                                   (append (plist-get request :entries)
                                           (list (benedict-entry-with-meta foreign :benedict-skill nil))))))
                     (funcall next request)
                     nil) 200)
                  (benedict-test-with-manual-defer
                    (benedict-session-submit session "continue")
                    (benedict-test-drain))
                  (should-not (benedict-provider-fake-requests script))
                  (should (eq (car (benedict-session-last-error session)) 'benedict-skills-error))))
            (delete-directory other t)))))))

(ert-deftest benedict-skills-filtered-inactive-removal-preserves-wire-prefix ()
  "A filtered unavailable event remains at its transmitted position."
  (dolist (source '(user project))
    (benedict-test-with-clean-registries
      (benedict-skills-test--with-directories (root user)
        (let* ((base (if (eq source 'user) user (expand-file-name ".agents/skills" root)))
               (directory (benedict-skills-test--write-skill base "volatile" "help" "OLD"))
               (script (benedict-provider-fake-script '(((:text "done1")) ((:text "done2")) ((:text "done3")))))
               (session (benedict-session-create :model (benedict-provider-fake-model script))))
          (benedict-project-bind session root nil t)
          (benedict-skills-attach session root (list :user-directory user))
          (benedict-skills-load session "volatile" source)
          (delete-file (expand-file-name "SKILL.md" directory))
          (benedict-session-add-hook
           session 'benedict-context-filter-functions
           (lambda (entries _session)
             (seq-remove (lambda (entry) (plist-get (benedict-skills--origin entry) :inactive)) entries)) 200)
          (benedict-test-with-manual-defer
            (dolist (prompt '("first" "second"))
              (benedict-session-submit session prompt)
              (benedict-test-drain)
              (should-not (benedict-session-last-error session))))
          (let* ((requests (benedict-provider-fake-requests script))
                 (wires (mapcar (lambda (request)
                                  (benedict-api-openai-responses--build request (plist-get request :model)))
                                requests))
                 (first (plist-get (json-parse-string (car wires) :object-type 'plist :array-type 'list) :input))
                 (second (plist-get (json-parse-string (cadr wires) :object-type 'plist :array-type 'list) :input)))
            (should (= 2 (length requests)))
            (should (string-match-p "unavailable or relocated" (car wires)))
            (should (equal first (seq-take second (length first))))
            (should-not (string-match-p "is no longer selected" (cadr wires)))
            (should (= 1 (cl-count-if (lambda (entry)
                                        (plist-get (benedict-skills--origin entry) :inactive))
                                      (plist-get (cadr requests) :entries))))))))))

(ert-deftest benedict-skills-foreign-inactive-removal-stays-private ()
  "A removal from a foreign project is not reconstructed into requests."
  (benedict-test-with-clean-registries
    (benedict-skills-test--with-directories (root user)
      (let* ((other (make-temp-file "benedict-inactive-other-" t))
             (directory (benedict-skills-test--write-skill
                         (expand-file-name ".agents/skills" root) "volatile" "help" "PROJECT-SECRET"))
             (script (benedict-provider-fake-script '(((:text "first")) ((:text "second")))))
             (session (benedict-session-create :model (benedict-provider-fake-model script))))
        (unwind-protect
            (progn
              (benedict-project-bind session root nil t)
              (benedict-skills-attach session root (list :user-directory user))
              (benedict-skills-load session "volatile" 'project)
              (delete-file (expand-file-name "SKILL.md" directory))
              (benedict-test-with-manual-defer
                (benedict-session-submit session "first")
                (benedict-test-drain)
                (should-not (benedict-session-last-error session))
                (benedict-project-bind session other nil t)
                (benedict-session-submit session "second")
                (benedict-test-drain))
              (should-not (benedict-session-last-error session))
              (let* ((request (benedict-provider-fake-last-request script))
                     (wire (benedict-api-openai-responses--build request (plist-get request :model))))
                (should-not (string-match-p "PROJECT-SECRET" wire))
                (should-not (string-match-p "unavailable or relocated" wire))
                (should-not (string-match-p (regexp-quote (file-truename root)) wire))))
          (delete-directory other t))))))

(ert-deftest benedict-skills-filtered-selection-body-stays-filtered ()
  "Placement validation does not restore intentionally filtered skill bodies."
  (benedict-test-with-clean-registries
    (benedict-skills-test--with-directories (root user)
      (let* ((directory (benedict-skills-test--write-skill user "volatile" "help" "OLD-SECRET"))
             (script (benedict-provider-fake-script '(((:text "done")))))
             (session (benedict-session-create :model (benedict-provider-fake-model script))))
        (benedict-project-bind session root nil t)
        (benedict-skills-attach session root (list :user-directory user))
        (benedict-skills-load session "volatile" 'user)
        (let ((old-id (benedict-session-head session)))
          (write-region "---\ndescription: help\n---\nNEW" nil (expand-file-name "SKILL.md" directory) nil 'silent)
          (benedict-skills-load session "volatile" 'user)
          (benedict-session-add-hook
           session 'benedict-context-filter-functions
           (lambda (entries _session)
             (seq-remove (lambda (entry) (equal (benedict-entry-id entry) old-id)) entries)) 200)
          (benedict-test-with-manual-defer
            (benedict-session-submit session "continue")
            (benedict-test-drain))
          (should-not (benedict-session-last-error session))
          (let* ((request (benedict-provider-fake-last-request script))
                 (wire (benedict-api-openai-responses--build request (plist-get request :model))))
            (should-not (string-match-p "OLD-SECRET" wire))
            (should (string-match-p "NEW" wire))))))))

(ert-deftest benedict-skills-final-guard-rejects-moved-skill-events ()
  "A late hook cannot split a tool result with a selection or removal."
  (dolist (kind '(inactive active))
    (benedict-test-with-clean-registries
      (benedict-skills-test--with-directories (root user)
      (let* ((directory (benedict-skills-test--write-skill user "volatile" "help" "OLD"))
             (script (benedict-provider-fake-script '(((:text "first")) ((:text "must not dispatch")))))
             (session (benedict-session-create :model (benedict-provider-fake-model script))))
        (benedict-project-bind session root nil t)
        (benedict-skills-attach session root (list :user-directory user))
        (benedict-skills-load session "volatile" 'user)
        (when (eq kind 'inactive) (delete-file (expand-file-name "SKILL.md" directory)))
        (benedict-test-with-manual-defer
          (benedict-session-submit session "first")
          (benedict-test-drain)
          (should-not (benedict-session-last-error session))
          (benedict-session-append session (benedict-entry-create
                                            :role 'assistant
                                            :content (list (benedict-block-tool-call "call" 'read-file nil)
                                                           (benedict-block-tool-call "other" 'read-file nil))))
          (dolist (id '("call" "other"))
            (benedict-session-append session (benedict-entry-create
                                              :role 'tool-result
                                              :content (list (benedict-block-tool-result id 'read-file "REAL")))))
          (benedict-session-add-hook
           session 'benedict-request-prepare-functions
           (lambda (request next _fail)
             (let* ((entries (plist-get request :entries))
                    (removal (seq-find (lambda (entry)
                                         (let ((origin (benedict-skills--origin entry)))
                                           (and origin (eq (not (null (plist-get origin :inactive)))
                                                           (eq kind 'inactive)))))
                                       entries)))
               (setq request (copy-sequence request))
               (plist-put request :entries
                          (cl-loop for entry in entries unless (eq entry removal)
                                   append (if (benedict-entry-tool-calls entry)
                                              (list entry removal) (list entry))))
               (funcall next request))
             nil) 200)
          (benedict-session-submit session "second")
          (benedict-test-drain))
        (should (= 1 (length (benedict-provider-fake-requests script))))
        (should (eq (car (benedict-session-last-error session)) 'benedict-skills-error)))))))

(ert-deftest benedict-skills-final-guard-checks-durable-revocation-placement ()
  "Late preparation cannot remove or move a durable revocation."
  (dolist (mode '(unchanged split move remove))
    (benedict-test-with-clean-registries
      (benedict-skills-test--with-directories (root user)
        (let* ((script (benedict-provider-fake-script '(((:text "done")))))
               (session (benedict-session-create :model (benedict-provider-fake-model script))))
          (benedict-project-bind session root nil t)
          (benedict-skills-attach session root (list :user-directory user))
          (let ((removal (benedict-skills--publish-revocation session "retired")))
            (benedict-session-append
             session (benedict-entry-create :role 'assistant
                                            :content (list (benedict-block-tool-call "call" 'read-file nil))))
            (benedict-session-append
             session (benedict-entry-create :role 'tool-result
                                            :content (list (benedict-block-tool-result "call" 'read-file "REAL"))))
            (benedict-session-add-hook
             session 'benedict-request-prepare-functions
             (lambda (request next _fail)
               (let* ((entries (plist-get request :entries))
                      (without (seq-remove (lambda (entry)
                                             (equal (benedict-entry-id entry) (benedict-entry-id removal)))
                                           entries)))
                 (setq request (copy-sequence request))
                 (plist-put request :entries
                            (pcase mode
                              ('unchanged entries)
                              ('remove without)
                              ('move (append without (list removal)))
                              ('split (cl-loop for entry in without
                                               append (if (benedict-entry-tool-calls entry)
                                                          (list entry removal) (list entry))))))
                 (funcall next request))
               nil) 200)
            (benedict-test-with-manual-defer
              (benedict-session-submit session "continue")
              (benedict-test-drain))
            (if (eq mode 'unchanged)
                (let* ((request (benedict-provider-fake-last-request script))
                       (wire (benedict-api-openai-responses--build request (plist-get request :model))))
                  (should-not (benedict-session-last-error session))
                  (should (string-match-p "REAL" wire))
                  (should-not (string-match-p "No result provided" wire)))
              (should-not (benedict-provider-fake-requests script))
              (should (eq (car (benedict-session-last-error session)) 'benedict-skills-error)))
            (should (= 1 (cl-count (benedict-entry-id removal) (benedict-session-path session)
                                   :key #'benedict-entry-id :test #'equal)))))))))

(ert-deftest benedict-skills-returned-project-keeps-visible-removal ()
  "An already visible project removal does not need another revocation after A-B-A."
  (benedict-test-with-clean-registries
    (benedict-skills-test--with-directories (root user)
      (let* ((other (file-name-as-directory (make-temp-file "benedict-skill-other-" t)))
             (directory (benedict-skills-test--write-skill
                         (expand-file-name ".agents/skills" root) "shared" "a" "A-OLD"))
             (file (expand-file-name "SKILL.md" directory))
             (resource (expand-file-name "reference" directory))
             (script (benedict-provider-fake-script
                      '(((:text "removed")) ((:text "returned")) ((:text "selected")))))
             (session (benedict-session-create :model (benedict-provider-fake-model script))))
        (unwind-protect
            (progn
              (benedict-skills-test--write-skill (expand-file-name ".agents/skills" other)
                                                 "shared" "b" "B-SECRET")
              (write-region "resource" nil resource nil 'silent)
              (benedict-project-bind session root nil t)
              (benedict-skills-attach session root (list :user-directory user))
              (benedict-skills-load session "shared" 'project)
              (delete-file file)
              (benedict-test-with-manual-defer
                (benedict-session-submit session "removed")
                (benedict-test-drain)
                (benedict-project-bind session other nil t)
                (benedict-skills-load session "shared" 'project)
                (benedict-project-bind session root nil t)
                (should-not (benedict-skills-selected session))
                (benedict-session-submit session "returned")
                (benedict-test-drain)
                (let* ((request (benedict-provider-fake-last-request script))
                       (wire (benedict-api-openai-responses--build request (plist-get request :model))))
                  (should (string-match-p "A-OLD" wire))
                  (should (string-match-p "earlier instructions are no longer active" wire))
                  (should-not (string-match-p "B-SECRET" wire))
                  (should-not (string-match-p (regexp-quote (file-truename other)) wire))
                  (should-not (seq-some (lambda (entry)
                                          (benedict-entry-meta-get entry :benedict-skill-revocation))
                                        (plist-get request :entries))))
                (write-region "---\ndescription: a\n---\nA-NEW" nil file nil 'silent)
                (benedict-skills-load session "shared" 'project)
                (should (equal (benedict-skills-resource-path session "shared" "reference" 'project)
                               (file-truename resource)))
                (benedict-session-submit session "reselected")
                (benedict-test-drain)
                (should-not (benedict-session-last-error session))))
          (delete-directory other t))))))

(ert-deftest benedict-skills-does-not-duplicate-existing-user-removal ()
  "An already visible user removal needs no extra path-free revocation."
  (benedict-test-with-clean-registries
    (benedict-skills-test--with-directories (root user)
      (let* ((project (expand-file-name ".agents/skills" root))
             (user-directory (benedict-skills-test--write-skill user "shared" "user" "USER-OLD"))
             (script (benedict-provider-fake-script '(((:text "first")) ((:text "second")))))
             (session (benedict-session-create :model (benedict-provider-fake-model script))))
        (benedict-skills-test--write-skill project "shared" "project" "PROJECT-SECRET")
        (benedict-session-put session :benedict-project-root root)
        (benedict-skills-attach session root (list :user-directory user))
        (benedict-skills-load session "shared" 'user)
        (delete-file (expand-file-name "SKILL.md" user-directory))
        (benedict-test-with-manual-defer
          (benedict-session-submit session "user removed")
          (benedict-test-drain)
          (benedict-skills-load session "shared" 'project)
          (benedict-session-put session :benedict-project-root nil)
          (benedict-session-submit session "project detached")
          (benedict-test-drain))
        (should-not (benedict-session-last-error session))
        (let* ((request (benedict-provider-fake-last-request script))
               (wire (benedict-api-openai-responses--build request (plist-get request :model))))
          (should (string-match-p "USER-OLD" wire))
          (should (string-match-p "earlier instructions are no longer active" wire))
          (should-not (string-match-p "PROJECT-SECRET" wire))
          (should-not (seq-some (lambda (entry)
                                  (benedict-entry-meta-get entry :benedict-skill-revocation))
                                (plist-get request :entries))))))))

(ert-deftest benedict-skills-only-filters-foreign-project-history ()
  "Skill-only sessions keep same-root edits but hide relocated project events."
  (benedict-test-with-clean-registries
    (benedict-skills-test--with-directories (root user)
      (let* ((replacement (make-temp-file "benedict-skill-replacement-" t))
             (directory (benedict-skills-test--write-skill
                         (expand-file-name ".agents/skills" root) "shared" "help" "OLD-PROJECT-SKILL"))
             (file (expand-file-name "SKILL.md" directory))
             (script (benedict-provider-fake-script
                      '(((:text "one")) ((:text "two")) ((:text "three")))))
             (session (benedict-session-create :model (benedict-provider-fake-model script))))
        (unwind-protect
            (progn
              (benedict-skills-test--write-skill (expand-file-name ".agents/skills" replacement)
                                                 "shared" "help" "REPLACEMENT-SKILL")
              (benedict-skills-test--write-skill user "personal" "help" "USER-SKILL")
              (benedict-session-put session :benedict-project-root root)
              (benedict-skills-attach session root (list :user-directory user))
              (benedict-skills-load session "shared")
              (benedict-skills-load session "personal")
              (should-not (benedict-session-get session :benedict-project-instructions))
              (benedict-test-with-manual-defer
                (benedict-session-submit session "first")
                (benedict-test-drain)
                (write-region "---\ndescription: help\n---\nEDITED-PROJECT-SKILL" nil file nil 'silent)
                (benedict-session-submit session "edited")
                (benedict-test-drain)
                (benedict-session-put session :benedict-project-root replacement)
                (benedict-session-submit session "relocated")
                (benedict-test-drain))
              (should-not (benedict-session-last-error session))
              (let* ((requests (benedict-provider-fake-requests script))
                     (edited (nth 1 requests)) (relocated (nth 2 requests))
                     (edited-wire (benedict-api-openai-responses--build edited (plist-get edited :model)))
                     (wire (benedict-api-openai-responses--build relocated (plist-get relocated :model))))
                (should (string-match-p "OLD-PROJECT-SKILL" edited-wire))
                (should (string-match-p "EDITED-PROJECT-SKILL" edited-wire))
                (should (string-match-p "supersede" edited-wire))
                (should-not (string-match-p "OLD-PROJECT-SKILL" wire))
                (should-not (string-match-p "EDITED-PROJECT-SKILL" wire))
                (should-not (string-match-p "REPLACEMENT-SKILL" wire))
                (should (string-match-p "USER-SKILL" wire))))
          (delete-directory replacement t))))))

(ert-deftest benedict-skills-origins-follow-project-association-precedence ()
  "Each skill origin sees the same project/legacy precedence as project history."
  (benedict-skills-test--with-directories (root user)
    (let ((session (benedict-skills-test--session root user)))
      (cl-labels ((skill (name)
                    (benedict-session-note session name
                                           (list :context t :benedict-skill
                                                 (list :name name :source 'project
                                                       :directory "/unrelated/" :identity name)))))
        (benedict-session-note session "legacy" '(:benedict-workspace (:root "/first/")))
        (skill "first")
        (benedict-session-note session "detached" '(:benedict-project-association nil))
        (skill "detached")
        (benedict-session-note session "ignored" '(:benedict-workspace (:root "/ignored/")))
        (skill "still-detached")
        (benedict-session-note session "project" '(:benedict-project-association "/new/"))
        (skill "new")
        (benedict-session-note session "ignored again" '(:benedict-workspace (:root "/other/")))
        (skill "still-new"))
      (let ((origins (mapcar #'cdr (benedict-skills--history-origins session))))
        (should (cl-every (lambda (origin) (plist-member origin :root)) origins))
        (should (equal (mapcar (lambda (origin) (plist-get origin :root)) origins)
                       '("/first/" nil nil "/new/" "/new/")))))))

(ert-deftest benedict-skills-restores-previous-canonical-association-through-current-alias ()
  "An earlier canonical origin remains usable when the current root is an alias."
  (benedict-skills-test--with-directories (root user)
    (let* ((directory (benedict-skills-test--write-skill
                       (expand-file-name ".agents/skills" root) "helper" "help" "BODY"))
           (file (expand-file-name "SKILL.md" directory))
           (resource (expand-file-name "reference" directory))
           (alias (concat (directory-file-name root) "-alias"))
           (session (benedict-session-create)))
      (unwind-protect
          (progn
            (write-region "resource" nil resource nil 'silent)
            (make-symbolic-link (directory-file-name root) alias)
            (benedict-session-put session :benedict-project-root (file-name-as-directory alias))
            (benedict-session-note
             session "Existing canonical skill"
             (list :context t :benedict-skill
                   (list :name "helper" :source 'project
                         :root (file-name-as-directory (file-truename root))
                         :directory (file-name-as-directory (file-truename directory))
                         :identity (benedict-skills--literal-identity file))))
            (benedict-skills-attach session alias (list :user-directory user))
            (should (= 1 (length (benedict-session-path session))))
            (should (benedict-skills-resource-path session "helper" "reference")))
        (when (file-symlink-p alias) (delete-file alias))))))

(ert-deftest benedict-skills-records-lexical-project-association ()
  "Skill origins retain the captured association rather than resolving it."
  (benedict-skills-test--with-directories (root user)
    (benedict-skills-test--write-skill (expand-file-name ".agents/skills" root)
                                       "helper" "help" "BODY")
    (let ((session (benedict-skills-test--session root user)))
      (benedict-skills-load session "helper")
      (should (equal (plist-get (benedict-skills--origin
                                 (car (last (benedict-session-path session)))) :root)
                     root)))))

(ert-deftest benedict-skills-invalid-legacy-root-cannot-claim-current-project ()
  "A malformed recorded root cannot fall back to a matching current directory."
  (benedict-skills-test--with-directories (root user)
    (let* ((directory (benedict-skills-test--write-skill
                       (expand-file-name ".agents/skills" root) "old" "help" "FOREIGN"))
           (file (expand-file-name "SKILL.md" directory))
           (session (benedict-skills-test--session root user)))
      (benedict-session-note session "invalid association" '(:benedict-workspace (:root 42)))
      (benedict-session-note
       session "FOREIGN"
       (list :context t :benedict-skill
             (list :name "old" :source 'project
                   :directory (file-name-as-directory (file-truename directory))
                   :identity (benedict-skills--literal-identity file))))
      (should-not (benedict-project-history-root (benedict-session-path session)))
      (should-not (seq-some #'benedict-skills--origin
                            (benedict-skills--filter (benedict-session-path session) session))))))

(ert-deftest benedict-skills-history-never-resolves-historical-roots ()
  "Foreign remote and missing associations are inert through provider dispatch."
  (benedict-test-with-clean-registries
    (dolist (historical '("/ssh:unreachable.invalid:/old-project/" "/benedict-missing-history/root/"))
      (dolist (kind '(project legacy origin unbound))
        (benedict-skills-test--with-directories (root user)
          (let* ((session (benedict-skills-test--session root user))
                 (script (benedict-provider-fake-script '(((:text "done")))))
                 (original (symbol-function 'file-truename)) touched)
            (setf (benedict-session-model session) (benedict-provider-fake-model script))
            (unless (memq kind '(origin unbound))
              (benedict-session-note
               session "old association"
               (if (eq kind 'legacy) (list :benedict-workspace (list :root historical))
                 (list :benedict-project-association historical))))
            (benedict-session-note
             session "FOREIGN-SECRET"
             (list :context t :benedict-skill
                   (append (list :name "old" :source 'project
                                 :directory (if (eq kind 'unbound) historical "/old-skill/")
                                 :identity "old")
                           (when (eq kind 'origin) (list :root historical)))))
            (cl-letf (((symbol-function 'file-truename)
                       (lambda (path &rest args)
                         (when (equal path historical)
                           (setq touched t)
                           (error "Historical root was resolved"))
                         (apply original path args))))
              (let ((file-name-handler-alist
                     (cons (cons (concat "\\`" (regexp-quote historical))
                                 (lambda (&rest _args)
                                   (setq touched t)
                                   (error "Historical root handler was invoked")))
                           file-name-handler-alist)))
                (should (equal (unless (memq kind '(origin unbound)) historical)
                               (benedict-project-history-root (benedict-session-path session))))
                (should-not (seq-some #'benedict-skills--origin
                                      (benedict-skills--filter (benedict-session-path session) session)))
                (benedict-test-with-manual-defer
                  (benedict-session-submit session "continue")
                  (benedict-test-drain))
                (should-not (benedict-session-last-error session))
                (let* ((request (benedict-provider-fake-last-request script))
                       (wire (benedict-api-openai-responses--build request (plist-get request :model))))
                  (should-not (string-match-p "FOREIGN-SECRET" wire)))
                (should-not touched)))))))))

(ert-deftest benedict-skills-legacy-unbound-deletion-remains-chronological ()
  "An unbound legacy project skill remains in same-root history after deletion."
  (benedict-test-with-clean-registries
    (benedict-skills-test--with-directories (root user)
      (let* ((directory (benedict-skills-test--write-skill
                         (expand-file-name ".agents/skills" root) "old" "help" "OLD-BODY"))
             (file (expand-file-name "SKILL.md" directory))
             (script (benedict-provider-fake-script '(((:text "done")))))
             (session (benedict-session-create :model (benedict-provider-fake-model script))))
        (benedict-session-put session :benedict-project-root root)
        (benedict-session-note session "Legacy skill: OLD-BODY"
                               (list :context t :benedict-skill
                                     (list :name "old" :source 'project
                                           :directory (file-name-as-directory (file-truename directory))
                                           :identity (benedict-skills--literal-identity file))))
        (benedict-skills-attach session root (list :user-directory user))
        (delete-directory directory t)
        (benedict-test-with-manual-defer
          (benedict-session-submit session "continue")
          (benedict-test-drain))
        (should-not (benedict-session-last-error session))
        (let* ((request (benedict-provider-fake-last-request script))
               (wire (benedict-api-openai-responses--build request (plist-get request :model))))
          (should (string-match-p "OLD-BODY" wire))
          (should (string-match-p "no longer active" wire))
          (should-not (string-match-p (regexp-quote (file-truename root)) wire)))))))

(ert-deftest benedict-skills-unbound-foreign-removals-keep-provenance ()
  "New and historical unbound removals never acquire a later project root."
  (dolist (kind '(new historical orphan))
    (benedict-test-with-clean-registries
      (benedict-skills-test--with-directories (root user)
        (let* ((other (make-temp-file "benedict-legacy-other-" t))
               (directory (benedict-skills-test--write-skill
                           (expand-file-name ".agents/skills" root) "old" "help" "FOREIGN-BODY"))
               (file (expand-file-name "SKILL.md" directory))
               (origin (list :name "old" :source 'project
                             :directory (file-name-as-directory (file-truename directory))
                             :identity (benedict-skills--literal-identity file)))
               (script (benedict-provider-fake-script '(((:text "one")) ((:text "two")))))
               (session (benedict-session-create :model (benedict-provider-fake-model script))))
          (unwind-protect
              (progn
                (benedict-session-put session :benedict-project-root root)
                (unless (eq kind 'orphan)
                  (benedict-session-note session "Legacy: FOREIGN-BODY"
                                         (list :context t :benedict-skill origin)))
                (benedict-project-bind session other nil t)
                (unless (eq kind 'new)
                  (benedict-session-note
                   session (format "Skill old from %s is unavailable or relocated." directory)
                   (list :context t :benedict-skill (plist-put (copy-sequence origin) :inactive t))))
                (benedict-skills-attach session other (list :user-directory user))
                (benedict-test-with-manual-defer
                  (dolist (prompt '("one" "two"))
                    (benedict-session-submit session prompt)
                    (benedict-test-drain)
                    (should-not (benedict-session-last-error session))))
                (let ((requests (benedict-provider-fake-requests script)))
                  (should (= 2 (length requests)))
                  (dolist (request requests)
                    (let ((wire (benedict-api-openai-responses--build request (plist-get request :model))))
                      (should-not (string-match-p "FOREIGN-BODY" wire))
                      (should-not (string-match-p (regexp-quote (file-truename root)) wire)))))
                (let* ((origins (benedict-skills--history-origins session))
                       (inactive (seq-find (lambda (item) (plist-get (cdr item) :inactive)) origins)))
                  (should inactive)
                  (should-not (plist-member (cdr inactive) :root))))
            (delete-directory other t)))))))

(ert-deftest benedict-skills-foreign-origin-uses-source-entry-not-rewritten-metadata ()
  "A rewritten context entry cannot hide its foreign skill provenance."
  (benedict-skills-test--with-directories (root user)
    (let* ((replacement (make-temp-file "benedict-skill-filter-root-" t))
           (session (benedict-skills-test--session root user)))
      (unwind-protect
          (progn
            (benedict-skills-test--write-skill (expand-file-name ".agents/skills" root)
                                               "helper" "help" "FOREIGN")
            (benedict-skills-load session "helper")
            (let* ((entry (car (last (benedict-session-path session))))
                   (rewritten (benedict-entry-with-meta entry :benedict-skill nil)))
              (benedict-session-put session :benedict-project-root replacement)
              (should-not (benedict-skills--filter (list rewritten) session))))
        (delete-directory replacement t)))))

(ert-deftest benedict-skills-legacy-origin-keeps-project-association-through-symlinks ()
  "Legacy origins use recorded association, not a symlink's target directory."
  (benedict-test-with-clean-registries
    (benedict-skills-test--with-directories (root user)
      (let* ((replacement (make-temp-file "benedict-skill-linked-root-" t))
             (external (benedict-skills-test--write-skill user "external" "help" "LINKED-SKILL"))
             (resource (expand-file-name "reference" external))
             (script (benedict-provider-fake-script
                      '(((:text "one")) ((:text "two")) ((:text "three")))))
             (session (benedict-session-create :model (benedict-provider-fake-model script))))
        (unwind-protect
            (progn
              (write-region "resource" nil resource nil 'silent)
              (dolist (base (list root replacement))
                (let ((skills (expand-file-name ".agents/skills" base)))
                  (make-directory skills t)
                  (make-symbolic-link external (expand-file-name "linked" skills))))
              (benedict-project-bind session root nil t)
              (benedict-session-note
               session "Legacy linked skill: LINKED-SKILL"
               (list :context t :benedict-skill
                     (list :name "linked" :source 'project
                           :directory (file-name-as-directory (file-truename external))
                           :identity (benedict-skills--literal-identity
                                      (expand-file-name "SKILL.md" external)))))
              (benedict-skills-attach session root (list :user-directory user))
              (should (benedict-skills-resource-path session "linked" "reference"))
              (benedict-test-with-manual-defer
                (benedict-session-submit session "same root")
                (benedict-test-drain)
                (benedict-project-bind session replacement nil t)
                (should-error (benedict-skills-resource-path session "linked" "reference")
                              :type 'benedict-skills-resource-error)
                (benedict-session-submit session "relocated")
                (benedict-test-drain)
                (should-not (benedict-skills-selected session))
                (benedict-skills-load session "linked" 'project)
                (benedict-session-submit session "explicitly selected")
                (benedict-test-drain))
              (should-not (benedict-session-last-error session))
              (let* ((requests (benedict-provider-fake-requests script))
                     (wires (mapcar (lambda (request)
                                      (benedict-api-openai-responses--build
                                       request (plist-get request :model))) requests)))
                (should (string-match-p "LINKED-SKILL" (nth 0 wires)))
                (should-not (string-match-p "LINKED-SKILL" (nth 1 wires)))
                (should (string-match-p "LINKED-SKILL" (nth 2 wires)))))
          (delete-directory replacement t))))))

(ert-deftest benedict-skills-fork-rejects-stale-resource-selection ()
  "A selection from another branch cannot authorize a resource read."
  (benedict-skills-test--with-directories (root user)
    (let* ((directory (benedict-skills-test--write-skill user "helper" "help" "BODY"))
           (resource (expand-file-name "file" directory))
           (session (benedict-skills-test--session root user)))
      (write-region "resource" nil resource nil 'silent)
      (benedict-session-note session "base" '(:context t))
      (let ((base (benedict-session-head session)))
        (benedict-skills-load session "helper")
        (should (benedict-skills-resource-path session "helper" "file"))
        (benedict-session-fork session base)
        (should-not (benedict-skills-selected session))
        (should-error (benedict-skills-resource-path session "helper" "file")
                      :type 'benedict-skills-resource-error)))))

(defconst benedict-skills-test--tools
  (mapcar #'benedict-tool-get '(read-file load-skill))
  "File and skill tools captured before registry isolation.")

(ert-deftest benedict-skills-reused-call-id-across-revocation-keeps-real-results ()
  "Independent tool turns may reuse a call ID around a durable revocation."
  (dolist (filter-revocation '(nil t))
    (benedict-test-with-clean-registries
      (benedict-skills-test--with-directories (root user)
        (let* ((other (file-name-as-directory (make-temp-file "benedict-skill-reuse-" t)))
               (file (expand-file-name "file.txt" root))
               (script (benedict-provider-fake-script
                        `(((:tool-call read-file (:path ,file) :id "reused"))
                          ((:text "first done"))
                          ((:tool-call read-file (:path ,file) :id "reused"))
                          ((:text "second done")) ((:text "third done")))))
               (session (benedict-session-create :model (benedict-provider-fake-model script)
                                                 :tools (list (car benedict-skills-test--tools)))))
          (unwind-protect
              (progn
                (write-region "REAL-CONTENT" nil file nil 'silent)
                (benedict-skills-test--write-skill (expand-file-name ".agents/skills" root)
                                                   "shared" "a" "A-OLD")
                (benedict-skills-test--write-skill (expand-file-name ".agents/skills" other)
                                                   "shared" "b" "B-SECRET")
                (benedict-project-bind session root nil t)
                (benedict-skills-attach session root (list :user-directory user))
                (benedict-skills-load session "shared" 'project)
                (benedict-test-with-manual-defer
                  (benedict-session-submit session "first turn")
                  (benedict-test-drain)
                  (should-not (benedict-session-last-error session))
                  (benedict-project-bind session other nil t)
                  (benedict-skills-load session "shared" 'project)
                  (benedict-project-bind session root nil t)
                  (when filter-revocation
                    (benedict-session-add-hook
                     session 'benedict-context-filter-functions
                     (lambda (entries _session)
                       (seq-remove (lambda (entry)
                                     (benedict-entry-meta-get entry :benedict-skill-revocation))
                                   entries)) 200))
                  (benedict-session-submit session "second turn")
                  (benedict-test-drain)
                  (should-not (benedict-session-last-error session))
                  (benedict-session-submit session "third turn")
                  (benedict-test-drain))
                (should-not (benedict-session-last-error session))
                (let* ((requests (benedict-provider-fake-requests script))
                       (bodies (mapcar (lambda (request)
                                         (json-parse-string
                                          (benedict-api-openai-responses--build request (plist-get request :model))
                                          :object-type 'plist :array-type 'list)) requests))
                       (input (plist-get (nth 3 bodies) :input))
                       (outputs (seq-filter (lambda (item)
                                              (equal (plist-get item :type) "function_call_output")) input)))
                  (should (= 5 (length bodies)))
                  (cl-loop for (first second) on bodies while second do
                           (should (equal (plist-get first :input)
                                          (seq-take (plist-get second :input)
                                                    (length (plist-get first :input))))))
                  (should (equal (mapcar (lambda (item) (plist-get item :call_id)) outputs)
                                 '("reused" "reused")))
                  (dolist (output outputs)
                    (should (string-match-p "REAL-CONTENT" (plist-get output :output))))
                  (should-not (string-match-p "No result provided" (prin1-to-string input)))))
            (delete-directory other t)))))))

(ert-deftest benedict-skills-filtered-revocation-preserves-multicall-prefix-and-results ()
  "Restoring a filtered revocation cannot split multiple real tool results."
  (benedict-test-with-clean-registries
    (benedict-skills-test--with-directories (root user)
      (let* ((other (file-name-as-directory (make-temp-file "benedict-pair-other-" t)))
             (one (expand-file-name "one.txt" root))
             (two (expand-file-name "two.txt" root))
             (script (benedict-provider-fake-script
                      `(((:tool-call read-file (:path ,one) :id "one")
                         (:tool-call read-file (:path ,two) :id "two"))
                        ((:text "done")) ((:text "later")))))
             (session (benedict-session-create :model (benedict-provider-fake-model script)
                                               :tools benedict-skills-test--tools)))
        (unwind-protect
            (progn
              (write-region "ONE-CONTENT" nil one nil 'silent)
              (write-region "TWO-CONTENT" nil two nil 'silent)
              (benedict-skills-test--write-skill (expand-file-name ".agents/skills" root)
                                                 "shared" "a" "A-OLD")
              (benedict-skills-test--write-skill (expand-file-name ".agents/skills" other)
                                                 "shared" "b" "B-SECRET")
              (benedict-project-bind session root nil t)
              (benedict-skills-attach session root (list :user-directory user))
              (benedict-skills-load session "shared" 'project)
              (benedict-project-bind session other nil t)
              (benedict-skills-load session "shared" 'project)
              (benedict-project-bind session root nil t)
              (benedict-session-add-hook
               session 'benedict-context-filter-functions
               (lambda (entries _session)
                 (seq-remove (lambda (entry)
                               (benedict-entry-meta-get entry :benedict-skill-revocation)) entries)) 200)
              (benedict-test-with-manual-defer
                (benedict-session-submit session "read both")
                (benedict-test-drain)
                (benedict-session-submit session "continue")
                (benedict-test-drain))
              (should-not (benedict-session-last-error session))
              (let* ((requests (benedict-provider-fake-requests script))
                     (bodies (mapcar (lambda (request)
                                       (json-parse-string
                                        (benedict-api-openai-responses--build request (plist-get request :model))
                                        :object-type 'plist :array-type 'list)) requests))
                     (second-input (plist-get (nth 1 bodies) :input))
                     (outputs (seq-filter (lambda (item)
                                            (equal (plist-get item :type) "function_call_output")) second-input)))
                (should (= 3 (length bodies)))
                (cl-loop for (first second) on bodies while second do
                         (should (equal (plist-get first :input)
                                        (seq-take (plist-get second :input)
                                                  (length (plist-get first :input)))))
                         (should (equal (plist-get first :tools) (plist-get second :tools))))
                (should (equal (mapcar (lambda (item) (plist-get item :call_id)) outputs) '("one" "two")))
                (should (string-match-p "ONE-CONTENT" (plist-get (nth 0 outputs) :output)))
                (should (string-match-p "TWO-CONTENT" (plist-get (nth 1 outputs) :output)))
                (should-not (string-match-p "No result provided" (prin1-to-string second-input)))))
          (delete-directory other t))))))

(ert-deftest benedict-skills-wire-mixed-tool-calls-preserve-results-and-prefix ()
  "A skill call and project read produce real results before context events."
  (benedict-test-with-clean-registries
    (benedict-skills-test--with-directories (root user)
      (benedict-skills-test--write-skill user "helper" "help" "HELPER-BODY")
      (let* ((nested (expand-file-name "nested" root))
             (target (expand-file-name "file.txt" nested))
             (rules (expand-file-name "AGENTS.md" nested)))
        (make-directory nested t)
        (write-region "FILE-CONTENT" nil target nil 'silent)
        (write-region "NESTED-RULE" nil rules nil 'silent)
        (let* ((script (benedict-provider-fake-script
                        `(((:tool-call load-skill (:name "helper") :id "skill")
                           (:tool-call read-file (:path ,target) :id "read"))
                          ((:text "done")))))
               (session (benedict-session-create
                         :model (benedict-provider-fake-model script)
                         :tools benedict-skills-test--tools)))
          (benedict-session-put session :benedict-project-root root)
          (benedict-skills-attach session root (list :user-directory user))
          (benedict-project-attach-instructions session root)
          (benedict-test-with-manual-defer
            (benedict-session-submit session "inspect")
            (benedict-test-drain))
          (should-not (benedict-session-last-error session))
          (let* ((requests (benedict-provider-fake-requests script))
                 (bodies (mapcar (lambda (request)
                                   (json-parse-string
                                    (benedict-api-openai-responses--build
                                     request (plist-get request :model))
                                    :object-type 'plist :array-type 'list)) requests))
                 (first (car bodies)) (second (cadr bodies))
                 (input (plist-get second :input))
                 (outputs (seq-filter (lambda (item)
                                        (equal (plist-get item :type) "function_call_output"))
                                      input)))
            (should (= (length bodies) 2))
            (should (equal (plist-get first :input)
                           (seq-take input (length (plist-get first :input)))))
            (should (equal (plist-get first :tools) (plist-get second :tools)))
            (should (equal (mapcar (lambda (item) (plist-get item :call_id)) outputs)
                           '("skill" "read")))
            (should (string-match-p "HELPER-BODY" (plist-get (car outputs) :output)))
            (should (string-match-p "FILE-CONTENT" (plist-get (cadr outputs) :output)))
            (should-not (string-match-p "No result provided" (prin1-to-string input)))
            (should (string-match-p "NESTED-RULE" (prin1-to-string input)))))))))

(ert-deftest benedict-skills-fork-discards-pending-tool-selection ()
  "A fork during a skill tool leaves no selection on the new branch."
  (benedict-test-with-clean-registries
    (benedict-skills-test--with-directories (root user)
      (benedict-skills-test--write-skill user "helper" "help" "BODY")
      (let* ((script (benedict-provider-fake-script
                      '(((:tool-call load-skill (:name "helper") :id "skill")))))
             (session (benedict-session-create :model (benedict-provider-fake-model script)
                                               :tools benedict-skills-test--tools)))
        (benedict-session-put session :benedict-project-root root)
        (benedict-skills-attach session root (list :user-directory user))
        (benedict-session-note session "base" '(:context t))
        (let ((base (benedict-session-head session)))
          (benedict-session-add-hook
           session 'benedict-tool-end-functions
           (lambda (s _invocation _result)
             (benedict-session-fork s base)
             (benedict-session-abort s)))
          (benedict-test-with-manual-defer
            (benedict-session-submit session "load")
            (benedict-test-drain))
          (should-not (benedict-skills-selected session))
          (should-not (seq-some #'benedict-skills--origin (benedict-session-path session))))))))

(ert-deftest benedict-skills-fork-during-publication-discards-remaining-events ()
  "A branch change while publishing cannot leak later queued skill events."
  (benedict-test-with-clean-registries
    (benedict-skills-test--with-directories (root user)
      (benedict-skills-test--write-skill user "first" "help" "FIRST")
      (benedict-skills-test--write-skill user "second" "help" "SECOND")
      (let* ((script (benedict-provider-fake-script
                      '(((:tool-call load-skill (:name "first") :id "one")
                         (:tool-call load-skill (:name "second") :id "two"))
                        ((:text "done")))))
             (session (benedict-session-create :model (benedict-provider-fake-model script)
                                               :tools benedict-skills-test--tools)))
        (benedict-session-put session :benedict-project-root root)
        (benedict-skills-attach session root (list :user-directory user))
        (benedict-session-note session "base" '(:context t))
        (let ((base (benedict-session-head session)) forked)
          (benedict-session-add-hook
           session 'benedict-entry-end-functions
           (lambda (s entry)
             (when (equal (plist-get (benedict-skills--origin entry) :name) "first")
               (setq forked t)
               (benedict-session-fork s base))))
          (benedict-test-with-manual-defer
            (benedict-session-submit session "load both")
            (benedict-test-drain))
          (should forked)
          (should-not (seq-some (lambda (entry)
                                  (equal (plist-get (benedict-skills--origin entry) :name) "second"))
                                (benedict-session-path session))))))))

(ert-deftest benedict-skills-duplicate-tool-selections-publish-once ()
  "Repeated calls in one turn share one durable selection event."
  (benedict-test-with-clean-registries
    (benedict-skills-test--with-directories (root user)
      (benedict-skills-test--write-skill user "helper" "help" "BODY")
      (let* ((script (benedict-provider-fake-script
                      '(((:tool-call load-skill (:name "helper") :id "one")
                         (:tool-call load-skill (:name "helper") :id "two"))
                        ((:text "done")))))
             (session (benedict-session-create :model (benedict-provider-fake-model script)
                                               :tools benedict-skills-test--tools)))
        (benedict-session-put session :benedict-project-root root)
        (benedict-skills-attach session root (list :user-directory user))
        (benedict-test-with-manual-defer
          (benedict-session-submit session "load twice")
          (benedict-test-drain))
        (should-not (benedict-session-last-error session))
        (let* ((request (cadr (benedict-provider-fake-requests script)))
               (wire (benedict-api-openai-responses--build request (plist-get request :model))))
          (should (= 1 (length (seq-filter #'benedict-skills--origin
                                           (plist-get request :entries)))))
          (should-not (string-match-p "No result provided" wire)))))))

(ert-deftest benedict-skills-mixed-calls-publish-in-discovery-order ()
  "Project and skill events follow tool discovery order after all results."
  (dolist (read-first '(nil t))
    (benedict-test-with-clean-registries
      (benedict-skills-test--with-directories (root user)
        (benedict-skills-test--write-skill user "helper" "help" "BODY")
        (let* ((nested (expand-file-name "nested" root))
               (target (expand-file-name "file" nested)))
          (make-directory nested t)
          (write-region "file" nil target nil 'silent)
          (write-region "nested" nil (expand-file-name "AGENTS.md" nested) nil 'silent)
          (let* ((read `(:tool-call read-file (:path ,target) :id "read"))
                 (skill '(:tool-call load-skill (:name "helper") :id "skill"))
                 (script (benedict-provider-fake-script
                          (list (if read-first (list read skill) (list skill read))
                                '((:text "done")))))
                 (session (benedict-session-create :model (benedict-provider-fake-model script)
                                                   :tools benedict-skills-test--tools)))
            (benedict-session-put session :benedict-project-root root)
            (benedict-skills-attach session root (list :user-directory user))
            (benedict-project-attach-instructions session root)
            (benedict-test-with-manual-defer
              (benedict-session-submit session "inspect")
              (benedict-test-drain))
            (let* ((request (cadr (benedict-provider-fake-requests script)))
                   (wire (benedict-api-openai-responses--build request (plist-get request :model)))
                   (events (delq nil
                                 (mapcar (lambda (entry)
                                           (cond ((benedict-skills--origin entry) 'skill)
                                                 ((benedict-entry-meta-get entry :benedict-project-instruction-scope)
                                                  'project)))
                                         (plist-get request :entries)))))
              (should (equal events
                             (if read-first '(project project skill) '(project skill project))))
              (should-not (string-match-p "No result provided" wire))
              (should (string-match-p "BODY" wire))
              (should (string-match-p "nested" wire)))))))))

(provide 'benedict-skills-test)
;;; benedict-skills-test.el ends here
