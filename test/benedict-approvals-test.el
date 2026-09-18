;;; benedict-approvals-test.el --- Approval policy behavior  -*- lexical-binding: t; -*-

;;; Commentary:
;; Exercise policy through real dispatch, concentrating on authorization
;; boundaries rather than private representation.

;;; Code:

(require 'ert)
(require 'test-helper)
(require 'benedict-approvals)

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

(provide 'benedict-approvals-test)
;;; benedict-approvals-test.el ends here
