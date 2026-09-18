;;; benedict-project-context-test.el --- Project context behavior  -*- lexical-binding: t; -*-

;;; Commentary:
;; Behavioral coverage for scoped project instructions and explicit editor
;; snapshots.  These tests use the public session and chat attachment APIs.

;;; Code:

(require 'test-helper)
(require 'flymake)

(defun benedict-project-context-test--write (path text)
  "Write TEXT to PATH, creating its parent directory."
  (make-directory (file-name-directory path) t)
  (write-region text nil path nil 'silent))

(defmacro benedict-project-context-test--with-project (var &rest body)
  "Bind VAR to a temporary project root and evaluate BODY."
  (declare (indent 1) (debug (symbolp body)))
  `(let ((,var (file-name-as-directory
                (make-temp-file "benedict-project-context-" t))))
     (unwind-protect (progn ,@body)
       (delete-directory ,var t))))

(defun benedict-project-context-test--session (root)
  "Return an instruction-enabled session captured to ROOT."
  (let ((session (benedict-session-create)))
    (benedict-session-put session :benedict-project-root root)
    (benedict-project-attach-instructions session root)
    session))

(ert-deftest benedict-project-instructions-follow-path-precedence ()
  "Only root and ancestor instructions apply, ordered least to most specific."
  (benedict-project-context-test--with-project root
    (let ((nested (expand-file-name "src/lib/code.el" root))
          (sibling (expand-file-name "docs/AGENTS.md" root)))
      (benedict-project-context-test--write
       (expand-file-name "AGENTS.md" root) "root rule")
      (benedict-project-context-test--write
       (expand-file-name "src/AGENTS.md" root) "source rule")
      (benedict-project-context-test--write sibling "docs rule")
      (benedict-project-context-test--write nested "code")
      (let* ((session (benedict-project-context-test--session root))
             (records (benedict-project-refresh-instructions session nested)))
        (should (equal (mapcar (lambda (record) (plist-get record :text)) records)
                       '("root rule" "source rule")))
        (should-not (seq-some
                     (lambda (record)
                       (equal (plist-get record :path) (file-truename sibling)))
                     (benedict-project-active-instructions session)))))))

(ert-deftest benedict-project-instruction-refresh-replaces-model-context ()
  "A changed instruction gets a new identity and supersedes its old note."
  (benedict-project-context-test--with-project root
    (let ((instructions (expand-file-name "AGENTS.md" root)))
      (benedict-project-context-test--write instructions "first")
      (let* ((session (benedict-project-context-test--session root))
             (first (car (benedict-project-active-instructions session))))
        (benedict-project-context-test--write instructions "second")
        (let* ((second (car (benedict-project-refresh-instructions session root)))
               (context (benedict-hook-filter
                         session 'benedict-context-filter-functions
                         (seq-filter #'benedict-entry-context-p
                                     (benedict-session-path session))
                         session)))
          (should-not (equal (plist-get first :identity)
                             (plist-get second :identity)))
          (should (= (length context) 1))
          (should (string-match-p "second" (benedict-entry-text (car context)))))))))

(ert-deftest benedict-project-instructions-are-session-scoped ()
  "Two project sessions cannot see one another's roots or instructions."
  (benedict-project-context-test--with-project first-root
    (benedict-project-context-test--with-project second-root
      (benedict-project-context-test--write
       (expand-file-name "AGENTS.md" first-root) "first project")
      (benedict-project-context-test--write
       (expand-file-name "AGENTS.md" second-root) "second project")
      (let ((first (benedict-project-context-test--session first-root))
            (second (benedict-project-context-test--session second-root)))
        (should (equal (mapcar (lambda (record) (plist-get record :text))
                               (benedict-project-active-instructions first))
                       '("first project")))
        (should (equal (mapcar (lambda (record) (plist-get record :text))
                               (benedict-project-active-instructions second))
                       '("second project")))
        (should-error
         (benedict-project-refresh-instructions first second-root)
         :type 'benedict-project-error)))))

(ert-deftest benedict-chat-region-attachment-captures-unsaved-selection ()
  "A region snapshot contains selected buffer text before it reaches disk."
  (benedict-project-context-test--with-project root
    (let* ((path (expand-file-name "source.el" root))
           (buffer (find-file-noselect path))
           (session (benedict-project-context-test--session root)))
      (unwind-protect
          (with-current-buffer buffer
            (erase-buffer)
            (insert "disk prefix UNSAVED selection suffix")
            (let* ((start (progn (goto-char (point-min))
                                 (search-forward "UNSAVED")
                                 (match-beginning 0)))
                   (end (progn (search-forward "selection") (match-end 0)))
                   (entry (benedict-chat-attach-region session buffer start end))
                   (meta (benedict-entry-meta-get entry
                                                  :benedict-editor-attachment)))
              (should (string-match-p "UNSAVED selection"
                                      (benedict-entry-text entry)))
              (should (eq (plist-get meta :kind) 'region))
              (should (equal (plist-get meta :path) (file-truename path)))
              (should (= (length (plist-get meta :identity)) 64))))
        (set-buffer-modified-p nil)
        (kill-buffer buffer)))))

(ert-deftest benedict-chat-buffer-and-diagnostics-are-explicit-snapshots ()
  "Buffer and Flymake commands attach bounded current editor state."
  (benedict-project-context-test--with-project root
    (let* ((path (expand-file-name "source.el" root))
           (buffer (find-file-noselect path))
           (session (benedict-project-context-test--session root)))
      (unwind-protect
          (with-current-buffer buffer
            (erase-buffer)
            (insert "unsaved buffer")
            (let ((entry (benedict-chat-attach-buffer session buffer)))
              (should (string-match-p "unsaved buffer"
                                      (benedict-entry-text entry)))
              (should (eq (plist-get
                           (benedict-entry-meta-get
                            entry :benedict-editor-attachment)
                           :kind)
                          'buffer)))
            (let ((diagnostic (flymake-make-diagnostic
                               buffer 1 8 :error "broken form")))
              (cl-letf (((symbol-function 'flymake-diagnostics)
                         (lambda (&rest _) (list diagnostic))))
                (let ((entry (benedict-chat-attach-diagnostics session buffer)))
                  (should (string-match-p ":error 1-8: broken form"
                                          (benedict-entry-text entry)))
                  (should (eq (plist-get
                               (benedict-entry-meta-get
                                entry :benedict-editor-attachment)
                               :kind)
                              'diagnostics))))))
        (set-buffer-modified-p nil)
        (kill-buffer buffer)))))

(ert-deftest benedict-project-snapshot-enforces-project-and-size-boundaries ()
  "Attachments cannot cross roots or silently exceed the advertised limit."
  (benedict-project-context-test--with-project root
    (benedict-project-context-test--with-project outside
      (let ((session (benedict-project-context-test--session root)))
        (should-error
         (benedict-project-attach-snapshot
          session "x" :source (expand-file-name "other" outside)
          :kind 'buffer :revision 1)
         :type 'benedict-project-error)
        (should-error
         (benedict-project-attach-snapshot
          session "long" :source (expand-file-name "inside" root)
          :kind 'buffer :revision 1 :byte-limit 3)
         :type 'benedict-project-context-too-large)))))

(provide 'benedict-project-context-test)
;;; benedict-project-context-test.el ends here
