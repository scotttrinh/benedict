;;; benedict-store-test.el --- Tests for the append-only transcript log  -*- lexical-binding: t; -*-

;;; Commentary:

;; Phase 1's exit criterion is `benedict-store-forked-session-round-trips':
;; write a forked session, reload it from disk, and assert the tree and head are
;; identical.  Several of the other tests exist to pin one specific print
;; binding, because the failure each prevents is silent.

;;; Code:

(require 'ert)
(require 'cl-lib)
(require 'benedict-store)

(ert-deftest benedict-store-generated-session-retries-collisions ()
  "Generated reservations retry a definite collision without altering history."
  (benedict-test-with-store-dir directory
    (let* ((existing (benedict-store-open "collision" :directory directory))
           (names '("collision" "fresh")))
      (benedict-store-close existing)
      (cl-letf (((symbol-function 'benedict-generate-session-id)
                 (lambda () (pop names))))
        (let ((created (benedict-store-create :directory directory)))
          (should (equal (benedict-store-session-id created) "fresh"))
          (benedict-store-close created)))
      (should (= 1 (length (benedict-store-snapshot-tips
                            (benedict-store-snapshot "collision" :directory directory))))))))

(ert-deftest benedict-store-incomplete-reservation-is-not-reused ()
  "Failure before the root publication leaves a reserved, inspectable ID."
  (benedict-test-with-store-dir directory
    (cl-letf (((symbol-function 'benedict-store--print-record)
               (lambda (_form) (error "Injected before publication"))))
      (should-error (benedict-store-open "incomplete" :directory directory)))
    (should (file-directory-p (expand-file-name "incomplete.pages" directory)))
    (should-error (benedict-store-open "incomplete" :directory directory)
                  :type 'file-already-exists)
    (should-error (benedict-store-snapshot "incomplete" :directory directory)
                  :type 'benedict-store-error)))

(ert-deftest benedict-store-refuses-nonprivate-store-directories ()
  "A caller cannot create pages in a group-accessible store directory."
  (benedict-test-with-store-dir directory
    (set-file-modes directory #o755)
    (unwind-protect
        (progn
          (should-error (benedict-store-open "unsafe" :directory directory)
                        :type 'benedict-store-error)
          (should-not (file-exists-p (expand-file-name "unsafe.pages" directory))))
      (set-file-modes directory #o700))))

;;;; Phase 1 exit criterion

(ert-deftest benedict-store-forked-session-round-trips ()
  "A session that branches and ends on a fork reloads exactly as it was."
  (benedict-test-with-store-dir _dir
    (let* ((session-id "test-0001")
           (store (benedict-store-open session-id))
           (transcript (benedict-store-transcript store))
           u1 a1 a2)
      (cl-flet ((add (role text)
                  (let ((entry (benedict-transcript-append
                                transcript
                                (benedict-entry-create :role role :content text))))
                    (benedict-store-append store entry)
                    entry)))
        (setq u1 (add 'user "hi"))
        (setq a1 (add 'assistant "left"))
        ;; Branch off the user entry.
        (benedict-transcript-fork transcript (benedict-entry-id u1))
        (benedict-store-set-head store (benedict-entry-id u1))
        (setq a2 (add 'assistant "right"))
        (benedict-transcript-fork transcript (benedict-entry-id a1))
        (benedict-store-set-head store (benedict-entry-id a1))
        (benedict-store-close store (benedict-entry-id a1)))
      (let ((loaded (benedict-store-load session-id)))
        (should (benedict-transcript-equal-p loaded transcript))
        (should (equal (benedict-transcript-head loaded) (benedict-entry-id a1)))
        (should (equal (benedict-transcript-entries loaded)
                       (benedict-transcript-entries transcript)))
        (should (equal (mapcar #'benedict-entry-id (benedict-transcript-entries loaded))
                       (mapcar #'benedict-entry-id (benedict-transcript-entries transcript))))
        ;; Both branches survive, and the reloaded head materializes the one the
        ;; session ended on.
        (should (equal (mapcar #'benedict-entry-text (benedict-transcript-path loaded))
                       '("hi" "left")))
        (should (equal (mapcar #'benedict-entry-text
                               (benedict-transcript-path loaded (benedict-entry-id a2)))
                       '("hi" "right")))))))

(ert-deftest benedict-store-writes-one-file-per-record ()
  "Content full of newlines stays framed inside a single `.page' file."
  (benedict-test-with-store-dir _dir
    (let* ((store (benedict-store-open "lines"))
           (transcript (benedict-store-transcript store))
           (text "a\nb\n\tc\r\nd"))
      (dolist (content (list text "plain" text))
        (benedict-store-append
         store (benedict-transcript-append
                transcript (benedict-entry-create :role 'user :content content))))
      (should (equal (directory-files (benedict-store-file store) nil "\\`[^.]")
                     '("root.page")))
      (benedict-store-close store)
      (let ((loaded (benedict-store-load "lines")))
        (should (equal (mapcar #'benedict-entry-text
                               (benedict-transcript-entries loaded))
                       (list text "plain" text)))))))

(ert-deftest benedict-store-preserves-floats-with-configured-print-format ()
  "Published entry timestamps and metadata retain full float precision."
  (benedict-test-with-store-dir directory
    (let* ((float-output-format "%.2f")
           (store (benedict-store-open "float-format" :directory directory))
           (entry (benedict-transcript-append
                   (benedict-store-transcript store)
                   (benedict-entry-create :role 'note :content "precise"
                                          :timestamp 1728000000.123456
                                          :meta '(:cost 0.0001)))))
      (benedict-store-append store entry)
      (benedict-store-close store)
      (let ((loaded (car (benedict-transcript-entries
                          (benedict-store-load "float-format" :directory directory)))))
        (should (equal (benedict-entry-timestamp loaded) (benedict-entry-timestamp entry)))
        (should (equal (benedict-entry-meta loaded) (benedict-entry-meta entry)))))))

(ert-deftest benedict-store-does-not-truncate-large-entries ()
  "Print settings must survive an Emacs configured to abbreviate output."
  (benedict-test-with-store-dir _dir
    (let* ((store (benedict-store-open "big"))
           (transcript (benedict-store-transcript store))
           (long-string (make-string 100000 ?x))
           (many-blocks (cl-loop for i below 2000
                                 collect (benedict-block-text (number-to-string i))))
           ;; Bind the way an interactive session might have them set.
           (print-length 10)
           (print-level 4)
           entry)
      (setq entry (benedict-transcript-append
                   transcript
                   (benedict-entry-create
                    :role 'assistant
                    :content (cons (benedict-block-text long-string) many-blocks)
                    :meta (list :usage (list :input 1204 :output 88)))))
      (benedict-store-append store entry)
      (benedict-store-close store)
      (let* ((loaded (benedict-store-load "big"))
             (reloaded (car (benedict-transcript-entries loaded))))
        (should (equal reloaded entry))
        (should (= 2001 (length (benedict-entry-content reloaded))))
        (should (= 100000 (length (plist-get (car (benedict-entry-content reloaded))
                                             :text))))))))

;;;; Append-only

(ert-deftest benedict-store-only-ever-appends ()
  "Continuing a session never changes earlier record bytes."
  (benedict-test-with-store-dir _dir
    (let* ((store (benedict-store-open "grow"))
           (transcript (benedict-store-transcript store))
           (file (expand-file-name "root.page" (benedict-store-file store))))
      (benedict-store-append
       store (benedict-transcript-append
              transcript (benedict-entry-create :role 'user :content "first")))
      (benedict-store-close store)
      (let* ((before (with-temp-buffer
                       (set-buffer-multibyte nil)
                       (insert-file-contents-literally file)
                       (buffer-string)))
             (tip (car (benedict-store-snapshot-tips (benedict-store-snapshot "grow"))))
             (next (benedict-store-continue tip)))
        (benedict-store-append
         next (benedict-transcript-append
               (benedict-store-transcript next)
               (benedict-entry-create :role 'assistant :content "second")))
        (benedict-store-close next)
        (should (equal before (with-temp-buffer
                                (set-buffer-multibyte nil)
                                (insert-file-contents-literally file)
                                (buffer-string)))))
      (should (equal (mapcar #'benedict-entry-text
                             (benedict-transcript-entries (benedict-store-load "grow")))
                     '("first" "second"))))))

(ert-deftest benedict-store-elides-redundant-records ()
  "Appending already moves head, so only a fork needs a record of its own."
  (benedict-test-with-store-dir _dir
    (let* ((store (benedict-store-open "elide"))
           (transcript (benedict-store-transcript store))
           (entry (benedict-transcript-append
                   transcript (benedict-entry-create :role 'user :content "a"))))
      (benedict-store-append store entry)
      (let ((before (directory-files (benedict-store-file store) nil "\\`[^.]")))
        (benedict-store-set-head store (benedict-entry-id entry))
        (benedict-store-append store entry)
        (should (equal before (directory-files (benedict-store-file store) nil "\\`[^.]"))))
      (benedict-store-close store))))

;;;; Paths

(ert-deftest benedict-store-resolves-the-xdg-data-directory ()
  (let* ((temporary (file-name-as-directory (make-temp-file "benedict-xdg-" t)))
         (process-environment (cons (concat "XDG_DATA_HOME=" (directory-file-name temporary))
                                    process-environment))
         (benedict-store-directory nil))
    (unwind-protect
        (let ((store (benedict-store-open "s1")))
          (should (equal (file-truename (benedict-store-file store))
                         (file-truename
                          (expand-file-name "benedict/sessions/s1.pages" temporary))))
          (should (file-exists-p (expand-file-name "root.page" (benedict-store-file store))))
          (benedict-store-close store)
          (should (benedict-store-snapshot "s1")))
      (delete-directory temporary t))))

(ert-deftest benedict-store-rejects-unusable-session-ids ()
  "Sanitizing would let two sessions collide onto one page directory."
  (benedict-test-with-store-dir directory
    (dolist (bad '("../escape" "with/slash" "" ".hidden" "-leading" nil))
      (should-error (benedict-store-open bad :directory directory)
                    :type 'benedict-store-invalid-session-id)
      (should-error (benedict-store-snapshot bad :directory directory)
                    :type 'benedict-store-invalid-session-id))
    (let ((store (benedict-store-open "20260806T142530-a3f9" :directory directory)))
      (benedict-store-close store)
      (should (benedict-store-snapshot "20260806T142530-a3f9" :directory directory)))))

;;;; Record round trip

(ert-deftest benedict-store-entry-form-round-trip ()
  "Every block type, a float timestamp, and nested metadata survive intact."
  (dolist (entry (list
                  (benedict-entry-create :role 'user :id "s-e0001" :content "hi"
                                         :timestamp 1785000000.5)
                  (benedict-entry-create
                   :role 'assistant :id "s-e0002" :parent "s-e0001"
                   :content (list (benedict-block-text "said" :signature "sig")
                                  (benedict-block-thinking "why" :signature "rs_1")
                                  (benedict-block-thinking "" :redacted t)
                                  (benedict-block-image "AAAA" "image/png")
                                  (benedict-block-tool-call
                                   "call_1" 'eval-elisp '(:form "(+ 1 1)")))
                   :meta '(:provider vercel-ai-gateway :api openai-responses
                           :model "openai/gpt-5"
                           :usage (:input 1204 :output 88) :stop-reason tool-use))
                  (benedict-entry-create
                   :role 'tool-result :id "s-e0003" :parent "s-e0002"
                   :content (list (benedict-block-tool-result
                                   "call_1" 'eval-elisp "2" :error-p t)))
                  (benedict-entry-create :role 'note :id "s-e0004" :content "remember"
                                         :meta '(:context t :source my-extension))))
    (should (equal entry
                   (benedict-store-form->entry (benedict-store-entry->form entry))))))

(ert-deftest benedict-store-rejects-a-truncated-record ()
  "A torn published page event is an error and remains untouched."
  (benedict-test-with-store-dir directory
    (let* ((store (benedict-store-open "torn" :directory directory))
           (transcript (benedict-store-transcript store))
           (file (expand-file-name "root.1" (benedict-store-file store)))
           (bytes "(:prev (\"root\" 0"))
      (benedict-store-append
       store (benedict-transcript-append
              transcript (benedict-entry-create :role 'user :content "survives")))
      (with-temp-file file (insert bytes))
      (should-error (benedict-store-snapshot "torn" :directory directory)
                    :type 'benedict-store-error)
      (should-error (benedict-store-load "torn" :directory directory)
                    :type 'benedict-store-error)
      (should (equal bytes (with-temp-buffer (insert-file-contents file) (buffer-string)))))))

(defun benedict-store-test--frame (record)
  "Return RECORD framed as a Format 3 unibyte record."
  (let* ((text (benedict-store--print-record record))
         (payload (encode-coding-string (substring text 0 -1) 'utf-8-emacs-unix)))
    (concat (number-to-string (length payload)) "\n" payload "\n")))

(defun benedict-store-test--write-page (file records)
  "Write RECORDS (list of plists) as a Format 3 `.page' FILE."
  (let ((coding-system-for-write 'no-conversion))
    (with-file-modes #o600
      (write-region (mapconcat #'benedict-store-test--frame records "")
                    nil file nil 'silent))))

(ert-deftest benedict-store-refuses-a-newer-format ()
  "An unsupported page header version is never guessed at."
  (benedict-test-with-store-dir directory
    (let* ((store (benedict-store-open "future" :directory directory))
           (file (expand-file-name "root.page" (benedict-store-file store))))
      (benedict-store-test--write-page
       file '((:format 99 :session-id "future" :page "root" :n 0
               :kind root :base nil :head nil)))
      (should-error (benedict-store-snapshot "future" :directory directory)
                    :type 'benedict-store-format-error))))

(ert-deftest benedict-store-rejects-unknown-page-events ()
  "Unknown page events cannot be mistaken for transcript entries."
  (benedict-test-with-store-dir directory
    (let* ((store (benedict-store-open "forward" :directory directory))
           (transcript (benedict-store-transcript store))
           (file (expand-file-name "root.page" (benedict-store-file store))))
      (benedict-store-append
       store (benedict-transcript-append
              transcript (benedict-entry-create :role 'user :content "hi")))
      (let* ((records (mapcar #'car (car (benedict-store--read-page file "root"))))
             (event (plist-put (copy-sequence (nth 1 records)) :type 'checkpoint)))
        (benedict-store-test--write-page file (list (car records) event)))
      (should-error (benedict-store-snapshot "forward" :directory directory)
                    :type 'benedict-store-error))))

(ert-deftest benedict-store-rejects-an-unresolvable-fork-head ()
  "A fork cannot select an entry absent from its inherited transcript."
  (benedict-test-with-store-dir directory
    (let* ((store (benedict-store-open "lost" :directory directory))
           (transcript (benedict-store-transcript store))
           (entry (benedict-transcript-append
                   transcript (benedict-entry-create :role 'user :content "hi"))))
      (benedict-store-append store entry)
      (benedict-transcript-fork transcript nil)
      (benedict-store-set-head store nil)
      (let* ((page (car (benedict-store-cursor store)))
             (file (expand-file-name (concat page ".page") (benedict-store-file store)))
             (header (caar (car (benedict-store--read-page file page)))))
        (setq header (plist-put (copy-sequence header) :head "lost-e0099@root"))
        (benedict-store-test--write-page file (list header))
        (should-error (benedict-store-snapshot "lost" :directory directory)
                      :type 'benedict-store-error)))))

(ert-deftest benedict-store-rejects-an-unreadable-entry ()
  "An entry with an unsupported role is rejected rather than skipped."
  (benedict-test-with-store-dir directory
    (let* ((store (benedict-store-open "weird" :directory directory))
           (transcript (benedict-store-transcript store))
           (file (expand-file-name "root.page" (benedict-store-file store))))
      (benedict-store-append
       store (benedict-transcript-append
              transcript (benedict-entry-create :role 'user :content "ok")))
      (let* ((records (mapcar #'car (car (benedict-store--read-page file "root"))))
             (event (copy-sequence (nth 1 records)))
             (entry (plist-put (copy-sequence (plist-get event :entry)) :role 'telepathy)))
        (setq event (plist-put event :entry entry))
        (benedict-store-test--write-page file (list (car records) event)))
      (should-error (benedict-store-load "weird" :directory directory)
                    :type 'benedict-store-error))))

;;;; Subscription

(ert-deftest benedict-store-persists-through-the-hook-handlers ()
  "The hook handlers work with any object standing in for a session."
  (benedict-test-with-store-dir _dir
    (let* ((session (make-symbol "session"))
           (store (benedict-store-open "hooked"))
           (transcript (benedict-store-transcript store)))
      ;; With nothing attached, they are no-ops rather than errors.
      (should (benedict-store-on-entry-end
               session (benedict-entry-create :role 'user :content "dropped" :id "x")))
      (benedict-store-attach session store)
      (let ((first (benedict-transcript-append
                    transcript (benedict-entry-create :role 'user :content "a")))
            (second (benedict-transcript-append
                     transcript (benedict-entry-create :role 'assistant :content "b"))))
        (benedict-store-on-entry-end session first)
        (benedict-store-on-entry-end session second)
        (benedict-transcript-fork transcript (benedict-entry-id first))
        (benedict-store-on-head-change session (benedict-entry-id second)
                                       (benedict-entry-id first)))
      (benedict-store-close store)
      (should (benedict-store-detach session))
      (should-not (benedict-store-detach session))
      (let ((loaded (benedict-store-load "hooked")))
        (should (benedict-transcript-equal-p loaded transcript))
        (should (= 2 (benedict-transcript-count loaded)))))))

(ert-deftest benedict-store-snapshot-resolves-omitted-dependencies ()
  "A racing listing may omit a published dependency of a captured record."
  (benedict-test-with-store-dir directory
    (let* ((store (benedict-store-open "listing" :directory directory))
           (transcript (benedict-store-transcript store))
           (real-directory-files (symbol-function 'directory-files)))
      (dolist (text '("one" "two"))
        (benedict-store-append
         store (benedict-transcript-append
                transcript (benedict-entry-create :role 'user :content text))))
      (cl-letf (((symbol-function 'directory-files)
                 (lambda (&rest args)
                   (remove "root.1" (apply real-directory-files args)))))
        (let* ((snapshot (benedict-store-snapshot "listing" :directory directory))
               (tip (car (benedict-store-snapshot-tips snapshot)))
               (loaded (benedict-store-load "listing" :directory directory :tip tip)))
          (should (= (length (benedict-store-snapshot-tips snapshot)) 1))
          (should (equal (mapcar #'benedict-entry-text (benedict-transcript-path loaded))
                         '("one" "two"))))))))

(ert-deftest benedict-store-snapshot-resolves-omitted-cross-page-base ()
  "A captured child suppresses its captured ancestor even if its base is omitted."
  (benedict-test-with-store-dir directory
    (let* ((source (benedict-store-open "dependency" :directory directory))
           (transcript (benedict-store-transcript source))
           (real-directory-files (symbol-function 'directory-files)))
      (dolist (text '("one" "two"))
        (benedict-store-append
         source (benedict-transcript-append
                 transcript (benedict-entry-create :role 'user :content text))))
      (let* ((tip (car (benedict-store-snapshot-tips
                        (benedict-store-snapshot "dependency" :directory directory))))
             (child (benedict-store-continue tip)))
        (dolist (omitted '(("root.2") ("root" "root.1" "root.2")))
          (cl-letf (((symbol-function 'directory-files)
                     (lambda (&rest args)
                       (cl-remove-if (lambda (name) (member name omitted))
                                     (apply real-directory-files args)))))
            (let ((tips (benedict-store-snapshot-tips
                         (benedict-store-snapshot "dependency" :directory directory))))
              (should (= 1 (length tips)))
              (should (equal (benedict-store-tip-cursor (car tips))
                             (benedict-store-cursor child))))))))))

(ert-deftest benedict-store-snapshot-rejects-actual-missing-dependency ()
  "Direct dependency resolution does not conceal a genuinely missing record."
  (benedict-test-with-store-dir directory
    (let* ((store (benedict-store-open "missing" :directory directory))
           (transcript (benedict-store-transcript store)))
      (dolist (text '("one" "two"))
        (benedict-store-append
         store (benedict-transcript-append
                transcript (benedict-entry-create :role 'user :content text))))
      (let* ((file (expand-file-name "root.page" (benedict-store-file store)))
             (records (mapcar #'car (car (benedict-store--read-page file "root")))))
        ;; Remove ordinal 1 so ordinal 2 points to a missing predecessor.
        (benedict-store-test--write-page file (list (nth 0 records) (nth 2 records))))
      (should-error (benedict-store-snapshot "missing" :directory directory)
                    :type 'benedict-store-error))))

;;;; Format 3 specific tests

(ert-deftest benedict-store-format3-frames-symbols-with-newlines ()
  "Symbols containing literal newlines round-trip cleanly via byte-length framing."
  (benedict-test-with-store-dir directory
    (let* ((store (benedict-store-open "sym-nl" :directory directory))
           (sym (intern "line1\nline2\nline3"))
           (entry (benedict-transcript-append
                   (benedict-store-transcript store)
                   (benedict-entry-create :role 'user :content "with symbol"
                                          :meta (list :tag sym :unicode "αβγ\nδ")))))
      (benedict-store-append store entry)
      (benedict-store-close store)
      (let* ((page-file (expand-file-name "root.page" (benedict-store-file store)))
             (records (car (benedict-store--read-page page-file "root")))
             (loaded (benedict-store-load "sym-nl" :directory directory))
             (reloaded (car (benedict-transcript-entries loaded))))
        (should (= (length records) 3))
        (should (equal (benedict-entry-meta reloaded) (benedict-entry-meta entry)))
        (should (equal (plist-get (benedict-entry-meta reloaded) :tag) sym))))))

(ert-deftest benedict-store-format3-torn-tail-diagnostics-and-recovery ()
  "A torn trailing record yields prefix+diagnostics on snapshot and errors on strict load."
  (benedict-test-with-store-dir directory
    (let* ((store (benedict-store-open "torn-tail" :directory directory))
           (transcript (benedict-store-transcript store))
           (page-file (expand-file-name "root.page" (benedict-store-file store)))
           (entry (benedict-transcript-append
                   transcript (benedict-entry-create :role 'user :content "valid prefix"))))
      (benedict-store-append store entry)
      (let ((coding-system-for-write 'no-conversion))
        (write-region "50\n(:prev (\"root\" 1" nil page-file t 'silent))
      (let* ((snapshot (benedict-store-snapshot "torn-tail" :directory directory))
             (tips (benedict-store-snapshot-tips snapshot))
             (diagnostics (benedict-store-snapshot-diagnostics snapshot)))
        (should (= (length diagnostics) 1))
        (should (eq (plist-get (car diagnostics) :reason) 'truncated-frame))
        (should (= (plist-get (car diagnostics) :ordinal) 2))
        (should (= (length tips) 1))
        (should (memq 'damaged (benedict-store-tip-reasons (car tips))))
        (should (memq 'unsealed (benedict-store-tip-reasons (car tips))))
        ;; Strict load rejects a damaged history.
        (should-error (benedict-store-load "torn-tail" :directory directory)
                      :type 'benedict-store-error)
        ;; Explicit tip load and continuation recover cleanly onto a new .page file.
        (let* ((tip (car tips))
               (loaded (benedict-store-load "torn-tail" :directory directory :tip tip))
               (next (benedict-store-continue tip)))
          (should (equal (mapcar #'benedict-entry-text (benedict-transcript-path loaded))
                         '("valid prefix")))
          (benedict-store-append
           next (benedict-transcript-append
                 (benedict-store-transcript next)
                 (benedict-entry-create :role 'assistant :content "recovered")))
          (benedict-store-close next)
          (should (string-suffix-p ".page" (benedict-store--record-path
                                            (benedict-store-file next)
                                            (car (benedict-store-cursor next)) 0))))))))

(ert-deftest benedict-store-format3-retries-transient-torn-read ()
  "Bounded retries tolerate a transient mid-append read before reporting damage."
  (benedict-test-with-store-dir directory
    (let* ((store (benedict-store-open "transient" :directory directory))
           (page-file (expand-file-name "root.page" (benedict-store-file store)))
           (real-read (symbol-function 'benedict-store--read-private-bytes))
           (attempts 0)
           (complete-bytes nil))
      (benedict-store-append
       store (benedict-transcript-append
              (benedict-store-transcript store)
              (benedict-entry-create :role 'user :content "ok")))
      (benedict-store-close store)
      (setq complete-bytes (funcall real-read page-file))
      (cl-letf (((symbol-function 'benedict-store--read-private-bytes)
                 (lambda (file)
                   (if (equal file page-file)
                       (progn
                         (cl-incf attempts)
                         (if (<= attempts 2)
                             (substring complete-bytes 0 (- (length complete-bytes) 10))
                           complete-bytes))
                     (funcall real-read file)))))
        (let ((snapshot (benedict-store-snapshot "transient" :directory directory)))
          (should (= attempts 3))
          (should-not (benedict-store-snapshot-diagnostics snapshot))
          (should (= (length (benedict-store-snapshot-tips snapshot)) 1)))))))

(ert-deftest benedict-store-format3-rejects-mismatched-header-format ()
  "A `.page' file must carry `:format 3' and a legacy file `:format 2'."
  (benedict-test-with-store-dir directory
    (let* ((store (benedict-store-open "bad-v2-in-page" :directory directory))
           (file (expand-file-name "root.page" (benedict-store-file store))))
      (benedict-store-test--write-page
       file '((:format 2 :session-id "bad-v2-in-page" :page "root" :n 0
               :kind root :base nil :head nil)))
      (should-error (benedict-store-snapshot "bad-v2-in-page" :directory directory)
                    :type 'benedict-store-format-error))
    (let* ((page-dir (expand-file-name "bad-v3-in-legacy.pages" directory)))
      (with-file-modes #o700 (make-directory page-dir))
      (with-file-modes #o600
        (let ((coding-system-for-write 'utf-8-emacs-unix))
          (write-region (benedict-store--print-record
                         '(:format 3 :session-id "bad-v3-in-legacy" :page "root" :n 0
                           :kind root :base nil :head nil))
                        nil (expand-file-name "root" page-dir) nil 'silent)))
      (should-error (benedict-store-snapshot "bad-v3-in-legacy" :directory directory)
                    :type 'benedict-store-format-error))))

(ert-deftest benedict-store-format2-to-format3-continuation ()
  "Resuming, forking, and summarizing a legacy Format 2 tip write Format 3 `.page' files."
  (benedict-test-with-store-dir directory
    (let* ((source (benedict-test-fixture "legacy-workspace/legacy-workspace.pages"))
           (copy (expand-file-name "legacy-workspace.pages" directory)))
      (copy-directory source copy)
      (set-file-modes copy #o700)
      (dolist (file (directory-files-recursively copy "."))
        (set-file-modes file #o600))
      (let* ((legacy-files (sort (directory-files copy nil "\\`[^.]") #'string<))
             (legacy-before (mapcar (lambda (name)
                                      (cons name (benedict-store--read-private-bytes
                                                  (expand-file-name name copy))))
                                    legacy-files))
             (tip (car (benedict-store-snapshot-tips
                        (benedict-store-snapshot "legacy-workspace" :directory directory))))
             (next (benedict-store-continue tip))
             (resume-page (car (benedict-store-cursor next))))
        ;; Continuation writes a Format 3 .page file.
        (should (file-exists-p (expand-file-name (concat resume-page ".page") copy)))
        (let* ((tree (benedict-store-transcript next))
               (added (benedict-store-append
                       next (benedict-transcript-append
                             tree (benedict-entry-create :role 'user :content "after legacy"))))
               (head (benedict-entry-id added)))
          (benedict-store-publish-summary
           next (copy-tree (benedict-store-cursor next)) head (list head) nil nil
           (benedict-entry-create :role 'note :content "summary over legacy"))
          (let ((summary-page (car (benedict-store-cursor next))))
            (should (file-exists-p (expand-file-name (concat summary-page ".page") copy)))
            (benedict-transcript-fork tree head)
            (benedict-store-set-head next head)
            (let ((fork-page (car (benedict-store-cursor next))))
              (should (file-exists-p (expand-file-name (concat fork-page ".page") copy)))
              (benedict-store-close next)))
          ;; All legacy Format 2 files are completely untouched.
          (dolist (pair legacy-before)
            (should (equal (cdr pair)
                           (benedict-store--read-private-bytes
                            (expand-file-name (car pair) copy))))))))))

(provide 'benedict-store-test)

;;; benedict-store-test.el ends here
