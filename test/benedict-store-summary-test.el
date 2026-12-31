;;; benedict-store-summary-test.el --- Summary page integration tests -*- lexical-binding: t; -*-

;;; Commentary:
;; Summary headers are atomic and preserve their complete source tree.

;;; Code:
(require 'ert)
(require 'cl-lib)
(require 'benedict-store)

(defun benedict-store-summary-test--append (store role text &optional meta)
  "Append ROLE, TEXT and META to STORE."
  (benedict-store-append
   store (benedict-transcript-append
          (benedict-store-transcript store)
          (benedict-entry-create :role role :content text :meta meta))))

(ert-deftest benedict-store-summary-public-roundtrip-and-continuation ()
  "A summary and its source survive reload and a subsequent writable page."
  (benedict-test-with-store-dir directory
    (let* ((store (benedict-store-open "summary" :directory directory))
           (tree (benedict-store-transcript store))
           (first (benedict-store-summary-test--append store 'user "first"))
           (branch (benedict-store-summary-test--append store 'assistant "old branch")))
      (benedict-transcript-fork tree (benedict-entry-id first))
      (benedict-store-set-head store (benedict-entry-id first))
      (let* ((note (benedict-store-summary-test--append store 'note "instruction" '(:context t)))
             (call (benedict-store-append
                    store (benedict-transcript-append
                           tree (benedict-entry-create :role 'assistant :content
                                                       (list (benedict-block-tool-call "c" 'tool nil))))))
             (result (benedict-store-append
                      store (benedict-transcript-append
                             tree (benedict-entry-create :role 'tool-result :content
                                                         (list (benedict-block-tool-result "c" 'tool "ok"))))))
             (head (benedict-entry-id result))
             (cursor (copy-tree (benedict-store-cursor store)))
             (before (mapcar #'benedict-store-entry->form (benedict-transcript-entries tree)))
             (summary (benedict-store-publish-summary
                       store cursor head (list (benedict-entry-id note))
                       (list (benedict-entry-id call) head) (list (benedict-entry-id note))
                       (benedict-entry-create :role 'note :content "summary" :meta '(:context t))))
             (id (benedict-entry-id summary))
             (metadata (benedict-entry-meta-get summary :benedict-store-compaction)))
        (should (equal (benedict-entry-parent summary) (benedict-entry-id first)))
        (should (= 1 (benedict-entry-id-counter id)))
        (should (equal (benedict-entry-id-namespace id) (car (benedict-store-cursor store))))
        (should (equal metadata (list :source-head head :replaced-ids (list (benedict-entry-id note))
                                      :suffix-ids (list (benedict-entry-id call) head)
                                      :note-ids (list (benedict-entry-id note)))))
        (let* ((loaded (benedict-store-load "summary" :directory directory))
               (tip (car (benedict-store-snapshot-tips (benedict-store-snapshot "summary" :directory directory))))
               (next (benedict-store-continue tip)))
          (should (equal (benedict-transcript-head loaded) id))
          (should (equal before (mapcar #'benedict-store-entry->form
                                        (butlast (benedict-transcript-entries loaded)))))
          (should (equal (mapcar #'benedict-entry-text
                                 (benedict-transcript-path loaded (benedict-entry-id branch)))
                         '("first" "old branch")))
          (should (equal (benedict-entry-meta-get (benedict-transcript-entry loaded id)
                                                 :benedict-store-compaction) metadata))
          (let ((continuation (benedict-store-summary-test--append next 'user "continue")))
            (should (equal (benedict-entry-parent continuation) id))
            (should (= 1 (benedict-entry-id-counter (benedict-entry-id continuation))))
            (should (equal (benedict-transcript-head
                            (benedict-store-load "summary" :directory directory))
                           (benedict-entry-id continuation)))))))))

(ert-deftest benedict-store-summary-rejects-stale-and-invalid-candidates ()
  "Both source pins and all range IDs are checked without publishing."
  (benedict-test-with-store-dir directory
    (let* ((store (benedict-store-open "stale" :directory directory))
           (tree (benedict-store-transcript store))
           (one (benedict-store-summary-test--append store 'user "one"))
           (head (benedict-entry-id one))
           (cursor (copy-tree (benedict-store-cursor store)))
           (two (benedict-store-summary-test--append store 'user "two"))
           (candidate (benedict-entry-create :role 'note :content "summary")))
      (benedict-transcript-fork tree head)
      (benedict-store-set-head store head)
      (let ((current (copy-tree (benedict-store-cursor store)))
            (files (directory-files (benedict-store-file store) nil nil t)))
        (dolist (case (list (list cursor head (list head) nil nil)
                            (list current (benedict-entry-id two) (list head) nil nil)
                            (list current head nil nil nil)
                            (list current head (list head) (list (benedict-entry-id two)) nil)
                            (list current head (list head) nil (list head))))
          (should-error (apply #'benedict-store-publish-summary store
                               (append case (list candidate)))
                        :type 'benedict-store-error)
          (should (equal files (directory-files (benedict-store-file store) nil nil t)))
          (should (equal (benedict-transcript-head tree) head))
          (should (equal (benedict-store-cursor store) current))
          (should (eq (benedict-store-state store) 'active)))
        (benedict-transcript-fork tree nil)
        (should-error (benedict-store-publish-summary store current head (list head) nil nil candidate)
                      :type 'benedict-store-error)
        (should (equal files (directory-files (benedict-store-file store) nil nil t)))))))

(defun benedict-store-summary-test--frame (record)
  "Return RECORD framed as a Format 3 unibyte record."
  (let* ((text (benedict-store--print-record record))
         (payload (encode-coding-string (substring text 0 -1) 'utf-8-emacs-unix)))
    (concat (number-to-string (length payload)) "\n" payload "\n")))

(ert-deftest benedict-store-summary-replay-rejects-damaged-headers ()
  "Strict replay rejects malformed summary entries and reconstruction metadata."
  (dolist (damage '(source range suffix notes parent id missing-entry extra-key))
    (benedict-test-with-store-dir directory
      (let* ((store (benedict-store-open "damage" :directory directory))
             (entry (benedict-store-summary-test--append store 'user "source"))
             (head (benedict-entry-id entry)))
        (benedict-store-publish-summary
         store (copy-tree (benedict-store-cursor store)) head (list head) nil nil
         (benedict-entry-create :role 'note :content "summary"))
        (let* ((cursor (benedict-store-cursor store))
               (file (expand-file-name (format "%s.page" (car cursor)) (benedict-store-file store)))
               (record (caar (car (benedict-store--read-page file (car cursor)))))
               (form (plist-get record :entry))
               (meta (plist-get (plist-get form :meta) :benedict-store-compaction)))
          (pcase damage
            ('source (plist-put meta :source-head "wrong"))
            ('range (plist-put meta :replaced-ids '("unknown")))
            ('suffix (plist-put meta :suffix-ids (list head)))
            ('notes (plist-put meta :note-ids (list head)))
            ('parent (plist-put form :parent head))
            ('id (plist-put form :id (benedict-entry-mint-id "damage" 2 (car cursor))))
            ('missing-entry (setq record (cl-loop for (key value) on record by #'cddr
                                                  unless (eq key :entry) append (list key value))))
            ('extra-key (setq record (append record '(:unexpected t)))))
          (delete-file file)
          (with-file-modes #o600
            (let ((coding-system-for-write 'no-conversion))
              (write-region (benedict-store-summary-test--frame record) nil file nil 'silent)))
          (should-error (benedict-store-load "damage" :directory directory)
                        :type 'benedict-store-error))))))

(ert-deftest benedict-store-summary-metadata-is-reserved ()
  "Ordinary entries cannot claim summary provenance, on write or replay."
  (dolist (mode '(write replay))
    (benedict-test-with-store-dir directory
      (let* ((store (benedict-store-open "reserved" :directory directory))
             (entry (benedict-transcript-append
                     (benedict-store-transcript store)
                     (benedict-entry-create
                      :role 'note :content "spoof"
                      :meta (if (eq mode 'write) '(:benedict-store-compaction (:source-head "x")))))))
        (if (eq mode 'write)
            (should-error (benedict-store-append store entry) :type 'benedict-store-error)
          (benedict-store-append store entry)
          (let* ((cursor (benedict-store-cursor store))
                 (file (expand-file-name (format "%s.page" (car cursor))
                                         (benedict-store-file store)))
                 (records (car (benedict-store--read-page file (car cursor))))
                 (header (caar records))
                 (record (car (nth (cadr cursor) records)))
                 (form (plist-get record :entry)))
            (plist-put form :meta '(:benedict-store-compaction (:source-head "x")))
            (delete-file file)
            (with-file-modes #o600
              (let ((coding-system-for-write 'no-conversion))
                (write-region (concat (benedict-store-summary-test--frame header)
                                      (benedict-store-summary-test--frame record))
                              nil file nil 'silent)))
            (should-error (benedict-store-load "reserved" :directory directory)
                          :type 'benedict-store-error)))))))

(ert-deftest benedict-store-summary-all-small-ranges-roundtrip ()
  "Enumerate every nonempty range in several source path lengths."
  (cl-loop for count from 1 to 5 do
           (cl-loop for start from 0 below count do
                    (cl-loop for end from (1+ start) to count do
                             (benedict-test-with-store-dir directory
                               (let* ((store (benedict-store-open "ranges" :directory directory))
                                      (entries (cl-loop for i below count collect
                                                        (benedict-store-summary-test--append
                                                         store 'user (format "%d" i))))
                                      (ids (mapcar #'benedict-entry-id entries))
                                      (head (car (last ids)))
                                      (summary (benedict-store-publish-summary
                                                store (copy-tree (benedict-store-cursor store))
                                                head (cl-subseq ids start end) (nthcdr end ids) nil
                                                (benedict-entry-create :role 'note :content "sum")))
                                      (loaded (benedict-store-load "ranges" :directory directory)))
                                 (should (equal (benedict-entry-parent summary)
                                                (and (> start 0) (nth (1- start) ids))))
                                 (should (equal (benedict-transcript-head loaded)
                                                (benedict-entry-id summary)))
                                 (should (equal (mapcar #'benedict-store-entry->form
                                                        (benedict-transcript-entries loaded))
                                                (mapcar #'benedict-store-entry->form
                                                        (benedict-transcript-entries
                                                         (benedict-store-transcript store)))))))))))

(provide 'benedict-store-summary-test)
;;; benedict-store-summary-test.el ends here
