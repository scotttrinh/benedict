;;; benedict-files-test.el --- Structured file behavior  -*- lexical-binding: t; -*-

;;; Code:
(require 'ert)
(require 'test-helper)
(require 'benedict-files)

(defmacro benedict-files-test--with-file (content &rest body)
  "Create a temporary file containing CONTENT and evaluate BODY with `path'."
  (declare (indent 1))
  `(let ((path (make-temp-file "benedict-files-test-")))
     (unwind-protect
         (progn (with-temp-file path (insert ,content)) ,@body)
       (when-let ((buffer (find-buffer-visiting path))) (kill-buffer buffer))
       (when (file-exists-p path) (delete-file path)))))

(ert-deftest benedict-files-ranged-read-is-identifiable-and-bounded ()
  (benedict-files-test--with-file "one\ntwo\nthree"
    (let ((result (benedict-files-read path :start-line 2 :end-line 3
                                      :max-characters 5)))
      (should (eq (plist-get result :source) 'disk))
      (should (stringp (plist-get result :identity)))
      (should (equal (plist-get result :content) "two"))
      (should (= (plist-get result :start-line) 2))
      (should (= (plist-get result :end-line) 2))
      (should (eq (plist-get result :truncated) t))
      (should (= (plist-get result :next-start-line) 3))
      (should-not (plist-member result :line-truncated)))))

(ert-deftest benedict-files-read-paginates-on-line-boundaries ()
  (benedict-files-test--with-file "alpha\nbeta\ngamma\ndelta"
    (let* ((first (benedict-files-read path :start-line 1 :max-characters 10))
           (second (benedict-files-read path
                                        :start-line (plist-get first :next-start-line)
                                        :max-characters 11)))
      (should (equal (plist-get first :content) "alpha\nbeta"))
      (should (= (plist-get first :end-line) 2))
      (should (eq (plist-get first :truncated) t))
      (should (= (plist-get first :next-start-line) 3))
      (should (equal (plist-get second :content) "gamma\ndelta"))
      (should (= (plist-get second :start-line) 3))
      (should (= (plist-get second :end-line) 4))
      (should-not (plist-get second :truncated))
      (should-not (plist-member second :next-start-line)))))

(ert-deftest benedict-files-read-slices-single-oversized-line ()
  (benedict-files-test--with-file "abcdefghij\ntail"
    (let ((result (benedict-files-read path :start-line 1 :end-line 2
                                      :max-characters 4)))
      (should (equal (plist-get result :content) "abcd"))
      (should (= (plist-get result :start-line) 1))
      (should (= (plist-get result :end-line) 1))
      (should (eq (plist-get result :truncated) t))
      (should (eq (plist-get result :line-truncated) t))
      (should (= (plist-get result :next-start-line) 2)))))

(ert-deftest benedict-files-read-reports-unsaved-buffer-text ()
  (benedict-files-test--with-file "disk"
    (let ((buffer (find-file-noselect path)))
      (with-current-buffer buffer
        (erase-buffer) (insert "buffer") (set-buffer-modified-p t))
      (let ((result (benedict-files-read path)))
        (should (eq (plist-get result :source) 'buffer))
        (should (plist-get result :buffer-modified))
        (should (equal (plist-get result :content) "buffer")))
      (should (equal (with-temp-buffer (insert-file-contents path) (buffer-string)) "disk")))))

(ert-deftest benedict-files-write-refuses-dirty-visiting-buffer ()
  (benedict-files-test--with-file "disk"
    (let* ((identity (plist-get (benedict-files-read path) :disk-identity))
           (buffer (find-file-noselect path)))
      (with-current-buffer buffer (goto-char (point-max)) (insert " unsaved"))
      (should-error (benedict-files-write path "replacement" identity)
                    :type 'benedict-files-dirty-buffer)
      (should (equal (with-temp-buffer (insert-file-contents path) (buffer-string)) "disk")))))

(ert-deftest benedict-files-write-refreshes-clean-buffer-and-preserves-point ()
  (benedict-files-test--with-file "abcdef"
    (let* ((buffer (find-file-noselect path))
           (identity (plist-get (benedict-files-read path) :disk-identity)))
      (with-current-buffer buffer (goto-char 4))
      (let ((result (benedict-files-write path "abcXYZdef" identity)))
        (should (equal (plist-get result :changed-paths) (list (file-truename path))))
        (should (string-match-p "^+XYZ" (plist-get result :diff)))
        (with-current-buffer buffer
          (should (equal (buffer-string) "abcXYZdef"))
          (should (= (point) 4)))))))

(ert-deftest benedict-files-edit-rejects-stale-and-ambiguous-anchors ()
  (benedict-files-test--with-file "same same"
    (let ((identity (plist-get (benedict-files-read path) :disk-identity)))
      (should-error (benedict-files-edit path "same" "new" identity)
                    :type 'benedict-files-ambiguous)
      (with-temp-file path (insert "other"))
      (should-error (benedict-files-edit path "other" "new" identity)
                    :type 'benedict-files-stale)
      (should (equal (with-temp-buffer (insert-file-contents path) (buffer-string)) "other")))))

(ert-deftest benedict-files-search-bounds-results-and-reports-buffer-source ()
  (benedict-files-test--with-file "hit\nhit"
    (let ((buffer (find-file-noselect path)))
      (with-current-buffer buffer (goto-char (point-max)) (insert "\nhit"))
      (let* ((result (benedict-files-search path "hit" :max-results 2))
             (matches (plist-get result :matches)))
        (should (= (length matches) 2))
        (should (plist-get result :truncated))
        (should (seq-every-p (lambda (match)
                               (and (eq (plist-get match :source) 'buffer)
                                    (plist-get match :buffer-modified)))
                             matches))))))

(ert-deftest benedict-files-disk-identity-detects-byte-only-eol-change ()
  (benedict-files-test--with-file "one\ntwo\n"
    (let ((identity (plist-get (benedict-files-read path) :disk-identity)))
      (let ((coding-system-for-write 'no-conversion))
        (write-region "one\r\ntwo\r\n" nil path nil 'silent))
      (should-error (benedict-files-edit path "two" "three" identity)
                    :type 'benedict-files-stale))))

(ert-deftest benedict-files-edit-preserves-crlf-and-unrelated-bytes ()
  (benedict-files-test--with-file "placeholder"
    (let ((coding-system-for-write 'no-conversion))
      (write-region "alpha\r\nbeta\r\ngamma\r\n" nil path nil 'silent))
    (let ((identity (plist-get (benedict-files-read path) :disk-identity)))
      (benedict-files-edit path "beta" "BETA" identity)
      (with-temp-buffer
        (set-buffer-multibyte nil) (insert-file-contents-literally path)
        (should (equal (buffer-string) "alpha\r\nBETA\r\ngamma\r\n"))))))

(ert-deftest benedict-files-edit-preserves-non-utf8-coding ()
  (benedict-files-test--with-file "placeholder"
    (let ((coding-system-for-write 'iso-latin-1-unix))
      (write-region "café old" nil path nil 'silent))
    (let ((identity (plist-get (benedict-files-read path) :disk-identity)))
      (benedict-files-edit path "old" "new" identity)
      (with-temp-buffer
        (set-buffer-multibyte nil) (insert-file-contents-literally path)
        (should (equal (buffer-string) (unibyte-string ?c ?a ?f 233 ?\s ?n ?e ?w)))))))

(ert-deftest benedict-files-edit-rejects-overlapping-anchors ()
  (benedict-files-test--with-file "aaa"
    (let ((identity (plist-get (benedict-files-read path) :disk-identity)))
      (should-error (benedict-files-edit path "aa" "x" identity)
                    :type 'benedict-files-ambiguous)
      (should (equal (with-temp-buffer (insert-file-contents path) (buffer-string)) "aaa")))))

(ert-deftest benedict-files-canonicalizes-aliases-for-results-and-buffer-safety ()
  (let* ((directory (make-temp-file "benedict-files-alias-" t))
         (target (expand-file-name "target" directory))
         (alias (expand-file-name "alias" directory)))
    (unwind-protect
        (progn
          (with-temp-file target (insert "old"))
          (make-symbolic-link target alias)
          (let* ((buffer (find-file-noselect alias))
                 (read (benedict-files-read alias)))
            (should (equal (plist-get read :path) (file-truename target)))
            (with-current-buffer buffer (goto-char (point-max)) (insert "dirty"))
            (should-error (benedict-files-write alias "new" (plist-get read :disk-identity))
                          :type 'benedict-files-dirty-buffer)))
      (dolist (buffer (buffer-list))
        (when-let ((file (buffer-local-value 'buffer-file-name buffer)))
          (when (string-prefix-p directory file) (kill-buffer buffer))))
      (delete-directory directory t))))

(ert-deftest benedict-files-canonical-target-survives-symlink-retarget ()
  (let* ((directory (make-temp-file "benedict-files-retarget-" t))
         (one (expand-file-name "one" directory)) (two (expand-file-name "two" directory))
         (alias (expand-file-name "alias" directory)))
    (unwind-protect
        (progn
          (with-temp-file one (insert "old")) (with-temp-file two (insert "other"))
          (make-symbolic-link one alias)
          (let* ((read (benedict-files-read alias))
                 (canonical (plist-get read :path)))
            (delete-file alias) (make-symbolic-link two alias)
            (benedict-files-edit canonical "old" "new" (plist-get read :disk-identity))
            (should (equal (with-temp-buffer (insert-file-contents one) (buffer-string)) "new"))
            (should (equal (with-temp-buffer (insert-file-contents two) (buffer-string)) "other"))))
      (delete-directory directory t))))

(ert-deftest benedict-files-read-refreshes-clean-stale-buffer ()
  (benedict-files-test--with-file "old"
    (let ((buffer (find-file-noselect path)))
      (with-current-buffer buffer (goto-char 2))
      (with-temp-file path (insert "new disk"))
      (set-file-times path (time-add (current-time) 2))
      (let ((read (benedict-files-read path)))
        (should (equal (plist-get read :content) "new disk"))
        (with-current-buffer buffer (should (= (point) 2)))))))

(ert-deftest benedict-files-search-enforces-every-bound ()
  (benedict-files-test--with-file "hit-abcdefghij\nhit-two"
    (let ((match-cut (benedict-files-search path "hit" :max-match-characters 5))
          (total-cut (benedict-files-search path "hit" :max-output-characters 6))
          (buffer (find-file-noselect path)))
      (should (memq 'match-characters (plist-get match-cut :truncation-reasons)))
      (should (memq 'output-characters (plist-get total-cut :truncation-reasons)))
      (with-current-buffer buffer (goto-char (point-max)) (insert (make-string 50 ?x)))
      (let ((size-cut (benedict-files-search path "hit" :max-file-size 10)))
        (should (= (plist-get size-cut :count) 0))
        (should (memq 'file-size (plist-get size-cut :truncation-reasons)))))))

(ert-deftest benedict-files-search-refuses-an-explicit-missing-path ()
  (should-error (benedict-files-search
                 (expand-file-name "missing" temporary-file-directory) "x")
                :type 'benedict-files-error))

(ert-deftest benedict-files-search-bounds-visited-files ()
  (let ((directory (make-temp-file "benedict-search-files-" t)))
    (unwind-protect
        (progn
          (with-temp-file (expand-file-name "a" directory) (insert "hit"))
          (with-temp-file (expand-file-name "b" directory) (insert "hit"))
          (let ((result (benedict-files-search directory "hit" :max-files 1)))
            (should (= (plist-get result :files-visited) 1))
            (should (memq 'files (plist-get result :truncation-reasons)))))
      (delete-directory directory t))))

(ert-deftest benedict-files-write-follows-a-dangling-creation-alias-once ()
  (let* ((directory (make-temp-file "benedict-create-alias-" t))
         (target (expand-file-name "target" directory))
         (alias (expand-file-name "alias" directory)))
    (unwind-protect
        (progn
          (make-symbolic-link target alias)
          (let ((result (benedict-files-write alias "created" "missing")))
            (should (equal (plist-get result :path) (file-truename target)))
            (should (file-symlink-p alias))
            (should (equal (with-temp-buffer
                             (insert-file-contents target) (buffer-string))
                           "created"))))
      (delete-directory directory t))))

(ert-deftest benedict-files-exclusive-create-refuses-raced-empty-target ()
  (let ((path (expand-file-name
               (format "benedict-race-%s" (random most-positive-fixnum))
               temporary-file-directory)))
    (unwind-protect
        (let ((benedict-files--before-write-function
               (lambda (canonical) (with-temp-file canonical))))
          (should-error (benedict-files-write path "agent text" "missing")
                        :type 'benedict-files-stale)
          (should (file-exists-p path))
          (should (zerop (file-attribute-size (file-attributes path)))))
      (when (file-exists-p path) (delete-file path)))))

(ert-deftest benedict-files-search-skips-oversized-sources-before-reading ()
  (benedict-files-test--with-file (make-string 100 ?x)
    (let ((calls 0) (original (symbol-function 'benedict-files--source)))
      (cl-letf (((symbol-function 'benedict-files--source)
                 (lambda (&rest arguments)
                   (cl-incf calls) (apply original arguments))))
        (should (= (plist-get (benedict-files-search path "x" :max-file-size 10)
                              :files-skipped-large)
                   1))
        (should (zerop calls))))
    (let ((buffer (find-file-noselect path)) (calls 0)
          (original (symbol-function 'benedict-files--source)))
      (with-current-buffer buffer (goto-char (point-max)) (insert (make-string 100 ?y)))
      (cl-letf (((symbol-function 'benedict-files--source)
                 (lambda (&rest arguments)
                   (cl-incf calls) (apply original arguments))))
        (benedict-files-search path "x" :max-file-size 10)
        (should (zerop calls))))))

(ert-deftest benedict-files-search-stops-recursing-at-file-limit ()
  (let ((directory (make-temp-file "benedict-search-walk-" t)) calls)
    (unwind-protect
        (progn
          (with-temp-file (expand-file-name "a" directory) (insert "hit"))
          (dolist (name '("z1" "z2"))
            (let ((child (expand-file-name name directory)))
              (make-directory child)
              (with-temp-file (expand-file-name "file" child) (insert "hit"))))
          (let ((original (symbol-function 'directory-files)))
            (cl-letf (((symbol-function 'directory-files)
                       (lambda (dir &rest arguments)
                         (push (file-name-nondirectory (directory-file-name dir)) calls)
                         (apply original dir arguments))))
              (let ((result (benedict-files-search directory "hit" :max-files 1)))
                (should (= (plist-get result :files-visited) 1))
                (should (memq 'files (plist-get result :truncation-reasons)))
                (should (< (length calls) 3))))))
      (delete-directory directory t))))

(ert-deftest benedict-files-diff-budget-prioritizes-changed-text ()
  (let* ((benedict-files-max-diff-characters 24)
         (diff (benedict-files--diff (make-string 100 ?x) (make-string 100 ?y)
                                     "/a/very/long/path")))
    (should (<= (length diff) benedict-files-max-diff-characters))
    (should (string-match-p "x" diff))
    (should (string-match-p "y" diff))
    (should (string-match-p "\\[truncated\\]" diff))))

(ert-deftest benedict-files-write-keeps-full-tool-diff-format ()
  "A small file result retains the existing full diff format."
  (benedict-files-test--with-file "old"
    (let* ((benedict-files-max-diff-characters 20000)
           (identity (plist-get (benedict-files-read path) :disk-identity))
           (diff (plist-get (benedict-files-write path "new" identity) :diff)))
      (should (equal diff (format "--- %s\n+++ %s\n@@ character 0 @@\n-old\n+new"
                                  (file-truename path) (file-truename path)))))))

(ert-deftest benedict-files-write-keeps-truncated-tool-diff-format ()
  "A large file result retains the existing truncated diff format."
  (benedict-files-test--with-file "xxxxxxxxxxxxxxxxxxxx"
    (let* ((benedict-files-max-diff-characters 16)
           (identity (plist-get (benedict-files-read path) :disk-identity))
           (diff (plist-get (benedict-files-write path "yyyyyyyyyyyyyyyyyyyy" identity) :diff)))
      (should (equal diff "-x\n+y[truncated]")))))

(ert-deftest benedict-files-search-clean-stale-buffer-preflights-current-disk ()
  (benedict-files-test--with-file "x"
    (let ((buffer (find-file-noselect path)) (calls 0)
          (original (symbol-function 'benedict-files--source)))
      (with-temp-file path (insert (make-string 100 ?d)))
      (set-file-times path (time-add (current-time) 2))
      (cl-letf (((symbol-function 'benedict-files--source)
                 (lambda (&rest arguments)
                   (cl-incf calls) (apply original arguments))))
        (let ((result (benedict-files-search path "d" :max-file-size 10)))
          (should (= (plist-get result :files-skipped-large) 1))
          (should (zerop calls))
          (with-current-buffer buffer (should (equal (buffer-string) "x"))))))))

(ert-deftest benedict-files-mutation-checks-and-refreshes-all-visitors ()
  (benedict-files-test--with-file "old"
    (let ((first (find-file-noselect path))
          (second (generate-new-buffer " *benedict-second-visitor*")))
      (unwind-protect
          (progn
            (with-current-buffer second
              (insert-file-contents path)
              (setq buffer-file-name path)
              (set-visited-file-modtime)
              (set-buffer-modified-p nil)
              (goto-char 2))
            (let ((identity (plist-get (benedict-files-read path) :disk-identity)))
              (with-current-buffer second (goto-char (point-max)) (insert " dirty"))
              (should-error (benedict-files-write path "new text" identity)
                            :type 'benedict-files-dirty-buffer)
              (with-current-buffer second
                (erase-buffer) (insert "old") (set-buffer-modified-p nil)
                (set-visited-file-modtime) (goto-char 2))
              (with-current-buffer first (goto-char 2))
              (benedict-files-write path "new text" identity)
              (dolist (buffer (list first second))
                (with-current-buffer buffer
                  (should (equal (buffer-string) "new text"))
                  (should (= (point) 2))))))
        (when (buffer-live-p second) (kill-buffer second))))))

(ert-deftest benedict-files-rejects-unusable-diff-budget-before-mutation ()
  (benedict-files-test--with-file "abc"
    (let ((identity (plist-get (benedict-files-read path) :disk-identity))
          (benedict-files-max-diff-characters
           (1- benedict-files-min-diff-characters)))
      (dolist (change '(("a" "x") ("a" "") ("a" "ax")))
        (should-error (benedict-files-edit path (car change) (cadr change) identity)
                      :type 'benedict-files-error)
        (should (equal (with-temp-buffer (insert-file-contents path) (buffer-string))
                       "abc"))))))

(ert-deftest benedict-files-minimum-diff-shows-change-kinds ()
  (let ((benedict-files-max-diff-characters benedict-files-min-diff-characters))
    (dolist (case '(("a" "b" "a" "b") ("" "b" "" "b") ("a" "" "a" "")))
      (let ((diff (benedict-files--diff (car case) (cadr case) "/long/path")))
        (should (<= (length diff) benedict-files-min-diff-characters))
        (when (not (string-empty-p (nth 2 case)))
          (should (string-match-p (regexp-quote (nth 2 case)) diff)))
        (when (not (string-empty-p (nth 3 case)))
          (should (string-match-p (regexp-quote (nth 3 case)) diff)))))))

(ert-deftest benedict-files-normalizes-decode-and-attribute-races ()
  (benedict-files-test--with-file "text"
    (let ((original (symbol-function 'insert-file-contents)))
      (cl-letf (((symbol-function 'insert-file-contents)
                 (lambda (&rest _arguments)
                   (signal 'file-missing '("disappeared")))))
        (should-error (benedict-files-read path) :type 'benedict-files-error))
      (should original))
    (cl-letf (((symbol-function 'file-attributes) (lambda (&rest _arguments) nil)))
      (should-error (benedict-files-search path "x") :type 'benedict-files-error))))

(ert-deftest benedict-files-search-revalidates-raced-source-size ()
  (benedict-files-test--with-file "x"
    (let ((benedict-files--after-search-preflight-function
           (lambda (canonical)
             (with-temp-file canonical (insert (make-string 100 ?z))))))
      (let ((result (benedict-files-search path "z" :max-file-size 10)))
        (should (= (plist-get result :count) 0))
        (should (= (plist-get result :files-skipped-large) 1))
        (should (memq 'file-size (plist-get result :truncation-reasons)))))))

(ert-deftest benedict-files-hard-link-visitors-share-mutation-safety ()
  (let* ((directory (make-temp-file "benedict-hard-link-" t))
         (target (expand-file-name "target" directory))
         (alias (expand-file-name "alias" directory))
         first second)
    (unwind-protect
        (progn
          (with-temp-file target (insert "old"))
          (add-name-to-file target alias)
          (setq first (find-file-noselect target)
                second (generate-new-buffer " *benedict-hard-link-visitor*"))
          (with-current-buffer second
            (insert-file-contents alias) (setq buffer-file-name alias)
            (set-visited-file-modtime) (set-buffer-modified-p nil))
          (let ((identity (plist-get (benedict-files-read target) :disk-identity)))
            (with-current-buffer second (goto-char (point-max)) (insert " dirty"))
            (should-error (benedict-files-write target "new" identity)
                          :type 'benedict-files-dirty-buffer)
            (with-current-buffer second
              (erase-buffer) (insert "old") (set-buffer-modified-p nil)
              (set-visited-file-modtime) (goto-char 2))
            (with-current-buffer first (goto-char 2))
            (benedict-files-edit target "old" "new" identity)
            (dolist (buffer (list first second))
              (with-current-buffer buffer
                (should (equal (buffer-string) "new"))
                (should (= (point) 2))))))
      (dolist (buffer (list first second))
        (when (buffer-live-p buffer) (kill-buffer buffer)))
      (delete-directory directory t))))

(ert-deftest benedict-files-unrepresentable-content-preserves-original-bytes ()
  (benedict-files-test--with-file "placeholder"
    (let ((coding-system-for-write 'iso-latin-1-unix))
      (write-region "old café" nil path nil 'silent))
    (let* ((read (benedict-files-read path))
           (identity (plist-get read :disk-identity))
           (before (with-temp-buffer
                     (set-buffer-multibyte nil) (insert-file-contents-literally path)
                     (buffer-string))))
      (should-error (benedict-files-edit path "old" "😀" identity)
                    :type 'benedict-files-error)
      (with-temp-buffer
        (set-buffer-multibyte nil) (insert-file-contents-literally path)
        (should (equal (buffer-string) before)))
      (let* ((tool (benedict-tool-get 'edit-file)) result
             (invocation
              (benedict-invocation-create
               :id "coding" :name 'edit-file :tool tool
               :arguments (list :path path :old_text "old" :new_text "😀"
                                :expected_identity identity))))
        (funcall (benedict-tool-handler tool) invocation
                 (lambda (value) (setq result value)))
        (should (benedict-tool-result-value-error-p result))
        (should (eq (plist-get (benedict-tool-result-value-meta result) :condition)
                    'benedict-files-error))))))

(ert-deftest benedict-files-normalizes-coding-system-errors ()
  (benedict-files-test--with-file "text"
    (cl-letf (((symbol-function 'insert-file-contents)
               (lambda (&rest _arguments)
                 (signal 'coding-system-error '(broken-coding)))))
      (should-error (benedict-files-read path) :type 'benedict-files-error))))

(ert-deftest benedict-files-final-byte-check-follows-race-seam ()
  (benedict-files-test--with-file "old"
    (let ((identity (plist-get (benedict-files-read path) :disk-identity))
          (benedict-files--before-write-function
           (lambda (canonical) (with-temp-file canonical (insert "raced")))))
      (should-error (benedict-files-write path "agent" identity)
                    :type 'benedict-files-stale)
      (should (equal (with-temp-buffer (insert-file-contents path) (buffer-string))
                     "raced")))))

(ert-deftest benedict-files-final-visitor-check-protects-hard-link-dirtying ()
  (let* ((directory (make-temp-file "benedict-hard-race-" t))
         (target (expand-file-name "target" directory))
         (alias (expand-file-name "alias" directory))
         visitor)
    (unwind-protect
        (progn
          (with-temp-file target (insert "old"))
          (add-name-to-file target alias)
          (setq visitor (find-file-noselect alias))
          (let ((identity (plist-get (benedict-files-read target) :disk-identity))
                (benedict-files--before-write-function
                 (lambda (_canonical)
                   (with-current-buffer visitor
                     (goto-char (point-max)) (insert " unsaved")))))
            (should-error (benedict-files-write target "agent" identity)
                          :type 'benedict-files-dirty-buffer)
            (should (equal (with-temp-buffer
                             (insert-file-contents target) (buffer-string))
                           "old"))
            (with-current-buffer visitor
              (should (equal (buffer-string) "old unsaved")))))
      (when (buffer-live-p visitor) (kill-buffer visitor))
      (delete-directory directory t))))

(ert-deftest benedict-files-refresh-never-reverts-newly-dirty-visitor ()
  (benedict-files-test--with-file "old"
    (let* ((visitor (find-file-noselect path))
           (identity (plist-get (benedict-files-read path) :disk-identity))
           (benedict-files--before-refresh-function
            (lambda (_canonical)
              (with-current-buffer visitor
                (let ((buffer-file-name nil))
                  (goto-char (point-max)) (insert " unsaved"))))))
      (let ((result (benedict-files-write path "disk new" identity)))
        (should (plist-get result :dirty-visitors))
        (with-current-buffer visitor
          (should (equal (buffer-string) "old unsaved"))
          (should (buffer-modified-p)))
        (should (equal (with-temp-buffer (insert-file-contents path) (buffer-string))
                       "disk new"))))))

(ert-deftest benedict-files-disk-snapshot-decodes-the-same-bytes-on-race ()
  (benedict-files-test--with-file "old"
    (let ((original (symbol-function 'benedict-files--disk-bytes)) (calls 0))
      (cl-letf (((symbol-function 'benedict-files--disk-bytes)
                 (lambda (canonical)
                   (cl-incf calls)
                   (let ((bytes (funcall original canonical)))
                     (with-temp-file canonical (insert "new"))
                     bytes))))
        (let ((snapshot (benedict-files--disk-text (file-truename path))))
          (should (= calls 1))
          (should (equal (car snapshot) "old"))
          (should (equal (nth 2 snapshot) "old")))))))

(ert-deftest benedict-files-post-write-disappearance-is-normalized ()
  (benedict-files-test--with-file "old"
    (let ((identity (plist-get (benedict-files-read path) :disk-identity))
          (benedict-files--before-refresh-function
           (lambda (canonical) (delete-file canonical))))
      (should-error (benedict-files-write path "new" identity)
                    :type 'benedict-files-error))
    (with-temp-file path (insert "old"))
    (let* ((identity (plist-get (benedict-files-read path) :disk-identity))
           (tool (benedict-tool-get 'write-file)) result
           (benedict-files--before-refresh-function
            (lambda (canonical) (delete-file canonical)))
           (invocation (benedict-invocation-create
                        :id "disappear" :name 'write-file :tool tool
                        :arguments (list :path path :content "new"
                                         :expected_identity identity))))
      (funcall (benedict-tool-handler tool) invocation
               (lambda (value) (setq result value)))
      (should (benedict-tool-result-value-error-p result))
      (should (eq (plist-get (benedict-tool-result-value-meta result) :condition)
                  'benedict-files-error)))))

(ert-deftest benedict-files-registered-tools-return-structured-meta-and-errors ()
  (benedict-files-test--with-file "hello"
    (let* ((tool (benedict-tool-get 'read-file)) result
           (invocation (benedict-invocation-create
                        :id "read" :name 'read-file
                        :arguments (list :path path) :tool tool)))
      (funcall (benedict-tool-handler tool) invocation (lambda (value) (setq result value)))
      (should (equal (plist-get (benedict-tool-result-value-meta result) :path)
                     (file-truename path)))
      (should (plist-get (benedict-tool-schema tool) :properties))
      (should (plist-member
               (plist-get (benedict-tool-schema (benedict-tool-get 'search)) :properties)
               :max_files))
      (let* ((bad (benedict-invocation-create
                   :id "bad" :name 'read-file
                   :arguments (list :path "relative") :tool tool)))
        (funcall (benedict-tool-handler tool) bad (lambda (value) (setq result value)))
        (should (benedict-tool-result-value-error-p result))
        (should (eq (plist-get (benedict-tool-result-value-meta result) :condition)
                    'benedict-files-error))))))

(ert-deftest benedict-files-ripgrep-syntax-and-ignore ()
  (let ((directory (make-temp-file "benedict-rg-" t)))
    (unwind-protect
        (progn
          (make-directory (expand-file-name ".git" directory))
          (with-temp-file (expand-file-name ".gitignore" directory) (insert "ignored\n"))
          (with-temp-file (expand-file-name "included" directory) (insert "foo\nbar\n-dash\n"))
          (with-temp-file (expand-file-name "ignored" directory) (insert "foo\n"))
          (let ((result (benedict-files-search directory "foo|bar")))
            (should (= (plist-get result :count) 2))
            (should (equal (mapcar (lambda (m) (plist-get m :text))
                                   (plist-get result :matches)) '("foo" "bar"))))
          (should (= (plist-get (benedict-files-search directory "-dash") :count) 1)))
      (delete-directory directory t))))

(ert-deftest benedict-files-ripgrep-errors-and-empty-results ()
  (benedict-files-test--with-file "hello\n"
    (should-error (benedict-files-search path "[") :type 'benedict-files-error)
    (should (= (plist-get (benedict-files-search path "unmatched") :count) 0))))

(ert-deftest benedict-files-ripgrep-bounds-and-columns ()
  (benedict-files-test--with-file "éfoo long\nbar second\n"
    (let* ((result (benedict-files-search path "foo|bar" :max-results 1
                                          :max-match-characters 4))
           (match (car (plist-get result :matches))))
      (should (= (plist-get result :count) 1))
      (should (= (plist-get match :column) 1))
      (should (equal (plist-get match :text) "éfoo"))
      (should (memq 'matches (plist-get result :truncation-reasons)))
      (should (memq 'match-characters (plist-get result :truncation-reasons))))
    (should (memq 'output-characters
                  (plist-get (benedict-files-search path "foo|bar" :max-output-characters 3)
                             :truncation-reasons)))
    (should (memq 'file-size
                  (plist-get (benedict-files-search path "foo|bar" :max-file-size 3)
                             :truncation-reasons)))))

(ert-deftest benedict-files-ripgrep-searches-unsaved-content ()
  (let* ((directory (make-temp-file "benedict-rg-buffer-" t))
         (path (expand-file-name "file" directory)) buffer)
    (unwind-protect
        (progn
          (with-temp-file path (insert "foo stale\n"))
          (setq buffer (find-file-noselect path))
          (with-current-buffer buffer (erase-buffer) (insert "bar live\n"))
          (let* ((result (benedict-files-search directory "foo|bar"))
                 (match (car (plist-get result :matches))))
            (should (= (plist-get result :count) 1))
            (should (equal (plist-get match :text) "bar live"))
            (should (eq (plist-get match :source) 'buffer))
            (should (plist-get match :buffer-modified))))
      (when (buffer-live-p buffer) (kill-buffer buffer))
      (delete-directory directory t))))

(ert-deftest benedict-files-ripgrep-excludes-ignored-dirty-visitors ()
  (let* ((directory (make-temp-file "benedict-rg-ignore-buffer-" t))
         (ignored (expand-file-name "result-secret" directory))
         (hidden (expand-file-name ".hidden" directory))
         (visible (expand-file-name "visible" directory)) buffers)
    (unwind-protect
        (progn
          (with-temp-file (expand-file-name ".gitignore" directory) (insert "result-*\n"))
          (dolist (file (list ignored hidden visible))
            (with-temp-file file (insert "old\n"))
            (let ((buffer (find-file-noselect file)))
              (push buffer buffers)
              (with-current-buffer buffer (erase-buffer) (insert "needle live\n"))))
          (let* ((result (benedict-files-search directory "needle"))
                 (matches (plist-get result :matches)))
            (should (= (length matches) 1))
            (should (equal (plist-get (car matches) :path) (file-truename visible)))
            (should (eq (plist-get (car matches) :source) 'buffer)))
          (let* ((result (benedict-files-search ignored "needle"))
                 (match (car (plist-get result :matches))))
            (should (= (plist-get result :count) 1))
            (should (equal (plist-get match :path) (file-truename ignored)))
            (should (eq (plist-get match :source) 'buffer))))
      (mapc #'kill-buffer buffers)
      (delete-directory directory t))))

(ert-deftest benedict-files-ripgrep-omits-unverified-new-visitors ()
  (let* ((directory (make-temp-file "benedict-rg-new-buffer-" t))
         (ignored (expand-file-name "result-new" directory))
         (visible (expand-file-name "visible-new" directory)) buffers)
    (unwind-protect
        (progn
          (with-temp-file (expand-file-name ".gitignore" directory) (insert "result-*\n"))
          (dolist (file (list ignored visible))
            (let ((buffer (find-file-noselect file)))
              (push buffer buffers)
              (with-current-buffer buffer (insert "needle live\n"))))
          (let ((result (benedict-files-search directory "needle")))
            (should-not (plist-get result :matches))
            (should (plist-get result :truncated))
            (should (memq 'unverified-buffer (plist-get result :truncation-reasons))))
          (should-not (file-exists-p ignored))
          (should-not (file-exists-p visible)))
      (mapc #'kill-buffer buffers)
      (delete-directory directory t))))

(ert-deftest benedict-files-search-fallback-advances-zero-width-matches ()
  (benedict-files-test--with-file "first\nsecond"
    (let* ((benedict-files-ripgrep-executable nil)
           (result (benedict-files-search path "^" :max-results 5))
           (matches (plist-get result :matches)))
      (should (= (length matches) 2))
      (should (equal (mapcar (lambda (match) (plist-get match :line)) matches) '(1 2)))
      (should-not (plist-get result :truncated))
      (with-temp-file path)
      (let ((empty-result (benedict-files-search path "^" :max-results 5)))
        (should (= (plist-get empty-result :count) 1))
        (should-not (plist-get empty-result :truncated))))))

(ert-deftest benedict-files-search-uses-entire-narrowed-buffer ()
  (benedict-files-test--with-file "disk\n"
    (let ((buffer (find-file-noselect path)))
      (with-current-buffer buffer
        (erase-buffer) (insert "needle outside\nother\n")
        (narrow-to-region 16 (point-max)))
      (let ((result (benedict-files-search path "needle")))
        (should (= (plist-get result :count) 1))
        (should (eq (plist-get (car (plist-get result :matches)) :source) 'buffer))))))

(ert-deftest benedict-files-search-elisp-fallback ()
  (benedict-files-test--with-file "foo\nbar\n"
    (dolist (executable '(nil "benedict-ripgrep-not-installed"))
      (let ((benedict-files-ripgrep-executable executable))
        (should (= (plist-get (benedict-files-search path "foo\\|bar") :count) 2))))))

(ert-deftest benedict-files-search-tool-defaults-to-project-root ()
  (let* ((directory (make-temp-file "benedict-search-root-" t))
         (benedict-current-session (benedict-session-create))
         (tool (benedict-tool-get 'search)) result)
    (unwind-protect
        (progn
          (with-temp-file (expand-file-name "file" directory) (insert "needle"))
          (benedict-session-put benedict-current-session :benedict-project-root directory)
          (funcall (benedict-tool-handler tool)
                   (benedict-invocation-create :id "search" :name 'search :tool tool
                                               :arguments '(:pattern "needle"))
                   (lambda (value) (setq result value)))
          (should-not (benedict-tool-result-value-error-p result))
          (should (equal (plist-get (benedict-tool-result-value-meta result) :path)
                         (file-truename directory)))
          (should (= (plist-get (benedict-tool-result-value-meta result) :count) 1)))
      (delete-directory directory t))))

(ert-deftest benedict-files-search-tool-emits-compact-grouped-content ()
  (let* ((directory (make-temp-file "benedict-search-compact-" t))
         (disk-file (expand-file-name "disk.txt" directory))
         (dirty-file (expand-file-name "dirty.txt" directory))
         (tool (benedict-tool-get 'search))
         dirty-buffer result)
    (unwind-protect
        (progn
          (with-temp-file disk-file
            (insert "hit-one\nhit-two\nhit-three\n  hit-indented\nhit-long-abcdef\n"))
          (with-temp-file dirty-file (insert "old\n"))
          (setq dirty-buffer (find-file-noselect dirty-file))
          (with-current-buffer dirty-buffer
            (erase-buffer) (insert "hit-dirty\n"))
          (funcall (benedict-tool-handler tool)
                   (benedict-invocation-create
                    :id "compact" :name 'search :tool tool
                    :arguments (list :path directory :pattern "hit"
                                     :max_match_characters 10))
                   (lambda (value) (setq result value)))
          (should-not (benedict-tool-result-value-error-p result))
          (let* ((meta (benedict-tool-result-value-meta result))
                 (content (benedict-tool-result-value-content result))
                 (compact (car (read-from-string content)))
                 (files (plist-get compact :files))
                 (disk-entry (seq-find (lambda (e)
                                         (equal (plist-get e :path) (file-truename disk-file)))
                                       files))
                 (dirty-entry (seq-find (lambda (e)
                                          (equal (plist-get e :path) (file-truename dirty-file)))
                                        files)))
            ;; Raw :meta retains flat :matches for Elisp callers.
            (should (= (length (plist-get meta :matches)) 6))
            ;; Compact content is grouped and substantially smaller.
            (should (< (length content) (length (prin1-to-string meta))))
            (should-not (plist-member compact :matches))
            (should-not (plist-member compact :files-skipped-large))
            (should (eq (plist-get compact :truncated) t))
            (should (memq 'match-characters (plist-get compact :truncation-reasons)))
            ;; Default disk/unmodified fields are omitted.
            (should disk-entry)
            (should-not (plist-member disk-entry :source))
            (should-not (plist-member disk-entry :buffer-modified))
            (let* ((disk-matches (plist-get disk-entry :matches))
                   (first (nth 0 disk-matches))
                   (indented (nth 3 disk-matches))
                   (long (nth 4 disk-matches)))
              (should (= (length disk-matches) 5))
              (should-not (plist-member first :column))
              (should-not (plist-member first :text-truncated))
              (should-not (plist-member first :path))
              (should (= (plist-get indented :column) 2))
              (should (eq (plist-get long :text-truncated) t)))
            ;; Non-default buffer source and modified flag are preserved.
            (should dirty-entry)
            (should (eq (plist-get dirty-entry :source) 'buffer))
            (should (eq (plist-get dirty-entry :buffer-modified) t))))
      (when (buffer-live-p dirty-buffer) (kill-buffer dirty-buffer))
      (delete-directory directory t))))

(ert-deftest benedict-files-relative-paths-resolve-from-project-root ()
  "Relative paths in read-file and search resolve against `:benedict-project-root'."
  (let* ((directory (make-temp-file "benedict-files-rel-" t))
         (subdir (expand-file-name "sub" directory))
         (file (expand-file-name "note.txt" subdir))
         (session (benedict-session-create)))
    (unwind-protect
        (progn
          (make-directory subdir)
          (write-region "hello relative\n" nil file nil 'silent)
          (benedict-session-put session :benedict-project-root directory)
          (let* ((benedict-current-session session)
                 (read-res (benedict-files-read "sub/note.txt"))
                 (search-res (benedict-files-search "sub/note.txt" "relative")))
            (should (equal (plist-get read-res :path) (file-truename file)))
            (should (equal (plist-get read-res :content) "hello relative\n"))
            (should (= (plist-get search-res :count) 1))
            (should (equal (plist-get (car (plist-get search-res :matches)) :path)
                           (file-truename file)))))
      (delete-directory directory t))))

(ert-deftest benedict-files-review-orders-checks-and-distinguishes-anchors ()
  "Review checks dirty buffer and staleness before anchors and separates missing from duplicate."
  (benedict-files-test--with-file "dup dup\nsecret-content\n"
    (let* ((identity (plist-get (benedict-files-read path) :disk-identity))
           (make-inv (lambda (old expected)
                       (benedict-invocation-create
                        :name 'edit-file
                        :tool (benedict-tool-get 'edit-file)
                        :arguments (list :path path :old_text old :new_text "x"
                                         :expected_identity expected)))))
      (let ((missing-err (should-error (benedict-files-review (funcall make-inv "absent" identity))
                                       :type 'benedict-files-ambiguous)))
        (should (string-match-p "was not found" (error-message-string missing-err)))
        (should-not (string-match-p "secret-content" (error-message-string missing-err))))
      (let ((dup-err (should-error (benedict-files-review (funcall make-inv "dup" identity))
                                   :type 'benedict-files-ambiguous)))
        (should (string-match-p "occurs more than once" (error-message-string dup-err)))
        (should-not (string-match-p "secret-content" (error-message-string dup-err))))
      ;; Stale identity takes precedence over missing anchor.
      (should-error (benedict-files-review (funcall make-inv "absent" "bad-identity"))
                    :type 'benedict-files-stale)
      ;; Dirty buffer takes precedence over both stale identity and missing anchor.
      (let ((buffer (find-file-noselect path)))
        (unwind-protect
            (progn
              (with-current-buffer buffer (goto-char (point-max)) (insert "dirty"))
              (should-error (benedict-files-review (funcall make-inv "absent" "bad-identity"))
                            :type 'benedict-files-dirty-buffer))
          (with-current-buffer buffer (set-buffer-modified-p nil))
          (kill-buffer buffer)))
      ;; Unusable diff budget fails review preflight.
      (let ((benedict-files-max-diff-characters 1))
        (should-error (benedict-files-review (funcall make-inv "absent" identity))
                      :type 'benedict-files-error)))))

(ert-deftest benedict-files-read-tool-emits-verbatim-content-and-round-trips ()
  "The read-file tool emits a one-line metadata header, `---', and verbatim content."
  (let* ((dir (make-temp-file "benedict-files-verbatim-" t))
         (tool (benedict-tool-get 'read-file))
         (edit-tool (benedict-tool-get 'edit-file)))
    (unwind-protect
        (dolist (case
                 (list (cons "quotes.el" "(insert \"hello \\\"world\\\"\\n\\\\path\\\\to\\\\file\\n\")\n")
                       (cons "empty.txt" "")
                       (cons "newlines.txt" "\nfirst\nlast\n\n")
                       (cons "spoof.txt" "(:path \"/fake\" :start-line 1 :end-line 1)\n---\nfake")
                       (cons "plist.txt" "(:path \"/x\" :start-line 1 :end-line 1 :content \"y\")")
                       (cons "odd\nname.txt" "line with \"quotes\" and \\backslash")))
          (let* ((path (expand-file-name (car case) dir))
                 (body (cdr case))
                 result)
            (with-temp-file path (insert body))
            (let ((invocation (benedict-invocation-create
                               :id "read" :name 'read-file
                               :arguments (list :path path) :tool tool)))
              (funcall (benedict-tool-handler tool) invocation (lambda (v) (setq result v))))
            (should-not (benedict-tool-result-value-error-p result))
            (let* ((meta (benedict-tool-result-value-meta result))
                   (text (benedict-tool-result-value-content result))
                   (nl (string-search "\n" text)))
              (should nl)
              (should (equal (substring text nl (+ nl 5)) "\n---\n"))
              (let ((header (car (read-from-string (substring text 0 nl))))
                    (raw (substring text (+ nl 5))))
                (should-not (plist-member header :content))
                (should (equal raw body))
                (should (equal (plist-get meta :content) body))
                (dolist (key '(:path :source :buffer-modified :identity :disk-identity
                                     :start-line :end-line :total-lines :truncated))
                  (should (plist-member header key))
                  (should (equal (plist-get header key) (plist-get meta key))))
                ;; Verbatim content works directly as edit-file old_text.
                (when (equal (car case) "quotes.el")
                  (let (edit-result)
                    (funcall (benedict-tool-handler edit-tool)
                             (benedict-invocation-create
                              :id "edit" :name 'edit-file
                              :arguments (list :path path :old_text raw :new_text "replaced\n"
                                               :expected_identity (plist-get header :disk-identity))
                              :tool edit-tool)
                             (lambda (v) (setq edit-result v)))
                    (should-not (benedict-tool-result-value-error-p edit-result))
                    (should (equal (with-temp-buffer (insert-file-contents path) (buffer-string))
                                   "replaced\n"))))))))
      (delete-directory dir t))
    ;; Truncated reads preserve :line-truncated and :next-start-line in the header.
    (benedict-files-test--with-file "abcdefghij\nklm\n"
      (let (result)
        (funcall (benedict-tool-handler tool)
                 (benedict-invocation-create
                  :id "trunc" :name 'read-file
                  :arguments (list :path path :max_characters 5) :tool tool)
                 (lambda (v) (setq result v)))
        (let* ((text (benedict-tool-result-value-content result))
               (nl (string-search "\n" text))
               (header (car (read-from-string (substring text 0 nl))))
               (raw (substring text (+ nl 5))))
          (should (equal raw "abcde"))
          (should (eq (plist-get header :truncated) t))
          (should (eq (plist-get header :line-truncated) t))
          (should (= (plist-get header :next-start-line) 2)))))))

(ert-deftest benedict-files-read-format-json-fallback-and-hostile-printer ()
  "Binary/raw-byte reads fall back to prin1 for JSON safety, and headers ignore hostile printer vars."
  (require 'benedict-api-openai-responses)
  (let* ((dir (make-temp-file "benedict-files-binary-" t))
         (path (expand-file-name "raw.bin" dir))
         (raw-bytes (unibyte-string 0 1 255 0 255 128 128 30 27 13))
         (raw-multibyte (decode-coding-string raw-bytes 'no-conversion))
         (tool (benedict-tool-get 'read-file)))
    (unwind-protect
        (progn
          (let ((coding-system-for-write 'no-conversion))
            (write-region raw-bytes nil path nil 'silent))
          ;; Real tool read -> openai-responses request JSON serialization succeeds.
          (let (result)
            (funcall (benedict-tool-handler tool)
                     (benedict-invocation-create
                      :id "bin" :name 'read-file
                      :arguments (list :path path) :tool tool)
                     (lambda (v) (setq result v)))
            (should-not (benedict-tool-result-value-error-p result))
            (let* ((content (benedict-tool-result-value-content result))
                   (model (benedict-model-create :id "m" :provider 'p :api 'openai-responses))
                   (entry (benedict-entry-create
                           :role 'tool-result
                           :content (benedict-block-tool-result "bin" 'read-file content)))
                   (call (benedict-entry-create
                          :role 'assistant
                          :content (benedict-block-tool-call "bin" 'read-file nil)))
                   (body (benedict-api-openai-responses--build
                          (list :entries (list call entry) :tools nil) model)))
              (should (string-search "function_call_output" body))
              ;; Fallback is a readable prin1 plist with :content.
              (let ((parsed (car (read-from-string content))))
                (should (plist-member parsed :content))
                (should (equal (plist-get parsed :disk-identity)
                               (secure-hash 'sha256 raw-bytes))))))
          ;; Direct formatter checks for both unibyte and multibyte raw bytes in content and path.
          (dolist (sample (list (list :path path :start-line 1 :end-line 1 :content raw-bytes)
                                (list :path path :start-line 1 :end-line 1
                                      :content (string #x110000))
                                (list :path path :start-line 1 :end-line 1 :content raw-multibyte)
                                (list :path raw-bytes :start-line 1 :end-line 1 :content "ok")
                                (list :path raw-multibyte :start-line 1 :end-line 1 :content "ok")))
            (let ((formatted (benedict-files--format-read-result sample)))
              (should (stringp (json-serialize (list :s formatted) :false-object :false)))))
          ;; Hostile printer settings still emit literal decimal integers in the header.
          (let* ((print-integers-as-characters t)
                 (print-length 1)
                 (print-level 1)
                 (print-escape-newlines nil)
                 (formatted (benedict-files--format-read-result
                             (list :path "/tmp/a\nb" :start-line 65 :end-line 66
                                   :total-lines 97 :truncated nil :content "ok")))
                 (nl (string-search "\n" formatted)))
            (should nl)
            (let ((header (substring formatted 0 nl)))
              (should (string-search ":start-line 65" header))
              (should (string-search ":end-line 66" header))
              (should (string-search ":total-lines 97" header))
              (should-not (string-search "?A" header)))))
      (delete-directory dir t))))

(provide 'benedict-files-test)
;;; benedict-files-test.el ends here
