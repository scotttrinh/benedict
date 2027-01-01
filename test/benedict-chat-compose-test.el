;;; benedict-chat-compose-test.el --- Compose and queue editor buffers  -*- lexical-binding: t; -*-

;;; Commentary:

;; Exercise the compose and editable queue buffers through their key bindings.

;;; Code:

(require 'ert)
(require 'cl-lib)
(require 'test-helper)

(defun benedict-chat-compose-test--cleanup (existing)
  "Kill compose and queue buffers created since the buffer list EXISTING."
  (dolist (buffer (buffer-list))
    (when (and (not (memq buffer existing))
               (string-match-p "\\`\\*benedict-\\(?:compose\\|queue\\):"
                               (buffer-name buffer)))
      (kill-buffer buffer))))

(defmacro benedict-chat-compose-test--with-chat (session-form &rest body)
  "Run BODY with BUFFER, the chat for SESSION from SESSION-FORM, selected."
  (declare (indent 1) (debug t))
  (let ((existing (make-symbol "existing-buffers")))
    `(benedict-test-with-run
       (save-window-excursion
         (let ((,existing (buffer-list)))
           (benedict-test-with-chat (session buffer ,session-form)
             (unwind-protect
                 (save-current-buffer
                   (delete-other-windows)
                   (switch-to-buffer buffer)
                   ,@body)
               (benedict-chat-compose-test--cleanup ,existing))))))))

(defun benedict-chat-compose-test--session ()
  "Return a session that answers every turn."
  (benedict-test-session nil :id "s1" :exhausted-action 'stop))

(defun benedict-chat-compose-test--press (key &optional prefix)
  "Run the command KEY is bound to, with PREFIX as the prefix argument."
  (let ((command (key-binding (kbd key)))
        (current-prefix-arg prefix))
    (should (commandp command))
    (call-interactively command)))

(defun benedict-chat-compose-test--user-error (key)
  "Return the `user-error' message pressing KEY signals."
  (cadr (should-error (benedict-chat-compose-test--press key) :type 'user-error)))

(defun benedict-chat-compose-test--should-be-in (buffer)
  "Assert that BUFFER is current and selected."
  (should (eq buffer (current-buffer)))
  (should (eq buffer (window-buffer (selected-window)))))

(defun benedict-chat-compose-test--sent (session)
  "Return the text of SESSION's user entries."
  (mapcar #'benedict-entry-text
          (seq-filter (lambda (entry) (eq (benedict-entry-role entry) 'user))
                      (benedict-session-path session))))

(defun benedict-chat-compose-test--queue (session)
  "Return SESSION's queued items as (KIND CONTENT) pairs."
  (mapcar (lambda (item) (list (plist-get item :kind) (plist-get item :content)))
          (benedict-session-queue-list session)))

(defun benedict-chat-compose-test--ids (session)
  "Return the ids of SESSION's queued items."
  (mapcar (lambda (item) (plist-get item :id)) (benedict-session-queue-list session)))

(defun benedict-chat-compose-test--goto (text)
  "Move point to the start of TEXT in this buffer."
  (goto-char (point-min))
  (search-forward text)
  (goto-char (match-beginning 0)))

(defun benedict-chat-compose-test--replace (old new)
  "Replace the text OLD in this buffer with NEW."
  (benedict-chat-compose-test--goto old)
  (delete-region (point) (+ (point) (length old)))
  (insert new))

(defun benedict-chat-compose-test--delimiter (text)
  "Return the delimiter line above the body holding TEXT."
  (save-excursion
    (benedict-chat-compose-test--goto text)
    (while (not (get-text-property (point) 'read-only)) (backward-char))
    (beginning-of-line)
    (buffer-substring-no-properties (point) (line-end-position))))

(defun benedict-chat-compose-test--commit-echo ()
  "Press C-c C-c and return what it echoed."
  (let (echoed)
    (cl-letf (((symbol-function 'message)
               (lambda (format &rest args)
                 (setq echoed (and format (apply #'format format args))))))
      (benedict-chat-compose-test--press "C-c C-c"))
    echoed))

(defun benedict-chat-compose-test--fill (session)
  "Queue two steer items and one follow-up on SESSION."
  (benedict-session-steer session "alpha")
  (benedict-session-steer session "bravo")
  (benedict-session-follow-up session "charlie"))

;;;; Compose

(ert-deftest benedict-chat-compose-fixture-preserves-existing-buffers ()
  "Fixture cleanup preserves existing drafts while killing its own editors."
  (let ((existing (mapcar #'generate-new-buffer
                          '("*benedict: unrelated*" "*benedict-compose: unrelated*"
                            "*benedict-queue: unrelated*")))
        compose queue)
    (unwind-protect
        (progn
          (dolist (buffer existing) (with-current-buffer buffer (insert "draft text")))
          (benedict-chat-compose-test--with-chat (benedict-chat-compose-test--session)
            (benedict-chat-compose-test--press "C-c C-s")
            (setq compose (current-buffer))
            (switch-to-buffer buffer)
            (benedict-session-steer session "queued")
            (benedict-chat-compose-test--press "C-c C-q")
            (setq queue (current-buffer)))
          (dolist (buffer existing)
            (should (buffer-live-p buffer))
            (with-current-buffer buffer (should (equal "draft text" (buffer-string)))))
          (should-not (buffer-live-p compose))
          (should-not (buffer-live-p queue)))
      (dolist (buffer existing)
        (when (buffer-live-p buffer) (kill-buffer buffer))))))

(ert-deftest benedict-chat-compose-opens-reuses-and-cancels ()
  "C-c C-s reuses a draft and C-c C-k discards it without sending."
  (benedict-chat-compose-test--with-chat (benedict-chat-compose-test--session)
    (should (eq 'benedict-chat-compose (key-binding (kbd "C-c C-s"))))
    (benedict-chat-compose-test--press "C-c C-s")
    (let ((compose (current-buffer)))
      (should (equal "*benedict-compose: s1*" (buffer-name)))
      (should (eq 'benedict-chat-compose-mode major-mode))
      (should (derived-mode-p 'text-mode))
      (should-not buffer-read-only)
      (dolist (hint '("C-c C-c" "C-c C-k" "C-c C-t"))
        (should (string-search hint (benedict-test-header))))
      (should (eq 'benedict-chat-compose-commit (key-binding (kbd "C-c C-c"))))
      (should (eq 'benedict-chat-compose-cancel (key-binding (kbd "C-c C-k"))))
      (should (eq 'benedict-chat-compose-toggle-kind (key-binding (kbd "C-c C-t"))))
      (insert "draft")
      (switch-to-buffer buffer)
      (benedict-chat-compose-test--press "C-c C-s")
      (benedict-chat-compose-test--should-be-in compose)
      (should (equal "draft" (buffer-string)))
      (benedict-chat-compose-test--press "C-c C-k")
      (should-not (buffer-live-p compose))
      (benedict-chat-compose-test--should-be-in buffer)
      (should-not (benedict-chat-compose-test--sent session))
      (should (eq 'idle (benedict-session-state session))))))

(ert-deftest benedict-chat-compose-commit-by-state-and-kind ()
  "Committing submits an idle draft or queues its selected kind while busy."
  (dolist (case '((idle-steer nil nil "  hello\n\nworld \n" ("hello\n\nworld") nil)
                  (idle-follow-up nil t "now" ("now") nil)
                  (busy-steer t nil "turn left" ("go") ((steer "turn left")))
                  (busy-follow-up t t "later" ("go") ((follow-up "later")))))
    (ert-info ((format "compose case: %s" (car case)))
      (pcase-let ((`(,_ ,busy ,follow-up ,draft ,sent ,queued) case))
        (benedict-chat-compose-test--with-chat (benedict-chat-compose-test--session)
          (when busy (benedict-chat-send "go"))
          (benedict-chat-compose-test--press "C-c C-s")
          (let ((compose (current-buffer)))
            (when follow-up
              (let ((steer (substring-no-properties (benedict-test-header))))
                (benedict-chat-compose-test--press "C-c C-t")
                (should-not (equal steer (benedict-test-header)))
                (should (string-search "follow-up" (benedict-test-header)))
                (benedict-chat-compose-test--press "C-c C-t")
                (should (equal steer (benedict-test-header))))
              (benedict-chat-compose-test--press "C-c C-t"))
            (insert draft)
            (benedict-chat-compose-test--press "C-c C-c")
            (should-not (buffer-live-p compose)))
          (benedict-chat-compose-test--should-be-in buffer)
          (should (equal sent (benedict-chat-compose-test--sent session)))
          (should (equal queued (benedict-chat-compose-test--queue session)))
          (if busy
              (should (string-search "⇥ 1" (benedict-test-header)))
            (should (string-search (car sent) (buffer-string)))))))))

(ert-deftest benedict-chat-compose-survives-killed-chat ()
  "Committing still sends when the chat buffer is gone."
  (benedict-chat-compose-test--with-chat (benedict-chat-compose-test--session)
    (benedict-chat-compose-test--press "C-c C-s")
    (let ((compose (current-buffer)))
      (insert "orphan")
      (kill-buffer buffer)
      (benedict-chat-compose-test--press "C-c C-c")
      (should-not (buffer-live-p compose))
      (should (equal '("orphan") (benedict-chat-compose-test--sent session))))))

(ert-deftest benedict-chat-compose-rejects-blank ()
  "A blank draft is refused and the compose buffer stays open."
  (benedict-chat-compose-test--with-chat (benedict-chat-compose-test--session)
    (benedict-chat-compose-test--press "C-c C-s")
    (let ((compose (current-buffer)))
      (should (equal "Message is empty" (benedict-chat-compose-test--user-error "C-c C-c")))
      (insert " \n\t ")
      (should (equal "Message is empty" (benedict-chat-compose-test--user-error "C-c C-c")))
      (should (buffer-live-p compose))
      (should-not (benedict-chat-compose-test--sent session)))))

(ert-deftest benedict-chat-compose-rejects-closed-session ()
  "A closed session refuses both opening and committing a draft."
  (benedict-test-with-store-dir store
    (benedict-chat-compose-test--with-chat
        (benedict-store-new-session :directory store :model (benedict-test-model))
      (benedict-chat-compose-test--press "C-c C-s")
      (let ((compose (current-buffer)))
        (insert "too late")
        (benedict-store-close-session session)
        (should (equal "Session is closed"
                       (benedict-chat-compose-test--user-error "C-c C-c")))
        (should (buffer-live-p compose))
        (should (equal "too late" (buffer-string)))
        (benedict-chat-compose-test--press "C-c C-k"))
      (benedict-chat-compose-test--should-be-in buffer)
      (should (equal "Session is closed"
                     (benedict-chat-compose-test--user-error "C-c C-s")))
      (should-not (get-buffer (format "*benedict-compose: %s*"
                                      (benedict-session-id session)))))))

(ert-deftest benedict-chat-compose-prefix-quick-sends ()
  "C-u C-c C-s reads the message in the minibuffer instead."
  (benedict-chat-compose-test--with-chat (benedict-chat-compose-test--session)
    (let (prompt)
      (should (eq 'benedict-chat-compose (key-binding (kbd "C-c C-s"))))
      (cl-letf (((symbol-function 'read-string)
                 (lambda (asked &rest _) (setq prompt asked) "quick")))
        (benedict-chat-compose-test--press "C-c C-s" '(4)))
      (should prompt)
      (should-not (get-buffer "*benedict-compose: s1*"))
      (benedict-chat-compose-test--should-be-in buffer)
      (should (equal '("quick") (benedict-chat-compose-test--sent session))))))

;;;; Queue editor

(ert-deftest benedict-chat-queue-shows-delimited-items ()
  "An empty queue is refused; queued items have read-only delimiters."
  (benedict-chat-compose-test--with-chat (benedict-chat-compose-test--session)
    (should (eq 'benedict-chat-edit-queue (key-binding (kbd "C-c C-q"))))
    (should (equal "No queued messages"
                   (benedict-chat-compose-test--user-error "C-c C-q")))
    (should-not (get-buffer "*benedict-queue: s1*"))
    (benedict-chat-compose-test--fill session)
    (benedict-chat-compose-test--press "C-c C-q")
    (let ((queue (current-buffer)))
      (should (equal "*benedict-queue: s1*" (buffer-name)))
      (should (eq 'benedict-chat-queue-mode major-mode))
      (should (derived-mode-p 'text-mode))
      (pcase-dolist (`(,key . ,command)
                     '(("C-c C-c" . benedict-chat-queue-commit)
                       ("C-c C-k" . benedict-chat-queue-cancel)
                       ("C-c C-d" . benedict-chat-queue-drop)
                       ("C-c C-j" . benedict-chat-queue-join-next)
                       ("C-c C-t" . benedict-chat-queue-toggle-kind)))
        (should (eq command (key-binding (kbd key))))
        (should (string-search key (benedict-test-header))))
      (should (string-search "steer" (benedict-chat-compose-test--delimiter "alpha")))
      (should (string-search "follow-up"
                             (benedict-chat-compose-test--delimiter "charlie")))
      (should (< (string-search "alpha" (buffer-string))
                 (string-search "bravo" (buffer-string))
                 (string-search "charlie" (buffer-string))))
      (should-error (delete-region (point-min) (1+ (point-min))) :type 'text-read-only)
      (should-error (progn (goto-char (point-min)) (insert "x")) :type 'text-read-only)
      ;; Typing at the very start of a body works and stays editable.
      (benedict-chat-compose-test--goto "bravo")
      (insert ">")
      (should-not (get-text-property (1- (point)) 'read-only))
      (switch-to-buffer buffer)
      (benedict-chat-compose-test--press "C-c C-q")
      (benedict-chat-compose-test--should-be-in queue)
      (should (string-search ">bravo" (buffer-string))))))

(ert-deftest benedict-chat-queue-edits-in-place ()
  "Edited bodies replace their items' content and keep their ids."
  (benedict-chat-compose-test--with-chat (benedict-chat-compose-test--session)
    (benedict-chat-compose-test--fill session)
    (let ((ids (benedict-chat-compose-test--ids session)))
      (benedict-chat-compose-test--press "C-c C-q")
      (let ((queue (current-buffer)))
        (benedict-chat-compose-test--replace "bravo" "BRAVO\nsecond line")
        (goto-char (point-max))
        (insert "tail")
        (benedict-chat-compose-test--press "C-c C-c")
        (should-not (buffer-live-p queue)))
      (benedict-chat-compose-test--should-be-in buffer)
      (should (equal ids (benedict-chat-compose-test--ids session)))
      (pcase-let ((`(,a ,b (,kind ,c)) (benedict-chat-compose-test--queue session)))
        (should (equal '(steer "alpha") a))
        (should (equal '(steer "BRAVO\nsecond line") b))
        (should (eq 'follow-up kind))
        (should (string-match-p "\\`charlie\n+tail\\'" c))))))

(ert-deftest benedict-chat-queue-drop ()
  "C-c C-d removes the item at point, and committing updates the badge."
  (benedict-chat-compose-test--with-chat (benedict-chat-compose-test--session)
    (benedict-chat-compose-test--fill session)
    (should (string-search "⇥ 3" (benedict-test-header)))
    (benedict-chat-compose-test--press "C-c C-q")
    (benedict-chat-compose-test--goto "bravo")
    (benedict-chat-compose-test--press "C-c C-d")
    (should-not (string-search "bravo" (buffer-string)))
    (should (= 3 (length (benedict-session-queue-list session))))
    (benedict-chat-compose-test--press "C-c C-c")
    (should (equal '((steer "alpha") (follow-up "charlie"))
                   (benedict-chat-compose-test--queue session)))
    (should (string-search "⇥ 2" (benedict-test-header)))))

(ert-deftest benedict-chat-queue-drop-everything ()
  "Dropping every item, including from a delimiter, clears the queue."
  (benedict-chat-compose-test--with-chat (benedict-chat-compose-test--session)
    (benedict-session-steer session "alpha")
    (benedict-session-steer session "bravo")
    (benedict-chat-compose-test--press "C-c C-q")
    (goto-char (point-min))
    (benedict-chat-compose-test--press "C-c C-d")
    (should-not (string-search "alpha" (buffer-string)))
    (goto-char (point-max))
    (benedict-chat-compose-test--press "C-c C-d")
    (should (string-empty-p (string-trim (buffer-string))))
    (benedict-chat-compose-test--user-error "C-c C-d")
    (benedict-chat-compose-test--press "C-c C-c")
    (should-not (benedict-session-queued-p session))
    (should-not (string-search "⇥" (benedict-test-header)))))

(ert-deftest benedict-chat-queue-emptied-body-drops ()
  "An item whose body was emptied is dropped."
  (benedict-chat-compose-test--with-chat (benedict-chat-compose-test--session)
    (benedict-chat-compose-test--fill session)
    (benedict-chat-compose-test--press "C-c C-q")
    (benedict-chat-compose-test--replace "alpha" "")
    (benedict-chat-compose-test--replace "bravo" "joined")
    (benedict-chat-compose-test--press "C-c C-j")
    (benedict-chat-compose-test--replace "joined\n\ncharlie" "  ")
    (benedict-chat-compose-test--press "C-c C-c")
    (should-not (benedict-session-queued-p session))))

(ert-deftest benedict-chat-queue-join-next ()
  "C-c C-j merges the next item into the one at point."
  (benedict-chat-compose-test--with-chat (benedict-chat-compose-test--session)
    (benedict-chat-compose-test--fill session)
    (benedict-session-follow-up session "delta")
    (let ((ids (benedict-chat-compose-test--ids session)))
      (benedict-chat-compose-test--press "C-c C-q")
      (benedict-chat-compose-test--goto "delta")
      (benedict-chat-compose-test--user-error "C-c C-j")
      (benedict-chat-compose-test--replace "alpha" "alpha  \n")
      (benedict-chat-compose-test--goto "alpha")
      (benedict-chat-compose-test--press "C-c C-j")
      (should (string-search "alpha\n\nbravo" (buffer-string)))
      (benedict-chat-compose-test--goto "bravo")
      (benedict-chat-compose-test--press "C-c C-j")
      (should (string-search "steer" (benedict-chat-compose-test--delimiter "charlie")))
      (benedict-chat-compose-test--press "C-c C-c")
      (should (equal '((steer "alpha\n\nbravo\n\ncharlie") (follow-up "delta"))
                     (benedict-chat-compose-test--queue session)))
      (should (equal (list (car ids) (nth 3 ids))
                     (benedict-chat-compose-test--ids session)))
      (should (string-search "⇥ 2" (benedict-test-header))))))

(ert-deftest benedict-chat-queue-drop-joined ()
  "Dropping a joined item drops every message in it."
  (benedict-chat-compose-test--with-chat (benedict-chat-compose-test--session)
    (benedict-chat-compose-test--fill session)
    (benedict-chat-compose-test--press "C-c C-q")
    (benedict-chat-compose-test--goto "alpha")
    (benedict-chat-compose-test--press "C-c C-j")
    (benedict-chat-compose-test--press "C-c C-d")
    (benedict-chat-compose-test--press "C-c C-c")
    (should (equal '((follow-up "charlie"))
                   (benedict-chat-compose-test--queue session)))))

(ert-deftest benedict-chat-queue-toggle-kind ()
  "C-c C-t flips the item's kind and redraws its delimiter."
  (benedict-chat-compose-test--with-chat (benedict-chat-compose-test--session)
    (benedict-chat-compose-test--fill session)
    (benedict-chat-compose-test--press "C-c C-q")
    (benedict-chat-compose-test--goto "alpha")
    (benedict-chat-compose-test--press "C-c C-t")
    (should (string-search "follow-up" (benedict-chat-compose-test--delimiter "alpha")))
    (should (looking-at-p "alpha"))
    (benedict-chat-compose-test--goto "bravo")
    (benedict-chat-compose-test--press "C-c C-t")
    (benedict-chat-compose-test--press "C-c C-t")
    (should (string-search "steer" (benedict-chat-compose-test--delimiter "bravo")))
    (benedict-chat-compose-test--goto "charlie")
    (benedict-chat-compose-test--press "C-c C-t")
    (benedict-chat-compose-test--press "C-c C-c")
    (should (equal '((steer "bravo") (steer "charlie") (follow-up "alpha"))
                   (benedict-chat-compose-test--queue session)))
    (should (string-search "Queued: 2 steer, 1 follow-up" (benedict-test-header-help)))))

(ert-deftest benedict-chat-queue-cancel ()
  "C-c C-k discards every edit."
  (benedict-chat-compose-test--with-chat (benedict-chat-compose-test--session)
    (benedict-chat-compose-test--fill session)
    (let ((before (benedict-session-queue-list session)))
      (benedict-chat-compose-test--press "C-c C-q")
      (let ((queue (current-buffer)))
        (benedict-chat-compose-test--goto "alpha")
        (benedict-chat-compose-test--press "C-c C-d")
        (benedict-chat-compose-test--replace "bravo" "changed")
        (benedict-chat-compose-test--press "C-c C-t")
        (benedict-chat-compose-test--press "C-c C-k")
        (should-not (buffer-live-p queue)))
      (benedict-chat-compose-test--should-be-in buffer)
      (should (equal before (benedict-session-queue-list session))))))

(ert-deftest benedict-chat-queue-keeps-untouched-content ()
  "Committing leaves untouched content exactly as queued."
  (benedict-chat-compose-test--with-chat (benedict-chat-compose-test--session)
    (let ((blocks (list (benedict-block-text "look")
                        (benedict-block-image "AAAA" "image/png"))))
      (benedict-session-steer session "  indented")
      (benedict-session-steer session blocks)
      (benedict-chat-compose-test--press "C-c C-q")
      (benedict-chat-compose-test--goto "look")
      (benedict-chat-compose-test--press "C-c C-t")
      (benedict-chat-compose-test--press "C-c C-c")
      (should (equal `((steer "  indented") (follow-up ,blocks))
                     (benedict-chat-compose-test--queue session))))))

(ert-deftest benedict-chat-queue-skips-items-drained-mid-edit ()
  "Items drained while editing are skipped and reported; the rest apply."
  (benedict-chat-compose-test--with-chat (benedict-chat-compose-test--session)
    (benedict-chat-send "go")
    (benedict-chat-compose-test--fill session)
    (benedict-chat-compose-test--press "C-c C-q")
    (let ((queue (current-buffer)))
      (benedict-chat-compose-test--replace "alpha" "ALPHA")
      (benedict-chat-compose-test--replace "bravo" "BRAVO")
      (benedict-chat-compose-test--goto "charlie")
      (benedict-chat-compose-test--press "C-c C-d")
      (should (benedict-test-run-until
               (lambda () (= 2 (length (benedict-session-queue-list session))))))
      (let ((echoed (benedict-chat-compose-test--commit-echo)))
        (should echoed)
        (should (string-match-p "1 .*drained" echoed)))
      (should-not (buffer-live-p queue)))
    (benedict-chat-compose-test--should-be-in buffer)
    (should (equal '((steer "BRAVO")) (benedict-chat-compose-test--queue session)))
    (should (string-search "⇥ 1" (benedict-test-header)))
    (benedict-test-drain)
    (should (equal '("go" "alpha" "BRAVO")
                   (benedict-chat-compose-test--sent session)))))

(ert-deftest benedict-chat-queue-fully-drained-mid-edit ()
  "Committing after the whole queue drained re-inserts nothing."
  (benedict-chat-compose-test--with-chat (benedict-chat-compose-test--session)
    (benedict-chat-send "go")
    (benedict-chat-compose-test--fill session)
    (benedict-chat-compose-test--press "C-c C-q")
    (benedict-chat-compose-test--goto "alpha")
    (benedict-chat-compose-test--press "C-c C-j")
    (benedict-test-drain)
    (should (string-match-p "3 .*drained" (benedict-chat-compose-test--commit-echo)))
    (should-not (benedict-session-queued-p session))
    (should (equal '("go" "alpha" "bravo" "charlie")
                   (benedict-chat-compose-test--sent session)))))

(ert-deftest benedict-chat-queue-join-skips-partially-drained ()
  "A join that lost a message mid-edit leaves the survivors untouched."
  (benedict-chat-compose-test--with-chat (benedict-chat-compose-test--session)
    (benedict-chat-send "go")
    (benedict-session-steer session "alpha")
    (benedict-session-steer session "bravo")
    (benedict-session-steer session "charlie")
    (let ((survivor (cadr (benedict-session-queue-list session))))
      (benedict-chat-compose-test--press "C-c C-q")
      (benedict-chat-compose-test--goto "alpha")
      (benedict-chat-compose-test--press "C-c C-j")
      (benedict-chat-compose-test--press "C-c C-t")
      (benedict-chat-compose-test--replace "charlie" "CHARLIE")
      (should (benedict-test-run-until
               (lambda () (= 2 (length (benedict-session-queue-list session))))))
      (should (string-match-p "1 .*drained" (benedict-chat-compose-test--commit-echo)))
      (benedict-chat-compose-test--should-be-in buffer)
      (should (equal survivor (car (benedict-session-queue-list session))))
      (should (equal '((steer "bravo") (steer "CHARLIE"))
                     (benedict-chat-compose-test--queue session))))
    (benedict-test-drain)
    (should (equal '("go" "alpha" "bravo" "CHARLIE")
                   (benedict-chat-compose-test--sent session)))))

(defun benedict-chat-compose-test--erase-body (text)
  "Delete the whole body holding TEXT, up to the next read-only character."
  (benedict-chat-compose-test--goto text)
  (let ((start (point))
        (end (text-property-not-all (point) (point-max) 'read-only nil)))
    (should end)
    (delete-region start end)
    (should (get-text-property (1- start) 'read-only))
    (should (get-text-property start 'read-only))
    start))

(ert-deftest benedict-chat-queue-adjacent-delimiters ()
  "Erasing a whole body drops only that item."
  (benedict-chat-compose-test--with-chat (benedict-chat-compose-test--session)
    (benedict-chat-compose-test--fill session)
    (benedict-chat-compose-test--press "C-c C-q")
    (benedict-chat-compose-test--erase-body "alpha")
    (benedict-chat-compose-test--press "C-c C-c")
    (should (equal '((steer "bravo") (follow-up "charlie"))
                   (benedict-chat-compose-test--queue session)))))

(ert-deftest benedict-chat-queue-adjacent-delimiters-take-commands ()
  "Commands act on the right item when delimiters touch."
  (benedict-chat-compose-test--with-chat (benedict-chat-compose-test--session)
    (benedict-chat-compose-test--fill session)
    (benedict-session-follow-up session "delta")
    (benedict-chat-compose-test--press "C-c C-q")
    (goto-char (benedict-chat-compose-test--erase-body "alpha"))
    (benedict-chat-compose-test--press "C-c C-t")
    (should (string-search "follow-up" (benedict-chat-compose-test--delimiter "bravo")))
    (goto-char (point-min))
    (benedict-chat-compose-test--press "C-c C-d")
    (benedict-chat-compose-test--erase-body "bravo")
    (goto-char (point-min))
    (benedict-chat-compose-test--press "C-c C-j")
    (benedict-chat-compose-test--press "C-c C-c")
    ;; Changing kind moves an item to the end of its new queue.
    (should (equal '((follow-up "delta") (follow-up "charlie"))
                   (benedict-chat-compose-test--queue session)))))

(ert-deftest benedict-chat-queue-adjacent-multimodal-item ()
  "Erasing a whole body never absorbs the multimodal item after it."
  (benedict-chat-compose-test--with-chat (benedict-chat-compose-test--session)
    (let ((blocks (list (benedict-block-text "look")
                        (benedict-block-image "AAAA" "image/png"))))
      (benedict-session-steer session "alpha")
      (benedict-session-steer session blocks)
      (benedict-session-steer session "charlie")
      (benedict-chat-compose-test--press "C-c C-q")
      (benedict-chat-compose-test--erase-body "alpha")
      (benedict-chat-compose-test--goto "look")
      (should (get-text-property (point) 'read-only))
      (benedict-chat-compose-test--press "C-c C-t")
      ;; Erase the gap after the preview too, so it touches the next delimiter.
      (benedict-chat-compose-test--goto "charlie")
      (let ((end (line-beginning-position 0)))
        (delete-region (1- end) end)
        (should (get-text-property (- end 2) 'read-only)))
      (benedict-chat-compose-test--press "C-c C-c")
      (should (equal `((steer "charlie") (follow-up ,blocks))
                     (benedict-chat-compose-test--queue session))))))

(provide 'benedict-chat-compose-test)
;;; benedict-chat-compose-test.el ends here
