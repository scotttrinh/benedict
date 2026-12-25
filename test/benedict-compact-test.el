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
               (script (benedict-provider-fake-script '(((:text "ok")) ((:text "again")))))
               (model (benedict-provider-fake-model script :id "compact-instructions"))
               workspace)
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
                       (store (benedict-store-for-session session))
                       (id (benedict-session-id session)))
                  (benedict-skills-load session "helper")
                  (benedict-compact-test--append session 'user "old conversation")
                  (let* ((path (benedict-session-path session))
                         (notes (seq-filter (lambda (entry)
                                              (and (benedict-entry-note-p entry)
                                                   (benedict-entry-context-p entry))) path)))
                    (benedict-store-publish-summary
                     store (copy-tree (benedict-store-cursor store)) (benedict-session-head session)
                     (mapcar #'benedict-entry-id path) nil (mapcar #'benedict-entry-id notes)
                     (benedict-entry-create :role 'note :content "summary" :meta '(:context t))))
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

(provide 'benedict-compact-test)
;;; benedict-compact-test.el ends here
