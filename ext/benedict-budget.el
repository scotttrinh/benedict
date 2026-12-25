;;; benedict-budget.el --- Bound consecutive tool-bearing turns  -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Scott Trinh
;; Author: Scott Trinh <scott@scotttrinh.com>
;; Version: 0.1.0
;; Package-Requires: ((emacs "29.1") (benedict "0.1.0"))
;; Keywords: tools, convenience, ai
;; URL: https://github.com/scotttrinh/benedict

;;; Commentary:
;; A session-local policy derived from the selected transcript branch.  User
;; entries reset the count; tool results and retries do not.

;;; Code:
(require 'cl-lib)
(require 'benedict-core)

(define-error 'benedict-budget-exhausted "Benedict tool turn budget exhausted" 'benedict-error)

(defcustom benedict-budget-tool-turn-limit 20
  "Maximum tool-bearing assistant turns between delivered user submissions.
Must be a positive integer.  The limit applies to distro project sessions;
submit new user input to continue.  A nil-input retry does not reset it."
  :type '(integer :tag "Positive tool turn limit")
  :group 'benedict)

(defun benedict-budget-limit ()
  "Return the configured positive tool-turn limit.
Signal `benedict-error' if `benedict-budget-tool-turn-limit' is invalid."
  (unless (and (integerp benedict-budget-tool-turn-limit)
               (> benedict-budget-tool-turn-limit 0))
    (signal 'benedict-error (list "Tool turn limit must be a positive integer")))
  benedict-budget-tool-turn-limit)

(defun benedict-budget-tool-turn-count (session)
  "Return SESSION's tool-bearing assistant turns since its last user entry.
Count each assistant entry once, regardless of its number of tool calls.
Read the selected transcript branch, including after resume or a head move."
  (let ((count 0))
    (catch 'done
      (dolist (entry (reverse (benedict-session-path session)))
        (when (eq (benedict-entry-role entry) 'user)
          (throw 'done count))
        (when (and (eq (benedict-entry-role entry) 'assistant)
                   (benedict-entry-tool-calls entry))
          (cl-incf count)))
      count)))

(defun benedict-budget--reason ()
  "Return the explanation for an exhausted tool-turn budget."
  (format "tool turn limit (%d) reached; submit new user input to continue"
          (benedict-budget-limit)))

(defun benedict-budget--exhausted-p (session)
  "Return non-nil if SESSION has exhausted its tool-turn budget."
  (>= (benedict-budget-tool-turn-count session) (benedict-budget-limit)))

(defun benedict-budget--continue (session)
  "Return a stop reason if SESSION has exhausted its budget without queued input."
  (when (and (not (benedict-session-queued-p session))
             (benedict-budget--exhausted-p session))
    (benedict-budget--reason)))

(defun benedict-budget--prepare (request next _fail)
  "Guard REQUEST before dispatch, passing it to NEXT when within budget.
Signal `benedict-budget-exhausted' after a visible note when over budget."
  (let ((session (plist-get request :session)))
    (if (benedict-budget--exhausted-p session)
        (let ((reason (benedict-budget--reason)))
          (benedict-session-note session reason)
          (signal 'benedict-budget-exhausted (list reason)))
      (funcall next request)))
  nil)

(defun benedict-budget-attach (session)
  "Mutate SESSION by attaching the tool-turn budget idempotently; return SESSION.
Signal `benedict-error' for an invalid configured limit.  The policy reads the
current limit on each check; new user input, not a nil retry, resets the count."
  (benedict-budget-limit)
  (benedict-session-add-hook session 'benedict-continue-predicate-functions
                             #'benedict-budget--continue)
  (benedict-session-add-hook session 'benedict-request-prepare-functions
                             #'benedict-budget--prepare)
  session)

(provide 'benedict-budget)
;;; benedict-budget.el ends here
