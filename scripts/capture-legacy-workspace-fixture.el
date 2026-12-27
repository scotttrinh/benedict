;;; capture-legacy-workspace-fixture.el --- Capture synthetic legacy pages  -*- lexical-binding: t; -*-

;;; Commentary:
;; Run only with the pre-refactor writer; see test/fixtures/legacy-workspace/README.md.
;; The destination must be an empty private directory supplied on the command line.

;;; Code:

(require 'cl-lib)
(require 'benedict-store)

(let* ((directory (or (pop command-line-args-left) (error "Supply destination directory")))
       (store (benedict-store-open "legacy-workspace" :directory directory)))
  (cl-labels ((append-entry (writer role content timestamp &optional meta)
                (benedict-store-append
                 writer (benedict-transcript-append
                         (benedict-store-transcript writer)
                         (benedict-entry-create :role role :content content
                                                :timestamp timestamp :meta meta)))))
    (append-entry store 'user "Synthetic question" 1.0)
    (benedict-store-close store)
    (let ((tip (car (benedict-store-snapshot-tips
                     (benedict-store-snapshot "legacy-workspace" :directory directory))))
          (pages '("11111111111111111111111111111111" "22222222222222222222222222222222")))
      (cl-letf (((symbol-function 'benedict-store--new-page-name) (lambda () (pop pages))))
        (dolist (branch '(("/benedict-fixture/alpha/" "Alpha answer")
                          ("/benedict-fixture/beta/" "Beta answer")))
          (let ((writer (benedict-store-continue tip)))
            (append-entry writer 'note "Project session configuration" 2.0
                          (list :benedict-workspace
                                (list :version 1 :root (car branch)
                                      :model "fixture/retired-model"
                                      :tool-profile 'fixture-unavailable-profile
                                      :extensions nil :system-prompt "Synthetic old prompt"
                                      :parent-id nil :child-ids nil)
                                :fixture-unknown '(:opaque ("untrusted" 17) :enabled nil)))
            (append-entry writer 'assistant (cadr branch) 3.0)
            (benedict-store-close writer)))))))

(provide 'capture-legacy-workspace-fixture)
;;; capture-legacy-workspace-fixture.el ends here
