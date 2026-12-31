;;; benedict-store-race-test.el --- Cross-process store publication tests  -*- lexical-binding: t; -*-

;;; Commentary:
;; Worker barriers make publication and process death deterministic.

;;; Code:
(require 'ert)
(require 'cl-lib)
(require 'benedict-store)

(defun benedict-store-race-test--start (directory mode label)
  "Start a worker for DIRECTORY with MODE and LABEL."
  (let ((process-environment
         (append (list (concat "BENEDICT_RACE_DIRECTORY=" directory)
                       (concat "BENEDICT_RACE_MODE=" mode)
                       (concat "BENEDICT_RACE_LABEL=" label))
                 process-environment)))
    (make-process
     :name (format "benedict-race-%s-%s" mode label)
     :buffer (generate-new-buffer " *benedict-race*")
     :command (list (expand-file-name invocation-name invocation-directory)
                    "--batch" "-Q"
                    "-L" (expand-file-name "core" benedict-test-root)
                    "-L" (expand-file-name "ext" benedict-test-root)
                    "-l" (expand-file-name "test/benedict-store-race-worker.el"
                                           benedict-test-root))
     :connection-type 'pipe :noquery t)))

(defun benedict-store-race-test--receive (process)
  "Wait for PROCESS's next explicit barrier and return its value."
  (let (result)
    (while (not result)
      (with-current-buffer (process-buffer process)
        (goto-char (point-min))
        (when (re-search-forward "BENEDICT-SYNC \\([^\n]+\\)\n" nil t)
          (setq result (read (match-string 1)))
          (delete-region (point-min) (point))))
      (unless result
        (unless (and (process-live-p process) (accept-process-output process 15))
          (error "Worker failed or timed out: %s" (with-current-buffer
                                                      (process-buffer process)
                                                    (buffer-string))))))
    result))

(defun benedict-store-race-test--release (process)
  "Release PROCESS from its barrier."
  (process-send-string process "go\n"))

(defun benedict-store-race-test--stop (process)
  "Kill PROCESS if necessary and dispose of its buffer."
  (when (process-live-p process) (delete-process process))
  (when (buffer-live-p (process-buffer process))
    (kill-buffer (process-buffer process))))

(defun benedict-store-race-test--append (store text)
  "Append TEXT to STORE and return the entry."
  (benedict-store-append
   store (benedict-transcript-append
          (benedict-store-transcript store)
          (benedict-entry-create :role 'user :content text))))

(defun benedict-store-race-test--ids (transcript)
  "Return the sorted unique IDs in TRANSCRIPT, asserting no duplicates."
  (let* ((ids (mapcar #'benedict-entry-id (benedict-transcript-entries transcript)))
         (unique (delete-dups (copy-sequence ids))))
    (should (= (length ids) (length unique)))
    (sort unique #'string<)))

(ert-deftest benedict-store-race-independent-snapshots ()
  "Independent Emacsen preserve both forks and a source that advances and seals."
  (benedict-test-with-store-dir directory
    (let* ((source (benedict-store-open "race" :directory directory))
           (base (benedict-store-race-test--append source "base"))
           (left (benedict-store-race-test--start directory "continue" "left"))
           (right (benedict-store-race-test--start directory "continue" "right")))
      (unwind-protect
          (progn
            (should (eq (benedict-store-race-test--receive left) 'ready))
            (should (eq (benedict-store-race-test--receive right) 'ready))
            (let ((source-entry (benedict-store-race-test--append source "source")))
              (benedict-store-race-test--release left)
              (benedict-store-race-test--release right)
              (benedict-store-close source)
              (pcase-let* ((`(done ,left-first ,left-second ,left-head)
                            (benedict-store-race-test--receive left))
                           (`(done ,right-first ,_right-second ,right-head)
                            (benedict-store-race-test--receive right))
                           (tips (benedict-store-snapshot-tips
                                  (benedict-store-snapshot "race" :directory directory)))
                           (transcripts
                            (mapcar (lambda (tip)
                                      (benedict-store-load "race" :directory directory :tip tip))
                                    tips))
                           (base-id (benedict-entry-id base))
                           (source-id (benedict-entry-id source-entry))
                           (all (sort (delete-dups
                                       (apply #'append
                                              (mapcar #'benedict-store-race-test--ids transcripts)))
                                      #'string<)))
                (should (= 3 (length tips)))
                (should-error (benedict-store-load "race" :directory directory)
                              :type 'benedict-store-choice-required)
                (dolist (case `((,source-id ,base-id ,source-id)
                                (,left-second ,base-id ,left-first ,left-second)
                                (,base-id ,base-id ,right-first)))
                  (let ((tree (cl-find (car case) transcripts
                                       :key #'benedict-transcript-head :test #'equal)))
                    (should tree)
                    (should (equal (benedict-store-race-test--ids tree)
                                   (sort (cdr case) #'string<)))))
                (should (= 1 (benedict-entry-id-counter left-first)))
                (should (= 1 (benedict-entry-id-counter right-first)))
                (should (= 1 (benedict-entry-id-counter left-second)))
                (should-not (equal left-first right-first))
                (should (equal all (sort (list base-id source-id left-first left-second right-first)
                                         #'string<)))
                (should (equal left-head left-second))
                (should (equal right-head base-id))
                (dolist (case `((,source-id ("base" "source"))
                                (,left-second ("base" "left-second"))
                                (,base-id ("base"))))
                  (let ((transcript (cl-find (car case) transcripts
                                             :key #'benedict-transcript-head :test #'equal)))
                    (should transcript)
                    (should (equal (mapcar #'benedict-entry-text
                                           (benedict-transcript-path transcript))
                                   (cadr case)))))
                (let ((left-tree (cl-find left-second transcripts
                                          :key #'benedict-transcript-head :test #'equal))
                      (right-tree (cl-find base-id transcripts
                                           :key #'benedict-transcript-head :test #'equal)))
                  (should (equal (mapcar #'benedict-entry-text
                                         (benedict-transcript-path left-tree left-first))
                                 '("base" "left")))
                  (should (equal (mapcar #'benedict-entry-text
                                         (benedict-transcript-path right-tree right-first))
                                 '("base" "right")))))))
        (benedict-store-race-test--stop left)
        (benedict-store-race-test--stop right)))))

(ert-deftest benedict-store-race-killed-at-publication-barriers ()
  "A killed writer exposes only complete appended records without staging files."
  (dolist (case '(("before-link" nil nil) ("after-link" t nil) ("before-ack" t nil)))
    (pcase-let ((`(,mode ,published ,staged) case))
      (benedict-test-with-store-dir directory
        (let* ((source (benedict-store-open "race" :directory directory))
               (base (benedict-store-race-test--append source "base"))
               (page-dir (benedict-store-file source)))
          (benedict-store-close source)
          (let ((worker (benedict-store-race-test--start directory mode "crash")))
            (unwind-protect
                (progn
                  (should (eq (benedict-store-race-test--receive worker) 'ready))
                  (benedict-store-race-test--release worker)
                  (pcase-let* ((`(barrier ,uncertain-id)
                                (benedict-store-race-test--receive worker))
                               (staging (directory-files page-dir nil "\\`\\.benedict-stage-")))
                    (should (eq (not (null staging)) staged))
                    (benedict-store-race-test--stop worker)
                    (should (equal staging
                                   (directory-files page-dir nil "\\`\\.benedict-stage-")))
                    (let* ((tips (benedict-store-snapshot-tips
                                  (benedict-store-snapshot "race" :directory directory)))
                           (tip (car tips))
                           (loaded (benedict-store-load "race" :directory directory :tip tip))
                           (expected (if published
                                         (list (benedict-entry-id base) uncertain-id)
                                       (list (benedict-entry-id base)))))
                      (should (= 1 (length tips)))
                      (should (equal (benedict-store-race-test--ids loaded)
                                     (sort expected #'string<)))
                      (should (equal (benedict-transcript-head loaded)
                                     (if published uncertain-id (benedict-entry-id base))))
                      (should (equal (mapcar #'benedict-entry-text
                                             (benedict-transcript-path loaded))
                                     (if published '("base" "uncertain") '("base"))))
                      (should (memq 'unsealed (benedict-store-tip-reasons tip))))))
              (benedict-store-race-test--stop worker))))))))

(ert-deftest benedict-store-race-uncertain-writer-is-retired ()
  "An error at any publication barrier retires the writer without retrying."
  (dolist (case '((before-link nil) (after-link t) (before-ack t)))
    (pcase-let ((`(,mode ,published) case))
      (benedict-test-with-store-dir directory
        (let* ((store (benedict-store-open "race" :directory directory))
               (base (benedict-store-race-test--append store "base"))
               (entry (benedict-transcript-append
                       (benedict-store-transcript store)
                       (benedict-entry-create :role 'user :content "uncertain")))
               (real-write (symbol-function 'write-region))
               (real-publish (symbol-function 'benedict-store--publish)))
          (cl-letf (((symbol-function 'write-region)
                     (lambda (start end filename &optional append &rest rest)
                       (if (and append (string-suffix-p ".page" filename))
                           (progn
                             (when (eq mode 'before-link) (signal 'file-error '("injected")))
                             (prog1 (apply real-write start end filename append rest)
                               (when (eq mode 'after-link) (signal 'file-error '("injected")))))
                         (apply real-write start end filename append rest))))
                    ((symbol-function 'benedict-store--publish)
                     (lambda (&rest args)
                       (prog1 (apply real-publish args)
                         (when (eq mode 'before-ack) (signal 'file-error '("injected")))))))
            (should-error (benedict-store-append store entry) :type 'file-error))
          (should-error (benedict-store-append store entry) :type 'benedict-store-error)
          (should-error (benedict-store-close store) :type 'benedict-store-error)
          (let ((loaded (benedict-store-load "race" :directory directory)))
            (should (equal (benedict-store-race-test--ids loaded)
                           (sort (if published
                                     (list (benedict-entry-id base) (benedict-entry-id entry))
                                   (list (benedict-entry-id base)))
                                 #'string<)))))))))

(ert-deftest benedict-store-race-seal-before-continuation ()
  "A later seal does not change the cursor already selected by a worker."
  (benedict-test-with-store-dir directory
    (let* ((source (benedict-store-open "race" :directory directory))
           (base (benedict-store-race-test--append source "base"))
           (worker (benedict-store-race-test--start directory "seal" "seal-first")))
      (unwind-protect
          (progn
            (should (eq (benedict-store-race-test--receive worker) 'ready))
            (benedict-store-close source)
            (benedict-store-race-test--release worker)
            (should (eq (benedict-store-race-test--receive worker) 'continued))
            (let* ((tips (benedict-store-snapshot-tips
                          (benedict-store-snapshot "race" :directory directory)))
                   (tip (car tips)))
              (should (= 1 (length tips)))
              (should-not (benedict-store-tip-sealed tip))
              (should (equal (benedict-store-tip-head tip) (benedict-entry-id base)))
              (should (equal (mapcar #'benedict-entry-text
                                     (benedict-transcript-path
                                      (benedict-store-load "race" :directory directory)))
                             '("base")))))
        (benedict-store-race-test--stop worker)))))

(ert-deftest benedict-store-race-continuation-before-seal ()
  "A seal racing a published continuation does not become a separate tip."
  (benedict-test-with-store-dir directory
    (let* ((source (benedict-store-open "race" :directory directory))
           (base (benedict-store-race-test--append source "base"))
           (worker (benedict-store-race-test--start directory "seal" "continue-first")))
      (unwind-protect
          (progn
            (should (eq (benedict-store-race-test--receive worker) 'ready))
            (benedict-store-race-test--release worker)
            (should (eq (benedict-store-race-test--receive worker) 'continued))
            (benedict-store-close source)
            (let* ((tips (benedict-store-snapshot-tips
                          (benedict-store-snapshot "race" :directory directory)))
                   (tip (car tips)))
              (should (= 1 (length tips)))
              (should-not (benedict-store-tip-sealed tip))
              (should (equal (benedict-store-tip-head tip) (benedict-entry-id base)))
              (should (equal (mapcar #'benedict-entry-text
                                     (benedict-transcript-path
                                      (benedict-store-load "race" :directory directory)))
                             '("base")))))
        (benedict-store-race-test--stop worker)))))

(ert-deftest benedict-store-race-killed-during-head-only-fork ()
  "A killed fork leaves either the old head or the complete new head."
  (dolist (case '(("fork-before-link" nil t)
                  ("fork-after-link" t t)
                  ("fork-before-ack" t nil)))
    (pcase-let ((`(,mode ,published ,staged) case))
      (benedict-test-with-store-dir directory
        (let* ((source (benedict-store-open "race" :directory directory))
               (base (benedict-store-race-test--append source "base"))
               (page-dir (benedict-store-file source)))
          (benedict-store-close source)
          (let ((worker (benedict-store-race-test--start directory mode "fork")))
            (unwind-protect
                (progn
                  (should (eq (benedict-store-race-test--receive worker) 'ready))
                  (benedict-store-race-test--release worker)
                  (should (equal (benedict-store-race-test--receive worker) '(barrier nil)))
                  (should (eq (not (null (directory-files
                                          page-dir nil "\\`\\.benedict-stage-"))) staged))
                  (benedict-store-race-test--stop worker)
                  (let* ((tips (benedict-store-snapshot-tips
                                (benedict-store-snapshot "race" :directory directory)))
                         (loaded (benedict-store-load "race" :directory directory)))
                    (should (= 1 (length tips)))
                    (should (equal (benedict-store-race-test--ids loaded)
                                   (list (benedict-entry-id base))))
                    (should (equal (benedict-transcript-head loaded)
                                   (unless published (benedict-entry-id base))))))
              (benedict-store-race-test--stop worker))))))))

(ert-deftest benedict-store-race-killed-during-summary-publication ()
  "A crash publishes either the old head or a complete summary, never a rewind."
  (dolist (case '(("summary-before-link" nil t)
                  ("summary-after-link" t t)
                  ("summary-before-ack" t nil)))
    (pcase-let ((`(,mode ,published ,staged) case))
      (benedict-test-with-store-dir directory
        (let* ((source (benedict-store-open "race" :directory directory))
               (base (benedict-store-race-test--append source "base"))
               (page-dir (benedict-store-file source)))
          (benedict-store-close source)
          (let ((worker (benedict-store-race-test--start directory mode "summary")))
            (unwind-protect
                (progn
                  (should (eq (benedict-store-race-test--receive worker) 'ready))
                  (benedict-store-race-test--release worker)
                  (should (equal (benedict-store-race-test--receive worker) '(barrier nil)))
                  (should (eq (not (null (directory-files
                                          page-dir nil "\\`\\.benedict-stage-"))) staged))
                  (benedict-store-race-test--stop worker)
                  (let* ((tips (benedict-store-snapshot-tips
                                (benedict-store-snapshot "race" :directory directory)))
                         (loaded (benedict-store-load "race" :directory directory))
                         (head (benedict-transcript-entry loaded (benedict-transcript-head loaded))))
                    (should (= 1 (length tips)))
                    (should (benedict-transcript-entry loaded (benedict-entry-id base)))
                    (should (equal (benedict-entry-text head) (if published "summary" "base")))
                    (when published
                      (should-not (benedict-entry-parent head))
                      (should (equal (plist-get (benedict-entry-meta-get
                                                 head :benedict-store-compaction)
                                                :source-head)
                                     (benedict-entry-id base))))))
              (benedict-store-race-test--stop worker))))))))

(ert-deftest benedict-store-race-uncertain-summary-retires-writer ()
  "A publication error retires the writer, whether or not the link succeeded."
  (dolist (case '((before-link nil) (after-link t) (before-ack t)))
    (pcase-let ((`(,mode ,published) case))
      (benedict-test-with-store-dir directory
        (let* ((store (benedict-store-open "race" :directory directory))
               (base (benedict-store-race-test--append store "base"))
               (head (benedict-entry-id base))
               (cursor (copy-tree (benedict-store-cursor store)))
               (summary (benedict-entry-create :role 'note :content "summary"))
               (real-link (symbol-function 'add-name-to-file))
               (real-publish (symbol-function 'benedict-store--publish)))
          (cl-letf (((symbol-function 'add-name-to-file)
                     (lambda (&rest args)
                       (when (eq mode 'before-link) (signal 'file-error '("injected")))
                       (prog1 (apply real-link args)
                         (when (eq mode 'after-link) (signal 'file-error '("injected"))))))
                    ((symbol-function 'benedict-store--publish)
                     (lambda (&rest args)
                       (prog1 (apply real-publish args)
                         (when (eq mode 'before-ack) (signal 'file-error '("injected")))))))
            (should-error (benedict-store-publish-summary store cursor head (list head) nil nil summary)
                          :type 'file-error))
          (should (eq (benedict-store-state store) 'failed))
          (should (equal (benedict-transcript-head (benedict-store-transcript store)) head))
          (should-error (benedict-store-publish-summary store cursor head (list head) nil nil summary)
                        :type 'benedict-store-error)
          (let* ((loaded (benedict-store-load "race" :directory directory))
                 (active (benedict-transcript-entry loaded (benedict-transcript-head loaded))))
            (should (equal (benedict-entry-text active) (if published "summary" "base")))))))))

(provide 'benedict-store-race-test)
;;; benedict-store-race-test.el ends here
