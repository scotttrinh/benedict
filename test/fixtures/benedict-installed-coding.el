;;; benedict-installed-coding.el --- Installed offline coding workflow -*- lexical-binding: t; -*-

;;; Code:

(defun benedict-installed-coding--script (model turns)
  "Give MODEL scripted TURNS and return the script."
  (let ((script (benedict-provider-fake-script turns)))
    (setcar (cdr (memq :script (benedict-model-meta model))) script)
    script))

(defun benedict-installed-coding--click (buffer label)
  "Activate LABEL in BUFFER."
  (with-current-buffer buffer
    (goto-char (point-min))
    (should (search-forward label nil t))
    (button-activate (button-at (match-beginning 0)))))

(defun benedict-installed-coding--review (buffer strings)
  "Inspect the pending review in BUFFER for STRINGS."
  (let (review)
    (cl-letf (((symbol-function 'pop-to-buffer)
               (lambda (target &rest _) (setq review (get-buffer target)))))
      (benedict-installed-coding--click buffer "Review details"))
    (should (buffer-live-p review))
    (with-current-buffer review
      (dolist (string strings) (should (string-search string (buffer-string)))))))

(defun benedict-installed-coding--abort-pending (buffer)
  "Abort BUFFER's pending approval, then deliver its retained callbacks."
  (with-current-buffer buffer
    (let (action prompt launched)
      (goto-char (point-min))
      (should (search-forward "Approve once" nil t))
      (setq action (button-get (button-at (match-beginning 0)) 'action))
      (should (= 1 (hash-table-count benedict-chat--approval-prompts)))
      (maphash (lambda (_id value) (setq prompt value)) benedict-chat--approval-prompts)
      (cl-letf (((symbol-function 'make-process)
                 (lambda (&rest _) (setq launched t) (error "Unexpected process launch"))))
        (call-interactively #'benedict-chat-abort)
        (funcall action nil)
        (funcall (plist-get prompt :respond)
                 (benedict-approval-request-id (plist-get prompt :request)) 'allow-once)
        (benedict-installed-artifacts--drain))
      (should-not launched))))

(defun benedict-installed-coding--result (session id)
  "Return the tool result with ID in SESSION."
  (or (seq-find (lambda (result) (equal (plist-get result :id) id))
                (apply #'append (mapcar #'benedict-entry-tool-results
                                        (benedict-session-path session))))
      (error "Missing tool result %s" id)))

(defun benedict-installed-coding--value (session id)
  "Read the structured successful tool result ID in SESSION."
  (let ((result (benedict-installed-coding--result session id)))
    (should-not (plist-get result :error-p))
    (car (read-from-string (plist-get result :content)))))

(defun benedict-installed-coding--bytes (path)
  "Return exact bytes at PATH."
  (with-temp-buffer
    (set-buffer-multibyte nil)
    (insert-file-contents-literally path)
    (buffer-string)))

(defun benedict-installed-coding--wait (session)
  "Run deferred work and process events until SESSION is idle."
  (let ((steps 0))
    (while (and (< steps 300) (not (eq (benedict-session-state session) 'idle)))
      (benedict-installed-artifacts--drain)
      (accept-process-output nil 0.05)
      (cl-incf steps))
    (benedict-installed-artifacts--drain)
    (should (eq (benedict-session-state session) 'idle))))

(defun benedict-installed-coding--run-test (model session buffer root executable suffix)
  "Run EXECUTABLE under ROOT through MODEL, SESSION and BUFFER for SUFFIX."
  (let* ((start-id (concat "start-" suffix))
         (wait-id (concat "wait-" suffix))
         (script (benedict-installed-coding--script
                  model `(((:tool-call process-start (:cwd ,root :argv (,executable)) :id ,start-id))
                          ((:text "Started fixture test."))))))
    (with-current-buffer buffer (benedict-chat-send "Run the fixture test"))
    (benedict-installed-artifacts--drain)
    (should (eq (benedict-session-state session) 'tool-wait))
    (benedict-installed-coding--review buffer (list root executable))
    (benedict-installed-coding--click buffer "Approve once")
    (benedict-installed-coding--wait session)
    (should (= 2 (length (benedict-provider-fake-requests script))))
    (let* ((job (plist-get (benedict-installed-coding--value session start-id) :job-id)))
      (should (stringp job))
      (benedict-installed-coding--script
       model `(((:tool-call process-wait (:job_id ,job) :id ,wait-id))
               ((:text ,(if (equal suffix "passing")
                            "Fixture test passed." "Fixture test failed.")))))
      (with-current-buffer buffer (benedict-chat-send "Wait for the test"))
      (benedict-installed-coding--wait session)
      (with-current-buffer buffer
        (should (string-search (if (equal suffix "passing") "exit 0" "exit 7")
                               (buffer-string))))
      (benedict-installed-coding--value session wait-id))))

(defun benedict-installed-artifacts-coding-start ()
  "Exercise the installed coding path on a disposable failing project."
  (let* ((root (file-name-as-directory (file-truename default-directory)))
         (nested (expand-file-name "src/" root))
         (source (expand-file-name "calc.sh" nested))
         (executable (expand-file-name "check" root))
         (runs (expand-file-name "runs" root))
         (before "value=wrong\n")
         (after "value=right\n")
         (model (benedict-installed-artifacts--select-model))
         (benedict-installed-artifacts--queue nil)
         (benedict-core-defer-function
          (lambda (thunk)
            (setq benedict-installed-artifacts--queue
                  (append benedict-installed-artifacts--queue (list thunk)))))
         workspace session buffer script)
    (make-directory nested t)
    (make-directory (expand-file-name "other" root) t)
    (with-temp-file (expand-file-name "AGENTS.md" root) (insert "ROOT-RULE: preserve the test.\n"))
    (with-temp-file (expand-file-name "AGENTS.md" nested) (insert "NESTED-RULE: fix the value.\n"))
    (with-temp-file (expand-file-name "other/AGENTS.md" root) (insert "SIBLING-RULE: irrelevant.\n"))
    (with-temp-file source (insert before))
    (with-temp-file executable
      (insert "#!/bin/sh\nprintf 'run\\n' >> runs\n. ./src/calc.sh\n"
              "if [ \"$value\" = right ]; then echo PASS; exit 0; fi\n"
              "echo FAIL; exit 7\n"))
    (set-file-modes executable #o755)
    (setq workspace (benedict-chat-new-project-session root model)
          session (benedict-workspace-session workspace)
          buffer (benedict-chat-buffer-for-session session))
    (setq script
          (benedict-installed-coding--script
           model `(((:tool-call search (:path ,nested :pattern "value") :id "search"))
                   ((:tool-call read-file (:path ,source) :id "read"))
                   ((:text "I found the failing value.")))))
    (with-current-buffer buffer (benedict-chat-send "Investigate and fix the failing test"))
    (benedict-installed-coding--wait session)
    (should (string-search "value=wrong" (prin1-to-string (benedict-installed-coding--value session "search"))))
    (let* ((read-result (benedict-installed-coding--value session "read"))
           (identity (plist-get read-result :disk-identity))
           (requests (benedict-provider-fake-requests script))
           (context (prin1-to-string (plist-get (nth 2 requests) :entries))))
      (should (equal (plist-get read-result :content) before))
      (should (stringp identity))
      (should (string-search "ROOT-RULE" context))
      (should (string-search "NESTED-RULE" context))
      (should-not (string-search "SIBLING-RULE" context))
      (should (< (string-search "ROOT-RULE" context)
                 (string-search "NESTED-RULE" context)))
      (let ((failure (benedict-installed-coding--run-test model session buffer root executable "failing")))
        (should (= (plist-get failure :exit-status) 7))
        (should (string-search "FAIL" (plist-get failure :stdout))))
      (setq script (benedict-installed-coding--script
                    model `(((:tool-call edit-file (:path ,source :old_text ,before
                                                          :new_text "value=almost\n" :expected_identity ,identity)
                                         :id "denied-edit"))
                            ((:tool-call edit-file (:path ,source :old_text ,before
                                                          :new_text ,after :expected_identity ,identity)
                                         :id "correct-edit"))
                            ((:text "Fixed the value; I will run the fixture.")))))
      (with-current-buffer buffer (benedict-chat-send "Propose a fix"))
      (benedict-installed-artifacts--drain)
      (benedict-installed-coding--review buffer (list source "Diff:" "almost"))
      (with-current-buffer buffer (benedict-chat-send "Use right, not almost."))
      (benedict-installed-coding--click buffer "Deny")
      (benedict-installed-artifacts--drain)
      (should (equal (benedict-installed-coding--bytes source) before))
      (should (plist-get (benedict-installed-coding--result session "denied-edit") :error-p))
      (should (string-search "Use right, not almost."
                             (prin1-to-string (plist-get (benedict-provider-fake-last-request script) :entries))))
      (benedict-installed-coding--review buffer (list source "Diff:" "right"))
      (benedict-installed-coding--click buffer "Approve once")
      (benedict-installed-coding--wait session)
      (should (equal (benedict-installed-coding--bytes source) after))
      (with-current-buffer buffer (should (string-search "Fixed the value" (buffer-string))))
      (let ((success (benedict-installed-coding--run-test model session buffer root executable "passing")))
        (should (= (plist-get success :exit-status) 0))
        (should (string-search "PASS" (plist-get success :stdout))))
      (with-current-buffer buffer (should (string-search "Fixture test passed." (buffer-string))))
      (should (equal (benedict-installed-coding--bytes runs) "run\nrun\n"))
      (let ((visitor (find-file-noselect source)))
        (unwind-protect
            (progn
              (benedict-installed-coding--script
               model `(((:tool-call edit-file (:path ,source :old_text ,after :new_text ,before
                                                     :expected_identity ,(plist-get (benedict-installed-coding--value session "correct-edit") :disk-identity)) :id "dirty-edit"))
                       ((:text "Dirty edit refused."))))
              (with-current-buffer buffer (benedict-chat-send "Try another edit"))
              (benedict-installed-artifacts--drain)
              (benedict-installed-coding--review buffer (list source "Diff:"))
              (with-current-buffer visitor (goto-char (point-max)) (insert "unsaved\n"))
              (benedict-installed-coding--click buffer "Approve once")
              (benedict-installed-coding--wait session)
              (should (plist-get (benedict-installed-coding--result session "dirty-edit") :error-p))
              (should (equal (benedict-installed-coding--bytes source) after))
              (with-current-buffer visitor (should (equal (buffer-string) (concat after "unsaved\n")))))
          (with-current-buffer visitor (set-buffer-modified-p nil))
          (kill-buffer visitor)))
      (benedict-installed-coding--script
       model `(((:tool-call process-start (:cwd ,root :argv (,executable)) :id "aborted-start"))))
      (with-current-buffer buffer (benedict-chat-send "Run once more"))
      (benedict-installed-artifacts--drain)
      (benedict-installed-coding--abort-pending buffer)
      (should (eq (benedict-session-state session) 'idle))
      (should (equal (benedict-installed-coding--bytes runs) "run\nrun\n"))
      (should (equal (benedict-installed-coding--bytes source) after))
      (benedict-installed-coding--script
       model `(((:tool-call edit-file (:path ,source :old_text ,after :new_text ,before
                                             :expected_identity ,(plist-get (benedict-installed-coding--value session "correct-edit") :disk-identity))
                            :id "aborted-edit"))))
      (with-current-buffer buffer (benedict-chat-send "Try an edit to interrupt"))
      (benedict-installed-artifacts--drain)
      (benedict-installed-coding--abort-pending buffer)
      (should (eq (benedict-session-state session) 'idle))
      (should (equal (benedict-installed-coding--bytes source) after))
      (should (equal (benedict-installed-coding--bytes runs) "run\nrun\n"))
      (with-temp-file (expand-file-name "coding-session-id" user-emacs-directory)
        (insert (benedict-session-id session)))
      (benedict-workspace-close workspace)
      (let* ((fresh (benedict-chat-new-project-session root model))
             (fresh-session (benedict-workspace-session fresh)))
        (benedict-installed-coding--script model '(((:text "Fresh session ready."))))
        (with-current-buffer (benedict-chat-buffer-for-session fresh-session)
          (benedict-chat-send "Start fresh"))
        (benedict-installed-coding--wait fresh-session)
        (with-current-buffer (benedict-chat-buffer-for-session fresh-session)
          (should (string-search "Fresh session ready." (buffer-string))))
        (benedict-workspace-close fresh)))))

(defun benedict-installed-artifacts-coding-resume ()
  "Resume the installed coding conversation in a fresh Emacs without replay."
  (let (launched)
    (cl-letf (((symbol-function 'make-process)
               (lambda (&rest _) (setq launched t) (error "Unexpected process launch after restart"))))
      (let* ((model (benedict-installed-artifacts--select-model))
             (script (benedict-installed-coding--script model '(((:text "Resumed without replay.")))))
             (id (with-temp-buffer
                   (insert-file-contents (expand-file-name "coding-session-id" user-emacs-directory))
                   (buffer-string)))
             (root (file-name-as-directory (file-truename default-directory)))
             (runs (expand-file-name "runs" root))
             (source (expand-file-name "src/calc.sh" root))
             (benedict-installed-artifacts--queue nil)
             (benedict-core-defer-function
              (lambda (thunk)
                (setq benedict-installed-artifacts--queue
                      (append benedict-installed-artifacts--queue (list thunk)))))
             (answers (list id "Continue" 'tip))
             (workspace
              (cl-letf (((symbol-function 'display-buffer) (lambda (&rest _) nil))
                        ((symbol-function 'pop-to-buffer) (lambda (target &rest _) target))
                        ((symbol-function 'completing-read)
                         (lambda (_prompt collection &rest _)
                           (let ((answer (pop answers)))
                             (if (eq answer 'tip) (caar collection) answer)))))
                (call-interactively #'benedict-chat-resume-project-session)))
             (session (benedict-workspace-session workspace))
             (buffer (benedict-chat-buffer-for-session session)))
        (benedict-installed-artifacts--drain)
        (should-not answers)
        (should (benedict-workspace-unknown-tool-calls workspace))
        (let ((calls (apply #'append (mapcar #'benedict-entry-tool-calls
                                             (benedict-session-path session)))))
          (dolist (call-id '("search" "read" "start-failing" "wait-failing"
                             "denied-edit" "correct-edit" "start-passing" "wait-passing"
                             "dirty-edit" "aborted-start" "aborted-edit"))
            (should (= 1 (seq-count (lambda (call) (equal (plist-get call :id) call-id))
                                    calls)))))
        (should-not (benedict-provider-fake-requests script))
        (should (equal (benedict-installed-coding--bytes runs) "run\nrun\n"))
        (should (equal (benedict-installed-coding--bytes source) "value=right\n"))
        (with-current-buffer buffer
          (should (string-search "Investigate and fix the failing test" (buffer-string)))
          (should (string-search "Fixed the value" (buffer-string)))
          (benedict-chat-send "Continue after restart"))
        (benedict-installed-coding--wait session)
        (should (= (length (benedict-provider-fake-requests script)) 1))
        (should (equal (benedict-installed-coding--bytes runs) "run\nrun\n"))
        (with-current-buffer buffer (should (string-search "Resumed without replay." (buffer-string))))
        (benedict-workspace-close workspace))
      (should-not launched))))

(provide 'benedict-installed-coding)
;;; benedict-installed-coding.el ends here
