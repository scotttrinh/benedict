;;; benedict-project-context-test.el --- Project context behavior  -*- lexical-binding: t; -*-

;;; Commentary:
;; Behavioral coverage for scoped project instructions and explicit editor
;; snapshots.  These tests use the public session and chat attachment APIs.

;;; Code:

(require 'test-helper)
(require 'flymake)
(require 'benedict-files)

(defconst benedict-project-context-test--file-tools
  (mapcar #'benedict-tool-get '(read-file search))
  "Production file tools captured before registry isolation.")

(defun benedict-project-context-test--write (path text)
  "Write TEXT to PATH, creating its parent directory."
  (make-directory (file-name-directory path) t)
  (write-region text nil path nil 'silent))

(defmacro benedict-project-context-test--with-project (var &rest body)
  "Bind VAR to a temporary project root and evaluate BODY."
  (declare (indent 1) (debug (symbolp body)))
  `(let ((,var (file-name-as-directory
                (make-temp-file "benedict-project-context-" t))))
     (unwind-protect (progn ,@body)
       (delete-directory ,var t))))

(defun benedict-project-context-test--session (root)
  "Return an instruction-enabled session captured to ROOT."
  (let ((session (benedict-session-create)))
    (benedict-session-put session :benedict-project-root root)
    (benedict-project-attach-instructions session root)
    session))

(defun benedict-project-context-test--instruction-texts (request)
  "Return project instruction texts from fake provider REQUEST."
  (mapcar #'benedict-entry-text
          (seq-filter (lambda (entry)
                        (benedict-entry-meta-get
                         entry :benedict-project-instruction))
                      (plist-get request :entries))))

(defun benedict-project-context-test--assert-snapshot-meta (entry kind path text)
  "Assert ENTRY metadata describes KIND, PATH, and TEXT completely."
  (let ((meta (benedict-entry-meta-get entry :benedict-editor-attachment)))
    (should (benedict-entry-meta-get entry :context))
    (should (eq (plist-get meta :kind) kind))
    (should (equal (plist-get meta :path) (file-truename path)))
    (should (integerp (plist-get meta :revision)))
    (should (= (plist-get meta :bytes) (string-bytes text)))
    (should (equal (plist-get meta :identity) (secure-hash 'sha256 text)))))

(ert-deftest benedict-project-model-file-access-selects-next-request-scope ()
  "Real read and search calls select canonical rules, not matching siblings."
  (benedict-test-with-clean-registries
    (benedict-project-context-test--with-project root
      (benedict-project-context-test--with-project outside
        (dolist (entry '(("AGENTS.md" "root rule")
                         ("src/AGENTS.md" "src rule")
                         ("src/lib/AGENTS.md" "lib rule")
                         ("docs/AGENTS.md" "docs rule")
                         ("src/lib/code.el" "needle")
                         ("docs/code.el" "needle")))
          (benedict-project-context-test--write
           (expand-file-name (car entry) root) (cadr entry)))
        (benedict-project-context-test--write
         (expand-file-name "AGENTS.md" outside) "outside rule")
        (benedict-project-context-test--write
         (expand-file-name "secret.el" outside) "needle")
        (make-symbolic-link (expand-file-name "src/lib" root)
                            (expand-file-name "alias" root))
        (make-symbolic-link outside (expand-file-name "escape" root))
        (make-directory (expand-file-name "linked" root))
        (make-symbolic-link (expand-file-name "AGENTS.md" outside)
                            (expand-file-name "linked/AGENTS.md" root))
        (benedict-project-context-test--write
         (expand-file-name "linked/file.el" root) "needle")
        (let* ((cases `((read-file "alias/code.el" ("root rule" "src rule" "lib rule"))
                        (read-file "docs/code.el" ("root rule" "docs rule"))
                        (search "." ("root rule"))
                        (search "src" ("root rule" "src rule"))
                        (search "alias/code.el" ("root rule" "src rule" "lib rule"))
                        (read-file "linked/file.el" ("root rule"))
                        (read-file "escape/secret.el" ("root rule"))))
               (turns (append
                       (mapcar (lambda (case)
                                 (list (list :tool-call (car case)
                                             (append (list :path (expand-file-name
                                                                  (cadr case) root))
                                                     (when (eq (car case) 'search)
                                                       (list :pattern "needle"))))))
                               cases)
                       '(((:text "done")))))
               (script (benedict-provider-fake-script turns))
               (session (benedict-session-create
                         :model (benedict-provider-fake-model script)
                         :tools benedict-project-context-test--file-tools)))
          (benedict-session-put session :benedict-project-root root)
          (benedict-project-attach-instructions session root)
          (benedict-test-with-manual-defer
            (benedict-session-submit session "inspect files")
            (benedict-test-drain))
          (should-not (benedict-session-last-error session))
          (let ((requests (benedict-provider-fake-requests script)))
            (should (= (length requests) (1+ (length cases))))
            (cl-loop for case in cases for request in (cdr requests) do
                     (let* ((texts (benedict-project-context-test--instruction-texts
                                    request))
                            (result-entry (car (last (seq-filter
                                                     #'benedict-entry-tool-result-p
                                                     (plist-get request :entries)))))
                            (result (car (benedict-entry-tool-results result-entry))))
                       (should result)
                       (should-not (plist-get result :error-p))
                       (should (string-match-p "needle" (plist-get result :content)))
                       (should (= (length texts) (length (caddr case))))
                       (cl-loop for text in texts for rule in (caddr case) do
                                (should (string-suffix-p (concat "\n\n" rule) text)))))))))))

(ert-deftest benedict-project-instructions-follow-path-precedence ()
  "Only root and ancestor instructions apply, ordered least to most specific."
  (benedict-project-context-test--with-project root
    (let ((nested (expand-file-name "src/lib/code.el" root))
          (sibling (expand-file-name "docs/AGENTS.md" root)))
      (benedict-project-context-test--write
       (expand-file-name "AGENTS.md" root) "root rule")
      (benedict-project-context-test--write
       (expand-file-name "src/AGENTS.md" root) "source rule")
      (benedict-project-context-test--write sibling "docs rule")
      (benedict-project-context-test--write nested "code")
      (let* ((session (benedict-project-context-test--session root))
             (records (benedict-project-refresh-instructions session nested)))
        (should (equal (mapcar (lambda (record) (plist-get record :text)) records)
                       '("root rule" "source rule")))
        (should-not (seq-some
                     (lambda (record)
                       (equal (plist-get record :path) (file-truename sibling)))
                     (benedict-project-active-instructions session)))))))

(ert-deftest benedict-project-instruction-refresh-replaces-model-context ()
  "A changed instruction gets a new identity and supersedes its old note."
  (benedict-project-context-test--with-project root
    (let ((instructions (expand-file-name "AGENTS.md" root)))
      (benedict-project-context-test--write instructions "first")
      (let* ((session (benedict-project-context-test--session root))
             (first (car (benedict-project-active-instructions session))))
        (benedict-project-context-test--write instructions "second")
        (let* ((second (car (benedict-project-refresh-instructions session root)))
               (context (benedict-hook-filter
                         session 'benedict-context-filter-functions
                         (seq-filter #'benedict-entry-context-p
                                     (benedict-session-path session))
                         session)))
          (should-not (equal (plist-get first :identity)
                             (plist-get second :identity)))
          (should (= (length context) 1))
          (should (string-match-p "second" (benedict-entry-text (car context)))))))))

(ert-deftest benedict-project-current-request-sees-edits-and-removals ()
  "Preparation refreshes instructions in the request already being dispatched."
  (benedict-test-with-clean-registries
    (benedict-project-context-test--with-project root
      (let* ((path (expand-file-name "AGENTS.md" root))
             (script (benedict-provider-fake-script
                      '(((:text "one")) ((:text "two")))))
             (model (benedict-provider-fake-model script))
             (session (benedict-session-create :model model)))
        (benedict-project-context-test--write path "old rule")
        (benedict-session-put session :benedict-project-root root)
        (benedict-project-attach-instructions session root)
        (benedict-project-context-test--write path "fresh rule")
        (benedict-test-with-manual-defer
          (benedict-session-submit session "first")
          (benedict-test-drain)
          (let ((texts (benedict-project-context-test--instruction-texts
                        (car (benedict-provider-fake-requests script)))))
            (should (= (length texts) 1))
            (should (string-match-p "fresh rule" (car texts)))
            (should-not (string-match-p "old rule" (car texts))))
          (delete-file path)
          (benedict-session-submit session "second")
          (benedict-test-drain)
          (should-not (benedict-project-context-test--instruction-texts
                       (cadr (benedict-provider-fake-requests script)))))))))

(ert-deftest benedict-project-instructions-are-session-scoped ()
  "Two project sessions cannot see one another's roots or instructions."
  (benedict-project-context-test--with-project first-root
    (benedict-project-context-test--with-project second-root
      (benedict-project-context-test--write
       (expand-file-name "AGENTS.md" first-root) "first project")
      (benedict-project-context-test--write
       (expand-file-name "AGENTS.md" second-root) "second project")
      (let ((first (benedict-project-context-test--session first-root))
            (second (benedict-project-context-test--session second-root)))
        (should (equal (mapcar (lambda (record) (plist-get record :text))
                               (benedict-project-active-instructions first))
                       '("first project")))
        (should (equal (mapcar (lambda (record) (plist-get record :text))
                               (benedict-project-active-instructions second))
                       '("second project")))
        (should-error
         (benedict-project-refresh-instructions first second-root)
         :type 'benedict-project-error)))))

(ert-deftest benedict-project-instruction-symlink-cannot-escape-root ()
  "An AGENTS.md symlink outside the captured root contributes no text."
  (benedict-project-context-test--with-project root
    (benedict-project-context-test--with-project outside
      (let ((secret (expand-file-name "outside-agents" outside)))
        (benedict-project-context-test--write secret "outside secret")
        (make-symbolic-link secret (expand-file-name "AGENTS.md" root))
        (let ((session (benedict-project-context-test--session root)))
          (should-not (benedict-project-active-instructions session))
          (should-not (seq-some
                       (lambda (entry)
                         (string-match-p "outside secret"
                                         (benedict-entry-text entry)))
                       (benedict-session-path session))))))))

(ert-deftest benedict-project-provider-dedupes-canonical-instruction-aliases ()
  "A root alias to an applicable nested AGENTS.md reaches the provider once."
  (benedict-test-with-clean-registries
    (benedict-project-context-test--with-project root
      (let* ((nested (expand-file-name "src/AGENTS.md" root))
             (target (expand-file-name "src/code.el" root))
             (script (benedict-provider-fake-script '(((:text "done")))))
             (session (benedict-session-create
                       :model (benedict-provider-fake-model script))))
        (benedict-project-context-test--write nested "one canonical rule")
        (benedict-project-context-test--write target "code")
        (make-symbolic-link nested (expand-file-name "AGENTS.md" root))
        (benedict-session-put session :benedict-project-root root)
        (benedict-project-attach-instructions session root)
        (benedict-project-refresh-instructions session target)
        (benedict-test-with-manual-defer
          (benedict-session-submit session "go")
          (benedict-test-drain))
        (let ((texts (benedict-project-context-test--instruction-texts
                      (benedict-provider-fake-last-request script))))
          (should (= (length texts) 1))
          (should (string-match-p "one canonical rule" (car texts))))))))

(ert-deftest benedict-project-instructions-are-inert-and-precede-snapshots ()
  "Instruction text is never evaluated and enters context before a snapshot."
  (benedict-project-context-test--with-project root
    (let* ((sentinel (expand-file-name "must-not-exist" root))
           (source (expand-file-name "src/code.el" root))
           (instructions (expand-file-name "src/AGENTS.md" root))
           (text (format "(write-region \"bad\" nil %S)" sentinel))
           (session nil))
      (benedict-project-context-test--write instructions text)
      (benedict-project-context-test--write source "code")
      (setq session (benedict-project-context-test--session root))
      (let ((snapshot (benedict-project-attach-snapshot
                       session "code" :source source :kind 'buffer :revision 1)))
        (should-not (file-exists-p sentinel))
        (should (benedict-entry-meta-get snapshot :context))
        (let* ((path (benedict-session-path session))
               (instruction
                (seq-find (lambda (entry)
                            (benedict-entry-meta-get
                             entry :benedict-project-instruction))
                          path))
               (instruction-position
                (seq-position path instruction #'eq))
               (snapshot-position (seq-position path snapshot #'eq)))
          ;; Both are durable context notes, which is the compaction seam.
          (should (benedict-entry-meta-get instruction :context))
          (should instruction-position)
          (should (< instruction-position snapshot-position)))))))

(ert-deftest benedict-project-provider-order-is-root-to-nested-after-edits ()
  "Independent instruction edits preserve deterministic specificity order."
  (benedict-test-with-clean-registries
    (benedict-project-context-test--with-project root
      (let* ((root-agents (expand-file-name "AGENTS.md" root))
             (nested-agents (expand-file-name "src/AGENTS.md" root))
             (target (expand-file-name "src/code.el" root))
             (script (benedict-provider-fake-script '(((:text "done")))))
             (session (benedict-session-create
                       :model (benedict-provider-fake-model script))))
        (benedict-project-context-test--write root-agents "root old")
        (benedict-project-context-test--write nested-agents "nested old")
        (benedict-project-context-test--write target "code")
        (benedict-session-put session :benedict-project-root root)
        (benedict-project-attach-instructions session root)
        (benedict-project-refresh-instructions session target)
        (benedict-project-context-test--write nested-agents "nested new")
        (benedict-project-context-test--write root-agents "root new")
        (benedict-test-with-manual-defer
          (benedict-session-submit session "go")
          (benedict-test-drain))
        (let ((texts (benedict-project-context-test--instruction-texts
                      (benedict-provider-fake-last-request script))))
          (should (= (length texts) 2))
          (should (string-match-p "root new" (car texts)))
          (should (string-match-p "nested new" (cadr texts))))))))

(ert-deftest benedict-project-resume-reuses-active-durable-note-once ()
  "Workspace resume rehydrates current instructions without duplicating context."
  (benedict-test-with-clean-registries
    (benedict-test-with-store-dir store-dir
      (benedict-project-context-test--with-project root
        (benedict-project-context-test--write
         (expand-file-name "AGENTS.md" root) "durable rule")
        (let* ((script (benedict-provider-fake-script
                        '(((:text "first")) ((:text "resumed")))))
               (model (benedict-provider-fake-model script)))
          (benedict-test-with-manual-defer
            (let* ((created (benedict-workspace-create :directory root :model model))
                   (session (benedict-workspace-session created))
                   (id (benedict-session-id session)))
              (benedict-session-submit session "one")
              (benedict-test-drain)
              (benedict-test-close-workspace-store created)
              (let ((resumed (benedict-workspace-resume id)))
                (benedict-session-submit (benedict-workspace-session resumed) "two")
                (benedict-test-drain)
                (let ((texts (benedict-project-context-test--instruction-texts
                              (benedict-provider-fake-last-request script))))
                  (should (= (length texts) 1))
                  (should (string-match-p "durable rule" (car texts))))))))))))

(ert-deftest benedict-chat-region-attachment-captures-unsaved-selection ()
  "A region snapshot contains selected buffer text before it reaches disk."
  (benedict-project-context-test--with-project root
    (let* ((path (expand-file-name "source.el" root))
           (buffer (find-file-noselect path))
           (session (benedict-project-context-test--session root)))
      (unwind-protect
          (with-current-buffer buffer
            (erase-buffer)
            (insert "disk prefix UNSAVED selection suffix")
            (let* ((start (progn (goto-char (point-min))
                                 (search-forward "UNSAVED")
                                 (match-beginning 0)))
                   (end (progn (search-forward "selection") (match-end 0)))
                   (entry (benedict-chat-attach-region session buffer start end))
                   (meta (benedict-entry-meta-get entry
                                                  :benedict-editor-attachment)))
              (should (string-match-p "UNSAVED selection"
                                      (benedict-entry-text entry)))
              (should (eq (plist-get meta :kind) 'region))
              (should (equal (plist-get meta :path) (file-truename path)))
              (should (= (length (plist-get meta :identity)) 64))
              (benedict-project-context-test--assert-snapshot-meta
               entry 'region path "UNSAVED selection")))
        (set-buffer-modified-p nil)
        (kill-buffer buffer)))))

(ert-deftest benedict-chat-buffer-and-diagnostics-are-explicit-snapshots ()
  "Buffer and Flymake commands attach bounded current editor state."
  (benedict-project-context-test--with-project root
    (let* ((path (expand-file-name "source.el" root))
           (buffer (find-file-noselect path))
           (session (benedict-project-context-test--session root)))
      (unwind-protect
          (with-current-buffer buffer
            (erase-buffer)
            (insert "unsaved buffer")
            (let ((entry (benedict-chat-attach-buffer session buffer)))
              (should (string-match-p "unsaved buffer"
                                      (benedict-entry-text entry)))
              (benedict-project-context-test--assert-snapshot-meta
               entry 'buffer path "unsaved buffer"))
            (let ((diagnostic (flymake-make-diagnostic
                               buffer 1 8 :error "broken form")))
              (cl-letf (((symbol-function 'flymake-diagnostics)
                         (lambda (&rest _) (list diagnostic))))
                (let ((entry (benedict-chat-attach-diagnostics session buffer)))
                  (should (string-match-p ":error 1-8: broken form"
                                          (benedict-entry-text entry)))
                  (benedict-project-context-test--assert-snapshot-meta
                   entry 'diagnostics path ":error 1-8: broken form")))))
        (set-buffer-modified-p nil)
        (kill-buffer buffer)))))

(ert-deftest benedict-project-snapshot-resolves-existing-source-symlink ()
  "An in-root alias records the canonical in-root source path."
  (benedict-project-context-test--with-project root
    (let* ((real (expand-file-name "real.el" root))
           (alias (expand-file-name "alias.el" root))
           (session (benedict-project-context-test--session root)))
      (benedict-project-context-test--write real "real")
      (make-symbolic-link real alias)
      (let* ((entry (benedict-project-attach-snapshot
                     session "real" :source alias :kind 'buffer :revision 1))
             (meta (benedict-entry-meta-get entry :benedict-editor-attachment)))
        (should (equal (plist-get meta :path) (file-truename real)))))))

(ert-deftest benedict-project-snapshot-resolves-dangling-future-source-symlink ()
  "An in-root dangling alias records its canonical in-root future target."
  (benedict-project-context-test--with-project root
    (let* ((future (expand-file-name "future/subdir/source.el" root))
           (alias (expand-file-name "alias.el" root))
           (session (benedict-project-context-test--session root)))
      (make-symbolic-link future alias)
      (let* ((entry (benedict-project-attach-snapshot
                     session "unsaved" :source alias :kind 'buffer :revision 1))
             (meta (benedict-entry-meta-get entry :benedict-editor-attachment)))
        (should (equal (plist-get meta :path) (file-truename future)))))))

(ert-deftest benedict-project-snapshot-enforces-project-and-size-boundaries ()
  "Attachments cannot cross roots or silently exceed the advertised limit."
  (benedict-project-context-test--with-project root
    (benedict-project-context-test--with-project outside
      (let ((session (benedict-project-context-test--session root)))
        (should-error
         (benedict-project-attach-snapshot
          session "x" :source (expand-file-name "other" outside)
          :kind 'buffer :revision 1)
         :type 'benedict-project-error)
        (let ((outside-alias (expand-file-name "outside-alias" root))
              (outside-future (expand-file-name "future/file" outside)))
          (make-symbolic-link outside-future outside-alias)
          (should-error
           (benedict-project-attach-snapshot
            session "x" :source outside-alias :kind 'buffer :revision 1)
           :type 'benedict-project-error))
        (should-error
         (benedict-project-attach-snapshot
          session "long" :source (expand-file-name "inside" root)
          :kind 'buffer :revision 1 :byte-limit 3)
         :type 'benedict-project-context-too-large)))))

(provide 'benedict-project-context-test)
;;; benedict-project-context-test.el ends here
