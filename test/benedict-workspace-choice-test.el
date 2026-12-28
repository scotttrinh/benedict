;;; benedict-workspace-choice-test.el --- Workspace continuation choices  -*- lexical-binding: t; -*-

;;; Commentary:
;; Exercise divergent pages through the public workspace and chat entry points.

;;; Code:
(require 'test-helper)
(require 'benedict-distro)

(defconst benedict-workspace-choice-test--tools (benedict-tool-list))

(defun benedict-workspace-choice-test--append (store text)
  "Append user TEXT to STORE."
  (benedict-store-append
   store (benedict-transcript-append
          (benedict-store-transcript store)
          (benedict-entry-create :role 'user :content text))))

(ert-deftest benedict-workspace-choice-list-and-cancel ()
  "A divergent conversation remains listed and cancellation publishes nothing."
  (benedict-test-with-clean-registries
    (benedict-test-with-store-dir directory
      (let* ((root (make-temp-file "benedict-choice-root-" t))
             (workspace (benedict-workspace-create :directory root :model (benedict-test-model)))
             (id (benedict-session-id (benedict-workspace-session workspace)))
             (page-dir (benedict-store-file (benedict-store-for-session
                                              (benedict-workspace-session workspace)))))
        (unwind-protect
            (progn
              (benedict-workspace-close workspace)
              (let* ((base (car (benedict-store-snapshot-tips (benedict-store-snapshot id))))
                     (left (benedict-store-continue base))
                     (right (benedict-store-continue base)))
                (benedict-workspace-choice-test--append left "left")
                (benedict-workspace-choice-test--append right "right")
                (benedict-store-close left)
                (benedict-store-close right))
              (let ((ids (benedict-chat--conversation-ids root directory))
                    (before (directory-files page-dir nil "\\`[^.]")))
                (should (equal ids (list id)))
                (should (= 2 (length (benedict-store-snapshot-tips
                                      (benedict-store-snapshot id :directory directory)))))
                (let ((default-directory root)
                      (answers (list id "Cancel")))
                  (cl-letf (((symbol-function 'completing-read)
                             (lambda (prompt collection predicate require-match &rest _)
                               (let ((answer (pop answers)))
                                 (when (string-prefix-p "Resume session:" prompt)
                                   (should require-match)
                                   (should (test-completion answer collection predicate)))
                                 answer))))
                    (call-interactively #'benedict-chat-resume-project-session)))
                (should (equal before (directory-files page-dir nil "\\`[^.]")))
                (should-error (benedict-workspace-resume id)
                              :type 'benedict-workspace-choice-required)))
          (delete-directory root t))))))

(ert-deftest benedict-workspace-choice-refresh-preview-compare-and-continue ()
  "Refresh discovers another writer; previews do not assemble or publish."
  (benedict-test-with-clean-registries
    (dolist (tool benedict-workspace-choice-test--tools) (benedict-tool-register tool))
    (benedict-test-with-store-dir directory
      (let* ((root (make-temp-file "benedict-choice-root-" t))
             (assemblies 0)
             (benedict-workspace-extension-assemblers nil)
             (workspace nil) (selected nil) (buffers nil))
        (unwind-protect
            (progn
              (benedict-workspace-register-extension
               'choice-test (lambda (&rest _) (setq assemblies (1+ assemblies))))
              (setq workspace (benedict-workspace-create
                               :directory root :model (benedict-test-model)
                               :extensions '((choice-test))))
              (let* ((session (benedict-workspace-session workspace))
                     (id (benedict-session-id session))
                     (page-dir (benedict-store-file (benedict-store-for-session session))))
                (benedict-workspace-close workspace)
                (let* ((base (car (benedict-store-snapshot-tips (benedict-store-snapshot id))))
                       (left (benedict-store-continue base))
                       (right (benedict-store-continue base))
                       (left-entry (benedict-workspace-choice-test--append left "left message"))
                       (left-page (car (benedict-store-cursor left)))
                       right-page before)
                  (benedict-store-append
                   left (benedict-transcript-append
                         (benedict-store-transcript left)
                         (benedict-entry-create :role 'assistant
                          :content (list (benedict-block-tool-call "call-x" 'danger '(:x 1))))))
                  (benedict-store-append
                   left (benedict-transcript-append
                         (benedict-store-transcript left)
                         (benedict-entry-create :role 'note :content "pending"
                                                :meta '(:benedict-operation
                                                        (:kind approval :id "approval-x" :state pending)))))
                  (benedict-store-close left)
                  (setq right-page (car (benedict-store-cursor right)))
                  (let ((steps '(session refresh inspect inspect-tip compare first second continue continue-tip)))
                    (cl-letf (((symbol-function 'benedict-models-read) (lambda (&rest _) (benedict-test-model)))
                              ((symbol-function 'display-buffer)
                               (lambda (buffer &rest _) (push buffer buffers) nil))
                              ((symbol-function 'pop-to-buffer) (lambda (buffer &rest _) buffer))
                              ((symbol-function 'completing-read)
                               (lambda (_prompt collection predicate require-match &rest _)
                                 (pcase (pop steps)
                                   ('session
                                    (should require-match)
                                    (should (test-completion id collection predicate))
                                    id)
                                   ('refresh
                                    (with-current-buffer (get-buffer "*Benedict continuation choices*")
                                      (should (string-match-p "possibly still active" (buffer-string)))
                                      (should (string-match-p "competing histories" (buffer-string))))
                                    (benedict-workspace-choice-test--append right "right message")
                                    (benedict-store-close right)
                                    (setq before (directory-files page-dir nil "\\`[^.]"))
                                    "Refresh")
                                   ('inspect
                                    (let ((text (with-current-buffer (get-buffer "*Benedict continuation choices*")
                                                  (buffer-string))))
                                      (should (string-match-p "Project changes are shared" text))
                                      (should (string-match-p "approval-x" text))
                                      (should (string-match-p "call-x" text))
                                      (should (string-match-p "right message" text)))
                                    "Inspect")
                                   ('inspect-tip (car (seq-find (lambda (row) (string-prefix-p left-page (car row))) collection)))
                                   ('compare
                                    (let ((preview (get-buffer "*Benedict continuation preview*")))
                                      (should preview)
                                      (with-current-buffer preview
                                        (should buffer-read-only)
                                        (should (string-match-p "left message" (buffer-string)))))
                                    "Compare")
                                   ('first (car (seq-find (lambda (row) (string-prefix-p left-page (car row))) collection)))
                                   ('second (car (seq-find (lambda (row) (string-prefix-p right-page (car row))) collection)))
                                   ('continue
                                    (let ((comparison (get-buffer "*Benedict continuation comparison*")))
                                      (should comparison)
                                      (with-current-buffer comparison
                                        (should buffer-read-only)
                                        (should (string-match-p
                                                 (regexp-quote (format "Common cursor: %S" (benedict-store-tip-cursor base)))
                                                 (buffer-string)))
                                        (should-not (string-match-p "Project session configuration" (buffer-string)))
                                        (should (string-match-p "left message" (buffer-string)))
                                        (should (string-match-p "right message" (buffer-string)))))
                                    (should (= assemblies 1))
                                    (should (equal before (directory-files page-dir nil "\\`[^.]")))
                                    "Continue")
                                   ('continue-tip (car (seq-find (lambda (row) (string-prefix-p left-page (car row))) collection)))
                                   (_ (error "Unexpected completion"))))))
                      (let ((default-directory root))
                        (setq selected (call-interactively #'benedict-chat-resume-project-session)))
                      (should-not steps)))
                  (should (= assemblies 1))
                  (should (benedict-session-get selected :benedict-unknown-tool-calls))
                  (should (benedict-session-get selected :benedict-unknown-operations))
                  (should (member (benedict-entry-id left-entry)
                                  (mapcar #'benedict-entry-id
                                          (benedict-session-path selected))))
                  (benedict-store-close-session selected)
                  (setq selected nil)
                  (let ((tips (benedict-store-snapshot-tips (benedict-store-snapshot id))))
                    (should (= 2 (length tips)))
                    (should (seq-find (lambda (tip) (equal (car (benedict-store-tip-cursor tip)) right-page)) tips))))))
          (when selected (benedict-store-close-session selected))
          (dolist (buffer buffers) (when (buffer-live-p buffer) (kill-buffer buffer)))
          (delete-directory root t))))))

(ert-deftest benedict-workspace-choice-list-filters-each-tip ()
  "Filtering groups only tips whose own recorded project root matches."
  (benedict-test-with-clean-registries
    (benedict-test-with-store-dir directory
      (let* ((root (make-temp-file "benedict-choice-root-" t))
             (other (make-temp-file "benedict-choice-other-" t))
             (workspace (benedict-workspace-create :directory root :model (benedict-test-model)))
             (session (benedict-workspace-session workspace))
             (id (benedict-session-id session))
             (config (copy-tree (benedict-workspace-configuration workspace))))
        (unwind-protect
            (progn
              (benedict-workspace-close workspace)
              (let* ((tip (car (benedict-store-snapshot-tips (benedict-store-snapshot id))))
                     (left (benedict-store-continue tip))
                     (right (benedict-store-continue tip)))
                (benedict-workspace-choice-test--append left "left")
                (setq config (plist-put config :root (file-name-as-directory other)))
                (benedict-store-append
                 right (benedict-transcript-append
                        (benedict-store-transcript right)
                        (benedict-entry-create :role 'note :content "new root"
                                               :meta (list :benedict-workspace config))))
                (benedict-store-close left)
                (benedict-store-close right))
              (dolist (project (list root other nil))
                (should (equal (benedict-chat--conversation-ids project directory)
                               (list id)))))
          (delete-directory root t)
          (delete-directory other t))))))

(ert-deftest benedict-workspace-choice-clean-and-live-are-silent ()
  "Interactive clean and live resumes do not ask for continuation choices."
  (benedict-test-with-clean-registries
    (dolist (tool benedict-workspace-choice-test--tools) (benedict-tool-register tool))
    (benedict-test-with-store-dir directory
      (let* ((root (make-temp-file "benedict-choice-root-" t))
             (workspace (benedict-workspace-create :directory root :model (benedict-test-model)))
             (id (benedict-session-id (benedict-workspace-session workspace)))
             resumed buffer)
        (unwind-protect
            (progn
              (benedict-workspace-close workspace)
              (cl-letf (((symbol-function 'benedict-models-read) (lambda (&rest _) (benedict-test-model)))
                        ((symbol-function 'completing-read)
                         (lambda (prompt collection predicate require-match &rest _)
                           (if (string-prefix-p "Resume session:" prompt)
                               (progn
                                 (should require-match)
                                 (should (test-completion id collection predicate))
                                 id)
                             (error "Unexpected continuation prompt: %s" prompt))))
                        ((symbol-function 'pop-to-buffer) (lambda (buffer &rest _) buffer)))
                (let ((default-directory (file-name-as-directory directory)))
                  (setq resumed (call-interactively #'benedict-chat-resume-project-session))
                  (setq buffer (benedict-chat-buffer-for-session resumed))
                  (should (equal (buffer-local-value 'default-directory buffer)
                                 (file-name-as-directory root)))
                  (should (equal default-directory (file-name-as-directory directory)))
                  (should (eq resumed (call-interactively #'benedict-chat-resume-project-session)))
                  (should (eq buffer (benedict-chat-buffer-for-session
                                      resumed))))))
          (when resumed (benedict-store-close-session resumed))
          (when (buffer-live-p buffer) (kill-buffer buffer))
          (delete-directory root t))))))

(ert-deftest benedict-workspace-choice-views-stay-visible ()
  "Real windows retain each inspected view until the user requests the overview."
  (benedict-test-with-clean-registries
    (benedict-test-with-store-dir directory
      (let* ((root (make-temp-file "benedict-choice-root-" t))
             (workspace (benedict-workspace-create :directory root :model (benedict-test-model)))
             (session (benedict-workspace-session workspace))
             (id (benedict-session-id session))
             (page-dir (benedict-store-file (benedict-store-for-session session)))
             (display-buffer-alist nil)
             (pop-up-windows t)
             (steps '(session inspect inspect-tip after-preview overview first second after-comparison))
             buffers)
        (unwind-protect
            (progn
              (benedict-workspace-close workspace)
              (let* ((tip (car (benedict-store-snapshot-tips (benedict-store-snapshot id))))
                     (left (benedict-store-continue tip))
                     (right (benedict-store-continue tip)))
                (benedict-workspace-choice-test--append left (make-string 4000 ?a))
                (benedict-workspace-choice-test--append right (make-string 4000 ?b))
                (benedict-store-close left)
                (benedict-store-close right))
              (let ((before (directory-files page-dir nil "\\`[^.]")))
                (save-window-excursion
                  (delete-other-windows)
                  (let ((default-directory root))
                    (cl-letf (((symbol-function 'completing-read)
                               (lambda (_prompt collection predicate require-match &rest _)
                                 (pcase (pop steps)
                                   ('session
                                    (should require-match)
                                    (should (test-completion id collection predicate))
                                    id)
                                   ('inspect "Inspect")
                                   ('inspect-tip (caar collection))
                                   ((or 'after-preview 'after-comparison)
                                    (let* ((name (if (eq (car steps) 'overview)
                                                     "*Benedict continuation preview*"
                                                   "*Benedict continuation comparison*"))
                                           (buffer (get-buffer name))
                                           (window (and buffer (get-buffer-window buffer))))
                                      (when buffer (push buffer buffers))
                                      (should window)
                                      (with-current-buffer buffer
                                        (should buffer-read-only))
                                      (should (member "Overview" collection)))
                                    (if (eq (car steps) 'overview) "Overview" "Cancel"))
                                   ('overview
                                    (should (get-buffer-window "*Benedict continuation choices*"))
                                    "Compare")
                                   ('first (caar collection))
                                   ('second (caadr collection))
                                   (_ (error "Unexpected completion"))))))
                      (call-interactively #'benedict-chat-resume-project-session))))
                (should (equal before (directory-files page-dir nil "\\`[^.]")))))
          (dolist (buffer buffers) (when (buffer-live-p buffer) (kill-buffer buffer)))
          (delete-directory root t))))))

(ert-deftest benedict-workspace-choice-empty-tip-is-safe ()
  "Empty tip input never loads or continues a nonexistent selection."
  (dolist (case '(("Inspect" "" "Cancel")
                  ("Compare" "" "Cancel")
                  ("Compare" first "" "Cancel")
                  ("Continue" "")))
    (benedict-test-with-clean-registries
      (benedict-test-with-store-dir directory
        (let* ((root (make-temp-file "benedict-choice-root-" t))
               (workspace (benedict-workspace-create :directory root :model (benedict-test-model)))
               (session (benedict-workspace-session workspace))
               (id (benedict-session-id session))
               (page-dir (benedict-store-file (benedict-store-for-session session))))
          (unwind-protect
              (progn
                (benedict-workspace-close workspace)
                (let* ((tip (car (benedict-store-snapshot-tips (benedict-store-snapshot id))))
                       (left (benedict-store-continue tip))
                       (right (benedict-store-continue tip)))
                  (benedict-workspace-choice-test--append left "left")
                  (benedict-workspace-choice-test--append right "right")
                  (benedict-store-close left)
                  (benedict-store-close right))
                (let ((before (directory-files page-dir nil "\\`[^.]"))
                      (answers (cons id (copy-sequence case)))
                      (default-directory root))
                  (cl-letf (((symbol-function 'completing-read)
                             (lambda (prompt collection predicate require-match &rest _)
                               (let ((answer (pop answers)))
                                 (when (string-prefix-p "Resume session:" prompt)
                                   (should require-match)
                                   (should (test-completion answer collection predicate)))
                                 (if (eq answer 'first) (caar collection) answer)))))
                    (should-not (call-interactively #'benedict-chat-resume-project-session)))
                  (should-not answers)
                  (should (equal before (directory-files page-dir nil "\\`[^.]")))))
            (delete-directory root t)))))))

(ert-deftest benedict-workspace-choice-real-minibuffer ()
  "Completion display preserves recency and C-M-v scrolls chooser views."
  (let* ((result (make-temp-file "benedict-minibuffer-result-"))
         (process-environment (append (list "TERM=xterm-256color"
                                            (concat "BENEDICT_CHOICE_RESULT=" result))
                                      process-environment))
         (default-directory benedict-test-root)
         (output (generate-new-buffer " *benedict-minibuffer-terminal*"))
         (process
          (make-process
           :name "benedict-minibuffer-terminal" :buffer output :connection-type 'pty
           :command (list (expand-file-name invocation-name invocation-directory)
                          "-Q" "-nw" "--no-splash"
                          "-L" (file-name-directory (locate-library "vui"))
                          "-l" (expand-file-name "test/test-helper.el" benedict-test-root)
                          "-l" (expand-file-name "test/fixtures/benedict-choice-minibuffer.el"
                                                 benedict-test-root)
                          "-f" "benedict-choice-minibuffer-run")
           :noquery t)))
    (unwind-protect
        (progn
          (with-timeout (30 (error "Terminal minibuffer probe timed out: %s"
                                   (with-current-buffer output (buffer-string))))
            (while (process-live-p process) (accept-process-output process 1)))
          (let ((outcome (with-temp-buffer
                           (insert-file-contents result)
                           (condition-case nil (read (current-buffer))
                             (end-of-file (buffer-string))))))
            (unless (eq outcome 'passed)
              (ert-fail (format "Terminal probe failed: %S\n%s" outcome
                                (with-current-buffer output (buffer-string)))))
            (should (= (process-exit-status process) 0))))
      (when (process-live-p process) (delete-process process))
      (kill-buffer output)
      (delete-file result))))

(provide 'benedict-workspace-choice-test)
;;; benedict-workspace-choice-test.el ends here
