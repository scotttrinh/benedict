;;; benedict-chat-results-test.el --- Human-readable result viewers  -*- lexical-binding: t; -*-

;;; Commentary:
;; Exercise serialized tool results through the mounted chat and its buttons.

;;; Code:
(require 'test-helper)
(require 'benedict-files)
(require 'benedict-process)

(defun benedict-chat-results-test--click (label)
  "Activate the first visible button containing LABEL."
  (goto-char (point-min))
  (should (search-forward label nil t))
  (let ((vui-render-delay nil))
    (should (vui-activate (match-beginning 0)))))

(defmacro benedict-chat-results-test--chat (session &rest body)
  "Mount SESSION and run BODY with `buffer' bound."
  (declare (indent 1))
  `(let ((buffer (benedict-chat-for-session ,session)))
     (unwind-protect (with-current-buffer buffer ,@body)
       (benedict-chat-detach ,session)
       (when (buffer-live-p buffer) (kill-buffer buffer)))))

(defun benedict-chat-results-test--append (session name value &optional error-p)
  "Append NAME's serialized VALUE result to SESSION with ERROR-P."
  (benedict-session-append
   session (benedict-entry-create
            :role 'tool-result
            :content (benedict-block-tool-result
                      "call" name (if (stringp value) value (prin1-to-string value))
                      :error-p error-p))))

(ert-deftest benedict-chat-results-file-links-show-snapshots ()
  "A read visits the file; diff and search links display frozen tool output."
  (let* ((dir (make-temp-file "benedict-result-" t))
         (path (expand-file-name "file.txt" dir))
         (session (benedict-test-session nil)) opened)
    (unwind-protect
        (progn
          (with-temp-file path (insert "old needle\n"))
          (let* ((read-result (benedict-files-read path))
                 (search (benedict-files-search path "needle"))
                 (edit (benedict-files-write path "new text\n"
                                             (plist-get read-result :disk-identity))))
            (benedict-chat-results-test--append session 'read-file read-result)
            (benedict-chat-results-test--append session 'search search)
            (benedict-chat-results-test--append session 'edit-file edit)
            (with-temp-file path (insert "later replacement\n"))
            (benedict-chat-results-test--chat session
              (cl-letf (((symbol-function 'pop-to-buffer)
                         (lambda (target &rest _) (setq opened target))))
                (benedict-chat-results-test--click "search —")
                (benedict-chat-results-test--click "View search results")
                (should (buffer-live-p opened))
                (with-current-buffer opened
                  (should (string-search "old needle" (buffer-string)))
                  (should-not (string-search "later replacement" (buffer-string))))
                (kill-buffer opened) (setq opened nil)
                (benedict-chat-results-test--click "edit-file")
                (benedict-chat-results-test--click "View diff")
                (with-current-buffer opened
                  (should (string-search "-old needle" (buffer-string)))
                  (should (string-search "+new text" (buffer-string)))
                  (should-not (string-search "later replacement" (buffer-string))))
                (kill-buffer opened) (setq opened nil))
              (benedict-chat-results-test--click "read-file")
              (cl-letf (((symbol-function 'find-file)
                         (lambda (target &rest _) (setq opened target))))
                (benedict-chat-results-test--click "Open file"))
              (should (equal opened (file-truename path))))))
      (when (bufferp opened) (when (buffer-live-p opened) (kill-buffer opened)))
      (delete-directory dir t))))

(ert-deftest benedict-chat-results-readable-errors-and-unknown-results ()
  "Errors are readable and unknown payloads retain their original text."
  (let ((session (benedict-test-session nil)))
    (benedict-chat-results-test--append session 'read-file "Permission denied" t)
    (benedict-chat-results-test--append session 'other-tool "opaque value")
    (benedict-chat-results-test--chat session
      (should (string-search "Permission denied" (buffer-string)))
      (should (string-search "opaque value" (buffer-string))))))

(ert-deftest benedict-chat-results-instruction-changes-block-mutations ()
  "Show structured mutation refusals without losing their action or file links."
  (let* ((root (make-temp-file "benedict-instruction-result-" t))
         (target (expand-file-name "file.txt" root))
         (instructions (expand-file-name "AGENTS.md" root))
         (action "Reconsider the mutation after reading the project instructions in this request.")
         (message "Instructions changed; file not modified"))
    (unwind-protect
        (progn
          (with-temp-file target (insert "original"))
          (with-temp-file instructions (insert "rules"))
          (dolist (name '(edit-file write-file))
            (let ((session (benedict-test-session nil)) visited)
              (benedict-session-put session :benedict-project-root root)
              (benedict-chat-results-test--append
               session name (list :status 'instructions-changed :path target
                                  :instruction-paths (list instructions) :action action) t)
              (benedict-chat-results-test--chat session
                (dolist (text (list message "file.txt" action))
                  (should (string-search text (buffer-string))))
                (should-not (string-search ":status instructions-changed" (buffer-string)))
                (benedict-chat-results-test--click (symbol-name name))
                (dolist (text (list message "file.txt" action))
                  (should (= 2 (how-many (regexp-quote text) (point-min) (point-max)))))
                (should-not (string-search ":status instructions-changed" (buffer-string)))
                (cl-letf (((symbol-function 'find-file)
                           (lambda (path &rest _) (push path visited))))
                  (benedict-chat-results-test--click "Open file")
                  (benedict-chat-results-test--click "Open instructions: AGENTS.md"))
                (should (equal (nreverse visited) (list target instructions))))))
          (dolist (name '(edit-file write-file))
            (let ((session (benedict-test-session nil)))
              (benedict-chat-results-test--append session name "Permission denied" t)
              (benedict-chat-results-test--chat session
                (should (string-search "Permission denied" (buffer-string)))
                (benedict-chat-results-test--click (symbol-name name))
                (should (= 2 (how-many "Permission denied" (point-min) (point-max))))))))
      (delete-directory root t))))

(ert-deftest benedict-chat-results-live-process-viewer-reuses-buffer ()
  "Live process links reuse one ANSI-aware buffer and refresh from the job."
  (let* ((session (benedict-test-session nil))
         (job (benedict-process-start session :argv '("sh" "-c" "printf '\\033[31mred\\033[0m'; sleep 1; printf ' later'")))
         (id (plist-get job :job-id)) opened first)
    (unwind-protect
        (progn
          (benedict-chat-results-test--append session 'process-start job)
          (benedict-chat-results-test--chat session
            (cl-letf (((symbol-function 'pop-to-buffer)
                       (lambda (target &rest _) (setq opened target))))
              (benedict-chat-results-test--click "process-start")
              (benedict-chat-results-test--click "View live output")
              (setq first opened)
              (should (buffer-live-p first))
              (while (eq (plist-get (benedict-process-inspect session id) :status) 'running)
                (accept-process-output nil 0.1))
              ;; Drive the scheduled callback, without activating the link again.
              (benedict-chat--live-output-refresh first)
              (with-current-buffer opened
                (should (string-search "red later" (buffer-string)))
                (should-not (string-search "\e[31m" (buffer-string)))
                (should (get-char-property (save-excursion (goto-char (point-min))
                                                          (search-forward "red")
                                                          (match-beginning 0)) 'face)))
              (benedict-chat-results-test--click "View live output")
              (should (eq first opened)))))
      (benedict-process-detach session)
      (when (buffer-live-p first) (kill-buffer first)))))

(ert-deftest benedict-chat-results-read-range-and-mutation-summaries ()
  "Read links visit their range; both mutation links show their captured diffs."
  (let* ((dir (make-temp-file "benedict-result-lines-" t))
         (path (expand-file-name "sample.txt" dir))
         (session (benedict-test-session nil)) opened)
    (unwind-protect
        (progn
          (with-temp-file path (insert "first\nsecond\nthird\n"))
          (benedict-session-put session :benedict-project-root dir)
          (let* ((read-result (benedict-files-read path :start-line 2 :end-line 3))
                 (edit (benedict-files-edit path "second" "changed"
                                            (plist-get read-result :disk-identity)))
                 (write (benedict-files-write path "replacement\n" (plist-get edit :disk-identity))))
            (benedict-chat-results-test--append session 'read-file read-result)
            (benedict-chat-results-test--append session 'edit-file edit)
            (benedict-chat-results-test--append session 'write-file write)
            (benedict-chat-results-test--chat session
              (setq default-directory temporary-file-directory)
              (should (string-search "sample.txt lines 2–3" (buffer-string)))
              (should-not (string-search (concat dir "/sample.txt") (buffer-string)))
              (benedict-chat-results-test--click "read-file")
              (save-window-excursion
                (benedict-chat-results-test--click "Open file")
                (should (equal (file-truename buffer-file-name) (file-truename path)))
                (should (= (line-number-at-pos) 2)))
              (cl-letf (((symbol-function 'pop-to-buffer)
                         (lambda (target &rest _) (setq opened target))))
                (dolist (name '(edit-file write-file))
                  (benedict-chat-results-test--click (symbol-name name))
                  (goto-char (point-min))
                  (search-forward (symbol-name name))
                  (should (search-forward "View diff" nil t))
                  (let ((vui-render-delay nil)) (should (vui-activate (match-beginning 0))))
                  (with-current-buffer opened
                    (should (eq major-mode 'diff-mode))
                    (should buffer-read-only)
                    (should (equal (buffer-string)
                                   (plist-get (if (eq name 'edit-file) edit write) :diff))))
                  (kill-buffer opened) (setq opened nil)
                  (goto-char (point-min)) (search-forward (symbol-name name))
                  (should (search-forward "Open file" nil t))
                  (cl-letf (((symbol-function 'find-file)
                             (lambda (target &rest _) (setq opened target))))
                    (let ((vui-render-delay nil)) (should (vui-activate (match-beginning 0)))))
                  (should (equal opened (file-truename path)))
                  (setq opened nil))))))
      (when (buffer-live-p opened) (kill-buffer opened))
      (when-let* ((file-buffer (get-file-buffer path))) (kill-buffer file-buffer))
      (delete-directory dir t))))

(ert-deftest benedict-chat-results-search-count-and-truncation ()
  "Search viewer preserves match text and reports bounded search results."
  (let* ((session (benedict-test-session nil)) opened
         (result '(:path "/tmp" :pattern "needle" :count 1 :truncated t
                   :truncation-reasons (matches)
                   :matches ((:path "/tmp/a" :line 7 :column 2 :text "needle"
                              :text-truncated nil)))))
    (benedict-chat-results-test--append session 'search result)
    (unwind-protect
        (benedict-chat-results-test--chat session
          (should (string-search "1 matches (truncated)" (buffer-string)))
          (benedict-chat-results-test--click "search —")
          (cl-letf (((symbol-function 'pop-to-buffer)
                     (lambda (target &rest _) (setq opened target))))
            (benedict-chat-results-test--click "View search results"))
          (with-current-buffer opened
            (should (eq major-mode 'grep-mode))
            (should buffer-read-only)
            (should (string-search "/tmp/a:7:2: needle" (buffer-string)))
            (should (string-search "Search truncated" (buffer-string)))))
      (when (buffer-live-p opened) (kill-buffer opened)))))

(ert-deftest benedict-chat-results-compact-search-format ()
  "Search viewer renders the compact grouped `:files' format."
  (let* ((session (benedict-test-session nil)) opened
         (result '(:path "/tmp" :pattern "needle" :count 2 :files-visited 1
                   :truncated t :truncation-reasons (match-characters)
                   :files ((:path "/tmp/a" :source buffer :buffer-modified t
                            :matches ((:line 3 :text "needle")
                                      (:line 9 :column 4 :text "long..."
                                       :text-truncated t)))))))
    (benedict-chat-results-test--append session 'search result)
    (unwind-protect
        (benedict-chat-results-test--chat session
          (should (string-search "2 matches (truncated)" (buffer-string)))
          (benedict-chat-results-test--click "search —")
          (cl-letf (((symbol-function 'pop-to-buffer)
                     (lambda (target &rest _) (setq opened target))))
            (benedict-chat-results-test--click "View search results"))
          (with-current-buffer opened
            (should (eq major-mode 'grep-mode))
            (should buffer-read-only)
            (should (string-search "/tmp/a:3:0: needle" (buffer-string)))
            (should (string-search "/tmp/a:9:4: long... [truncated]" (buffer-string)))
            (should (string-search "Search truncated" (buffer-string)))))
      (when (buffer-live-p opened) (kill-buffer opened)))))

(ert-deftest benedict-chat-results-refresh-and-reuse-distinct-jobs ()
  "A scheduled refresh reads current output and a second job reuses the viewer."
  (let* ((session (benedict-test-session nil))
         (one '(:job-id "job-one" :status running :stdout "old" :stderr ""))
         (two '(:job-id "job-two" :status running :stdout "saved two" :stderr ""))
         (current one) opened first)
    (benedict-chat-results-test--append session 'process-start one)
    (benedict-chat-results-test--append session 'process-wait two)
    (unwind-protect
        (cl-letf (((symbol-function 'pop-to-buffer)
                   (lambda (target &rest _) (setq opened target)))
                  ((symbol-function 'benedict-process-inspect)
                   (lambda (_session id)
                     (if (equal id "job-two") (error "not available") current))))
          (benedict-chat-results-test--chat session
            (benedict-chat-results-test--click "process-start")
            (benedict-chat-results-test--click "View live output")
            (setq first opened)
            (with-current-buffer first
              (should (timerp benedict-chat--live-output-timer)))
            (setq current '(:job-id "job-one" :status exited :exit-status 2
                            :stdout "updated" :stdout-truncated t :stderr "problem"))
            (benedict-chat--live-output-refresh first)
            (with-current-buffer first
              (should (string-search "updated" (buffer-string)))
              (should (string-search "exit 2" (buffer-string)))
              (should (string-search "tail truncated" (buffer-string)))
              (should-not benedict-chat--live-output-timer))
            (benedict-chat-results-test--click "process-wait")
            (goto-char (point-min)) (search-forward "process-wait")
            (should (search-forward "View live output" nil t))
            (let ((vui-render-delay nil)) (should (vui-activate (match-beginning 0))))
            (should (eq first opened))
            (with-current-buffer opened
              (should (string-search "Live output unavailable" (buffer-string)))
              (should (string-search "saved two" (buffer-string))))))
      (when (buffer-live-p first) (kill-buffer first)))))

(ert-deftest benedict-chat-results-all-process-tools-and-detached-snapshots ()
  "Every process result opens the same viewer after its session is detached."
  (let ((session (benedict-test-session nil)) opened first)
    (unwind-protect
        (progn
          (dolist (name '(process-start process-wait process-inspect process-cancel))
            (benedict-chat-results-test--append
             session name '(:job-id "job-missing" :status exited :exit-status 3
                            :stdout "saved output" :stderr "saved error")))
          (benedict-process-detach session)
          (cl-letf (((symbol-function 'pop-to-buffer)
                     (lambda (target &rest _) (setq opened target))))
            (benedict-chat-results-test--chat session
              (dolist (name '(process-start process-wait process-inspect process-cancel))
                (benedict-chat-results-test--click (symbol-name name))
                (goto-char (point-min)) (search-forward (symbol-name name))
                (should (search-forward "View live output" nil t))
                (let ((vui-render-delay nil)) (should (vui-activate (match-beginning 0))))
                (if first (should (eq first opened)) (setq first opened))
                (with-current-buffer opened
                  (should (string-search "saved output" (buffer-string)))
                  (should (string-search "saved error" (buffer-string)))
                  (should (string-search "Live output unavailable" (buffer-string))))))))
      (when (buffer-live-p first) (kill-buffer first)))))

(ert-deftest benedict-chat-results-text-blocks-and-malformed-payloads ()
  "Text blocks decode while malformed structured results do not expose a plist."
  (let ((session (benedict-test-session nil)))
    (benedict-session-append
     session (benedict-entry-create
              :role 'tool-result
              :content (benedict-block-tool-result
                        "blocks" 'read-file
                        (list (benedict-block-text
                               (prin1-to-string '(:path "/tmp/example" :start-line 1
                                                  :end-line 1 :content "hello")))))))
    (benedict-chat-results-test--append session 'search "(:path 5 :matches (bad))")
    (benedict-chat-results-test--chat session
      (should (string-search "example lines 1–1" (buffer-string)))
      (should (string-search "unrecognized result" (buffer-string)))
      (benedict-chat-results-test--click "search —")
      (should (string-search "Unrecognized structured result" (buffer-string)))
      (should-not (string-search ":matches" (buffer-string))))))

(ert-deftest benedict-chat-results-live-viewer-preserves-unowned-buffer ()
  "An unrelated buffer with the viewer's name is never overwritten."
  (let ((benedict-chat--live-output-buffer nil)
        (existing (generate-new-buffer "*benedict-output*")))
    (unwind-protect
        (progn
          (with-current-buffer existing (insert "personal notes"))
          (should-error (benedict-chat--show-live-output
                         (benedict-test-session nil) "job-test" nil) :type 'user-error)
          (should-error (benedict-chat--show-artifact-output "artifact") :type 'user-error)
          (with-current-buffer existing
            (should (equal (buffer-string) "personal notes"))))
      (kill-buffer existing))))

(ert-deftest benedict-chat-results-artifacts-and-live-share-viewer ()
  "Artifact links replace a live tail in the same ANSI-aware viewer."
  (require 'benedict-artifacts)
  (let* ((benedict-artifacts-directory (make-temp-file "benedict-result-artifacts-" t))
         (session (benedict-test-session nil))
         (job '(:job-id "job-one" :status running :stdout "live output" :stderr ""
                :stdout-artifact "job-one-stdout.log" :stderr-artifact "job-one-stderr.log"))
         opened viewer timer)
    (unwind-protect
        (progn
          (dolist (item '(("job-one-stdout.log" . "\e[31mred output\e[0m")
                          ("job-one-stderr.log" . "\e[32mgreen error\e[0m")))
            (benedict-artifacts-create session (car item))
            (benedict-artifacts-append session (car item) (cdr item)))
          (benedict-chat-results-test--append session 'process-start job)
          (cl-letf (((symbol-function 'pop-to-buffer)
                     (lambda (target &rest _) (setq opened target)))
                    ((symbol-function 'benedict-process-inspect)
                     (lambda (_session _job-id) job)))
            (benedict-chat-results-test--chat session
              (benedict-chat-results-test--click "process-start")
              (benedict-chat-results-test--click "View live output")
              (setq viewer opened)
              (with-current-buffer viewer
                (should (equal (buffer-name) "*benedict-output*"))
                (setq timer benedict-chat--live-output-timer)
                (should (timerp timer)))
              (should-error (benedict-chat--inspect-artifact session "missing.log")
                            :type 'user-error)
              (with-current-buffer viewer
                (should (eq timer benedict-chat--live-output-timer))
                (should (string-search "live output" (buffer-string))))
              (benedict-chat-results-test--click "View full stdout")
              (should (eq opened viewer))
              (with-current-buffer viewer
                (should-not benedict-chat--live-output-timer)
                (should-not (memq timer timer-list))
                (should buffer-read-only)
                (should (string-search "red output" (buffer-string)))
                (should-not (string-search "live output" (buffer-string)))
                (should-not (string-search "\e[31m" (buffer-string)))
                (goto-char (point-min)) (search-forward "red output")
                (should (get-char-property (match-beginning 0) 'face)))
              (benedict-chat-results-test--click "View full stderr")
              (should (eq opened viewer))
              (with-current-buffer viewer
                (should (string-search "green error" (buffer-string)))
                (should-not (string-search "red output" (buffer-string)))
                (should-not (string-search "\e[32m" (buffer-string)))
                (goto-char (point-min)) (search-forward "green error")
                (should (get-char-property (match-beginning 0) 'face)))
              (benedict-chat-results-test--click "View live output")
              (should (eq opened viewer))
              (with-current-buffer viewer
                (should (timerp benedict-chat--live-output-timer))
                (should (string-search "live output" (buffer-string)))
                (should-not (string-search "green error" (buffer-string)))
                (goto-char (point-min)) (search-forward "live output")
                (should-not (get-char-property (match-beginning 0) 'face))))))
      (when (and (buffer-live-p opened) (not (eq opened viewer))) (kill-buffer opened))
      (when (buffer-live-p viewer) (kill-buffer viewer))
      (delete-directory benedict-artifacts-directory t))))

(ert-deftest benedict-chat-results-renders-new-and-legacy-read-results ()
  "Chat renders both header+verbatim and legacy prin1 read-file results."
  (let* ((dir (make-temp-file "benedict-read-formats-" t))
         (new-path (expand-file-name "new.txt" dir))
         (legacy-path (expand-file-name "legacy.txt" dir))
         (body "(:path \"/fake\" :start-line 1 :end-line 1)\n---\n\"quoted\" \\slash\n")
         (session (benedict-test-session nil)))
    (unwind-protect
        (progn
          (with-temp-file new-path (insert body))
          (with-temp-file legacy-path (insert "legacy body\n"))
          (let* ((new-meta (benedict-files-read new-path))
                 (new-text (benedict-files--format-read-result new-meta))
                 (legacy-meta (benedict-files-read legacy-path))
                 (legacy-text (prin1-to-string legacy-meta)))
            (let ((parsed-new (benedict-chat--file-result 'read-file new-text))
                  (parsed-legacy (benedict-chat--file-result 'read-file legacy-text)))
              (should (equal (plist-get parsed-new :path) (file-truename new-path)))
              (should (equal (plist-get parsed-new :content) body))
              (should (equal (plist-get parsed-legacy :path) (file-truename legacy-path)))
              (should (equal (plist-get parsed-legacy :content) "legacy body\n")))
            ;; Multi-line legacy plist containing "\n---\n" still parses as legacy.
            (let* ((legacy-sep (format "(:path %S :start-line 1 :end-line 1 :content \"a\n---\nb\")"
                                       legacy-path))
                   (parsed (benedict-chat--file-result 'read-file legacy-sep)))
              (should (equal (plist-get parsed :content) "a\n---\nb")))
            (benedict-chat-results-test--append session 'read-file new-text)
            (benedict-chat-results-test--append session 'read-file legacy-text)
            (benedict-chat-results-test--chat session
              (should (string-search "new.txt lines 1–4" (buffer-string)))
              (should (string-search "legacy.txt lines 1–2" (buffer-string))))))
      (delete-directory dir t))))

(provide 'benedict-chat-results-test)
;;; benedict-chat-results-test.el ends here
