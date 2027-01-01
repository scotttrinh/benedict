;;; benedict-session-test.el --- Sessions, scoping, and queues  -*- lexical-binding: t; -*-

;;; Commentary:

;; SPEC-001 D5 makes hook scoping a Phase 2 concern rather than a frontend one,
;; because it shapes the hook-running helpers themselves.  The Phase 2 exit
;; criterion is two concurrent sessions where a session-local dispatch filter
;; fires for one and not the other, and a global filter discriminates via
;; `benedict-current-session'.  That is
;; `benedict-session-scoping-separates-two-sessions'.
;;
;; The rest of this file covers the session surface those two sessions are
;; built from: transcript delegation, forking, queues, and properties.

;;; Code:

(require 'ert)
(require 'test-helper)

(defun benedict-session-test--tool ()
  "Register and return a tool that reports which session ran it."
  (benedict-deftool benedict-test-whoami
    :description "Report the calling session."
    :parameters nil
    :sync t
    :handler (lambda (_invocation)
               (benedict-tool-result
                :content (benedict-session-id benedict-current-session)))))

(defun benedict-session-test--calling-session ()
  "Return a session that calls `benedict-test-whoami' once, then stops."
  (benedict-test-session
   '(((:tool-call benedict-test-whoami nil))
     ((:text "done")))
   :tools '(benedict-test-whoami)))

(ert-deftest benedict-session-operation-context-is-scoped-and-synchronous ()
  "Operation wrappers nest in scope order and cannot retain or repeat NEXT."
  (benedict-test-with-clean-registries
    (let ((session (benedict-session-create)) events held)
      (add-hook 'benedict-operation-context-functions
                (lambda (owner next)
                  (should (eq owner session))
                  (should (eq benedict-current-session session))
                  (push 'global-before events)
                  (prog1 (funcall next) (push 'global-after events))))
      (benedict-session-add-hook
       session 'benedict-operation-context-functions
       (lambda (owner next)
         (should (eq owner session))
         (setq held next)
         (push 'local-before events)
         (prog1 (funcall next) (push 'local-after events))))
      (should (eq 'result
                  (benedict-hook-operation-context
                   session (lambda () (push 'body events) 'result))))
      (should (equal (nreverse events)
                     '(global-before local-before body local-after global-after)))
      (should-error (funcall held) :type 'benedict-session-error)))
  (benedict-test-with-clean-registries
    (let ((session (benedict-session-create)) (calls 0))
      (benedict-session-add-hook
       session 'benedict-operation-context-functions
       (lambda (_owner next) (funcall next) (funcall next)))
      (should-error (benedict-hook-operation-context
                     session (lambda () (cl-incf calls)))
                    :type 'benedict-session-error)
      (should (= calls 1))))
  (benedict-test-with-clean-registries
    (let ((session (benedict-session-create)) held)
      (benedict-session-add-hook
       session 'benedict-operation-context-functions
       (lambda (_owner next) (setq held next) nil))
      (should-error (benedict-hook-operation-context session #'ignore)
                    :type 'benedict-session-error)
      (should-error (funcall held) :type 'benedict-session-error))))

;;;; Exit criterion: two concurrent sessions

(ert-deftest benedict-session-scoping-separates-two-sessions ()
  "A session-local filter fires for its own session and no other."
  (benedict-test-with-clean-registries
    (benedict-session-test--tool)
    (benedict-test-with-manual-defer
      (let ((guarded (benedict-session-test--calling-session))
            (open (benedict-session-test--calling-session))
            (fired nil))
        ;; Only the guarded session gets the policy.  The other coexists in the
        ;; same image with the same tool and the same global hooks.
        (benedict-session-add-hook
         guarded 'benedict-tool-dispatch-functions
         (lambda (invocation next)
           (push (benedict-session-id benedict-current-session) fired)
           (funcall next (benedict-tool-blocked invocation "Denied here"))))

        (benedict-session-submit guarded "go")
        (benedict-session-submit open "go")
        (benedict-test-drain)

        (should (equal fired (list (benedict-session-id guarded))))
        (should (equal (benedict-session-test--results guarded) '("Denied here")))
        (should (equal (benedict-session-test--results open)
                       (list (benedict-session-id open))))))))

(ert-deftest benedict-session-global-filter-discriminates-by-current-session ()
  "A globally registered filter tells sessions apart via the dynamic variable."
  (benedict-test-with-clean-registries
    (benedict-session-test--tool)
    (benedict-test-with-manual-defer
      (let ((trusted (benedict-session-test--calling-session))
            (untrusted (benedict-session-test--calling-session)))
        (benedict-session-put trusted :trusted t)
        ;; This is the SPEC-001 4.4.1 example: one global function, no session
        ;; argument in its signature, discriminating anyway.
        (add-hook 'benedict-tool-dispatch-functions
                  (lambda (invocation next)
                    (if (benedict-session-get benedict-current-session :trusted)
                        (funcall next invocation)
                      (funcall next (benedict-tool-blocked invocation "Untrusted")))))
        (benedict-session-submit trusted "go")
        (benedict-session-submit untrusted "go")
        (benedict-test-drain)
        (should (equal (benedict-session-test--results trusted)
                       (list (benedict-session-id trusted))))
        (should (equal (benedict-session-test--results untrusted) '("Untrusted")))))))

(ert-deftest benedict-session-current-session-is-bound-in-every-hook-kind ()
  "Observation, veto, filter, and dispatch hooks all see the running session."
  (benedict-test-with-clean-registries
    (benedict-session-test--tool)
    (benedict-test-with-manual-defer
      (let ((session (benedict-session-test--calling-session))
            (seen nil))
        (benedict-session-add-hook
         session 'benedict-context-filter-functions
         (lambda (entries _session)
           (push (cons 'context (eq benedict-current-session session)) seen)
           entries))
        (benedict-session-add-hook
         session 'benedict-tool-result-filter-functions
         (lambda (result _invocation)
           (push (cons 'result (eq benedict-current-session session)) seen)
           result))
        (benedict-session-add-hook
         session 'benedict-continue-predicate-functions
         (lambda (_session)
           (push (cons 'continue (eq benedict-current-session session)) seen)
           nil))
        (benedict-session-add-hook
         session 'benedict-tool-dispatch-functions
         (lambda (invocation next)
           (push (cons 'dispatch (eq benedict-current-session session)) seen)
           (funcall next invocation)))
        (benedict-session-submit session "go")
        (benedict-test-drain)
        (should (seq-every-p #'cdr seen))
        (should (equal (sort (delete-dups (mapcar #'car seen)) #'string<)
                       '(context continue dispatch result)))))))

(ert-deftest benedict-session-local-hooks-do-not-leak-across-sessions ()
  "Session-local lists are per session, and removal takes effect."
  (benedict-test-with-clean-registries
    (let ((a (benedict-session-create))
          (b (benedict-session-create))
          (fn (lambda (&rest _) nil)))
      (benedict-session-add-hook a 'benedict-run-start-functions fn)
      (should (equal (benedict-session-hook-functions a 'benedict-run-start-functions)
                     (list fn)))
      (should (null (benedict-session-hook-functions b 'benedict-run-start-functions)))
      (should (benedict-session-remove-hook a 'benedict-run-start-functions fn))
      (should (null (benedict-session-hook-functions a 'benedict-run-start-functions)))
      (should-not (benedict-session-remove-hook a 'benedict-run-start-functions fn)))))

(ert-deftest benedict-session-adding-a-hook-twice-moves-it ()
  "Re-adding a function changes its depth rather than duplicating it."
  (benedict-test-with-clean-registries
    (let ((session (benedict-session-create))
          (early (lambda (&rest _) 'early))
          (late (lambda (&rest _) 'late)))
      (benedict-session-add-hook session 'benedict-run-start-functions late 10)
      (benedict-session-add-hook session 'benedict-run-start-functions early 20)
      (benedict-session-add-hook session 'benedict-run-start-functions early -10)
      (should (equal (benedict-session-hook-functions session
                                                      'benedict-run-start-functions)
                     (list early late))))))

(ert-deftest benedict-session-hook-functions-puts-global-first ()
  "The combined list is global then local, and drops `add-hook''s t marker."
  (benedict-test-with-clean-registries
    (let ((session (benedict-session-create))
          (global (lambda (&rest _) 'global))
          (local (lambda (&rest _) 'local)))
      (add-hook 'benedict-run-start-functions global)
      (setq benedict-run-start-functions (append benedict-run-start-functions '(t)))
      (benedict-session-add-hook session 'benedict-run-start-functions local)
      (should (equal (benedict-session-hook-functions session
                                                      'benedict-run-start-functions)
                     (list global local))))))

(defun benedict-session-test--global-tie-first (&rest _)
  "Named no-op hook function used to observe Emacs global tie order."
  nil)

(defun benedict-session-test--global-tie-second (&rest _)
  "Named no-op hook function used to observe Emacs global tie order."
  nil)


(defun benedict-session-test--local-tie-first (&rest _)
  "Named no-op hook function used to observe local tie order."
  nil)

(defun benedict-session-test--local-tie-second (&rest _)
  "Named no-op hook function used to observe local tie order."
  nil)
(ert-deftest benedict-session-hook-functions-accepts-singleton-global-value ()
  "A singleton default global hook value still runs for a session.

This locks the legal `run-hooks' value shape where a global hook variable
holds one function rather than a list; session-local scope still composes
after it."
  (benedict-test-with-clean-registries
    (let* ((seen nil)
           (function (lambda (&rest _)
                       (setq seen t)))
           (session (benedict-session-create)))
      (setq-default benedict-run-start-functions function)
      (benedict-hook-run session 'benedict-run-start-functions)
      (should seen))))

(ert-deftest benedict-session-hook-order-is-global-then-local ()
  "Global hooks precede local hooks, regardless of their relative depths.

This locks the cross-scope contract: DEPTH orders functions within each
scope, but a global routing function at depth 90 still precedes a
session-local approval function at depth -90."
  (benedict-test-with-clean-registries
    (let* ((session (benedict-session-create))
           (seen nil)
           (global-approval (lambda (&rest _) (push 'global-approval seen)))
           (global-routing (lambda (&rest _) (push 'global-routing seen)))
           (local-observation (lambda (&rest _) (push 'local-observation seen)))
           (local-approval (lambda (&rest _) (push 'local-approval seen))))
      (add-hook 'benedict-run-start-functions global-routing 90)
      (add-hook 'benedict-run-start-functions global-approval 0)
      (benedict-session-add-hook session 'benedict-run-start-functions
                                 local-observation -90)
      (benedict-session-add-hook session 'benedict-run-start-functions
                                 local-approval 0)
      (benedict-hook-run session 'benedict-run-start-functions)
      (should (equal (nreverse seen)
                     '(global-approval global-routing
                       local-observation local-approval))))))

(ert-deftest benedict-session-global-hook-keeps-emacs-tie-and-registration-behavior ()
  "Global equal-depth ties retain Emacs ordering and named registration rules.

This locks the contract without claiming that global `add-hook' ties are
insertion-ordered: repeated named registration stays deduplicated, and the
observed equal-depth order remains the order supplied by Emacs."
  (benedict-test-with-clean-registries
    (add-hook 'benedict-run-start-functions
              #'benedict-session-test--global-tie-first 0)
    (add-hook 'benedict-run-start-functions
              #'benedict-session-test--global-tie-second 0)
    (add-hook 'benedict-run-start-functions
              #'benedict-session-test--global-tie-first 0)
    (let ((functions (benedict-session-hook-functions
                      nil 'benedict-run-start-functions)))
      (should (= (cl-count #'benedict-session-test--global-tie-first functions)
                 1))
      (should (= (cl-count #'benedict-session-test--global-tie-second functions)
                 1))
      (should (equal functions
                     (list #'benedict-session-test--global-tie-second
                           #'benedict-session-test--global-tie-first))))))

(ert-deftest benedict-session-local-equal-depth-is-insertion-ordered ()
  "Session-local equal depths preserve insertion order after sorting.

This locks the session scope's tie behavior independently of Emacs global
hook ties: named re-registration replaces and re-inserts rather than
duplicating the function."
  (benedict-test-with-clean-registries
    (let* ((session (benedict-session-create))
           (first #'benedict-session-test--local-tie-first)
           (second #'benedict-session-test--local-tie-second))
      (benedict-session-add-hook session 'benedict-run-start-functions first 0)
      (benedict-session-add-hook session 'benedict-run-start-functions second 0)
      (should (equal (benedict-session-local-hook-functions
                      session 'benedict-run-start-functions)
                     (list first second)))
      (benedict-session-add-hook session 'benedict-run-start-functions first 0)
      (should (equal (benedict-session-local-hook-functions
                      session 'benedict-run-start-functions)
                     (list second first))))))

(ert-deftest benedict-session-hooks-ignore-buffer-local-values ()
  "Hook collection uses the default global list, not the active buffer.

This locks buffer independence across deferred steps and the `t' marker
contract: a buffer-local hook value must neither run nor alter session hooks."
  (benedict-test-with-clean-registries
    (let* ((session (benedict-test-session
                     '(((:tool-call benedict-test-whoami nil)))))
           (seen nil)
           (global (lambda (invocation next)
                     (push 'global seen)
                     (funcall next invocation)))
           (local (lambda (invocation next)
                    (push 'local seen)
                    (funcall next invocation)))
           (buffer (generate-new-buffer " *benedict-hook-scope-test*")))
      (unwind-protect
          (progn
            (add-hook 'benedict-tool-dispatch-functions global)
            (benedict-session-add-hook
             session 'benedict-tool-dispatch-functions local)
            (benedict-test-with-manual-defer
              (benedict-session-submit session "go")
              ;; Open the stream before switching to a buffer carrying an
              ;; incidental local value; collection happens on a later tick.
              (should (benedict-test-step))
              (with-current-buffer buffer
                (setq-local benedict-tool-dispatch-functions
                            (list (lambda (&rest _)
                                    (error "buffer-local hook ran"))
                                  t))
                (should (benedict-test-step))
                (benedict-test-drain))
              (should (equal seen '(local global)))))
        (when (buffer-live-p buffer)
          (kill-buffer buffer))))))

;;;; Creation

(ert-deftest benedict-session-create-resolves-models-and-tools ()
  "A session resolves a model spec string and a list of tool ids."
  (benedict-test-with-clean-registries
    (benedict-deftool benedict-test-noop
      :description "Does nothing."
      :parameters nil
      :sync t
      :handler (lambda (_invocation) (benedict-tool-result :content "")))
    (let* ((script (benedict-provider-fake-script nil))
           (model (benedict-provider-fake-model script))
           (session (benedict-session-create :model "fake/fake-model"
                                             :tools '(benedict-test-noop))))
      (should (eq (benedict-session-model session) model))
      (should (eq (benedict-session-provider session) 'fake))
      (should (equal (mapcar #'benedict-tool-id (benedict-session-tool-list session))
                     '(benedict-test-noop)))
      (should (eq (benedict-session-state session) 'idle)))))

(ert-deftest benedict-session-create-accepts-a-separate-provider ()
  "A bare model id resolves when the provider is given alongside it."
  (benedict-test-with-clean-registries
    (benedict-provider-fake-model (benedict-provider-fake-script nil))
    (let ((session (benedict-session-create :provider 'fake :model "fake-model")))
      (should (equal (benedict-model-id (benedict-session-model session))
                     "fake-model")))))

(ert-deftest benedict-session-create-adopts-a-transcript ()
  "Adopting a transcript keeps its session id, so later ids stay consistent."
  (benedict-test-with-clean-registries
    (let* ((transcript (benedict-transcript-create :session-id "adopted"))
           (session (benedict-session-create :id "ignored" :transcript transcript)))
      (should (equal (benedict-session-id session) "adopted"))
      (should (eq (benedict-session-transcript session) transcript)))))

(ert-deftest benedict-session-submit-without-a-model-signals ()
  (benedict-test-with-clean-registries
    (let ((session (benedict-session-create)))
      (should-error (benedict-session-submit session "hi")
                    :type 'benedict-session-error))))

(ert-deftest benedict-session-unknown-tool-id-signals ()
  (benedict-test-with-clean-registries
    (should-error (benedict-session-create :tools '(benedict-test-absent))
                  :type 'benedict-tool-unknown)))

;;;; The tool selection

(defun benedict-session-test--deftool (id)
  "Register and return a do-nothing tool named ID."
  (benedict-tool-register
   (benedict-tool-create :id id :parameters nil :sync t
                         :handler (lambda (_invocation)
                                    (benedict-tool-result :content "")))))

(ert-deftest benedict-session-tool-list-resolves-a-list-per-call ()
  "A list selection is fixed, but its ids resolve fresh on every call.

The distinction is what makes reloading an extension file take effect in
a session created before the reload: the selection names which tools are
offered, not which structs."
  (benedict-test-with-clean-registries
    (benedict-session-test--deftool 'benedict-test-a)
    (let* ((session (benedict-session-create :tools '(benedict-test-a)))
           (first (car (benedict-session-tool-list session))))
      (should (eq first (benedict-tool-get 'benedict-test-a)))
      (let ((replacement (benedict-session-test--deftool 'benedict-test-a)))
        (should-not (eq first replacement))
        (should (eq (car (benedict-session-tool-list session)) replacement))))))

(ert-deftest benedict-session-tool-list-follows-a-function-selection ()
  "A function selection is called per resolution, so later registrations appear.

Asserted as a delta rather than against the whole registry, which also
holds whatever tools the image loaded -- `eval-elisp' among them."
  (benedict-test-with-clean-registries
    (benedict-session-test--deftool 'benedict-test-a)
    (let* ((session (benedict-session-create
                     :tools (lambda (_session) (benedict-tool-list))))
           (before (mapcar #'benedict-tool-id (benedict-session-tool-list session))))
      (should (memq 'benedict-test-a before))
      (should-not (memq 'benedict-test-b before))
      (benedict-session-test--deftool 'benedict-test-b)
      (let ((after (mapcar #'benedict-tool-id (benedict-session-tool-list session))))
        (should (memq 'benedict-test-b after))
        (should (equal (seq-difference after before) '(benedict-test-b)))))))

(ert-deftest benedict-session-tool-list-passes-the-session-to-a-selection ()
  "A selection function receives its session, so it can read session state."
  (benedict-test-with-clean-registries
    (benedict-session-test--deftool 'benedict-test-a)
    (let ((session (benedict-session-create
                    :tools (lambda (session)
                             (and (benedict-session-get session :allowed)
                                  '(benedict-test-a))))))
      (should-not (benedict-session-tool-list session))
      (benedict-session-put session :allowed t)
      (should (equal (mapcar #'benedict-tool-id (benedict-session-tool-list session))
                     '(benedict-test-a))))))

(ert-deftest benedict-session-tool-list-offers-an-unregistered-tool ()
  "A selection may carry a tool struct that was never registered.

This is the whole of session scoping: the registry is image-wide, so a
tool that must reach one session only stays out of it."
  (benedict-test-with-clean-registries
    (let* ((scoped (benedict-tool-create
                    :id 'benedict-test-scoped :parameters nil :sync t
                    :handler (lambda (_invocation) (benedict-tool-result :content ""))))
           (session (benedict-session-create :tools (list scoped))))
      (should (equal (benedict-session-tool-list session) (list scoped)))
      (should-not (benedict-tool-get 'benedict-test-scoped)))))

(ert-deftest benedict-session-tool-list-signals-for-an-id-that-went-away ()
  "Unregistering a selected tool signals rather than silently shortening the list."
  (benedict-test-with-clean-registries
    (benedict-session-test--deftool 'benedict-test-a)
    (let ((session (benedict-session-create :tools '(benedict-test-a))))
      (should (benedict-session-tool-list session))
      (benedict-tool-unregister 'benedict-test-a)
      (should-error (benedict-session-tool-list session)
                    :type 'benedict-tool-unknown))))

(ert-deftest benedict-session-create-does-not-call-a-selection-function ()
  "A function selection is not validated at creation; there is no session yet."
  (benedict-test-with-clean-registries
    (let ((called nil))
      (benedict-session-create :tools (lambda (_session) (setq called t) nil))
      (should-not called))))

;;;; Transcript delegation and forking

(ert-deftest benedict-session-fork-announces-the-head-move ()
  "`benedict-session-fork' runs the head-change hook; appending does not."
  (benedict-test-with-clean-registries
    (let ((session (benedict-session-create))
          (moves nil))
      (benedict-session-add-hook
       session 'benedict-head-change-functions
       (lambda (_session old new) (push (cons old new) moves)))
      (let ((a (benedict-session-append session (benedict-test-entry 'user "a")))
            (b (benedict-session-append session (benedict-test-entry 'user "b"))))
        (should (null moves))
        (should (equal (benedict-session-head session) (benedict-entry-id b)))
        (benedict-session-fork session (benedict-entry-id a))
        (should (equal moves (list (cons (benedict-entry-id b)
                                         (benedict-entry-id a)))))
        ;; Forking to where head already is announces nothing.
        (benedict-session-fork session (benedict-entry-id a))
        (should (equal (length moves) 1))
        (let ((c (benedict-session-append session (benedict-test-entry 'user "c"))))
          (should (equal (mapcar #'benedict-entry-id
                                 (benedict-session-children
                                  session (benedict-entry-id a)))
                         (list (benedict-entry-id b) (benedict-entry-id c))))
          (should (equal (mapcar #'benedict-entry-text
                                 (benedict-session-path session))
                         '("a" "c"))))))))

(ert-deftest benedict-session-fork-and-resume-branches-the-transcript ()
  "Forking then submitting nil resumes from the fork without a new message."
  (benedict-test-with-clean-registries
    (benedict-test-with-manual-defer
      (let ((session (benedict-test-session '(((:text "first")) ((:text "second"))))))
        (benedict-session-submit session "hello")
        (benedict-test-drain)
        (let ((fork-point (benedict-entry-id (nth 0 (benedict-session-path session)))))
          (should (equal (mapcar #'benedict-entry-text
                                 (benedict-session-path session))
                         '("hello" "first")))
          (benedict-session-fork session fork-point)
          (benedict-session-submit session nil)
          (benedict-test-drain)
          (should (equal (mapcar #'benedict-entry-text
                                 (benedict-session-path session))
                         '("hello" "second")))
          ;; Both answers are still in the tree, and both are reachable.
          (should (equal (length (benedict-session-children session fork-point)) 2))
          (should (equal (length (benedict-session-entries session)) 3)))))))

;;;; Queues

(ert-deftest benedict-session-steering-drains-one-message-per-boundary ()
  "The default drain mode injects a single queued message at a time."
  (benedict-test-with-clean-registries
    (benedict-test-with-manual-defer
      (let ((session (benedict-test-session
                      '(((:text "1")) ((:text "2")) ((:text "3"))))))
        (benedict-session-steer session "second")
        (benedict-session-steer session "third")
        (benedict-session-submit session "first")
        (benedict-test-drain)
        (should (equal (mapcar #'benedict-entry-text (benedict-session-path session))
                       '("first" "1" "second" "2" "third" "3")))))))

(ert-deftest benedict-session-drain-mode-all-injects-everything ()
  "`all' puts every queued message in at one boundary, for scripted use."
  (benedict-test-with-clean-registries
    (benedict-test-with-manual-defer
      (let ((benedict-queue-drain-mode 'all)
            (session (benedict-test-session '(((:text "1")) ((:text "2"))))))
        (benedict-session-steer session "second")
        (benedict-session-steer session "third")
        (benedict-session-submit session "first")
        (benedict-test-drain)
        (should (equal (mapcar #'benedict-entry-text (benedict-session-path session))
                       '("first" "1" "second" "third" "2")))))))

(ert-deftest benedict-session-steering-drains-before-follow-ups ()
  "Steering is taken first; a follow-up waits for the next boundary."
  (benedict-test-with-clean-registries
    (benedict-test-with-manual-defer
      (let ((session (benedict-test-session
                      '(((:text "1")) ((:text "2")) ((:text "3"))))))
        (benedict-session-follow-up session "later")
        (benedict-session-steer session "sooner")
        (benedict-session-submit session "first")
        (benedict-test-drain)
        (should (equal (mapcar #'benedict-entry-text (benedict-session-path session))
                       '("first" "1" "sooner" "2" "later" "3")))))))

(ert-deftest benedict-session-queued-message-outranks-a-veto ()
  "A predicate veto stops the model's own momentum, not a human's message."
  (benedict-test-with-clean-registries
    (benedict-test-with-manual-defer
      (let ((session (benedict-test-session '(((:text "1")) ((:text "2"))))))
        (benedict-session-add-hook session 'benedict-continue-predicate-functions
                                   (lambda (_session) 'enough))
        (benedict-session-follow-up session "one more thing")
        (benedict-session-submit session "hi")
        (benedict-test-drain)
        (should (equal (mapcar #'benedict-entry-text (benedict-session-path session))
                       '("hi" "1" "one more thing" "2")))
        (should (eq (benedict-session-state session) 'idle))))))

(ert-deftest benedict-session-submit-during-a-run-steers ()
  "Submitting while busy queues rather than starting a second run."
  (benedict-test-with-clean-registries
    (benedict-test-with-manual-defer
      (let ((session (benedict-test-session '(((:text "1")) ((:text "2"))))))
        (benedict-session-submit session "first")
        (should (benedict-test-run-until
                 (lambda () (benedict-session-streaming-entry session))))
        (should (eq (benedict-session-submit session "interrupting") 'steered))
        (benedict-test-drain)
        (should (equal (mapcar #'benedict-entry-text (benedict-session-path session))
                       '("first" "1" "interrupting" "2")))))))

;;;; Queue inspection and editing

(defun benedict-session-test--queued (&rest items)
  "Return a session holding ITEMS, each a (KIND CONTENT) pair."
  (let ((session (benedict-session-create)))
    (pcase-dolist (`(,kind ,content) items)
      (if (eq kind 'steer)
          (benedict-session-steer session content)
        (benedict-session-follow-up session content)))
    session))

(defun benedict-session-test--ids (session)
  "Return the ids of SESSION's queued items, in order."
  (mapcar (lambda (item) (plist-get item :id)) (benedict-session-queue-list session)))

(defun benedict-session-test--queue (session)
  "Return SESSION's queued items as (KIND CONTENT) pairs."
  (mapcar (lambda (item) (list (plist-get item :kind) (plist-get item :content)))
          (benedict-session-queue-list session)))

(ert-deftest benedict-session-queue-list-and-count ()
  "Queued items are listed steer first, in FIFO order, and counted by kind."
  (let ((session (benedict-session-create)))
    (should-not (benedict-session-queue-list session))
    (should (equal (benedict-session-queue-count session)
                   '(:steer 0 :follow-up 0 :total 0)))
    (should (equal "f1" (benedict-session-follow-up session "f1")))
    (should (equal "s1" (benedict-session-steer session "s1")))
    (benedict-session-follow-up session "f2")
    (benedict-session-steer session "s1")
    (should (benedict-session-queued-p session))
    (should (equal (benedict-session-test--queue session)
                   '((steer "s1") (steer "s1") (follow-up "f1") (follow-up "f2"))))
    (should (equal (benedict-session-queue-count session)
                   '(:steer 2 :follow-up 2 :total 4)))
    (let ((items (benedict-session-queue-list session))
          (ids (benedict-session-test--ids session)))
      (dolist (item items)
        (should (equal (cl-loop for (key _) on item by #'cddr collect key)
                       '(:id :kind :content)))
        (should (plist-get item :id)))
      (should (= 4 (length (delete-dups (copy-sequence ids)))))
      (plist-put (car items) :content "tampered")
      (plist-put (car items) :id "tampered")
      (setcar items nil)
      (should (equal ids (benedict-session-test--ids session)))
      (should (equal (car (benedict-session-test--queue session)) '(steer "s1"))))))

(ert-deftest benedict-session-queue-ids-survive-enqueue-and-drain ()
  "An item keeps its id as others arrive and drain, and ids are never reused."
  (benedict-test-with-clean-registries
    (benedict-test-with-manual-defer
      (let ((session (benedict-test-session nil :exhausted-action 'stop))
            (same "same"))
        (benedict-session-steer session same)
        (benedict-session-steer session same)
        (benedict-session-follow-up session same)
        (pcase-let ((`(,a ,b ,c) (benedict-session-test--ids session)))
          (benedict-session-follow-up session "later")
          (let ((d (nth 3 (benedict-session-test--ids session))))
            (should (equal (list a b c d) (benedict-session-test--ids session)))
            (benedict-session-submit session "go")
            (dolist (left (list (list b c d) (list c d) (list d) nil))
              (should (benedict-test-run-until
                       (lambda () (= (length left)
                                     (length (benedict-session-queue-list session))))))
              (should (equal left (benedict-session-test--ids session))))
            (benedict-test-drain)
            (benedict-session-steer session same)
            (should-not (member (car (benedict-session-test--ids session))
                                (list a b c d)))))))))

(ert-deftest benedict-session-queue-lists-directly-assigned-content ()
  "Content written straight into a queue slot is still listed with an id."
  (let ((session (benedict-session-create)))
    (setf (benedict-session-follow-up-queue session) '("later"))
    (benedict-session-follow-up session "last")
    (should (equal (benedict-session-test--queue session)
                   '((follow-up "later") (follow-up "last"))))
    (should (equal (benedict-session-test--ids session)
                   (benedict-session-test--ids session)))
    (should (cl-every #'identity (benedict-session-test--ids session)))))

(ert-deftest benedict-session-queue-direct-pop-keeps-survivor-id ()
  "Popping a queue slot directly retires that item's id, even for shared content."
  (dolist (kind '(steer follow-up))
    (let ((same (copy-sequence "same")))
      (let ((session (benedict-session-test--queued (list kind same) (list kind same))))
        (pcase-let ((`(,first ,second) (benedict-session-test--ids session)))
          (if (eq kind 'steer)
              (pop (benedict-session-steer-queue session))
            (pop (benedict-session-follow-up-queue session)))
          (should (equal (benedict-session-test--ids session) (list second)))
          (should (equal (benedict-session-queue-apply
                          session `((:op drop :id ,first)))
                         (list :applied 0 :skipped-drained (list first))))
          (should (equal (benedict-session-test--ids session) (list second))))))))

(ert-deftest benedict-session-queue-direct-pop-after-edit-keeps-survivor-id ()
  "Ids stay with their own items after an edit rebuilds the queues."
  (let ((same (copy-sequence "same")))
    (let ((session (benedict-session-test--queued
                    (list 'steer same) (list 'steer same) '(steer "other"))))
      (pcase-let ((`(,_ ,second ,third) (benedict-session-test--ids session)))
        (benedict-session-queue-apply session `((:op drop :id ,third)))
        (pop (benedict-session-steer-queue session))
        (should (equal (benedict-session-test--ids session) (list second)))))))

(ert-deftest benedict-session-queue-apply-updates-moves-and-drops ()
  "Edits replace content in place, move items between kinds, and drop them."
  (let ((session (benedict-session-test--queued
                  '(steer "a") '(steer "b") '(steer "c") '(follow-up "d"))))
    (pcase-let ((`(,a ,b ,c ,d) (benedict-session-test--ids session)))
      (should (equal (benedict-session-queue-apply
                      session
                      `((:op update :id ,b :content "B")
                        (:op update :id ,a :content "A" :kind follow-up)
                        (:op update :id ,d :content "D" :kind follow-up)
                        (:op drop :id ,c)))
                     '(:applied 4 :skipped-drained nil)))
      (should (equal (benedict-session-test--queue session)
                     '((steer "B") (follow-up "D") (follow-up "A"))))
      (should (equal (benedict-session-test--ids session) (list b d a)))
      (should (equal (benedict-session-steer-queue session) '("B")))
      (should (equal (benedict-session-follow-up-queue session) '("D" "A")))
      (benedict-session-queue-apply
       session `((:op update :id ,a :content "A" :kind steer)))
      (should (equal (benedict-session-test--ids session) (list b a d))))))

(ert-deftest benedict-session-queue-apply-joins ()
  "A join keeps the first survivor's id and place unless a kind moves it."
  (let ((session (benedict-session-test--queued
                  '(steer "a") '(steer "b") '(steer "c") '(steer "d")
                  '(follow-up "e") '(follow-up "f"))))
    (pcase-let ((`(,a ,b ,c ,d ,e ,f) (benedict-session-test--ids session)))
      (should (equal (benedict-session-queue-apply
                      session `((:op join :ids (,b ,c) :content "bc")))
                     '(:applied 1 :skipped-drained nil)))
      (should (equal (benedict-session-test--ids session) (list a b d e f)))
      (should (equal (benedict-session-queue-apply
                      session `((:op join :ids ("gone" ,d ,e) :content "de")))
                     '(:applied 1 :skipped-drained ("gone"))))
      (should (equal (benedict-session-test--queue session)
                     '((steer "a") (steer "bc") (steer "de") (follow-up "f"))))
      (should (equal (benedict-session-test--ids session) (list a b d f)))
      (benedict-session-queue-apply
       session `((:op join :ids (,a ,b) :content "abc" :kind follow-up)))
      (should (equal (benedict-session-test--queue session)
                     '((steer "de") (follow-up "f") (follow-up "abc"))))
      (should (equal (benedict-session-test--ids session) (list d f a))))))

(ert-deftest benedict-session-queue-apply-skips-missing-items ()
  "Edits naming items no longer queued report them and insert nothing."
  (let ((session (benedict-session-test--queued '(steer "a"))))
    (let ((a (car (benedict-session-test--ids session))))
      (should (equal (benedict-session-queue-apply
                      session
                      `((:op drop :id ,a)
                        (:op update :id ,a :content "again" :kind follow-up)
                        (:op drop :id "x")
                        (:op join :ids ("y" "z") :content "yz" :kind steer)))
                     (list :applied 1 :skipped-drained (list a "x" "y" "z"))))
      (should-not (benedict-session-queued-p session))
      (should-not (benedict-session-queue-list session)))))

(ert-deftest benedict-session-queue-apply-rejects-invalid-edits ()
  "An unknown op or kind signals and leaves the whole batch unapplied."
  (let* ((session (benedict-session-test--queued '(steer "a")))
         (a (car (benedict-session-test--ids session))))
    (dolist (bad `((:op explode :id ,a)
                   (:id ,a :content "x")
                   (:op update :id ,a :content "x" :kind later)
                   (:op update :id "gone" :content "x" :kind later)
                   (:op join :ids (,a) :content "x" :kind later)
                   (:op update :content "missing")
                   (:op drop)
                   (:op drop :id nil)
                   (:op drop :id "")
                   (:op update :id 7 :content "x")
                   (:op join :content "x")
                   (:op join :ids nil :content "x")
                   (:op join :ids ,a :content "x")
                   (:op join :ids (,a . "x") :content "x")
                   (:op join :ids (,a "") :content "x")
                   (:op join :ids (,a nil) :content "x")))
      (should-error (benedict-session-queue-apply
                     session (list (list :op 'drop :id a) bad))
                    :type 'wrong-type-argument)
      (should (equal (benedict-session-test--queue session) '((steer "a")))))))

(ert-deftest benedict-session-queue-change-hook ()
  "Observers hear once per enqueue and once per batch that changed the queue."
  (benedict-test-with-clean-registries
    (let ((session (benedict-session-create)) seen)
      (add-hook 'benedict-queue-change-functions
                (lambda (current)
                  (push (if (and (eq current session)
                                 (eq benedict-current-session session))
                            (benedict-session-test--queue current)
                          'wrong-session)
                        seen)
                  'ignored))
      (should (equal "a" (benedict-session-steer session "a")))
      (benedict-session-follow-up session "b")
      (benedict-session-follow-up session "c")
      (should (equal (reverse seen)
                     '(((steer "a"))
                       ((steer "a") (follow-up "b"))
                       ((steer "a") (follow-up "b") (follow-up "c")))))
      (pcase-let ((`(,a ,b ,c) (benedict-session-test--ids session)))
        (dolist (edits `(((:op update :id ,a :content "A"))
                         ((:op update :id ,a :content "A" :kind follow-up))
                         ((:op join :ids (,b ,c) :content "bc"))
                         ((:op update :id ,b :content "BC") (:op drop :id ,a))))
          (setq seen nil)
          (benedict-session-queue-apply session edits)
          (should (equal seen (list (benedict-session-test--queue session)))))
        (setq seen nil)
        (benedict-session-queue-apply session nil)
        (benedict-session-queue-apply
         session `((:op drop :id ,a) (:op update :id ,b :content "BC")))
        (should-not seen)))))

(ert-deftest benedict-session-queue-change-hook-isolates-errors ()
  "A failing observer stops neither later observers nor the caller."
  (benedict-test-with-clean-registries
    (let ((session (benedict-session-create)) (heard 0) warnings)
      (add-hook 'benedict-queue-change-functions
                (lambda (_) (error "Observer failed")))
      (benedict-session-add-hook session 'benedict-queue-change-functions
                                 (lambda (_) (cl-incf heard)))
      (cl-letf (((symbol-function 'display-warning)
                 (lambda (_type message &rest _) (push message warnings))))
        (should (equal "a" (benedict-session-steer session "a")))
        (should (equal (benedict-session-queue-apply
                        session `((:op drop :id ,(car (benedict-session-test--ids session)))))
                       '(:applied 1 :skipped-drained nil))))
      (should (= heard 2))
      (should (= (length warnings) 2)))))

;;;; Properties

(ert-deftest benedict-session-terminal-hook-remains-last ()
  "Global and greatest-depth session hooks both precede the terminal hook."
  (let ((session (benedict-session-create)) calls
        (hook 'benedict-session-test--terminal-order-functions))
    (unwind-protect
        (progn
          (set-default hook
                       (list (lambda (_invocation _next) (push 'global calls))))
          (benedict-session-set-terminal-hook
           session hook
           (lambda (_invocation _next) (push 'terminal calls)))
          (benedict-session-add-hook
           session hook
           (lambda (_invocation _next) (push 'ordinary calls))
           most-positive-fixnum)
          (dolist (function (benedict-session-hook-functions session hook))
            (funcall function nil nil))
          (should (equal calls '(terminal ordinary global)))
          (should-error
           (benedict-session-set-terminal-hook session hook #'ignore)
           :type 'benedict-session-error))
      (makunbound hook))))

(ert-deftest benedict-session-properties-round-trip ()
  (benedict-test-with-clean-registries
    (let ((session (benedict-session-create)))
      (should (eq (benedict-session-get session :missing 'fallback) 'fallback))
      (benedict-session-put session :trusted t)
      (should (eq (benedict-session-get session :trusted) t))
      (benedict-session-put session :trusted nil)
      (should (null (benedict-session-get session :trusted 'fallback)))
      ;; A nil session is the case a global hook hits outside any run.
      (should (eq (benedict-session-get nil :trusted 'fallback) 'fallback)))))

(ert-deftest benedict-session-title-set-update-and-clear ()
  "Titles are trimmed, replaceable, and cleared by nil or blank input."
  (benedict-test-with-clean-registries
    (let ((session (benedict-session-create)))
      (should-not (benedict-session-title session))
      (should (equal "First title" (benedict-session-set-title session "  First title\n")))
      (should (equal "First title" (benedict-session-title session)))
      (should (equal "First title" (benedict-session-get session :benedict-title)))
      (benedict-session-set-title session "Second title")
      (should (equal "Second title" (benedict-session-title session)))
      (dolist (blank '("" "  \t\n" nil))
        (benedict-session-set-title session "Again")
        (should-not (benedict-session-set-title session blank))
        (should-not (benedict-session-title session))))))

(ert-deftest benedict-session-title-rejects-non-strings ()
  "An invalid title signals and leaves the session untouched."
  (benedict-test-with-clean-registries
    (let ((session (benedict-session-create)))
      (benedict-session-set-title session "Kept")
      (let ((head (benedict-session-head session)))
        (dolist (invalid '(42 title (\"list\")))
          (should-error (benedict-session-set-title session invalid)
                        :type 'wrong-type-argument))
        (should (equal "Kept" (benedict-session-title session)))
        (should (equal head (benedict-session-head session)))))))

(ert-deftest benedict-session-title-is-announced-as-a-non-context-note ()
  "Each title change reaches entry observers as a note outside model context."
  (benedict-test-with-clean-registries
    (let ((session (benedict-session-create)) announced)
      (benedict-session-add-hook session 'benedict-entry-end-functions
                                 (lambda (_session entry) (push entry announced)))
      (benedict-session-set-title session " Recorded ")
      (benedict-session-set-title session nil)
      (should (= 2 (length announced)))
      (dolist (entry announced)
        (should (benedict-entry-note-p entry))
        (should-not (benedict-entry-context-p entry)))
      (should (equal '(:title "Recorded")
                     (benedict-entry-meta-get (cadr announced) :benedict-session-title)))
      (should (equal '(:title nil)
                     (benedict-entry-meta-get (car announced) :benedict-session-title))))))

(ert-deftest benedict-session-title-survives-failed-announcement ()
  "A title that could not be appended does not replace the current one."
  (benedict-test-with-clean-registries
    (let ((session (benedict-session-create)))
      (benedict-session-set-title session "Kept")
      (benedict-session-add-hook session 'benedict-entry-start-functions
                                 (lambda (&rest _) (error "refused")))
      (should-error (benedict-session-set-title session "Lost"))
      (should (equal "Kept" (benedict-session-title session))))))

(ert-deftest benedict-session-title-is-recovered-from-the-transcript ()
  "A session adopting a transcript reports the latest title on its path."
  (benedict-test-with-clean-registries
    (let* ((session (benedict-session-create))
           (adopt (lambda () (benedict-session-create
                              :transcript (benedict-session-transcript session)))))
      (benedict-session-set-title session "Old")
      (let ((old (benedict-session-head session)))
        (benedict-session-set-title session "New")
        (benedict-session-note session "unrelated")
        (should (equal "New" (benedict-session-title (funcall adopt))))
        (benedict-session-set-title session nil)
        (should-not (benedict-session-title (funcall adopt)))
        (benedict-session-fork session old)
        (should (equal "Old" (benedict-session-title (funcall adopt))))))))

(ert-deftest benedict-session-title-property-takes-precedence ()
  "A present title property wins over history, even when explicitly nil."
  (benedict-test-with-clean-registries
    (let ((session (benedict-session-create)))
      (benedict-session-set-title session "Recorded")
      (benedict-session-put session :benedict-title nil)
      (should-not (benedict-session-title session)))))

(ert-deftest benedict-session-title-survives-store-resume ()
  "Set and cleared titles persist across closing and resuming a stored session."
  (benedict-test-with-clean-registries
    (benedict-test-with-store-dir directory
      (let* ((session (benedict-store-new-session :directory directory))
             (id (benedict-session-id session))
             (resume (lambda ()
                       (benedict-store-close-session session)
                       (setq session (benedict-store-resume-session id :directory directory)))))
        (benedict-session-set-title session "Durable")
        (funcall resume)
        (should (equal "Durable" (benedict-session-title session)))
        (benedict-session-set-title session nil)
        (funcall resume)
        (should-not (benedict-session-title session))
        (benedict-store-close-session session)))))

(ert-deftest benedict-session-title-survives-resume-after-compaction ()
  "The latest title is restored even when compaction moved it off the path."
  (benedict-test-with-clean-registries
    (benedict-test-with-store-dir directory
      (let* ((session (benedict-store-new-session :directory directory))
             (id (benedict-session-id session))
             (compact-and-resume
              (lambda ()
                (let ((store (benedict-store-for-session session))
                      (head (benedict-session-head session)))
                  (benedict-store-publish-summary
                   store (copy-tree (benedict-store-cursor store)) head (list head) nil nil
                   (benedict-entry-create :role 'note :content "summary")))
                (benedict-store-close-session session)
                (setq session (benedict-store-resume-session id :directory directory)))))
        (benedict-session-set-title session "Before compaction")
        (funcall compact-and-resume)
        (should (equal "Before compaction" (benedict-session-title session)))
        (benedict-session-set-title session "Kept on path")
        (benedict-session-set-title session nil)
        (funcall compact-and-resume)
        (should-not (benedict-session-title session))
        (benedict-store-close-session session)))))

(ert-deftest benedict-session-title-survives-live-compaction-after-resume ()
  "Compacting a resumed session keeps the title it recovered."
  (require 'benedict-compact)
  (benedict-test-with-clean-registries
    (benedict-test-with-manual-defer
      (benedict-test-with-store-dir directory
        (let* ((model (benedict-provider-fake-model
                       (benedict-provider-fake-script '(((:text "summary"))))
                       :context-window 100000))
               (benedict-compact-preserve-entries 1)
               (session (benedict-store-new-session :directory directory :model model))
               (id (benedict-session-id session))
               status)
          (benedict-session-set-title session "Recovered")
          (dolist (text '("old conversation" "recent conversation"))
            (benedict-store-append
             (benedict-store-for-session session)
             (benedict-session-append session (benedict-test-entry 'user text))))
          (benedict-store-close-session session)
          (setq session (benedict-store-resume-session
                         id :directory directory :model model
                         :setup #'benedict-compact-attach))
          (should (equal "Recovered" (benedict-session-title session)))
          (benedict-compact-start session (lambda (value) (setq status value)))
          (benedict-test-drain)
          (should (eq 'success (car status)))
          (should-not (benedict-session-history-title (benedict-session-path session)))
          (should (equal "Recovered" (benedict-session-title session)))
          (benedict-store-close-session session))))))

;;;; Usage

(defun benedict-session-test--usage-entry (usage &optional role)
  "Return an unappended ROLE entry, assistant by default, reporting USAGE."
  (benedict-test-entry (or role 'assistant) "reply" :usage usage))

(defun benedict-session-test--usage-session (model &rest usages)
  "Return a bare session on MODEL with one assistant entry per USAGES element."
  (let ((session (benedict-session-create :model model)))
    (dolist (usage usages session)
      (benedict-session-append session (benedict-session-test--usage-entry usage)))))

(defun benedict-session-test--pick (usage &rest keys)
  "Return the values of KEYS in USAGE, requiring that each key is present."
  (mapcar (lambda (key)
            (should (plist-member usage key))
            (plist-get usage key))
          keys))

(ert-deftest benedict-session-usage-reports-occupancy-totals-and-cost ()
  "A bare session reports its latest usage, totals, ratio, and cost."
  (let* ((model (benedict-model-create
                 :id "m" :context-window 1000000
                 :cost '(:input 2 :output 10 :cache-read 0.5 :cache-write 4)))
         (session (benedict-session-test--usage-session
                   model
                   '(:input 100000 :output 20000 :cache-read 300000 :cache-write 40000)
                   '(:input 200000 :output 100000 :cache-read 150000 :cache-write 50000))))
    (benedict-session-append session (benedict-test-entry 'assistant "unmeasured"))
    (benedict-session-append
     session (benedict-session-test--usage-entry '(:input 7 :output 7) 'user))
    (let ((usage (benedict-session-usage session)))
      (should (equal (benedict-session-test--pick
                      usage :used :window :ratio :input :cache-read :cache-write
                      :output :extras :total-input :total-output :total-cache-read
                      :total-cache-write)
                     '(500000 1000000 0.5 200000 150000 50000 100000 nil
                       300000 120000 450000 90000)))
      (should (floatp (plist-get usage :cost)))
      (should (< (abs (- (plist-get usage :cost) 2.385)) 1e-9)))))

(ert-deftest benedict-session-usage-without-provider-usage ()
  "Without usable usage, occupancy is nil and totals are zero."
  (let ((session (benedict-session-create
                  :model (benedict-model-create :id "m" :context-window 1000
                                                :cost '(:input 1)))))
    (should (equal (benedict-session-test--pick
                    (benedict-session-usage session)
                    :used :window :ratio :input :cache-read :cache-write :output
                    :extras :total-input :total-output :total-cache-read
                    :total-cache-write :cost)
                   '(nil 1000 nil nil nil nil nil nil 0 0 0 0 0.0)))))

(ert-deftest benedict-session-usage-accepts-subsets ()
  "Omitted token fields count as 0, and a lone total is a fallback."
  (let ((session (benedict-session-test--usage-session
                  nil '(:input 30 :output 10) '(:output 0))))
    (should (equal (benedict-session-test--pick
                    (benedict-session-usage session)
                    :used :input :cache-read :cache-write :output
                    :total-input :total-output :total-cache-read :total-cache-write)
                   '(0 0 0 0 0 30 10 0 0))))
  (dolist (key '(:total :total-tokens))
    (let ((session (benedict-session-test--usage-session nil (list key 250))))
      (should (equal (benedict-session-test--pick
                      (benedict-session-usage session)
                      :used :input :cache-read :cache-write :output)
                     '(250 0 0 0 0)))))
  (let ((session (benedict-session-test--usage-session
                  nil '(:input 5 :output 5 :total 99))))
    (should (= 10 (plist-get (benedict-session-usage session) :used)))))

(ert-deftest benedict-session-usage-preserves-extras ()
  "Provider-specific keys of the latest usage survive under `:extras'."
  (let* ((latest (list :input 10 :reasoning 4 :output 6 :tier "flex"))
         (session (benedict-session-test--usage-session
                   nil '(:input 1 :stale t) latest))
         (usage (benedict-session-usage session)))
    (should (= 16 (plist-get usage :used)))
    (should (equal (plist-get usage :extras) '(:reasoning 4 :tier "flex")))
    (plist-put (plist-get usage :extras) :reasoning 0)
    (should (equal latest '(:input 10 :reasoning 4 :output 6 :tier "flex")))))

(ert-deftest benedict-session-usage-tolerates-malformed-usage ()
  "Malformed usage is skipped and invalid fields count as absent."
  (let ((circular (list :input 5)))
    (setcdr (last circular) circular)
    (dolist (bad (list nil 42 "usage" 'usage [1 2] (make-hash-table)
                       '(:input) '(:input 5 :output) '(:input . 5) '(:input 5 . 6)
                       '((:input . 5)) '(1 2) circular
                       '(:input nil :output nil) '(:input "5" :output -1)
                       '(:input 1.5 :cache-read (3)) '(:other 9) '(:total "many")))
      (let ((session (benedict-session-test--usage-session nil bad)))
        (should (equal (benedict-session-test--pick
                        (benedict-session-usage session)
                        :used :input :extras :total-input :total-output)
                       '(nil nil nil 0 0)))
        (let ((session (benedict-session-test--usage-session nil '(:input 8) bad)))
          (should (equal (benedict-session-test--pick
                          (benedict-session-usage session) :used :total-input)
                         '(8 8)))))))
  (let ((session (benedict-session-test--usage-session
                  nil '(:input 20 :output "x" :cache-read -4 :cache-write nil))))
    (should (equal (benedict-session-test--pick
                    (benedict-session-usage session)
                    :used :input :output :cache-read :cache-write
                    :total-input :total-output :total-cache-read)
                   '(20 20 0 0 0 20 0 0)))))

(ert-deftest benedict-session-usage-tolerates-incomplete-models ()
  "Unknown windows and rates yield nil; partial rates price what they cover."
  (let* ((session (benedict-session-test--usage-session
                   nil '(:input 500000 :output 1000000 :cache-read 1000000)))
         (pick (lambda () (benedict-session-test--pick
                           (benedict-session-usage session) :used :window :ratio :cost))))
    (should (equal (funcall pick) '(2500000 nil nil nil)))
    (dolist (window '(nil 0 -5 "1000" 1000.0))
      (setf (benedict-session-model session)
            (benedict-model-create :id "m" :context-window window))
      (should (equal (funcall pick) '(2500000 nil nil nil))))
    (dolist (cost '(nil 3 "free" (:input) (:input . 2) (:input nil) (:input "2")
                    (:input -1) (:input 0.0e+NaN) (:other 5)))
      (setf (benedict-session-model session) (benedict-model-create :id "m" :cost cost))
      (should (equal (funcall pick) '(2500000 nil nil nil))))
    (setf (benedict-session-model session)
          (benedict-model-create :id "m" :cost '(:input 3 :output nil :cache-read "x")))
    (should (equal (plist-get (benedict-session-usage session) :cost) 1.5))
    (setf (benedict-model-cost (benedict-session-model session)) '(:input 0.0))
    (should (equal (plist-get (benedict-session-usage session) :cost) 0.0))))

(ert-deftest benedict-session-usage-separates-context-from-history ()
  "Occupancy reads CONTEXT-ENTRIES; totals and cost read HISTORY-ENTRIES."
  (let* ((model (benedict-model-create :id "m" :context-window 1000000
                                       :cost '(:input 10)))
         (session (benedict-session-test--usage-session model '(:input 100000)))
         (context (list (benedict-session-test--usage-entry '(:input 200000))))
         (history (list (benedict-session-test--usage-entry '(:input 300000))
                        (benedict-session-test--usage-entry '(:input 400000)))))
    (should (equal (benedict-session-test--pick
                    (benedict-session-usage session context history)
                    :used :ratio :total-input :cost)
                   '(200000 0.2 700000 7.0)))
    (should (equal (benedict-session-test--pick
                    (benedict-session-usage session context) :used :total-input)
                   '(200000 100000)))
    (should (equal (benedict-session-test--pick
                    (benedict-session-usage session context nil) :used :total-input)
                   '(200000 100000)))
    ;; An explicitly empty context, as right after compaction, stays empty.
    (should (equal (benedict-session-test--pick
                    (benedict-session-usage session nil history)
                    :used :ratio :input :total-input)
                   '(nil nil nil 700000)))))

;;;; Helpers

(defun benedict-session-test--results (session)
  "Return the content of each tool-result entry on SESSION's path."
  (mapcar (lambda (entry) (plist-get (car (benedict-entry-content entry)) :content))
          (seq-filter #'benedict-entry-tool-result-p
                      (benedict-session-path session))))

(provide 'benedict-session-test)

;;; benedict-session-test.el ends here
