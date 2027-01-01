;;; benedict-approval-review-test.el --- Private approval reviews  -*- lexical-binding: t; -*-

;;; Commentary:
;; Integration checks for trusted, ephemeral review at the dispatch boundary.

;;; Code:
(require 'test-helper)
(require 'benedict-files)
(require 'benedict-approvals)

(defconst benedict-approval-review-test--write-tool (benedict-tool-get 'write-file))
(defconst benedict-approval-review-test--edit-tool (benedict-tool-get 'edit-file))

(ert-deftest benedict-approval-review-routed-process-and-eval ()
  (benedict-test-with-clean-registries
    (dolist (case '((process-start (:cwd "/tmp" :argv ("printf" "private-marker"))
                                  :argv ("printf" "private-marker"))
                    (process-start (:cwd "/tmp" :shell "echo private-marker")
                                   :shell "echo private-marker")
                    (eval-elisp (:form "(message \"private-marker\")")
                                :form "(message \"private-marker\")")))
      (benedict-test-with-manual-defer
        (let* ((name (nth 0 case)) (args (nth 1 case))
               (tool (benedict-tool-create :id name :parameters nil :sync t
                                           :handler (lambda (_) (error "must not run"))))
               (session (benedict-test-session
                         '(((:tool-call harmless nil)) ((:text "done")))
                         :tools (list (benedict-tool-create
                                       :id 'harmless :parameters nil :sync t
                                       :handler (lambda (_) (error "wrong tool"))))))
               (benedict-log--records nil) (benedict-log--length 0)
               (benedict-log-level 'trace) (benedict-log-echo-level nil)
               request review response)
          (benedict-session-add-hook
           session 'benedict-tool-dispatch-functions
           (lambda (invocation next)
             (funcall next (benedict-invocation-with invocation :tool tool :arguments args))) 10)
          (benedict-approvals-attach
           session "/tmp" nil
           (lambda (shown respond)
             (setq request shown response respond
                   review (benedict-approvals-inspect session shown))))
          (benedict-session-submit session "go") (benedict-test-drain)
          (should (eq (plist-get review :tool) name))
          (should (equal (plist-get review (nth 2 case)) (nth 3 case)))
          (should (plist-get review :grant-scope))
          (when (eq name 'eval-elisp) (should (plist-get review :authority)))
          (when (eq name 'process-start)
            (should (equal (plist-get review :cwd) (file-truename "/tmp"))))
          (should-not (string-match-p "private-marker" (prin1-to-string request)))
          (funcall response (benedict-approval-request-id request) 'deny)
          (should-not (benedict-approvals-inspect session request))
          (benedict-test-drain)
          (should-not (string-match-p "private-marker"
                                      (prin1-to-string (benedict-approvals-records session))))
          (should-not (string-match-p "private-marker"
                                      (prin1-to-string (benedict-log-history))))
          (should-not (string-match-p "private-marker"
                                      (prin1-to-string (benedict-session-path session)))))))))

(ert-deftest benedict-approval-review-distinguishes-newline-separator-collision ()
  "Two different proposals against the same checked bytes have distinct reviews."
  (benedict-test-with-clean-registries
    (benedict-tool-register benedict-approval-review-test--write-tool)
    (benedict-test-with-manual-defer
      (let* ((root (make-temp-file "benedict-review-collision" t))
             (path (expand-file-name "file" root))
             (old "a\n+b")
             (identity (secure-hash 'sha256 old))
             (replacements '("z" "b\n+z\n+b"))
             (session (benedict-test-session
                       `(((:tool-call write-file (:path ,path :content ,(car replacements)
                                                       :expected_identity ,identity))
                          (:tool-call write-file (:path ,path :content ,(cadr replacements)
                                                       :expected_identity ,identity)))
                         ((:text "done"))) :tools '(write-file)))
             reviews)
        (unwind-protect
            (progn
              (with-temp-file path (insert old))
              (benedict-approvals-attach
               session root nil
               (lambda (request respond)
                 (push (benedict-approvals-inspect session request) reviews)
                 (funcall respond (benedict-approval-request-id request) 'deny)
                 nil))
              (benedict-session-submit session "go") (benedict-test-drain)
              (setq reviews (nreverse reviews))
              (should (= (length reviews) 2))
              (should-not (equal (plist-get (car reviews) :diff)
                                 (plist-get (cadr reviews) :diff)))
              (cl-mapc
               (lambda (review replacement removed inserted)
                 (should (equal (plist-get review :offset) 0))
                 (should (equal (plist-get review :removed) removed))
                 (should (equal (plist-get review :inserted) inserted))
                 (should (equal (concat (substring old 0 (plist-get review :offset))
                                        inserted
                                        (substring old (+ (plist-get review :offset)
                                                          (length removed))))
                                replacement))
                 (should (string-match-p (regexp-quote "\\n") (plist-get review :diff))))
               reviews replacements '("a\n+b" "a") '("z" "b\n+z"))
              (should (equal (with-temp-buffer (insert-file-contents path) (buffer-string)) old)))
          (delete-directory root t))))))

(ert-deftest benedict-approval-review-escaped-changes-round-trip ()
  "Review strings and their rendering preserve newlines and literal escapes."
  (benedict-test-with-clean-registries
    (benedict-tool-register benedict-approval-review-test--write-tool)
    (dolist (case '(("a\n" "a") ("a" "a\n") ("a\\nb" "a\nb")
                    ("a\nb" "a\\nb") ("a\"b" "a\\\"b")
                    ("abc" "abc") ("" "x\n")))
      (benedict-test-with-manual-defer
        (let* ((root (make-temp-file "benedict-review-escaping" t))
               (path (expand-file-name "file" root))
               (old (car case)) (new (cadr case))
               (identity (secure-hash 'sha256 old))
               (session (benedict-test-session
                         `(((:tool-call write-file (:path ,path :content ,new
                                                         :expected_identity ,identity))))
                         :tools '(write-file)))
               (print-length 1) (print-level 1) (print-escape-newlines nil)
               review)
          (unwind-protect
              (progn
                (with-temp-file path (insert old))
                (benedict-approvals-attach
                 session root nil
                 (lambda (request respond)
                   (setq review (benedict-approvals-inspect session request))
                   (funcall respond (benedict-approval-request-id request) 'deny)
                   nil))
                (benedict-session-submit session "go") (benedict-test-drain)
                (let* ((offset (plist-get review :offset))
                       (removed (plist-get review :removed))
                       (inserted (plist-get review :inserted))
                       (diff (plist-get review :diff)))
                  (should (equal (substring old offset (+ offset (length removed))) removed))
                  (should (equal (concat (substring old 0 offset) inserted
                                         (substring old (+ offset (length removed)))) new))
                  (dolist (entry `(("- " . ,removed) ("+ " . ,inserted)))
                    (should (string-match (concat "^" (regexp-quote (car entry)) "\\(.+\\)$") diff))
                    (let ((rendered (match-string 1 diff)))
                      (should (equal (car (read-from-string rendered)) (cdr entry)))
                      (when (string-suffix-p "\n" (cdr entry))
                        (should (string-suffix-p "\\n\"" rendered)))))))
            (delete-directory root t)))))))

(ert-deftest benedict-approval-review-file-stale-never-grants ()
  (let ((write-tool benedict-approval-review-test--write-tool))
    (benedict-test-with-clean-registries
      (benedict-tool-register write-tool)
      (let* ((root (make-temp-file "benedict-review" t))
             (path (expand-file-name "file" root))
             (marker (concat (make-string 22000 ?x) "private-proposed-marker"))
             (identity (secure-hash 'sha256 "old\n"))
             (session (benedict-test-session
                       `(((:tool-call write-file (:path ,path :content ,marker
                                                 :expected_identity ,identity)))
                         ((:text "done"))) :tools '(write-file)))
             request respond review)
        (unwind-protect
            (benedict-test-with-manual-defer
              (with-temp-file path (insert "old\n"))
              (benedict-approvals-attach
               session root nil
               (lambda (shown answer)
                 (setq request shown respond answer
                       review (benedict-approvals-inspect session shown))))
              (benedict-session-submit session "go") (benedict-test-drain)
              (should (equal (plist-get review :target) (file-truename path)))
              (should (string-match-p marker (plist-get review :diff)))
              (with-temp-file path (insert "changed\n"))
              (funcall respond (benedict-approval-request-id request) 'allow-session)
              (benedict-test-drain)
              (should (equal (with-temp-buffer (insert-file-contents path) (buffer-string))
                             "changed\n"))
              (should (eq (plist-get (car (benedict-approvals-records session)) :decision)
                          'deny-file-changed)))
          (delete-directory root t))))))

(ert-deftest benedict-approval-review-file-invalidations-cannot-grant ()
  "Each stale review denies, and a subsequent identical operation asks again."
  (benedict-test-with-clean-registries
    (benedict-tool-register benedict-approval-review-test--write-tool)
    (dolist (case '(bytes dirty missing link missing-link))
      (benedict-test-with-manual-defer
        (let* ((root (make-temp-file "benedict-review-cases" t))
               (target (expand-file-name "target" root))
               (other (expand-file-name "other" root))
               (link (expand-file-name "link" root))
               (path (if (memq case '(link missing-link)) link target))
               (expected (if (memq case '(missing missing-link)) "missing" (secure-hash 'sha256 "old\n")))
               (args `(:path ,path :content "new\n" :expected_identity ,expected))
               (session (benedict-test-session
                         `(((:tool-call write-file ,args)) ((:text "done"))
                           ((:tool-call write-file ,args)) ((:text "done")))
                         :tools '(write-file)))
               request respond review buffer (prompts 0))
          (unwind-protect
              (progn
                (unless (memq case '(missing missing-link)) (with-temp-file target (insert "old\n")))
                (with-temp-file other (insert "other\n"))
                (when (memq case '(link missing-link)) (make-symbolic-link target link))
                (benedict-approvals-attach
                 session root nil
                 (lambda (shown answer)
                   (cl-incf prompts)
                   (setq request shown respond answer
                         review (benedict-approvals-inspect session shown))))
                (benedict-session-submit session "first") (benedict-test-drain)
                (should (string-match-p "new" (plist-get review :diff)))
                (pcase case
                  ('bytes (with-temp-file target (insert "changed\n")))
                  ('missing (with-temp-file target (insert "appeared\n")))
                  ('dirty (setq buffer (find-file-noselect target))
                          (with-current-buffer buffer (goto-char (point-max)) (insert "dirty")))
                  ((or 'link 'missing-link) (delete-file link) (make-symbolic-link other link)))
                (funcall respond (benedict-approval-request-id request) 'allow-session)
                (benedict-test-drain)
                (should (eq (plist-get (car (benedict-approvals-records session)) :decision)
                            (if (memq case '(link missing-link)) 'deny-target-changed 'deny-file-changed)))
                (should (equal (with-temp-buffer (insert-file-contents other) (buffer-string)) "other\n"))
                (when buffer (with-current-buffer buffer (set-buffer-modified-p nil))
                      (kill-buffer buffer) (setq buffer nil))
                (if (memq case '(missing missing-link))
                    (when (file-exists-p target) (delete-file target))
                  (with-temp-file target (insert "old\n")))
                (when (memq case '(link missing-link)) (delete-file link) (make-symbolic-link target link))
                (benedict-session-submit session "second") (benedict-test-drain)
                (should (= prompts 2))
                (funcall respond (benedict-approval-request-id request) 'allow-once)
                (benedict-test-drain)
                (should (equal (with-temp-buffer (insert-file-contents target) (buffer-string)) "new\n")))
            (when (buffer-live-p buffer)
              (with-current-buffer buffer (set-buffer-modified-p nil)) (kill-buffer buffer))
            (delete-directory root t)))))))

(ert-deftest benedict-approval-review-file-grant-requires-success ()
  "A last execution guard cannot turn a failed write into a session grant."
  (benedict-test-with-clean-registries
    (benedict-tool-register benedict-approval-review-test--write-tool)
    (dolist (invalidate '(nil bytes link))
      (benedict-test-with-manual-defer
        (let* ((root (make-temp-file "benedict-review-guard" t))
               (path (expand-file-name "file" root))
               (other (expand-file-name "other" root))
               (link (expand-file-name "link" root))
               (args `(:path ,(if (eq invalidate 'link) link path) :content "new\n"
                             :expected_identity ,(secure-hash 'sha256 "old\n")))
               (session (benedict-test-session
                         `(((:tool-call write-file ,args)) ((:text "done"))
                           ((:tool-call write-file ,args)) ((:text "done")))
                         :tools '(write-file)))
               request respond (prompts 0) (guards 0))
          (unwind-protect
              (progn
                (with-temp-file path (insert "old\n"))
                (with-temp-file other (insert "other\n"))
                (when (eq invalidate 'link) (make-symbolic-link path link))
                (benedict-approvals-attach
                 session root nil
                 (lambda (shown answer) (cl-incf prompts) (setq request shown respond answer) nil))
                (benedict-session-submit session "first") (benedict-test-drain)
                (should (benedict-approvals-inspect session request))
                (benedict-session-add-hook
                 session 'benedict-tool-execution-guard-functions
                 (lambda (_session _invocation)
                   (cl-incf guards)
                   (when (= guards 3)
                     (pcase invalidate
                       ('bytes (with-temp-file path (insert "changed\n")))
                       ('link (delete-file link) (make-symbolic-link other link))))))
                (funcall respond (benedict-approval-request-id request) 'allow-session)
                (benedict-test-drain)
                (should (= guards 3))
                (should (equal (with-temp-buffer (insert-file-contents path) (buffer-string))
                               (pcase invalidate ('bytes "changed\n") ('link "old\n") (_ "new\n"))))
                (should (equal (with-temp-buffer (insert-file-contents other) (buffer-string)) "other\n"))
                (with-temp-file path (insert "old\n"))
                (when (eq invalidate 'link) (delete-file link) (make-symbolic-link path link))
                (when invalidate
                  (benedict-session-submit session "advance") (benedict-test-drain))
                (benedict-session-submit session "second") (benedict-test-drain)
                (should (= prompts (if invalidate 2 1)))
                (when invalidate
                  (funcall respond (benedict-approval-request-id request) 'deny)
                  (benedict-test-drain)))
            (delete-directory root t)))))))

(ert-deftest benedict-approval-review-routed-edit-deny-then-allow ()
  "Review and execute the rewritten edit, not the harmless model call."
  (benedict-test-with-clean-registries
    (benedict-deftool harmless :parameters nil :sync t
      :handler (lambda (_) (error "wrong handler")))
    (benedict-test-with-manual-defer
      (let* ((root (make-temp-file "benedict-routed-review" t))
             (path (expand-file-name "file" root))
             (args `(:path ,path :old_text "before" :new_text "private-edit-marker"
                           :expected_identity ,(secure-hash 'sha256 "before\n")))
             (session (benedict-test-session
                       '(((:tool-call harmless nil)) ((:text "done"))
                         ((:tool-call harmless nil)) ((:text "done"))) :tools '(harmless)))
             request respond review)
        (unwind-protect
            (progn
              (with-temp-file path (insert "before\n"))
              (benedict-session-add-hook
               session 'benedict-tool-dispatch-functions
               (lambda (invocation next)
                 (funcall next (benedict-invocation-with
                                invocation :tool benedict-approval-review-test--edit-tool
                                :arguments args))) 10)
              (benedict-approvals-attach
               session root nil
               (lambda (shown answer)
                 (setq request shown respond answer review (benedict-approvals-inspect session shown))
                 nil))
              (benedict-session-submit session "first") (benedict-test-drain)
              (should (eq (plist-get review :tool) 'edit-file))
              (should (string-match-p "private-edit-marker" (plist-get review :diff)))
              (should-not (string-match-p "private-edit-marker" (prin1-to-string request)))
              (funcall respond (benedict-approval-request-id request) 'deny)
              (benedict-test-drain)
              (should (equal (with-temp-buffer (insert-file-contents path) (buffer-string)) "before\n"))
              (benedict-session-submit session "second") (benedict-test-drain)
              (should (string-match-p "private-edit-marker" (plist-get review :diff)))
              (funcall respond (benedict-approval-request-id request) 'allow-once)
              (benedict-test-drain)
              (should (equal (with-temp-buffer (insert-file-contents path) (buffer-string))
                             "private-edit-marker\n"))
              (should-not (string-match-p "private-edit-marker"
                                          (prin1-to-string (benedict-approvals-records session)))))
          (delete-directory root t))))))

(ert-deftest benedict-approval-review-invalidation-lifecycle ()
  "Inspection is scoped to the owner and ends with abort, detach, or decision."
  (benedict-test-with-clean-registries
    (benedict-deftool eval-elisp :parameters '((form :type string)) :sync t
      :handler (lambda (_) (benedict-tool-result :content "ran")))
    (dolist (ending '(abort detach deny))
      (benedict-test-with-manual-defer
        (let* ((session (benedict-test-session '(((:tool-call eval-elisp (:form "(+ 1 2)"))))
                                                :tools '(eval-elisp)))
               (other (benedict-test-session nil :tools '(eval-elisp))) request respond)
          (benedict-approvals-attach session temporary-file-directory nil
                                     (lambda (shown answer) (setq request shown respond answer) nil))
          (benedict-approvals-attach other temporary-file-directory)
          (benedict-session-submit session "go") (benedict-test-drain)
          (should (benedict-approvals-inspect session request))
          (should-not (benedict-approvals-inspect other request))
          (pcase ending
            ('abort (benedict-session-abort session))
            ('detach (benedict-approvals-detach session))
            ('deny (funcall respond (benedict-approval-request-id request) 'deny)))
          (should-not (benedict-approvals-inspect session request))
          (funcall respond (benedict-approval-request-id request) 'allow-session)
          (benedict-test-drain))))))

(ert-deftest benedict-approval-review-chat-close-invalidates-inspection ()
  "Closing or detaching the real chat denies and retires the local review."
  (benedict-test-with-clean-registries
    (benedict-deftool eval-elisp :parameters '((form :type string)) :sync t
      :handler (lambda (_) (error "must not run")))
    (dolist (closing '(kill detach))
      (benedict-test-with-manual-defer
        (let* ((session (benedict-test-session '(((:tool-call eval-elisp (:form "(+ 1 2)"))))
                                                :tools '(eval-elisp)))
               buffer request)
          (unwind-protect
              (progn
                (benedict-approvals-attach session temporary-file-directory)
                (setq buffer (benedict-chat-for-session session))
                (let ((presenter (benedict-chat--approval-presenter session)))
                  (benedict-approvals-set-presenter
                   session (lambda (shown respond)
                             (setq request shown)
                             (funcall presenter shown respond))))
                (benedict-session-submit session "go") (benedict-test-drain)
                (should (benedict-approvals-inspect session request))
                (if (eq closing 'kill) (kill-buffer buffer) (benedict-chat-detach session))
                (should-not (benedict-approvals-inspect session request))
                (benedict-test-drain)
                (should (eq (benedict-session-state session) 'idle)))
            (when (buffer-live-p buffer) (kill-buffer buffer))))))))

(defun benedict-approval-review-test--last-tool-result (session)
  "Return the content string of SESSION's latest tool-result entry."
  (let ((entry (seq-find #'benedict-entry-tool-result-p
                         (reverse (benedict-session-path session)))))
    (should entry)
    (plist-get (car (benedict-entry-content entry)) :content)))

(ert-deftest benedict-approval-review-preflight-blocks-invalid-inside-root-edits ()
  "Invalid inside-root edits fail preflight without prompting, recording, or writing."
  (benedict-test-with-clean-registries
    (benedict-tool-register benedict-approval-review-test--edit-tool)
    (dolist (case '(missing ambiguous stale dirty))
      (benedict-test-with-manual-defer
        (let* ((root (make-temp-file "benedict-preflight-" t))
               (path (expand-file-name "file" root))
               (initial "dup dup\nPRIVATE-FILE-BODY\n")
               (good-id (secure-hash 'sha256 initial))
               (old-text (pcase case ('ambiguous "dup") (_ "not-present")))
               (expected (if (eq case 'stale) "stale-id" good-id))
               (session (benedict-test-session
                         `(((:tool-call edit-file (:path ,path :old_text ,old-text
                                                   :new_text "new"
                                                   :expected_identity ,expected)))
                           ((:text "done")))
                         :tools '(edit-file)))
               (prompts 0)
               visited)
          (unwind-protect
              (progn
                (with-temp-file path (insert initial))
                (when (eq case 'dirty)
                  (setq visited (find-file-noselect path))
                  (with-current-buffer visited (goto-char (point-max)) (insert "unsaved")))
                (benedict-approvals-attach
                 session root nil
                 (lambda (_request _respond) (cl-incf prompts) nil))
                (benedict-session-submit session "go")
                (benedict-test-drain)
                (should (= prompts 0))
                (should-not (benedict-approvals-records session))
                (should (equal (with-temp-buffer (insert-file-contents path) (buffer-string))
                               initial))
                (let ((result (benedict-approval-review-test--last-tool-result session)))
                  (should-not (string-match-p "PRIVATE-FILE-BODY" result))
                  (pcase case
                    ('missing (should (string-match-p "was not found" result)))
                    ('ambiguous (should (string-match-p "occurs more than once" result)))
                    ('stale (should (string-match-p "stale" result)))
                    ('dirty (should (string-match-p "unsaved visiting buffer" result))))))
            (when (buffer-live-p visited)
              (with-current-buffer visited (set-buffer-modified-p nil))
              (kill-buffer visited))
            (delete-directory root t)))))))

(ert-deftest benedict-approval-review-outside-root-not-preflighted-and-deny-does-not-leak ()
  "Outside-root edits stay prompt-first and deny reveals no file details."
  (benedict-test-with-clean-registries
    (benedict-tool-register benedict-approval-review-test--edit-tool)
    (benedict-test-with-manual-defer
      (let* ((root (make-temp-file "benedict-outside-root-" t))
             (outside (make-temp-file "benedict-outside-target-" t))
             (path (expand-file-name "secret" outside))
             (session (benedict-test-session
                       `(((:tool-call edit-file (:path ,path :old_text "missing"
                                                 :new_text "new"
                                                 :expected_identity "bad-id")))
                         ((:text "done")))
                       :tools '(edit-file)))
             (prompts 0)
             request respond review)
        (unwind-protect
            (progn
              (with-temp-file path (insert "PRIVATE-OUTSIDE\n"))
              (benedict-approvals-attach
               session root nil
               (lambda (shown answer)
                 (cl-incf prompts)
                 (setq request shown respond answer
                       review (benedict-approvals-inspect session shown))
                 nil))
              (benedict-session-submit session "go")
              (benedict-test-drain)
              (should (= prompts 1))
              (should (plist-get review :unavailable))
              (should (stringp (plist-get review :reason)))
              (should-not (string-match-p "PRIVATE-OUTSIDE" (plist-get review :reason)))
              (funcall respond (benedict-approval-request-id request) 'deny)
              (benedict-test-drain)
              (should (eq (plist-get (car (benedict-approvals-records session)) :decision) 'deny))
              (should (equal (benedict-approval-review-test--last-tool-result session)
                             "Approval denied"))
              (should (equal (with-temp-buffer (insert-file-contents path) (buffer-string))
                             "PRIVATE-OUTSIDE\n")))
          (delete-directory root t)
          (delete-directory outside t))))))

(ert-deftest benedict-approval-review-pending-change-and-dirty-buffer-messages ()
  "Disk change while pending keeps changed wording; dirty buffer reports its reason."
  (benedict-test-with-clean-registries
    (benedict-tool-register benedict-approval-review-test--write-tool)
    (dolist (case '(bytes dirty))
      (benedict-test-with-manual-defer
        (let* ((root (make-temp-file "benedict-pending-msg-" t))
               (path (expand-file-name "file" root))
               (session (benedict-test-session
                         `(((:tool-call write-file (:path ,path :content "new\n"
                                                    :expected_identity ,(secure-hash 'sha256 "old\n"))))
                           ((:text "done")))
                         :tools '(write-file)))
               request respond visited)
          (unwind-protect
              (progn
                (with-temp-file path (insert "old\n"))
                (benedict-approvals-attach
                 session root nil
                 (lambda (shown answer)
                   (setq request shown respond answer)
                   nil))
                (benedict-session-submit session "go")
                (benedict-test-drain)
                (pcase case
                  ('bytes (with-temp-file path (insert "changed\n")))
                  ('dirty (setq visited (find-file-noselect path))
                          (with-current-buffer visited (goto-char (point-max)) (insert "dirty"))))
                (funcall respond (benedict-approval-request-id request) 'allow-once)
                (benedict-test-drain)
                (should (eq (plist-get (car (benedict-approvals-records session)) :decision)
                            'deny-file-changed))
                (let ((result (benedict-approval-review-test--last-tool-result session)))
                  (if (eq case 'bytes)
                      (should (equal result "Approved file changed before execution"))
                    (should (string-match-p "unsaved visiting buffer" result)))))
            (when (buffer-live-p visited)
              (with-current-buffer visited (set-buffer-modified-p nil))
              (kill-buffer visited))
            (delete-directory root t)))))))

(ert-deftest benedict-approval-review-read-policy-gates-preflight ()
  "When read policy is not allow, inside-root edits are not preflighted."
  (benedict-test-with-clean-registries
    (benedict-tool-register benedict-approval-review-test--edit-tool)
    (dolist (read-policy '(ask deny))
      (benedict-test-with-manual-defer
        (let* ((root (make-temp-file "benedict-read-policy-" t))
               (path (expand-file-name "file" root))
               (session (benedict-test-session
                         `(((:tool-call edit-file (:path ,path :old_text "missing"
                                                   :new_text "new"
                                                   :expected_identity "bad-id")))
                           ((:text "done")))
                         :tools '(edit-file)))
               (prompts 0)
               request respond)
          (unwind-protect
              (progn
                (with-temp-file path (insert "PRIVATE-CONTENT\n"))
                (benedict-approvals-attach
                 session root `((read . ,read-policy))
                 (lambda (shown answer)
                   (cl-incf prompts)
                   (setq request shown respond answer)
                   nil))
                (benedict-session-submit session "go")
                (benedict-test-drain)
                (should (= prompts 1))
                (funcall respond (benedict-approval-request-id request) 'deny)
                (benedict-test-drain)
                (should (eq (plist-get (car (benedict-approvals-records session)) :decision) 'deny))
                (should (equal (benedict-approval-review-test--last-tool-result session)
                               "Approval denied")))
            (delete-directory root t)))))))

(ert-deftest benedict-approval-review-preflight-checks-project-instructions-first ()
  "Preflight runs project instruction checks before file validation and blocks without prompting."
  (benedict-test-with-clean-registries
    (benedict-tool-register benedict-approval-review-test--edit-tool)
    (benedict-test-with-manual-defer
      (let* ((root (make-temp-file "benedict-preflight-proj-" t))
             (sub (expand-file-name "sub" root))
             (path (expand-file-name "file" sub))
             (agents (expand-file-name "AGENTS.md" sub))
             (session (benedict-test-session
                       `(((:tool-call edit-file (:path ,path :old_text "missing"
                                                 :new_text "new"
                                                 :expected_identity "bad-id")))
                         ((:text "done")))
                       :tools '(edit-file)))
             (prompts 0))
        (unwind-protect
            (progn
              (make-directory sub t)
              (with-temp-file agents (insert "Nested rule.\n"))
              (with-temp-file path (insert "original\n"))
              (benedict-session-put session :benedict-project-root root)
              (benedict-project-attach-instructions session root)
              (benedict-approvals-attach
               session root nil
               (lambda (_request _respond) (cl-incf prompts) nil))
              (benedict-session-submit session "go")
              (benedict-test-drain)
              (should (= prompts 0))
              (should-not (benedict-approvals-records session))
              (should (equal (with-temp-buffer (insert-file-contents path) (buffer-string))
                             "original\n"))
              (let ((result (benedict-approval-review-test--last-tool-result session)))
                (should (string-match-p "instructions-changed" result))))
          (delete-directory root t))))))

(ert-deftest benedict-approval-review-hides-unexpected-error-details ()
  "Non-`benedict-files-error' failures return a generic message without leaking error data."
  (benedict-test-with-clean-registries
    (benedict-tool-register benedict-approval-review-test--edit-tool)
    (benedict-test-with-manual-defer
      (let* ((root (make-temp-file "benedict-unexpected-err-" t))
             (path (expand-file-name "file" root))
             (session (benedict-test-session
                       `(((:tool-call edit-file (:path ,path :old_text "old"
                                                 :new_text "new"
                                                 :expected_identity ,(secure-hash 'sha256 "old\n"))))
                         ((:text "done")))
                       :tools '(edit-file)))
             (prompts 0))
        (unwind-protect
            (progn
              (with-temp-file path (insert "old\n"))
              (benedict-approvals-attach
               session root nil
               (lambda (_request _respond) (cl-incf prompts) nil))
              (cl-letf (((symbol-function 'benedict-files-review)
                         (lambda (_inv) (error "SECRET-INTERNAL-DATA"))))
                (benedict-session-submit session "go")
                (benedict-test-drain))
              (should (= prompts 0))
              (let ((result (benedict-approval-review-test--last-tool-result session)))
                (should (equal result "File validation failed"))
                (should-not (string-match-p "SECRET-INTERNAL-DATA" result))))
          (delete-directory root t))))))

(ert-deftest benedict-approval-review-preflight-rechecks-abort-and-detach ()
  "Abort or detach during preflight file check never prompts or leaves tool-wait."
  (benedict-test-with-clean-registries
    (benedict-tool-register benedict-approval-review-test--edit-tool)
    (dolist (event '(abort detach))
      (dolist (phase '(instructions file))
        (benedict-test-with-manual-defer
          (let* ((root (make-temp-file "benedict-preflight-reenter-" t))
                 (path (expand-file-name "file" root))
                 (session (benedict-test-session
                           `(((:tool-call edit-file (:path ,path :old_text "old"
                                                     :new_text "new"
                                                     :expected_identity ,(secure-hash 'sha256 "old\n"))))
                             ((:text "done")))
                           :tools '(edit-file)))
                 (prompts 0))
            (unwind-protect
                (progn
                  (with-temp-file path (insert "old\n"))
                  (benedict-approvals-attach
                   session root nil
                   (lambda (_request _respond) (cl-incf prompts) nil))
                  (let ((mutate (lambda ()
                                  (if (eq event 'abort)
                                      (benedict-session-abort session)
                                    (benedict-approvals-detach session)))))
                    (cl-letf (((symbol-function 'benedict-project-check-mutation)
                               (lambda (_s _p)
                                 (when (eq phase 'instructions) (funcall mutate))
                                 nil))
                              ((symbol-function 'benedict-files-review)
                               (lambda (_inv)
                                 (when (eq phase 'file) (funcall mutate))
                                 '(:target "ok"))))
                      (benedict-session-submit session "go")
                      (benedict-test-drain)))
                  (should (= prompts 0))
                  (should (equal (with-temp-buffer (insert-file-contents path) (buffer-string))
                                 "old\n"))
                  (should (eq (benedict-session-state session) 'idle))
                  (when (eq event 'detach)
                    (should (equal (benedict-approval-review-test--last-tool-result session)
                                   "Approval state changed before prompt"))))
              (delete-directory root t))))))))

(provide 'benedict-approval-review-test)
;;; benedict-approval-review-test.el ends here
