;;; benedict-store-lifecycle-test.el --- Standalone store sessions  -*- lexical-binding: t; -*-

;;; Code:
(require 'ert)
(require 'test-helper)
(require 'benedict-budget)

(ert-deftest benedict-store-lifecycle-current-configuration ()
  "Resume persisted data with current behavior, and reuse live sessions."
  (benedict-test-with-clean-registries
    (benedict-test-with-manual-defer
      (benedict-test-with-store-dir directory
        (let* ((old-model (benedict-test-model :id "old"))
               (script (benedict-provider-fake-script '(((:text "current reply")))))
               (new-model (benedict-provider-fake-model script :id "new"))
               (tool (benedict-tool-create :id 'current-tool :description "Current tool"
                                           :parameters nil :sync t
                                           :handler (lambda (_) (benedict-tool-result :content "ok"))))
               (session (benedict-store-new-session
                         :directory directory :model old-model
                         :tools nil :system-prompt "old"))
               (id (benedict-session-id session)))
          (benedict-session-note session "remember me")
          (should (eq session (benedict-store-resume-session
                               id :directory directory :model new-model
                               :setup (lambda (_) (error "must not run")))))
          (benedict-store-close-session session)
          (let ((resumed (benedict-store-resume-session
                          id :directory directory :model new-model
                          :tools (list tool) :system-prompt "new")))
            (should (eq (benedict-session-model resumed) new-model))
            (should (equal (benedict-session-tool-selection resumed) (list tool)))
            (should (equal (benedict-session-system-prompt resumed) "new"))
            (should (equal (mapcar #'benedict-entry-text (benedict-session-path resumed))
                           '("remember me")))
            (benedict-session-submit resumed "continue")
            (benedict-test-drain)
            (let ((request (benedict-provider-fake-last-request script)))
              (should (eq (plist-get request :model) new-model))
              (should (equal (plist-get request :system-prompt) "new"))
              (should (equal (mapcar #'benedict-tool-id (plist-get request :tools))
                             '(current-tool))))
            (benedict-store-close-session resumed)))))))

(defun benedict-store-lifecycle-test--bytes (directory)
  "Return the literal contents of all files under DIRECTORY."
  (mapcar (lambda (file)
            (cons (file-relative-name file directory)
                  (with-temp-buffer
                    (set-buffer-multibyte nil)
                    (insert-file-contents-literally file)
                    (buffer-string))))
          (sort (directory-files-recursively directory ".") #'string<)))

(ert-deftest benedict-store-lifecycle-legacy-choice-and-continuation ()
  "Ambiguity writes nothing; selecting a branch preserves inert legacy data."
  (benedict-test-with-clean-registries
    (benedict-test-with-manual-defer
      (benedict-test-with-store-dir directory
        (let* ((source (benedict-test-fixture "legacy-workspace/legacy-workspace.pages"))
               (copy (expand-file-name "legacy-workspace.pages" directory))
               (before (benedict-store-lifecycle-test--bytes source)))
          (copy-directory source copy)
          (set-file-modes copy #o700)
          (dolist (file (directory-files-recursively copy ".")) (set-file-modes file #o600))
          (let* ((condition (should-error
                             (benedict-store-resume-session "legacy-workspace" :directory directory)
                             :type 'benedict-store-choice-required))
                 (tip (car (cadr condition))))
            (should (equal before (benedict-store-lifecycle-test--bytes copy)))
            (let* ((session (benedict-store-resume-session
                             "legacy-workspace" :directory directory :tip tip
                             :model (benedict-test-model) :system-prompt "current"))
                   (config (nth 1 (benedict-session-path session))))
              (should (equal (benedict-entry-meta-get config :fixture-unknown)
                             '(:opaque ("untrusted" 17) :enabled nil)))
              (should (equal (benedict-session-system-prompt session) "current"))
              (benedict-session-note session "continued")
              (benedict-store-close-session session)))
          (should (equal before (benedict-store-lifecycle-test--bytes source))))))))

(ert-deftest benedict-store-lifecycle-interruption-and-stale-tip ()
  "Unknown operations and unsealed pages need choice; changed cursors are rejected."
  (benedict-test-with-clean-registries
    (benedict-test-with-manual-defer
      (benedict-test-with-store-dir directory
        (let* ((session (benedict-store-new-session :directory directory))
               (id (benedict-session-id session)))
          (let ((entry (benedict-session-append
                        session (benedict-entry-create :role 'assistant
                                 :content (list (benedict-block-tool-call "unknown" 'old-tool nil))))))
            (benedict-store-on-entry-end session entry))
          (benedict-recovery-record-operation session 'process "job" 'pending)
          (benedict-store-close-session session)
          (let* ((condition (should-error (benedict-store-resume-session id :directory directory)
                                          :type 'benedict-store-choice-required))
                 (tip (car (cadr condition)))
                 (next (benedict-store-resume-session id :directory directory :tip tip)))
            (should (= 1 (length (benedict-recovery-unknown-tool-calls next))))
            (should (= 1 (length (benedict-recovery-unknown-operations next))))
            (benedict-store-close-session next))
          (let* ((tip (car (benedict-store-snapshot-tips
                            (benedict-store-snapshot id :directory directory))))
                 (path (benedict-store--record-path
                        (expand-file-name (concat id ".pages") directory)
                        (car (benedict-store-tip-cursor tip))
                        (cadr (benedict-store-tip-cursor tip)))))
            (with-temp-file path (insert "damaged"))
            (should-error (benedict-store-resume-session id :directory directory :tip tip)
                          :type 'benedict-store-error)))))))

(ert-deftest benedict-store-lifecycle-setup-nonlocal-exits-unwind ()
  "Error, quit and throw remove attachments and restore session state."
  (dolist (exit '(error quit throw))
    (benedict-test-with-clean-registries
      (benedict-test-with-manual-defer
        (benedict-test-with-store-dir directory
          (let (captured writer)
            (catch 'done
              (condition-case nil
                  (benedict-store-new-session
                   :directory directory
                   :setup (lambda (session)
                            (setq captured session writer (benedict-store-for-session session))
                            (benedict-session-put session :dirty t)
                            (benedict-session-add-hook session 'benedict-run-start-functions #'ignore)
                            (pcase exit
                              ('error (error "failure"))
                              ('quit (signal 'quit nil))
                              ('throw (throw 'done t)))))
                ((error quit) nil)))
            (should captured)
            (should-not (benedict-store-for-session captured))
            (should-not (benedict-session-hooks captured))
            (should-not (benedict-session-terminal-hooks captured))
            (should-not (benedict-session-properties captured))
            (should-not (eq (benedict-store-state writer) 'active))
            (should-not (gethash (benedict-store--session-key directory
                                                              (benedict-session-id captured))
                                 benedict-store--live))))))))

(ert-deftest benedict-store-lifecycle-publication-failure-blocks-effects ()
  "An unpublished assistant call cannot execute and a failed writer cannot dispatch."
  (benedict-test-with-clean-registries
    (benedict-test-with-manual-defer
      (benedict-test-with-store-dir directory
        (let ((effects 0))
          (benedict-deftool lifecycle-mutate :parameters nil :sync t
            :handler (lambda (_) (cl-incf effects) (benedict-tool-result :content "ok")))
          (let* ((script (benedict-provider-fake-script '(((:tool-call lifecycle-mutate nil)))))
                 (session (benedict-store-new-session
                           :directory directory :model (benedict-provider-fake-model script)
                           :tools '(lifecycle-mutate)))
                 (store (benedict-store-for-session session))
                 (publish (symbol-function 'benedict-store--publish)))
            (cl-letf (((symbol-function 'benedict-store--publish)
                       (lambda (file form &rest args)
                         (if (eq (plist-get (plist-get form :entry) :role) 'assistant)
                             (error "injected failure")
                           (apply publish file form args)))))
              (benedict-session-submit session "go")
              (benedict-test-drain))
            (should (= effects 0))
            (should (eq (benedict-store-state store) 'failed))
            (should-error (benedict-session-submit session "again"))
            (should-error (benedict-store-close-session session) :type 'benedict-store-error)))))))

(ert-deftest benedict-store-lifecycle-unsealed-needs-explicit-tip ()
  "An unsealed page requires a choice and rejects a different conversation's tip."
  (benedict-test-with-clean-registries
    (benedict-test-with-manual-defer
      (benedict-test-with-store-dir directory
        (let* ((writer (benedict-store-open "interrupted" :directory directory))
               (other (benedict-store-open "other" :directory directory))
               (tip (car (benedict-store-snapshot-tips
                          (benedict-store-snapshot "interrupted" :directory directory))))
               (before (benedict-store-lifecycle-test--bytes directory)))
          (should-error (benedict-store-resume-session "interrupted" :directory directory)
                        :type 'benedict-store-choice-required)
          (should-error (benedict-store-resume-session "other" :directory directory :tip tip)
                        :type 'benedict-store-error)
          (should (equal before (benedict-store-lifecycle-test--bytes directory)))
          (let ((session (benedict-store-resume-session "interrupted" :directory directory :tip tip)))
            (benedict-session-note session "chosen")
            (benedict-store-close-session session))
          (benedict-store-close writer)
          (benedict-store-close other))))))

(ert-deftest benedict-store-lifecycle-stale-close-and-independent-writers ()
  "A stale session cannot close its successor; low-level writers remain independent."
  (benedict-test-with-clean-registries
    (benedict-test-with-manual-defer
      (benedict-test-with-store-dir directory
        (let* ((first (benedict-store-new-session :directory directory))
               (id (benedict-session-id first)))
          (benedict-session-note first "base")
          (benedict-store-close-session first)
          (let* ((tip (car (benedict-store-snapshot-tips
                            (benedict-store-snapshot id :directory directory))))
                 (independent (benedict-store-continue tip))
                 (second (benedict-store-resume-session id :directory directory :tip tip)))
            (benedict-store-close-session first)
            (should (eq (benedict-store-state (benedict-store-for-session second)) 'active))
            (let ((entry (benedict-transcript-append
                          (benedict-store-transcript independent)
                          (benedict-entry-create :role 'note :content "other writer"))))
              (benedict-store-append independent entry))
            (benedict-session-note second "this writer")
            (benedict-store-close independent)
            (benedict-store-close-session second)
            (should (= 2 (length (benedict-store-snapshot-tips
                                  (benedict-store-snapshot id :directory directory)))))))))))

(ert-deftest benedict-store-lifecycle-refuses-replaced-writer ()
  "Close never seals a substituted writer, even for the same transcript."
  (benedict-test-with-clean-registries
    (benedict-test-with-manual-defer
      (benedict-test-with-store-dir directory
        (let* ((session (benedict-store-new-session :directory directory))
               (writer (benedict-store-for-session session))
               (replacement (benedict-store--create
                             :session-id (benedict-store-session-id writer)
                             :file (benedict-store-file writer)
                             :transcript (benedict-store-transcript writer)
                             :cursor (benedict-store-cursor writer))))
          (benedict-store-attach session replacement)
          (should-error (benedict-store-close-session session) :type 'benedict-store-error)
          (should (eq (benedict-store-state writer) 'active))
          (should (eq (benedict-store-state replacement) 'active))
          (benedict-store-attach session writer)
          (benedict-store-close-session session))))))

(ert-deftest benedict-store-lifecycle-global-install-and-uninstall ()
  "Global and local hooks coexist without duplicate records, even for forks."
  (benedict-test-with-clean-registries
    (benedict-test-with-manual-defer
      (benedict-test-with-store-dir directory
        (unwind-protect
            (progn
              (benedict-store-install)
              (let* ((session (benedict-store-new-session :directory directory))
                     (id (benedict-session-id session)))
                (benedict-session-note session "first")
                (let ((first (benedict-session-head session)))
                  (benedict-session-note session "discarded")
                  (benedict-session-fork session first)
                  (benedict-store-uninstall)
                  (benedict-session-note session "after uninstall")
                  (benedict-store-close-session session)
                  (should (equal (mapcar #'benedict-entry-text
                                         (benedict-transcript-path
                                          (benedict-store-load id :directory directory)))
                                 '("first" "after uninstall"))))))
          (benedict-store-uninstall))))))

(ert-deftest benedict-store-lifecycle-invalid-current-choices-do-not-publish ()
  "Resolve current model and tool selections before creating a successor page."
  (benedict-test-with-clean-registries
    (benedict-test-with-manual-defer
      (benedict-test-with-store-dir directory
        (let* ((session (benedict-store-new-session :directory directory))
               (id (benedict-session-id session)))
          (benedict-store-close-session session)
          (let ((before (benedict-store-lifecycle-test--bytes directory)))
            (should-error (benedict-store-resume-session id :directory directory
                                                        :model "missing/model"))
            (should-error (benedict-store-resume-session id :directory directory
                                                        :tools '(missing-tool))
                          :type 'benedict-tool-unknown)
            (should (equal before (benedict-store-lifecycle-test--bytes directory)))))))))

(ert-deftest benedict-store-lifecycle-checks-last-request-preparation ()
  "A later prepare hook cannot send a request after an unpublished append."
  (benedict-test-with-clean-registries
    (benedict-test-with-manual-defer
      (benedict-test-with-store-dir directory
        (let* ((script (benedict-provider-fake-script '(((:text "must not arrive")))))
               (session (benedict-store-new-session
                         :directory directory :model (benedict-provider-fake-model script)))
               (store (benedict-store-for-session session)))
          (benedict-session-add-hook
           session 'benedict-request-prepare-functions
           (lambda (request next _fail)
             (benedict-transcript-append
              (benedict-session-transcript benedict-current-session)
              (benedict-entry-create :role 'note :content "unpublished"))
             (funcall next request) nil)
           most-positive-fixnum)
          (benedict-session-submit session "go")
          (benedict-test-drain)
          (should-not (benedict-provider-fake-requests script))
          (should (eq (benedict-store-state store) 'failed))
          (should-error (benedict-store-close-session session) :type 'benedict-store-error))))))

(ert-deftest benedict-store-lifecycle-budget-final-note-must-be-published ()
  "An unpublished budget threshold warning blocks dispatch."
  (benedict-test-with-clean-registries
    (benedict-test-with-manual-defer
      (benedict-test-with-store-dir directory
        (let* ((benedict-budget-output-reserve 0)
               (benedict-budget-soft-ratio 0.00001)
               (script (benedict-provider-fake-script '(((:text "not sent")))))
               (session (benedict-store-new-session
                         :directory directory :model (benedict-provider-fake-model script :context-window 100000)
                         :setup #'benedict-budget-attach))
               (store (benedict-store-for-session session))
               (append-entry (symbol-function 'benedict-store-append))
               warning)
          (cl-letf (((symbol-function 'benedict-store-append)
                     (lambda (writer entry)
                       (if (and (eq (benedict-entry-role entry) 'note)
                                (string-match-p "warning:" (benedict-entry-text entry)))
                           (setq warning entry)
                         (funcall append-entry writer entry)))))
            (benedict-session-submit session "go")
            (benedict-test-drain))
          (should warning)
          (should-not (benedict-provider-fake-requests script))
          (should (eq (benedict-store-state store) 'failed))
          (should-error (benedict-store-close-session session) :type 'benedict-store-error))))))

(ert-deftest benedict-store-lifecycle-budget-success ()
  "A store session with budget attached dispatches a normal request."
  (benedict-test-with-clean-registries
    (benedict-test-with-manual-defer
      (benedict-test-with-store-dir directory
        (let* ((script (benedict-provider-fake-script '(((:text "done")))))
               (session (benedict-store-new-session
                         :directory directory :model (benedict-provider-fake-model script)
                         :setup #'benedict-budget-attach)))
          (benedict-session-submit session "go")
          (benedict-test-drain)
          (should (= 1 (length (benedict-provider-fake-requests script))))
          (should (benedict-session-get session :benedict-budget-estimate))
          (benedict-store-close-session session))))))

(ert-deftest benedict-store-lifecycle-directory-is-part-of-live-identity ()
  "The same ID in two directories has distinct live sessions."
  (benedict-test-with-clean-registries
    (benedict-test-with-manual-defer
      (benedict-test-with-store-dir directory
        (let* ((other (expand-file-name "other" directory)))
          (make-directory other)
          (set-file-modes other #o700)
          (dolist (dir (list directory other))
            (benedict-store-close (benedict-store-open "same" :directory dir)))
          (let ((first (benedict-store-resume-session "same" :directory directory))
                (second (benedict-store-resume-session "same" :directory other)))
            (should-not (eq first second))
            (should (eq first (benedict-store-resume-session
                               "same" :directory (directory-file-name directory))))
            (benedict-store-close-session first)
            (benedict-store-close-session second)))))))

(ert-deftest benedict-store-lifecycle-failed-setup-invalidates-run ()
  "An abandoned setup cannot dispatch a deferred provider request."
  (dolist (exit '(error quit throw))
    (benedict-test-with-clean-registries
      (benedict-test-with-manual-defer
        (benedict-test-with-store-dir directory
          (let ((script (benedict-provider-fake-script '(((:text "must not run")))))
                session writer)
            (catch 'abandon
              (condition-case nil
                  (benedict-store-new-session
                   :directory directory :model (benedict-provider-fake-model script)
                   :setup (lambda (candidate)
                            (setq session candidate
                                  writer (benedict-store-for-session candidate))
                            (benedict-session-submit candidate nil)
                            (pcase exit
                              ('error (error "setup failure"))
                              ('quit (signal 'quit nil))
                              ('throw (throw 'abandon t)))))
                ((error quit) nil)))
            (benedict-test-drain)
            (should-not (benedict-provider-fake-requests script))
            (should (eq (benedict-session-state session) 'idle))
            (should-not (benedict-session-run session))
            (should-not (benedict-store-for-session session))
            (should-not (eq (benedict-store-state writer) 'active))))))))

(ert-deftest benedict-store-lifecycle-abort-cleanup-survives-hook-exits ()
  "An abort observer cannot leave an abandoned setup able to dispatch."
  (dolist (exit '(error quit throw))
    (benedict-test-with-clean-registries
      (benedict-test-with-manual-defer
        (benedict-test-with-store-dir directory
          (let ((script (benedict-provider-fake-script '(((:text "must not run")))))
                session writer)
            (catch 'abort-hook
              (catch 'abandon
                (benedict-store-new-session
                 :directory directory :model (benedict-provider-fake-model script)
                 :setup (lambda (candidate)
                          (setq session candidate writer (benedict-store-for-session candidate))
                          (benedict-session-add-hook
                           candidate 'benedict-state-change-functions
                           (lambda (_ old new)
                             (when (and (eq old 'provider-wait) (eq new 'stopping))
                               (pcase exit
                                 ('error (error "abort error"))
                                 ('quit (signal 'quit nil))
                                 ('throw (throw 'abort-hook t))))))
                          (benedict-session-submit candidate nil)
                          (throw 'abandon t)))))
            (benedict-test-drain)
            (should-not (benedict-provider-fake-requests script))
            (should (eq (benedict-session-state session) 'idle))
            (should-not (benedict-session-run session))
            (should-not (benedict-store-for-session session))
            (should-not (benedict-session-hooks session))
            (should-not (benedict-session-terminal-hooks session))
            (should-not (benedict-session-properties session))
            (should-not (eq (benedict-store-state writer) 'active))))))))

(ert-deftest benedict-store-lifecycle-abandon-cancels-held-preparation ()
  "A quitting abort observer does not prevent cancellation or revive a request."
  (benedict-test-with-clean-registries
    (benedict-test-with-manual-defer
      (benedict-test-with-store-dir directory
        (let ((script (benedict-provider-fake-script '(((:text "must not run")))))
              session writer next request (cancelled 0))
          (catch 'abandon
            (benedict-store-new-session
             :directory directory :model (benedict-provider-fake-model script)
             :setup (lambda (candidate)
                      (setq session candidate writer (benedict-store-for-session candidate))
                      (benedict-session-add-hook
                       candidate 'benedict-request-prepare-functions
                       (lambda (value continue _fail)
                         (setq request value next continue)
                         (lambda () (cl-incf cancelled) (signal 'quit nil))))
                      (benedict-session-submit candidate nil)
                      (benedict-test-drain)
                      (should next)
                      (benedict-session-add-hook
                       candidate 'benedict-state-change-functions
                       (lambda (_ _old new) (when (eq new 'stopping) (signal 'quit nil))))
                      (throw 'abandon t))))
          (should (= cancelled 1))
          (funcall next request)
          (benedict-test-drain)
          (should-not (benedict-provider-fake-requests script))
          (should (eq (benedict-session-state session) 'idle))
          (should-not (benedict-session-run session))
          (should-not (benedict-store-for-session session))
          (should-not (eq (benedict-store-state writer) 'active)))))))

(ert-deftest benedict-store-lifecycle-foreign-writer-is-not-mutated ()
  "A lifecycle session cannot write through or retire another session's writer."
  (dolist (operation '(verify entry head))
    (benedict-test-with-clean-registries
      (benedict-test-with-manual-defer
        (benedict-test-with-store-dir directory
          (let* ((a (benedict-store-new-session :directory directory))
                 (b (benedict-store-new-session :directory directory))
                 (a-writer (benedict-store-for-session a))
                 (b-writer (benedict-store-for-session b)))
            (benedict-session-note a "A")
            (benedict-session-note b "B")
            (let ((before (benedict-store-lifecycle-test--bytes (benedict-store-file b-writer))))
              (benedict-store-attach a b-writer)
              (should-error
               (pcase operation
                 ('verify (benedict-store-verify-publication a))
                 ('entry (benedict-store-on-entry-end a (car (benedict-session-path a))))
                 ('head (benedict-store-on-head-change a nil (benedict-session-head a))))
               :type 'benedict-store-error)
              (should (eq (benedict-store-state b-writer) 'active))
              (should (equal before (benedict-store-lifecycle-test--bytes
                                     (benedict-store-file b-writer))))
              (benedict-session-note b "B continues")
              (benedict-store-attach a a-writer)
              (benedict-store-close-session a)
              (benedict-store-close-session b))))))))

(ert-deftest benedict-store-lifecycle-setup-cannot-use-foreign-writer ()
  "The ownership boundary applies while SETUP is still running."
  (dolist (operation '(verify entry head))
    (benedict-test-with-clean-registries
      (benedict-test-with-manual-defer
        (benedict-test-with-store-dir directory
          (let* ((b (benedict-store-new-session :directory directory))
                 (writer (benedict-store-for-session b)))
            (benedict-session-note b "B")
            (let ((before (benedict-store-lifecycle-test--bytes (benedict-store-file writer))))
              (should-error
               (benedict-store-new-session
                :directory directory
                :setup (lambda (a)
                         (benedict-store-attach a writer)
                         (pcase operation
                           ('verify (benedict-store-verify-publication a))
                           ('entry (benedict-session-note a "wrong writer"))
                           ('head (benedict-store-on-head-change a nil nil)))))
               :type 'benedict-store-error)
              (should (eq (benedict-store-state writer) 'active))
              (should (equal before (benedict-store-lifecycle-test--bytes (benedict-store-file writer))))
              (benedict-session-note b "continues")
              (benedict-store-close-session b))))))))

(ert-deftest benedict-store-lifecycle-failed-setup-discards-idle-queue ()
  "A completed setup run cannot restart queued work after setup fails."
  (benedict-test-with-clean-registries
    (benedict-test-with-manual-defer
      (benedict-test-with-store-dir directory
        (let ((script (benedict-provider-fake-script '(((:text "first")) ((:text "second")))))
              session writer)
          (catch 'abandon
            (benedict-store-new-session
             :directory directory :model (benedict-provider-fake-model script)
             :setup (lambda (candidate)
                      (setq session candidate writer (benedict-store-for-session candidate))
                      (benedict-session-add-hook
                       candidate 'benedict-run-end-functions
                       (lambda (ended)
                         (benedict-session-submit ended "queued")
                         (benedict-session-follow-up ended "follow-up")))
                      (benedict-session-submit candidate "first")
                      (should (benedict-test-run-until
                               (lambda () (and (eq (benedict-session-state candidate) 'idle)
                                               (null (benedict-session-run candidate))
                                               (benedict-session-queued-p candidate)))))
                      (throw 'abandon t))))
          (should (= 1 (length (benedict-provider-fake-requests script))))
          (benedict-test-drain)
          (should (= 1 (length (benedict-provider-fake-requests script))))
          (should-not (benedict-session-queued-p session))
          (should (eq (benedict-session-state session) 'idle))
          (should-not (benedict-store-for-session session))
          (should-not (eq (benedict-store-state writer) 'active)))))))

(ert-deftest benedict-store-lifecycle-close-refuses-queued-input ()
  "Closing an idle session cannot silently retire queued user input."
  (benedict-test-with-clean-registries
    (benedict-test-with-manual-defer
      (benedict-test-with-store-dir directory
        (let* ((session (benedict-store-new-session :directory directory))
               (writer (benedict-store-for-session session)))
          (benedict-session-steer session "pending")
          (benedict-session-follow-up session "later")
          (should-error (benedict-store-close-session session) :type 'benedict-store-error)
          (should (eq (benedict-store-state writer) 'active))
          (benedict-session-abort session t)
          (should-not (benedict-session-queued-p session))
          (benedict-store-close-session session))))))

(provide 'benedict-store-lifecycle-test)
;;; benedict-store-lifecycle-test.el ends here
