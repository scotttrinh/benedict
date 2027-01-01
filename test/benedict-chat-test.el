;;; benedict-chat-test.el --- Chat frontend render contract  -*- lexical-binding: t; -*-

;;; Commentary:

;; Phase 5's exit criterion (SPEC-001 14): streaming renders incrementally,
;; branch siblings are visible and navigable, and the whole frontend is built on
;; the published API of 4.1 and the hooks of 4.4.  The criterion tests are
;; `benedict-chat-streams-a-partial-message-before-it-completes' and
;; `benedict-chat-branch-siblings-are-visible-and-navigable'.
;;
;; Assertions are on the mounted buffer, which is where the pre-reset suite
;; learned the only useful coverage lived: per-component render snapshots were
;; deleted across five commits for catching nothing.
;;
;; There is deliberately no `vui-flush-sync' anywhere here.  The chat buffer is
;; written by `vui-stream', whose appends and updates hit the buffer
;; synchronously rather than scheduling a render, so the buffer is already
;; current when a hook returns.  Worse, `vui--root-instance' is BUFFER-LOCAL, so
;; a flush issued inside the chat buffer would force a full root re-render --
;; which re-emits content items and drops component rows.  Flushing here would
;; not synchronize the assertions; it would corrupt what they assert on.

;;; Code:

(require 'autorevert)
(require 'ert)
(require 'test-helper)
(require 'benedict-distro)
(require 'vui)
(require 'treesit)

(defmacro benedict-chat-test--installed (&rest body)
  "Run BODY with the chat renderer subscribed, unsubscribing afterwards."
  (declare (indent 0) (debug t))
  `(unwind-protect (progn (benedict-chat-install) ,@body)
     (benedict-chat-uninstall)))

(defmacro benedict-chat-test--with-buffer (session-form &rest body)
  "Bind `session' and `buffer' from SESSION-FORM and run BODY, then clean up."
  (declare (indent 1) (debug t))
  `(let* ((session ,session-form)
          (buffer (benedict-chat-for-session session)))
     (unwind-protect (progn ,@body)
       (benedict-chat-detach session)
       (when (buffer-live-p buffer) (kill-buffer buffer)))))

(defun benedict-chat-test--text (buffer)
  "Return BUFFER's contents.  No flush: see this file's commentary."
  (with-current-buffer buffer (buffer-substring-no-properties
                               (point-min) (point-max))))

(defun benedict-chat-test--echo-tool ()
  "Register a tool echoing its `text' argument."
  (benedict-tool-register
   (benedict-tool-create
    :id 'benedict-chat-test-echo
    :description "Echo the text back."
    :parameters '((text :type string :required t))
    :sync t
    :handler (lambda (invocation)
               (benedict-tool-result
                :content (concat "tool result: " (benedict-tool-arg invocation :text)))))))

