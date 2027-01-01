;;; benedict-chat-notes-test.el --- Chat note presentation -*- lexical-binding: t; -*-

;;; Code:
(require 'ert)
(require 'test-helper)
(require 'benedict-chat)

(defmacro benedict-chat-notes-test--with-chat (session-form &rest body)
  "Bind SESSION and CHAT from SESSION-FORM while running BODY."
  (declare (indent 1) (debug t))
  `(let* ((session ,session-form)
          (chat (benedict-chat-for-session session)))
     (unwind-protect (progn ,@body)
       (benedict-chat-detach session)
       (when (buffer-live-p chat) (kill-buffer chat)))))

(defun benedict-chat-notes-test--text (buffer)
  "Return BUFFER's current text."
  (with-current-buffer buffer (buffer-substring-no-properties (point-min) (point-max))))

(ert-deftest benedict-chat-notes-filter-live-and-rebuild ()
  "Internal metadata is hidden, while ordinary and warning notes remain visible."
  (benedict-test-with-clean-registries
    (let ((session (benedict-session-create)))
      (benedict-session-note session "OLD WORKSPACE" '(:benedict-workspace (:root "/tmp")))
      (benedict-session-note session "OLD ASSOCIATION" '(:benedict-project-association nil))
      (benedict-session-note session "NORMAL NOTE")
      (benedict-chat-notes-test--with-chat session
        (benedict-session-note session "LIVE OPERATION" '(:benedict-operation (:kind approval :id "id" :state pending)))
        (benedict-session-note session "BUDGET WARNING")
        (should-not (string-search "OLD WORKSPACE" (benedict-chat-notes-test--text chat)))
        (should-not (string-search "OLD ASSOCIATION" (benedict-chat-notes-test--text chat)))
        (should-not (string-search "LIVE OPERATION" (benedict-chat-notes-test--text chat)))
        (should (string-search "NORMAL NOTE" (benedict-chat-notes-test--text chat)))
        (should (string-search "BUDGET WARNING" (benedict-chat-notes-test--text chat)))
        (with-current-buffer chat (benedict-chat-toggle-internal-notes))
        (dolist (text '("OLD WORKSPACE" "OLD ASSOCIATION" "LIVE OPERATION"))
          (should (string-search text (benedict-chat-notes-test--text chat))))
        (with-current-buffer chat (benedict-chat-revert) (benedict-chat-toggle-internal-notes))
        (should-not (string-search "LIVE OPERATION" (benedict-chat-notes-test--text chat)))))))

(ert-deftest benedict-chat-notes-project-instructions-are-compact-and-linked ()
  "Real instruction events show a navigable origin without dumping rule text."
  (benedict-test-with-clean-registries
    (let* ((root (make-temp-file "benedict-notes-project-" t))
           (file (expand-file-name "AGENTS.md" root))
           (session (benedict-session-create)) visited)
      (unwind-protect
          (progn
            (with-temp-file file (insert "DISTINCT PROJECT RULE BODY"))
            (benedict-session-put session :benedict-project-root root)
            (benedict-project-attach-instructions session root)
            (benedict-chat-notes-test--with-chat session
              (should (seq-find (lambda (entry) (benedict-entry-meta-get entry :benedict-project-instruction-scope))
                                (benedict-session-path session)))
              (should-not (string-search "DISTINCT PROJECT RULE BODY" (benedict-chat-notes-test--text chat)))
              (with-current-buffer chat
                (goto-char (point-min))
                (should (search-forward "AGENTS.md" nil t))
                (let ((button (button-at (1- (point)))))
                  (should button)
                  (cl-letf (((symbol-function 'find-file) (lambda (path &rest _) (setq visited path))))
                    (button-activate button))))
              (should (equal (file-truename file) visited))
              (with-current-buffer chat (benedict-chat-revert))
              (should-not (string-search "DISTINCT PROJECT RULE BODY" (benedict-chat-notes-test--text chat)))))
        (delete-directory root t)))))

(ert-deftest benedict-chat-notes-toggle-preserves-stream ()
  "Toggling and reverting during a live entry keeps the partial and later deltas."
  (benedict-test-with-clean-registries
    (benedict-test-with-manual-defer
      (benedict-chat-notes-test--with-chat
          (benedict-test-session '(((:type :start)
                                    (:type :block-start :index 0 :block-type text)
                                    (:type :block-delta :index 0 :delta "PARTIAL")
                                    (:type :block-delta :index 0 :delta "-FINISH")
                                    (:type :block-end :index 0)
                                    (:type :done :reason stop))))
        (benedict-session-note session "CONFIG" '(:benedict-workspace (:root "/tmp")))
        (benedict-session-submit session "hello")
        (should (benedict-test-run-until
                 (lambda () (string-search "PARTIAL" (benedict-chat-notes-test--text chat)))))
        (with-current-buffer chat (benedict-chat-toggle-internal-notes) (benedict-chat-revert))
        (should (string-search "PARTIAL" (benedict-chat-notes-test--text chat)))
        (benedict-test-drain)
        (should (string-search "PARTIAL-FINISH" (benedict-chat-notes-test--text chat)))
        (with-current-buffer chat (should (= 0 (hash-table-count benedict-chat--nodes))))))))

(ert-deftest benedict-chat-notes-toggle-keeps-approval-actionable ()
  "A pending real approval survives toggling and can still be denied."
  (benedict-test-with-clean-registries
    (benedict-test-with-manual-defer
      (let* ((tool (benedict-tool-create :id 'eval-elisp :parameters nil :sync t
                                         :handler (lambda (_) (error "must not execute"))))
             (session (benedict-test-session '(((:tool-call eval-elisp (:form "(+ 1 2)")))
                                               ((:text "done"))) :tools (list tool))))
        (benedict-approvals-attach session "/tmp")
        (benedict-chat-notes-test--with-chat session
          (benedict-session-submit session "go")
          (benedict-test-drain)
          (with-current-buffer chat
            (should (string-search "Deny" (buffer-string)))
            (benedict-chat-toggle-internal-notes)
            (benedict-chat-toggle-internal-notes)
            (goto-char (point-min))
            (should (search-forward "Deny" nil t))
            (button-activate (button-at (match-beginning 0))))
          (benedict-test-drain)
          (with-current-buffer chat (should-not (string-search "Deny" (buffer-string)))))))))

(ert-deftest benedict-chat-notes-live-instruction-removal-and-safe-links ()
  "Live instruction updates remain compact; historical unsafe links cannot visit."
  (benedict-test-with-clean-registries
    (let* ((root (make-temp-file "benedict-notes-live-" t))
           (outside (make-temp-file "benedict-notes-outside-" t))
           (file (expand-file-name "AGENTS.md" root))
           (secret (expand-file-name "AGENTS.md" outside))
           (session (benedict-session-create)) visited)
      (unwind-protect
          (progn
            (with-temp-file file (insert "FIRST-RULE"))
            (with-temp-file secret (insert "OUTSIDE"))
            (benedict-session-put session :benedict-project-root root)
            (benedict-project-attach-instructions session root)
            (benedict-chat-notes-test--with-chat session
              (with-temp-file file (insert "SECOND-RULE"))
              (benedict-project-refresh-instructions session root)
              (should (string-search "Superseded" (benedict-chat-notes-test--text chat)))
              (should-not (string-search "SECOND-RULE" (benedict-chat-notes-test--text chat)))
              (delete-file file)
              (benedict-project-refresh-instructions session root)
              (should (string-search "Removed" (benedict-chat-notes-test--text chat)))
              (cl-letf (((symbol-function 'find-file) (lambda (&rest _) (setq visited t))))
                (should-error (benedict-chat--open-instruction session secret) :type 'user-error)
                (should-error (benedict-chat--open-instruction session file) :type 'user-error)
                (make-symbolic-link secret file)
                (should-error (benedict-chat--open-instruction session file) :type 'user-error)
                (should-not visited))
              (with-current-buffer chat (benedict-chat-revert))
              (should (string-search "Removed" (benedict-chat-notes-test--text chat)))))
        (delete-directory root t)
        (delete-directory outside t)))))

(ert-deftest benedict-chat-notes-attach-to-an-active-stream ()
  "First opening a chat mid-stream renders and continues the live entry."
  (benedict-test-with-clean-registries
    (benedict-test-with-manual-defer
      (let ((session (benedict-test-session '(((:type :start)
                                              (:type :block-start :index 0 :block-type text)
                                              (:type :block-delta :index 0 :delta "BEFORE")
                                              (:type :block-delta :index 0 :delta "-AFTER")
                                              (:type :done :reason stop)))))
            chat)
        (unwind-protect
            (progn
              (benedict-session-submit session "hello")
              (should (benedict-test-run-until
                       (lambda () (when-let* ((entry (benedict-session-streaming-entry session)))
                                    (string-search "BEFORE" (benedict-entry-text entry))))))
              (setq chat (benedict-chat-for-session session))
              (should (string-search "BEFORE" (benedict-chat-notes-test--text chat)))
              (benedict-test-drain)
              (should (string-search "BEFORE-AFTER" (benedict-chat-notes-test--text chat))))
          (benedict-chat-detach session)
          (when (buffer-live-p chat) (kill-buffer chat)))))))

(ert-deftest benedict-chat-notes-custom-default-and-buffer-isolation ()
  "A customized default controls new chats; a toggle affects only its buffer."
  (benedict-test-with-clean-registries
    (let ((had-default (default-boundp 'benedict-chat-show-internal-notes))
          (old-default (and (default-boundp 'benedict-chat-show-internal-notes)
                            (default-value 'benedict-chat-show-internal-notes)))
          (first (benedict-session-create))
          (second (benedict-session-create))
          (third (benedict-session-create))
          first-chat second-chat third-chat)
      (unwind-protect
          (progn
            (set-default 'benedict-chat-show-internal-notes t)
            (dolist (session (list first second third))
              (benedict-session-note session "INTERNAL CONFIG"
                                     '(:benedict-workspace (:root "/tmp"))))
            (setq first-chat (benedict-chat-for-session first)
                  second-chat (benedict-chat-for-session second))
            (should (string-search "INTERNAL CONFIG" (benedict-chat-notes-test--text first-chat)))
            (should (string-search "INTERNAL CONFIG" (benedict-chat-notes-test--text second-chat)))
            (with-current-buffer first-chat (benedict-chat-toggle-internal-notes))
            (should-not (string-search "INTERNAL CONFIG" (benedict-chat-notes-test--text first-chat)))
            (should (string-search "INTERNAL CONFIG" (benedict-chat-notes-test--text second-chat)))
            (should (default-value 'benedict-chat-show-internal-notes))
            (setq third-chat (benedict-chat-for-session third))
            (should (string-search "INTERNAL CONFIG" (benedict-chat-notes-test--text third-chat)))
            (with-current-buffer first-chat (benedict-chat-revert))
            (should-not (string-search "INTERNAL CONFIG" (benedict-chat-notes-test--text first-chat)))
            (set-default 'benedict-chat-show-internal-notes nil)
            (with-current-buffer second-chat (benedict-chat-revert))
            (should-not (string-search "INTERNAL CONFIG" (benedict-chat-notes-test--text second-chat)))
            (with-current-buffer first-chat (benedict-chat-toggle-internal-notes))
            (should (string-search "INTERNAL CONFIG" (benedict-chat-notes-test--text first-chat)))
            (should-not (string-search "INTERNAL CONFIG" (benedict-chat-notes-test--text second-chat)))
            (should-not (default-value 'benedict-chat-show-internal-notes)))
        (if had-default
            (set-default 'benedict-chat-show-internal-notes old-default)
          (makunbound 'benedict-chat-show-internal-notes))
        (dolist (session (list first second third)) (benedict-chat-detach session))
        (dolist (buffer (list first-chat second-chat third-chat))
          (when (buffer-live-p buffer) (kill-buffer buffer)))))))

(ert-deftest benedict-chat-notes-session-titles-are-internal ()
  "Title notes stay hidden by default and appear when internal notes are shown."
  (benedict-test-with-clean-registries
    (let ((benedict-chat-show-internal-notes nil)
          (session (benedict-session-create)))
      (benedict-session-set-title session "EARLIER TITLE")
      (benedict-chat-notes-test--with-chat session
        (with-current-buffer chat
          (benedict-chat-set-title "LATER TITLE")
          (benedict-chat-set-title ""))
        (let ((cleared (benedict-entry-text (car (last (benedict-session-path session)))))
              (before (benedict-chat-notes-test--text chat)))
          (should-not (string-empty-p cleared))
          (dolist (text (list "EARLIER TITLE" "LATER TITLE" cleared))
            (should-not (string-search text before)))
          (with-current-buffer chat (benedict-chat-toggle-internal-notes))
          (dolist (text (list "EARLIER TITLE" "LATER TITLE" cleared))
            (should (string-search text (benedict-chat-notes-test--text chat))))
          (with-current-buffer chat (benedict-chat-toggle-internal-notes))
          (should (equal before (benedict-chat-notes-test--text chat))))))))

(ert-deftest benedict-chat-notes-toggle-is-bound ()
  "The per-buffer toggle is reachable from the chat keymap."
  (should (eq (lookup-key benedict-chat-mode-map (kbd "C-c C-t"))
              #'benedict-chat-toggle-internal-notes)))

(provide 'benedict-chat-notes-test)
;;; benedict-chat-notes-test.el ends here
