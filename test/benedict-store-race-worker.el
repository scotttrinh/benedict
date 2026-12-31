;;; benedict-store-race-worker.el --- Batch store race fixture  -*- lexical-binding: t; -*-

;;; Commentary:
;; Invoked only by benedict-store-race-test.el in a separate batch Emacs.

;;; Code:
(require 'cl-lib)
(require 'benedict-store)

(defun benedict-store-race-worker--signal (value)
  "Send VALUE to the parent and wait for its release."
  (princ (format "\nBENEDICT-SYNC %S\n" value))
  (read t))

(defun benedict-store-race-worker--append (store text)
  "Append TEXT to STORE and return the new entry."
  (let ((entry (benedict-transcript-append
                (benedict-store-transcript store)
                (benedict-entry-create :role 'user :content text))))
    (benedict-store-append store entry)))

(let* ((directory (getenv "BENEDICT_RACE_DIRECTORY"))
       (mode (getenv "BENEDICT_RACE_MODE"))
       (label (getenv "BENEDICT_RACE_LABEL"))
       (tip (car (benedict-store-snapshot-tips
                  (benedict-store-snapshot "race" :directory directory)))))
  (cond
   ((equal mode "seal")
    (benedict-store-race-worker--signal 'ready)
    (benedict-store-continue tip)
    (benedict-store-race-worker--signal 'continued))
   ((equal mode "continue")
    (benedict-store-race-worker--signal 'ready)
    (let* ((store (benedict-store-continue tip))
           (transcript (benedict-store-transcript store))
           (base (benedict-transcript-head transcript))
           (first (benedict-store-race-worker--append store label)))
      (benedict-transcript-fork transcript base)
      (benedict-store-set-head store base)
      (let ((second (unless (equal label "right")
                      (benedict-store-race-worker--append store "left-second"))))
        (benedict-store-close store)
        (benedict-store-race-worker--signal
         (list 'done (benedict-entry-id first)
               (and second (benedict-entry-id second))
               (benedict-transcript-head transcript))))))
   (t
    (let* ((store (benedict-store-continue tip))
           (fork (string-prefix-p "fork-" mode))
           (summary (string-prefix-p "summary-" mode))
           (barrier (cond (fork (substring mode 5))
                          (summary (substring mode 8))
                          (t mode)))
           (entry (unless (or fork summary)
                    (benedict-transcript-append
                     (benedict-store-transcript store)
                     (benedict-entry-create :role 'user :content "uncertain"))))
           (id (and entry (benedict-entry-id entry)))
           (real-link (symbol-function 'add-name-to-file))
           (real-write (symbol-function 'write-region))
           (real-publish (symbol-function 'benedict-store--publish)))
      (when fork (benedict-transcript-fork (benedict-store-transcript store) nil))
      (benedict-store-race-worker--signal 'ready)
      (cl-letf (((symbol-function 'add-name-to-file)
                 (lambda (&rest args)
                   (when (equal barrier "before-link")
                     (benedict-store-race-worker--signal (list 'barrier id)))
                   (prog1 (apply real-link args)
                     (when (equal barrier "after-link")
                       (benedict-store-race-worker--signal (list 'barrier id))))))
                ((symbol-function 'write-region)
                 (lambda (start end filename &optional append &rest rest)
                   (if (and append (string-suffix-p ".page" filename))
                       (progn
                         (when (equal barrier "before-link")
                           (benedict-store-race-worker--signal (list 'barrier id)))
                         (prog1 (apply real-write start end filename append rest)
                           (when (equal barrier "after-link")
                             (benedict-store-race-worker--signal (list 'barrier id)))))
                     (apply real-write start end filename append rest))))
                ((symbol-function 'benedict-store--publish)
                 (lambda (&rest args)
                   (prog1 (apply real-publish args)
                     (when (equal barrier "before-ack")
                       (benedict-store-race-worker--signal (list 'barrier id)))))))
        (cond
         (fork (benedict-store-set-head store nil))
         (summary
          (benedict-store-publish-summary
           store (copy-tree (benedict-store-cursor store)) (benedict-store-last-id store)
           (list (benedict-store-last-id store)) nil nil
           (benedict-entry-create :role 'note :content "summary" :meta '(:context t))))
         (t (benedict-store-append store entry))))))))

;;; benedict-store-race-worker.el ends here
