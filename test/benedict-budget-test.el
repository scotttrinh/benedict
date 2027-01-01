;;; benedict-budget-test.el --- Tool turn budget end-to-end  -*- lexical-binding: t; -*-

;;; Code:
(require 'ert)
(require 'test-helper)
(require 'benedict-distro)

(defconst benedict-budget-test--distro-tools
  (mapcar #'benedict-tool-get benedict-distro-coding-tools)
  "Distro tools captured before registry isolation.")

(defun benedict-budget-test--configure (session)
  "Configure SESSION with the budget test tool."
  (mapc #'benedict-tool-register benedict-budget-test--distro-tools)
  (benedict-distro-coding session)
  (setf (benedict-session-tool-selection session)
        (and (benedict-tool-get 'budget-test-tool) '(budget-test-tool))))

(ert-deftest benedict-budget-distro-stops-and-new-input-continues ()
  "A distro session stops before the next request and accepts new input."
  (benedict-test-with-clean-registries
    (benedict-test-with-store-dir store-dir
      (benedict-test-with-manual-defer
        (let* ((root (make-temp-file "benedict-budget-" t))
               (benedict-budget-tool-turn-limit 2)
               (script (benedict-provider-fake-script
                        '(((:tool-call budget-test-tool nil))
                          ((:tool-call budget-test-tool nil))
                          ((:text "continued")))))
               (model (benedict-provider-fake-model script :id "budget-test"))
               stored-session)
          (unwind-protect
              (progn
                (benedict-deftool budget-test-tool :parameters nil :sync t
                  :handler (lambda (_) (benedict-tool-result :content "ok")))

                (setq stored-session (benedict-distro-new-session
                                 :directory root :model model :configure #'benedict-budget-test--configure))
                (let* ((session stored-session)
                       (collect (benedict-headless-run session "go")))
                  (benedict-test-drain)
                  (should (= 2 (length (benedict-provider-fake-requests script))))
                  (should (string-match-p "tool.*limit" (benedict-session-stop-reason session)))
                  (should (string-match-p "[Ss]ubmit" (funcall collect)))
                  (benedict-session-submit session nil)
                  (benedict-test-drain)
                  (should (= 2 (length (benedict-provider-fake-requests script))))
                  (should (eq 'benedict-budget-exhausted
                              (car (benedict-session-last-error session))))
                  (should-not (benedict-retry-pending-p session))
                  (benedict-session-submit session "continue")
                  (benedict-test-drain)
                  (should (= 3 (length (benedict-provider-fake-requests script))))
                  (should-not (benedict-session-stop-reason session))))
            (when stored-session (benedict-store-close-session stored-session))
            (benedict-headless-uninstall)
            (delete-directory root t)))))))

(ert-deftest benedict-budget-delivered-steering-resets-without-stale-stop ()
  "Steering delivered at the limit gets a fresh budget and no stale reason."
  (dolist (method '(steer follow-up))
    (benedict-test-with-clean-registries
      (benedict-test-with-store-dir store-dir
        (benedict-test-with-manual-defer
          (let* ((root (make-temp-file "benedict-budget-steer-" t))
                 (benedict-budget-tool-turn-limit 1)
                 (script (benedict-provider-fake-script
                          '(((:tool-call budget-test-tool nil)) ((:text "ok")))))
                 (model (benedict-provider-fake-model script :id "budget-steer"))
                 stored-session)
            (unwind-protect
                (progn
                  (benedict-deftool budget-test-tool :parameters nil :sync t
                    :handler (lambda (_) (benedict-tool-result :content "ok")))

                  (setq stored-session (benedict-distro-new-session
                                   :directory root :model model :configure #'benedict-budget-test--configure))
                  (let* ((session stored-session)
                         (collect (benedict-headless-run session "go")))
                    (pcase method
                      ('steer (benedict-session-steer session "steering"))
                      ('follow-up (benedict-session-follow-up session "follow-up")))
                    (benedict-test-drain)
                    (should (= 2 (length (benedict-provider-fake-requests script))))
                    (should-not (benedict-session-stop-reason session))
                    (should-not (string-match-p "tool turn limit" (funcall collect)))
                    (should (= 0 (benedict-budget-tool-turn-count session)))))
              (when stored-session (benedict-store-close-session stored-session))
              (benedict-headless-uninstall)
              (delete-directory root t))))))))

(ert-deftest benedict-budget-resume-keeps-transcript-budget ()
  "Closing and resuming a distro session does not replenish its budget."
  (benedict-test-with-clean-registries
    (benedict-test-with-store-dir store-dir
      (benedict-test-with-manual-defer
        (let* ((root (make-temp-file "benedict-budget-resume-" t))
               (benedict-budget-tool-turn-limit 1)
               (script (benedict-provider-fake-script
                        '(((:tool-call budget-test-tool nil)) ((:text "continued")))))
               (model (benedict-provider-fake-model script :id "budget-resume"))
               stored-session)
          (unwind-protect
              (progn
                (benedict-deftool budget-test-tool :parameters nil :sync t
                  :handler (lambda (_) (benedict-tool-result :content "ok")))

                (setq stored-session (benedict-distro-new-session
                                 :directory root :model model :configure #'benedict-budget-test--configure))
                (let* ((session stored-session)
                       (id (benedict-session-id session)))
                  (benedict-session-submit session "go")
                  (benedict-test-drain)
                  (should (= 1 (length (benedict-provider-fake-requests script))))
                  (benedict-store-close-session stored-session)
                  (setq stored-session (benedict-distro-resume-session id :model model :configure #'benedict-budget-test--configure))
                  (setq session stored-session)
                  (benedict-session-submit session nil)
                  (benedict-test-drain)
                  (should (= 1 (length (benedict-provider-fake-requests script))))
                  (should (eq 'benedict-budget-exhausted (car (benedict-session-last-error session))))
                  (benedict-session-submit session "continue")
                  (benedict-test-drain)
                  (should (= 2 (length (benedict-provider-fake-requests script))))))
            (when stored-session (benedict-store-close-session stored-session))
            (delete-directory root t)))))))

(ert-deftest benedict-budget-rejects-invalid-limits ()
  "Invalid setup retires its writer; live reuse does not reconfigure a session."
  (benedict-test-with-clean-registries
    (benedict-test-with-store-dir store-dir
      (let* ((root (make-temp-file "benedict-budget-invalid-" t))
             (model (benedict-provider-fake-model
                     (benedict-provider-fake-script nil) :id "budget-invalid"))
             stored-session)
        (unwind-protect
            (progn

              (dolist (limit '(nil 0 -1 1.5 "2"))
                (let ((benedict-budget-tool-turn-limit limit))
                  (should-error (benedict-distro-new-session
                                 :directory root :model model :configure #'benedict-budget-test--configure)
                                :type 'benedict-error)
                  (should (= 0 (hash-table-count benedict-store--live)))))
              (setq stored-session (benedict-distro-new-session
                               :directory root :model model :configure #'benedict-budget-test--configure))
              (let* ((session stored-session)
                     (id (benedict-session-id session))
                     (head (benedict-session-head session))
                     (files (directory-files-recursively store-dir ".")))
                (dolist (limit '(nil 0 -1 1.5 "2"))
                  (let ((benedict-budget-tool-turn-limit limit))
                    (should (eq session (benedict-distro-resume-session
                                         id :model model :configure #'benedict-budget-test--configure)))
                    (should (equal head (benedict-session-head session)))
                    (should (equal files (directory-files-recursively store-dir ".")))))
                (should (eq stored-session (benedict-distro-resume-session id :model model :configure #'benedict-budget-test--configure)))))
          (when stored-session (benedict-store-close-session stored-session))
          (delete-directory root t))))))

(ert-deftest benedict-budget-built-in-invalid-limits-preserve-store ()
  "Built-in configurations reject invalid limits before new or resumed writes."
  (benedict-test-with-clean-registries
    (benedict-test-with-store-dir store-dir
      (let* ((root (make-temp-file "benedict-budget-built-in-" t))
             (model (benedict-test-model)) session)
        (unwind-protect
            (progn
              (mapc #'benedict-tool-register benedict-budget-test--distro-tools)
              (setq session (benedict-distro-new-session :directory root :model model))
              (let ((id (benedict-session-id session)))
                (benedict-store-close-session session)
                (setq session nil)
                (dolist (configure '(coding coding-with-eval))
                  (let ((before (mapcar (lambda (file)
                                          (cons file (with-temp-buffer
                                                       (insert-file-contents-literally file)
                                                       (buffer-string))))
                                        (directory-files-recursively store-dir ".")))
                        (benedict-budget-tool-turn-limit 0))
                    (should-error (benedict-distro-new-session
                                   :directory root :model model :configure configure)
                                  :type 'benedict-error)
                    (should-error (benedict-distro-resume-session
                                   id :model model :configure configure)
                                  :type 'benedict-error)
                    (should (equal before
                                   (mapcar (lambda (file)
                                             (cons file (with-temp-buffer
                                                          (insert-file-contents-literally file)
                                                          (buffer-string))))
                                           (directory-files-recursively store-dir "."))))))))
          (when session (benedict-store-close-session session))
          (delete-directory root t))))))

(ert-deftest benedict-budget-invalid-default-does-not-block-custom-configuration ()
  "A configuration without budget works despite an invalid default limit."
  (benedict-test-with-clean-registries
    (benedict-test-with-store-dir store-dir
      (let* ((root (make-temp-file "benedict-budget-custom-" t))
             (model (benedict-test-model))
             (benedict-budget-tool-turn-limit 0)
             (configure (lambda (_session) nil))
             session)
        (unwind-protect
            (progn
              (setq session (benedict-distro-new-session
                             :directory root :model model :configure configure))
              (let ((id (benedict-session-id session)))
                (benedict-store-close-session session)
                (setq session (benedict-distro-resume-session
                               id :model model :configure configure))
                (should (benedict-store-for-session session))))
          (when session (benedict-store-close-session session))
          (delete-directory root t))))))

(ert-deftest benedict-budget-counts-turns-not-tool-calls ()
  "Several calls in one turn consume one unit, for small configured limits."
  (dolist (limit '(1 2 3))
    (benedict-test-with-clean-registries
      (benedict-test-with-manual-defer
        (let* ((benedict-budget-tool-turn-limit limit)
               (turn '((:tool-call budget-test-tool nil :id "a")
                       (:tool-call budget-test-tool nil :id "b")))
               (session (benedict-test-session
                         (append (make-list limit turn) '(((:text "unexpected"))))
                         :tools nil)))
          (benedict-deftool budget-test-tool :parameters nil :sync t
            :handler (lambda (_) (benedict-tool-result :content "ok")))
          (setf (benedict-session-tool-selection session) '(budget-test-tool))
          (benedict-budget-attach session)
          (benedict-session-submit session "go")
          (benedict-test-drain)
          (let ((script (benedict-provider-fake-script-of (benedict-session-model session))))
            (should (= limit (length (benedict-provider-fake-requests script)))))
          (should (= limit (benedict-budget-tool-turn-count session)))
          (should (string-match-p "tool turn limit" (benedict-session-stop-reason session))))))))

(ert-deftest benedict-budget-automatic-retry-does-not-reset ()
  "A retry between tool turns does not grant another budget."
  (benedict-test-with-clean-registries
    (benedict-test-with-store-dir store-dir
      (benedict-test-with-manual-defer
        (let* ((root (make-temp-file "benedict-budget-retry-" t))
               (benedict-budget-tool-turn-limit 2)
               (benedict-retry-policy-function (lambda (&rest _) 1))
               (script (benedict-provider-fake-script
                        '(((:tool-call budget-test-tool nil))
                          ((:error :reason error :message "transient"))
                          ((:tool-call budget-test-tool nil))
                          ((:text "unexpected")))))
               (model (benedict-provider-fake-model script :id "budget-retry"))
               timers stored-session)
          (cl-letf (((symbol-function 'run-at-time)
                     (lambda (_delay _repeat callback &rest _args)
                       (let ((timer (list callback))) (push timer timers) timer)))
                    ((symbol-function 'cancel-timer) (lambda (_timer) nil)))
            (unwind-protect
                (progn
                  (benedict-deftool budget-test-tool :parameters nil :sync t
                    :handler (lambda (_) (benedict-tool-result :content "ok")))

                  (setq stored-session (benedict-distro-new-session
                                   :directory root :model model :configure #'benedict-budget-test--configure))
                  (let ((session stored-session))
                    (benedict-session-submit session "go")
                    (benedict-test-drain)
                    (should (benedict-retry-pending-p session))
                    (funcall (caar timers))
                    (benedict-test-drain)
                    (should (= 3 (length (benedict-provider-fake-requests script))))
                    (should (= 2 (benedict-budget-tool-turn-count session)))
                    (should (string-match-p "tool turn limit" (benedict-session-stop-reason session)))
                    (should-not (benedict-retry-pending-p session))))
              (when stored-session (benedict-store-close-session stored-session))
              (delete-directory root t))))))))

(ert-deftest benedict-budget-context-checks-final-prepared-request ()
  "Late preparation is included before the first provider call."
  (benedict-test-with-clean-registries
    (benedict-test-with-manual-defer
      (let* ((benedict-budget-context-fallback-window 500)
             (benedict-budget-output-reserve 10)
             (session (benedict-test-session '(((:text "unexpected"))) :tools nil))
             (script (benedict-provider-fake-script-of (benedict-session-model session))))
        (setf (benedict-model-context-window (benedict-session-model session)) nil)
        (benedict-budget-attach session)
        (benedict-session-add-hook
         session 'benedict-request-prepare-functions
         (lambda (request next _fail)
           (funcall next (plist-put request :system-prompt (make-string 4000 ?x)))
           nil))
        (let ((collect (benedict-headless-run session "go")))
          (benedict-test-drain)
          (should-not (benedict-provider-fake-requests script))
          (should (eq 'benedict-budget-context-exhausted
                      (car (benedict-session-last-error session))))
          (should (string-match-p "unknown" (funcall collect)))
          (should (string-match-p "fresh session" (funcall collect)))
          (should-not (benedict-retry-pending-p session)))
        (benedict-headless-uninstall)))))

(ert-deftest benedict-budget-context-checks-late-model-rewrite ()
  "The window comes from the prepared model, not the session's prior model."
  (benedict-test-with-clean-registries
    (benedict-test-with-manual-defer
      (let* ((benedict-budget-output-reserve 10)
             (session (benedict-test-session '(((:text "unexpected"))) :tools nil))
             (script (benedict-provider-fake-script-of (benedict-session-model session)))
             (small (benedict-provider-fake-model script :id "late-small" :context-window 100)))
        (benedict-budget-attach session)
        (benedict-session-add-hook
         session 'benedict-request-prepare-functions
         (lambda (request next _fail)
           (funcall next (plist-put request :model small)) nil))
        (benedict-session-submit session (make-string 800 ?x))
        (benedict-test-drain)
        (should-not (benedict-provider-fake-requests script))
        (should (eq 'benedict-budget-context-exhausted
                    (car (benedict-session-last-error session))))))))

(ert-deftest benedict-budget-context-estimate-components-and-thresholds ()
  "Prompt, tool schemas and retained entries increase estimates monotonically."
  (let* ((benedict-budget-output-reserve 10)
         (model (benedict-provider-fake-model (benedict-provider-fake-script nil)
                                              :context-window 10000))
         (tool (benedict-tool-create :id 'budget-schema :description (make-string 100 ?d)
                                     :parameters '((value :type string :description "schema words"))
                                     :handler (lambda (_) nil) :sync t))
         (base (list :model model :system-prompt "" :tools nil :entries nil))
         (estimate (lambda (request) (plist-get (benedict-budget-estimate request) :input)))
         (baseline (funcall estimate base)))
    (should (> (funcall estimate (plist-put (copy-sequence base) :system-prompt "hello")) baseline))
    (should (> (funcall estimate (plist-put (copy-sequence base) :tools (list tool))) baseline))
    (let* ((large-capture (make-string 50000 ?h))
           (other (benedict-tool-create
                   :id 'budget-schema :description (make-string 100 ?d)
                   :parameters '((value :type string :description "schema words"))
                   :handler (lambda (_) large-capture) :sync t)))
      (should (= (funcall estimate (plist-put (copy-sequence base) :tools (list tool)))
                 (funcall estimate (plist-put (copy-sequence base) :tools (list other))))))
    (should (> (funcall estimate (plist-put (copy-sequence base) :entries
                                           (list (benedict-entry-create :role 'user :content "history"))))
               baseline))))

(ert-deftest benedict-budget-normal-requests-are-quiet ()
  "Normal requests retain estimates and actual usage without publishing estimates."
  (benedict-test-with-clean-registries
    (benedict-test-with-manual-defer
      (let* ((benedict-budget-output-reserve 10)
             (session (benedict-test-session
                       '(((:text "one") (:done :reason stop :usage (:input 12 :output 3)))
                         ((:text "two") (:done :reason stop :usage (:input 20 :output 4))))
                       :tools nil))
             (model (benedict-session-model session))
             (script (benedict-provider-fake-script-of model))
             dispatched)
        (setf (benedict-model-context-window model) 100000)
        (benedict-budget-attach session)
        (benedict-session-add-hook session 'benedict-request-execution-guard-functions
                                   (lambda (_session request)
                                     (setq dispatched (benedict-budget-estimate request))))
        (dolist (input '("first" "second"))
          (benedict-session-submit session input)
          (benedict-test-drain)
          (let ((estimate (benedict-budget-session-estimate session)))
            (should (equal estimate dispatched))
            (plist-put estimate :total -1)
            (should-not (= -1 (plist-get (benedict-budget-session-estimate session) :total)))))
        (should (= 2 (length (benedict-provider-fake-requests script))))
        (should (equal (benedict-test-entry-roles session) '(user assistant user assistant)))
        (dolist (request (benedict-provider-fake-requests script))
          (should-not (seq-some (lambda (entry) (eq (benedict-entry-role entry) 'note))
                                (plist-get request :entries))))
        (should (equal (benedict-entry-meta-get (car (last (benedict-session-path session))) :usage)
                       '(:input 20 :output 4)))))))

(ert-deftest benedict-budget-warning-transitions-and-exhaustion ()
  "Warn once above the threshold, re-arm below it and explain blocked requests."
  (benedict-test-with-clean-registries
    (benedict-test-with-manual-defer
      (let* ((benedict-budget-output-reserve 0)
             (benedict-budget-soft-ratio 0.7)
             (session (benedict-test-session
                       (make-list 7 '((:text "ok"))) :tools nil))
             (model (benedict-session-model session))
             (script (benedict-provider-fake-script-of model))
             (warnings (lambda ()
                         (seq-count (lambda (entry)
                                      (string-match-p "warning:" (benedict-entry-text entry)))
                                    (benedict-session-path session)))))
        (setf (benedict-model-context-window model) 10000)
        (benedict-budget-attach session)
        (dolist (case '((0 0) (8000 1) (8000 1) (0 1) (8000 2)))
          (setf (benedict-session-system-prompt session) (make-string (* 4 (car case)) ?p))
          (benedict-session-submit session "go")
          (benedict-test-drain)
          (should (= (cadr case) (funcall warnings))))
        (should (= 5 (length (benedict-provider-fake-requests script))))
        (dolist (request (benedict-provider-fake-requests script))
          (should-not (seq-some (lambda (entry) (eq (benedict-entry-role entry) 'note))
                                (plist-get request :entries))))
        (setf (benedict-model-context-window model) 1)
        (benedict-session-submit session "blocked")
        (benedict-test-drain)
        (should (= 5 (length (benedict-provider-fake-requests script))))
        (should (eq (car (benedict-session-last-error session))
                    'benedict-budget-context-exhausted))
        (should (> (plist-get (benedict-budget-session-estimate session) :total) 1))
        (should (seq-some (lambda (entry)
                            (string-match-p "context limit reached.*fresh session"
                                            (benedict-entry-text entry)))
                          (benedict-session-path session)))
        (setf (benedict-model-context-window model) 10000
              (benedict-session-system-prompt session) "")
        (benedict-session-submit session "below again")
        (benedict-test-drain)
        (should (= 6 (length (benedict-provider-fake-requests script))))
        (should (= 2 (funcall warnings)))
        (setf (benedict-session-system-prompt session) (make-string 32000 ?p))
        (benedict-session-submit session "above again")
        (benedict-test-drain)
        (should (= 7 (length (benedict-provider-fake-requests script))))
        (should (= 3 (funcall warnings)))))))

(ert-deftest benedict-budget-tool-stop-rearms-context-warning ()
  "A below-threshold request blocked by the tool limit re-arms the warning."
  (benedict-test-with-clean-registries
    (benedict-test-with-manual-defer
      (let* ((benedict-budget-output-reserve 0)
             (benedict-budget-soft-ratio 0.7)
             (benedict-budget-tool-turn-limit 1)
             (session (benedict-test-session
                       '(((:tool-call budget-rearm-tool nil)) ((:text "continued")))
                       :tools nil))
             (model (benedict-session-model session))
             (script (benedict-provider-fake-script-of model))
             (warnings (lambda ()
                         (seq-count (lambda (entry)
                                      (string-match-p "warning:" (benedict-entry-text entry)))
                                    (benedict-session-path session)))))
        (benedict-deftool budget-rearm-tool :parameters nil :sync t
          :handler (lambda (_) (benedict-tool-result :content "ok")))
        (setf (benedict-model-context-window model) 10000
              (benedict-session-system-prompt session) (make-string 32000 ?p)
              (benedict-session-tool-selection session) '(budget-rearm-tool))
        (benedict-budget-attach session)
        (benedict-session-submit session "go")
        (benedict-test-drain)
        (should (= 1 (length (benedict-provider-fake-requests script))))
        (should (= 1 (funcall warnings)))
        (should (>= (plist-get (benedict-budget-session-estimate session) :total) 7000))
        (should (string-match-p "tool turn limit" (benedict-session-stop-reason session)))
        (setf (benedict-session-system-prompt session) "")
        (benedict-session-submit session nil)
        (benedict-test-drain)
        (should (= 1 (length (benedict-provider-fake-requests script))))
        (should (eq 'benedict-budget-exhausted (car (benedict-session-last-error session))))
        (should (< (plist-get (benedict-budget-session-estimate session) :total) 7000))
        (should (= 1 (funcall warnings)))
        (setf (benedict-session-system-prompt session) (make-string 32000 ?p))
        (benedict-session-submit session "continue")
        (benedict-test-drain)
        (should (= 2 (length (benedict-provider-fake-requests script))))
        (should (>= (plist-get (benedict-budget-session-estimate session) :total) 7000))
        (should (= 2 (funcall warnings)))))))

(ert-deftest benedict-budget-context-soft-warning-and-print-settings ()
  "The warning is visible at 70%, and ambient printer limits cannot shrink estimates."
  (benedict-test-with-clean-registries
    (benedict-test-with-manual-defer
      (let* ((benedict-budget-output-reserve 10)
             (session (benedict-test-session '(((:text "ok"))) :tools nil))
             (model (benedict-session-model session))
             (request (list :model model :system-prompt (make-string 120 ?p)
                            :tools nil :entries nil))
             (normal (benedict-budget-estimate request)))
        (let ((print-length 1) (print-level 1))
          (should (equal normal (benedict-budget-estimate request))))
        (setf (benedict-session-system-prompt session) (make-string 800 ?p)
              (benedict-model-context-window model) 250)
        (benedict-budget-attach session)
        (let ((collect (benedict-headless-run session "go")))
          (benedict-test-drain)
          (should (= 1 (length (benedict-provider-fake-requests
                                (benedict-provider-fake-script-of model)))))
          (should (string-match-p "Context estimate:.*warning:.*fresh session" (funcall collect)))
          (should (string-match-p "benedict-chat-compact" (funcall collect)))
          (should (benedict-budget-session-estimate session)))
        (benedict-headless-uninstall)))))

(ert-deftest benedict-budget-context-boundaries ()
  "Warn at the soft boundary and block only above the hard boundary."
  (dolist (case '((below-soft nil nil) (soft t nil)
                  (hard t nil) (over-hard nil t)))
    (benedict-test-with-clean-registries
      (benedict-test-with-manual-defer
        (let* ((benedict-budget-output-reserve 0)
               (benedict-budget-soft-ratio 0.7)
               (session (benedict-test-session '(((:text "ok"))) :tools nil))
               (model (benedict-session-model session))
               (script (benedict-provider-fake-script-of model))
               (entry (benedict-entry-create :role 'user :content "go"))
               (estimate (benedict-budget-estimate
                          (list :model model :entries (list entry) :tools nil)))
               (total (plist-get estimate :total)))
          (setf (benedict-model-context-window model)
                (pcase (car case)
                  ('below-soft (* total 2))
                  ('soft (* total 2))
                  ('hard total)
                  ('over-hard (1- total))))
          (when (eq (car case) 'soft)
            (setq benedict-budget-soft-ratio 0.5))
          (benedict-budget-attach session)
          (let ((collect (benedict-headless-run session "go")))
            (benedict-test-drain)
            (should (eq (nth 1 case) (and (string-match-p "warning:" (funcall collect)) t)))
            (should (eq (nth 2 case) (null (benedict-provider-fake-requests script)))))
          (benedict-headless-uninstall))))))

(ert-deftest benedict-budget-context-steering-cannot-bypass-hard-limit ()
  "Queued steering is checked in the next request even though it resets tool turns."
  (dolist (method '(steer follow-up))
    (benedict-test-with-clean-registries
      (benedict-test-with-manual-defer
        (let* ((benedict-budget-output-reserve 10)
               (session (benedict-test-session '(((:tool-call budget-context-tool nil))
                                                ((:text "unexpected"))) :tools nil))
               (model (benedict-session-model session))
               (script (benedict-provider-fake-script-of model)))
          (benedict-deftool budget-context-tool :parameters nil :sync t
            :handler (lambda (_) (benedict-tool-result :content "ok")))
          (setf (benedict-model-context-window model) 500
                (benedict-session-tool-selection session) '(budget-context-tool))
          (benedict-budget-attach session)
          (benedict-session-submit session "go")
          (if (eq method 'steer)
              (benedict-session-steer session (make-string 4000 ?s))
            (benedict-session-follow-up session (make-string 4000 ?s)))
          (benedict-test-drain)
          (should (= 1 (length (benedict-provider-fake-requests script))))
          (should (eq 'benedict-budget-context-exhausted
                      (car (benedict-session-last-error session)))))))))

(ert-deftest benedict-budget-context-switch-and-custom-retry ()
  "A smaller switched model blocks dispatch and never schedules local retries."
  (benedict-test-with-clean-registries
    (benedict-test-with-manual-defer
      (let* ((benedict-budget-output-reserve 10)
             (benedict-retry-policy-function (lambda (&rest _) 1))
             (session (benedict-test-session '(((:text "ok")) ((:text "unexpected"))) :tools nil))
             (large (benedict-session-model session))
             (script (benedict-provider-fake-script-of large))
             (small (benedict-provider-fake-model script :id "small-window" :context-window 100)))
        (benedict-retry-install)
        (unwind-protect
            (progn
              (benedict-budget-attach session)
              (benedict-session-submit session (make-string 600 ?x))
              (benedict-test-drain)
              (should (= 1 (length (benedict-provider-fake-requests script))))
              (benedict-headless-switch-model session small)
              (benedict-session-submit session "continue")
              (benedict-test-drain)
              (should (= 1 (length (benedict-provider-fake-requests script))))
              (should (eq 'benedict-budget-context-exhausted
                          (car (benedict-session-last-error session))))
              (should-not (benedict-retry-pending-p session)))
          (benedict-retry-uninstall))))))

(ert-deftest benedict-budget-soft-threshold-accepts-ratio-or-tokens ()
  "Floats scale with the window; integers are fixed token counts."
  (dolist (case '((0.5 1000 500.0) (0.5 3000 1500.0) (1.0 1000 1000.0)
                  (1 1000 1) (120000 1000 120000) (800 3000 800)))
    (let ((benedict-budget-soft-ratio (car case)))
      (should (equal (benedict-budget-soft-threshold (cadr case)) (nth 2 case)))
      (should (benedict-budget-estimate (list :model (benedict-test-model))))))
  (dolist (invalid (list nil 0 -1 0.0 -0.5 1.5 120000.0 0.0e+NaN 1.0e+INF
                         -1.0e+INF "0.7" 'half))
    (let ((benedict-budget-soft-ratio invalid))
      (should-error (benedict-budget-soft-threshold 1000) :type 'benedict-budget-exhausted)
      (should-error (benedict-budget-estimate (list :model (benedict-test-model)))
                    :type 'benedict-budget-exhausted)
      (should-error (benedict-budget-context-stats (benedict-session-create))
                    :type 'benedict-budget-exhausted))))

(ert-deftest benedict-budget-integer-threshold-drives-warning ()
  "The preparation guard warns at an explicit token threshold."
  (dolist (case '((1000 t) (5000 nil)))
    (benedict-test-with-clean-registries
      (benedict-test-with-manual-defer
        (let* ((benedict-budget-output-reserve 0)
               (benedict-budget-soft-ratio (car case))
               (session (benedict-test-session '(((:text "ok"))) :tools nil
                                               :system-prompt (make-string 8000 ?p))))
          (setf (benedict-model-context-window (benedict-session-model session)) 100000)
          (benedict-budget-attach session)
          (benedict-session-submit session "go")
          (benedict-test-drain)
          (should-not (benedict-session-last-error session))
          (should (eq (cadr case)
                      (and (seq-some (lambda (entry)
                                       (string-match-p "warning:" (benedict-entry-text entry)))
                                     (benedict-session-path session))
                           t))))))))

(defun benedict-budget-test--pick (stats &rest keys)
  "Return the values of KEYS in STATS, requiring that each key is present."
  (mapcar (lambda (key)
            (should (plist-member stats key))
            (plist-get stats key))
          keys))

(defun benedict-budget-test--estimate (session)
  "Return the estimate for SESSION's current reconstructed context."
  (benedict-budget-estimate
   (list :entries (benedict-compact-context-path session)
         :system-prompt (benedict-session-system-prompt session)
         :tools (benedict-session-tool-list session)
         :model (benedict-session-model session)
         :session session)))

(ert-deftest benedict-budget-stats-estimate-without-usage ()
  "Without provider usage, stats estimate context and fall back on the window."
  (benedict-test-with-clean-registries
    (let* ((benedict-budget-context-fallback-window 20000)
           (benedict-budget-output-reserve 100)
           (benedict-budget-soft-ratio 0.5)
           (benedict-budget-tool-turn-limit 7)
           (session (benedict-session-create :system-prompt "be brief")))
      (benedict-deftool budget-stats-tool :parameters nil :sync t
        :handler (lambda (_) (benedict-tool-result :content "ok")))
      (setf (benedict-session-tool-selection session) '(budget-stats-tool))
      (benedict-session-append session (benedict-test-entry 'user "hello"))
      (benedict-session-append session (benedict-test-entry 'assistant "hi"))
      (let* ((stats (benedict-budget-context-stats session))
             (used (plist-get (benedict-budget-test--estimate session) :input)))
        (should (equal (benedict-budget-test--pick
                        stats :used :reserve :window :ratio :source :unknown-window-p
                        :soft-threshold :above-soft-p)
                       (list used 100 20000 (/ (float used) 20000) 'estimate t 10000.0 nil)))
        (should (equal (benedict-budget-test--pick
                        stats :input :cache-read :cache-write :output :cost)
                       '(nil nil nil nil nil)))
        (should (equal (benedict-budget-test--pick
                        stats :total-input :total-output :total-cache-read
                        :total-cache-write :tool-turns :tool-turn-limit)
                       '(0 0 0 0 0 7))))
      (setf (benedict-session-model session) (benedict-test-model))
      (setf (benedict-model-context-window (benedict-session-model session)) nil)
      (should (equal (benedict-budget-test--pick (benedict-budget-context-stats session)
                                                 :window :unknown-window-p)
                     '(20000 t))))))

(ert-deftest benedict-budget-stats-provider-usage-totals-and-cost ()
  "Stats report the latest usage and sum usage and cost over the branch."
  (benedict-test-with-clean-registries
    (benedict-test-with-manual-defer
      (let* ((benedict-budget-soft-ratio 0.5)
             (benedict-budget-tool-turn-limit 5)
             (session (benedict-test-session
                       '(((:text "one") (:done :reason stop
                                         :usage (:input 100000 :output 20000
                                                 :cache-read 300000 :cache-write 40000)))
                         ((:tool-call budget-stats-tool nil)
                          (:done :reason tool-use
                                 :usage (:input 200000 :output 100000
                                         :cache-read 150000 :cache-write 50000)))
                         ((:text "unmeasured")))
                       :tools nil))
             (model (benedict-session-model session)))
        (benedict-deftool budget-stats-tool :parameters nil :sync t
          :handler (lambda (_) (benedict-tool-result :content "ok")))
        (setf (benedict-session-tool-selection session) '(budget-stats-tool)
              (benedict-model-context-window model) 1000000
              (benedict-model-cost model) '(:input 2 :output 10 :cache-read 0.5 :cache-write 4))
        (benedict-session-submit session "first")
        (benedict-test-drain)
        (let ((first (benedict-session-head session)))
          (should-not (plist-get (benedict-budget-context-stats session) :above-soft-p))
          (benedict-session-submit session "second")
          (benedict-test-drain)
          (let ((stats (benedict-budget-context-stats session)))
            (should (equal (benedict-budget-test--pick
                            stats :used :window :ratio :source :unknown-window-p
                            :soft-threshold :above-soft-p)
                           '(500000 1000000 0.5 provider nil 500000.0 t)))
            (should (equal (benedict-budget-test--pick
                            stats :input :cache-read :cache-write :output)
                           '(200000 150000 50000 100000)))
            (should (equal (benedict-budget-test--pick
                            stats :total-input :total-output :total-cache-read
                            :total-cache-write :tool-turns :tool-turn-limit)
                           '(300000 120000 450000 90000 1 5)))
            (should (floatp (plist-get stats :cost)))
            (should (< (abs (- (plist-get stats :cost) 2.385)) 1e-9)))
          (benedict-session-fork session first)
          (should (= 100000 (plist-get (benedict-budget-context-stats session) :total-input)))
          (setf (benedict-model-cost model) nil)
          (should (equal (benedict-budget-test--pick (benedict-budget-context-stats session)
                                                     :cost)
                         '(nil)))
          (setf (benedict-session-model session) nil)
          (should (equal (benedict-budget-test--pick (benedict-budget-context-stats session)
                                                     :used :source :window :unknown-window-p)
                         (list 460000 'provider benedict-budget-context-fallback-window t))))))))

(ert-deftest benedict-budget-stats-follow-compaction ()
  "Compaction drops to an estimate until a later turn reports usage."
  (benedict-test-with-clean-registries
    (benedict-test-with-store-dir store-dir
      (benedict-test-with-manual-defer
        (let* ((benedict-compact-preserve-entries 1)
               (script (benedict-provider-fake-script
                        '(((:text "one") (:done :reason stop :usage (:input 50000 :output 100)))
                          ((:text "two") (:done :reason stop :usage (:input 60000 :output 200)))
                          ((:text "summary"))
                          ((:text "three") (:done :reason stop :usage (:input 900 :output 100)))
                          ((:text "second summary")))))
               (model (benedict-provider-fake-model script :id "stats" :context-window 100000))
               (session (benedict-store-new-session :directory store-dir :model model
                                                    :setup #'benedict-compact-attach))
               (stats (lambda (&rest keys)
                        (apply #'benedict-budget-test--pick
                               (benedict-budget-context-stats session) keys)))
               status observed)
          (setf (benedict-model-cost model) '(:input 10 :output 10))
          (unwind-protect
              (progn
                (dolist (input '("first" "second"))
                  (benedict-session-submit session input)
                  (benedict-test-drain))
                (should (equal (funcall stats :source :used) '(provider 60200)))
                (benedict-compact-start session (lambda (value) (setq status value)))
                (benedict-test-drain)
                (should (eq (car status) 'success))
                (should (seq-some #'benedict-entry-assistant-p
                                  (benedict-compact-context-path session)))
                (let ((compacted (benedict-budget-context-stats session)))
                  (should (equal (benedict-budget-test--pick compacted :source :used :input)
                                 (list 'estimate
                                       (plist-get (benedict-budget-test--estimate session) :input)
                                       nil)))
                  (should (< (plist-get compacted :used) 60200))
                  (should (equal (benedict-budget-test--pick compacted :total-input :total-output)
                                 '(110000 300)))
                  (should (< (abs (- (plist-get compacted :cost) 1.103)) 1e-9)))
                ;; Global observers run before the store publishes the entry.
                (add-hook 'benedict-entry-end-functions
                          (lambda (_session entry)
                            (when (benedict-entry-assistant-p entry)
                              (setq observed (funcall stats :source :used :total-input)))))
                (benedict-session-submit session "third")
                (benedict-test-drain)
                (should (equal observed '(provider 1000 110900)))
                (should (equal (funcall stats :source :used :total-input)
                               '(provider 1000 110900)))
                (benedict-compact-start session (lambda (value) (setq status value)))
                (benedict-test-drain)
                (should (eq (car status) 'success))
                (should (equal (funcall stats :source :total-input) '(estimate 110900))))
            (benedict-store-close-session session)))))))

(ert-deftest benedict-budget-stats-pass-through-extras ()
  "Stats carry provider-specific usage keys and skip unusable usage."
  (let ((session (benedict-session-create)))
    (benedict-session-append
     session (benedict-test-entry 'assistant "odd" :usage '(:input "many")))
    (should (equal (benedict-budget-test--pick (benedict-budget-context-stats session)
                                               :source :extras)
                   '(estimate nil)))
    (benedict-session-append
     session (benedict-test-entry 'assistant "ok" :usage '(:input 10 :reasoning 3)))
    (should (equal (benedict-budget-test--pick (benedict-budget-context-stats session)
                                               :source :used :extras)
                   '(provider 10 (:reasoning 3))))))

(defun benedict-budget-test--input (session &optional entries)
  "Return the estimated input for SESSION carrying ENTRIES."
  (plist-get (benedict-budget-estimate
              (list :model (benedict-session-model session) :session session
                    :entries entries))
             :input))

(defun benedict-budget-test--turn (input &optional text)
  "Return a scripted turn replying TEXT and reporting INPUT tokens."
  `((:text ,(or text "ok")) (:done :reason stop :usage (:input ,input :output 5000))))

(ert-deftest benedict-budget-calibrates-from-provider-usage ()
  "Reported input, cached tokens included, anchors the next estimate."
  (benedict-test-with-clean-registries
    (benedict-test-with-manual-defer
      (let* ((benedict-budget-output-reserve 0)
             (session (benedict-test-session
                       '(((:text "ok") (:done :reason stop
                                        :usage (:input 1000 :cache-read 800 :cache-write 200
                                                :output 90000)))
                         ((:text "ok")))
                       :tools nil))
             (model (benedict-session-model session)))
        (setf (benedict-model-context-window model) 100000)
        (benedict-budget-attach session)
        ;; 1008 estimated tokens, reported as 2000.
        (benedict-session-submit session (make-string 4000 ?x))
        (benedict-test-drain)
        (let ((first (benedict-budget-session-estimate session)))
          (should (equal (benedict-budget-test--pick first :input :raw :calibrated)
                         '(1008 1008 nil))))
        (benedict-session-submit session (make-string 400 ?y))
        (benedict-test-drain)
        (let* ((second (benedict-budget-session-estimate session))
               (change (- (plist-get second :raw) 1008)))
          (should (plist-get second :calibrated))
          (should (= (plist-get second :input) (+ 2000 (ceiling (* change 2000) 1008)))))))))

(ert-deftest benedict-budget-calibration-bounds-odd-reports ()
  "An implausible report moves the estimate of new content by at most 2x."
  (dolist (case '((1000000 2) (10 1/2)))
    (benedict-test-with-clean-registries
      (benedict-test-with-manual-defer
        (let ((session (benedict-test-session (list (benedict-budget-test--turn (car case)))
                                              :tools nil)))
          (setf (benedict-model-context-window (benedict-session-model session)) 10000000)
          (benedict-budget-attach session)
          (benedict-session-submit session (make-string 4000 ?x))
          (benedict-test-drain)
          (let* ((sent (list (car (benedict-session-path session))))
                 (more (append sent (list (benedict-test-entry 'user (make-string 3968 ?y))))))
            (should (= (car case) (benedict-budget-test--input session sent)))
            (should (= (+ (car case) (if (eq (cadr case) 2) 2000 500))
                       (benedict-budget-test--input session more)))))))))

(ert-deftest benedict-budget-calibration-is-per-model-and-ignores-failures ()
  "Another model's usage and failed turns do not calibrate."
  (benedict-test-with-clean-registries
    (benedict-test-with-manual-defer
      (let* ((session (benedict-test-session
                       (list (benedict-budget-test--turn 3000)
                             '((:error :reason error :message "down" :usage (:input 90000))))
                       :tools nil))
             (model (benedict-session-model session))
             (other (benedict-provider-fake-model (benedict-provider-fake-script nil)
                                                  :id "other")))
        (benedict-budget-attach session)
        (benedict-session-submit session (make-string 8000 ?x))
        (benedict-test-drain)
        (benedict-session-submit session "again")
        (benedict-test-drain)
        (let ((sent (list (car (benedict-session-path session)))))
          (should (= 3000 (benedict-budget-test--input session sent)))
          (let ((estimate (benedict-budget-estimate
                           (list :model other :session session :entries sent))))
            (should-not (plist-get estimate :calibrated))
            (should (= (plist-get estimate :raw) (plist-get estimate :input)))))))))

(ert-deftest benedict-budget-calibration-survives-resume-and-compaction ()
  "Saved measurements calibrate after resume, and by ratio after compaction."
  (benedict-test-with-clean-registries
    (benedict-test-with-store-dir store-dir
      (benedict-test-with-manual-defer
        (let* ((benedict-compact-preserve-entries 1)
               (script (benedict-provider-fake-script
                        (list (benedict-budget-test--turn 2016) '((:text "summary")))))
               (model (benedict-provider-fake-model script :id "kept" :context-window 100000))
               (setup (lambda (s) (benedict-compact-attach s) (benedict-budget-attach s)))
               (session (benedict-store-new-session :directory store-dir :model model
                                                    :setup setup))
               (probe (list (benedict-test-entry 'user (make-string 3968 ?p))))
               status)
          (unwind-protect
              (progn
                (benedict-session-submit session (make-string 4000 ?x))
                (benedict-test-drain)
                (let ((id (benedict-session-id session))
                      (sent (list (car (benedict-session-path session)))))
                  (benedict-store-close-session session)
                  (setq session (benedict-store-resume-session
                                 id :directory store-dir :model model :setup setup))
                  (should (= 2016 (benedict-budget-test--input session sent))))
                (benedict-compact-start session (lambda (value) (setq status value)))
                (benedict-test-drain)
                (should (eq 'success (car status)))
                (should (= 2000 (benedict-budget-test--input session probe)))
                (let ((stats (benedict-budget-context-stats session))
                      (raw (plist-get (benedict-budget-estimate
                                       (list :model model
                                             :entries (benedict-compact-context-path session)))
                                      :raw)))
                  (should (eq 'estimate (plist-get stats :source)))
                  (should (= (* 2 raw) (plist-get stats :used)))))
            (benedict-store-close-session session)))))))

(ert-deftest benedict-budget-calibrates-history-saved-without-measurements ()
  "Usage recorded before measurements were saved still calibrates."
  (benedict-test-with-clean-registries
    (let* ((model (benedict-test-model))
           (session (benedict-session-create :model model))
           (user (benedict-session-append session (benedict-test-entry
                                                   'user (make-string 4000 ?x)))))
      (benedict-session-append session (apply #'benedict-test-entry 'assistant "ok"
                                              :usage '(:input 1500)
                                              (benedict-test-origin-meta model)))
      (should (= 1500 (benedict-budget-test--input session (list user))))
      (benedict-session-append session (apply #'benedict-test-entry 'assistant "odd"
                                              :usage '(:input 0 :output 4)
                                              (benedict-test-origin-meta model)))
      (should (= 1500 (benedict-budget-test--input session (list user)))))))

(ert-deftest benedict-budget-measures-what-the-wire-carries ()
  "Unsent reasoning and image data are not priced as text."
  (benedict-test-with-clean-registries
    (let* ((model (benedict-test-model :api 'openai-responses :id "wire"))
           (origin (benedict-test-origin-meta model))
           (size (lambda (&rest entries)
                   (plist-get (benedict-budget-estimate
                               (list :model model :entries entries))
                              :input)))
           (reply (lambda (thinking meta)
                    (benedict-entry-create
                     :role 'assistant :meta meta
                     :content (list (benedict-block-thinking
                                     thinking :signature '(:item-id "rs_1"))
                                    (benedict-block-text "answer")))))
           (long (make-string 40000 ?r)))
      (let ((tool (benedict-tool-create :id 'wire-tool :description "d"
                                        :parameters '((value :type string))
                                        :handler #'ignore :sync t)))
        (should (funcall (benedict-api-measure (benedict-api-get 'openai-responses))
                         (list :tools (list tool)) model)))
      (should (= (funcall size (funcall reply "r" origin))
                 (funcall size (funcall reply long origin))))
      ;; Another model receives that reasoning as text.
      (should (>= (funcall size (funcall reply long '(:model "elsewhere"))) 10000))
      (should (= 0 (funcall size (benedict-test-entry 'assistant long :stop-reason 'error))))
      (should (< (funcall size (benedict-entry-create
                                :role 'user
                                :content (list (benedict-block-image long "image/png"))))
                 100)))))

(ert-deftest benedict-budget-images-anchor-only-while-present ()
  "An image's reported cost carries forward but is not scaled onto text."
  (benedict-test-with-clean-registries
    (benedict-test-with-manual-defer
      (let ((session (benedict-test-session (list (benedict-budget-test--turn 5000))
                                            :tools nil))
            (image (list (benedict-block-image "AAAA" "image/png"))))
        (benedict-budget-attach session)
        (benedict-session-submit session image)
        (benedict-test-drain)
        (let ((sent (list (car (benedict-session-path session))))
              (text (benedict-test-entry 'user (make-string 3968 ?y))))
          (should (= 6000 (benedict-budget-test--input session (append sent (list text)))))
          (should (= 1000 (benedict-budget-test--input session (list text)))))))))

(ert-deftest benedict-budget-provider-overflow-explains-without-acting ()
  "A provider overflow is explained, not retried and not compacted."
  (benedict-test-with-clean-registries
    (benedict-test-with-store-dir store-dir
      (benedict-test-with-manual-defer
        (let* ((benedict-retry-policy-function (lambda (&rest _) 1))
               (benedict-compact-preserve-entries 1)
               (script (benedict-provider-fake-script
                        '(((:text "one"))
                          ((:error :reason error :message "prompt is too long")))))
               (session (benedict-store-new-session
                         :directory store-dir
                         :model (benedict-provider-fake-model script :id "overflow")
                         :setup (lambda (s) (benedict-compact-attach s)
                                  (benedict-budget-attach s)))))
          (benedict-retry-install)
          (unwind-protect
              (progn
                (benedict-session-submit session "first")
                (benedict-test-drain)
                (let ((collect (benedict-headless-run session "second")))
                  (benedict-test-drain)
                  (should (string-search "too large; compact the session" (funcall collect))))
                (should (= 2 (length (benedict-provider-fake-requests script))))
                (should-not (benedict-retry-pending-p session))
                (should-not (benedict-compact-active-p session))
                (should (benedict-retry-eligible-p session))
                (let ((buffer (benedict-chat-for-session session)))
                  (unwind-protect
                      (with-current-buffer buffer
                        (should (string-search "too large; compact the session" (buffer-string))))
                    (kill-buffer buffer))))
            (benedict-headless-uninstall)
            (benedict-retry-uninstall)
            (benedict-store-close-session session)))))))

(provide 'benedict-budget-test)
;;; benedict-budget-test.el ends here
