;;; benedict-compact-test.el --- Compacted request integration -*- lexical-binding: t; -*-

;;; Code:
(require 'ert)
(require 'test-helper)
(require 'benedict-distro)

(defun benedict-compact-test--append (session role content &optional meta)
  "Append ROLE, CONTENT and META to SESSION and persist the entry."
  (let ((entry (benedict-session-append
                session (benedict-entry-create :role role :content content :meta meta))))
    (benedict-store-append (benedict-store-for-session session) entry)))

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
               workspace)
          (unwind-protect
              (progn
                (benedict-workspace-register-tool-profile 'compact-test (lambda () nil))
                (setq workspace (benedict-distro-new-project-session
                                 :directory root :model model :tool-profile 'compact-test
                                 :system-prompt nil))
                (let* ((session (benedict-workspace-session workspace))
                       (store (benedict-store-for-session session))
                       (id (benedict-session-id session))
                       (old (benedict-compact-test--append session 'user (make-string 2000 ?x)))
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
                         (entries (plist-get request :entries)))
                    (should request)
                    (should (equal (mapcar #'benedict-entry-id (butlast entries))
                                   (mapcar #'benedict-entry-id (list summary note call result))))
                    (should (< (plist-get (benedict-budget-session-estimate session) :total) 1000)))
                  (benedict-workspace-close workspace)
                  (setq workspace (benedict-distro-resume-project-session id))
                  (setq session (benedict-workspace-session workspace))
                  (benedict-session-submit session "resume")
                  (benedict-test-drain)
                  (let ((entries (plist-get (benedict-provider-fake-last-request script) :entries)))
                    (should (equal (mapcar #'benedict-entry-id (seq-take entries 4))
                                   (mapcar #'benedict-entry-id (list summary note call result)))))))
            (when workspace (benedict-workspace-close workspace))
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
               workspace)
          (unwind-protect
              (progn
                (benedict-workspace-register-tool-profile 'compact-test (lambda () nil))
                (setq workspace (benedict-distro-new-project-session
                                 :directory root :model model :tool-profile 'compact-test))
                (let* ((session (benedict-workspace-session workspace))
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
                  (let ((entries (plist-get (benedict-provider-fake-last-request script) :entries)))
                    (should (equal (mapcar #'benedict-entry-id (butlast entries))
                                   (mapcar #'benedict-entry-id (list second note call result tail)))))
                  (benedict-session-fork session old-head)
                  (benedict-session-submit session "old branch")
                  (benedict-test-drain)
                  (let ((entries (plist-get (benedict-provider-fake-last-request script) :entries)))
                    (should (equal (mapcar #'benedict-entry-id (butlast entries))
                                   (mapcar #'benedict-entry-id (list old note call result tail)))))))
            (when workspace (benedict-workspace-close workspace))
            (delete-directory root t)))))))

(ert-deftest benedict-compact-restarts-with-compacted-project-and-skill ()
  "Even a root replacement preserves workspace, project and skill state."
  (benedict-test-with-clean-registries
    (benedict-test-with-store-dir store-dir
      (benedict-test-with-manual-defer
        (let* ((root (make-temp-file "benedict-compact-instructions-" t))
               (skill-dir (expand-file-name ".agents/skills/helper" root))
               (script (benedict-provider-fake-script '(((:thinking "reasoning") (:text "summary"))
                                                        ((:text "ok")) ((:text "again")))))
               (model (benedict-provider-fake-model script :id "compact-instructions"))
               (benedict-compact-preserve-entries 1)
               workspace status)
          (unwind-protect
              (progn
                (write-region "PROJECT RULE" nil (expand-file-name "AGENTS.md" root) nil 'silent)
                (make-directory skill-dir t)
                (write-region "---\ndescription: helper\n---\nSKILL RULE" nil
                              (expand-file-name "SKILL.md" skill-dir) nil 'silent)
                (benedict-workspace-register-tool-profile 'compact-test (lambda () nil))
                (setq workspace (benedict-distro-new-project-session
                                 :directory root :model model :tool-profile 'compact-test))
                (let* ((session (benedict-workspace-session workspace))
                       (id (benedict-session-id session)))
                  (benedict-skills-load session "helper")
                  (benedict-compact-test--append session 'user "old conversation")
                  (benedict-compact-start session (lambda (value) (setq status value)))
                  (benedict-test-drain)
                  (should (eq (car status) 'success))
                  (dolist (prompt '("now" "resumed"))
                    (when (equal prompt "resumed")
                      (benedict-workspace-close workspace)
                      (should (member id (mapcar #'benedict-workspace-summary-session-id
                                                 (benedict-workspace-list root))))
                      (setq workspace (benedict-distro-resume-project-session id)
                            session (benedict-workspace-session workspace)))
                    (benedict-session-submit session prompt)
                    (benedict-test-drain)
                    (let* ((entries (plist-get (benedict-provider-fake-last-request script) :entries))
                           (texts (mapcar #'benedict-entry-text entries)))
                      (should (= 1 (cl-count-if (lambda (text) (string-match-p "PROJECT RULE" text)) texts)))
                      (should (= 1 (cl-count-if (lambda (text) (string-match-p "SKILL RULE" text)) texts)))
                      (should (= 1 (cl-count "summary" texts :test #'equal)))))))
            (when workspace (benedict-workspace-close workspace))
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
                 workspace requests)
            (unwind-protect
                (progn
                  (make-directory project-skill t)
                  (make-directory user-skill t)
                  (write-region project-text nil (expand-file-name "SKILL.md" project-skill) nil 'silent)
                  (write-region user-text nil (expand-file-name "SKILL.md" user-skill) nil 'silent)
                  (benedict-workspace-register-tool-profile 'compact-test (lambda () nil))
                  (setq workspace (benedict-distro-new-project-session
                                   :directory root :model model :tool-profile 'compact-test))
                  (let* ((session (benedict-workspace-session workspace))
                         (store (benedict-store-for-session session))
                         (id (benedict-session-id session))
                         (old (benedict-compact-test--append session 'user "old")))
                    (benedict-skills-load session "shared" 'project)
                    (let* ((project-note (car (last (benedict-session-path session))))
                           (first (benedict-store-publish-summary
                                   store (copy-tree (benedict-store-cursor store))
                                   (benedict-session-head session) (list (benedict-entry-id old))
                                   (list (benedict-entry-id project-note)) nil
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
                        (benedict-workspace-close workspace)
                        (setq workspace (benedict-distro-resume-project-session id)
                              session (benedict-workspace-session workspace)))
                      (benedict-session-submit session prompt)
                      (benedict-test-drain)
                      (push (plist-get (benedict-provider-fake-last-request script) :entries) requests))
                    (should (= 2 (length (benedict-provider-fake-requests script))))
                    (dolist (entries requests)
                      (let ((notes (seq-filter (lambda (entry)
                                                 (benedict-entry-meta-get entry :benedict-skill)) entries)))
                        (should (= 1 (length notes)))
                        (should (eq (plist-get (benedict-entry-meta-get (car notes) :benedict-skill) :source)
                                    'user))
                        (should (string-match-p (if same-bytes "PROJECT SKILL" "USER SKILL")
                                                (benedict-entry-text (car notes))))))))
              (when workspace (benedict-workspace-close workspace))
              (delete-directory root t)
              (delete-directory user t))))))))

(ert-deftest benedict-compact-project-note-matching-uses-source-order ()
  "Repeated summaries retain the newest applicable project instruction note."
  (benedict-test-with-clean-registries
    (benedict-test-with-store-dir store-dir
      (benedict-test-with-manual-defer
        (let* ((root (make-temp-file "benedict-compact-project-order-" t))
               (script (benedict-provider-fake-script '(((:text "ok")) ((:text "again")))))
               (model (benedict-provider-fake-model script :id "compact-project-order"))
               workspace requests)
          (unwind-protect
              (progn
                (write-region "PROJECT RULE" nil (expand-file-name "AGENTS.md" root) nil 'silent)
                (benedict-workspace-register-tool-profile 'compact-test (lambda () nil))
                (setq workspace (benedict-distro-new-project-session
                                 :directory root :model model :tool-profile 'compact-test))
                (let* ((session (benedict-workspace-session workspace))
                       (store (benedict-store-for-session session))
                       (id (benedict-session-id session))
                       (original (seq-find (lambda (entry)
                                             (benedict-entry-meta-get entry :benedict-project-instruction))
                                           (benedict-session-path session)))
                       (old (benedict-compact-test--append session 'user "old"))
                       (older (benedict-compact-test--append session 'note
                                                            (benedict-entry-content original)
                                                            (copy-tree (benedict-entry-meta original))))
                       (first (benedict-store-publish-summary
                               store (copy-tree (benedict-store-cursor store)) (benedict-session-head session)
                               (list (benedict-entry-id old)) (list (benedict-entry-id older)) nil
                               (benedict-entry-create :role 'note :content "first summary")))
                       (newer (benedict-compact-test--append session 'note
                                                            (benedict-entry-content original)
                                                            (copy-tree (benedict-entry-meta original)))))
                  (benedict-store-publish-summary
                   store (copy-tree (benedict-store-cursor store)) (benedict-session-head session)
                   (mapcar #'benedict-entry-id (list first newer)) nil (list (benedict-entry-id newer))
                   (benedict-entry-create :role 'note :content "second summary"))
                  (dolist (prompt '("before restart" "after restart"))
                    (when (equal prompt "after restart")
                      (benedict-workspace-close workspace)
                      (setq workspace (benedict-distro-resume-project-session id)
                            session (benedict-workspace-session workspace)))
                    (benedict-session-submit session prompt)
                    (benedict-test-drain)
                    (push (plist-get (benedict-provider-fake-last-request script) :entries) requests))
                  (should (= 2 (length (benedict-provider-fake-requests script))))
                  (dolist (entries requests)
                    (let ((notes (seq-filter (lambda (entry)
                                               (benedict-entry-meta-get entry :benedict-project-instruction))
                                             entries)))
                      (should (equal (mapcar #'benedict-entry-id notes)
                                     (list (benedict-entry-id newer))))))))
            (when workspace (benedict-workspace-close workspace))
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
               workspace)
          (unwind-protect
              (progn
                (benedict-workspace-register-tool-profile 'compact-test (lambda () nil))
                (setq workspace (benedict-distro-new-project-session
                                 :directory root :model model :tool-profile 'compact-test))
                (let* ((session (benedict-workspace-session workspace))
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
                  (benedict-workspace-close workspace)
                  (setq workspace (benedict-distro-resume-project-session id)
                        session (benedict-workspace-session workspace))
                  (should (= (benedict-budget-tool-turn-count session) 1))
                  (benedict-session-submit session nil)
                  (benedict-test-drain)
                  (should-not (benedict-provider-fake-requests script))
                  (should (eq (car (benedict-session-last-error session)) 'benedict-budget-exhausted))
                  (benedict-session-submit session "new input")
                  (benedict-test-drain)
                  (should (= (length (benedict-provider-fake-requests script)) 1))
                  (should (= (benedict-budget-tool-turn-count session) 0))))
            (when workspace (benedict-workspace-close workspace))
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
               workspace)
          (unwind-protect
              (progn
                (benedict-workspace-register-tool-profile 'compact-test (lambda () nil))
                (setq workspace (benedict-distro-new-project-session
                                 :directory root :model model :tool-profile 'compact-test :system-prompt nil))
                (let* ((session (benedict-workspace-session workspace))
                       (store (benedict-store-for-session session))
                       (old (benedict-compact-test--append session 'user "old"))
                       (suffix (benedict-compact-test--append session 'assistant (make-string 1500 ?z))))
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
            (when workspace (benedict-workspace-close workspace))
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
               (replays 0) workspace)
          (unwind-protect
              (progn
                (write-region "rules" nil (expand-file-name "AGENTS.md" root) nil 'silent)
                (benedict-workspace-register-tool-profile 'compact-test (lambda () nil))
                (setq workspace (benedict-distro-new-project-session
                                 :directory root :model model :tool-profile 'compact-test))
                (let ((session (benedict-workspace-session workspace)))
                  (cl-letf (((symbol-function 'benedict-store-validated-transcript)
                             (lambda (store) (cl-incf replays) (funcall original store))))
                    (should (benedict-workspace-configuration-for-session session))
                    (benedict-compact-context-path session)
                    (benedict-project-active-instructions session)
                    (benedict-session-submit session "go")
                    (benedict-test-drain)
                    (should (benedict-provider-fake-requests script))
                    (should (= replays 0)))))
            (when workspace (benedict-workspace-close workspace))
            (delete-directory root t)))))))

(ert-deftest benedict-compact-does-not-trust-mutated-store-entry ()
  "An in-memory marker on an ordinary published entry is not a summary."
  (benedict-test-with-clean-registries
    (benedict-test-with-store-dir store-dir
      (benedict-test-with-manual-defer
        (let* ((root (make-temp-file "benedict-compact-spoof-" t))
               (script (benedict-provider-fake-script '(((:text "ok")))))
               (model (benedict-provider-fake-model script :id "compact-spoof"))
               workspace)
          (unwind-protect
              (progn
                (benedict-workspace-register-tool-profile 'compact-test (lambda () nil))
                (setq workspace (benedict-distro-new-project-session
                                 :directory root :model model :tool-profile 'compact-test))
                (let* ((session (benedict-workspace-session workspace))
                       (entry (benedict-compact-test--append session 'note "ordinary" '(:context t))))
                  (setf (benedict-entry-meta entry)
                        '(:context t :benedict-store-compaction (:suffix-ids ("fake"))))
                  (benedict-session-submit session "go")
                  (benedict-test-drain)
                  (should (benedict-provider-fake-requests script))
                  (should (member (benedict-entry-id entry)
                                  (mapcar #'benedict-entry-id
                                          (plist-get (benedict-provider-fake-last-request script) :entries))))))
            (when workspace (benedict-workspace-close workspace))
            (delete-directory root t)))))))

(ert-deftest benedict-compact-does-not-trust-unstored-metadata ()
  "An unstored marker cannot reconstruct or select arbitrary entries."
  (benedict-test-with-clean-registries
    (benedict-test-with-manual-defer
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
                         (list (benedict-entry-id entry)))))))))

(ert-deftest benedict-compact-manual-publishes-and-resumes ()
  "The public manual operation summarizes without tools and retains a suffix."
  (benedict-test-with-clean-registries
    (benedict-test-with-store-dir store-dir
      (benedict-test-with-manual-defer
        (let* ((root (make-temp-file "benedict-manual-" t))
               (script (benedict-provider-fake-script '(((:text "short summary")) ((:text "continued")))))
               (model (benedict-provider-fake-model script :id "manual")) workspace result)
          (unwind-protect
              (progn
                (benedict-workspace-register-tool-profile 'compact-test (lambda () nil))
                (setq workspace (benedict-distro-new-project-session
                                 :directory root :model model :tool-profile 'compact-test))
                (let* ((session (benedict-workspace-session workspace))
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
                    (benedict-workspace-close workspace)
                    (setq workspace (benedict-distro-resume-project-session id)
                          session (benedict-workspace-session workspace))
                    (benedict-session-submit session "next")
                    (benedict-test-drain)
                    (let ((entries (plist-get (benedict-provider-fake-last-request script) :entries)))
                      (should (equal (seq-take (mapcar #'benedict-entry-id entries) 3)
                                     (list summary-id (benedict-entry-id note) (benedict-entry-id tail))))))))
            (when workspace (benedict-workspace-close workspace))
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
                 workspace result handler)
            (unwind-protect
                (progn
                  (benedict-workspace-register-tool-profile 'compact-test (lambda () nil))
                  (setq workspace (benedict-distro-new-project-session
                                   :directory root :model model :tool-profile 'compact-test))
                  (let* ((session (benedict-workspace-session workspace))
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
              (when workspace (benedict-workspace-close workspace))
              (delete-directory root t))))))))

(ert-deftest benedict-compact-manual-bounded-prefix-and-pairs ()
  "An oversized history uses a smaller prefix and leaves tool pairs intact."
  (benedict-test-with-clean-registries
    (benedict-test-with-store-dir store-dir
      (benedict-test-with-manual-defer
        (let* ((root (make-temp-file "benedict-manual-bounded-" t))
               (script (benedict-provider-fake-script '(((:text "summary")))))
               (model (benedict-provider-fake-model script :id "bounded"))
               (benedict-compact-preserve-entries 1)
               (benedict-compact-input-limit 250) workspace status)
          (unwind-protect
              (progn
                (benedict-workspace-register-tool-profile 'compact-test (lambda () nil))
                (setq workspace (benedict-distro-new-project-session
                                 :directory root :model model :tool-profile 'compact-test))
                (let* ((session (benedict-workspace-session workspace))
                       (_old (benedict-compact-test--append session 'user "old"))
                       (call (benedict-compact-test--append session 'assistant
                              (list (benedict-block-tool-call "pair" 'tool nil))))
                       (result (benedict-compact-test--append session 'tool-result
                                (list (benedict-block-tool-result "pair" 'tool "ok"))))
                       (large (benedict-compact-test--append session 'user (make-string 500 ?x)))
                       (_tail (benedict-compact-test--append session 'user "tail")))
                  (benedict-compact-start session (lambda (value) (setq status value)))
                  (benedict-test-drain)
                  (should (eq (car status) 'success))
                  (let* ((metadata (benedict-entry-meta-get (cadr status) :benedict-store-compaction))
                         (suffix (plist-get metadata :suffix-ids)))
                    (should (member (benedict-entry-id large) suffix))
                    (should (eq (and (member (benedict-entry-id call) suffix) t)
                                (and (member (benedict-entry-id result) suffix) t))))))
            (when workspace (benedict-workspace-close workspace))
            (delete-directory root t)))))))

(ert-deftest benedict-compact-manual-repeated-does-not-resummarize-inherited-suffix ()
  "A later summary excludes the old suffix which reconstruction retains."
  (benedict-test-with-clean-registries
    (benedict-test-with-store-dir store-dir
      (benedict-test-with-manual-defer
        (let* ((root (make-temp-file "benedict-manual-repeat-" t))
               (script (benedict-provider-fake-script '(((:text "first summary"))
                                                         ((:text "second summary")))))
               (model (benedict-provider-fake-model script :id "repeat-manual"))
               (benedict-compact-preserve-entries 1) workspace status)
          (unwind-protect
              (progn
                (benedict-workspace-register-tool-profile 'compact-test (lambda () nil))
                (setq workspace (benedict-distro-new-project-session
                                 :directory root :model model :tool-profile 'compact-test))
                (let* ((session (benedict-workspace-session workspace))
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
            (when workspace (benedict-workspace-close workspace))
            (delete-directory root t)))))))

(ert-deftest benedict-compact-chat-command-and-abort ()
  "The chat key starts compaction and the ordinary abort cancels it."
  (benedict-test-with-clean-registries
    (benedict-test-with-store-dir store-dir
      (benedict-test-with-manual-defer
        (let* ((root (make-temp-file "benedict-chat-compact-" t))
               (script (benedict-provider-fake-script '(((:text "summary")))))
               (model (benedict-provider-fake-model script :id "chat-compact"))
               (benedict-compact-preserve-entries 1) workspace buffer)
          (unwind-protect
              (progn
                (should (eq (lookup-key benedict-chat-mode-map (kbd "C-c C-k"))
                            #'benedict-chat-compact))
                (benedict-workspace-register-tool-profile 'compact-test (lambda () nil))
                (setq workspace (benedict-distro-new-project-session
                                 :directory root :model model :tool-profile 'compact-test))
                (let* ((session (benedict-workspace-session workspace))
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
            (when workspace (benedict-workspace-close workspace))
            (delete-directory root t)))))))

(provide 'benedict-compact-test)
;;; benedict-compact-test.el ends here
