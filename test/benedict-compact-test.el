;;; benedict-compact-test.el --- Compacted request integration -*- lexical-binding: t; -*-

;;; Code:
(require 'ert)
(require 'test-helper)
(require 'benedict-distro)
(require 'benedict-api-openai-responses)

(defconst benedict-compact-test--distro-tools
  (mapcar #'benedict-tool-get benedict-distro-coding-tools)
  "Distro tools captured before registry isolation.")

(defun benedict-compact-test--configure (session)
  "Configure SESSION for compaction tests without offering tools."
  (mapc #'benedict-tool-register benedict-compact-test--distro-tools)
  (benedict-distro-coding session)
  (setf (benedict-session-tool-selection session) nil))

(defun benedict-compact-test--append (session role content &optional meta)
  "Append ROLE, CONTENT and META to SESSION and persist the entry."
  (let ((entry (benedict-session-append
                session (benedict-entry-create :role role :content content :meta meta))))
    (benedict-store-append (benedict-store-for-session session) entry)))

(defun benedict-compact-test--without-scopes (entries)
  "Return ENTRIES without project scope snapshots."
  (seq-remove (lambda (entry)
                (benedict-entry-meta-get entry :benedict-project-instruction-scope))
              entries))

(ert-deftest benedict-compact-project-history-propagates-validation-errors ()
  "Project and skills do not replace failed compact validation with raw history."
  (benedict-test-with-clean-registries
    (let ((root (make-temp-file "benedict-project-validation-" t)))
      (unwind-protect
          (let ((session (benedict-session-create)))
            (benedict-session-put session :benedict-project-root root)
            (write-region "rules" nil (expand-file-name "AGENTS.md" root) nil 'silent)
            (cl-letf (((symbol-function 'benedict-compact-context-history)
                       (lambda (_session) (signal 'benedict-store-error '("invalid history")))))
              (should-error (benedict-project-refresh-instructions session root)
                            :type 'benedict-store-error)
              (should-error (benedict-skills--selected-from-history session)
                            :type 'benedict-store-error)))
        (delete-directory root t)))))

(ert-deftest benedict-compact-distro-request-and-resume ()
  "A published summary reconstructs provider context before budget and after resume."
  (benedict-test-with-clean-registries
    (benedict-test-with-store-dir store-dir
      (benedict-test-with-manual-defer
        (let* ((root (make-temp-file "benedict-compact-" t))
               (benedict-budget-output-reserve 0)
               (script (benedict-provider-fake-script '(((:text "ok")) ((:text "again")))))
               (model (benedict-provider-fake-model script :id "compact" :context-window 1000))
               stored-session)
          (unwind-protect
              (progn
                (setq stored-session (benedict-distro-new-session
                                 :directory root :model model :configure #'benedict-compact-test--configure
                                 :system-prompt nil))
                (let* ((session stored-session)
                       (store (benedict-store-for-session session))
                       (id (benedict-session-id session))
                       (old (benedict-compact-test--append session 'user (make-string 8000 ?x)))
                       (note (benedict-compact-test--append session 'note "remember" '(:context t)))
                       (call (benedict-compact-test--append
                              session 'assistant (list (benedict-block-tool-call "c" 'tool nil))))
                       (result (benedict-compact-test--append
                                session 'tool-result (list (benedict-block-tool-result "c" 'tool "ok"))))
                       (head (benedict-entry-id result))
                       (summary (benedict-store-publish-summary
                                 store (copy-tree (benedict-store-cursor store)) head
                                 (mapcar #'benedict-entry-id (list old note))
                                 (mapcar #'benedict-entry-id (list call result))
                                 (list (benedict-entry-id note))
                                 (benedict-entry-create :role 'note :content "summary" :meta '(:context t)))))
                  (benedict-session-submit session "next")
                  (benedict-test-drain)
                  (let* ((request (benedict-provider-fake-last-request script))
                         (entries (benedict-compact-test--without-scopes (plist-get request :entries))))
                    (should request)
                    (should (equal (mapcar #'benedict-entry-id (butlast entries))
                                   (mapcar #'benedict-entry-id (list summary note call result))))
                    (should (< (plist-get (benedict-budget-session-estimate session) :total) 1000)))
                  (benedict-store-close-session stored-session)
                  (setq stored-session (benedict-distro-resume-session id :model model :configure #'benedict-compact-test--configure))
                  (setq session stored-session)
                  (benedict-session-submit session "resume")
                  (benedict-test-drain)
                  (let ((entries (benedict-compact-test--without-scopes
                                  (plist-get (benedict-provider-fake-last-request script) :entries))))
                    (should (equal (mapcar #'benedict-entry-id (seq-take entries 4))
                                   (mapcar #'benedict-entry-id (list summary note call result)))))))
            (when stored-session (benedict-store-close-session stored-session))
            (delete-directory root t)))))))

(ert-deftest benedict-compact-repeated-summary-and-old-branch ()
  "Repeated summaries preserve virtual suffixes and old branches stay original."
  (benedict-test-with-clean-registries
    (benedict-test-with-store-dir store-dir
      (benedict-test-with-manual-defer
        (let* ((root (make-temp-file "benedict-compact-repeat-" t))
               (script (benedict-provider-fake-script
                        '(((:text "first reply")) ((:text "second reply")) ((:text "old reply")))))
               (model (benedict-provider-fake-model script :id "compact-repeat"))
               stored-session)
          (unwind-protect
              (progn
                (setq stored-session (benedict-distro-new-session
                                 :directory root :model model :configure #'benedict-compact-test--configure))
                (let* ((session stored-session)
                       (store (benedict-store-for-session session))
                       (old (benedict-compact-test--append session 'user "old"))
                       (note (benedict-compact-test--append session 'note "durable" '(:context t)))
                       (call (benedict-compact-test--append
                              session 'assistant (list (benedict-block-tool-call "c" 'tool nil))))
                       (result (benedict-compact-test--append
                                session 'tool-result (list (benedict-block-tool-result "c" 'tool "ok"))))
                       (tail (benedict-compact-test--append session 'user "tail"))
                       (old-head (benedict-entry-id tail))
                       (first (benedict-store-publish-summary
                               store (copy-tree (benedict-store-cursor store)) old-head
                               (mapcar #'benedict-entry-id (list old note))
                               (mapcar #'benedict-entry-id (list call result tail))
                               (list (benedict-entry-id note))
                               (benedict-entry-create :role 'note :content "summary one")))
                       (second (benedict-store-publish-summary
                                store (copy-tree (benedict-store-cursor store)) (benedict-entry-id first)
                                (list (benedict-entry-id first)) nil nil
                                (benedict-entry-create :role 'note :content "summary two"))))
                  (benedict-session-submit session "later")
                  (benedict-test-drain)
                  (let ((entries (benedict-compact-test--without-scopes
                                  (plist-get (benedict-provider-fake-last-request script) :entries))))
                    (should (equal (mapcar #'benedict-entry-id (butlast entries))
                                   (mapcar #'benedict-entry-id (list second note call result tail)))))
                  (benedict-session-fork session old-head)
                  (benedict-session-submit session "old branch")
                  (benedict-test-drain)
                  (let ((entries (benedict-compact-test--without-scopes
                                  (plist-get (benedict-provider-fake-last-request script) :entries))))
                    (should (equal (mapcar #'benedict-entry-id (butlast entries))
                                   (mapcar #'benedict-entry-id (list old note call result tail)))))))
            (when stored-session (benedict-store-close-session stored-session))
            (delete-directory root t)))))))

(ert-deftest benedict-compact-restarts-with-compacted-project-and-skill ()
  "Even a root replacement preserves project and skill state."
  (benedict-test-with-clean-registries
    (benedict-test-with-store-dir store-dir
      (benedict-test-with-manual-defer
        (let* ((root (make-temp-file "benedict-compact-instructions-" t))
               (skill-dir (expand-file-name ".agents/skills/helper" root))
               (script (benedict-provider-fake-script '(((:thinking "reasoning") (:text "summary"))
                                                        ((:text "ok")) ((:text "again")))))
               (model (benedict-provider-fake-model script :id "compact-instructions"))
               (benedict-compact-preserve-entries 1)
               stored-session status)
          (unwind-protect
              (progn
                (write-region "PROJECT RULE" nil (expand-file-name "AGENTS.md" root) nil 'silent)
                (make-directory skill-dir t)
                (write-region "---\ndescription: helper\n---\nSKILL RULE" nil
                              (expand-file-name "SKILL.md" skill-dir) nil 'silent)
                (setq stored-session (benedict-distro-new-session
                                 :directory root :model model :configure #'benedict-compact-test--configure))
                (let* ((session stored-session)
                       (id (benedict-session-id session)))
                  (benedict-skills-load session "helper")
                  (benedict-compact-test--append session 'user "earlier conversation")
                  (benedict-compact-test--append session 'user "old conversation")
                  (benedict-compact-start session (lambda (value) (setq status value)))
                  (benedict-test-drain)
                  (should (eq (car status) 'success))
                  (dolist (prompt '("now" "resumed"))
                    (when (equal prompt "resumed")
                      (benedict-store-close-session stored-session)
                      (should (member id (benedict-chat--conversation-ids root)))
                      (setq stored-session (benedict-distro-resume-session id :model model :configure #'benedict-compact-test--configure)
                            session stored-session))
                    (benedict-session-submit session prompt)
                    (benedict-test-drain)
                    (let* ((entries (plist-get (benedict-provider-fake-last-request script) :entries))
                           (texts (mapcar #'benedict-entry-text entries)))
                      (should (= 1 (cl-count-if (lambda (text) (string-match-p "PROJECT RULE" text)) texts)))
                      (should (= 1 (cl-count-if (lambda (text) (string-match-p "SKILL RULE" text)) texts)))
                      (should (= 1 (cl-count "summary" texts :test #'equal)))))))
            (when stored-session (benedict-store-close-session stored-session))
            (delete-directory root t)))))))

(ert-deftest benedict-compact-skill-selection-follows-source-order-after-repeated-summaries ()
  "A newer explicitly selected skill wins over an older inherited suffix."
  (dolist (same-bytes '(nil t))
    (benedict-test-with-clean-registries
      (benedict-test-with-store-dir store-dir
        (benedict-test-with-manual-defer
          (let* ((root (make-temp-file "benedict-compact-skill-project-" t))
                 (user (make-temp-file "benedict-compact-skill-user-" t))
                 (benedict-skills-user-directory user)
                 (project-skill (expand-file-name ".agents/skills/shared" root))
                 (user-skill (expand-file-name "shared" user))
                 (project-text "---\ndescription: shared\n---\nPROJECT SKILL")
                 (user-text (if same-bytes project-text
                              "---\ndescription: shared\n---\nUSER SKILL"))
                 (script (benedict-provider-fake-script '(((:text "ok")) ((:text "resumed")))))
                 (model (benedict-provider-fake-model script :id "compact-skill-order"))
                 stored-session requests)
            (unwind-protect
                (progn
                  (make-directory project-skill t)
                  (make-directory user-skill t)
                  (write-region project-text nil (expand-file-name "SKILL.md" project-skill) nil 'silent)
                  (write-region user-text nil (expand-file-name "SKILL.md" user-skill) nil 'silent)
                    (setq stored-session (benedict-distro-new-session
                                   :directory root :model model :configure #'benedict-compact-test--configure))
                  (let* ((session stored-session)
                         (store (benedict-store-for-session session))
                         (id (benedict-session-id session))
                         (old (benedict-compact-test--append session 'user "old")))
                    (benedict-skills-load session "shared" 'project)
                    (let* ((project-note (car (last (benedict-session-path session))))
                           (nested (expand-file-name "nested" root))
                           (_ (make-directory nested t))
                           (_ (write-region "NESTED RULE" nil (expand-file-name "AGENTS.md" nested) nil 'silent))
                           (_ (benedict-project-refresh-instructions session (expand-file-name "file" nested)))
                           (scope-note (car (last (benedict-session-path session))))
                           (first (benedict-store-publish-summary
                                   store (copy-tree (benedict-store-cursor store))
                                   (benedict-session-head session) (list (benedict-entry-id old))
                                   (mapcar #'benedict-entry-id (list project-note scope-note)) nil
                                   (benedict-entry-create :role 'note :content "first summary"))))
                      (benedict-skills-load session "shared" 'user)
                      (let ((user-note (car (last (benedict-session-path session)))))
                        (should (eq (plist-get (benedict-entry-meta-get user-note :benedict-skill) :source) 'user))
                        (benedict-store-publish-summary
                         store (copy-tree (benedict-store-cursor store)) (benedict-session-head session)
                         (mapcar #'benedict-entry-id (list first user-note)) nil
                         (list (benedict-entry-id user-note))
                         (benedict-entry-create :role 'note :content "second summary"))))
                    (should (eq (benedict-skill-source (car (benedict-skills-selected session))) 'user))
                    (dolist (prompt '("before restart" "after restart"))
                      (when (equal prompt "after restart")
                        (benedict-store-close-session stored-session)
                        (setq stored-session (benedict-distro-resume-session id :model model :configure #'benedict-compact-test--configure)
                              session stored-session))
                      (benedict-session-submit session prompt)
                      (benedict-test-drain)
                      (let* ((request (benedict-provider-fake-last-request script))
                             (wire (benedict-api-openai-responses--build request (plist-get request :model)))
                             (project-position (string-match (regexp-quote (file-truename project-skill)) wire))
                             (scope-position (string-match "NESTED RULE" wire))
                             (user-position (string-match (regexp-quote (file-truename user-skill)) wire)))
                        (should (and project-position scope-position user-position))
                        (should (< project-position scope-position user-position))
                        (push (plist-get request :entries) requests)))
                    (should (= 2 (length (benedict-provider-fake-requests script))))
                    (dolist (entries requests)
                      (let* ((events (seq-filter
                                      (lambda (entry)
                                        (or (benedict-entry-meta-get entry :benedict-skill)
                                            (benedict-entry-meta-get entry :benedict-project-instruction-scope)))
                                      entries))
                             (ids (mapcar #'benedict-entry-id events))
                             (source (seq-filter (lambda (entry) (member (benedict-entry-id entry) ids))
                                                 (benedict-project--context-history session))))
                        (should (equal ids (mapcar #'benedict-entry-id source))))
                      (let ((notes (seq-filter (lambda (entry)
                                                 (benedict-entry-meta-get entry :benedict-skill)) entries)))
                        (should (= 2 (length notes)))
                        (should (eq (plist-get (benedict-entry-meta-get (car (last notes)) :benedict-skill) :source)
                                    'user))
                        (should (string-match-p "supersede" (benedict-entry-text (car (last notes)))))
                        (should (string-match-p (if same-bytes "PROJECT SKILL" "USER SKILL")
                                                (benedict-entry-text (car (last notes)))))))))
              (when stored-session (benedict-store-close-session stored-session))
              (delete-directory root t)
              (delete-directory user t))))))))

(ert-deftest benedict-compact-filtered-revocation-keeps-reconstructed-position ()
  "Repeated summaries preserve a revocation's position before an inherited suffix."
  (benedict-test-with-clean-registries
    (benedict-test-with-store-dir store-dir
      (benedict-test-with-manual-defer
        (let* ((root (file-name-as-directory (make-temp-file "benedict-compact-revoke-a-" t)))
               (other (file-name-as-directory (make-temp-file "benedict-compact-revoke-b-" t)))
               (user (make-temp-file "benedict-compact-revoke-user-" t))
               (benedict-skills-user-directory user)
               (script (benedict-provider-fake-script
                        '(((:text "triggered")) ((:text "baseline")) ((:text "filtered")) ((:text "again")))))
               (model (benedict-provider-fake-model script :id "compact-revocation"))
               session)
          (unwind-protect
              (progn
                (dolist (item `((,root "A-OLD") (,other "B-SECRET")))
                  (let ((directory (expand-file-name ".agents/skills/shared" (car item))))
                    (make-directory directory t)
                    (write-region (format "---\ndescription: shared\n---\n%s" (cadr item))
                                  nil (expand-file-name "SKILL.md" directory) nil 'silent)))
                (setq session (benedict-distro-new-session
                               :store-directory store-dir :directory root :model model
                               :configure #'benedict-compact-test--configure))
                (benedict-skills-load session "shared" 'project)
                (let* ((store (benedict-store-for-session session))
                       (old (benedict-compact-test--append session 'user "old prefix"))
                       (suffix (benedict-compact-test--append session 'user "RETAINED-USER")))
                  (benedict-store-publish-summary
                   store (copy-tree (benedict-store-cursor store)) (benedict-session-head session)
                   (list (benedict-entry-id old)) (list (benedict-entry-id suffix)) nil
                   (benedict-entry-create :role 'note :content "first summary"))
                  (benedict-project-bind session other (benedict-compact-history-path session) t)
                  (benedict-skills-load session "shared" 'project)
                  (benedict-project-bind session root (benedict-compact-history-path session) t)
                  (benedict-session-submit session "trigger")
                  (benedict-test-drain)
                  (let* ((path (benedict-session-path session))
                         (notes (seq-filter (lambda (entry)
                                              (and (benedict-entry-note-p entry)
                                                   (benedict-entry-context-p entry))) path)))
                    (benedict-store-publish-summary
                     store (copy-tree (benedict-store-cursor store)) (benedict-session-head session)
                     (mapcar #'benedict-entry-id path) nil (mapcar #'benedict-entry-id notes)
                     (benedict-entry-create :role 'note :content "second summary")))
                  (benedict-session-submit session "baseline")
                  (benedict-test-drain)
                  (let* ((request (benedict-provider-fake-last-request script))
                         (wire (benedict-api-openai-responses--build request (plist-get request :model)))
                         (previous (plist-get (json-parse-string wire :object-type 'plist :array-type 'list) :input)))
                    (should (< (string-match "Skill shared is no longer selected" wire)
                               (string-match "RETAINED-USER" wire)))
                    (benedict-session-add-hook
                     session 'benedict-context-filter-functions
                     (lambda (entries _session)
                       (seq-remove (lambda (entry)
                                     (benedict-entry-meta-get entry :benedict-skill-revocation)) entries)) 200)
                    (dolist (prompt '("filtered" "again"))
                      (benedict-session-submit session prompt)
                      (benedict-test-drain)
                      (should-not (benedict-session-last-error session))
                      (let* ((next (benedict-provider-fake-last-request script))
                             (json (benedict-api-openai-responses--build next (plist-get next :model)))
                             (input (plist-get (json-parse-string json :object-type 'plist :array-type 'list) :input)))
                        (should (equal previous (seq-take input (length previous))))
                        (should-not (string-match-p "B-SECRET" json))
                        (setq previous input))))))
            (when session (benedict-store-close-session session))
            (delete-directory root t)
            (delete-directory other t)
            (delete-directory user t)))))))

(ert-deftest benedict-compact-project-note-matching-uses-source-order ()
  "Repeated summaries and branches restore the newest nested project scope."
  (benedict-test-with-clean-registries
    (benedict-test-with-store-dir store-dir
      (benedict-test-with-manual-defer
        (let* ((root (make-temp-file "benedict-compact-project-order-" t))
               (script (benedict-provider-fake-script '(((:text "ok")) ((:text "again")) ((:text "branch")))))
               (model (benedict-provider-fake-model script :id "compact-project-order"))
               stored-session requests)
          (unwind-protect
              (progn
                (write-region "PROJECT RULE" nil (expand-file-name "AGENTS.md" root) nil 'silent)
                (setq stored-session (benedict-distro-new-session
                                 :directory root :model model :configure #'benedict-compact-test--configure))
                (let* ((session stored-session)
                       (store (benedict-store-for-session session))
                       (id (benedict-session-id session))
                       (original (seq-find (lambda (entry)
                                             (benedict-entry-meta-get entry :benedict-project-instruction-scope))
                                           (benedict-session-path session)))
                       (old (benedict-compact-test--append session 'user "old"))
                       (older (benedict-compact-test--append session 'note
                                                            (benedict-entry-content original)
                                                            (copy-tree (benedict-entry-meta original))))
                       (first (benedict-store-publish-summary
                               store (copy-tree (benedict-store-cursor store)) (benedict-session-head session)
                               (list (benedict-entry-id old)) (list (benedict-entry-id older)) nil
                               (benedict-entry-create :role 'note :content "first summary")))
                       (newer (progn
                                (make-directory (expand-file-name "nested" root) t)
                                (write-region "NEW PROJECT RULE" nil
                                              (expand-file-name "nested/AGENTS.md" root) nil 'silent)
                                (benedict-project-refresh-instructions session
                                                                      (expand-file-name "nested/file" root))
                                (benedict-session-entry session (benedict-session-head session)))))
                  (benedict-store-publish-summary
                   store (copy-tree (benedict-store-cursor store)) (benedict-session-head session)
                   (mapcar #'benedict-entry-id (list first newer)) nil (list (benedict-entry-id newer))
                   (benedict-entry-create :role 'note :content "second summary"))
                  (dolist (prompt '("before restart" "after restart"))
                    (when (equal prompt "after restart")
                      (benedict-store-close-session stored-session)
                      (setq stored-session (benedict-distro-resume-session id :model model :configure #'benedict-compact-test--configure)
                            session stored-session))
                    (benedict-session-submit session prompt)
                    (benedict-test-drain)
                    (push (plist-get (benedict-provider-fake-last-request script) :entries) requests))
                  (should (= 2 (length (benedict-provider-fake-requests script))))
                  (dolist (entries requests)
                    (let ((notes (seq-filter (lambda (entry)
                                               (benedict-entry-meta-get entry :benedict-project-instruction-scope))
                                             entries)))
                      (should (equal (benedict-entry-id (car (last notes)))
                                     (benedict-entry-id newer)))
                      (should (string-match-p "NEW PROJECT RULE"
                                              (benedict-entry-text (car (last notes)))))
                      (should (string-match-p "/nested/"
                                              (benedict-entry-text (car (last notes)))))))
                  (benedict-session-fork session (benedict-entry-id older))
                  (should (equal (mapcar (lambda (record) (plist-get record :text))
                                         (benedict-project-active-instructions session))
                                 '("PROJECT RULE")))
                  (benedict-session-submit session "old branch")
                  (benedict-test-drain)
                  (let* ((entries (plist-get (benedict-provider-fake-last-request script) :entries))
                         (scope (car (last (seq-filter (lambda (entry)
                                                        (benedict-entry-meta-get entry :benedict-project-instruction-scope))
                                                      entries)))))
                    (should (string-match-p "PROJECT RULE" (benedict-entry-text scope)))
                    (should-not (string-match-p "NEW PROJECT RULE" (benedict-entry-text scope))))))
            (when stored-session (benedict-store-close-session stored-session))
            (delete-directory root t)))))))

(ert-deftest benedict-compact-budget-keeps-replaced-tool-turns-after-resume ()
  "Compaction and restart cannot replenish the tool budget without new input."
  (benedict-test-with-clean-registries
    (benedict-test-with-store-dir store-dir
      (benedict-test-with-manual-defer
        (let* ((root (make-temp-file "benedict-compact-turns-" t))
               (benedict-budget-tool-turn-limit 1)
               (script (benedict-provider-fake-script '(((:text "after new input")))))
               (model (benedict-provider-fake-model script :id "compact-turns"))
               stored-session)
          (unwind-protect
              (progn
                (setq stored-session (benedict-distro-new-session
                                 :directory root :model model :configure #'benedict-compact-test--configure))
                (let* ((session stored-session)
                       (store (benedict-store-for-session session))
                       (id (benedict-session-id session))
                       (user (benedict-compact-test--append session 'user "start"))
                       (call (benedict-compact-test--append
                              session 'assistant (list (benedict-block-tool-call "c" 'tool nil))))
                       (result (benedict-compact-test--append
                                session 'tool-result (list (benedict-block-tool-result "c" 'tool "ok"))))
                       (summary (benedict-store-publish-summary
                                 store (copy-tree (benedict-store-cursor store)) (benedict-entry-id result)
                                 (mapcar #'benedict-entry-id (list call result)) nil nil
                                 (benedict-entry-create :role 'user :content "summary"))))
                  (should (= (benedict-budget-tool-turn-count session) 1))
                  (benedict-session-fork session (benedict-entry-id user))
                  (should (= (benedict-budget-tool-turn-count session) 0))
                  (benedict-session-fork session (benedict-entry-id summary))
                  (benedict-store-close-session stored-session)
                  (setq stored-session (benedict-distro-resume-session id :model model :configure #'benedict-compact-test--configure)
                        session stored-session)
                  (should (= (benedict-budget-tool-turn-count session) 1))
                  (benedict-session-submit session nil)
                  (benedict-test-drain)
                  (should-not (benedict-provider-fake-requests script))
                  (should (eq (car (benedict-session-last-error session)) 'benedict-budget-exhausted))
                  (benedict-session-submit session "new input")
                  (benedict-test-drain)
                  (should (= (length (benedict-provider-fake-requests script)) 1))
                  (should (= (benedict-budget-tool-turn-count session) 0))))
            (when stored-session (benedict-store-close-session stored-session))
            (delete-directory root t)))))))

(ert-deftest benedict-compact-budget-counts-retained-suffix ()
  "The terminal budget sees the entire reconstructed request before dispatch."
  (benedict-test-with-clean-registries
    (benedict-test-with-store-dir store-dir
      (benedict-test-with-manual-defer
        (let* ((root (make-temp-file "benedict-compact-budget-" t))
               (benedict-budget-output-reserve 0)
               (script (benedict-provider-fake-script '(((:text "must not dispatch")))))
               (model (benedict-provider-fake-model script :id "compact-budget" :context-window 500))
               stored-session)
          (unwind-protect
              (progn
                (setq stored-session (benedict-distro-new-session
                                 :directory root :model model :configure #'benedict-compact-test--configure :system-prompt nil))
                (let* ((session stored-session)
                       (store (benedict-store-for-session session))
                       (old (benedict-compact-test--append session 'user "old"))
                       (suffix (benedict-compact-test--append session 'assistant (make-string 6000 ?z))))
                  (benedict-store-publish-summary
                   store (copy-tree (benedict-store-cursor store)) (benedict-entry-id suffix)
                   (list (benedict-entry-id old)) (list (benedict-entry-id suffix)) nil
                   (benedict-entry-create :role 'note :content "summary" :meta '(:context t)))
                  (benedict-session-submit session "next")
                  (benedict-test-drain)
                  (should-not (benedict-provider-fake-requests script))
                  (should (eq (car (benedict-session-last-error session))
                              'benedict-budget-context-exhausted))
                  (should (> (plist-get (benedict-budget-session-estimate session) :total) 500))))
            (when stored-session (benedict-store-close-session stored-session))
            (delete-directory root t)))))))

(ert-deftest benedict-compact-store-rejects-split-tool-pairs ()
  "Neither boundary of a replaced range may split a known tool pair."
  (benedict-test-with-store-dir directory
    (let* ((store (benedict-store-open "split" :directory directory))
           (tree (benedict-store-transcript store))
           (call (benedict-store-append
                  store (benedict-transcript-append
                         tree (benedict-entry-create :role 'assistant
                              :content (list (benedict-block-tool-call "c" 'tool nil))))))
           (result (benedict-store-append
                    store (benedict-transcript-append
                           tree (benedict-entry-create :role 'tool-result
                                :content (list (benedict-block-tool-result "c" 'tool "ok"))))))
           (head (benedict-entry-id result))
           (cursor (copy-tree (benedict-store-cursor store))))
      (dolist (range (list (list (list (benedict-entry-id call)) (list head))
                           (list (list head) nil)))
        (should-error (benedict-store-publish-summary
                       store cursor head (car range) (cadr range) nil
                       (benedict-entry-create :role 'note :content "summary"))
                      :type 'benedict-store-error)
        (should (equal (benedict-store-cursor store) cursor))
        (should (eq (benedict-store-state store) 'active))))))

(ert-deftest benedict-compact-ordinary-request-does-not-replay-store ()
  "A path without summary candidates needs no replay for policy or dispatch."
  (benedict-test-with-clean-registries
    (benedict-test-with-store-dir store-dir
      (benedict-test-with-manual-defer
        (let* ((root (make-temp-file "benedict-compact-fast-" t))
               (script (benedict-provider-fake-script '(((:text "ok")))))
               (model (benedict-provider-fake-model script :id "compact-fast"))
               (original (symbol-function 'benedict-store-validated-transcript))
               (replays 0) stored-session)
          (unwind-protect
              (progn
                (write-region "rules" nil (expand-file-name "AGENTS.md" root) nil 'silent)
                (setq stored-session (benedict-distro-new-session
                                 :directory root :model model :configure #'benedict-compact-test--configure))
                (let ((session stored-session))
                  (cl-letf (((symbol-function 'benedict-store-validated-transcript)
                             (lambda (store) (cl-incf replays) (funcall original store))))
                    (should (benedict-store-for-session session))
                    (benedict-compact-context-path session)
                    (benedict-project-active-instructions session)
                    (benedict-session-submit session "go")
                    (benedict-test-drain)
                    (should (benedict-provider-fake-requests script))
                    (should (= replays 0)))))
            (when stored-session (benedict-store-close-session stored-session))
            (delete-directory root t)))))))

(ert-deftest benedict-compact-does-not-trust-mutated-store-entry ()
  "An in-memory marker on an ordinary published entry is not a summary."
  (benedict-test-with-clean-registries
    (benedict-test-with-store-dir store-dir
      (benedict-test-with-manual-defer
        (let* ((root (make-temp-file "benedict-compact-spoof-" t))
               (script (benedict-provider-fake-script '(((:text "ok")))))
               (model (benedict-provider-fake-model script :id "compact-spoof"))
               stored-session)
          (unwind-protect
              (progn
                (setq stored-session (benedict-distro-new-session
                                 :directory root :model model :configure #'benedict-compact-test--configure))
                (let* ((session stored-session)
                       (entry (benedict-compact-test--append session 'note "ordinary" '(:context t))))
                  (setf (benedict-entry-meta entry)
                        '(:context t :benedict-store-compaction (:suffix-ids ("fake"))))
                  (benedict-session-submit session "go")
                  (benedict-test-drain)
                  (should (benedict-provider-fake-requests script))
                  (should (member (benedict-entry-id entry)
                                  (mapcar #'benedict-entry-id
                                          (plist-get (benedict-provider-fake-last-request script) :entries))))))
            (when stored-session (benedict-store-close-session stored-session))
            (delete-directory root t)))))))

(ert-deftest benedict-compact-does-not-trust-unstored-metadata ()
  "An unstored marker cannot reconstruct or select arbitrary entries."
  (benedict-test-with-run
    (let* ((session (benedict-test-session '(((:text "ok")))))
           (entry (benedict-session-append
                   session (benedict-entry-create
                            :role 'note :content "spoof" :meta
                            '(:context t :benedict-store-compaction
                              (:suffix-ids ("fake")))))))
      (benedict-compact-attach session)
      (benedict-session-submit session "go")
      (benedict-test-drain)
      (let ((entries (plist-get (benedict-provider-fake-last-request
                                 (benedict-provider-fake-script-of
                                  (benedict-session-model session))) :entries)))
        (should (equal (mapcar #'benedict-entry-id (butlast entries))
                       (list (benedict-entry-id entry))))))))

(ert-deftest benedict-compact-summary-uses-validated-note-metadata ()
  "A mutated in-memory marker cannot send a retained note to the summarizer."
  (benedict-test-with-clean-registries
    (benedict-test-with-store-dir store-dir
      (benedict-test-with-manual-defer
        (let* ((root (make-temp-file "benedict-summary-validated-" t))
               (script (benedict-provider-fake-script '(((:text "summary")))))
               (model (benedict-provider-fake-model script :id "summary-validated"))
               (benedict-compact-preserve-entries 1) session status)
          (unwind-protect
              (progn
                (setq session (benedict-distro-new-session
                               :directory root :model model :configure #'benedict-compact-test--configure))
                (let* ((note (benedict-compact-test--append session 'note "HIDDEN NOTE" '(:context t)))
                       (_old (benedict-compact-test--append session 'user "summary source"))
                       (_tail (benedict-compact-test--append session 'user "suffix")))
                  (benedict-entry-meta-put note :benedict-store-compaction '(:forged t))
                  (benedict-compact-start session (lambda (value) (setq status value)))
                  (let ((input (benedict-entry-text
                                (car (plist-get (benedict-provider-fake-last-request script) :entries)))))
                    (should (string-match-p "summary source" input))
                    (should-not (string-match-p "HIDDEN NOTE" input)))
                  (benedict-test-drain)
                  (should (eq (car status) 'success))
                  (should (member (benedict-entry-id note)
                                  (plist-get (benedict-entry-meta-get (cadr status) :benedict-store-compaction)
                                             :note-ids)))))
            (when session (benedict-store-close-session session))
            (delete-directory root t)))))))

(ert-deftest benedict-compact-summary-uses-validated-eligibility-and-order ()
  "Mutated in-memory eligibility cannot expose notes or hide stored tool results."
  (benedict-test-with-clean-registries
    (benedict-test-with-store-dir store-dir
      (benedict-test-with-manual-defer
        (let* ((root (make-temp-file "benedict-summary-eligibility-" t))
               (script (benedict-provider-fake-script '(((:text "summary")))))
               (model (benedict-provider-fake-model script :id "summary-eligibility"))
               (benedict-compact-preserve-entries 1) session status)
          (unwind-protect
              (progn
                (setq session (benedict-distro-new-session
                               :directory root :model model :configure #'benedict-compact-test--configure))
                (let* ((private (benedict-compact-test--append session 'note "PRIVATE NOTE"))
                       (user (benedict-compact-test--append session 'user "STORED USER"))
                       (call (benedict-compact-test--append
                              session 'assistant (list (benedict-block-tool-call "pair-id" 'tool nil))))
                       (result (benedict-compact-test--append
                                session 'tool-result
                                (list (benedict-block-tool-result "pair-id" 'tool "STORED RESULT"))))
                       (_tail (benedict-compact-test--append session 'user "suffix")))
                  (benedict-entry-meta-put private :context t)
                  (setf (benedict-entry-role user) 'note
                        (benedict-entry-content user) (benedict-entry-normalize-content "MUTATED USER")
                        (benedict-entry-role result) 'note
                        (benedict-entry-content result) (benedict-entry-normalize-content "MUTATED RESULT"))
                  (benedict-compact-start session (lambda (value) (setq status value)))
                  (let ((input (benedict-entry-text
                                (car (plist-get (benedict-provider-fake-last-request script) :entries)))))
                    (should-not (string-match-p "PRIVATE NOTE" input))
                    (should-not (string-match-p "MUTATED" input))
                    (should (string-match-p "STORED USER" input))
                    (should (string-match-p "pair-id" input))
                    (should (string-match-p "STORED RESULT" input))
                    (should (< (string-match "STORED USER" input)
                               (string-match "pair-id" input)
                               (string-match "STORED RESULT" input))))
                  (benedict-test-drain)
                  (should (eq (car status) 'success))
                  (let ((metadata (benedict-entry-meta-get (cadr status) :benedict-store-compaction)))
                    (should (member (benedict-entry-id call) (plist-get metadata :replaced-ids)))
                    (should (member (benedict-entry-id result) (plist-get metadata :replaced-ids)))
                    (should-not (member (benedict-entry-id private) (plist-get metadata :note-ids))))))
            (when session (benedict-store-close-session session))
            (delete-directory root t)))))))

(ert-deftest benedict-compact-refuses-unpublished-path-before-provider ()
  "An unpublished selected head is rejected without sending a summary request."
  (benedict-test-with-clean-registries
    (benedict-test-with-store-dir store-dir
      (benedict-test-with-manual-defer
        (let* ((root (make-temp-file "benedict-summary-unpublished-" t))
               (script (benedict-provider-fake-script '(((:text "summary")))))
               (model (benedict-provider-fake-model script :id "summary-unpublished")) session)
          (unwind-protect
              (progn
                (setq session (benedict-distro-new-session
                               :directory root :model model :configure #'benedict-compact-test--configure))
                (benedict-session-append session (benedict-entry-create :role 'user :content "unpublished"))
                (should-error (benedict-compact-start session #'ignore) :type 'benedict-store-error)
                (should-not (benedict-provider-fake-requests script))
                (should-error (benedict-store-close-session session) :type 'benedict-store-error)
                (setq session nil))
            (when session (benedict-store-close-session session))
            (delete-directory root t)))))))

(ert-deftest benedict-compact-manual-publishes-and-resumes ()
  "The public manual operation summarizes without tools and retains a suffix."
  (benedict-test-with-clean-registries
    (benedict-test-with-store-dir store-dir
      (benedict-test-with-manual-defer
        (let* ((root (make-temp-file "benedict-manual-" t))
               (script (benedict-provider-fake-script '(((:text "short summary")) ((:text "continued")))))
               (model (benedict-provider-fake-model script :id "manual")) stored-session result)
          (unwind-protect
              (progn
                (setq stored-session (benedict-distro-new-session
                                 :directory root :model model :configure #'benedict-compact-test--configure))
                (let* ((session stored-session)
                       (id (benedict-session-id session))
                       (old (benedict-compact-test--append session 'user "old"))
                       (note (benedict-compact-test--append session 'note "remember" '(:context t)))
                       (tail (benedict-compact-test--append session 'user "recent"))
                       (benedict-compact-preserve-entries 1))
                  (benedict-compact-start session (lambda (status) (setq result status)))
                  (should-not (plist-get (benedict-provider-fake-last-request script) :tools))
                  (benedict-test-drain)
                  (should (eq (car result) 'success))
                  (let ((summary-id (benedict-session-head session)))
                    (should-not (equal summary-id (benedict-entry-id tail)))
                    (should (benedict-session-entry session (benedict-entry-id old)))
                    (benedict-store-close-session stored-session)
                    (setq stored-session (benedict-distro-resume-session id :model model :configure #'benedict-compact-test--configure)
                          session stored-session)
                    (benedict-session-submit session "next")
                    (benedict-test-drain)
                    (let ((entries (benedict-compact-test--without-scopes
                                    (plist-get (benedict-provider-fake-last-request script) :entries))))
                      (should (equal (seq-take (mapcar #'benedict-entry-id entries) 3)
                                     (list summary-id (benedict-entry-id note) (benedict-entry-id tail))))))))
            (when stored-session (benedict-store-close-session stored-session))
            (delete-directory root t)))))))

(ert-deftest benedict-compact-manual-cancel-failure-and-stale-reply ()
  "Cancellation, provider failure and stale results leave a usable branch."
  (dolist (case '(cancel stale cursor failure tool-call oversized))
    (benedict-test-with-clean-registries
      (benedict-test-with-store-dir store-dir
        (benedict-test-with-manual-defer
          (let* ((root (make-temp-file "benedict-manual-failure-" t))
                 (turn (pcase case
                         ('failure '((:error :reason error :message "failure")))
                         ('tool-call '((:tool-call dangerous nil)))
                         ('oversized (list (list :text (make-string 50000 ?x))))
                         (_ '((:text "summary")))))
                 (script (benedict-provider-fake-script (list turn '((:text "continued")))))
                 (model (benedict-provider-fake-model script :id "manual-failure"))
                 (benedict-compact-preserve-entries 1)
                 stored-session result handler)
            (unwind-protect
                (progn
                    (setq stored-session (benedict-distro-new-session
                                   :directory root :model model :configure #'benedict-compact-test--configure))
                  (let* ((session stored-session)
                         (old (benedict-compact-test--append session 'user "old"))
                         (tail (benedict-compact-test--append session 'user "tail"))
                         (original (symbol-function 'benedict-provider-stream)))
                    (cl-letf (((symbol-function 'benedict-provider-stream)
                               (lambda (m r h) (setq handler h) (funcall original m r h))))
                      (benedict-compact-start session (lambda (status) (setq result status))))
                    (pcase case
                      ('cancel (should (benedict-compact-cancel session)))
                      ('stale (setq tail (benedict-compact-test--append session 'user "new head")))
                      ('cursor (benedict-session-fork session (benedict-entry-id old))
                               (benedict-session-fork session (benedict-entry-id tail))))
                    (benedict-test-drain)
                    (when (eq case 'cancel)
                      (funcall handler '(:type :block-start :index 0 :block-type text))
                      (funcall handler '(:type :block-delta :index 0 :delta "late"))
                      (funcall handler '(:type :done :reason stop)))
                    (should (eq (car result) (if (eq case 'cancel) 'cancelled 'error)))
                    (should (equal (benedict-session-head session) (benedict-entry-id tail)))
                    (should (benedict-session-entry session (benedict-entry-id old)))
                    (benedict-session-submit session "continue")
                    (benedict-test-drain)
                    (should (= 2 (length (benedict-provider-fake-requests script))))))
              (when stored-session (benedict-store-close-session stored-session))
              (delete-directory root t))))))))

(defmacro benedict-compact-test--with-session (turns &rest body)
  "Run BODY with a stored SESSION whose MODEL replays TURNS from SCRIPT."
  (declare (indent 1))
  `(let ((benedict-compact-preserve-entries 1)
         (benedict-budget-output-reserve 100)
         (script (benedict-provider-fake-script ,turns)))
     (benedict-test-with-stored-session
         (session store-dir :model (benedict-provider-fake-model
                                    script :id "sized" :context-window 2000)
                  :setup #'benedict-compact-attach)
       (let ((model (benedict-session-model session)))
         (ignore script model)
         ,@body))))

(defun benedict-compact-test--run (session)
  "Compact SESSION to completion and return the outcome."
  (let (status)
    (benedict-compact-start session (lambda (value) (setq status value)))
    (benedict-test-drain)
    status))

(defun benedict-compact-test--inputs (script)
  "Return the summary input text of every request SCRIPT received."
  (mapcar (lambda (request) (benedict-entry-text (car (plist-get request :entries))))
          (benedict-provider-fake-requests script)))

(defun benedict-compact-test--ids (summary key)
  "Return the ids SUMMARY records under KEY."
  (plist-get (benedict-entry-meta-get summary :benedict-store-compaction) key))

(ert-deftest benedict-compact-sizes-requests-from-the-window ()
  "A large window takes history far beyond a fixed small cap in one request."
  (benedict-compact-test--with-session '(((:text "summary")))
    (setf (benedict-model-context-window model) 1000000)
    (dotimes (_ 4) (benedict-compact-test--append session 'user (make-string 100000 ?x)))
    (benedict-compact-test--append session 'user "tail")
    (should (eq 'success (car (benedict-compact-test--run session))))
    (should (= 1 (length (benedict-provider-fake-requests script))))))

(ert-deftest benedict-compact-folds-oversized-history-in-order ()
  "History beyond the window is summarized through several bounded requests."
  (benedict-compact-test--with-session
      (cl-loop for i below 12 collect `((:text ,(format "SUMMARY-%d" i))))
    (let* ((ids (cl-loop for i below 6
                         collect (benedict-entry-id
                                  (benedict-compact-test--append
                                   session 'user (concat (format "MARK%d" i) (make-string 3000 ?x))))))
           (tail (benedict-compact-test--append session 'user "tail"))
           (status (benedict-compact-test--run session))
           (inputs (benedict-compact-test--inputs script))
           (all (string-join inputs "\n")))
      (should (eq 'success (car status)))
      (should (> (length inputs) 1))
      (should (equal (benedict-entry-text (cadr status))
                     (format "SUMMARY-%d" (1- (length inputs)))))
      (should (equal ids (benedict-compact-test--ids (cadr status) :replaced-ids)))
      (should (equal (list (benedict-entry-id tail))
                     (benedict-compact-test--ids (cadr status) :suffix-ids)))
      (cl-loop for input in (cdr inputs) for i from 0
               do (should (string-search (format "SUMMARY-%d" i) input)))
      (dotimes (i 5)
        (should (< (string-search (format "MARK%d" i) all)
                   (string-search (format "MARK%d" (1+ i)) all))))
      (dolist (request (benedict-provider-fake-requests script))
        (should (<= (plist-get (benedict-budget-estimate request) :total) 2000))))))

(ert-deftest benedict-compact-sends-one-oversized-entry-in-pieces ()
  "A single entry larger than the window is summarized whole, in pieces."
  (benedict-compact-test--with-session (make-list 12 '((:text "summary")))
    (benedict-compact-test--append session 'user (make-string 9000 ?é))
    (benedict-compact-test--append session 'user "tail")
    (should (eq 'success (car (benedict-compact-test--run session))))
    (let ((inputs (benedict-compact-test--inputs script)))
      (should (> (length inputs) 1))
      (should (= 9000 (cl-count ?é (string-join inputs))))
      (dolist (request (benedict-provider-fake-requests script))
        (should (<= (plist-get (benedict-budget-estimate request) :total) 2000))))))

(ert-deftest benedict-compact-request-cap-keeps-pairs-intact ()
  "At the request cap, only whole covered groups are replaced."
  (let ((benedict-compact-input-limit 800)
        (benedict-compact-max-requests 1))
    (benedict-compact-test--with-session '(((:text "summary")))
      (let* ((old (benedict-compact-test--append session 'user "old"))
             (call (benedict-compact-test--append
                    session 'assistant (list (benedict-block-tool-call "pair" 'tool nil))))
             (result (benedict-compact-test--append
                      session 'tool-result
                      (list (benedict-block-tool-result "pair" 'tool (make-string 2000 ?x))))))
        (benedict-compact-test--append session 'user "tail")
        (let ((status (benedict-compact-test--run session)))
          (should (eq 'success (car status)))
          (should (= 1 (length (benedict-provider-fake-requests script))))
          (should (equal (list (benedict-entry-id old))
                         (benedict-compact-test--ids (cadr status) :replaced-ids)))
          (dolist (entry (list call result))
            (should (member (benedict-entry-id entry)
                            (benedict-compact-test--ids (cadr status) :suffix-ids)))))))))

(ert-deftest benedict-compact-later-failure-or-cancel-publishes-nothing ()
  "Losing a later summary request leaves the original head."
  (dolist (case '(failure cancel))
    (let ((benedict-compact-input-limit 800))
      (benedict-compact-test--with-session
          (list '((:text "partial"))
                (if (eq case 'failure) '((:error :reason error :message "down"))
                  '((:text "never"))))
        (dotimes (_ 3) (benedict-compact-test--append session 'user (make-string 500 ?x)))
        (let ((head (benedict-session-head session)) status)
          (benedict-compact-start session (lambda (value) (setq status value)))
          (should (benedict-test-run-until
                   (lambda () (= 2 (length (benedict-provider-fake-requests script))))))
          (when (eq case 'cancel) (should (benedict-compact-cancel session)))
          (benedict-test-drain)
          (should (eq (car status) (if (eq case 'cancel) 'cancelled 'error)))
          (should (equal head (benedict-session-head session))))))))

(ert-deftest benedict-compact-retries-refused-summary-smaller ()
  "A summary request refused as too large is retried in smaller parts."
  (benedict-compact-test--with-session
      (cons '((:error :reason error :message "maximum context length exceeded"))
            (make-list 6 '((:text "summary"))))
    (dotimes (_ 4) (benedict-compact-test--append session 'user (make-string 1000 ?x)))
    (benedict-compact-test--append session 'user "tail")
    (should (eq 'success (car (benedict-compact-test--run session))))
    (let ((inputs (benedict-compact-test--inputs script)))
      (should (>= (length inputs) 3))
      (dolist (input (cdr inputs))
        (should (<= (length input) (/ (length (car inputs)) 2))))))
  (benedict-compact-test--with-session
      (make-list 12 '((:error :reason error :message "prompt is too long")))
    (benedict-compact-test--append session 'user (make-string 4000 ?x))
    (benedict-compact-test--append session 'user "tail")
    (let ((head (benedict-session-head session)))
      (should (eq 'error (car (benedict-compact-test--run session))))
      (should (= 4 (length (benedict-provider-fake-requests script))))
      (should (equal head (benedict-session-head session))))))

(ert-deftest benedict-compact-respects-an-earlier-refusal ()
  "After the provider refused a conversation, summary requests stay below it."
  (benedict-compact-test--with-session
      (cons '((:error :reason error :message "context_length_exceeded"))
            (make-list 8 '((:text "summary"))))
    (setf (benedict-model-context-window model) 100000)
    (benedict-budget-attach session)
    (dotimes (_ 4) (benedict-compact-test--append session 'user (make-string 2000 ?x)))
    (benedict-session-submit session "go")
    (benedict-test-drain)
    (should (= 1 (length (benedict-provider-fake-requests script))))
    (let ((refused (plist-get (benedict-budget-session-estimate session) :input)))
      (should (eq 'success (car (benedict-compact-test--run session))))
      (should (> (length (benedict-provider-fake-requests script)) 2))
      (dolist (request (cdr (benedict-provider-fake-requests script)))
        (should (< (plist-get (benedict-budget-estimate request) :input) refused))))))

(ert-deftest benedict-compact-leaves-out-reasoning-and-opaque-data ()
  "Summarizers read the conversation without reasoning, signatures or images."
  (benedict-compact-test--with-session '(((:text "summary")))
    (benedict-compact-test--append
     session 'user (list (benedict-block-text "QUESTION")
                         (benedict-block-image "IMAGEDATA" "image/png")))
    (benedict-compact-test--append
     session 'assistant (list (benedict-block-thinking
                               "MUSING" :signature '(:item-id "rs" :encrypted-content "CIPHER"))
                              (benedict-block-text "ANSWER")))
    (benedict-compact-test--append session 'assistant "PARTIAL" '(:stop-reason error))
    (benedict-compact-test--append session 'user "tail")
    (should (eq 'success (car (benedict-compact-test--run session))))
    (let ((input (car (benedict-compact-test--inputs script))))
      (dolist (kept '("QUESTION" "ANSWER")) (should (string-search kept input)))
      (dolist (gone '("IMAGEDATA" "MUSING" "CIPHER" "PARTIAL"))
        (should-not (string-search gone input))))))

(ert-deftest benedict-compact-synchronous-chunks-complete-once ()
  "A provider answering every part synchronously still completes once."
  (let ((benedict-compact-input-limit 800))
    (benedict-compact-test--with-session nil
      (dotimes (_ 4) (benedict-compact-test--append session 'user (make-string 500 ?x)))
      (let (results (calls 0))
        (cl-letf (((symbol-function 'benedict-provider-stream)
                   (lambda (_model _request handler)
                     (cl-incf calls)
                     (funcall handler '(:type :block-start :index 0 :block-type text))
                     (funcall handler '(:type :block-delta :index 0 :delta "s"))
                     (funcall handler '(:type :done :reason stop))
                     (funcall handler '(:type :done :reason stop))
                     #'ignore)))
          (benedict-compact-start session (lambda (value) (push value results))))
        (should (= 3 calls))
        (should (equal '(success) (mapcar #'car results)))))))

(ert-deftest benedict-compact-manual-repeated-does-not-resummarize-inherited-suffix ()
  "A later summary excludes the old suffix which reconstruction retains."
  (benedict-test-with-clean-registries
    (benedict-test-with-store-dir store-dir
      (benedict-test-with-manual-defer
        (let* ((root (make-temp-file "benedict-manual-repeat-" t))
               (script (benedict-provider-fake-script '(((:text "first summary"))
                                                         ((:text "second summary")))))
               (model (benedict-provider-fake-model script :id "repeat-manual"))
               (benedict-compact-preserve-entries 1) stored-session status)
          (unwind-protect
              (progn
                (setq stored-session (benedict-distro-new-session
                                 :directory root :model model :configure #'benedict-compact-test--configure))
                (let* ((session stored-session)
                       (_old (benedict-compact-test--append session 'user "old"))
                       (suffix (benedict-compact-test--append session 'user "RETAINED SUFFIX")))
                  (benedict-compact-start session (lambda (value) (setq status value)))
                  (benedict-test-drain)
                  (should (eq (car status) 'success))
                  (benedict-compact-test--append session 'user "later")
                  (benedict-compact-start session (lambda (value) (setq status value)))
                  (let ((input (benedict-entry-text
                                (car (plist-get (benedict-provider-fake-last-request script) :entries)))))
                    (should (string-match-p "first summary" input))
                    (should-not (string-match-p "RETAINED SUFFIX" input)))
                  (benedict-test-drain)
                  (should (eq (car status) 'success))
                  (should (member (benedict-entry-id suffix)
                                  (mapcar #'benedict-entry-id (benedict-compact-context-path session))))))
            (when stored-session (benedict-store-close-session stored-session))
            (delete-directory root t)))))))

(ert-deftest benedict-compact-chat-command-and-abort ()
  "The chat key starts compaction and the ordinary abort cancels it."
  (benedict-test-with-clean-registries
    (benedict-test-with-store-dir store-dir
      (benedict-test-with-manual-defer
        (let* ((root (make-temp-file "benedict-chat-compact-" t))
               (script (benedict-provider-fake-script '(((:text "summary")))))
               (model (benedict-provider-fake-model script :id "chat-compact"))
               (benedict-compact-preserve-entries 1) stored-session buffer)
          (unwind-protect
              (progn
                (should (eq (lookup-key benedict-chat-mode-map (kbd "C-c C-k"))
                            #'benedict-chat-compact))
                (setq stored-session (benedict-distro-new-session
                                 :directory root :model model :configure #'benedict-compact-test--configure))
                (let* ((session stored-session)
                       (_old (benedict-compact-test--append session 'user "old"))
                       (tail (benedict-compact-test--append session 'user "tail")))
                  (setq buffer (benedict-chat-for-session session))
                  (with-current-buffer buffer
                    (call-interactively (key-binding (kbd "C-c C-k")))
                    (benedict-chat-abort))
                  (benedict-test-drain)
                  (should (equal (benedict-entry-id tail) (benedict-session-head session)))
                  (should-not (benedict-session-get session :benedict-compact-cancel))))
            (when (buffer-live-p buffer) (kill-buffer buffer))
            (when stored-session (benedict-store-close-session stored-session))
            (delete-directory root t)))))))

(defmacro benedict-compact-test--with-observed (turns &rest body)
  "Run BODY with a stored SESSION, its model replaying TURNS.
CHANGES collects (ACTIVE-P OBSERVED-P) for each state change, newest first."
  (declare (indent 1))
  `(let ((benedict-compact-preserve-entries 1))
     (benedict-test-with-stored-session
         (session store-dir :model (benedict-provider-fake-model
                                    (benedict-provider-fake-script ,turns) :id "observed")
                  :setup #'benedict-compact-attach)
       (let ((model (benedict-session-model session)) changes)
         (ignore model)
         (add-hook 'benedict-compact-state-change-functions
                   (lambda (current active)
                     (should (eq current session))
                     (push (list active (and (benedict-compact-active-p current) t))
                           changes)
                     'ignored))
         ,@body))))

(ert-deftest benedict-compact-state-changes-on-every-outcome ()
  "Each started compaction reports one start and one end, however it ends."
  (dolist (case '((success success ((:text "summary")))
                  (cancel cancelled ((:text "summary")))
                  (thunk cancelled ((:text "summary")))
                  (detach cancelled ((:text "summary")))
                  (failure error ((:error :reason error :message "failure")))
                  (invalid error ((:tool-call dangerous nil)))
                  (store error ((:text "summary")))))
    (pcase-let ((`(,outcome ,expected ,turn) case))
      (benedict-compact-test--with-observed (list turn)
        (let (result cancel observed-by-callback)
          (benedict-compact-test--append session 'user "old")
          (benedict-compact-test--append session 'user "tail")
          (should-not (benedict-compact-active-p session))
          (setq cancel (benedict-compact-start
                        session (lambda (status)
                                  (setq result status observed-by-callback changes))))
          (should (benedict-compact-active-p session))
          (should (equal changes '((t t))))
          (should-error (benedict-compact-start session #'ignore)
                        :type 'benedict-compact-error)
          (should (equal changes '((t t))))
          (pcase outcome
            ('cancel (should (benedict-compact-cancel session)))
            ('thunk (funcall cancel))
            ('detach (benedict-compact-detach session)))
          (if (eq outcome 'store)
              (cl-letf (((symbol-function 'benedict-store-publish-summary)
                         (lambda (&rest _) (signal 'benedict-store-error '("no")))))
                (benedict-test-drain))
            (benedict-test-drain))
          (should (eq (car result) expected))
          (should-not (benedict-compact-active-p session))
          (should (equal changes '((nil nil) (t t))))
          (should (equal observed-by-callback changes))
          (funcall cancel)
          (should-not (benedict-compact-cancel session))
          (should (equal changes '((nil nil) (t t)))))))))

(ert-deftest benedict-compact-state-changes-for-synchronous-streams ()
  "Startup refusal is silent; synchronous completion or failure still pairs."
  (benedict-compact-test--with-observed nil
    (should-not (benedict-compact-cancel session))
    (should-error (benedict-compact-start session #'ignore) :type 'benedict-compact-error)
    (should-not changes)
    (benedict-compact-test--append session 'user "old")
    (benedict-compact-test--append session 'user "tail")
    (dolist (complete '(nil t))
      (dolist (fail '(nil t))
        (when (or complete fail)
          (setq changes nil)
          (cl-letf (((symbol-function 'benedict-provider-stream)
                     (lambda (_model _request handler)
                       (when complete (funcall handler '(:type :error :reason error)))
                       (when fail (error "Stream failed"))
                       nil)))
            (if fail
                (should-error (benedict-compact-start session #'ignore))
              (benedict-compact-start session #'ignore)))
          (should-not (benedict-compact-active-p session))
          (should (equal changes '((nil nil) (t t)))))))))

(ert-deftest benedict-compact-state-observer-cannot-wedge-compaction ()
  "A failing observer is contained, and cancelling at start sends nothing."
  (benedict-compact-test--with-observed '(((:text "summary")))
    (let ((script (benedict-provider-fake-script-of model)) result)
      (benedict-compact-test--append session 'user "old")
      (benedict-compact-test--append session 'user "tail")
      (let ((canceller (benedict-session-add-hook
                        session 'benedict-compact-state-change-functions
                        (lambda (current active)
                          (when active (benedict-compact-cancel current))))))
        (benedict-compact-start session (lambda (status) (setq result status)))
        (benedict-session-remove-hook session 'benedict-compact-state-change-functions
                                      canceller))
      (should (equal result '(cancelled)))
      (should-not (benedict-provider-fake-requests script))
      (should (equal changes '((nil nil) (t t))))
      (benedict-session-add-hook session 'benedict-compact-state-change-functions
                                 (lambda (&rest _) (error "Observer failed")))
      (cl-letf (((symbol-function 'display-warning) #'ignore))
        (benedict-compact-start session (lambda (status) (setq result status)))
        (benedict-test-drain))
      (should (eq (car result) 'success))
      (should-not (benedict-compact-active-p session)))))

(ert-deftest benedict-compact-state-observer-error-spares-later-observers ()
  "A failing observer does not hide start or end from later observers."
  (dolist (failing-on '((nil) (t) (t nil)))
    (benedict-compact-test--with-observed '(((:text "summary")))
      (let (seen warnings result)
        (benedict-compact-test--append session 'user "old")
        (benedict-compact-test--append session 'user "tail")
        (benedict-session-add-hook
         session 'benedict-compact-state-change-functions
         (lambda (_current active)
           (when (memq active failing-on) (error "Observer failed")))
         -10)
        (benedict-session-add-hook
         session 'benedict-compact-state-change-functions
         (lambda (current active)
           (push (list active (and (eq current session) (eq benedict-current-session session)))
                 seen))
         10)
        (cl-letf (((symbol-function 'display-warning)
                   (lambda (_type message &rest _) (push message warnings))))
          (benedict-compact-start session (lambda (status) (setq result status)))
          (benedict-test-drain))
        (should (eq (car result) 'success))
        (should (equal (reverse seen) '((t t) (nil t))))
        (should (equal warnings (make-list (length failing-on) "Observer failed")))))))

(ert-deftest benedict-compact-retains-ambiguous-and-unresolved-calls ()
  "Only compact calls with unambiguous, matching results."
  (dolist (case '((duplicate-result-b 1) (duplicate-result-b 3)
                  (duplicate-result-a 1) (duplicate-result-a 3)
                  (wrong-name 1) (wrong-source 1) (unresolved 1)
                  (interleaved-unresolved 1) (overlapping-unresolved 1)
                  (multi-call-unresolved 1) (resolved-reuse 1) (interleaved-reuse 1)))
    (ert-info ((format "Compaction case %S" case))
      (benedict-compact-test--with-session '(((:text "summary")))
        (let* ((benedict-compact-preserve-entries (cadr case))
               (kind (car case))
               (safe (benedict-compact-test--append session 'user "safe prefix"))
               (first (benedict-compact-test--append
                       session 'assistant
                       (append (list (benedict-block-tool-call "x" 'first-tool nil))
                               (when (eq kind 'multi-call-unresolved)
                                 (list (benedict-block-tool-call "y" 'other-tool nil)))))))
          (pcase kind
            ((or 'duplicate-result-b 'duplicate-result-a)
             (let ((second (benedict-compact-test--append
                            session 'assistant
                            (list (benedict-block-tool-call "x" 'first-tool nil)))))
               (benedict-compact-test--append
                session 'tool-result
                (list (benedict-block-tool-result "x" 'first-tool "done"))
                (list :benedict-call-entry
                      (benedict-entry-id (if (eq kind 'duplicate-result-a) first second))))))
            ('wrong-name
             (benedict-compact-test--append
              session 'tool-result (list (benedict-block-tool-result "x" 'other-tool "done"))))
            ('wrong-source
             (benedict-compact-test--append
              session 'tool-result (list (benedict-block-tool-result "x" 'first-tool "done"))
              '(:benedict-call-entry "unrelated-entry")))
            ((or 'interleaved-unresolved 'interleaved-reuse)
             (benedict-compact-test--append
              session 'assistant
              (append (list (benedict-block-tool-result "x" 'first-tool "done")
                            (benedict-block-tool-call "x" 'first-tool nil))
                      (when (eq kind 'interleaved-reuse)
                        (list (benedict-block-tool-result "x" 'first-tool "done"))))))
            ('overlapping-unresolved
             (benedict-compact-test--append
              session 'assistant (list (benedict-block-tool-call "y" 'other-tool nil)))
             (benedict-compact-test--append
              session 'tool-result (list (benedict-block-tool-result "x" 'first-tool "done"))))
            ('multi-call-unresolved
             (benedict-compact-test--append
              session 'tool-result (list (benedict-block-tool-result "x" 'first-tool "done"))))
            ('resolved-reuse
             (benedict-compact-test--append
              session 'tool-result (list (benedict-block-tool-result "x" 'first-tool "done"))
              (list :benedict-call-entry (benedict-entry-id first)))
             (let ((second (benedict-compact-test--append
                            session 'assistant
                            (list (benedict-block-tool-call "x" 'second-tool nil)))))
               (benedict-compact-test--append
                session 'tool-result (list (benedict-block-tool-result "x" 'second-tool "done"))
                (list :benedict-call-entry (benedict-entry-id second))))))
          (benedict-compact-test--append session 'user "tail")
          (let* ((path (benedict-session-path session))
                 (expected (if (memq kind '(resolved-reuse interleaved-reuse))
                               (butlast path) (list safe)))
                 (status (benedict-compact-test--run session)))
            (should (eq (car status) 'success))
            (should (equal (mapcar #'benedict-entry-id expected)
                           (benedict-compact-test--ids (cadr status) :replaced-ids)))
            (should (equal (mapcar #'benedict-entry-id (nthcdr (length expected) path))
                           (benedict-compact-test--ids (cadr status) :suffix-ids)))
            (unless (memq kind '(resolved-reuse interleaved-reuse))
              (should-not (string-search "first-tool" (car (benedict-compact-test--inputs script)))))))))))

(ert-deftest benedict-compact-refuses-when-first-call-is-unresolved ()
  "Without a safe prefix, do not send a summary request or publish a branch."
  (benedict-compact-test--with-session '(((:text "summary")))
    (benedict-compact-test--append
     session 'assistant (list (benedict-block-tool-call "x" 'first-tool nil)))
    (benedict-compact-test--append session 'user "tail")
    (let ((head (benedict-session-head session)))
      (should-error (benedict-compact-start session #'ignore) :type 'benedict-compact-error)
      (should-not (benedict-provider-fake-requests script))
      (should (equal head (benedict-session-head session))))))

(provide 'benedict-compact-test)
;;; benedict-compact-test.el ends here
