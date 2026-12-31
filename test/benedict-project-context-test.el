;;; benedict-project-context-test.el --- Project context behavior  -*- lexical-binding: t; -*-

;;; Commentary:
;; Behavioral coverage for scoped project instructions and explicit editor
;; snapshots.  These tests use the public session and chat attachment APIs.

;;; Code:

(require 'test-helper)
(require 'flymake)
(require 'benedict-files)
(require 'benedict-distro)
(require 'benedict-api-openai-responses)

(defun benedict-project-context-test--wire (request)
  "Return serialized Responses JSON parsed as a plist for REQUEST."
  (json-parse-string
   (benedict-api-openai-responses--build request (plist-get request :model))
   :object-type 'plist :array-type 'list))

(defconst benedict-project-context-test--file-tools
  (mapcar #'benedict-tool-get '(read-file search write-file edit-file))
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
  "Return latest discovered rule texts by path from REQUEST."
  (let (records)
    (dolist (entry (plist-get request :entries))
      (when-let* ((raw (benedict-entry-meta-get entry :benedict-project-instruction-scope))
                  (event (or (benedict-project--scope-event entry (plist-get raw :root)) raw)))
        (dolist (path (plist-get event :removed))
          (setq records (seq-remove (lambda (record) (equal path (plist-get record :path))) records)))
        (dolist (removed (plist-get event :removed-origins))
          (setq records (seq-remove (lambda (record) (equal (plist-get removed :origin)
                                                           (plist-get record :origin))) records)))
        (dolist (record (plist-get event :records))
          (setq records (seq-remove (lambda (old) (equal (plist-get old :origin)
                                                        (plist-get record :origin))) records))
          (setq records (append records (list record))))))
    (mapcar (lambda (record)
              (format "Project instructions from %s:\n\n%s"
                      (plist-get record :path) (plist-get record :text)))
            records)))

(defun benedict-project-context-test--assert-snapshot-meta (entry kind path text)
  "Assert ENTRY metadata describes KIND, PATH, and TEXT completely."
  (let ((meta (benedict-entry-meta-get entry :benedict-editor-attachment)))
    (should (benedict-entry-meta-get entry :context))
    (should (eq (plist-get meta :kind) kind))
    (should (equal (plist-get meta :path) (file-truename path)))
    (should (integerp (plist-get meta :revision)))
    (should (= (plist-get meta :bytes) (string-bytes text)))
    (should (equal (plist-get meta :identity) (secure-hash 'sha256 text)))))

(ert-deftest benedict-project-model-file-access-loads-discovered-rules ()
  "Real reads and searches accumulate canonical rules without outside rules."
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
                        (read-file "docs/code.el" ("root rule" "src rule" "lib rule" "docs rule"))
                        (search "." ("root rule" "src rule" "lib rule" "docs rule"))
                        (search "src" ("root rule" "src rule" "lib rule" "docs rule"))
                        (search "alias/code.el" ("root rule" "src rule" "lib rule" "docs rule"))
                        (read-file "linked/file.el" ("root rule" "src rule" "lib rule" "docs rule"))
                        (read-file "escape/secret.el" ("root rule" "src rule" "lib rule" "docs rule"))))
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

(ert-deftest benedict-project-lazy-instructions-publish-only-new-files ()
  "Directory hops publish only newly discovered instruction files."
  (benedict-project-context-test--with-project root
    (dolist (entry '(("AGENTS.md" "root rule") ("a/AGENTS.md" "a rule")
                     ("b/AGENTS.md" "b rule") ("a/file" "a") ("b/file" "b")
                     ("c/file" "c")))
      (benedict-project-context-test--write (expand-file-name (car entry) root) (cadr entry)))
    (let* ((session (benedict-project-context-test--session root))
           (count (lambda () (length (seq-filter #'benedict-entry-context-p
                                                  (benedict-session-path session))))))
      (should (= (funcall count) 1))
      (benedict-project-record-access session (expand-file-name "c/file" root))
      (should (= (funcall count) 1))
      (benedict-project-record-access session (expand-file-name "a/file" root))
      (should (= (funcall count) 2))
      (should-not (string-match-p "root rule" (benedict-entry-text (car (last (benedict-session-path session))))))
      (benedict-project-record-access session (expand-file-name "b/file" root))
      (should (= (funcall count) 3))
      (benedict-project-record-access session (expand-file-name "a/file" root))
      (benedict-project-record-access session root)
      (should (= (funcall count) 3)))))

(ert-deftest benedict-project-lazy-empty-root-does-not-publish ()
  "An empty project publishes no instruction notes when moving around."
  (benedict-project-context-test--with-project root
    (benedict-project-context-test--write (expand-file-name "a/file" root) "a")
    (let ((session (benedict-project-context-test--session root)))
      (benedict-project-record-access session (expand-file-name "a/file" root))
      (should-not (seq-filter #'benedict-entry-context-p (benedict-session-path session))))))

(ert-deftest benedict-project-lazy-batched-access-publishes-once ()
  "Repeated reads and a blocked write in one turn publish a new rule once."
  (benedict-test-with-clean-registries
    (benedict-project-context-test--with-project root
      (dolist (entry '(("AGENTS.md" "root") ("a/AGENTS.md" "nested") ("a/file" "before")))
        (benedict-project-context-test--write (expand-file-name (car entry) root) (cadr entry)))
      (let ((path (expand-file-name "a/file" root)))
        (pcase-let* ((`(,session ,script)
                      (benedict-project-context-test--model-session
                       root `(((:tool-call read-file (:path ,path) :id "r1")
                               (:tool-call read-file (:path ,path) :id "r2")
                               (:tool-call write-file (:path ,path :content "after"
                                                        :expected_identity ,(secure-hash 'sha256 "before")) :id "w"))
                              ((:text "done"))))))
          (benedict-test-with-manual-defer
            (benedict-session-submit session "read and write")
            (benedict-test-drain))
          (let* ((request (cadr (benedict-provider-fake-requests script)))
                 (notes (seq-filter (lambda (entry)
                                      (and (benedict-entry-meta-get entry :benedict-project-instruction-scope)
                                           (string-match-p "nested" (benedict-entry-text entry))))
                                    (plist-get request :entries))))
            (should (= 1 (length notes)))
            (should (plist-get (benedict-project-context-test--result request "w") :error-p))
            (should (equal (plist-get (benedict-files-read path) :content) "before"))))))))

(ert-deftest benedict-project-lazy-approved-batch-publishes-once ()
  "Approved batched mutations with a recovery journal publish a new rule once."
  (dolist (kind '(read-and-write two-writes))
    (benedict-test-with-clean-registries
      (benedict-test-with-store-dir _store-dir
        (benedict-project-context-test--with-project root
          (dolist (entry '(("AGENTS.md" "root") ("a/AGENTS.md" "nested")
                           ("a/f" "before") ("a/g" "before")))
            (benedict-project-context-test--write (expand-file-name (car entry) root) (cadr entry)))
          (let* ((f (expand-file-name "a/f" root))
                 (g (expand-file-name "a/g" root))
                 (id (secure-hash 'sha256 "before"))
                 (calls (pcase kind
                          ('read-and-write
                           `((:tool-call read-file (:path ,f) :id "r1")
                             (:tool-call write-file (:path ,f :content "after"
                                                      :expected_identity ,id) :id "w1")))
                          ('two-writes
                           `((:tool-call write-file (:path ,f :content "after"
                                                      :expected_identity ,id) :id "w1")
                             (:tool-call write-file (:path ,g :content "after"
                                                      :expected_identity ,id) :id "w2")))))
                 (script (benedict-provider-fake-script (list calls '((:text "done")))))
                 (model (benedict-provider-fake-model script))
                 (configure (lambda (s)
                              (benedict-project-attach-instructions s root)
                              (benedict-approvals-attach
                               s root nil
                               (lambda (request respond)
                                 (funcall respond (benedict-approval-request-id request) 'allow-once)))
                              (setf (benedict-session-tool-selection s)
                                    benedict-project-context-test--file-tools)))
                 session)
            (unwind-protect
                (progn
                  (setq session (benedict-distro-new-session
                                 :directory root :model model :configure configure))
                  (benedict-test-with-manual-defer
                    (benedict-session-submit session "batch")
                    (benedict-test-drain))
                  (should-not (benedict-session-last-error session))
                  (let* ((request (cadr (benedict-provider-fake-requests script)))
                         (notes (seq-filter (lambda (entry)
                                              (and (benedict-entry-meta-get entry :benedict-project-instruction-scope)
                                                   (string-match-p "nested" (benedict-entry-text entry))))
                                            (plist-get request :entries))))
                    (should (= 1 (length notes)))
                    (should (plist-get (benedict-project-context-test--result request "w1") :error-p))
                    (when (eq kind 'two-writes)
                      (should (plist-get (benedict-project-context-test--result request "w2") :error-p)))
                    (should (equal (plist-get (benedict-files-read f) :content) "before"))
                    (should (equal (plist-get (benedict-files-read g) :content) "before"))))
              (when session (benedict-store-close-session session)))))))))

(ert-deftest benedict-project-lazy-alias-origins-are-durable ()
  "Different symlinks to one instruction file publish distinct origins."
  (benedict-project-context-test--with-project root
    (let ((real (expand-file-name "shared/rules.md" root)))
      (benedict-project-context-test--write real "shared rule")
      (dolist (dir '("a" "b"))
        (benedict-project-context-test--write (expand-file-name (concat dir "/file") root) "data")
        (make-symbolic-link real (expand-file-name (concat dir "/AGENTS.md") root)))
      (let ((session (benedict-project-context-test--session root)))
        (benedict-project-record-access session (expand-file-name "a/file" root))
        (benedict-project-record-access session (expand-file-name "b/file" root))
        (should (= 2 (length (seq-filter #'benedict-entry-context-p
                                          (benedict-session-path session)))))))))

(ert-deftest benedict-project-lazy-second-alias-removal-after-fork-blocks-mutation ()
  "A selected branch retains a second origin and reports its removal."
  (benedict-test-with-clean-registries
    (benedict-project-context-test--with-project root
      (let* ((real (expand-file-name "shared/rules.md" root))
             (a (expand-file-name "a/file" root)) (b (expand-file-name "b/file" root))
             (link (expand-file-name "b/AGENTS.md" root)))
        (benedict-project-context-test--write real "shared rule")
        (dolist (target (list a b))
          (benedict-project-context-test--write target "before")
          (make-symbolic-link real (expand-file-name "AGENTS.md" (file-name-directory target))))
        (pcase-let* ((`(,session ,script)
                      (benedict-project-context-test--model-session
                       root `(((:tool-call write-file (:path ,b :content "after"
                                                        :expected_identity ,(secure-hash 'sha256 "before")) :id "w"))
                              ((:text "done"))))))
          (benedict-project-record-access session a)
          (benedict-project-record-access session b)
          (let ((head (benedict-session-head session)))
            (benedict-session-note session "branch marker")
            (benedict-session-fork session head))
          (let ((first t))
            (benedict-session-add-hook
             session 'benedict-request-prepare-functions
             (lambda (request next _fail)
               (when first (setq first nil) (delete-file link))
               (funcall next request) nil) 0))
          (benedict-test-with-manual-defer
            (benedict-session-submit session "write")
            (benedict-test-drain))
          (should (plist-get (benedict-project-context-test--result
                              (cadr (benedict-provider-fake-requests script)) "w") :error-p))
          (should (equal (plist-get (benedict-files-read b) :content) "before")))))))

(ert-deftest benedict-project-lazy-alias-removal-after-resume-blocks-mutation ()
  "Resumed histories, including compacted histories, retain alias origins."
  (dolist (compact '(nil t))
    (benedict-test-with-clean-registries
      (benedict-test-with-store-dir store-dir
        (benedict-project-context-test--with-project root
          (let* ((real (expand-file-name "shared/rules.md" root))
                 (a (expand-file-name "a/file" root)) (b (expand-file-name "b/file" root))
                 (link (expand-file-name "b/AGENTS.md" root))
                 (script (benedict-provider-fake-script
                          `(((:tool-call write-file (:path ,b :content "after"
                                                           :expected_identity ,(secure-hash 'sha256 "before")) :id "w"))
                            ((:text "done")))))
                 (model (benedict-provider-fake-model script))
                 (configure (lambda (s)
                              (benedict-project-attach-instructions s root)
                              (benedict-compact-attach s)
                              (setf (benedict-session-tool-selection s)
                                    benedict-project-context-test--file-tools)))
                 session)
            (unwind-protect
                (progn
                  (benedict-project-context-test--write real "shared rule")
                  (dolist (target (list a b))
                    (benedict-project-context-test--write target "before")
                    (make-symbolic-link real (expand-file-name "AGENTS.md" (file-name-directory target))))
                  (setq session (benedict-distro-new-session :directory root :model model :configure configure))
                  (benedict-project-record-access session a)
                  (benedict-project-record-access session b)
                  (when compact
                    (let* ((store (benedict-store-for-session session))
                           (path (benedict-session-path session))
                           (notes (seq-filter (lambda (entry)
                                                (and (benedict-entry-note-p entry)
                                                     (benedict-entry-context-p entry))) path)))
                      (benedict-store-publish-summary
                       store (copy-tree (benedict-store-cursor store)) (benedict-session-head session)
                       (mapcar #'benedict-entry-id path) nil (mapcar #'benedict-entry-id notes)
                       (benedict-entry-create :role 'note :content "safe summary" :meta '(:context t)))))
                  (let ((id (benedict-session-id session)))
                    (benedict-store-close-session session)
                    (setq session (benedict-distro-resume-session id :model model :configure configure)))
                  (let ((first t))
                    (benedict-session-add-hook
                     session 'benedict-request-prepare-functions
                     (lambda (request next _fail)
                       (when first (setq first nil) (delete-file link))
                       (funcall next request) nil) 0))
                  (benedict-test-with-manual-defer
                    (benedict-session-submit session "write")
                    (benedict-test-drain))
                  (should-not (benedict-session-last-error session))
                  (should (plist-get (benedict-project-context-test--result
                                      (cadr (benedict-provider-fake-requests script)) "w") :error-p))
                  (should (equal (plist-get (benedict-files-read b) :content) "before")))
              (when session (benedict-store-close-session session)))))))))

(ert-deftest benedict-project-lazy-second-alias-removal-blocks-mutation ()
  "Removing a second alias is reported and blocks a write under that alias."
  (benedict-test-with-clean-registries
    (benedict-project-context-test--with-project root
      (let* ((real (expand-file-name "shared/rules.md" root))
             (a (expand-file-name "a/file" root))
             (b (expand-file-name "b/file" root))
             (link (expand-file-name "b/AGENTS.md" root)))
        (benedict-project-context-test--write real "shared rule")
        (dolist (target (list a b))
          (benedict-project-context-test--write target "before")
          (make-symbolic-link real (expand-file-name "AGENTS.md" (file-name-directory target))))
        (pcase-let* ((`(,session ,script)
                      (benedict-project-context-test--model-session
                       root `(((:tool-call write-file (:path ,b :content "after"
                                                        :expected_identity ,(secure-hash 'sha256 "before")) :id "w"))
                              ((:tool-call write-file (:path ,b :content "after"
                                                        :expected_identity ,(secure-hash 'sha256 "before")) :id "retry"))
                              ((:text "done")))))
                     (first t))
          (benedict-project-record-access session a)
          (let ((head (benedict-session-head session)))
            (benedict-project-record-access session b)
            (should-not (equal head (benedict-session-head session))))
          (benedict-session-add-hook
           session 'benedict-request-prepare-functions
           (lambda (request next _fail)
             (when first (setq first nil) (delete-file link))
             (funcall next request) nil) 0)
          (benedict-test-with-manual-defer
            (benedict-session-submit session "write")
            (benedict-test-drain))
          (let* ((request (cadr (benedict-provider-fake-requests script)))
                 (result (benedict-project-context-test--result request "w"))
                 (wire (benedict-api-openai-responses--build request (plist-get request :model))))
            (should (plist-get result :error-p))
            (should (string-match-p "No longer active" wire))
            (should (string-match-p (regexp-quote link) wire))
            (should-not (plist-get (benedict-project-context-test--result
                                    (nth 2 (benedict-provider-fake-requests script)) "retry") :error-p))
            (should (equal (plist-get (benedict-files-read b) :content) "after"))
            (let ((head (benedict-session-head session)))
              (benedict-project-record-access session a)
              (should (equal head (benedict-session-head session))))))))))

(ert-deftest benedict-project-lazy-batched-alias-removal-blocks-mutation ()
  "A discovered alias removed before queued publication still blocks a write."
  (benedict-test-with-clean-registries
    (benedict-project-context-test--with-project root
      (let* ((real (expand-file-name "shared/rules.md" root))
             (a (expand-file-name "a/file" root))
             (b (expand-file-name "b/file" root))
             (link (expand-file-name "b/AGENTS.md" root)))
        (benedict-project-context-test--write real "shared rule")
        (dolist (target (list a b))
          (benedict-project-context-test--write target "before")
          (make-symbolic-link real (expand-file-name "AGENTS.md" (file-name-directory target))))
        (pcase-let* ((`(,session ,script)
                      (benedict-project-context-test--model-session
                       root `(((:tool-call read-file (:path ,a) :id "a")
                               (:tool-call read-file (:path ,b) :id "b")
                               (:tool-call write-file (:path ,b :content "after"
                                                        :expected_identity ,(secure-hash 'sha256 "before")) :id "w"))
                              ((:text "done"))))))
          (benedict-session-add-hook
           session 'benedict-tool-end-functions
           (lambda (_session invocation _result)
             (when (equal (benedict-invocation-id invocation) "b") (delete-file link))))
          (benedict-test-with-manual-defer
            (benedict-session-submit session "read and write")
            (benedict-test-drain))
          (let* ((request (cadr (benedict-provider-fake-requests script)))
                 (result (benedict-project-context-test--result request "w")))
            (should (plist-get result :error-p))
            (should (string-match-p "No longer active" (format "%S" (plist-get request :entries))))
            (should (equal (plist-get (benedict-files-read b) :content) "before"))))))))

(ert-deftest benedict-project-lazy-restored-alias-removal-blocks-again ()
  "Restoring and deleting an alias again requires a new reconsideration."
  (benedict-test-with-clean-registries
    (benedict-project-context-test--with-project root
      (let* ((real (expand-file-name "shared/rules.md" root))
             (a (expand-file-name "a/file" root))
             (b (expand-file-name "b/file" root))
             (link (expand-file-name "b/AGENTS.md" root)))
        (benedict-project-context-test--write real "shared rule")
        (dolist (target (list a b))
          (benedict-project-context-test--write target "before")
          (make-symbolic-link real (expand-file-name "AGENTS.md" (file-name-directory target))))
        (pcase-let* ((`(,session ,script)
                      (benedict-project-context-test--model-session
                       root `(((:tool-call write-file (:path ,b :content "after"
                                                        :expected_identity ,(secure-hash 'sha256 "before")) :id "one"))
                              ((:text "first"))
                              ((:tool-call write-file (:path ,b :content "after"
                                                        :expected_identity ,(secure-hash 'sha256 "before")) :id "two"))
                              ((:text "second")))))
                     (delete-next t))
          (benedict-project-record-access session a)
          (benedict-project-record-access session b)
          (benedict-session-add-hook
           session 'benedict-request-prepare-functions
           (lambda (request next _fail)
             (when delete-next (setq delete-next nil) (delete-file link))
             (funcall next request) nil) 0)
          (benedict-test-with-manual-defer
            (benedict-session-submit session "first")
            (benedict-test-drain)
            (make-symbolic-link real link)
            (benedict-project-record-access session b)
            (setq delete-next t)
            (benedict-session-submit session "second")
            (benedict-test-drain))
          (let* ((requests (benedict-provider-fake-requests script))
                 (first (benedict-project-context-test--result (nth 1 requests) "one"))
                 (second (benedict-project-context-test--result (nth 3 requests) "two")))
            (should (plist-get first :error-p))
            (should (plist-get second :error-p))
            (should (equal (plist-get (benedict-files-read b) :content) "before"))))))))

(ert-deftest benedict-project-lazy-filtered-alias-retarget-blocks-mutation ()
  "A filtered retarget update cannot authorize a write under that alias."
  (benedict-test-with-clean-registries
    (benedict-project-context-test--with-project root
      (let* ((old (expand-file-name "shared/old.md" root))
             (new (expand-file-name "shared/new.md" root))
             (a (expand-file-name "a/file" root))
             (b (expand-file-name "b/file" root))
             (link (expand-file-name "a/AGENTS.md" root)))
        (benedict-project-context-test--write old "old rule")
        (benedict-project-context-test--write new "new rule")
        (benedict-project-context-test--write a "before")
        (benedict-project-context-test--write b "before")
        (make-symbolic-link old link)
        (make-symbolic-link new (expand-file-name "b/AGENTS.md" root))
        (pcase-let* ((`(,session ,script)
                      (benedict-project-context-test--model-session
                       root `(((:tool-call write-file (:path ,a :content "after"
                                                        :expected_identity ,(secure-hash 'sha256 "before")) :id "w"))
                              ((:tool-call write-file (:path ,a :content "after"
                                                        :expected_identity ,(secure-hash 'sha256 "before")) :id "retry"))
                              ((:text "done")))))
                     (first t))
          (benedict-project-record-access session a)
          (benedict-project-record-access session b)
          (delete-file link)
          (make-symbolic-link new link)
          (benedict-project-record-access session a)
          (let ((transition (benedict-session-head session)))
            (benedict-session-add-hook
             session 'benedict-request-prepare-functions
             (lambda (request next _fail)
               (when first
                 (setq first nil request (copy-sequence request))
                 (plist-put request :entries
                            (seq-remove (lambda (entry) (equal (benedict-entry-id entry) transition))
                                        (plist-get request :entries))))
               (funcall next request) nil) 0))
          (benedict-test-with-manual-defer
            (benedict-session-submit session "write")
            (benedict-test-drain))
          (let* ((request (cadr (benedict-provider-fake-requests script)))
                 (result (benedict-project-context-test--result request "w")))
            (should (plist-get result :error-p))
            (should (string-match-p "No longer active" (format "%S" (plist-get request :entries))))
            (should-not (plist-get (benedict-project-context-test--result
                                    (nth 2 (benedict-provider-fake-requests script)) "retry") :error-p))
            (should (equal (plist-get (benedict-files-read a) :content) "after"))))))))

(ert-deftest benedict-project-lazy-first-alias-removal-keeps-second-active ()
  "Revoking one alias does not revoke another alias of the same content."
  (benedict-project-context-test--with-project root
    (let ((real (expand-file-name "shared/rules.md" root))
          (a (expand-file-name "a/file" root))
          (b (expand-file-name "b/file" root)))
      (benedict-project-context-test--write real "shared rule")
      (dolist (target (list a b))
        (benedict-project-context-test--write target "data")
        (make-symbolic-link real (expand-file-name "AGENTS.md" (file-name-directory target))))
      (let ((session (benedict-project-context-test--session root)))
        (benedict-project-record-access session a)
        (benedict-project-record-access session b)
        (delete-file (expand-file-name "a/AGENTS.md" root))
        (benedict-project-record-access session a)
        (let ((head (benedict-session-head session)))
          (should (string-match-p "No longer active" (benedict-entry-text
                                                       (car (last (benedict-session-path session))))))
          (should (equal (mapcar (lambda (record) (plist-get record :text))
                                 (benedict-project-active-instructions session b))
                         '("shared rule")))
          (should (equal head (benedict-session-head session))))))))

(ert-deftest benedict-project-lazy-filtered-rule-removed-after-preparation-blocks-mutation ()
  "A filtered known rule removed after preparation blocks the write."
  (benedict-test-with-clean-registries
    (benedict-project-context-test--with-project root
      (let ((rules (expand-file-name "AGENTS.md" root))
            (target (expand-file-name "file" root)))
        (benedict-project-context-test--write rules "old rule")
        (benedict-project-context-test--write target "before")
        (pcase-let* ((`(,session ,script)
                      (benedict-project-context-test--model-session
                       root `(((:tool-call write-file (:path ,target :content "after"
                                                        :expected_identity ,(secure-hash 'sha256 "before")) :id "w"))
                              ((:text "done")))))
                     (first t))
          (benedict-session-add-hook
           session 'benedict-request-prepare-functions
           (lambda (request next _fail)
             (when first
               (setq first nil request (copy-sequence request))
               (plist-put request :entries
                          (seq-remove (lambda (entry)
                                        (benedict-entry-meta-get entry :benedict-project-instruction-scope))
                                      (plist-get request :entries)))
               (delete-file rules))
             (funcall next request) nil) 0)
          (benedict-test-with-manual-defer
            (benedict-session-submit session "write")
            (benedict-test-drain))
          (let* ((request (cadr (benedict-provider-fake-requests script)))
                 (result (benedict-project-context-test--result request "w")))
            (should (plist-get result :error-p))
            (should (string-match-p "No longer active" (format "%S" (plist-get request :entries))))
            (should (equal (plist-get (benedict-files-read target) :content) "before"))))))))

(ert-deftest benedict-project-lazy-symlink-removal-revokes-rules ()
  "Removing an instruction symlink revokes it even if its target survives."
  (benedict-project-context-test--with-project root
    (let* ((real (expand-file-name "shared/rules.md" root))
           (link (expand-file-name "a/AGENTS.md" root))
           (target (expand-file-name "a/file" root)))
      (benedict-project-context-test--write real "alias rule")
      (benedict-project-context-test--write target "before")
      (make-symbolic-link real link)
      (let ((session (benedict-project-context-test--session root)))
        (benedict-project-record-access session target)
        (should (string-match-p (regexp-quote link)
                                (benedict-entry-text (car (last (benedict-session-path session))))))
        (delete-file link)
        (benedict-project-record-access session target)
        (should (string-match-p "No longer active" (benedict-entry-text
                                                    (car (last (benedict-session-path session))))))))))

(ert-deftest benedict-project-lazy-removed-symlink-blocks-mutation ()
  "A removed instruction alias blocks a write until revocation is sent."
  (benedict-test-with-clean-registries
    (benedict-project-context-test--with-project root
      (let* ((real (expand-file-name "shared/rules.md" root))
             (link (expand-file-name "a/AGENTS.md" root))
             (target (expand-file-name "a/file" root)))
        (benedict-project-context-test--write real "alias rule")
        (benedict-project-context-test--write target "before")
        (make-symbolic-link real link)
        (pcase-let* ((`(,session ,script)
                      (benedict-project-context-test--model-session
                       root `(((:tool-call write-file (:path ,target :content "after"
                                                        :expected_identity ,(secure-hash 'sha256 "before")) :id "w"))
                              ((:text "done")))))
                     (first t))
          (benedict-project-record-access session target)
          (benedict-session-add-hook
           session 'benedict-request-prepare-functions
           (lambda (request next _fail)
             (when first (setq first nil) (delete-file link))
             (funcall next request) nil) 0)
          (benedict-test-with-manual-defer
            (benedict-session-submit session "write")
            (benedict-test-drain))
          (let* ((request (cadr (benedict-provider-fake-requests script)))
                 (result (benedict-project-context-test--result request "w")))
            (should (plist-get result :error-p))
            (should (string-match-p "No longer active" (format "%S" (plist-get request :entries))))
            (should (equal (plist-get (benedict-files-read target) :content) "before"))))))))

(ert-deftest benedict-project-lazy-tampered-removal-blocks-mutation ()
  "An invalid removal event cannot erase the previously sent rule."
  (benedict-test-with-clean-registries
    (benedict-project-context-test--with-project root
      (let ((rules (expand-file-name "AGENTS.md" root))
            (target (expand-file-name "file" root)))
        (benedict-project-context-test--write rules "old rule")
        (benedict-project-context-test--write target "before")
        (pcase-let* ((`(,session ,script)
                      (benedict-project-context-test--model-session
                       root `(((:tool-call write-file (:path ,target :content "after"
                                                        :expected_identity ,(secure-hash 'sha256 "before")) :id "w"))
                              ((:text "done")))))
                     (first t))
          (delete-file rules)
          (benedict-project-refresh-instructions session root)
          (let ((removal (benedict-session-head session)))
            (benedict-session-add-hook
             session 'benedict-request-prepare-functions
             (lambda (request next _fail)
               (when first
                 (setq first nil request (copy-sequence request))
                 (plist-put request :entries
                            (mapcar (lambda (entry)
                                      (if (equal (benedict-entry-id entry) removal)
                                          (benedict-entry-with entry :content "tampered") entry))
                                    (plist-get request :entries))))
               (funcall next request) nil) 0))
          (benedict-test-with-manual-defer
            (benedict-session-submit session "write")
            (benedict-test-drain))
          (let* ((request (cadr (benedict-provider-fake-requests script)))
                 (result (benedict-project-context-test--result request "w")))
            (should (plist-get result :error-p))
            (should (equal (plist-get (benedict-files-read target) :content) "before"))))))))

(ert-deftest benedict-project-lazy-filtered-removal-blocks-mutation ()
  "A filtered removal cannot authorize a write without reconsideration."
  (benedict-test-with-clean-registries
    (benedict-project-context-test--with-project root
      (let ((rules (expand-file-name "AGENTS.md" root))
            (target (expand-file-name "file" root)))
        (benedict-project-context-test--write rules "old rule")
        (benedict-project-context-test--write target "before")
        (pcase-let* ((`(,session ,script)
                      (benedict-project-context-test--model-session
                       root `(((:tool-call write-file (:path ,target :content "after"
                                                        :expected_identity ,(secure-hash 'sha256 "before")) :id "w"))
                              ((:text "done")))))
                     (first t))
          (delete-file rules)
          (benedict-session-add-hook
           session 'benedict-request-prepare-functions
           (lambda (request next _fail)
             (when first
               (setq first nil request (copy-sequence request))
               (plist-put request :entries
                          (seq-remove (lambda (entry)
                                        (benedict-entry-meta-get entry :benedict-project-instruction-scope))
                                      (plist-get request :entries))))
             (funcall next request) nil) 0)
          (benedict-test-with-manual-defer
            (benedict-session-submit session "write")
            (benedict-test-drain))
          (let* ((request (cadr (benedict-provider-fake-requests script)))
                 (result (benedict-project-context-test--result request "w")))
            (should (plist-get result :error-p))
            (should (string-match-p "No longer active" (format "%S" (plist-get request :entries))))
            (should (equal (plist-get (benedict-files-read target) :content) "before"))))))))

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
          (should (= (length context) 2))
          (should (string-match-p "first" (benedict-entry-text (car context))))
          (should (string-match-p "second" (benedict-entry-text (cadr context))))
          (should (string-match-p "Superseded by changed instructions" (benedict-entry-text (cadr context)))))))))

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

(ert-deftest benedict-project-disable-instructions-filters-current-root ()
  "Disabling instruction handling hides current-root notes even after compaction."
  (dolist (compact '(nil t))
    (benedict-test-with-clean-registries
      (benedict-test-with-store-dir store-dir
        (benedict-project-context-test--with-project root
          (let* ((rules (expand-file-name "AGENTS.md" root))
                 (target (expand-file-name "file" root))
                 (identity (secure-hash 'sha256 "before"))
                 (script (benedict-provider-fake-script
                          `(((:text "initial reply"))
                            ((:tool-call write-file (:path ,target :content "after"
                                                          :expected_identity ,identity) :id "write"))
                            ((:text "disabled reply")) ((:text "enabled reply")))))
                 (model (benedict-provider-fake-model script)) session)
            (unwind-protect
                (progn
                  (benedict-project-context-test--write rules "ROOT-SECRET-RULE")
                  (benedict-project-context-test--write target "before")
                  (setq session (benedict-distro-new-session
                                 :directory root :model model
                                 :configure (lambda (s)
                                              (benedict-project-attach-instructions s root)
                                              (benedict-compact-attach s)
                                              (setf (benedict-session-tool-selection s)
                                                    benedict-project-context-test--file-tools))))
                  (should (memq #'benedict-project--prepare-instructions
                                (benedict-session-hook-functions session 'benedict-request-prepare-functions)))
                  (dolist (pair '((benedict-entry-end-functions . benedict-project--context-after-results)
                                  (benedict-run-end-functions . benedict-project--publish-context)
                                  (benedict-head-change-functions . benedict-project--context-forked)))
                    (should (memq (cdr pair) (benedict-session-hook-functions session (car pair)))))
                  (benedict-session-note session "LEGACY-SECRET-RULE"
                                         '(:context t :benedict-project-instruction
                                           (:path "/legacy/AGENTS.md" :identity "legacy")))
                  (benedict-session-note session "ROOTLESS-SCOPE-SECRET"
                                         '(:context t :benedict-project-instruction-scope (:root nil)))
                  (benedict-session-note session "NIL-SCOPE-SECRET"
                                         '(:context t :benedict-project-instruction-scope nil))
                  (benedict-test-with-manual-defer
                    (benedict-session-submit session "initial")
                    (benedict-test-drain)
                    (when compact
                      (let* ((store (benedict-store-for-session session))
                             (path (benedict-session-path session))
                             (notes (seq-filter (lambda (entry)
                                                  (and (benedict-entry-note-p entry)
                                                       (benedict-entry-context-p entry))) path)))
                        (benedict-store-publish-summary
                         store (copy-tree (benedict-store-cursor store)) (benedict-session-head session)
                         (mapcar #'benedict-entry-id path) nil (mapcar #'benedict-entry-id notes)
                         (benedict-entry-create :role 'note :content "safe summary" :meta '(:context t)))))
                    (cl-letf (((symbol-function 'benedict-project--instruction-files)
                               (lambda (&rest _) (error "disabled instruction discovery"))))
                      (benedict-project-attach-instructions session nil)
                      (should-not (benedict-session-get session :benedict-project-instructions))
                      (should-not (benedict-project-record-access session target))
                      (should-not (benedict-project-check-mutation session target))
                      (benedict-project-attach-snapshot session "snapshot" :source target :kind 'buffer :revision 1)
                      (should-not (benedict-session-get session :benedict-project-instructions))
                      (benedict-session-submit session "write while disabled")
                      (benedict-test-drain))
                    (let* ((requests (benedict-provider-fake-requests script))
                           (wire (benedict-api-openai-responses--build (nth 1 requests) model))
                           (result (benedict-project-context-test--result (nth 2 requests) "write")))
                      (should-not (string-match-p "ROOT-SECRET-RULE" wire))
                      (should-not (string-match-p "LEGACY-SECRET-RULE" wire))
                      (should-not (string-match-p "ROOTLESS-SCOPE-SECRET" wire))
                      (should-not (string-match-p "NIL-SCOPE-SECRET" wire))
                      (should-not (string-match-p "Project instruction scope:" wire))
                      (should-not (plist-get result :error-p))
                      (should (equal (plist-get (benedict-files-read target) :content) "after")))
                    (should-not (memq #'benedict-project--prepare-instructions
                                      (benedict-session-hook-functions session 'benedict-request-prepare-functions)))
                    (dolist (pair '((benedict-entry-end-functions . benedict-project--context-after-results)
                                    (benedict-run-end-functions . benedict-project--publish-context)
                                    (benedict-head-change-functions . benedict-project--context-forked)))
                      (should (memq (cdr pair) (benedict-session-hook-functions session (car pair)))))
                    (benedict-project-context-test--write rules "CURRENT-RULE")
                    (benedict-project-attach-instructions session root)
                    (should (memq #'benedict-project--prepare-instructions
                                  (benedict-session-hook-functions session 'benedict-request-prepare-functions)))
                    (should (equal (mapcar (lambda (record) (plist-get record :text))
                                           (benedict-project-active-instructions session))
                                   '("CURRENT-RULE")))
                    (benedict-session-submit session "enabled")
                    (benedict-test-drain)
                    (let ((wire (benedict-api-openai-responses--build
                                 (benedict-provider-fake-last-request script) model)))
                      (should (string-match-p "CURRENT-RULE" wire))
                      (should-not (string-match-p "LEGACY-SECRET-RULE" wire)))))
              (when session (benedict-store-close-session session)))))))))

(ert-deftest benedict-project-disable-discards-pending-scopes-during-run ()
  "Disabling during tool dispatch discards queued scopes without resurrecting them."
  (benedict-test-with-clean-registries
    (benedict-project-context-test--with-project root
      (dolist (entry '(("AGENTS.md" "ROOT-RULE") ("a/AGENTS.md" "A-RULE")
                       ("b/AGENTS.md" "B-RULE") ("a/file" "alpha") ("b/file" "beta")))
        (benedict-project-context-test--write (expand-file-name (car entry) root) (cadr entry)))
      (pcase-let* ((`(,session ,script)
                    (benedict-project-context-test--model-session
                     root `(((:tool-call read-file (:path ,(expand-file-name "a/file" root)) :id "a")
                             (:tool-call read-file (:path ,(expand-file-name "b/file" root)) :id "b"))
                            ((:text "disabled reply")) ((:text "enabled reply"))))))
        (benedict-session-add-hook
         session 'benedict-tool-end-functions
         (lambda (s invocation _result)
           (when (equal (benedict-invocation-id invocation) "a")
             (should (plist-get (benedict-session-get s :benedict-project-context-queue) :events))
             (benedict-project-attach-instructions s nil)
             (should-not (benedict-session-get s :benedict-project-instructions)))))
        (benedict-test-with-manual-defer
          (benedict-session-submit session "read both")
          (benedict-test-drain)
          (let* ((request (cadr (benedict-provider-fake-requests script)))
                 (body (benedict-project-context-test--wire request))
                 (wire (benedict-api-openai-responses--build request (plist-get request :model)))
                 (outputs (seq-filter (lambda (item)
                                        (equal (plist-get item :type) "function_call_output"))
                                      (plist-get body :input))))
            (dolist (rule '("ROOT-RULE" "A-RULE" "B-RULE"))
              (should-not (string-match-p rule wire)))
            (should (equal (mapcar (lambda (item) (plist-get item :call_id)) outputs) '("a" "b")))
            (should (string-match-p "alpha" (plist-get (car outputs) :output)))
            (should (string-match-p "beta" (plist-get (cadr outputs) :output))))
          (benedict-project-attach-instructions session root)
          (should-not (plist-get (benedict-session-get session :benedict-project-context-queue) :events))
          (benedict-session-submit session "enabled")
          (benedict-test-drain)
          (let ((wire (benedict-api-openai-responses--build
                       (benedict-provider-fake-last-request script)
                       (plist-get (benedict-provider-fake-last-request script) :model))))
            (should (string-match-p "ROOT-RULE" wire))
            (should-not (string-match-p "A-RULE" wire))
            (should-not (string-match-p "B-RULE" wire))))))))

(ert-deftest benedict-project-disable-while-publishing-pending-scopes ()
  "A disable hook interrupts pending publication without rediscovery or leaks."
  (benedict-test-with-clean-registries
    (benedict-project-context-test--with-project root
      (dolist (entry '(("AGENTS.md" "ROOT-RULE") ("a/AGENTS.md" "A-RULE")
                       ("b/AGENTS.md" "B-RULE") ("a/file" "alpha") ("b/file" "beta")))
        (benedict-project-context-test--write (expand-file-name (car entry) root) (cadr entry)))
      (pcase-let* ((`(,session ,script)
                    (benedict-project-context-test--model-session
                     root `(((:tool-call read-file (:path ,(expand-file-name "a/file" root)) :id "a")
                             (:tool-call read-file (:path ,(expand-file-name "b/file" root)) :id "b"))
                            ((:text "done"))))))
        (benedict-session-add-hook
         session 'benedict-entry-end-functions
         (lambda (s entry)
           (when (and (benedict-entry-meta-get entry :benedict-project-instruction-scope)
                      (string-match-p "A-RULE" (benedict-entry-text entry)))
             (benedict-project-attach-instructions s nil))))
        (benedict-test-with-manual-defer
          (benedict-session-submit session "read both")
          (benedict-test-drain))
        (should-not (benedict-session-get session :benedict-project-instructions))
        (should-not (seq-some (lambda (entry) (string-match-p "B-RULE" (benedict-entry-text entry)))
                              (benedict-session-path session)))
        (let ((request (benedict-provider-fake-last-request script)))
          (should request)
          (should-not (string-match-p "A-RULE"
                                      (benedict-api-openai-responses--build request (plist-get request :model)))))))))

(ert-deftest benedict-project-disable-during-suspended-preparation ()
  "A captured request cannot send disabled rules after either preparation stage."
  (dolist (depth '(-200 0))
    (benedict-test-with-clean-registries
      (benedict-project-context-test--with-project root
        (benedict-project-context-test--write (expand-file-name "AGENTS.md" root) "SUSPENDED-SECRET")
        (pcase-let* ((`(,session ,script)
                      (benedict-project-context-test--model-session
                       root '(((:text "done")) ((:text "next")))))
                     (first t) (resume nil))
          (benedict-session-add-hook
           session 'benedict-request-prepare-functions
           (lambda (request next _fail)
             (if first
                 (setq first nil resume (lambda () (funcall next request)))
               (funcall next request))
             nil) depth)
          (benedict-test-with-manual-defer
            (benedict-session-submit session "start")
            (benedict-test-drain)
            (should resume)
            (should-not (benedict-provider-fake-requests script))
            (benedict-project-attach-instructions session nil)
            (cl-letf (((symbol-function 'benedict-project--instruction-files)
                       (lambda (&rest _) (error "disabled instruction discovery"))))
              (funcall resume)
              (benedict-test-drain))
            (should-not (benedict-session-get session :benedict-project-instructions))
            (should-not (benedict-provider-fake-requests script))
            (should (eq (car (benedict-session-last-error session)) 'benedict-project-error))
            (should-not (benedict-session-get session :benedict-project-disabled-generation))
            (dolist (request (benedict-provider-fake-requests script))
              (should-not (string-match-p
                           "SUSPENDED-SECRET"
                           (benedict-api-openai-responses--build request (plist-get request :model)))))
            (benedict-session-submit session "next")
            (benedict-test-drain)
            (let ((request (benedict-provider-fake-last-request script)))
              (should request)
              (should-not (string-match-p
                           "SUSPENDED-SECRET"
                           (benedict-api-openai-responses--build request (plist-get request :model)))))))))))

(ert-deftest benedict-project-disable-rejects-prepared-request-with-stripped-origin ()
  "A later hook cannot hide the origin of a request prepared before disable."
  (benedict-test-with-clean-registries
    (benedict-project-context-test--with-project root
      (benedict-project-context-test--write (expand-file-name "AGENTS.md" root) "STRIPPED-SECRET")
      (pcase-let* ((`(,session ,script)
                    (benedict-project-context-test--model-session root '(((:text "done")))))
                   (resume nil))
        (benedict-session-add-hook
         session 'benedict-request-prepare-functions
         (lambda (request next _fail)
           (setq resume
                 (lambda ()
                   (let ((modified (copy-sequence request)))
                     (plist-put modified :entries
                                (mapcar (lambda (entry)
                                          (if (benedict-entry-meta-member entry :benedict-project-instruction-scope)
                                              (benedict-entry-with entry :role 'user :meta nil)
                                            entry))
                                        (plist-get request :entries)))
                     (funcall next modified))))
           nil) 0)
        (benedict-test-with-manual-defer
          (benedict-session-submit session "start")
          (benedict-test-drain)
          (should resume)
          (benedict-project-attach-instructions session nil)
          (funcall resume)
          (benedict-test-drain)
          (should-not (benedict-provider-fake-requests script))
          (should (eq (car (benedict-session-last-error session)) 'benedict-project-error))
          (should-not (benedict-session-get session :benedict-project-disabled-generation)))))))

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

(ert-deftest benedict-project-provider-includes-distinct-alias-origins ()
  "A root alias and nested AGENTS.md each reach the provider."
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
          (should (= (length texts) 2))
          (should (seq-every-p (lambda (text) (string-match-p "one canonical rule" text)) texts)))))))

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
                             entry :benedict-project-instruction-scope))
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
  "Current project configuration rehydrates durable instructions once."
  (benedict-test-with-clean-registries
    (benedict-test-with-store-dir store-dir
      (benedict-project-context-test--with-project root
        (benedict-project-context-test--write
         (expand-file-name "AGENTS.md" root) "durable rule")
        (let* ((script (benedict-provider-fake-script
                        '(((:text "first")) ((:text "resumed")))))
               (model (benedict-provider-fake-model script)))
          (benedict-test-with-manual-defer
            (let* ((configure (lambda (s) (benedict-project-attach-instructions s root)))
                   (session (benedict-distro-new-session :directory root :model model
                                                        :configure configure))
                   (id (benedict-session-id session)))
              (benedict-session-submit session "one")
              (benedict-test-drain)
              (benedict-store-close-session session)
              (let ((resumed (benedict-distro-resume-session id :model model
                                                             :configure configure)))
                (benedict-session-submit resumed "two")
                (benedict-test-drain)
                (let ((texts (benedict-project-context-test--instruction-texts
                              (benedict-provider-fake-last-request script))))
                  (should (= (length texts) 1))
                  (should (string-match-p "durable rule" (car texts))))
                (benedict-store-close-session resumed)))))))))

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


(defun benedict-project-context-test--results (request)
  "Return all tool results visible in REQUEST."
  (apply #'append (mapcar #'benedict-entry-tool-results
                          (plist-get request :entries))))

(defun benedict-project-context-test--result (request id)
  "Return tool result ID from REQUEST."
  (seq-find (lambda (result) (equal (plist-get result :id) id))
            (benedict-project-context-test--results request)))

(defun benedict-project-context-test--model-session (root turns)
  "Return a session and fake script for ROOT and TURNS."
  (let* ((script (benedict-provider-fake-script turns))
         (session (benedict-session-create
                   :model (benedict-provider-fake-model script)
                   :tools benedict-project-context-test--file-tools)))
    (benedict-session-put session :benedict-project-root root)
    (benedict-project-attach-instructions session root)
    (list session script)))

(defun benedict-project-context-test--wire-scope-texts (body)
  "Return serialized project scope text items in BODY."
  (let (texts)
    (dolist (item (plist-get body :input))
      (when (equal (plist-get item :type) "message")
        (dolist (part (plist-get item :content))
          (when-let* ((text (plist-get part :text))
                      ((string-prefix-p "Project instruction update:" text)))
            (push text texts)))))
    (nreverse texts)))

(ert-deftest benedict-project-wire-prefix-survives-scope-changes ()
  "Nested and sibling reads append serialized scopes and preserve native tools."
  (benedict-test-with-clean-registries
    (benedict-project-context-test--with-project root
      (dolist (entry '(("AGENTS.md" "root rule")
                       ("a/AGENTS.md" "a rule")
                       ("a/n/AGENTS.md" "nested rule")
                       ("b/AGENTS.md" "b rule")
                       ("a/n/file" "one") ("b/file" "two")))
        (benedict-project-context-test--write
         (expand-file-name (car entry) root) (cadr entry)))
      (pcase-let* ((`(,session ,script)
                    (benedict-project-context-test--model-session
                     root `(((:tool-call read-file (:path ,(expand-file-name "a/n/file" root)) :id "a"))
                            ((:tool-call read-file (:path ,(expand-file-name "a/n/file" root)) :id "again"))
                            ((:tool-call read-file (:path ,(expand-file-name "b/file" root)) :id "b"))
                            ((:text "done"))))))
        (benedict-test-with-manual-defer
          (benedict-session-submit session "inspect")
          (benedict-test-drain))
        (should-not (benedict-session-last-error session))
        (let* ((bodies (mapcar #'benedict-project-context-test--wire
                               (benedict-provider-fake-requests script)))
               (scopes (mapcar #'benedict-project-context-test--wire-scope-texts bodies)))
          (should (= (length bodies) 4))
          (should (equal (mapcar (lambda (tool) (plist-get tool :name))
                                 (plist-get (car bodies) :tools))
                         '("read-file" "search" "write-file" "edit-file")))
          (should (equal (mapcar #'length scopes) '(1 2 2 3)))
          (should (string-match-p "nested rule" (car (last (nth 1 scopes)))))
          (should (string-match-p "b rule" (car (last (nth 3 scopes)))))
          (should-not (string-match-p "nested rule" (car (last (nth 3 scopes)))))
          (should (string-match-p "only within the discovery directory" (car (last (nth 3 scopes)))))
          (cl-loop for (first second) on bodies while second do
                   (let ((before (plist-get first :input))
                         (after (plist-get second :input)))
                     (should (equal before (seq-take after (length before))))
                     (should (equal (plist-get first :tools)
                                    (plist-get second :tools)))))
          (let* ((items (plist-get (nth 1 bodies) :input))
                 (call (seq-position items "a" (lambda (item id)
                                                   (and (equal (plist-get item :type) "function_call")
                                                        (equal (plist-get item :call_id) id)))))
                 (output (seq-position items "a" (lambda (item id)
                                                     (and (equal (plist-get item :type) "function_call_output")
                                                          (equal (plist-get item :call_id) id)))))
                 (scope (seq-position items "nested rule"
                                      (lambda (item text)
                                        (string-match-p text (format "%S" item))))))
            (should (and call output scope (< call output scope)))
            (should (string-match-p "one" (plist-get (nth output items) :output)))
            (should-not (equal "No result provided" (plist-get (nth output items) :output)))
            (should (= 1 (seq-count (lambda (item) (equal (plist-get item :call_id) "a"))
                                    (seq-filter (lambda (item) (equal (plist-get item :type) "function_call_output")) items))))))))))

(ert-deftest benedict-project-wire-edits-removal-and-reversion-append ()
  "Changed, removed and restored rules append incremental updates."
  (benedict-test-with-clean-registries
    (benedict-project-context-test--with-project root
      (let* ((rules (expand-file-name "AGENTS.md" root))
             (script (benedict-provider-fake-script
                      '(((:text "one")) ((:text "two")) ((:text "three"))
                        ((:text "four")) ((:text "five")))))
             (session (benedict-session-create
                       :model (benedict-provider-fake-model script)
                       :tools benedict-project-context-test--file-tools)))
        (benedict-project-context-test--write rules "original rule")
        (benedict-session-put session :benedict-project-root root)
        (benedict-project-attach-instructions session root)
        (benedict-test-with-manual-defer
          (dolist (state '(original changed removed original unchanged))
            (pcase state
              ('changed (benedict-project-context-test--write rules "changed rule"))
              ('removed (delete-file rules))
              ('original (benedict-project-context-test--write rules "original rule")))
            (benedict-session-submit session (symbol-name state))
            (benedict-test-drain)))
        (should-not (benedict-session-last-error session))
        (let* ((bodies (mapcar #'benedict-project-context-test--wire
                               (benedict-provider-fake-requests script)))
               (scopes (mapcar #'benedict-project-context-test--wire-scope-texts bodies)))
          (should (equal (mapcar #'length scopes) '(1 2 3 4 4)))
          (should (string-match-p "changed rule" (car (last (nth 1 scopes)))))
          (should (string-match-p "Superseded by changed instructions" (car (last (nth 1 scopes)))))
          (should (string-match-p "No longer active (removed)" (car (last (nth 2 scopes)))))
          (should (string-match-p (regexp-quote (file-truename (expand-file-name "AGENTS.md" root)))
                                  (car (last (nth 1 scopes)))))
          (should-not (string-match-p "original rule" (car (last (nth 2 scopes)))))
          (should (string-match-p "original rule" (car (last (nth 3 scopes)))))
          (cl-loop for (first second) on bodies while second do
                   (let ((before (plist-get first :input))
                         (after (plist-get second :input)))
                     (should (equal before (seq-take after (length before))))
                     (should (equal (plist-get first :tools) (plist-get second :tools))))))))))

(ert-deftest benedict-project-wire-multiple-calls-publish-final-scope ()
  "A blocked mutation after sibling reads preserves all results and its scope."
  (benedict-test-with-clean-registries
    (benedict-project-context-test--with-project root
      (dolist (entry '(("AGENTS.md" "root rule") ("a/AGENTS.md" "a rule")
                       ("b/AGENTS.md" "b rule") ("a/file" "before") ("b/file" "other")))
        (benedict-project-context-test--write
         (expand-file-name (car entry) root) (cadr entry)))
      (let ((a (expand-file-name "a/file" root))
            (b (expand-file-name "b/file" root))
            (identity (secure-hash 'sha256 "before")))
        (pcase-let* ((`(,session ,script)
                      (benedict-project-context-test--model-session
                       root `(((:tool-call read-file (:path ,a) :id "ra")
                               (:tool-call read-file (:path ,b) :id "rb")
                               (:tool-call write-file (:path ,a :content "after"
                                                             :expected_identity ,identity) :id "blocked"))
                              ((:tool-call write-file (:path ,a :content "after"
                                                             :expected_identity ,identity) :id "allowed"))
                              ((:text "done"))))))
          (benedict-test-with-manual-defer
            (benedict-session-submit session "read and write")
            (benedict-test-drain))
          (should-not (benedict-session-last-error session))
          (let* ((requests (benedict-provider-fake-requests script))
                 (body (benedict-project-context-test--wire (cadr requests)))
                 (items (plist-get body :input))
                 (outputs (seq-filter (lambda (item)
                                        (equal (plist-get item :type) "function_call_output")) items))
                 (scopes (benedict-project-context-test--wire-scope-texts body)))
            (should (equal (mapcar (lambda (item) (plist-get item :call_id)) outputs)
                           '("ra" "rb" "blocked")))
            (should (string-match-p "before" (plist-get (nth 0 outputs) :output)))
            (should (string-match-p "other" (plist-get (nth 1 outputs) :output)))
            (should (string-match-p "instructions-changed" (plist-get (nth 2 outputs) :output)))
            (should (seq-some (lambda (scope) (string-match-p "a rule" scope)) scopes))
            (should (seq-some (lambda (scope) (string-match-p "b rule" scope)) scopes))
            (should-not (plist-get (benedict-project-context-test--result (nth 2 requests) "allowed") :error-p))
            (should (equal (plist-get (benedict-files-read a) :content) "after"))))))))

(ert-deftest benedict-project-wire-keeps-each-reconsideration-scope ()
  "Sibling accesses retain every reconsideration and the final active scope."
  (dolist (case '(write-read read-write write-write))
    (benedict-test-with-clean-registries
      (benedict-project-context-test--with-project root
        (dolist (entry '(("AGENTS.md" "root rule") ("a/AGENTS.md" "a rule")
                         ("b/AGENTS.md" "b rule") ("a/file" "before-a") ("b/file" "before-b")))
          (benedict-project-context-test--write
           (expand-file-name (car entry) root) (cadr entry)))
        (let* ((a (expand-file-name "a/file" root))
               (b (expand-file-name "b/file" root))
               (write-a `(:tool-call write-file (:path ,a :content "after-a"
                                                      :expected_identity ,(secure-hash 'sha256 "before-a")) :id "a"))
               (read-b `(:tool-call read-file (:path ,b) :id "b"))
               (write-b `(:tool-call write-file (:path ,b :content "after-b"
                                                      :expected_identity ,(secure-hash 'sha256 "before-b")) :id "b"))
               (calls (pcase case
                        ('write-read (list write-a read-b))
                        ('read-write (list read-b write-a))
                        ('write-write (list write-a write-b)))))
          (pcase-let* ((`(,session ,script)
                        (benedict-project-context-test--model-session
                         root (list calls '((:text "done"))))))
            (benedict-test-with-manual-defer
              (benedict-session-submit session "work")
              (benedict-test-drain))
            (should-not (benedict-session-last-error session))
            (let* ((requests (benedict-provider-fake-requests script))
                   (first (benedict-project-context-test--wire (car requests)))
                   (second (benedict-project-context-test--wire (cadr requests)))
                   (input (plist-get second :input))
                   (scopes (benedict-project-context-test--wire-scope-texts second))
                   (outputs (seq-filter (lambda (item)
                                          (equal (plist-get item :type) "function_call_output")) input))
                   (expected (if (eq case 'read-write) '("b rule" "a rule") '("a rule" "b rule"))))
              (should (equal (plist-get first :input)
                             (seq-take input (length (plist-get first :input)))))
              (should (equal (plist-get first :tools) (plist-get second :tools)))
              (should (= (length scopes) 3))
              (cl-loop for scope in (cdr scopes) for rule in expected do
                       (should (string-match-p rule scope)))
              (should (string-match-p "only within the discovery directory" (car (last scopes))))
              (should (= (length outputs) 2))
              (dolist (output outputs)
                (should-not (equal (plist-get output :output) "No result provided"))
                (if (and (equal (plist-get output :call_id) "b") (not (eq case 'write-write)))
                    (should (string-match-p "before-b" (plist-get output :output)))
                  (should (string-match-p "instructions-changed" (plist-get output :output)))))
              (should (< (seq-position input (car (last outputs)))
                         (seq-position input (car (seq-filter
                                                   (lambda (item)
                                                     (string-match-p (car expected) (format "%S" item))) input)))))
              (should (equal (plist-get (benedict-files-read a) :content) "before-a"))
              (should (equal (plist-get (benedict-files-read b) :content) "before-b")))))))))

(ert-deftest benedict-project-sibling-read-preserves-write-authorization ()
  "A sibling access does not invalidate previously delivered rules."
  (benedict-test-with-clean-registries
    (benedict-project-context-test--with-project root
      (dolist (entry '(("AGENTS.md" "root rule") ("a/AGENTS.md" "a rule")
                       ("b/AGENTS.md" "b rule") ("a/file" "before") ("b/file" "read")))
        (benedict-project-context-test--write
         (expand-file-name (car entry) root) (cadr entry)))
      (let* ((a (expand-file-name "a/file" root))
             (b (expand-file-name "b/file" root))
             (identity (secure-hash 'sha256 "before"))
             (args `(:path ,a :content "after" :expected_identity ,identity)))
        (pcase-let* ((`(,session ,script)
                      (benedict-project-context-test--model-session
                       root `(((:tool-call write-file ,args :id "first")
                               (:tool-call read-file (:path ,b) :id "read"))
                              ((:tool-call write-file ,args :id "retry"))
                              ((:text "done"))))))
          (benedict-test-with-manual-defer
            (benedict-session-submit session "write")
            (benedict-test-drain))
          (let* ((requests (benedict-provider-fake-requests script))
                 (second (benedict-project-context-test--wire (nth 1 requests)))
                 (third (nth 2 requests)))
            (should (string-match-p "b rule" (car (last (benedict-project-context-test--wire-scope-texts second)))))
            (should (plist-get (benedict-project-context-test--result (nth 1 requests) "first") :error-p))
            (should-not (plist-get (benedict-project-context-test--result third "retry") :error-p))
            (should (equal (plist-get (benedict-files-read a) :content) "after"))))))))

(ert-deftest benedict-project-aborted-access-survives-and-fork-drops-pending ()
  "Abort publishes a selected scope; selecting another branch does not carry it."
  (benedict-test-with-clean-registries
    (benedict-project-context-test--with-project root
      (dolist (entry '(("AGENTS.md" "root rule") ("a/AGENTS.md" "a rule") ("a/file" "data")))
        (benedict-project-context-test--write
         (expand-file-name (car entry) root) (cadr entry)))
      (pcase-let* ((`(,session ,script)
                    (benedict-project-context-test--model-session
                     root `(((:tool-call read-file (:path ,(expand-file-name "a/file" root)) :id "read"))
                            ((:text "resumed")) ((:text "branch")))))
                   (root-head (benedict-session-head session)))
        (benedict-session-add-hook session 'benedict-tool-end-functions
                                   (lambda (s _invocation _result) (benedict-session-abort s)))
        (benedict-test-with-manual-defer
          (benedict-session-submit session "read")
          (benedict-test-drain)
          (let* ((event (car (last (benedict-session-path session))))
                 (scope (benedict-entry-meta-get event :benedict-project-instruction-scope)))
            (should (string-match-p "a rule" (benedict-entry-text event)))
            (should scope))
          (benedict-session-submit session "resume")
          (benedict-test-drain)
          (should (string-match-p "a rule" (car (last (benedict-project-context-test--instruction-texts
                                                        (benedict-provider-fake-last-request script))))))
          (benedict-session-fork session root-head)
          (benedict-session-submit session "other branch")
          (benedict-test-drain)
          (should (string-match-p "root rule" (car (benedict-project-context-test--instruction-texts
                                                       (benedict-provider-fake-last-request script)))))
          (should-not (string-match-p "a rule"
                                      (format "%S" (plist-get (benedict-provider-fake-last-request script)
                                                               :entries)))))))))

(ert-deftest benedict-project-active-fork-clears-unsent-scope ()
  "A scope selected by a tool cannot leak onto an actively selected branch."
  (benedict-test-with-clean-registries
    (benedict-project-context-test--with-project root
      (dolist (entry '(("AGENTS.md" "root rule") ("a/AGENTS.md" "a rule") ("a/file" "data")))
        (benedict-project-context-test--write
         (expand-file-name (car entry) root) (cadr entry)))
      (pcase-let* ((`(,session ,_script)
                    (benedict-project-context-test--model-session
                     root `(((:tool-call read-file (:path ,(expand-file-name "a/file" root)) :id "read")))))
                   (head (benedict-session-head session)))
        (benedict-session-add-hook
         session 'benedict-tool-end-functions
         (lambda (s _invocation _result)
           (benedict-session-fork s head)
           (benedict-session-abort s)))
        (benedict-test-with-manual-defer
          (benedict-session-submit session "read")
          (benedict-test-drain))
        (should-not (string-match-p "a rule" (format "%S" (benedict-session-path session))))
        (should-not (plist-get (benedict-session-get session :benedict-project-instructions) :pending))))))

(ert-deftest benedict-project-new-rules-reach-empty-nil-submission ()
  "Rules created after attachment reach an initially empty nil submission."
  (benedict-test-with-clean-registries
    (benedict-project-context-test--with-project root
      (let* ((script (benedict-provider-fake-script '(((:text "done")))))
             (session (benedict-session-create :model (benedict-provider-fake-model script))))
        (benedict-session-put session :benedict-project-root root)
        (benedict-project-attach-instructions session root)
        (benedict-session-fork session nil)
        (should-not (benedict-session-head session))
        (benedict-project-context-test--write (expand-file-name "AGENTS.md" root) "new rule")
        (benedict-test-with-manual-defer
          (benedict-session-submit session nil)
          (benedict-test-drain))
        (should (string-match-p "new rule"
                                (car (benedict-project-context-test--wire-scope-texts
                                      (benedict-project-context-test--wire
                                       (benedict-provider-fake-last-request script))))))))))

(ert-deftest benedict-project-mutation-rejects-tampered-latest-scope ()
  "A tampered final scope cannot fall back to an older matching scope."
  (benedict-test-with-clean-registries
    (benedict-project-context-test--with-project root
      (let* ((rules (expand-file-name "AGENTS.md" root))
             (target (expand-file-name "file" root))
             (identity (secure-hash 'sha256 "before")))
        (benedict-project-context-test--write rules "original")
        (benedict-project-context-test--write target "before")
        (pcase-let* ((`(,session ,script)
                      (benedict-project-context-test--model-session
                       root `(((:tool-call write-file (:path ,target :content "after"
                                                           :expected_identity ,identity) :id "write"))
                              ((:text "done"))))))
          (benedict-project-context-test--write rules "changed")
          (benedict-project-refresh-instructions session root)
          (benedict-project-context-test--write rules "original")
          (benedict-project-refresh-instructions session root)
          (let ((latest (benedict-session-head session)) (first t))
            (benedict-session-add-hook
             session 'benedict-request-prepare-functions
             (lambda (request next _fail)
               (when first
                 (setq first nil request (copy-sequence request))
                 (plist-put request :entries
                            (mapcar (lambda (entry)
                                      (if (equal (benedict-entry-id entry) latest)
                                          (benedict-entry-with entry :content "tampered scope")
                                        entry))
                                    (plist-get request :entries))))
               (funcall next request) nil) 0)
            (benedict-test-with-manual-defer
              (benedict-session-submit session "write")
              (benedict-test-drain)))
          (let* ((requests (benedict-provider-fake-requests script))
                 (result (benedict-project-context-test--result (cadr requests) "write")))
            (should (string-match-p "tampered scope"
                                    (format "%s" (benedict-api-openai-responses--build
                                                  (car requests) (plist-get (car requests) :model)))))
            (should (plist-get result :error-p))
            (should (string-match-p "instructions-changed" (plist-get result :content)))
            (should (equal (plist-get (benedict-files-read target) :content) "before"))))))))

(ert-deftest benedict-project-mutation-rejects-tampered-scope-metadata ()
  "Changing the latest root or identity cannot revive an older matching scope."
  (dolist (tamper '(root identity role))
    (benedict-test-with-clean-registries
      (benedict-project-context-test--with-project root
        (let* ((target (expand-file-name "file" root))
               (nested (expand-file-name "nested/file" root))
               (identity (secure-hash 'sha256 "before")))
          (benedict-project-context-test--write (expand-file-name "AGENTS.md" root) "root rule")
          (benedict-project-context-test--write target "before")
          (make-directory (file-name-directory nested))
          (pcase-let* ((`(,session ,script)
                        (benedict-project-context-test--model-session
                         root `(((:tool-call write-file (:path ,target :content "after"
                                                             :expected_identity ,identity) :id "write"))
                                ((:text "done"))))))
            (benedict-project-refresh-instructions session nested)
            (let ((latest (benedict-session-head session)) (first t))
              (benedict-session-add-hook
               session 'benedict-request-prepare-functions
               (lambda (request next _fail)
                 (when first
                   (setq first nil request (copy-sequence request))
                   (plist-put request :entries
                              (mapcar
                               (lambda (entry)
                                 (if (not (equal (benedict-entry-id entry) latest)) entry
                                   (let ((event (copy-tree (benedict-entry-meta-get
                                                            entry :benedict-project-instruction-scope))))
                                     (pcase tamper
                                       ('root (setf (plist-get event :root) "/foreign/"))
                                       ('identity (setf (plist-get (car (plist-get event :records)) :identity)
                                                        "forged")))
                                     (if (eq tamper 'role)
                                         (benedict-entry-with entry :role 'tool-result)
                                       (benedict-entry-with-meta entry :benedict-project-instruction-scope event)))))
                               (plist-get request :entries))))
                 (funcall next request) nil) 0)
              (benedict-test-with-manual-defer
                (benedict-session-submit session "write")
                (benedict-test-drain)))
            (let ((result (benedict-project-context-test--result
                           (cadr (benedict-provider-fake-requests script)) "write")))
              (should (plist-get result :error-p))
              (should (string-match-p "instructions-changed" (plist-get result :content)))
              (should (equal (plist-get (benedict-files-read target) :content) "before")))))))))

(ert-deftest benedict-project-empty-scope-is-stable-on-ordinary-requests ()
  "An empty scope adds no notes across unchanged requests."
  (benedict-test-with-clean-registries
    (benedict-project-context-test--with-project root
      (let* ((script (benedict-provider-fake-script
                      '(((:text "one")) ((:text "two")) ((:text "three")))))
             (session (benedict-session-create :model (benedict-provider-fake-model script))))
        (benedict-session-put session :benedict-project-root root)
        (benedict-project-attach-instructions session root)
        (benedict-test-with-manual-defer
          (dolist (prompt '("one" "two" "three"))
            (benedict-session-submit session prompt)
            (benedict-test-drain)))
        (let ((bodies (mapcar #'benedict-project-context-test--wire
                              (benedict-provider-fake-requests script))))
          (should (equal (mapcar (lambda (body)
                                   (length (benedict-project-context-test--wire-scope-texts body)))
                                 bodies) '(0 0 0)))
          (cl-loop for (first second) on bodies while second do
                   (let ((input (plist-get first :input)))
                     (should (equal input (seq-take (plist-get second :input) (length input)))))))))))

(ert-deftest benedict-project-mutation-allows-empty-scope ()
  "A write without applicable rules needs no empty scope note."
  (benedict-test-with-clean-registries
    (benedict-project-context-test--with-project root
      (let ((target (expand-file-name "file" root))
            (identity (secure-hash 'sha256 "before")))
        (benedict-project-context-test--write target "before")
        (pcase-let* ((`(,session ,script)
                      (benedict-project-context-test--model-session
                       root `(((:tool-call write-file (:path ,target :content "after"
                                                           :expected_identity ,identity) :id "write"))
                              ((:text "done")))))
                     (first t))
          (benedict-session-add-hook
           session 'benedict-request-prepare-functions
           (lambda (request next _fail)
             (when first
               (setq first nil request (copy-sequence request))
               (plist-put request :entries
                          (seq-remove (lambda (entry)
                                        (benedict-entry-meta-get entry :benedict-project-instruction-scope))
                                      (plist-get request :entries))))
             (funcall next request) nil) 0)
          (benedict-test-with-manual-defer
            (benedict-session-submit session "write")
            (benedict-test-drain))
          (let* ((requests (benedict-provider-fake-requests script))
                 (result (benedict-project-context-test--result (cadr requests) "write")))
            (should-not (benedict-project-context-test--wire-scope-texts
                         (benedict-project-context-test--wire (car requests))))
            (should-not (plist-get result :error-p))
            (should (equal (plist-get (benedict-files-read target) :content) "after"))))))))

(ert-deftest benedict-project-model-mutations-compare-producing-request ()
  "Direct writes and sibling edits use the scope in the producing request."
  (benedict-test-with-clean-registries
    (benedict-project-context-test--with-project root
      (let* ((a (expand-file-name "a/file" root))
             (b (expand-file-name "b/file" root))
             (identity (secure-hash 'sha256 "before")) observed)
        (dolist (entry '(("AGENTS.md" "root rule")
                         ("a/AGENTS.md" "a rule")
                         ("b/AGENTS.md" "b rule")
                         ("a/file" "before") ("b/file" "before")))
          (benedict-project-context-test--write
           (expand-file-name (car entry) root) (cadr entry)))
        (pcase-let* ((`(,session ,script)
                      (benedict-project-context-test--model-session
                       root
                       `(((:tool-call write-file (:path ,a :content "wrong"
                                                        :expected_identity ,identity) :id "a1"))
                         ((:tool-call edit-file (:path ,b :old_text "before" :new_text "after"
                                                       :expected_identity ,identity) :id "b1")
                          (:tool-call write-file (:path ,a :content "after"
                                                        :expected_identity ,identity) :id "a2"))
                         ((:tool-call edit-file (:path ,b :old_text "before" :new_text "after"
                                                       :expected_identity ,identity) :id "b2"))
                         ((:text "done"))))))
          (benedict-session-add-hook
           session 'benedict-tool-end-functions
           (lambda (_session invocation _result)
             (when (member (benedict-invocation-id invocation) '("a1" "b1"))
               (push (cons (benedict-invocation-id invocation)
                           (plist-get (benedict-files-read
                                       (benedict-tool-arg invocation :path)) :content))
                     observed))))
          (benedict-test-with-manual-defer
            (benedict-session-submit session "change both")
            (benedict-test-drain))
          (should-not (benedict-session-last-error session))
          (let* ((requests (benedict-provider-fake-requests script))
                 (second (nth 1 requests)) (third (nth 2 requests))
                 (last (nth 3 requests))
                 (a1 (benedict-project-context-test--result second "a1"))
                 (a2 (benedict-project-context-test--result third "a2"))
                 (b1 (benedict-project-context-test--result third "b1"))
                 (b2 (benedict-project-context-test--result last "b2")))
            (should (= (length requests) 4))
            (should (equal (sort observed (lambda (x y) (string< (car x) (car y))))
                           '(("a1" . "before") ("b1" . "before"))))
            (dolist (result (list a1 b1))
              (should (plist-get result :error-p))
              (let ((details (car (read-from-string (plist-get result :content)))))
                (should (eq (plist-get details :status) 'instructions-changed))
                (should (string-match-p "[Rr]econsider" (plist-get details :action)))))
            (should-not (plist-get a2 :error-p))
            (should-not (plist-get b2 :error-p))
            (should (string-match-p "a rule" (cadr (benedict-project-context-test--instruction-texts second))))
            (should (string-match-p "b rule" (car (last (benedict-project-context-test--instruction-texts third)))))
            (should (equal (plist-get (benedict-files-read a) :content) "after"))
            (should (equal (plist-get (benedict-files-read b) :content) "after"))))))))

(ert-deftest benedict-project-model-mutation-rechecks-delayed-approval ()
  "An instruction changed while awaiting approval requires reconsideration."
  (benedict-test-with-clean-registries
    (benedict-project-context-test--with-project root
      (let* ((rules (expand-file-name "AGENTS.md" root))
             (path (expand-file-name "file" root))
             (identity (secure-hash 'sha256 "before")) held)
        (benedict-project-context-test--write rules "old rule")
        (benedict-project-context-test--write path "before")
        (pcase-let* ((`(,session ,script)
                      (benedict-project-context-test--model-session
                       root `(((:tool-call edit-file (:path ,path :old_text "before"
                                                            :new_text "after" :expected_identity ,identity)
                                                :id "first"))
                              ((:text "reconsidering"))))))
          (benedict-approvals-attach
           session root nil
           (lambda (request respond)
             (setq held (lambda () (funcall respond
                                            (benedict-approval-request-id request)
                                            'allow-once)))))
          (benedict-test-with-manual-defer
            (benedict-session-submit session "change")
            (benedict-test-drain)
            (should held)
            (benedict-project-context-test--write rules "new rule")
            (funcall held)
            (benedict-test-drain))
          (let* ((request (cadr (benedict-provider-fake-requests script)))
                 (result (benedict-project-context-test--result request "first")))
            (should (plist-get result :error-p))
            (should (string-match-p "reconsider" (plist-get result :content)))
            (should (string-match-p "new rule" (car (benedict-project-context-test--instruction-texts request))))
            (should (equal (plist-get (benedict-files-read path) :content) "before"))))))))



(ert-deftest benedict-project-model-mutation-rechecks-before-write ()
  "Instruction changes during write preparation cannot release the mutation."
  (benedict-test-with-clean-registries
    (benedict-project-context-test--with-project root
      (let* ((rules (expand-file-name "AGENTS.md" root))
             (path (expand-file-name "file" root))
             (identity (secure-hash 'sha256 "before")))
        (benedict-project-context-test--write rules "old rule")
        (benedict-project-context-test--write path "before")
        (pcase-let* ((`(,session ,script)
                      (benedict-project-context-test--model-session
                       root `(((:tool-call write-file (:path ,path :content "after"
                                                              :expected_identity ,identity)
                                                :id "first"))
                              ((:text "reconsidering"))))))
          (let ((benedict-files--before-write-function
                 (lambda (_path) (benedict-project-context-test--write rules "new rule"))))
            (benedict-test-with-manual-defer
              (benedict-session-submit session "change")
              (benedict-test-drain)))
          (let* ((request (cadr (benedict-provider-fake-requests script)))
                 (result (benedict-project-context-test--result request "first")))
            (should (plist-get result :error-p))
            (should (eq (plist-get (car (read-from-string (plist-get result :content)))
                                   :status) 'instructions-changed))
            (should (string-match-p "new rule" (car (benedict-project-context-test--instruction-texts request))))
            (should (equal (plist-get (benedict-files-read path) :content) "before"))))))))

(ert-deftest benedict-project-model-mutation-uses-final-prepared-request ()
  "A later preparation filter cannot hide rules from the guard."
  (benedict-test-with-clean-registries
    (benedict-project-context-test--with-project root
      (let* ((rules (expand-file-name "AGENTS.md" root))
             (path (expand-file-name "file" root))
             (identity (secure-hash 'sha256 "before")) (first t))
        (benedict-project-context-test--write rules "root rule")
        (benedict-project-context-test--write path "before")
        (pcase-let* ((`(,session ,script)
                      (benedict-project-context-test--model-session
                       root `(((:tool-call write-file (:path ,path :content "after"
                                                              :expected_identity ,identity)
                                                :id "first"))
                              ((:text "reconsidering"))))))
          (benedict-session-add-hook
           session 'benedict-request-prepare-functions
           (lambda (request next _fail)
             (when first
               (setq first nil request (copy-sequence request))
               (plist-put request :entries
                          (seq-remove (lambda (entry)
                                        (benedict-entry-meta-get
                                         entry :benedict-project-instruction-scope))
                                      (plist-get request :entries))))
             (funcall next request) nil) 0)
          (benedict-test-with-manual-defer
            (benedict-session-submit session "change")
            (benedict-test-drain))
          (let* ((requests (benedict-provider-fake-requests script))
                 (request (cadr requests))
                 (result (benedict-project-context-test--result request "first")))
            (should-not (benedict-project-context-test--instruction-texts (car requests)))
            (should (plist-get result :error-p))
            (should (eq (plist-get (car (read-from-string (plist-get result :content)))
                                   :status) 'instructions-changed))
            (should (string-match-p "root rule" (car (benedict-project-context-test--instruction-texts request))))
            (should (equal (plist-get (benedict-files-read path) :content) "before"))))))))


(ert-deftest benedict-project-model-mutation-rejects-noncontext-note ()
  "A note omitted by wire lowering does not count as delivered rules."
  (benedict-test-with-clean-registries
    (benedict-project-context-test--with-project root
      (let* ((path (expand-file-name "file" root))
             (identity (secure-hash 'sha256 "before")) (first t))
        (benedict-project-context-test--write (expand-file-name "AGENTS.md" root) "root rule")
        (benedict-project-context-test--write path "before")
        (pcase-let* ((`(,session ,script)
                      (benedict-project-context-test--model-session
                       root `(((:tool-call write-file (:path ,path :content "after"
                                                              :expected_identity ,identity)
                                                :id "first"))
                              ((:text "reconsidering"))))))
          (benedict-session-add-hook
           session 'benedict-request-prepare-functions
           (lambda (request next _fail)
             (when first
               (setq first nil request (copy-sequence request))
               (plist-put request :entries
                          (mapcar (lambda (entry)
                                    (if (benedict-entry-meta-get
                                         entry :benedict-project-instruction-scope)
                                        (benedict-entry-with-meta entry :context nil)
                                      entry))
                                  (plist-get request :entries))))
             (funcall next request) nil) 0)
          (benedict-test-with-manual-defer
            (benedict-session-submit session "change")
            (benedict-test-drain))
          (let* ((requests (benedict-provider-fake-requests script))
                 (sent (car (seq-filter
                             (lambda (entry) (benedict-entry-meta-get
                                              entry :benedict-project-instruction-scope))
                             (plist-get (car requests) :entries))))
                 (result (benedict-project-context-test--result (cadr requests) "first")))
            (should sent)
            (should-not (benedict-entry-context-p sent))
            (should (plist-get result :error-p))
            (should (eq (plist-get (car (read-from-string (plist-get result :content)))
                                   :status) 'instructions-changed))
            (should (equal (plist-get (benedict-files-read path) :content) "before"))))))))

(ert-deftest benedict-project-model-mutation-uses-rewritten-target ()
  "The dispatched target, not the model's original path, selects rules."
  (benedict-test-with-clean-registries
    (benedict-project-context-test--with-project root
      (let* ((path (expand-file-name "file" root))
             (target (expand-file-name "nested/file" root))
             (identity (secure-hash 'sha256 "before")))
        (benedict-project-context-test--write (expand-file-name "AGENTS.md" root) "root")
        (benedict-project-context-test--write (expand-file-name "nested/AGENTS.md" root) "nested")
        (benedict-project-context-test--write path "before")
        (benedict-project-context-test--write target "before")
        (pcase-let* ((`(,session ,script)
                      (benedict-project-context-test--model-session
                       root `(((:tool-call write-file (:path ,path :content "after"
                                                              :expected_identity ,identity)
                                                :id "first"))
                              ((:text "reconsidering"))))))
          (benedict-session-add-hook
           session 'benedict-tool-dispatch-functions
           (lambda (invocation next)
             (let ((args (copy-sequence (benedict-invocation-arguments invocation))))
               (funcall next (benedict-invocation-with
                              invocation :arguments (plist-put args :path target))))) 90)
          (benedict-test-with-manual-defer
            (benedict-session-submit session "change")
            (benedict-test-drain))
          (let* ((request (cadr (benedict-provider-fake-requests script)))
                 (result (benedict-project-context-test--result request "first"))
                 (details (car (read-from-string (plist-get result :content)))))
            (should (plist-get result :error-p))
            (should (eq (plist-get details :status) 'instructions-changed))
            (should (equal (plist-get details :path) (file-truename target)))
            (should (string-match-p "nested" (cadr (benedict-project-context-test--instruction-texts request))))
            (should (equal (plist-get (benedict-files-read target) :content) "before"))
            (should (equal (plist-get (benedict-files-read path) :content) "before"))))))))

(ert-deftest benedict-project-model-mutation-excludes-outside-rules ()
  "An escaping symlink refreshes root rules and never loads external rules."
  (benedict-test-with-clean-registries
    (benedict-project-context-test--with-project root
      (benedict-project-context-test--with-project outside
        (let* ((nested (expand-file-name "src/file" root))
               (target (expand-file-name "file" outside))
               (alias (expand-file-name "escape" root))
               (identity (secure-hash 'sha256 "before")))
          (benedict-project-context-test--write (expand-file-name "AGENTS.md" root) "root")
          (benedict-project-context-test--write (expand-file-name "src/AGENTS.md" root) "nested")
          (benedict-project-context-test--write (expand-file-name "AGENTS.md" outside) "outside secret")
          (benedict-project-context-test--write nested "before")
          (benedict-project-context-test--write target "before")
          (make-symbolic-link target alias)
          (pcase-let* ((`(,session ,script)
                        (benedict-project-context-test--model-session
                         root `(((:tool-call read-file (:path ,nested)))
                                ((:tool-call write-file (:path ,alias :content "after"
                                                                :expected_identity ,identity) :id "first"))
                                ((:text "done"))))))
            (benedict-test-with-manual-defer
              (benedict-session-submit session "change")
              (benedict-test-drain))
            (let* ((requests (benedict-provider-fake-requests script))
                   (next (nth 2 requests))
                   (first (benedict-project-context-test--result next "first")))
              (should-not (plist-get first :error-p))
              (should (string-match-p "root" (car (benedict-project-context-test--instruction-texts next))))
              (dolist (request requests)
                (should-not (seq-some (lambda (text) (string-match-p "outside secret" text))
                                      (benedict-project-context-test--instruction-texts request))))
              (should (equal (plist-get (benedict-files-read target) :content) "after")))))))))


(ert-deftest benedict-project-model-mutation-preserves-file-safety-checks ()
  "The guarded model tool still rejects dirty, stale, and ambiguous edits."
  (benedict-test-with-clean-registries
    (dolist (case '((dirty "before" "before" "unsaved")
                    (stale "before" "before" "stale")
                    (ambiguous "before before" "before" "ambiguous")))
      (benedict-project-context-test--with-project root
        (let* ((kind (nth 0 case)) (text (nth 1 case)) (anchor (nth 2 case))
               (path (expand-file-name "file" root)) buffer)
          (benedict-project-context-test--write (expand-file-name "AGENTS.md" root) "root")
          (benedict-project-context-test--write path text)
          (unwind-protect
              (progn
                (when (eq kind 'dirty)
                  (setq buffer (find-file-noselect path))
                  (with-current-buffer buffer (goto-char (point-max)) (insert " dirty")))
                (pcase-let* ((`(,session ,script)
                              (benedict-project-context-test--model-session
                               root `(((:tool-call edit-file
                                        (:path ,path :old_text ,anchor :new_text "after"
                                         :expected_identity ,(if (eq kind 'stale)
                                                                "wrong" (secure-hash 'sha256 text)))
                                        :id "first"))
                                      ((:text "done"))))))
                  (benedict-test-with-manual-defer
                    (benedict-session-submit session "change")
                    (benedict-test-drain))
                  (let* ((request (cadr (benedict-provider-fake-requests script)))
                         (result (benedict-project-context-test--result request "first")))
                    (should (plist-get result :error-p))
                    (should (string-match-p (nth 3 case) (downcase (plist-get result :content))))
                    (should (equal (with-temp-buffer
                                     (insert-file-contents path) (buffer-string)) text)))))
            (when buffer
              (with-current-buffer buffer (set-buffer-modified-p nil))
              (kill-buffer buffer))))))))

(ert-deftest benedict-project-scope-v4-deduplicates-text-and-validates-content ()
  "Version 4 events omit `:text' from metadata, detect content tampering, and keep v3 replay."
  (benedict-test-with-clean-registries
    (benedict-project-context-test--with-project root
      (let* ((file (expand-file-name "AGENTS.md" root))
             (body "UNIQUE-V4-RULE-BODY\nLine two with unicode λ.")
             (session (benedict-session-create)))
        (benedict-project-context-test--write file body)
        (benedict-session-put session :benedict-project-root root)
        (benedict-project-attach-instructions session root)
        (let* ((entry (seq-find (lambda (e)
                                  (benedict-entry-meta-get e :benedict-project-instruction-scope))
                                (benedict-session-path session)))
               (event (benedict-entry-meta-get entry :benedict-project-instruction-scope))
               (event-root (plist-get event :root))
               (stored-record (car (plist-get event :records))))
          (should (eql (plist-get event :version) 4))
          (should-not (plist-member stored-record :text))
          (should (eql (plist-get stored-record :text-length) (length body)))
          (should (equal (plist-get stored-record :identity) (secure-hash 'sha256 body)))
          ;; Hydrated in-memory event includes :text.
          (let* ((hydrated (benedict-project--scope-event entry event-root))
                 (hydrated-record (car (plist-get hydrated :records))))
            (should (equal (plist-get hydrated-record :text) body)))
          (should (equal (mapcar (lambda (r) (plist-get r :text))
                                 (benedict-project-active-instructions session))
                         (list body)))
          ;; Tampering with content invalidates v4 event.
          (let* ((raw-text (benedict-entry-text entry))
                 (tampered-text (string-replace "UNIQUE-V4-RULE-BODY" "TAMPERED-V4-RULE-BO" raw-text))
                 (tampered (benedict-entry-with entry :content
                                                (benedict-entry-normalize-content tampered-text))))
            (should (= (length raw-text) (length tampered-text)))
            (should-not (benedict-project--scope-event tampered event-root)))
          ;; Version 3 replay remains valid.
          (let* ((v3-record (list :path (plist-get stored-record :path)
                                  :origin (plist-get stored-record :origin)
                                  :identity (plist-get stored-record :identity)
                                  :text body))
                 (v3-event (list :version 3 :root event-root
                                 :scope (plist-get event :scope)
                                 :records (list v3-record)
                                 :removed nil :removed-origins nil :superseded nil))
                 (v3-entry (benedict-entry-create
                            :role 'note
                            :content (benedict-project--delta-text (list v3-record) nil nil)
                            :meta (list :context t :source 'benedict-project
                                        :benedict-project-instruction-scope v3-event))))
            (should (benedict-project--scope-event v3-entry event-root))
            (should (equal (mapcar (lambda (r) (plist-get r :text))
                                   (benedict-project--seen-records (list v3-entry) event-root))
                           (list body)))))))))

(provide 'benedict-project-context-test)
;;; benedict-project-context-test.el ends here