(defun benedict-chat-test--faces-on (buffer string)
  "Return the `face' property where STRING first occurs in BUFFER, or nil."
  (with-current-buffer buffer
    (save-excursion
      (goto-char (point-min))
      (when (search-forward string nil t)
        (get-text-property (match-beginning 0) 'face)))))

(ert-deftest benedict-chat-retry-command-retries-the-current-failure ()
  "The chat command delegates an eligible buffer session to visible retry."
  (benedict-test-with-clean-registries
    (benedict-test-with-manual-defer
      (benedict-chat-test--with-buffer
          (benedict-test-session
           '(((:error :reason error :message "failed"))
             ((:text "retried"))))
        (benedict-session-submit session "go")
        (benedict-test-drain)
        (with-current-buffer buffer (benedict-chat-retry))
        (benedict-test-drain)
        (should (equal (benedict-entry-text
                        (car (last (benedict-session-path session))))
                       "retried"))))))

(ert-deftest benedict-chat-retry-command-reports-ineligible-state ()
  "A non-failed head produces the retry extension's clear user error."
  (benedict-test-with-clean-registries
    (benedict-chat-test--with-buffer
        (benedict-test-session '(((:text "unused"))))
      (should-error (with-current-buffer buffer (benedict-chat-retry))
                    :type 'user-error))))

(ert-deftest benedict-chat-binds-visible-retry ()
  "C-c C-r invokes the explicit visible retry command."
  (should (eq (lookup-key benedict-chat-mode-map (kbd "C-c C-r"))
              #'benedict-chat-retry)))

(ert-deftest benedict-chat-navigates-completed-stream-and-redraw-safely ()
  "Follow only safe assistant references, using the captured project root."
  (let* ((root (make-temp-file "benedict-nav-root-" t))
         (outside (make-temp-file "benedict-nav-outside-" t))
         (target (expand-file-name "src/file.el" root))
         (external (expand-file-name "secret.el" outside))
         (visited nil))
    (unwind-protect
        (progn
          (make-directory (file-name-directory target) t)
          (with-temp-file target (insert "one\ntwo\nthree\n"))
          (with-temp-file external (insert "outside\n"))
          (make-symbolic-link external (expand-file-name "link.el" root))
          (benedict-test-with-clean-registries
            (benedict-chat-test--installed
              (benedict-test-with-manual-defer
                (benedict-chat-test--with-buffer
                    (benedict-test-session
                     '(((:type :start)
                        (:type :block-start :index 0 :block-type text)
                        (:type :block-delta :index 0 :delta "See src/fi")
                        (:type :block-delta :index 0 :delta "le.el:2 missing.el:1 ../secret.el:1 link.el:1 /ssh:host:/secret:1 src/file.el:999999999999999999999")
                        (:type :block-end :index 0)
                        (:type :done :reason stop))))
                  (benedict-session-put session :benedict-project-root root)
                  (with-current-buffer buffer (setq default-directory outside))
                  (let ((original (symbol-function 'find-file)))
                    (cl-letf (((symbol-function 'find-file)
                               (lambda (&rest args) (push (car args) visited)
                                 (apply original args))))
                      (benedict-session-submit session "User src/file.el:2")
                      (benedict-test-drain)
                      (should-not visited)
                      (should-not (get-file-buffer target))
                      (save-window-excursion
                        (switch-to-buffer buffer)
                        (dolist (redraw '(nil t))
                          (when redraw
                            (benedict-chat-revert)
                            (should (= (length visited) 1)))
                          (goto-char (point-min))
                          (search-forward "See src/file.el:2")
                          (backward-char 2)
                          (call-interactively (key-binding (kbd "C-c C-o")))
                          (should (equal (file-truename buffer-file-name)
                                         (file-truename target)))
                          (should (= (line-number-at-pos) 2))
                          (if redraw
                              (progn
                                (should (buffer-modified-p))
                                (should (save-excursion
                                          (goto-char (point-min))
                                          (looking-at "modified one"))))
                            (goto-char (point-min))
                            (insert "modified ")
                            (goto-char (point-min))
                            (forward-line 2)
                            (narrow-to-region (point) (point-max)))
                          (switch-to-buffer buffer))
                        (dolist (reference '("missing.el:1" "../secret.el:1"
                                             "link.el:1" "/ssh:host:/secret:1"
                                             "src/file.el:999999999999999999999"))
                          (goto-char (point-min))
                          (search-forward reference)
                          (backward-char 1)
                          (should-error (call-interactively (key-binding (kbd "C-c C-o")))
                                        :type 'user-error))
                        (goto-char (point-min))
                        (search-forward "User src/file.el:2")
                        (backward-char 1)
                        (should-error (call-interactively (key-binding (kbd "C-c C-o")))
                                      :type 'user-error)
                        (should (= (length visited) 2))))))))))
      (when-let* ((buffer (get-file-buffer target)))
        (with-current-buffer buffer (set-buffer-modified-p nil))
        (kill-buffer buffer))
      (delete-directory root t)
      (delete-directory outside t))))

(ert-deftest benedict-chat-reference-large-and-absent-lines ()
  "Large valid lines work; absent lines and bignums signal `user-error'."
  (let* ((root (make-temp-file "benedict-nav-lines-" t))
         (target (expand-file-name "large.txt" root))
         (visits 0))
    (unwind-protect
        (progn
          (with-temp-file target (insert (make-string 1000000 ?\n) "last"))
          (benedict-test-with-clean-registries
            (let ((session (benedict-session-create)))
              (benedict-session-put session :benedict-project-root root)
              (benedict-session-append
               session (benedict-entry-create
                        :role 'assistant
                        :content (concat "large.txt:1000001 large.txt:1000002 "
                                         "large.txt:999999999999999999999")))
              (let ((buffer (benedict-chat-for-session session))
                    (original (symbol-function 'find-file)))
                (unwind-protect
                    (cl-letf (((symbol-function 'find-file)
                               (lambda (&rest args)
                                 (cl-incf visits)
                                 (apply original args))))
                      (save-window-excursion
                        (switch-to-buffer buffer)
                        (goto-char (point-min))
                        (search-forward "large.txt:1000001")
                        (backward-char 1)
                        (call-interactively (key-binding (kbd "C-c C-o")))
                        (should (= (line-number-at-pos (point) t) 1000001))
                        (should (looking-at "last"))
                        (switch-to-buffer buffer)
                        (goto-char (point-min))
                        (search-forward "large.txt:1000002")
                        (backward-char 1)
                        (should-error (call-interactively (key-binding (kbd "C-c C-o")))
                                      :type 'user-error)
                        (switch-to-buffer buffer)
                        (goto-char (point-min))
                        (search-forward "large.txt:999999999999999999999")
                        (backward-char 1)
                        (should-error (call-interactively (key-binding (kbd "C-c C-o")))
                                      :type 'user-error)
                        (should (= visits 2))))
                  (benedict-chat-detach session)
                  (when (buffer-live-p buffer) (kill-buffer buffer)))))))
      (when-let* ((buffer (get-file-buffer target))) (kill-buffer buffer))
      (delete-directory root t))))

(ert-deftest benedict-chat-reference-target-boundaries ()
  "Resolve only existing local project files, including safe internal links."
  (let* ((root (make-temp-file "benedict-nav-table-" t))
         (outside (make-temp-file "benedict-nav-other-" t))
         (file (expand-file-name "nested/file.el" root)))
    (unwind-protect
        (progn
          (make-directory (file-name-directory file) t)
          (with-temp-file file (insert "data"))
          (with-temp-file (expand-file-name "file.el" outside) (insert "secret"))
          (make-symbolic-link file (expand-file-name "inside.el" root))
          (make-symbolic-link outside (expand-file-name "escape" root))
          (dolist (case `(("nested/file.el" . t) ("./nested/file.el" . t)
                          ("inside.el" . t) ("missing.el" . nil)
                          ("nested" . nil) ("escape/file.el" . nil)
                          ("../file.el" . nil) ("nested/../../file.el" . nil)
                          ("nested/../nested/file.el" . nil)
                          (,file . nil) ("~/file.el" . nil)
                          ("/ssh:host:/file.el" . nil)
                          ("/sudo::/file.el" . nil) ("foo:bar" . nil)))
            (ert-info ((format "reference %S" (car case)))
              (should (eq (not (null (benedict-chat--reference-target root (car case))))
                          (cdr case)))))
          (cl-letf (((symbol-function 'file-truename)
                     (lambda (&rest _) (error "Remote name reached file access")))
                    ((symbol-function 'file-regular-p)
                     (lambda (&rest _) (error "Remote name reached file access"))))
            (dolist (case `((,root . "/ssh:host:/file.el")
                            ("/ssh:host:/root" . "file.el")
                            (,root . "../file.el")))
              (should-not (benedict-chat--reference-target (car case) (cdr case))))))
      (delete-directory root t)
      (delete-directory outside t))))

;;;; Exit criterion: streaming renders incrementally

(ert-deftest benedict-chat-streams-a-partial-message-before-it-completes ()
  "A partial message is in the buffer before the full one is.

The negative half is the load-bearing half: asserting only that the final
text arrives would pass just as well against a renderer that waited for
the stream to close and drew it once."
  (benedict-test-with-clean-registries
    (benedict-chat-test--installed
      (benedict-test-with-manual-defer
        (benedict-chat-test--with-buffer
            (benedict-test-session
             '(((:type :start)
                (:type :block-start :index 0 :block-type text)
                (:type :block-delta :index 0 :delta "Hello")
                (:type :block-delta :index 0 :delta " there")
                (:type :block-end :index 0)
                (:type :done :reason stop))))
          (benedict-session-submit session "Hi")
          ;; Catch the moment the first delta has landed and the second has not.
          (should (benedict-test-run-until
                   (lambda ()
                     (let ((text (benedict-chat-test--text buffer)))
                       (and (string-match-p "Hello" text)
                            (not (string-match-p "Hello there" text)))))))
          (benedict-test-drain)
          (let ((text (benedict-chat-test--text buffer)))
            (should (string-match-p "Hello there" text))
            (should (string-match-p "you" text))
            (should (string-match-p "assistant" text))))))))

(ert-deftest benedict-chat-streaming-does-not-rebuild-the-buffer ()
  "A delta leaves earlier text untouched, proving the re-render is scoped.

A marker in an already-rendered region is the assertion: an erase-and-
rebuild commit would strand it, so this fails loudly on exactly the
regression that made the pre-reset frontend unusable.  It is structural
and deterministic -- no timing, no threshold, nothing machine-dependent."
  (benedict-test-with-clean-registries
    (benedict-chat-test--installed
      (benedict-test-with-manual-defer
        (benedict-chat-test--with-buffer
            (benedict-test-session
             (list '((:text "First answer."))
                   (append '((:type :start)
                             (:type :block-start :index 0 :block-type text))
                           (make-list 40 '(:type :block-delta :index 0
                                                 :delta "token "))
                           '((:type :block-end :index 0)
                             (:type :done :reason stop)))))
          (benedict-session-submit session "one")
          (benedict-test-drain)
          (let ((marker (with-current-buffer buffer
                          (save-excursion
                            (goto-char (point-min))
                            (should (search-forward "First answer." nil t))
                            (copy-marker (match-beginning 0))))))
            (benedict-session-submit session "two")
            (benedict-test-drain)
            (should (marker-position marker))
            (with-current-buffer buffer
              (should (string-prefix-p
                       "First answer."
                       (buffer-substring-no-properties
                        (marker-position marker)
                        (min (point-max) (+ (marker-position marker) 13))))))))))))

;;;; Exit criterion: branch siblings are visible and navigable

(ert-deftest benedict-chat-branch-siblings-are-visible-and-navigable ()
  "Two branches from one fork point render an affordance and can be cycled."
  (benedict-test-with-clean-registries
    (benedict-chat-test--installed
      (benedict-test-with-manual-defer
        (benedict-chat-test--with-buffer
            (benedict-test-session
             '(((:text "Branch one."))
               ((:text "Branch two."))))
          (benedict-session-submit session "go")
          (benedict-test-drain)
          (let* ((path (benedict-session-path session))
                 (user-entry (seq-find #'benedict-entry-user-p path)))
            ;; Fork back to the user entry and answer it a second time.
            (benedict-session-fork session (benedict-entry-id user-entry))
            (benedict-session-submit session nil)
            (benedict-test-drain)
            (let ((text (benedict-chat-test--text buffer)))
              (should (string-match-p "Branch two." text))
              (should (string-match-p "\\[2/2\\]" text)))
            ;; Cycle back to the first branch.
            (with-current-buffer buffer (benedict-chat-previous-sibling))
            (let ((text (benedict-chat-test--text buffer)))
              (should (string-match-p "Branch one." text))
              (should-not (string-match-p "Branch two." text))
              (should (string-match-p "\\[1/2\\]" text)))))))))

;;;; Tool calls, aborts, and isolation

(ert-deftest benedict-chat-renders-a-tool-call-and-its-result ()
  "A tool call and the result answering it both reach the buffer."
  (benedict-test-with-clean-registries
    (benedict-chat-test--echo-tool)
    (benedict-test-with-manual-defer
      (benedict-chat-test--with-buffer
          (benedict-test-session
           '(((:tool-call benedict-chat-test-echo (:text "pong")))
             ((:text "It said pong.")))
           :tools '(benedict-chat-test-echo))
        (benedict-session-submit session "call it")
        (benedict-test-drain)
        (let ((text (benedict-chat-test--text buffer)))
          (should (string-match-p "benedict-chat-test-echo" text))
          (should (string-match-p "tool result: pong" text))
          (should (string-match-p "It said pong." text)))))))

(ert-deftest benedict-chat-renders-an-aborted-turn ()
  "Aborting mid-stream leaves a terminal entry visible in the buffer."
  (benedict-test-with-clean-registries
    (benedict-chat-test--installed
      (benedict-test-with-manual-defer
        (benedict-chat-test--with-buffer
            (benedict-test-session
             '(((:type :start)
                (:type :block-start :index 0 :block-type text)
                (:type :block-delta :index 0 :delta "Partial")
                (:type :block-delta :index 0 :delta " more")
                (:type :block-end :index 0)
                (:type :done :reason stop))))
          (benedict-session-submit session "go")
          (should (benedict-test-run-until
                   (lambda ()
                     (string-match-p "Partial" (benedict-chat-test--text buffer)))))
          (benedict-session-abort session)
          (benedict-test-drain)
          (should (eq (benedict-session-state session) 'idle))
          (let ((text (benedict-chat-test--text buffer)))
            (should (string-match-p "Partial" text))
            (should (string-match-p "aborted" text))))))))

(ert-deftest benedict-chat-keeps-two-sessions-in-their-own-buffers ()
  "A delta in one session's buffer does not reach another's.

The handlers are global, so this is what the weak session-to-buffer map
buys: a session with no attached buffer is a no-op, and a session with one
never writes into someone else's."
  (benedict-test-with-clean-registries
    (benedict-chat-test--installed
      (benedict-test-with-manual-defer
        (benedict-chat-test--with-buffer
            (benedict-test-session '(((:text "From session one."))))
          (let* ((other (benedict-test-session '(((:text "From session two.")))))
                 (other-buffer (benedict-chat-for-session other)))
            (unwind-protect
                (progn
                  (benedict-session-submit session "one")
                  (benedict-test-drain)
                  (benedict-session-submit other "two")
                  (benedict-test-drain)
                  (let ((first (benedict-chat-test--text buffer))
                        (second (benedict-chat-test--text other-buffer)))
                    (should (string-match-p "From session one." first))
                    (should-not (string-match-p "From session two." first))
                    (should (string-match-p "From session two." second))
                    (should-not (string-match-p "From session one." second))))
              (benedict-chat-detach other)
              (when (buffer-live-p other-buffer) (kill-buffer other-buffer)))))))))

;;;; Component rows survive a redraw

(ert-deftest benedict-chat-revert-keeps-component-rows ()
  "\\`g' rebuilds from the transcript rather than re-rendering the root.

`vui-mode' binds \\`g' to `vui-refresh', which schedules a root re-render;
`vui--stream-render' re-emits content items but SKIPS component rows, so
that path would faithfully redraw the prose and silently drop every tool
card.  Asserting on text alone cannot see the difference, which is why
this asserts on a row's content specifically."
  (benedict-test-with-clean-registries
    (benedict-chat-test--echo-tool)
    (benedict-chat-test--installed
      (benedict-test-with-manual-defer
        (benedict-chat-test--with-buffer
            (benedict-test-session
             '(((:tool-call benedict-chat-test-echo (:text "pong")))
               ((:text "Done.")))
             :tools '(benedict-chat-test-echo))
          (benedict-session-submit session "call it")
          (benedict-test-drain)
          (should (string-match-p "benedict-chat-test-echo"
                                  (benedict-chat-test--text buffer)))
          (should (eq (lookup-key benedict-chat-mode-map (kbd "g"))
                      #'benedict-chat-revert))
          (with-current-buffer buffer (benedict-chat-revert))
          (let ((text (benedict-chat-test--text buffer)))
            (should (string-match-p "benedict-chat-test-echo" text))
            (should (string-match-p "Done." text))))))))

;;;; Markdown fontification

(ert-deftest benedict-chat-fontifies-markdown-and-leaves-the-chrome-alone ()
  "Markdown reaches distinct prose blocks and stops at the role header."
  (benedict-test-with-clean-registries
    (benedict-chat-test--installed
      (benedict-test-with-manual-defer
        (benedict-chat-test--with-buffer
            (benedict-test-session '(((:text "a **bold** word")
                                      (:text "a [link](https://example.org)"))))
          (benedict-session-submit session "Hi")
          (benedict-test-drain)
          (should (memq 'markdown-ts-bold
                        (ensure-list (benedict-chat-test--faces-on buffer "bold"))))
          (should (memq 'markdown-ts-link
                        (ensure-list (benedict-chat-test--faces-on buffer "link"))))
          (should (eq 'benedict-chat-assistant
                      (benedict-chat-test--faces-on buffer "assistant"))))))))

(ert-deftest benedict-chat-defers-markdown-until-the-block-closes ()
  "Half a construct is left unstyled; the whole one is styled when it lands.

The negative half is what pins the design down: fontifying as text
arrives would style a lone \"**\" as markup, and an unclosed fence would
style the rest of the message as code until its partner turned up."
  (benedict-test-with-clean-registries
    (benedict-chat-test--installed
      (benedict-test-with-manual-defer
        (benedict-chat-test--with-buffer
            (benedict-test-session
             '(((:type :start)
                (:type :block-start :index 0 :block-type text)
                (:type :block-delta :index 0 :delta "a **bo")
                (:type :block-delta :index 0 :delta "ld** word")
                (:type :block-end :index 0)
                (:type :done :reason stop))))
          (benedict-session-submit session "Hi")
          ;; Catch the moment the opening delimiter has landed unpaired.
          (should (benedict-test-run-until
                   (lambda ()
                     (let ((text (benedict-chat-test--text buffer)))
                       (and (string-match-p "\\*\\*bo" text)
                            (not (string-match-p "bold" text)))))))
          (should-not (benedict-chat-test--faces-on buffer "**bo"))
          (benedict-test-drain)
          (should (memq 'markdown-ts-bold
                        (ensure-list (benedict-chat-test--faces-on buffer "bold")))))))))

(ert-deftest benedict-chat-fontifies-a-fence-reassembled-from-deltas ()
  "A fenced block whose delimiters arrived in pieces is still code."
  (benedict-test-with-clean-registries
    (benedict-chat-test--installed
      (benedict-test-with-manual-defer
        (benedict-chat-test--with-buffer
            (benedict-test-session
             '(((:type :start)
                (:type :block-start :index 0 :block-type text)
                (:type :block-delta :index 0 :delta "```eli")
                (:type :block-delta :index 0 :delta "sp\n(message \"fenced\")\n``")
                (:type :block-delta :index 0 :delta "`\n")
                (:type :block-end :index 0)
                (:type :done :reason stop))))
          (benedict-session-submit session "Hi")
          (should (benedict-test-run-until
                   (lambda ()
                     (string-match-p "(message"
                                     (benedict-chat-test--text buffer)))))
          (benedict-test-drain)
          (should (memq 'markdown-ts-delimiter
                        (ensure-list (benedict-chat-test--faces-on buffer "```elisp"))))
          (should (memq 'markdown-ts-code-block
                        (ensure-list (benedict-chat-test--faces-on buffer "(message"))))
          (should-not (memq 'font-lock-string-face
                            (ensure-list (benedict-chat-test--faces-on buffer "fenced"))))
          (should (memq 'markdown-ts-language-keyword
                        (ensure-list (benedict-chat-test--faces-on buffer "elisp")))))))))

(ert-deftest benedict-chat-does-not-invoke-modes-named-by-fences ()
  "Fenced model output cannot run an Emacs mode or change global mode state."
  (let ((markdown-ts-fontify-code-blocks-natively t)
        (auto-save-visited-mode nil)
        (global-auto-revert-mode t)
        calls)
    (cl-letf (((symbol-function 'auto-save-visited-mode)
               (lambda (&rest _) (push 'auto-save-visited-mode calls)))
              ((symbol-function 'global-auto-revert-mode)
               (lambda (&rest _) (push 'global-auto-revert-mode calls)))
              ((symbol-function 'emacs-lisp-mode)
               (lambda (&rest _) (push 'emacs-lisp-mode calls))))
      (benedict-test-with-clean-registries
        (benedict-chat-test--installed
          (benedict-test-with-manual-defer
            (benedict-chat-test--with-buffer
                (benedict-test-session
                 `(((:text ,(concat "```auto-save-visited\nfirst fence\n```\n\n"
                                    "```global-auto-revert\nsecond fence\n```\n\n"
                                    "```elisp\nthird fence\n```\n")))))
              (benedict-session-submit session "Hi")
              (benedict-test-drain)
              (dolist (body '("first fence" "second fence" "third fence"))
                (should (memq 'markdown-ts-code-block
                              (ensure-list (benedict-chat-test--faces-on buffer body)))))
              (should-not calls)
              (should-not auto-save-visited-mode)
              (should global-auto-revert-mode))))))))

(ert-deftest benedict-chat-keeps-markdown-readable-without-the-inline-parser ()
  "Missing grammars leave plain text and never launch a grammar installer."
  (let ((original (symbol-function 'treesit-language-available-p))
        (treesit-auto-install-grammar 'always))
    (cl-letf (((symbol-function 'treesit-language-available-p)
               (lambda (language &optional detail)
                 (unless (eq language 'markdown-inline)
                   (funcall original language detail))))
              ((symbol-function 'treesit-install-language-grammar)
               (lambda (&rest _) (ert-fail "Chat tried to install a parser"))))
      (benedict-test-with-clean-registries
        (benedict-chat-test--installed
          (benedict-test-with-manual-defer
            (benedict-chat-test--with-buffer
                (benedict-test-session '(((:text "a **plain** word"))))
              (benedict-session-submit session "Hi")
              (benedict-test-drain)
              (should (string-search "a **plain** word"
                                     (benedict-chat-test--text buffer)))
              (should-not (benedict-chat-test--faces-on buffer "plain")))))))))

;;;; Installation is idempotent

(ert-deftest benedict-chat-open-reuses-live-stream-and-ignores-headless-sessions ()
  "Reopening a streaming chat preserves it and never attaches headless sessions."
  (benedict-test-with-clean-registries
    (benedict-test-with-manual-defer
      (let ((headless (benedict-test-session '(((:text "headless reply"))))))
        (should-not (memq #'benedict-chat-on-entry-update
                          benedict-entry-update-functions))
        (benedict-session-submit headless "headless prompt")
        (benedict-test-drain)
        (should-not (benedict-chat-buffer-for-session headless))
        (benedict-chat-test--with-buffer
            (benedict-test-session
             '(((:type :start)
                (:type :block-start :index 0 :block-type text)
                (:type :block-delta :index 0 :delta "Live")
                (:type :block-delta :index 0 :delta " reply")
                (:type :block-end :index 0)
                (:type :done :reason stop))))
          (benedict-session-submit session "visible prompt")
          (should (benedict-test-run-until
                   (lambda () (string-search "Live" (benedict-chat-test--text buffer)))))
          (let ((marker (with-current-buffer buffer
                          (goto-char (point-min))
                          (should (search-forward "visible prompt" nil t))
                          (copy-marker (match-beginning 0)))))
            (dotimes (_ 3) (should (eq buffer (benedict-chat-for-session session))))
            (should (= 1 (seq-count (lambda (fn) (eq fn #'benedict-chat-on-entry-update))
                                    benedict-entry-update-functions)))
            (benedict-test-drain)
            (let ((other (benedict-test-session '(((:text "other headless reply"))))))
              (benedict-session-submit other "other headless prompt")
              (benedict-test-drain)
              (should-not (benedict-chat-buffer-for-session other))
              (should (equal "other headless reply"
                             (benedict-entry-text
                              (car (last (benedict-session-path other)))))))
            (let ((text (benedict-chat-test--text buffer)))
              (should (string-search "Live reply" text))
              (should-not (string-search "other headless reply" text))
              (should-not (string-search "headless reply" text)))
            (with-current-buffer buffer
              (should (equal "visible prompt"
                             (buffer-substring-no-properties marker (+ marker 14)))))
            (should-not (benedict-chat-buffer-for-session headless))
            (set-marker marker nil)))))))

(ert-deftest benedict-chat-install-is-idempotent ()
  "Installing twice subscribes each handler once, per SPEC-001 9.2."
  (benedict-test-with-clean-registries
    (benedict-chat-test--installed
      (benedict-chat-install)
      (should (= 1 (seq-count (lambda (fn) (eq fn #'benedict-chat-on-entry-update))
                              benedict-entry-update-functions)))
      (should (= 1 (seq-count (lambda (fn) (eq fn #'benedict-chat-on-retry-pending-change))
                              benedict-retry-pending-change-functions)))
      (should (= 1 (seq-count (lambda (fn) (eq fn #'benedict-chat-on-compact-state-change))
                              benedict-compact-state-change-functions))))))

(ert-deftest benedict-chat-shows-provider-approval-tool-and-stop ()
  "Show each stage of a dispatch without disclosing private arguments."
  (benedict-test-with-clean-registries
    (let ((root (make-temp-file "benedict-chat-project-" t)) done)
      (unwind-protect
          (progn
            (benedict-tool-register
             (benedict-tool-create
              :id 'process-wait :description "Wait" :sync nil
              :parameters '((job_id :type string :required t)
                            (secret :type string :required t))
              :handler (lambda (_invocation callback) (setq done callback))))
            (benedict-test-with-manual-defer
              (let* ((session (benedict-test-session
                               '(((:tool-call process-wait
                                   (:job_id "job-123" :secret "PRIVATE-COMMAND")))
                                 ((:text "finished")))
                               :tools '(process-wait)))
                     (model-id (benedict-model-id (benedict-session-model session)))
                     buffer)
                (benedict-session-put session :benedict-project-root root)
                (benedict-approvals-attach session root '((read . ask)))
                (unwind-protect
                    (progn
                      (setq buffer (benedict-chat-for-session session))
                      (with-current-buffer buffer
                        (should (string-search (file-name-nondirectory root)
                                               (benedict-test-header)))
                        (should (string-search root (benedict-test-header-help)))
                        (should (string-search model-id (benedict-test-header))))
                      (benedict-session-submit session "go")
                      (should (benedict-test-run-until
                               (lambda () (eq (benedict-session-state session)
                                              'provider-wait))))
                      (with-current-buffer buffer
                        (should (string-search "Waiting for provider" (benedict-test-header-help))))
                      (benedict-test-drain)
                      (with-current-buffer buffer
                        (should (string-search "⚠ 1" (benedict-test-header)))
                        (should (string-search "approval" (benedict-test-header-help)))
                        (should-not (string-search "PRIVATE-COMMAND" (concat (benedict-test-header)
                                                                 (benedict-test-header-help))))
                        (goto-char (point-min))
                        (should (search-forward "Approve once" nil t))
                        (button-activate (button-at (match-beginning 0))))
                      (benedict-test-drain)
                      (should done)
                      (with-current-buffer buffer
                        (should (string-search "Running process-wait job-123"
                                               (benedict-test-header-help)))
                        (should-not (string-search "PRIVATE-COMMAND" (concat (benedict-test-header)
                                                                 (benedict-test-header-help)))))
                      (benedict-session-abort session)
                      (benedict-test-drain)
                      (with-current-buffer buffer
                        (should (string-search "Stopped: aborted" (benedict-test-header-help)))))
                  (when (buffer-live-p buffer) (kill-buffer buffer))))))
        (delete-directory root t)))))

(ert-deftest benedict-chat-expands-the-complete-failure-result ()
  "A long failure stays compact until expanded, without invoking the tool again."
  (benedict-test-with-clean-registries
    (let ((calls 0)
          (output (concat (make-string 21000 ?x) " END-OF-OUTPUT exit-status: 17")))
      (benedict-tool-register
       (benedict-tool-create
        :id 'benedict-chat-test-fail :description "Fail" :parameters nil :sync t
        :handler (lambda (_invocation)
                   (cl-incf calls)
                   (benedict-tool-result-error output))))
      (benedict-test-with-manual-defer
        (benedict-chat-test--with-buffer
            (benedict-test-session
             '(((:tool-call benedict-chat-test-fail nil)) ((:text "done")))
             :tools '(benedict-chat-test-fail))
          (benedict-session-submit session "go")
          (benedict-test-drain)
          (should (= calls 1))
          (with-current-buffer buffer
            (should-not (string-search "END-OF-OUTPUT" (buffer-string)))
            (goto-char (point-min))
            (should (search-forward "✗ benedict-chat-test-fail —" nil t))
            (let ((vui-render-delay nil))
              (should (vui-activate (match-beginning 0))))
            (should (string-search "END-OF-OUTPUT exit-status: 17" (buffer-string)))
            (should (= calls 1))))))))

(ert-deftest benedict-chat-process-result-opens-retained-output ()
  "A successful process-wait tool can report a failed job and retained output."
  (require 'benedict-artifacts)
  (benedict-test-with-clean-registries
    (let* ((benedict-artifacts-directory (make-temp-file "benedict-chat-artifacts-" t))
           (session (benedict-test-session nil))
           (artifact (concat (make-temp-name "job-") "-stdout.log"))
           (notes (generate-new-buffer (format "*Benedict output %s*" artifact)))
           buffer inspected)
      (unwind-protect
          (progn
            (with-current-buffer notes
              (text-mode)
              (insert "Unsaved personal notes")
              (set-buffer-modified-p t)
              (setq buffer-read-only t))
            (benedict-artifacts-create session artifact)
            (benedict-artifacts-append session artifact "prefix END-OF-RETAINED-OUTPUT")
            (benedict-session-append
             session
             (benedict-entry-create
              :role 'tool-result
              :content (benedict-block-tool-result
                        "call-1" 'process-wait
                        (prin1-to-string
                         (list :job-id "job-123" :status 'exited :exit-status 17
                               :stdout "prefix" :stdout-truncated t
                               :stdout-artifact artifact)))))
            (setq buffer (benedict-chat-for-session session))
            (with-current-buffer buffer
              (should-not (string-search "END-OF-RETAINED-OUTPUT" (buffer-string)))
              (goto-char (point-min))
              (should (search-forward "process-wait" nil t))
              (let ((vui-render-delay nil)) (should (vui-activate (match-beginning 0))))
              (should (string-search "exit 17" (buffer-string)))
              (should-not (string-search ":exit-status" (buffer-string)))
              (goto-char (point-min))
              (should (search-forward "View full stdout" nil t))
              (cl-letf (((symbol-function 'pop-to-buffer)
                         (lambda (target &rest _) (setq inspected target))))
                (let ((vui-render-delay nil)) (should (vui-activate (match-beginning 0))))))
            (with-current-buffer notes
              (should (equal (buffer-string) "Unsaved personal notes"))
              (should (eq major-mode 'text-mode))
              (should (buffer-modified-p))
              (should buffer-read-only))
            (should (buffer-live-p inspected))
            (should-not (eq inspected notes))
            (with-current-buffer inspected
              (should (string-search "END-OF-RETAINED-OUTPUT" (buffer-string)))))
        (when (buffer-live-p inspected)
          (with-current-buffer inspected (set-buffer-modified-p nil))
          (kill-buffer inspected))
        (when (buffer-live-p notes)
          (with-current-buffer notes (set-buffer-modified-p nil))
          (kill-buffer notes))
        (when (buffer-live-p buffer) (kill-buffer buffer))
        (delete-directory benedict-artifacts-directory t)))))

(ert-deftest benedict-chat-process-summaries-exclude-private-details ()
  "Process summaries never echo command, output, or malformed result details."
  (dolist (case '((process-start . "(:job-id \"PRIVATE-COMMAND\" :status running)")
                  (process-wait . "(:job-id \"job-123\" :status \"PRIVATE-COMMAND\")")
                  (process-inspect . "PRIVATE-COMMAND in an error")))
    (benedict-test-with-clean-registries
      (let ((session (benedict-test-session nil)) buffer)
        (unwind-protect
            (progn
              (benedict-session-append
               session (benedict-entry-create
                        :role 'tool-result
                        :content (benedict-block-tool-result "call" (car case) (cdr case))))
              (setq buffer (benedict-chat-for-session session))
              (should-not (string-search "PRIVATE-COMMAND" (benedict-chat-test--text buffer))))
          (when (buffer-live-p buffer) (kill-buffer buffer)))))))

(ert-deftest benedict-chat-set-title-edits-and-clears-the-title ()
  "The title command edits the current title, clears it, and redraws the header."
  (benedict-test-with-clean-registries
    (benedict-chat-test--with-buffer (benedict-test-session nil)
      (with-current-buffer buffer
        (let ((expected (benedict-test-header)) initial)
          (setq header-line-format "stale")
          (benedict-chat-set-title "  Planning ")
          (should (equal "Planning" (benedict-session-title session)))
          (should (string-search "Planning" (benedict-test-header)))
          (cl-letf (((symbol-function 'read-string)
                     (lambda (_prompt &optional input &rest _)
                       (setq initial input)
                       "Review")))
            (call-interactively #'benedict-chat-set-title))
          (should (equal "Planning" initial))
          (should (equal "Review" (benedict-session-title session)))
          (benedict-chat-set-title "")
          (should-not (benedict-session-title session))
          (should (equal expected (benedict-test-header))))))))

(defconst benedict-chat-test--tools (benedict-tool-list)
  "Tool objects loaded by the distro before registry isolation.")

(defmacro benedict-chat-test--with-stored-chat (turns &rest body)
  "Run BODY with SESSION and BUFFER for a stored chat replaying TURNS.
ROOT is its project and STORE its non-default store directory."
  (declare (indent 1) (debug t))
  `(benedict-test-with-clean-registries
     (dolist (tool benedict-chat-test--tools) (benedict-tool-register tool))
     (benedict-test-with-manual-defer
       (benedict-test-with-store-dir default-store
         (let* ((store (expand-file-name "custom-store/" default-store))
                (root (file-name-as-directory (make-temp-file "benedict-reopen-" t)))
                (model (benedict-provider-fake-model
                        (benedict-provider-fake-script ,turns)))
                (session (benedict-distro-new-session
                          :store-directory store :directory root :model model))
                (buffer (benedict-chat-for-session session)))
           (unwind-protect (with-current-buffer buffer ,@body)
             (when-let* ((live (benedict-store-live-session
                                (benedict-session-id session) store)))
               (ignore-errors (benedict-store-close-session live)))
             (when (buffer-live-p buffer) (kill-buffer buffer))
             (delete-directory root t)))))))

(ert-deftest benedict-chat-set-title-refuses-closed-sessions ()
  "A closed session cannot be retitled, and is refused before prompting."
  (benedict-chat-test--with-stored-chat nil
    (benedict-chat-set-title "Kept")
    (benedict-store-close-session session)
    (let ((head (benedict-session-head session)))
      (should (equal '(user-error "Session is closed")
                     (should-error (benedict-chat-set-title "Lost") :type 'user-error)))
      (cl-letf (((symbol-function 'read-string)
                 (lambda (&rest _) (error "Prompted for a closed session"))))
        (should-error (call-interactively #'benedict-chat-set-title) :type 'user-error))
      (should (equal head (benedict-session-head session)))
      (should (equal "Kept" (benedict-session-title session))))))

(ert-deftest benedict-chat-reopen-continues-in-the-same-buffer ()
  "Reopening rebinds the buffer to a live session that accepts new input."
  (benedict-chat-test--with-stored-chat '(((:text "reply before")) ((:text "reply after")))
    (benedict-chat-set-title "Ongoing")
    (benedict-chat-send "question before")
    (benedict-test-drain)
    (benedict-store-close-session session)
    (let ((inhibit-read-only t)) (goto-char (point-max)) (insert "STALE"))
    (setq header-line-format "stale")
    (let ((reopened (benedict-chat-reopen)))
      (should-not (eq session reopened))
      (should (equal (benedict-session-id session) (benedict-session-id reopened)))
      (should (eq reopened (benedict-store-live-session (benedict-session-id session) store)))
      (should (eq 'idle (benedict-session-state reopened)))
      (should (eq (benedict-session-model session) (benedict-session-model reopened)))
      (should (equal (benedict-session-get session :benedict-project-root)
                     (benedict-session-get reopened :benedict-project-root)))
      (should (equal "Ongoing" (benedict-session-title reopened)))
      (should (eq buffer (benedict-chat-buffer-for-session reopened)))
      (should (eq buffer (benedict-chat-for-session reopened)))
      (should-not (benedict-chat-buffer-for-session session))
      (should (equal (benedict-test-header (benedict-chat-header-line reopened))
                     (benedict-test-header)))
      (should (equal (benedict-test-header-help (benedict-chat-header-line reopened))
                     (benedict-test-header-help)))
      (should (string-search "reply before" (buffer-string)))
      (should-not (string-search "STALE" (buffer-string)))
      (benedict-chat-send "question after")
      (benedict-test-drain)
      (should (string-search "reply after" (buffer-string))))))

(ert-deftest benedict-chat-reopen-keeps-the-recorded-root ()
  "Reopening does not rediscover and widen the closed session's project root."
  (benedict-chat-test--with-stored-chat nil
    (let ((recorded (benedict-session-get session :benedict-project-root))
          (parent (file-name-directory (directory-file-name root))))
      (benedict-store-close-session session)
      (cl-letf (((symbol-function 'project-current)
                 (lambda (&rest _) (cons 'transient parent))))
        (should (equal recorded (benedict-session-get (benedict-chat-reopen)
                                                      :benedict-project-root)))))))

(ert-deftest benedict-chat-reopen-refuses-a-changed-project-root ()
  "Reopening refuses history that another continuation relocated or detached."
  (dolist (change '(relocate detach))
    (benedict-chat-test--with-stored-chat nil
      (let* ((id (benedict-session-id session))
             (elsewhere (expand-file-name "elsewhere/" root))
             (cursors (lambda ()
                        (mapcar #'benedict-store-tip-cursor
                                (benedict-store-snapshot-tips
                                 (benedict-store-snapshot id :directory store))))))
        (make-directory elsewhere)
        (benedict-store-close-session session)
        (cl-letf (((symbol-function 'project-current) #'ignore))
          (benedict-store-close-session
           (benedict-distro-resume-session
            id :store-directory store :model (benedict-session-model session)
            :directory (and (eq change 'relocate) elsewhere) :configure #'ignore)))
        (let ((before (funcall cursors)))
          (cl-letf (((symbol-function 'project-current)
                     (lambda (&rest _) (error "Reopen rediscovered the project"))))
            (should (string-search
                     "benedict-chat-resume-project-session"
                     (cadr (should-error (benedict-chat-reopen) :type 'user-error)))))
          (should (equal before (funcall cursors)))
          (should-not (benedict-store-live-session id store))
          (should (eq buffer (benedict-chat-buffer-for-session session))))))))

(ert-deftest benedict-chat-reopen-refuses-a-relocated-live-continuation ()
  "Reopening refuses a live continuation bound to another project root."
  (benedict-chat-test--with-stored-chat nil
    (let ((elsewhere (expand-file-name "elsewhere/" root)))
      (make-directory elsewhere)
      (benedict-store-close-session session)
      (let ((live (cl-letf (((symbol-function 'project-current) #'ignore))
                    (benedict-distro-resume-session
                     (benedict-session-id session) :store-directory store
                     :model (benedict-session-model session)
                     :directory elsewhere :configure #'ignore))))
        (should (string-search
                 "benedict-chat-resume-project-session"
                 (cadr (should-error (benedict-chat-reopen) :type 'user-error))))
        (should (benedict-store-session-live-p live))
        (should-not (benedict-chat-buffer-for-session live))
        (should (eq buffer (benedict-chat-buffer-for-session session)))))))

(ert-deftest benedict-chat-reopen-reuses-a-matching-live-continuation ()
  "Reopening adopts a live continuation of the same project that has no buffer."
  (benedict-chat-test--with-stored-chat nil
    (benedict-store-close-session session)
    (let ((live (benedict-distro-resume-session
                 (benedict-session-id session) :store-directory store
                 :model (benedict-session-model session) :configure #'ignore)))
      (should (eq live (benedict-chat-reopen)))
      (should (eq buffer (benedict-chat-buffer-for-session live)))
      (should-not (benedict-chat-buffer-for-session session)))))

(ert-deftest benedict-chat-reopen-rootless-session-presents-approvals ()
  "A rootless session reopens rootless and shows approvals in the same buffer."
  (benedict-chat-test--with-stored-chat
      `(((:tool-call read-file (:path ,(expand-file-name "file" root))))
        ((:text "after denial")))
    (write-region "text" nil (expand-file-name "file" root) nil 'silent)
    (benedict-project-bind session nil)
    (benedict-store-close-session session)
    (let ((reopened (benedict-chat-reopen)))
      (should-not (benedict-session-get reopened :benedict-project-root))
      (benedict-chat-send "read")
      (benedict-test-drain)
      (goto-char (point-min))
      (should (search-forward "Deny" nil t))
      (button-activate (button-at (match-beginning 0)))
      (benedict-test-drain)
      (should (string-search "after denial" (buffer-string))))))

(ert-deftest benedict-chat-reopen-refuses-open-sessions ()
  "Only a closed stored session can be reopened."
  (benedict-chat-test--with-stored-chat nil
    (should (equal '(user-error "Session is not closed")
                   (should-error (benedict-chat-reopen) :type 'user-error)))
    (should (eq buffer (benedict-chat-buffer-for-session session))))
  (benedict-test-with-clean-registries
    (benedict-chat-test--with-buffer (benedict-test-session nil)
      (with-current-buffer buffer
        (should-error (benedict-chat-reopen) :type 'user-error)))))

(ert-deftest benedict-chat-reopen-failure-keeps-the-closed-chat ()
  "A refused resume leaves the buffer bound to its closed session."
  (benedict-chat-test--with-stored-chat nil
    (benedict-recovery-record-operation session 'process "pending-process" 'pending)
    (benedict-store-close-session session)
    (should-error (benedict-chat-reopen) :type 'benedict-store-choice-required)
    (should (eq buffer (benedict-chat-buffer-for-session session)))
    (should-error (benedict-chat-send "still closed") :type 'user-error)))

(ert-deftest benedict-chat-reopen-does-not-take-over-another-chat ()
  "A conversation already live in another chat buffer stays there."
  (benedict-chat-test--with-stored-chat nil
    (benedict-store-close-session session)
    (let* ((other (benedict-distro-resume-session
                   (benedict-session-id session) :store-directory store
                   :model (benedict-session-model session)))
           (other-buffer (benedict-chat-for-session other)))
      (unwind-protect
          (progn
            (should-error (benedict-chat-reopen) :type 'user-error)
            (should (eq other-buffer (benedict-chat-buffer-for-session other)))
            (should (eq buffer (benedict-chat-buffer-for-session session))))
        (kill-buffer other-buffer)))))

(provide 'benedict-chat-test)
;;; benedict-chat-test.el ends here
