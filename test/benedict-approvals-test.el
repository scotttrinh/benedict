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
            (benedict-session-abort session) (benedict-test-drain)
            (should cancelled)
            (funcall held) (benedict-test-drain)
            (should (= ran 0))
            (should-not (benedict-approvals-records session))))))))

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
                (with-current-buffer buffer
                  (goto-char (point-min))
                  (should (search-forward (benedict-session-id session) nil t))
                  (should (search-forward "Approve once" nil t))
                  (button-activate (button-at (1- (point)))))
                (benedict-test-drain)
                (should (eq (benedict-session-state session) 'idle))
                (should (equal (benedict-approvals-test--result session) "ran")))
            (when (buffer-live-p buffer) (kill-buffer buffer))))))))

(provide 'benedict-approvals-test)
;;; benedict-approvals-test.el ends here
