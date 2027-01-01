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
(require 'subr-x)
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
  "Context size at which to warn, as a fraction or a token count.
A float greater than 0.0 and at most 1.0, such as 0.7, is a fraction of the
context window.  A positive integer, such as 120000, is a fixed number of
tokens.  Note that 1 means one token; use 1.0 for the whole window.  The
request guard compares the threshold with estimated input plus output reserve."
  :type '(choice (float :tag "Fraction of context window")
                 (integer :tag "Token count"))
  :group 'benedict)

(defun benedict-budget--valid-soft-ratio-p ()
  "Return non-nil when `benedict-budget-soft-ratio' is valid."
  (let ((value benedict-budget-soft-ratio))
    (cond ((integerp value) (>= value 1))
          ((floatp value) (and (> value 0.0) (<= value 1.0))))))

(defun benedict-budget-soft-threshold (window)
  "Return the soft-warning threshold in tokens for a WINDOW-token context.
An integer `benedict-budget-soft-ratio' is returned unchanged; a float is
multiplied by WINDOW without rounding.  Signal `benedict-budget-exhausted'
when the setting is invalid."
  (unless (benedict-budget--valid-soft-ratio-p)
    (signal 'benedict-budget-exhausted
            (list "Invalid soft budget threshold" benedict-budget-soft-ratio)))
  (if (integerp benedict-budget-soft-ratio)
      benedict-budget-soft-ratio
    (* benedict-budget-soft-ratio window)))

(defun benedict-budget--check-settings ()
  "Signal `benedict-budget-exhausted' for invalid context budget settings."
  (unless (and (integerp benedict-budget-context-fallback-window)
               (> benedict-budget-context-fallback-window 0)
               (integerp benedict-budget-output-reserve)
               (>= benedict-budget-output-reserve 0)
               (benedict-budget--valid-soft-ratio-p))
    (signal 'benedict-budget-exhausted (list "Invalid context budget settings"))))

(defun benedict-budget--known-window (model)
  "Return MODEL's context window, or nil when MODEL or its window is unknown."
  (let ((known (and model (benedict-model-context-window model))))
    (and (integerp known) (> known 0) known)))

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
  (benedict-budget--check-settings)
  (let* ((model (plist-get request :model))
         (known (benedict-budget--known-window model))
         (window (or known benedict-budget-context-fallback-window))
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
          :window window :unknown (not known))))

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

(defun benedict-budget--count-tool-turns (history)
  "Return tool-bearing assistant turns since the last user entry in HISTORY."
  (let ((count 0))
    (catch 'done
      (dolist (entry (reverse history))
        (when (eq (benedict-entry-role entry) 'user)
          (throw 'done count))
        (when (and (eq (benedict-entry-role entry) 'assistant)
                   (benedict-entry-tool-calls entry))
          (cl-incf count)))
      count)))

(defun benedict-budget-tool-turn-count (session)
  "Return SESSION's tool-bearing assistant turns since its last user entry.
Count each assistant entry once, regardless of its number of tool calls.
Read the selected source history, including compacted turns, after resume or a
head move.  Signal `benedict-store-error' for invalid stored history."
  (benedict-budget--count-tool-turns (benedict-compact-history-path session)))

(defconst benedict-budget--usage-keys '(:input :output :cache-read :cache-write)
  "Keys shared by entry usage and model cost rates.")

(defun benedict-budget--usage (entry)
  "Return the provider usage plist of assistant ENTRY, or nil."
  (when (eq (benedict-entry-role entry) 'assistant)
    (let ((usage (benedict-entry-meta-get entry :usage)))
      (and (consp usage) usage))))

(defun benedict-budget--amount (plist key)
  "Return the number at KEY in PLIST, or 0 when absent."
  (let ((value (plist-get plist key)))
    (if (numberp value) value 0)))

(defun benedict-budget--cost (model totals)
  "Return the cost of TOTALS usage at MODEL's rates, or nil without rates."
  (when-let* ((rates (and model (benedict-model-cost model)))
              ((cl-some (lambda (key) (numberp (plist-get rates key)))
                        benedict-budget--usage-keys)))
    (/ (cl-loop for key in benedict-budget--usage-keys
                sum (* (benedict-budget--amount totals key)
                       (benedict-budget--amount rates key)))
       1000000.0)))

(defun benedict-budget-context-stats (session)
  "Return a plist describing SESSION's context use, spending and tool turns.

`:used' is the integer tokens occupying context.  When an assistant entry
recorded after the latest compaction reports usage, `:source' is `provider',
`:used' sums that latest entry's `:input', `:cache-read', `:cache-write' and
`:output', and those keys hold its components (0 when unreported).  Otherwise
`:source' is `estimate', `:used' is the `:input' of `benedict-budget-estimate'
over `benedict-compact-context-path', and the components are nil.  `:reserve'
is `benedict-budget-output-reserve' and is not part of `:used'.

`:window' is the model's context window, or the fallback window with
`:unknown-window-p' t when the model or its window is unknown.  `:ratio' is
`:used' divided by `:window'.  `:soft-threshold' comes from
`benedict-budget-soft-threshold'; `:above-soft-p' is non-nil when `:used'
reaches it.

`:total-input', `:total-output', `:total-cache-read' and `:total-cache-write'
sum usage over `benedict-compact-history-path', including compacted turns.
`:cost' prices those totals in USD at the current model's per-million rates,
counting missing rates as 0, or is nil when the model has no rates.
`:tool-turns' and `:tool-turn-limit' are `benedict-budget-tool-turn-count'
and `benedict-budget-limit'.

Signal `benedict-budget-exhausted' for invalid settings, `benedict-store-error'
for invalid stored history, or `benedict-tool-unknown' when estimating with an
unregistered tool."
  (benedict-budget--check-settings)
  (let* ((model (benedict-session-model session))
         (known (benedict-budget--known-window model))
         (window (or known benedict-budget-context-fallback-window))
         (threshold (benedict-budget-soft-threshold window))
         (usage (cl-some #'benedict-budget--usage
                         (reverse (benedict-compact-context-since-summary session))))
         (used (if usage
                   (cl-loop for key in benedict-budget--usage-keys
                            sum (benedict-budget--amount usage key))
                 (plist-get (benedict-budget-estimate
                             (list :entries (benedict-compact-context-path session)
                                   :system-prompt (benedict-session-system-prompt session)
                                   :tools (benedict-session-tool-list session)
                                   :model model :session session))
                            :input)))
         (history (benedict-compact-history-path session))
         (usages (delq nil (mapcar #'benedict-budget--usage history)))
         (totals (cl-loop for key in benedict-budget--usage-keys
                          append (list key (cl-loop for each in usages
                                                    sum (benedict-budget--amount each key)))))
         (latest (lambda (key) (and usage (benedict-budget--amount usage key)))))
    (list :used used
          :reserve benedict-budget-output-reserve
          :window window
          :ratio (/ (float used) window)
          :source (if usage 'provider 'estimate)
          :unknown-window-p (not known)
          :soft-threshold threshold
          :above-soft-p (>= used threshold)
          :input (funcall latest :input)
          :cache-read (funcall latest :cache-read)
          :cache-write (funcall latest :cache-write)
          :output (funcall latest :output)
          :total-input (plist-get totals :input)
          :total-output (plist-get totals :output)
          :total-cache-read (plist-get totals :cache-read)
          :total-cache-write (plist-get totals :cache-write)
          :cost (benedict-budget--cost model totals)
          :tool-turns (benedict-budget--count-tool-turns history)
          :tool-turn-limit (benedict-budget-limit))))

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
         (above (>= total (benedict-budget-soft-threshold window))))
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
