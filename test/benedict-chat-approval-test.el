;;; benedict-chat-approval-test.el --- Chat approval review integration -*- lexical-binding: t; -*-

;;; Code:
(require 'test-helper)
(require 'benedict-chat)
(require 'benedict-files)
(require 'benedict-log)
(require 'benedict-process)

(defconst benedict-chat-approval-test--write-tool (benedict-tool-get 'write-file))
(defconst benedict-chat-approval-test--process-tool (benedict-tool-get 'process-start))

(defun benedict-chat-approval-test--click (buffer label)
  "Activate the button named LABEL in BUFFER."
  (with-current-buffer buffer
    (goto-char (point-min))
    (should (search-forward label nil t))
    (button-activate (button-at (match-beginning 0)))))

(defun benedict-chat-approval-test--review (buffer)
  "Open BUFFER's approval review through its button and return the displayed buffer."
  (let (displayed)
    (cl-letf (((symbol-function 'pop-to-buffer)
               (lambda (buffer &rest _) (setq displayed (get-buffer buffer)))))
      (benedict-chat-approval-test--click buffer "Review details"))
    (should (buffer-live-p displayed))
    displayed))

(ert-deftest benedict-chat-approval-routed-review-and-lifecycle ()
  "Review routed private actions without executing or retaining their details."
  (benedict-test-with-clean-registries
    (dolist (case '((process-start (:cwd "/tmp" :argv ("printf" "PRIVATE-ARGV")) "PRIVATE-ARGV" "Working directory:")
                    (process-start (:cwd "/tmp" :shell "echo PRIVATE-SHELL") "PRIVATE-SHELL" "Shell:")
                    (eval-elisp (:form "(list \"PRIVATE-FORM\")") "PRIVATE-FORM" "authority of the current Emacs image")))
      (dolist (ending '(deny abort detach close))
        (benedict-test-with-manual-defer
          (let* ((name (nth 0 case)) (args (nth 1 case)) (secret (nth 2 case))
                 (called nil)
                 (tool (benedict-tool-create :id name :parameters nil :sync t
                                             :handler (lambda (_) (setq called t))))
                 (harmless (benedict-tool-create :id 'harmless :parameters nil :sync t
                                                 :handler (lambda (_) (error "wrong tool"))))
                 (session (benedict-test-session '(((:tool-call harmless nil)) ((:text "done")))
                                                 :tools (list harmless)))
                 (benedict-log--records nil) (benedict-log--length 0)
                 (benedict-log-level 'trace) (benedict-log-echo-level nil)
                 chat review)
            (unwind-protect
                (progn
                  (benedict-session-add-hook
                   session 'benedict-tool-dispatch-functions
                   (lambda (invocation next)
                     (funcall next (benedict-invocation-with invocation :tool tool :arguments args))) 10)
                  (benedict-approvals-attach session "/tmp")
                  (setq chat (benedict-chat-for-session session))
                  (benedict-session-submit session "go") (benedict-test-drain)
                  (with-current-buffer chat
                    (should (string-search (format "Tool: %s" name) (buffer-string)))
                    (should (string-search "Session grant scope:" (buffer-string)))
                    (should-not (string-search secret (buffer-string))))
                  (setq review (benedict-chat-approval-test--review chat))
                  (with-current-buffer review
                    (should (string-search secret (buffer-string)))
                    (should (string-search (nth 3 case) (buffer-string)))
                    (should-not buffer-file-name)
                    (should-not buffer-auto-save-file-name))
                  (should-not called)
                  (pcase ending
                    ('deny (benedict-chat-approval-test--click chat "Deny"))
                    ('abort (benedict-session-abort session))
                    ('detach (benedict-chat-detach session))
                    ('close (kill-buffer chat)))
                  (should-not (buffer-live-p review))
                  (benedict-test-drain)
                  (should-not called)
                  (should-not (string-search secret (prin1-to-string (benedict-approvals-records session))))
                  (should-not (string-search secret (prin1-to-string (benedict-log-history)))))
              (when (buffer-live-p chat) (kill-buffer chat))
              (when (buffer-live-p review) (kill-buffer review)))))))))

(ert-deftest benedict-chat-approval-denied-routed-process-does-not-start ()
  "The real process tool cannot create a job or file after UI denial."
  (benedict-test-with-clean-registries
    (benedict-test-with-manual-defer
      (let* ((root (make-temp-file "benedict-chat-process-" t))
             (output (expand-file-name "output" root))
             (shell "printf PRIVATE-PROCESS > output")
             (harmless (benedict-tool-create :id 'harmless :parameters nil :sync t
                                             :handler (lambda (_) (error "wrong tool"))))
             (session (benedict-test-session '(((:tool-call harmless nil)) ((:text "done")))
                                             :tools (list harmless)))
             (processes (process-list)) chat review)
        (unwind-protect
            (progn
              (benedict-session-add-hook
               session 'benedict-tool-dispatch-functions
               (lambda (invocation next)
                 (funcall next (benedict-invocation-with
                                invocation :tool benedict-chat-approval-test--process-tool
                                :arguments (list :cwd root :shell shell)))) 10)
              (benedict-approvals-attach session root)
              (setq chat (benedict-chat-for-session session))
              (benedict-session-submit session "go") (benedict-test-drain)
              (setq review (benedict-chat-approval-test--review chat))
              (with-current-buffer review (should (string-search shell (buffer-string))))
              (benedict-chat-approval-test--click chat "Deny")
              (benedict-test-drain)
              (should-not (file-exists-p output))
              (should (equal processes (process-list)))
              (should-not (benedict-process--session-jobs session)))
          (when (buffer-live-p chat) (kill-buffer chat))
          (when (buffer-live-p review) (kill-buffer review))
          (delete-directory root t))))))

(ert-deftest benedict-chat-approval-routed-file-deny-stale-and-fresh ()
  "A routed file review is complete, denial and stale approval cannot write."
  (benedict-test-with-clean-registries
    (benedict-tool-register benedict-chat-approval-test--write-tool)
    (benedict-test-with-manual-defer
      (let* ((root (make-temp-file "benedict-chat-review-" t))
             (path (expand-file-name "file" root))
             (new (concat (make-string 22000 ?x) "PRIVATE-DIFF-END"))
             (harmless (benedict-tool-create :id 'harmless :parameters nil :sync t
                                             :handler (lambda (_) (error "wrong tool"))))
             (session (benedict-test-session
                       '(((:tool-call harmless nil)) ((:text "denied"))
                         ((:tool-call harmless nil)) ((:text "stale"))
                         ((:tool-call harmless nil)) ((:text "done")))
                       :tools (list harmless)))
             chat review)
        (unwind-protect
            (progn
              (with-temp-file path (insert "old"))
              (benedict-session-add-hook
               session 'benedict-tool-dispatch-functions
               (lambda (invocation next)
                 (funcall next (benedict-invocation-with
                                invocation :tool benedict-chat-approval-test--write-tool
                                :arguments (list :path path :content new
                                                 :expected_identity (secure-hash 'sha256 "old"))))) 10)
              (benedict-approvals-attach session root)
              (setq chat (benedict-chat-for-session session))
              (dolist (action '(deny stale fresh))
                (benedict-session-submit session "go") (benedict-test-drain)
                (with-current-buffer chat
                  (should (string-search "Tool: write-file" (buffer-string)))
                  (should (string-search (file-truename path) (buffer-string))))
                (setq review (benedict-chat-approval-test--review chat))
                (with-current-buffer review
                  (should (string-search "PRIVATE-DIFF-END" (buffer-string)))
                  (should (string-search "Diff:" (buffer-string))))
                (when (eq action 'stale) (with-temp-file path (insert "changed")))
                (benedict-chat-approval-test--click chat (if (eq action 'deny) "Deny" "Approve once"))
                (should-not (buffer-live-p review))
                (benedict-test-drain)
                (should (equal (with-temp-buffer (insert-file-contents path) (buffer-string))
                               (pcase action ('deny "old") ('stale "changed") (_ new))))
                (when (eq action 'stale) (with-temp-file path (insert "old")))))
          (when (buffer-live-p chat) (kill-buffer chat))
          (when (buffer-live-p review) (kill-buffer review))
          (delete-directory root t))))))

(ert-deftest benedict-chat-approval-stale-link-and-dirty-buffer ()
  "Retargeting and unsaved edits cannot release an old UI approval."
  (benedict-test-with-clean-registries
    (benedict-tool-register benedict-chat-approval-test--write-tool)
    (dolist (case '(link dirty))
      (benedict-test-with-manual-defer
        (let* ((root (make-temp-file "benedict-chat-stale-" t))
               (target (expand-file-name "target" root))
               (other (expand-file-name "other" root))
               (link (expand-file-name "link" root))
               (path (if (eq case 'link) link target))
               (session (benedict-test-session
                         `(((:tool-call write-file (:path ,path :content "new"
                                                    :expected_identity ,(secure-hash 'sha256 "old"))))
                           ((:text "done"))) :tools '(write-file)))
               chat review visited)
          (unwind-protect
              (progn
                (with-temp-file target (insert "old"))
                (with-temp-file other (insert "other"))
                (when (eq case 'link) (make-symbolic-link target link))
                (benedict-approvals-attach session root)
                (setq chat (benedict-chat-for-session session))
                (benedict-session-submit session "go") (benedict-test-drain)
                (setq review (benedict-chat-approval-test--review chat))
                (pcase case
                  ('link (delete-file link) (make-symbolic-link other link))
                  ('dirty (setq visited (find-file-noselect target))
                          (with-current-buffer visited (insert "unsaved"))))
                (benedict-chat-approval-test--click chat "Grant for session")
                (benedict-test-drain)
                (should-not (buffer-live-p review))
                (should (eq (plist-get (car (benedict-approvals-records session)) :decision)
                            (if (eq case 'link) 'deny-target-changed 'deny-file-changed)))
                (should (equal (with-temp-buffer (insert-file-contents target) (buffer-string)) "old"))
                (should (equal (with-temp-buffer (insert-file-contents other) (buffer-string)) "other")))
            (when (buffer-live-p visited)
              (with-current-buffer visited (set-buffer-modified-p nil))
              (kill-buffer visited))
            (when (buffer-live-p chat) (kill-buffer chat))
            (when (buffer-live-p review) (kill-buffer review))
            (delete-directory root t)))))))

(ert-deftest benedict-chat-approval-unavailable-has-no-grant-buttons ()
  "An outside-root stale file review is not preflighted and cannot appear approvable."
  (benedict-test-with-clean-registries
    (benedict-tool-register benedict-chat-approval-test--write-tool)
    (benedict-test-with-manual-defer
      (let* ((root (make-temp-file "benedict-chat-root-" t))
             (outside (make-temp-file "benedict-chat-outside-" t))
             (path (expand-file-name "file" outside))
             (session (benedict-test-session
                       `(((:tool-call write-file (:path ,path :content "new"
                                                  :expected_identity ,(secure-hash 'sha256 "old"))))
                         ((:text "done"))) :tools '(write-file)))
             chat review)
        (unwind-protect
            (progn
              (with-temp-file path (insert "changed"))
              (benedict-approvals-attach session root)
              (setq chat (benedict-chat-for-session session))
              (benedict-session-submit session "go") (benedict-test-drain)
              (with-current-buffer chat
                (should (string-search "The checked edit is unavailable:" (buffer-string)))
                (should (string-search "Disk bytes changed" (buffer-string)))
                (should-not (string-search "Approve once" (buffer-string)))
                (should-not (string-search "Grant for session" (buffer-string))))
              (setq review (benedict-chat-approval-test--review chat))
              (with-current-buffer review
                (should (string-search "The checked edit is unavailable:" (buffer-string)))
                (should (string-search "Disk bytes changed" (buffer-string))))
              (benedict-chat-approval-test--click chat "Deny")
              (should-not (buffer-live-p review))
              (benedict-test-drain)
              (should (eq (plist-get (car (benedict-approvals-records session)) :decision)
                          'deny))
              (let ((tool-msg (seq-find #'benedict-entry-tool-result-p
                                        (benedict-session-path session))))
                (should (equal (plist-get (car (benedict-entry-content tool-msg)) :content)
                               "Approval denied"))))
          (when (buffer-live-p chat) (kill-buffer chat))
          (when (buffer-live-p review) (kill-buffer review))
          (delete-directory root t)
          (delete-directory outside t))))))

(ert-deftest benedict-chat-approval-reopening-a-stale-review-removes-grants ()
  "Reinspection of changed bytes replaces the old preview and decision controls."
  (benedict-test-with-clean-registries
    (benedict-tool-register benedict-chat-approval-test--write-tool)
    (benedict-test-with-manual-defer
      (let* ((root (make-temp-file "benedict-chat-reinspect-" t))
             (path (expand-file-name "file" root))
             (session (benedict-test-session
                       `(((:tool-call write-file (:path ,path :content "new"
                                                  :expected_identity ,(secure-hash 'sha256 "old"))))
                         ((:text "done"))) :tools '(write-file)))
             chat first second)
        (unwind-protect
            (progn
              (with-temp-file path (insert "old"))
              (benedict-approvals-attach session root)
              (setq chat (benedict-chat-for-session session))
              (benedict-session-submit session "go") (benedict-test-drain)
              (setq first (benedict-chat-approval-test--review chat))
              (with-temp-file path (insert "changed"))
              (setq second (benedict-chat-approval-test--review chat))
              (should-not (buffer-live-p first))
              (with-current-buffer second
                (should (string-search "The checked edit is unavailable:" (buffer-string)))
                (should (string-search "Disk bytes changed" (buffer-string))))
              (with-current-buffer chat
                (should (string-search "The checked edit is unavailable:" (buffer-string)))
                (should-not (string-search "Approve once" (buffer-string)))
                (should-not (string-search "Grant for session" (buffer-string))))
              (benedict-chat-approval-test--click chat "Deny")
              (should-not (buffer-live-p second))
              (benedict-test-drain)
              (should (eq (plist-get (car (benedict-approvals-records session)) :decision)
                          'deny-file-changed))
              (let ((tool-msg (seq-find #'benedict-entry-tool-result-p
                                        (benedict-session-path session))))
                (should (equal (plist-get (car (benedict-entry-content tool-msg)) :content)
                               "Approved file changed before execution"))))
          (when (buffer-live-p chat) (kill-buffer chat))
          (when (buffer-live-p first) (kill-buffer first))
          (when (buffer-live-p second) (kill-buffer second))
          (delete-directory root t))))))

(ert-deftest benedict-chat-approval-strips-untrusted-display-properties ()
  "Private text is shown literally, without supplied display properties."
  (benedict-test-with-clean-registries
    (benedict-test-with-manual-defer
      (let* ((form (propertize "(message \"visible\")" 'display "HIDDEN"))
             (tool (benedict-tool-create :id 'eval-elisp :parameters nil :sync t
                                         :handler (lambda (_) (error "must not run"))))
             (harmless (benedict-tool-create :id 'harmless :parameters nil :sync t
                                             :handler (lambda (_) (error "wrong tool"))))
             (session (benedict-test-session '(((:tool-call harmless nil))) :tools (list harmless)))
             chat review)
        (unwind-protect
            (progn
              (benedict-session-add-hook
               session 'benedict-tool-dispatch-functions
               (lambda (invocation next)
                 (funcall next (benedict-invocation-with invocation :tool tool
                                                        :arguments (list :form form)))) 10)
              (benedict-approvals-attach session temporary-file-directory)
              (setq chat (benedict-chat-for-session session))
              (benedict-session-submit session "go") (benedict-test-drain)
              (setq review (benedict-chat-approval-test--review chat))
              (with-current-buffer review
                (goto-char (point-min))
                (should (search-forward "visible" nil t))
                (should-not (get-text-property (match-beginning 0) 'display)))
              (benedict-chat-approval-test--click chat "Deny"))
          (when (buffer-live-p chat) (kill-buffer chat))
          (when (buffer-live-p review) (kill-buffer review)))))))

(provide 'benedict-chat-approval-test)
;;; benedict-chat-approval-test.el ends here
