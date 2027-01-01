;;; benedict-headless-test.el --- Headless frontend boundary check  -*- lexical-binding: t; -*-

;;; Commentary:

;; Exercise a second frontend using only the public kernel API and hooks,
;; without loading vui.

;;; Code:

(require 'ert)
(require 'test-helper)

(defmacro benedict-headless-test--installed (&rest body)
  "Run BODY with the headless frontend subscribed, unsubscribing afterwards."
  (declare (indent 0) (debug t))
  `(unwind-protect (progn (benedict-headless-install) ,@body)
     (benedict-headless-uninstall)))

(defun benedict-headless-test--echo-tool ()
  "Register a tool echoing its `text' argument."
  (benedict-tool-register
   (benedict-tool-create
    :id 'benedict-headless-test-echo
    :description "Echo the text back."
    :parameters '((text :type string :required t))
    :sync t
    :handler (lambda (invocation)
               (benedict-tool-result
                :content (benedict-tool-arg invocation :text))))))

(ert-deftest benedict-headless-renders-a-multi-turn-run ()
  "A run with a tool call renders every entry, in order, and reports finishing."
  (benedict-test-with-clean-registries
    (benedict-headless-test--echo-tool)
    (benedict-headless-test--installed
      (benedict-test-with-manual-defer
        (let* ((session (benedict-test-session
                         '(((:text "Let me check.")
                            (:tool-call benedict-headless-test-echo (:text "pong")))
                           ((:text "It said pong.")))
                         :tools '(benedict-headless-test-echo)))
               (finished nil)
               (collect (benedict-headless-run
                         session "Hello"
                         (lambda (_session) (setq finished t)))))
          (benedict-test-drain)
          (should finished)
          (let ((text (funcall collect)))
            (should (string-match-p "user:" text))
            (should (string-match-p "Hello" text))
            (should (string-match-p "Let me check." text))
            (should (string-match-p "tool benedict-headless-test-echo" text))
            (should (string-match-p "result benedict-headless-test-echo" text))
            (should (string-match-p "It said pong." text))
            ;; Order is the claim worth pinning: a transcript rendered out of
            ;; order is worse than one rendered late.
            (should (< (string-match "Let me check." text)
                       (string-match "It said pong." text)))))))))

(ert-deftest benedict-headless-reports-an-aborted-run ()
  "An aborted run still renders a terminal entry and still finishes."
  (benedict-test-with-clean-registries
    (benedict-headless-test--installed
      (benedict-test-with-manual-defer
        (let* ((session (benedict-test-session
                         '(((:type :start)
                            (:type :block-start :index 0 :block-type text)
                            (:type :block-delta :index 0 :delta "Partial")
                            (:type :block-delta :index 0 :delta " more")
                            (:type :block-end :index 0)
                            (:type :done :reason stop)))))
               (stop-reason 'unset)
               (collect (benedict-headless-run
                         session "go"
                         (lambda (session)
                           (setq stop-reason
                                 (benedict-session-stop-reason session))))))
          (should (benedict-test-run-until
                   (lambda ()
                     (benedict-session-streaming-entry session))))
          (benedict-session-abort session)
          (benedict-test-drain)
          (should (eq (benedict-session-state session) 'idle))
          (should (eq stop-reason 'aborted))
          (should (string-match-p "aborted" (funcall collect))))))))

(ert-deftest benedict-headless-ignores-sessions-with-no-sink ()
  "A session that never attached renders nothing, so handlers may be global."
  (benedict-test-with-clean-registries
    (benedict-headless-test--installed
      (benedict-test-with-manual-defer
        (let* ((attached (benedict-test-session '(((:text "Rendered.")))))
               (detached (benedict-test-session '(((:text "Unrendered.")))))
               (collect (benedict-headless-run attached "one")))
          (benedict-session-submit detached "two")
          (benedict-test-drain)
          (let ((text (funcall collect)))
            (should (string-match-p "Rendered." text))
            (should-not (string-match-p "Unrendered." text))))))))

(ert-deftest benedict-headless-renders-every-block-type ()
  "Every block type has a representation.

A frontend that silently omits a block type turns a rendering gap into an
apparent gap in the transcript, which is the more expensive confusion."
  (dolist (block (list (benedict-block-text "hi")
                       (benedict-block-thinking "because")
                       (benedict-block-thinking "" :redacted t)
                       (benedict-block-image "AAAA" "image/png")
                       (benedict-block-tool-call "c1" 'some-tool '(:a 1))
                       (benedict-block-tool-result "c1" 'some-tool "out")))
    (let ((rendered (benedict-headless-format-block block)))
      (should (stringp rendered))
      (should-not (string-empty-p rendered))
      (should-not (string-match-p "unrenderable" rendered)))))

(ert-deftest benedict-headless-without-decision-denies-and-finishes ()
  "A headless approval without a decision never executes or waits."
  (benedict-test-with-clean-registries
    (let ((called nil))
      (benedict-deftool eval-elisp :parameters '((form :type string)) :sync t
        :handler (lambda (_) (setq called t)))
      (benedict-headless-test--installed
        (benedict-test-with-manual-defer
          (let ((session (benedict-test-session
                          '(((:tool-call eval-elisp (:form "(+ 1 2)")))
                            ((:text "finished"))) :tools '(eval-elisp)))
                finished)
            (benedict-approvals-attach session temporary-file-directory)
            (benedict-headless-run session "go" (lambda (_) (setq finished t)))
            (benedict-test-drain)
            (should finished)
            (should-not called)
            (should (eq (benedict-session-state session) 'idle))
            (let* ((entry (seq-find #'benedict-entry-tool-result-p
                                    (benedict-session-path session)))
                   (result (car (benedict-entry-tool-results entry))))
              (should (equal (plist-get result :content) "Approval denied")))
            (should (eq (plist-get (car (benedict-approvals-records session)) :decision)
                        'deny))))))))

(provide 'benedict-headless-test)
;;; benedict-headless-test.el ends here
