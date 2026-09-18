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
       (delete-file path))))

(ert-deftest benedict-files-ranged-read-is-identifiable-and-bounded ()
  (benedict-files-test--with-file "one\ntwo\nthree"
    (let ((result (benedict-files-read path :start-line 2 :end-line 3
                                      :max-characters 5)))
      (should (eq (plist-get result :source) 'disk))
      (should (stringp (plist-get result :identity)))
      (should (equal (plist-get result :content) "two\nt"))
      (should (plist-get result :truncated)))))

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
    (let* ((identity (plist-get (benedict-files-read path) :identity))
           (buffer (find-file-noselect path)))
      (with-current-buffer buffer (goto-char (point-max)) (insert " unsaved"))
      (should-error (benedict-files-write path "replacement" identity)
                    :type 'benedict-files-dirty-buffer)
      (should (equal (with-temp-buffer (insert-file-contents path) (buffer-string)) "disk")))))

(ert-deftest benedict-files-write-refreshes-clean-buffer-and-preserves-point ()
  (benedict-files-test--with-file "abcdef"
    (let* ((buffer (find-file-noselect path))
           (identity (plist-get (benedict-files-read path) :identity)))
      (with-current-buffer buffer (goto-char 4))
      (let ((result (benedict-files-write path "abcXYZdef" identity)))
        (should (equal (plist-get result :changed-paths) (list path)))
        (should (string-match-p "^-abcdef" (plist-get result :diff)))
        (with-current-buffer buffer
          (should (equal (buffer-string) "abcXYZdef"))
          (should (= (point) 4)))))))

(ert-deftest benedict-files-edit-rejects-stale-and-ambiguous-anchors ()
  (benedict-files-test--with-file "same same"
    (let ((identity (plist-get (benedict-files-read path) :identity)))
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

(provide 'benedict-files-test)
;;; benedict-files-test.el ends here
