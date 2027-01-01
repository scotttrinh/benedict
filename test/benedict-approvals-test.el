;;; benedict-approvals-test.el --- Approval policy behavior  -*- lexical-binding: t; -*-

;;; Commentary:
;; Exercise policy through real dispatch, concentrating on authorization
;; boundaries rather than private representation.

;;; Code:

(require 'ert)
(require 'test-helper)
(require 'benedict-approvals)
(require 'benedict-process)
(require 'benedict-files)

(defconst benedict-approvals-test--process-tool (benedict-tool-get 'process-start))
(defconst benedict-approvals-test--search-tool (benedict-tool-get 'search))

(defun benedict-approvals-test--session (tool root &optional script)
  "Return a fake SESSION offering TOOL, rooted at ROOT, using SCRIPT."
  (benedict-test-session
   (or script `(((:tool-call ,tool nil)) ((:text "done")))) :tools (list tool)))

(defun benedict-approvals-test--result (session)
  "Return SESSION's first tool result content."
  (plist-get (car (benedict-entry-content
                   (seq-find #'benedict-entry-tool-result-p
                             (benedict-session-path session)))) :content))

(defmacro benedict-approvals-test--with-root (root &rest body)
  "Bind ROOT to a disposable project directory while evaluating BODY."
  (declare (indent 1) (debug (symbolp body)))
  `(let ((,root (file-name-as-directory (make-temp-file "benedict-approval-" t))))
     (unwind-protect (progn ,@body) (delete-directory ,root t))))

(ert-deftest benedict-approvals-default-read-and-explicit-write-decisions ()
  "Reads pass; a denied write fails and an approved write executes."
  (benedict-test-with-clean-registries
    (let ((runs 0))
      (benedict-deftool read-file :parameters '((path :type string)) :sync t
        :handler (lambda (_i) (cl-incf runs) (benedict-tool-result :content "read")))
      (benedict-deftool write-file :parameters '((path :type string)) :sync t
        :handler (lambda (_i) (cl-incf runs) (benedict-tool-result :content "write")))
      (benedict-approvals-test--with-root root
        (dolist (case `((read-file nil) (write-file deny) (write-file allow-once)))
          (benedict-test-with-manual-defer
            (let* ((tool (car case)) (decision (cadr case))
                   (path (expand-file-name "a" root))
                   (session (benedict-approvals-test--session
                             tool root `(((:tool-call ,tool (:path ,path)))
                                         ((:text "done"))))))
              (benedict-approvals-attach
               session root nil
               (and decision
                    (lambda (request respond)
                      (funcall respond (benedict-approval-request-id request) decision))))
              (benedict-session-submit session "go")
              (benedict-test-drain)
              (should (eq (benedict-session-state session) 'idle))
              (should-not (benedict-session-last-error session))
              (should (equal (benedict-approvals-test--result session)
                             (pcase decision ('deny "Approval denied")
                               (_ (if (eq tool 'read-file) "read" "write"))))))))
        (should (= runs 2))))))

(ert-deftest benedict-approvals-session-grants-are-independent ()
  "A visible session grant never changes another session's policy."
  (benedict-test-with-clean-registries
    (benedict-deftool eval-elisp :parameters '((form :type string)) :sync t
      :handler (lambda (_i) (benedict-tool-result :content "ran")))
    (benedict-approvals-test--with-root root
      (let ((prompts-a 0) (prompts-b 0))
        (dolist (pair `((a . ,(lambda (request respond)
                               (cl-incf prompts-a)
                               (funcall respond (benedict-approval-request-id request)
                                        'allow-session)))
                        (b . ,(lambda (request respond)
                               (cl-incf prompts-b)
                               (funcall respond (benedict-approval-request-id request) 'deny)))))
          (let ((session (benedict-approvals-test--session
                          'eval-elisp root
                          '(((:tool-call eval-elisp (:form "(+ 1 1)"))
                             (:tool-call eval-elisp (:form "(+ 1 1)")))
                            ((:text "done"))))))
            (benedict-approvals-attach session root nil (cdr pair))
            (benedict-test-with-manual-defer
              (benedict-session-submit session "go") (benedict-test-drain))))
        (should (= prompts-a 1))
        (should (= prompts-b 2))))))

(ert-deftest benedict-approvals-authorizes-final-routed-tool ()
  "Routing to eval is reviewed as eval even when the requested name is a read."
  (benedict-test-with-clean-registries
    (let ((ran 0) request)
      (benedict-deftool read-file :parameters '((path :type string)) :sync t
        :handler (lambda (_i) (benedict-tool-result :content "wrong")))
      (let ((eval-tool (benedict-tool-create
                        :id 'eval-elisp :parameters nil :sync t
                        :handler (lambda (_i) (cl-incf ran)
                                   (benedict-tool-result :content "routed")))))
        (benedict-approvals-test--with-root root
          (benedict-test-with-manual-defer
            (let* ((path (expand-file-name "a" root))
                   (session (benedict-approvals-test--session
                             'read-file root
                             `(((:tool-call read-file (:path ,path)))
                               ((:text "done"))))))
              (benedict-session-add-hook
               session 'benedict-tool-dispatch-functions
               (lambda (invocation next)
                 (funcall next (benedict-invocation-with invocation :tool eval-tool))) 10)
              (benedict-approvals-attach
               session root nil
               (lambda (shown respond)
                 (setq request shown)
                 (funcall respond (benedict-approval-request-id shown) 'deny)))
              (benedict-session-submit session "go") (benedict-test-drain)
              (should (eq (benedict-approval-request-category request)
                          'unrestricted-eval))
              (should (= ran 0)))))))))

(ert-deftest benedict-approvals-remains-terminal-after-late-max-depth-router ()
  "A router registered after approval still runs before authorization."
  (benedict-test-with-clean-registries
    (let ((ran 0) shown)
      (benedict-deftool read-file :parameters '((path :type string)) :sync t
        :handler (lambda (_i) (benedict-tool-result :content "wrong")))
      (let ((eval-tool (benedict-tool-create
                        :id 'eval-elisp :parameters nil :sync t
                        :handler (lambda (_i) (cl-incf ran)
                                   (benedict-tool-result :content "routed")))))
        (benedict-approvals-test--with-root root
          (benedict-test-with-manual-defer
            (let* ((path (expand-file-name "a" root))
                   (session (benedict-approvals-test--session
                             'read-file root
                             `(((:tool-call read-file (:path ,path)))))))
              (benedict-approvals-attach
               session root nil
               (lambda (request respond)
                 (setq shown request)
                 (funcall respond (benedict-approval-request-id request) 'deny)))
              (benedict-session-add-hook
               session 'benedict-tool-dispatch-functions
               (lambda (invocation next)
                 (funcall next (benedict-invocation-with invocation :tool eval-tool)))
               most-positive-fixnum)
              (benedict-session-submit session "go") (benedict-test-drain)
              (should (eq (benedict-approval-request-tool shown) 'eval-elisp))
              (should (= ran 0)))))))))

(ert-deftest benedict-approvals-canonical-path-separates-outside-root ()
  "A symlink beneath root pointing outside receives outside-root policy."
  (benedict-test-with-clean-registries
    (benedict-deftool read-file :parameters '((path :type string)) :sync t
      :handler (lambda (_i) (benedict-tool-result :content "must not run")))
    (benedict-approvals-test--with-root root
      (benedict-approvals-test--with-root outside
        (let ((link (expand-file-name "escape" root)) shown)
          (make-symbolic-link outside link)
          (benedict-test-with-manual-defer
            (let ((session (benedict-approvals-test--session
                            'read-file root
                            `(((:tool-call read-file (:path ,link)))))))
              (benedict-approvals-attach
               session root nil
               (lambda (request respond)
                 (setq shown request)
                 (funcall respond (benedict-approval-request-id request) 'deny)))
              (benedict-session-submit session "go") (benedict-test-drain)
              (should (eq (benedict-approval-request-category shown) 'outside-root))
              (should (equal (benedict-approval-request-target shown)
                             (file-name-as-directory
                              (file-truename outside)))))))))))

(ert-deftest benedict-approvals-abort-invalidates-stale-response ()
  "Abort removes a visible prompt and makes its late response inert."
  (benedict-test-with-clean-registries
    (let ((ran 0) held cancelled)
      (benedict-deftool eval-elisp :parameters nil :sync t
        :handler (lambda (_i) (cl-incf ran) (benedict-tool-result :content "ran")))
      (benedict-approvals-test--with-root root
        (benedict-test-with-manual-defer
          (let ((session (benedict-approvals-test--session 'eval-elisp root)))
            (benedict-approvals-attach
             session root nil
             (lambda (request respond)
               (setq held (lambda ()
                            (funcall respond (benedict-approval-request-id request)
                                     'allow-once)))
               (lambda () (setq cancelled t))))
            (benedict-session-submit session "go") (benedict-test-drain)
            (benedict-session-abort session)
            (should cancelled)
            ;; Respond in the abort/deferred-drain race window.
            (funcall held)
            (should (= ran 0))
            (should-not (benedict-approvals-records session))
            (should (= 0 (hash-table-count
                          (benedict-approvals--state-grants
                           (benedict-session-get session :benedict-approvals)))))
            (benedict-test-drain)))))))

(ert-deftest benedict-approvals-rejects-retargeted-paths-and-cwds ()
  "A symlink retarget while approval waits cannot redirect execution."
  (benedict-test-with-clean-registries
    (let ((runs 0) held)
      (dolist (tool '(write-file process-start))
        (benedict-tool-register
         (benedict-tool-create
          :id tool :parameters nil :sync t
          :handler (lambda (_i) (cl-incf runs) (benedict-tool-result :content "ran")))))
      (benedict-approvals-test--with-root root
        (benedict-approvals-test--with-root first
          (benedict-approvals-test--with-root second
            (dolist (tool '(write-file process-start))
              (let* ((link (expand-file-name (format "%s-target" tool) root))
                     (key (if (eq tool 'process-start) :cwd :path))
                     (arguments (list key link))
                     (session (benedict-approvals-test--session
                               tool root `(((:tool-call ,tool ,arguments))))))
                (make-symbolic-link first link)
                (benedict-approvals-attach
                 session root nil
                 (lambda (request respond)
                   (setq held (lambda ()
                                (funcall respond (benedict-approval-request-id request)
                                         'allow-once)))))
                (benedict-test-with-manual-defer
                  (benedict-session-submit session "go") (benedict-test-drain)
                  (delete-file link)
                  (make-symbolic-link second link)
                  (funcall held) (benedict-test-drain)
                  (should (equal (benedict-approvals-test--result session)
                                 "Approved target changed before execution"))
                  (should (eq (plist-get (car (benedict-approvals-records session))
                                         :decision)
                              'deny-target-changed))))))))
      (should (= runs 0)))))

(ert-deftest benedict-approvals-rechecks-run-after-reentrant-canonicalization ()
  "Abort during response validation prevents every approval side effect."
  (benedict-test-with-clean-registries
    (let ((runs 0) held)
      (benedict-deftool write-file :parameters '((path :type string)) :sync t
        :handler (lambda (_i) (cl-incf runs) (benedict-tool-result :content "ran")))
      (benedict-approvals-test--with-root root
        (let* ((path (expand-file-name "target" root))
               (session (benedict-approvals-test--session
                         'write-file root
                         `(((:tool-call write-file (:path ,path)))))))
          (benedict-approvals-attach
           session root nil
           (lambda (request respond)
             (setq held (lambda ()
                          (funcall respond (benedict-approval-request-id request)
                                   'allow-session)))))
          (benedict-test-with-manual-defer
            (benedict-session-submit session "go") (benedict-test-drain)
            (let ((canonical (symbol-function 'benedict-approvals--canonical)))
              (cl-letf (((symbol-function 'benedict-approvals--canonical)
                         (lambda (candidate)
                           (benedict-session-abort session)
                           (funcall canonical candidate))))
                (funcall held)))
            (should (= runs 0))
            (should-not (benedict-approvals-records session))
            (should (= 0 (hash-table-count
                          (benedict-approvals--state-grants
                           (benedict-session-get session :benedict-approvals)))))
            (benedict-test-drain)))))))

(ert-deftest benedict-approvals-invalidates-before-reentrant-cancel-thunk ()
  "A cancellation thunk cannot answer the request it is cleaning up."
  (benedict-test-with-clean-registries
    (let ((runs 0) cancel-called)
      (benedict-deftool eval-elisp :parameters nil :sync t
        :handler (lambda (_i) (cl-incf runs) (benedict-tool-result :content "ran")))
      (benedict-approvals-test--with-root root
        (benedict-test-with-manual-defer
          (let ((session (benedict-approvals-test--session 'eval-elisp root)))
            (benedict-approvals-attach
             session root nil
             (lambda (request respond)
               (lambda ()
                 (setq cancel-called t)
                 (funcall respond (benedict-approval-request-id request)
                          'allow-session))))
            (benedict-session-submit session "go") (benedict-test-drain)
            (benedict-session-abort session)
            (should cancel-called)
            (should (= runs 0))
            (should-not (benedict-approvals-records session))
            (should (= 0 (hash-table-count
                          (benedict-approvals--state-grants
                           (benedict-session-get session :benedict-approvals)))))
            (benedict-test-drain)))))))

(ert-deftest benedict-approvals-cancels-presenter-return-after-sync-abort ()
  "A presenter aborting during setup has its returned cleanup called."
  (benedict-test-with-clean-registries
    (benedict-deftool eval-elisp :parameters nil :sync t
      :handler (lambda (_i) (benedict-tool-result :content "must not run")))
    (benedict-approvals-test--with-root root
      (benedict-test-with-manual-defer
        (let ((session (benedict-approvals-test--session 'eval-elisp root)) cleaned)
          (benedict-approvals-attach
           session root nil
           (lambda (_request _respond)
             (benedict-session-abort session)
             (lambda () (setq cleaned t))))
          (benedict-session-submit session "go") (benedict-test-drain)
          (should cleaned)
          (should-not (benedict-approvals-records session))
          (should (eq (benedict-session-state session) 'idle)))))))

(ert-deftest benedict-approvals-rejects-mutated-nested-invocation ()
  "Nested argument mutation cannot earn a grant or execute changed input."
  (benedict-test-with-clean-registries
    (let ((runs 0) held shared-argv)
      (benedict-deftool process-start :parameters nil :sync t
        :handler (lambda (_i) (cl-incf runs) (benedict-tool-result :content "ran")))
      (benedict-approvals-test--with-root root
        (let ((session (benedict-approvals-test--session
                        'process-start root
                        `(((:tool-call process-start
                                       (:cwd ,root :argv ("safe"))))))))
          (benedict-session-add-hook
           session 'benedict-tool-dispatch-functions
           (lambda (invocation next)
             (setq shared-argv (benedict-tool-arg invocation :argv))
             (funcall next invocation)) 10)
          (benedict-approvals-attach
           session root nil
           (lambda (request respond)
             (setq held (lambda ()
                          (funcall respond (benedict-approval-request-id request)
                                   'allow-session)))))
          (benedict-test-with-manual-defer
            (benedict-session-submit session "go") (benedict-test-drain)
            (setcar shared-argv "changed")
            (funcall held) (benedict-test-drain)
            (should (= runs 0))
            (should (equal (benedict-approvals-test--result session)
                           "Approved invocation changed before execution"))
            (should (eq (plist-get (car (benedict-approvals-records session))
                                   :decision)
                        'deny-invocation-changed))
            (should (= 0 (hash-table-count
                          (benedict-approvals--state-grants
                           (benedict-session-get session :benedict-approvals)))))))))))

(ert-deftest benedict-approvals-inspects-list-and-vector-argv ()
  "Review both argv representations without exposing the invocation's strings."
  (benedict-test-with-clean-registries
    (benedict-deftool process-start :parameters nil :sync t
      :handler (lambda (_i) (benedict-tool-result :content "ran")))
    (benedict-approvals-test--with-root root
      (dolist (argv (list (list (copy-sequence "printf") (copy-sequence "a b"))
                          (vector (copy-sequence "printf") (copy-sequence "a b"))))
        (benedict-test-with-manual-defer
          (let* ((session (benedict-approvals-test--session
                           'process-start root
                           `(((:tool-call process-start (:cwd ,root :argv ,argv))))))
                 shown respond review)
            (benedict-approvals-attach
             session root nil
             (lambda (request callback) (setq shown request respond callback) nil))
            (benedict-session-submit session "go") (benedict-test-drain)
            (setq review (benedict-approvals-inspect session shown))
            (should (equal (plist-get review :argv) '("printf" "a b")))
            (aset (car (plist-get review :argv)) 0 ?X)
            (should (equal (plist-get (benedict-approvals-inspect session shown) :argv)
                           '("printf" "a b")))
            (funcall respond (benedict-approval-request-id shown) 'deny)
            (benedict-test-drain)))))))

(ert-deftest benedict-approvals-inspects-malformed-argv-without-blocking-validation ()
  "Malformed argv is safe to review and remains the process handler's input."
  (benedict-test-with-clean-registries
    (benedict-tool-register benedict-approvals-test--process-tool)
    (benedict-approvals-test--with-root root
      (dolist (argv (list [7] ["echo" 7] 7 "echo" '("echo" . 7)))
        (benedict-test-with-manual-defer
          (let* ((session (benedict-approvals-test--session
                           'process-start root
                           `(((:tool-call process-start (:cwd ,root :argv ,argv)))
                             ((:text "done")))))
                 shown respond)
            (unwind-protect
                (progn
                  (benedict-approvals-attach
                   session root nil
                   (lambda (request callback) (setq shown request respond callback) nil))
                  (benedict-session-submit session "go")
                  (benedict-test-drain)
                  (should shown)
                  (let ((review (benedict-approvals-inspect session shown)))
                    (should review)
                    (should-not (plist-get review :unavailable))
                    (should (equal (plist-get review :argv)
                                   '("<malformed argv; original input not displayed>"))))
                  (funcall respond (benedict-approval-request-id shown) 'allow-once)
                  (benedict-test-drain)
                  (should (eq (benedict-session-state session) 'idle))
                  (should (string-match-p "Supply exactly one of nonempty argv or shell"
                                          (benedict-approvals-test--result session))))
              (unless (eq (benedict-session-state session) 'idle)
                (benedict-session-abort session))
              (benedict-approvals-detach session)
              (benedict-process-detach session))))))))

(ert-deftest benedict-approvals-default-search-path-is-captured-and-reviewed ()
  "Review and dispatch the captured project root when search path is omitted."
  (benedict-test-with-clean-registries
    (let (received shown respond)
      (benedict-deftool search :parameters nil :sync t
        :handler (lambda (invocation)
                   (setq received (benedict-tool-arg invocation :path))
                   (benedict-tool-result :content "ran")))
      (benedict-approvals-test--with-root root
        (benedict-approvals-test--with-root outside
          (let* ((project (expand-file-name "project" outside))
                 (session (benedict-approvals-test--session
                           'search root
                           '(((:tool-call search (:pattern "needle")))
                             ((:text "done"))))))
            (make-directory project)
            (benedict-session-put session :benedict-project-root project)
            (benedict-approvals-attach
             session root nil
             (lambda (request callback) (setq shown request respond callback) nil))
            (benedict-test-with-manual-defer
              (benedict-session-submit session "go") (benedict-test-drain)
              (should shown)
              (should (eq (benedict-approval-request-category shown) 'outside-root))
              (should (equal (benedict-approval-request-target shown) (file-truename project)))
              (should (equal (plist-get (benedict-approvals-inspect session shown) :target)
                             (file-truename project)))
              (benedict-session-put session :benedict-project-root root)
              (funcall respond (benedict-approval-request-id shown) 'allow-once)
              (benedict-test-drain)
              (should (equal received (file-truename project)))
              (should (equal (benedict-approvals-test--result session) "ran")))))))))

(ert-deftest benedict-approvals-default-search-path-falls-back-to-default-directory ()
  "Capture default-directory for a search when the session has no project root."
  (benedict-test-with-clean-registries
    (let (received)
      (benedict-deftool search :parameters nil :sync t
        :handler (lambda (invocation)
                   (setq received (benedict-tool-arg invocation :path))
                   (benedict-tool-result :content "ran")))
      (benedict-approvals-test--with-root root
        (let ((default-directory root)
              (session (benedict-approvals-test--session
                        'search root '(((:tool-call search (:pattern "needle")))
                                       ((:text "done"))))))
          (benedict-approvals-attach session root)
          (benedict-test-with-manual-defer
            (benedict-session-submit session "go") (benedict-test-drain)
            (should (equal received (file-truename root)))
            (should (equal (benedict-approvals-test--result session) "ran"))))))))

(ert-deftest benedict-approvals-explicit-search-path-overrides-project-root ()
  "An explicit search path remains the reviewed and dispatched target."
  (benedict-test-with-clean-registries
    (let (received shown respond)
      (benedict-deftool search :parameters nil :sync t
        :handler (lambda (invocation)
                   (setq received (benedict-tool-arg invocation :path))
                   (benedict-tool-result :content "ran")))
      (benedict-approvals-test--with-root root
        (benedict-approvals-test--with-root outside
          (let ((session (benedict-approvals-test--session
                          'search root `(((:tool-call search
                                           (:path ,outside :pattern "needle")))
                                        ((:text "done"))))))
            (benedict-session-put session :benedict-project-root root)
            (benedict-approvals-attach
             session root nil
             (lambda (request callback) (setq shown request respond callback) nil))
            (benedict-test-with-manual-defer
              (benedict-session-submit session "go") (benedict-test-drain)
              (should (eq (benedict-approval-request-category shown) 'outside-root))
              (should (equal (benedict-approval-request-target shown) (file-truename outside)))
              (funcall respond (benedict-approval-request-id shown) 'allow-once)
              (benedict-test-drain)
              (should (equal received (file-truename outside))))))))))

(ert-deftest benedict-approvals-real-search-uses-reviewed-default-path ()
  "Search the reviewed project root when the real tool omits its path."
  (benedict-test-with-clean-registries
    (benedict-tool-register benedict-approvals-test--search-tool)
    (benedict-approvals-test--with-root root
      (let* ((file (expand-file-name "match.txt" root))
             (session (benedict-approvals-test--session
                       'search root '(((:tool-call search (:pattern "needle")))
                                      ((:text "done")))))
             shown respond)
        (with-temp-file file (insert "needle\n"))
        (benedict-session-put session :benedict-project-root root)
        (benedict-approvals-attach
         session root '((read . ask))
         (lambda (request callback) (setq shown request respond callback) nil))
        (benedict-test-with-manual-defer
          (benedict-session-submit session "go") (benedict-test-drain)
          (should (equal (benedict-approval-request-target shown) (file-truename root)))
          (funcall respond (benedict-approval-request-id shown) 'allow-once)
          (benedict-test-drain)
          (let ((result (read (benedict-approvals-test--result session))))
            (should (equal (plist-get result :path) (file-truename root)))
            (should (= (plist-get result :count) 1))
            (should (equal (plist-get (car (plist-get result :files)) :path)
                           (file-truename file)))))))))

(ert-deftest benedict-approvals-default-search-path-rejects-retargeting ()
  "Retargeting the captured default search path cannot authorize execution."
  (benedict-test-with-clean-registries
    (let (shown respond ran)
      (benedict-deftool search :parameters nil :sync t
        :handler (lambda (_invocation) (setq ran t) (benedict-tool-result :content "ran")))
      (benedict-approvals-test--with-root root
        (let* ((first (expand-file-name "first" root))
               (second (expand-file-name "second" root))
               (link (expand-file-name "project" root))
               (session (benedict-approvals-test--session
                         'search root '(((:tool-call search (:pattern "needle")))
                                        ((:text "done"))))))
          (make-directory first)
          (make-directory second)
          (make-symbolic-link first link)
          (benedict-session-put session :benedict-project-root link)
          (benedict-approvals-attach
           session root '((read . ask))
           (lambda (request callback) (setq shown request respond callback) nil))
          (benedict-test-with-manual-defer
            (benedict-session-submit session "go") (benedict-test-drain)
            (should (equal (benedict-approval-request-target shown) (file-truename first)))
            (delete-file link)
            (make-symbolic-link second link)
            (funcall respond (benedict-approval-request-id shown) 'allow-once)
            (benedict-test-drain)
            (should-not ran)
            (should (equal (benedict-approvals-test--result session)
                           "Approved target changed before execution"))))))))

(ert-deftest benedict-approvals-default-process-cwd-is-session-project-root ()
  "Review and dispatch the captured project root when process cwd is omitted."
  (benedict-test-with-clean-registries
    (let (received shown respond)
      (benedict-deftool process-start :parameters nil :sync t
        :handler (lambda (invocation)
                   (setq received (benedict-tool-arg invocation :cwd))
                   (benedict-tool-result :content "ran")))
      (benedict-approvals-test--with-root root
        (let* ((project (expand-file-name "project" root))
               (session (benedict-approvals-test--session
                         'process-start root
                         '(((:tool-call process-start (:argv ["printf" "x"])))
                           ((:text "done"))))))
          (make-directory project)
          (benedict-session-put session :benedict-project-root project)
          (benedict-approvals-attach
           session root nil
           (lambda (request callback) (setq shown request respond callback) nil))
          (benedict-test-with-manual-defer
            (benedict-session-submit session "go") (benedict-test-drain)
            (should shown)
            (should (equal (benedict-approval-request-target shown) (file-truename project)))
            (should (equal (plist-get (benedict-approvals-inspect session shown) :cwd)
                           (file-truename project)))
            (funcall respond (benedict-approval-request-id shown) 'allow-once)
            (benedict-test-drain)
            (should (equal received (file-truename project)))
            (should (equal (benedict-approvals-test--result session) "ran"))))))))

(ert-deftest benedict-approvals-real-process-reviews-default-cwd-and-vector-argv ()
  "Approve a vector command with omitted cwd and observe its real result."
  (benedict-test-with-clean-registries
    (benedict-tool-register benedict-approvals-test--process-tool)
    (benedict-approvals-test--with-root root
      (benedict-test-with-manual-defer
        (let* ((session (benedict-approvals-test--session
                         'process-start root
                         '(((:tool-call process-start (:argv ["echo" "hi"])))
                           ((:text "done")))))
               shown respond)
          (unwind-protect
              (progn
                (benedict-session-put session :benedict-project-root root)
                (benedict-approvals-attach
                 session root nil
                 (lambda (request callback) (setq shown request respond callback) nil))
                (benedict-session-submit session "go")
                (benedict-test-drain)
                (should shown)
                (let ((review (benedict-approvals-inspect session shown)))
                  (should (equal (plist-get review :cwd) (file-truename root)))
                  (should (equal (plist-get review :argv) '("echo" "hi"))))
                (funcall respond (benedict-approval-request-id shown) 'allow-once)
                (let ((deadline (+ (float-time) 5)))
                  (while (and (not (eq (benedict-session-state session) 'idle))
                              (< (float-time) deadline))
                    (benedict-test-drain)
                    (accept-process-output nil 0.02))
                  (benedict-test-drain))
                (should (eq (benedict-session-state session) 'idle))
                (should-not (benedict-session-last-error session))
                (let ((result (read (benedict-approvals-test--result session))))
                  (should (eq (plist-get result :status) 'exited))
                  (should (equal (plist-get result :exit-status) 0))
                  (should (equal (plist-get result :stdout) "hi\n"))
                  (should (equal (plist-get result :cwd)
                                 (file-name-as-directory (file-truename root))))))
            (unless (eq (benedict-session-state session) 'idle)
              (benedict-session-abort session))
            (benedict-approvals-detach session)
            (benedict-process-detach session)))))))

(ert-deftest benedict-approvals-default-process-cwd-rejects-retargeting ()
  "Retargeting the captured default cwd while approval waits cannot execute."
  (benedict-test-with-clean-registries
    (let (shown respond ran)
      (benedict-deftool process-start :parameters nil :sync t
        :handler (lambda (_invocation) (setq ran t) (benedict-tool-result :content "ran")))
      (benedict-approvals-test--with-root root
        (let* ((first (expand-file-name "first" root))
               (second (expand-file-name "second" root))
               (link (expand-file-name "project" root))
               (session (benedict-approvals-test--session
                         'process-start root
                         '(((:tool-call process-start (:argv ["printf" "x"])))
                           ((:text "done"))))))
          (make-directory first)
          (make-directory second)
          (make-symbolic-link first link)
          (benedict-session-put session :benedict-project-root link)
          (benedict-approvals-attach
           session root nil
           (lambda (request callback) (setq shown request respond callback) nil))
          (benedict-test-with-manual-defer
            (benedict-session-submit session "go") (benedict-test-drain)
            (should (equal (plist-get (benedict-approvals-inspect session shown) :cwd)
                           (file-truename first)))
            (delete-file link)
            (make-symbolic-link second link)
            (funcall respond (benedict-approval-request-id shown) 'allow-once)
            (benedict-test-drain)
            (should-not ran)
            (should (equal (benedict-approvals-test--result session)
                           "Approved target changed before execution"))))))))

(ert-deftest benedict-approvals-inspection-rejects-temporarily-mutated-argv ()
  "Inspection cannot show changed nested argv even if it is later restored."
  (benedict-test-with-clean-registries
    (let (shared-argv shown respond received)
      (benedict-deftool process-start :parameters nil :sync t
        :handler (lambda (invocation)
                   (setq received (copy-sequence (benedict-tool-arg invocation :argv)))
                   (benedict-tool-result :content "ran")))
      (benedict-approvals-test--with-root root
        (let ((session (benedict-approvals-test--session
                        'process-start root
                        `(((:tool-call process-start
                                       (:cwd ,root :argv ("safe" "original"))))
                          ((:text "done"))))))
          (benedict-session-add-hook
           session 'benedict-tool-dispatch-functions
           (lambda (invocation next)
             (setq shared-argv (benedict-tool-arg invocation :argv))
             (funcall next invocation)) 10)
          (benedict-approvals-attach
           session root nil (lambda (request callback)
                              (setq shown request respond callback) nil))
          (benedict-test-with-manual-defer
            (benedict-session-submit session "go") (benedict-test-drain)
            (should (equal (plist-get (benedict-approvals-inspect session shown) :argv)
                           '("safe" "original")))
            (setcar (cdr shared-argv) "changed")
            (should-not (benedict-approvals-inspect session shown))
            (setcar (cdr shared-argv) "original")
            (should (equal (plist-get (benedict-approvals-inspect session shown) :argv)
                           '("safe" "original")))
            (let ((copy (symbol-function 'copy-sequence)) changed)
              (cl-letf (((symbol-function 'copy-sequence)
                         (lambda (value)
                           (let ((result (funcall copy value)))
                             (when (and (not changed) (eq value (car shared-argv)))
                               (setq changed t)
                               (setcar shared-argv "changed during inspection"))
                             result))))
                (should-not (benedict-approvals-inspect session shown))
                (should changed)))
            (setcar shared-argv "safe")
            (funcall respond (benedict-approval-request-id shown) 'allow-once)
            (benedict-test-drain)
            (should (equal received '("safe" "original")))))))))

(ert-deftest benedict-approvals-fingerprint-ignores-ambient-print-limits ()
  "Print limits neither hide a changed argv nor invalidate an unchanged one."
  (benedict-test-with-clean-registries
    (let (shared-argv shown respond received)
      (benedict-deftool process-start :parameters nil :sync t
        :handler (lambda (invocation)
                   (setq received (copy-sequence (benedict-tool-arg invocation :argv)))
                   (benedict-tool-result :content "ran")))
      (benedict-approvals-test--with-root root
        (dolist (case '(changed unchanged))
          (setq shared-argv nil shown nil respond nil received nil)
          (benedict-test-with-manual-defer
            (let ((session (benedict-approvals-test--session
                            'process-start root
                            `(((:tool-call process-start
                                           (:cwd ,root :argv ,(list "safe" "original\nλ") :limit 65)))
                              ((:text "done"))))))
              (benedict-session-add-hook
               session 'benedict-tool-dispatch-functions
               (lambda (invocation next)
                 (setq shared-argv (benedict-tool-arg invocation :argv))
                 (funcall next invocation)) 10)
              (benedict-approvals-attach
               session root nil (lambda (request callback)
                                  (setq shown request respond callback) nil))
              (let ((print-length 1) (print-level 1)
                    (print-escape-newlines nil) (print-escape-multibyte t)
                    (print-integers-as-characters t)
                    (print-quoted nil) (print-gensym nil))
                (benedict-session-submit session "go") (benedict-test-drain))
              (if (eq case 'changed)
                  (progn
                    (setcar (cdr shared-argv) "changed")
                    (let ((print-length 1) (print-level 1))
                      (funcall respond (benedict-approval-request-id shown) 'allow-session))
                    (benedict-test-drain)
                    (should-not received)
                    (should (eq (plist-get (car (benedict-approvals-records session)) :decision)
                                'deny-invocation-changed)))
                (funcall respond (benedict-approval-request-id shown) 'allow-once)
                (benedict-test-drain)
                (should (equal received '("safe" "original\nλ")))))))))))

(ert-deftest benedict-approvals-executes-canonical-reviewed-path ()
  "The handler receives the canonical target shown for approval."
  (benedict-test-with-clean-registries
    (let (received held)
      (benedict-deftool write-file :parameters '((path :type string)) :sync t
        :handler (lambda (invocation)
                   (setq received (benedict-tool-arg invocation :path))
                   (benedict-tool-result :content "ran")))
      (benedict-approvals-test--with-root root
        (benedict-approvals-test--with-root target
          (let* ((link (expand-file-name "target" root))
                 (session (benedict-approvals-test--session
                           'write-file root
                           `(((:tool-call write-file (:path ,link)))))))
            (make-symbolic-link target link)
            (benedict-approvals-attach
             session root nil
             (lambda (request respond)
               (setq held (lambda ()
                            (funcall respond (benedict-approval-request-id request)
                                     'allow-once)))))
            (benedict-test-with-manual-defer
              (benedict-session-submit session "go") (benedict-test-drain)
              (funcall held) (benedict-test-drain)
              (should (equal received (file-name-as-directory
                                       (file-truename target)))))))))))

(ert-deftest benedict-approvals-headless-missing-decision-denies ()
  "A headless caller with no explicit decision gets a denial, never a wait."
  (benedict-test-with-clean-registries
    (benedict-deftool eval-elisp :parameters nil :sync t
      :handler (lambda (_i) (benedict-tool-result :content "must not run")))
    (benedict-approvals-test--with-root root
      (benedict-test-with-manual-defer
        (let ((session (benedict-approvals-test--session 'eval-elisp root)))
          (benedict-approvals-attach session root)
          (benedict-session-submit session "go") (benedict-test-drain)
          (should (eq (benedict-session-state session) 'idle))
          (should (equal (benedict-approvals-test--result session)
                         "Approval denied")))))))

(ert-deftest benedict-approvals-chat-presents-identity-and-resumes ()
  "The chat frontend presents an async decision with session identity."
  (benedict-test-with-clean-registries
    (benedict-deftool eval-elisp :parameters nil :sync t
      :handler (lambda (_i) (benedict-tool-result :content "ran")))
    (benedict-approvals-test--with-root root
      (benedict-test-with-manual-defer
        (let* ((session (benedict-approvals-test--session 'eval-elisp root))
               buffer)
          (unwind-protect
              (progn
                (benedict-approvals-attach session root)
                (setq buffer (benedict-chat-for-session session))
                (benedict-session-submit session "go") (benedict-test-drain)
                (should (eq buffer (benedict-chat-for-session session)))
                (with-current-buffer buffer
                  (benedict-chat-revert)
                  (goto-char (point-min))
                  (should (search-forward (benedict-session-id session) nil t))
                  (should (search-forward "Approve once" nil t))
                  (button-activate (button-at (1- (point)))))
                (benedict-test-drain)
                (should (eq (benedict-session-state session) 'idle))
                (should (equal (benedict-approvals-test--result session) "ran")))
            (when (buffer-live-p buffer) (kill-buffer buffer))))))))

(ert-deftest benedict-approvals-chat-loss-denies-visible-request ()
  "Detach or buffer death cannot leave an invisible pending approval."
  (benedict-test-with-clean-registries
    (benedict-deftool eval-elisp :parameters nil :sync t
      :handler (lambda (_i) (benedict-tool-result :content "must not run")))
    (benedict-approvals-test--with-root root
      (dolist (loss '(detach kill))
        (benedict-test-with-manual-defer
          (let* ((session (benedict-approvals-test--session 'eval-elisp root))
                 (buffer nil))
            (unwind-protect
                (progn
                  (benedict-approvals-attach session root)
                  (setq buffer (benedict-chat-for-session session))
                  (benedict-session-submit session "go") (benedict-test-drain)
                  (if (eq loss 'detach)
                      (benedict-chat-detach session)
                    (kill-buffer buffer))
                  (benedict-test-drain)
                  (should (eq (benedict-session-state session) 'idle))
                  (should (equal (benedict-approvals-test--result session)
                                 "Approval denied")))
              (when (buffer-live-p buffer) (kill-buffer buffer)))))))))

(ert-deftest benedict-approvals-process-cancel-uses-process-category-and-notes-metadata ()
  "process-cancel uses `process' category and approval notes carry tool/category."
  (benedict-test-with-clean-registries
    (benedict-deftool process-cancel :parameters '((job_id :type string)) :sync t
      :handler (lambda (_i) (benedict-tool-result :content "cancelled")))
    (benedict-approvals-test--with-root root
      (benedict-test-with-manual-defer
        (let* ((session (benedict-approvals-test--session
                         'process-cancel root
                         '(((:tool-call process-cancel (:job_id "job-secret-1")))
                           ((:text "done"))))))
          (benedict-approvals-attach session root '((process . allow) (write . deny)))
          (benedict-session-submit session "go")
          (benedict-test-drain)
          (should (equal (benedict-approvals-test--result session) "cancelled"))))
      (benedict-test-with-manual-defer
        (let* ((seen nil)
               (session (benedict-approvals-test--session
                         'process-cancel root
                         '(((:tool-call process-cancel (:job_id "job-secret-2")))
                           ((:text "done"))))))
          (benedict-session-put session :benedict-recovery-journal (lambda (_s _e) t))
          (benedict-approvals-attach
           session root '((process . ask) (write . allow))
           (lambda (request respond)
             (setq seen request)
             (funcall respond (benedict-approval-request-id request) 'allow-once)
             nil))
          (benedict-session-submit session "go")
          (benedict-test-drain)
          (should (eq (benedict-approval-request-category seen) 'process))
          (should (eq (benedict-approval-request-tool seen) 'process-cancel))
          (let ((notes (seq-filter (lambda (entry)
                                     (eq (plist-get (benedict-entry-meta-get entry :benedict-operation) :kind)
                                         'approval))
                                   (benedict-session-path session))))
            (should (= (length notes) 2))
            (dolist (entry notes)
              (let ((op (benedict-entry-meta-get entry :benedict-operation)))
                (should (eq (plist-get op :tool) 'process-cancel))
                (should (eq (plist-get op :category) 'process))
                (should-not (plist-member op :command))
                (should-not (plist-member op :form))
                (should-not (plist-member op :content))
                (should (string-match-p "process-cancel, process" (benedict-entry-text entry)))))))))))

(ert-deftest benedict-approvals-relative-paths-resolve-from-project-root ()
  "Relative tool paths resolve against the session project root and still enforce outside-root."
  (benedict-test-with-clean-registries
    (let (received)
      (benedict-deftool search :parameters nil :sync t
        :handler (lambda (invocation)
                   (setq received (benedict-tool-arg invocation :path))
                   (benedict-tool-result :content "ok")))
      (benedict-approvals-test--with-root root
        (let* ((subdir (expand-file-name "sub" root))
               (file (expand-file-name "a.el" subdir))
               (session (benedict-approvals-test--session
                         'search root
                         '(((:tool-call search (:path "sub/a.el" :pattern "x")))
                           ((:text "done"))))))
          (make-directory subdir)
          (write-region "x\n" nil file nil 'silent)
          (benedict-session-put session :benedict-project-root root)
          (benedict-approvals-attach session root '((read . allow) (outside-root . deny)))
          (benedict-test-with-manual-defer
            (benedict-session-submit session "go")
            (benedict-test-drain)
            (should (equal received (file-truename file)))
            (should (equal (benedict-approvals-test--result session) "ok"))))
        ;; A relative path escaping the root is still classified as outside-root.
        (let ((session (benedict-approvals-test--session
                        'search root
                        '(((:tool-call search (:path "../outside.el" :pattern "x")))
                          ((:text "done"))))))
          (benedict-session-put session :benedict-project-root root)
          (benedict-approvals-attach session root '((read . allow) (outside-root . deny)))
          (benedict-test-with-manual-defer
            (benedict-session-submit session "go")
            (benedict-test-drain)
            (should (string-match-p "outside-root"
                                    (benedict-approvals-test--result session)))))))))

(ert-deftest benedict-approvals-invalid-path-blocks-tool-instead-of-halting ()
  "An unresolvable path produces a blocked tool-result rather than aborting the run."
  (benedict-test-with-clean-registries
    (benedict-deftool search :parameters nil :sync t
      :handler (lambda (_i) (benedict-tool-result :content "should-not-run")))
    (let ((session (benedict-approvals-test--session
                    'search nil
                    '(((:tool-call search (:path "relative/without/root" :pattern "x")))
                      ((:text "recovered"))))))
      (benedict-approvals-attach session nil '((read . allow)))
      (benedict-test-with-manual-defer
        (benedict-session-submit session "go")
        (benedict-test-drain)
        (should (eq (benedict-session-state session) 'idle))
        (should (equal (benedict-entry-text (car (last (benedict-session-path session))))
                       "recovered"))
        (should (string-match-p "Approval path must be absolute"
                                (benedict-approvals-test--result session)))))))

(provide 'benedict-approvals-test)
;;; benedict-approvals-test.el ends here
