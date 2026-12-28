;;; benedict-chat-composition-test.el --- Chat current composition  -*- lexical-binding: t; -*-

;;; Code:
(require 'test-helper)
(require 'benedict-distro)

(ert-deftest benedict-chat-composition-current-session-and-live-reuse ()
  "Chat returns the store session and reuses its buffer without configuration."
  (benedict-test-with-clean-registries
    (benedict-test-with-manual-defer
      (benedict-test-with-store-dir store
        (let* ((root (make-temp-file "benedict-chat-project-" t))
               (model (benedict-test-model)) (configured 0) session buffer)
          (unwind-protect
              (progn
                (setq session (benedict-chat-new-project-session
                               root model (lambda (_) (cl-incf configured)))
                      buffer (benedict-chat-buffer-for-session session))
                (should (benedict-session-p session))
                (should (buffer-live-p buffer))
                (with-current-buffer buffer
                  (let ((inhibit-read-only t)) (goto-char (point-max)) (insert "DRAFT")))
                (should (eq session (benedict-chat-resume-project-session
                                     (benedict-session-id session))))
                (should (eq buffer (benedict-chat-buffer-for-session session)))
                (let ((default-directory store))
                  (cl-letf (((symbol-function 'completing-read)
                             (lambda (&rest _) (benedict-session-id session)))
                            ((symbol-function 'benedict-models-read)
                             (lambda (&rest _) (error "Live reuse prompted for a model")))
                            ((symbol-function 'pop-to-buffer) (lambda (b &rest _) b)))
                    (should (eq session (call-interactively #'benedict-chat-resume-project-session))))
                  (should (equal (buffer-local-value 'default-directory buffer)
                                 (benedict-project-root root))))
                (should (= configured 1))
                (with-current-buffer buffer (should (string-search "DRAFT" (buffer-string))))
                (kill-buffer buffer)
                (setq buffer (benedict-chat-for-session session))
                (should (eq session (buffer-local-value 'benedict-chat--session buffer)))
                (benedict-store-close-session session)
                (with-current-buffer buffer
                  (should-error (benedict-chat-send "closed") :type 'user-error)))
            (when (and session (benedict-session-p session))
              (ignore-errors (benedict-store-close-session session)))
            (when (buffer-live-p buffer) (kill-buffer buffer))
            (delete-directory root t)))))))

(defconst benedict-chat-composition-test--tools (benedict-tool-list))

(defun benedict-chat-composition-test--bytes (directory)
  "Return literal files in DIRECTORY in stable order."
  (mapcar (lambda (path)
            (cons (file-relative-name path directory)
                  (with-temp-buffer
                    (set-buffer-multibyte nil)
                    (insert-file-contents-literally path)
                    (buffer-string))))
          (sort (directory-files-recursively directory ".") #'string<)))

(ert-deftest benedict-chat-composition-interruption-and-missing-root ()
  "Choice and missing-root cancellation precede writing or model selection."
  (benedict-test-with-clean-registries
    (dolist (tool benedict-chat-composition-test--tools) (benedict-tool-register tool))
    (benedict-test-with-manual-defer
      (benedict-test-with-store-dir store
        (let* ((root (make-temp-file "benedict-chat-missing-" t))
               (model (benedict-test-model)) session id buffer)
          (unwind-protect
              (progn
                (setq session (benedict-distro-new-session
                               :directory root :model model :configure #'ignore)
                      id (benedict-session-id session))
                (benedict-recovery-record-operation session 'process "pending-process" 'pending)
                (benedict-store-close-session session)
                (delete-directory root t)
                (let ((before (benedict-chat-composition-test--bytes store))
                      (answers (list id "Continue" 'tip "Cancel"))
                      (model-calls 0))
                  (cl-letf (((symbol-function 'display-buffer) (lambda (&rest _) nil))
                            ((symbol-function 'benedict-models-read)
                             (lambda (&rest _) (cl-incf model-calls) model))
                            ((symbol-function 'completing-read)
                             (lambda (_prompt collection &rest _)
                               (let ((answer (pop answers)))
                                 (when (equal answer "Continue")
                                   (with-current-buffer "*Benedict continuation choices*"
                                     (should (string-search "pending-process" (buffer-string)))))
                                 (if (eq answer 'tip) (caar collection) answer)))))
                    (should-not (call-interactively #'benedict-chat-resume-project-session)))
                  (should-not answers)
                  (should (= model-calls 0))
                  (should (equal before (benedict-chat-composition-test--bytes store))))
                (let ((answers (list id "Continue" 'tip "Detach"))
                      (before (benedict-chat-composition-test--bytes store)))
                  (cl-letf (((symbol-function 'display-buffer) (lambda (&rest _) nil))
                            ((symbol-function 'pop-to-buffer) (lambda (b &rest _) b))
                            ((symbol-function 'benedict-models-read)
                             (lambda (&rest _)
                               (should (equal before (benedict-chat-composition-test--bytes store)))
                               model))
                            ((symbol-function 'completing-read)
                             (lambda (_prompt collection &rest _)
                               (let ((answer (pop answers)))
                                 (if (eq answer 'tip) (caar collection) answer)))))
                    (setq session (call-interactively #'benedict-chat-resume-project-session)))
                  (should-not answers)
                  (should-not (benedict-session-get session :benedict-project-root))
                  (should (benedict-session-get session :benedict-unknown-operations))
                  (setq buffer (benedict-chat-buffer-for-session session))
                  (benedict-store-close-session session)))
            (when (and session (benedict-session-p session))
              (ignore-errors (benedict-store-close-session session)))
            (when (buffer-live-p buffer) (kill-buffer buffer))
            (when (file-directory-p root) (delete-directory root t))))))))

(ert-deftest benedict-chat-composition-pins-tip-before-model-selection ()
  "A concurrent continuation cannot silently change the inspected project."
  (benedict-test-with-clean-registries
    (dolist (tool benedict-chat-composition-test--tools) (benedict-tool-register tool))
    (benedict-test-with-manual-defer
      (benedict-test-with-store-dir store
        (let* ((root (make-temp-file "benedict-pin-root-" t))
               (other (make-temp-file "benedict-pin-other-" t))
               (model (benedict-test-model))
               (session (benedict-distro-new-session :directory root :model model :configure #'ignore))
               (id (benedict-session-id session)) resumed buffer)
          (unwind-protect
              (progn
                (benedict-store-close-session session)
                (cl-letf (((symbol-function 'completing-read) (lambda (&rest _) id))
                          ((symbol-function 'pop-to-buffer) (lambda (b &rest _) b))
                          ((symbol-function 'benedict-models-read)
                           (lambda (&rest _)
                             (let* ((tip (car (benedict-store-snapshot-tips
                                               (benedict-store-snapshot id))))
                                    (writer (benedict-store-continue tip))
                                    (entry (benedict-transcript-append
                                            (benedict-store-transcript writer)
                                            (benedict-entry-create
                                             :role 'note :content "relocated"
                                             :meta (list :benedict-project-association other)))))
                               (benedict-store-append writer entry)
                               (benedict-store-close writer))
                             model)))
                  (setq resumed (call-interactively #'benedict-chat-resume-project-session)))
                (setq buffer (benedict-chat-buffer-for-session resumed))
                (should (equal (benedict-session-get resumed :benedict-project-root)
                               (benedict-project-root root)))
                (should (equal (buffer-local-value 'default-directory buffer)
                               (benedict-project-root root)))
                (benedict-store-close-session resumed))
            (when resumed (ignore-errors (benedict-store-close-session resumed)))
            (when (buffer-live-p buffer) (kill-buffer buffer))
            (delete-directory root t)
            (delete-directory other t)))))))

(ert-deftest benedict-chat-composition-relocates-before-model-selection ()
  "Relocation is selected and history remains untouched before model selection."
  (benedict-test-with-clean-registries
    (dolist (tool benedict-chat-composition-test--tools) (benedict-tool-register tool))
    (benedict-test-with-manual-defer
      (benedict-test-with-store-dir store
        (let* ((root (make-temp-file "benedict-relocate-old-" t))
               (replacement (make-temp-file "benedict-relocate-new-" t))
               (model (benedict-test-model))
               (session (benedict-distro-new-session :directory root :model model :configure #'ignore))
               (id (benedict-session-id session)) resumed buffer)
          (unwind-protect
              (progn
                (benedict-store-close-session session)
                (delete-directory root t)
                (let ((before (benedict-chat-composition-test--bytes store))
                      (answers (list id "Relocate")) (chosen nil))
                  (cl-letf (((symbol-function 'completing-read)
                             (lambda (&rest _) (pop answers)))
                            ((symbol-function 'read-directory-name)
                             (lambda (&rest _) (setq chosen t) replacement))
                            ((symbol-function 'benedict-models-read)
                             (lambda (&rest _)
                               (should chosen)
                               (should (equal before (benedict-chat-composition-test--bytes store)))
                               model))
                            ((symbol-function 'pop-to-buffer) (lambda (b &rest _) b)))
                    (setq resumed (call-interactively #'benedict-chat-resume-project-session)))
                  (should-not answers)
                  (should (equal (benedict-session-get resumed :benedict-project-root)
                                 (benedict-project-root replacement)))
                  (setq buffer (benedict-chat-buffer-for-session resumed))
                  (should (equal (buffer-local-value 'default-directory buffer)
                                 (benedict-project-root replacement)))
                  (benedict-store-close-session resumed)))
            (when resumed (ignore-errors (benedict-store-close-session resumed)))
            (when (buffer-live-p buffer) (kill-buffer buffer))
            (when (file-directory-p root) (delete-directory root t))
            (delete-directory replacement t)))))))

(ert-deftest benedict-chat-shows-recovery-and-unknown-outcomes ()
  "Chat displays unknown outcomes on a detached current continuation."
  (benedict-test-with-clean-registries
    (benedict-test-with-store-dir store-dir
      (let* ((root (make-temp-file "benedict-project-" t))
             (model (benedict-test-model))
             (session (benedict-distro-new-session :directory root :model model :configure #'ignore))
             (id (benedict-session-id session))
             (call (benedict-entry-create
                    :role 'assistant :content (list (benedict-block-tool-call
                                                    "unknown-1" 'write-something nil))))
             resumed buffer)
        (unwind-protect
            (progn
              (benedict-session-append session call)
              (benedict-store-on-entry-end session call)
              (benedict-store-close-session session)
              (delete-directory root t)
              (setq resumed (benedict-chat-resume-project-session
                             id :model model :configure #'ignore :directory nil
                             :tip (car (benedict-store-snapshot-tips
                                        (benedict-store-snapshot id))))
                    buffer (benedict-chat-buffer-for-session resumed))
              (with-current-buffer buffer
                (let ((text (buffer-substring-no-properties (point-min) (point-max))))
                  (should (string-match-p "Unknown tool outcomes" text))
                  (should (string-match-p "write-something" text)))))
          (when resumed (benedict-store-close-session resumed))
          (when (buffer-live-p buffer) (kill-buffer buffer))
          (when (file-directory-p root) (delete-directory root t)))))))


(provide 'benedict-chat-composition-test)
;;; benedict-chat-composition-test.el ends here
