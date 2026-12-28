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
           (funcall next (plist-put request :system-prompt (make-string 1000 ?x)))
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
        (benedict-session-submit session (make-string 200 ?x))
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
             (script (benedict-provider-fake-script-of model)))
        (setf (benedict-model-context-window model) 100000)
        (benedict-budget-attach session)
        (dolist (input '("first" "second"))
          (benedict-session-submit session input)
          (benedict-test-drain)
          (let ((estimate (benedict-budget-session-estimate session)))
            (should (equal estimate (benedict-budget-estimate
                                     (benedict-provider-fake-last-request script))))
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
          (setf (benedict-session-system-prompt session) (make-string (car case) ?p))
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
        (setf (benedict-session-system-prompt session) (make-string 8000 ?p))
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
              (benedict-session-system-prompt session) (make-string 8000 ?p)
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
        (setf (benedict-session-system-prompt session) (make-string 8000 ?p))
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
        (setf (benedict-session-system-prompt session) (make-string 120 ?p)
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
              (benedict-session-steer session (make-string 1000 ?s))
            (benedict-session-follow-up session (make-string 1000 ?s)))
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
              (benedict-session-submit session (make-string 150 ?x))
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

(provide 'benedict-budget-test)
;;; benedict-budget-test.el ends here
