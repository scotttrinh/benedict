;;; benedict-budget.el --- Bound consecutive tool-bearing turns  -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Scott Trinh
;; Author: Scott Trinh <scott@scotttrinh.com>
;; Version: 0.1.0
;; Package-Requires: ((emacs "29.1") (benedict "0.1.0") (benedict-compact "0.1.0"))
;; Keywords: tools, convenience, ai
;; URL: https://github.com/scotttrinh/benedict

;;; Commentary:
;; A session-local policy derived from the selected transcript branch.  User
;; entries reset the count; tool results and retries do not.

;;; Code:
(require 'cl-lib)
(require 'benedict-core)
(require 'benedict-compact)

(define-error 'benedict-budget-exhausted "Benedict budget exhausted" 'benedict-error)
(define-error 'benedict-budget-context-exhausted "Benedict context budget exhausted"
  'benedict-budget-exhausted)

(defcustom benedict-budget-context-fallback-window 32768
  "Token budget used when the prepared model has no known context window."
  :type 'integer :group 'benedict)

(defcustom benedict-budget-output-reserve 4096
  "Tokens reserved for output within the context window.
This is an accounting reserve, not a provider output limit."
  :type 'integer :group 'benedict)

(defcustom benedict-budget-soft-ratio 0.7
  "Fraction of the context window at which to warn, including output reserve."
  :type 'number :group 'benedict)

(defun benedict-budget-estimate (request)
  "Estimate canonical REQUEST's context use and return a plist.
`:input' is one token per UTF-8 byte of a printed representation of the
system prompt, tool IDs, descriptions and schemas, and entry roles and content,
plus 32 tokens per tool or entry.  This deliberately excludes executable
handlers and session state.  `:reserve' is the output allowance, `:window' is
the selected model's window or `benedict-budget-context-fallback-window', and
`:unknown' says the fallback was used.  `:total' is input plus reserve.
The estimate is not a provider token count, particularly for images and
provider-specific framing.  Signal `benedict-budget-exhausted' for invalid
settings, or `benedict-tool-unknown' for an unregistered tool ID."
  (unless (and (integerp benedict-budget-context-fallback-window)
               (> benedict-budget-context-fallback-window 0)
               (integerp benedict-budget-output-reserve)
               (>= benedict-budget-output-reserve 0)
               (numberp benedict-budget-soft-ratio)
               (> benedict-budget-soft-ratio 0)
               (<= benedict-budget-soft-ratio 1))
    (signal 'benedict-budget-exhausted (list "Invalid context budget settings")))
  (let* ((model (plist-get request :model))
         (known (benedict-model-context-window model))
         (window (if (and (integerp known) (> known 0))
                     known benedict-budget-context-fallback-window))
         (tools (benedict-tool-resolve (plist-get request :tools)))
         (entries (plist-get request :entries))
         (contents (list (plist-get request :system-prompt)
                         (mapcar (lambda (tool)
                                   (list (benedict-tool-id tool)
                                         (benedict-tool-description tool)
                                         (benedict-tool-schema tool)))
                                 tools)
                         (mapcar (lambda (entry)
                                   (list (benedict-entry-role entry)
                                         (benedict-entry-content entry)))
                                 entries)))
         (print-length nil)
         (print-level nil)
         (print-circle nil)
         (print-text-properties nil)
         (print-escape-multibyte nil)
         (print-escape-newlines t)
         (input (+ (string-bytes (encode-coding-string (prin1-to-string contents) 'utf-8))
                   (* 32 (+ (length tools) (length entries))))))
    (list :input input :reserve benedict-budget-output-reserve
          :total (+ input benedict-budget-output-reserve)
          :window window :unknown (not (and (integerp known) (> known 0))))))

(defun benedict-budget-session-estimate (session)
  "Return a copy of SESSION's most recent prepared context estimate, or nil.
The plist has the fields documented by `benedict-budget-estimate'.  This is an
estimate, not provider-reported usage, and is updated even for blocked requests."
  (copy-sequence (benedict-session-get session :benedict-budget-estimate)))

(defun benedict-budget--context-description (estimate)
  "Format ESTIMATE for frontends."
  (format "Context estimate: %d input + %d output reserve = %d / %d tokens%s"
          (plist-get estimate :input) (plist-get estimate :reserve)
          (plist-get estimate :total) (plist-get estimate :window)
          (if (plist-get estimate :unknown) " (window unknown; fallback)" "")))

(defcustom benedict-budget-tool-turn-limit 20
  "Maximum tool-bearing assistant turns between delivered user submissions.
Must be a positive integer.  The limit applies to distro project sessions;
submit new user input to continue.  A nil-input retry does not reset it."
  :type '(integer :tag "Positive tool turn limit")
  :group 'benedict)

(defun benedict-budget-limit ()
  "Return the configured positive tool-turn limit.
Signal `benedict-budget-exhausted' if the configured limit is invalid."
  (unless (and (integerp benedict-budget-tool-turn-limit)
               (> benedict-budget-tool-turn-limit 0))
    (signal 'benedict-budget-exhausted (list "Tool turn limit must be a positive integer")))
  benedict-budget-tool-turn-limit)

(defun benedict-budget-tool-turn-count (session)
  "Return SESSION's tool-bearing assistant turns since its last user entry.
Count each assistant entry once, regardless of its number of tool calls.
Read the selected source history, including compacted turns, after resume or a
head move.  Signal `benedict-store-error' for invalid stored history."
  (let ((count 0))
    (catch 'done
      (dolist (entry (reverse (benedict-compact-history-path session)))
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
  (let* ((session (plist-get request :session))
         (estimate (benedict-budget-estimate request))
         (description (benedict-budget--context-description estimate))
         (total (plist-get estimate :total))
         (window (plist-get estimate :window))
         (above (>= total (* benedict-budget-soft-ratio window))))
    (benedict-session-put session :benedict-budget-estimate estimate)
    (unless above
      (benedict-session-put session :benedict-budget-warned nil))
    (cond
     ((benedict-budget--exhausted-p session)
      (let ((reason (benedict-budget--reason)))
        (benedict-session-note session reason)
        (signal 'benedict-budget-exhausted (list reason))))
     ((> total window)
      (let ((reason (concat description "; context limit reached; compact the idle session, start a fresh session or select a larger model")))
        (benedict-session-note session reason)
        (benedict-session-put session :benedict-budget-warned t)
        (signal 'benedict-budget-context-exhausted (list reason))))
     (t
      (when (and above (not (benedict-session-get session :benedict-budget-warned)))
        (benedict-session-note
         session (concat description
                         "; warning: compact the idle session with M-x benedict-chat-compact or start a fresh session before reaching the limit"))
        (benedict-session-put session :benedict-budget-warned t))
      (funcall next request))))
  nil)

(defun benedict-budget-attach (session)
  "Mutate SESSION by attaching budget policy idempotently; return SESSION.
Signal `benedict-error' for an invalid configured tool-turn limit.  The policy
reads current settings on each check.  New user input, not a nil retry, resets
the tool-turn count.  The terminal preparation hook checks the final request.
Each session warns once at or above the soft threshold, re-arming after a check
below it; hard stops are explained separately.  Warning state is not persisted."
  (benedict-budget-limit)
  (benedict-session-add-hook session 'benedict-continue-predicate-functions
                             #'benedict-budget--continue)
  (benedict-session-set-terminal-hook session 'benedict-request-prepare-functions
                                     #'benedict-budget--prepare)
  session)

(provide 'benedict-budget)
;;; benedict-budget.el ends here
