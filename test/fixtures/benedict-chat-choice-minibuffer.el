;;; benedict-chat-choice-minibuffer.el --- Interactive chooser scroll probe  -*- lexical-binding: t; -*-

;;; Commentary:
;; Run in a separate terminal Emacs; batch minibuffers do not process keys.

;;; Code:
(require 'test-helper)
(require 'benedict-distro)

(defun benedict-chat-choice-minibuffer--label (tip)
  "Return the completion label for TIP."
  (format "%s  head %s" (car (benedict-store-tip-cursor tip))
          (or (benedict-store-tip-head tip) "(empty)")))

(defun benedict-chat-choice-minibuffer--exercise ()
  "Exercise the public chooser with actual minibuffer key commands."
  (benedict-test-with-clean-registries
    (benedict-test-with-store-dir directory
      (let* ((root (make-temp-file "benedict-choice-tty-root-" t))
             (initial (benedict-distro-new-session :directory root :model (benedict-test-model) :configure #'ignore))
             (session initial)
             (id (benedict-session-id session))
             (page-dir (benedict-store-file (benedict-store-for-session session)))
             (display-buffer-alist nil)
             (pop-up-windows t)
             (steps '(session overview inspect-tip preview first second comparison overview-again))
             failures buffers)
        (unwind-protect
            (progn
              (benedict-store-close-session initial)
              (let* ((tip (car (benedict-store-snapshot-tips (benedict-store-snapshot id))))
                     (left (benedict-store-continue tip))
                     (right (benedict-store-continue tip)))
                (dolist (store (list left right))
                  (benedict-store-append
                   store (benedict-transcript-append
                          (benedict-store-transcript store)
                          (benedict-entry-create :role 'user :content (make-string 6000 ?x))))
                  (benedict-store-close store)))
              (let* ((tips (benedict-store-snapshot-tips (benedict-store-snapshot id)))
                     (before (directory-files page-dir nil "\\`[^.]"))
                     (default-directory root))
                (switch-to-buffer (get-buffer-create "*benedict-scroll-control*"))
                (insert (make-string 6000 ?z))
                (goto-char (point-min))
                (delete-other-windows)
                (let ((minibuffer-setup-hook
                       (cons
                        (lambda ()
                          (let* ((step (pop steps))
                                 (target-name
                                  (pcase step
                                    ((or 'overview 'inspect-tip 'overview-again)
                                     "*Benedict continuation choices*")
                                    ((or 'preview 'first 'second)
                                     "*Benedict continuation preview*")
                                    ('comparison "*Benedict continuation comparison*")))
                                 (target (and target-name (get-buffer-window target-name)))
                                 (control (get-buffer-window "*benedict-scroll-control*"))
                                 (answer (pcase step
                                           ('session id) ('overview "Inspect")
                                           ('inspect-tip (benedict-chat-choice-minibuffer--label (car tips)))
                                           ('preview "Compare")
                                           ('first (benedict-chat-choice-minibuffer--label (car tips)))
                                           ('second (benedict-chat-choice-minibuffer--label (cadr tips)))
                                           ('comparison "Overview")
                                           ('overview-again "Cancel")))
                                 (start (and target (with-current-buffer (window-buffer target)
                                                      (point-min)))))
                            (when target
                              (cl-pushnew (window-buffer target) buffers)
                              (set-window-start target start t)
                              (set-window-point target start)
                              (when control
                                (set-window-start control 1 t)
                                (set-window-point control 1)))
                            (local-set-key
                             (kbd "<f12>")
                             (lambda ()
                               (interactive)
                               (condition-case err
                                   (progn
                                     (unless (minibufferp) (error "Not in minibuffer"))
                                     (unless answer (error "Unexpected prompt"))
                                     (when target-name
                                       (unless target (error "No visible target %s" target-name))
                                       (unless (> (window-start target) start)
                                         (error "C-M-v did not scroll %s" target-name))
                                       (unless (and control (= (window-start control) 1))
                                         (error "C-M-v moved the control window"))))
                                 (error (push err failures)))
                               (insert (or answer "Cancel"))
                               (exit-minibuffer)))
                            (setq unread-command-events
                                  (append (listify-key-sequence
                                           (kbd (if target "C-M-v <f12>" "<f12>")))
                                          unread-command-events))))
                        minibuffer-setup-hook)))
                  (call-interactively #'benedict-chat-resume-project-session))
                (when steps (error "Missing prompts: %S" steps))
                (when failures (error "Minibuffer scroll failures: %S" failures))
                (unless (equal before (directory-files page-dir nil "\\`[^.]"))
                  (error "Chooser published records"))))
          (dolist (buffer buffers) (when (buffer-live-p buffer) (kill-buffer buffer)))
          (delete-directory root t))))))

(defun benedict-chat-choice-minibuffer--completion-order ()
  "Check the actual completion display keeps the supplied recency order."
  (let (failure selected)
    (cl-letf (((symbol-function 'benedict-chat--conversation-ids)
               (lambda (&rest _) '("middle" "branch")))
              ((symbol-function 'benedict-store-select-tip)
               (lambda (id &rest _) (setq selected id) nil)))
      (let ((minibuffer-setup-hook
             (cons (lambda ()
                     (local-set-key
                      (kbd "<f12>")
                      (lambda ()
                        (interactive)
                        (condition-case err
                            (progn
                              (minibuffer-completion-help)
                              (let ((text (with-current-buffer "*Completions*"
                                            (buffer-string))))
                                (unless (and (string-match-p "middle" text)
                                             (string-match-p "branch" text)
                                             (< (string-match "middle" text)
                                                (string-match "branch" text)))
                                  (error "Wrong displayed completion order: %s" text))))
                          (error (setq failure err)))
                        (insert "middle")
                        (exit-minibuffer)))
                     (setq unread-command-events
                           (append (listify-key-sequence (kbd "<f12>"))
                                   unread-command-events)))
                   minibuffer-setup-hook)))
        (call-interactively #'benedict-chat-resume-project-session)))
    (when failure (signal (car failure) (cdr failure)))
    (unless (equal selected "middle") (error "Wrong selected ID: %S" selected))))

(defun benedict-chat-choice-minibuffer-run ()
  "Run the terminal probe and write its outcome for the parent ERT process."
  (let (failure)
    (condition-case err
        (progn
          (benedict-test-with-store-dir _directory
            (benedict-chat-choice-minibuffer--completion-order))
          (benedict-chat-choice-minibuffer--exercise))
      ((error quit) (setq failure err)))
    (with-temp-file (getenv "BENEDICT_CHOICE_RESULT")
      (prin1 (or failure 'passed) (current-buffer)))
    (kill-emacs (if failure 1 0))))

;;; benedict-chat-choice-minibuffer.el ends here
