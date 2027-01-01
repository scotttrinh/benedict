;;; benedict-context.el --- Calibrated context token estimates  -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Scott Trinh
;; Author: Scott Trinh <scott@scotttrinh.com>
;; Keywords: tools, convenience, ai
;; URL: https://github.com/scotttrinh/benedict

;;; Commentary:

;; Estimate how many input tokens a request costs.  A fixed ratio of bytes to
;; tokens gives the first guess.  Once a provider has reported usage for a
;; request whose size was recorded beside it, later estimates for the same
;; model start from that report.  Nothing here enforces a limit.

;;; Code:

(require 'cl-lib)
(require 'seq)
(require 'benedict-session)

(defconst benedict-context-bytes-per-token 4
  "UTF-8 bytes assumed to make one token before calibration.")

(defconst benedict-context-item-tokens 8
  "Tokens assumed for the framing of each message or tool.")

(defun benedict-context-text-tokens (bytes)
  "Return the uncalibrated tokens in BYTES of text, rounding up."
  (ceiling bytes benedict-context-bytes-per-token))

(defun benedict-context-measure (request)
  "Return the uncalibrated measurement of canonical REQUEST.
The plist holds `:tokens' and, when REQUEST carries opaque payloads,
`:opaque', the ordered identifiers from `benedict-request-measure'.
Signal `benedict-tool-unknown' for an unregistered tool id."
  (let* ((size (benedict-request-measure request))
         (opaque (plist-get size :opaque)))
    (append (list :tokens (+ (benedict-context-text-tokens (plist-get size :bytes))
                             (* benedict-context-item-tokens (plist-get size :items))))
            (when opaque (list :opaque opaque)))))

(defun benedict-context-record (measurement)
  "Return the `:response-meta' plist that saves MEASUREMENT with a response."
  (list :benedict-context-request measurement))

(defun benedict-context-recorded (entry)
  "Return the measurement saved with ENTRY, or nil when absent or malformed."
  (let ((meta (benedict-entry-meta entry)))
    (when (and (proper-list-p meta) (cl-evenp (length meta)))
      (let ((record (plist-get meta :benedict-context-request)))
        (when (and (proper-list-p record) (cl-evenp (length record)))
          (let ((tokens (plist-get record :tokens))
                (opaque (plist-get record :opaque)))
            (and (natnump tokens) (proper-list-p opaque)
                 (seq-every-p #'stringp opaque)
                 record)))))))

(defun benedict-context--sample-tokens (entry model)
  "Return the input tokens ENTRY reports for MODEL when usable for calibration."
  (and (benedict-entry-assistant-p entry)
       (proper-list-p (benedict-entry-meta entry))
       (not (memq (benedict-entry-meta-get entry :stop-reason) '(error aborted)))
       (benedict-model-same-origin-p model (benedict-entry-origin entry))
       (benedict-session-entry-input-tokens entry)))

(defun benedict-context--before (entries id)
  "Return (ENTRIES-BEFORE-ID) when ID occurs in ENTRIES, else nil."
  (let ((tail (and id (cl-member id entries :key #'benedict-entry-id :test #'equal))))
    (and tail (list (butlast entries (length tail))))))

(defun benedict-context--scale (tokens sample)
  "Scale TOKENS by SAMPLE's ratio of reported to estimated tokens.
The ratio is held between one half and two, so one odd report cannot
dominate.  A sample with opaque payloads says nothing about text density."
  (let ((estimated (plist-get sample :estimated))
        (measured (plist-get sample :measured)))
    (cond ((plist-get sample :opaque) tokens)
          ((> estimated (* 2 measured)) (ceiling tokens 2))
          ((> measured (* 2 estimated)) (* 2 tokens))
          (t (ceiling (* tokens measured) estimated)))))

(cl-defun benedict-context-calibration (model &key context recent history
                                              system-prompt tools)
  "Return what earlier responses reveal about MODEL's token counts, or nil.
CONTEXT is the entries the next request carries.  RECENT is those recorded
since the context was last rewritten, and HISTORY is every earlier entry,
both oldest first.  The newest usable response from MODEL in RECENT is
preferred; otherwise the newest recorded one in HISTORY serves.

The result plist has `:estimated' and `:measured' tokens, `:opaque', and
`:anchored' when the sample measured a prefix of the current context.
A response saved without a measurement is measured again from the part of
CONTEXT before it, with SYSTEM-PROMPT and TOOLS."
  (when (benedict-model-p model)
    (or (cl-loop
         for entry in (reverse recent)
         for measured = (benedict-context--sample-tokens entry model)
         for record = (and measured
                           (or (benedict-context-recorded entry)
                               (when-let* ((before (benedict-context--before
                                                    context (benedict-entry-id entry))))
                                 (benedict-context-measure
                                  (list :entries (car before) :model model
                                        :system-prompt system-prompt :tools tools)))))
         when (and record (> (plist-get record :tokens) 0))
         return (list :estimated (plist-get record :tokens) :measured measured
                      :opaque (plist-get record :opaque) :anchored t))
        (cl-loop
         for entry in (reverse history)
         for record = (benedict-context-recorded entry)
         for measured = (and record (> (plist-get record :tokens) 0)
                             (benedict-context--sample-tokens entry model))
         when measured
         return (list :estimated (plist-get record :tokens) :measured measured
                      :opaque (plist-get record :opaque) :anchored nil)))))

(defun benedict-context-correct (tokens calibration)
  "Return uncalibrated TOKENS corrected by CALIBRATION's ratio."
  (if calibration (benedict-context--scale tokens calibration) tokens))

(defun benedict-context-uncorrect (tokens calibration)
  "Return the uncalibrated tokens that CALIBRATION corrects to about TOKENS."
  (if (or (null calibration) (plist-get calibration :opaque))
      tokens
    (let ((estimated (plist-get calibration :estimated))
          (measured (plist-get calibration :measured)))
      (cond ((> estimated (* 2 measured)) (* 2 tokens))
            ((> measured (* 2 estimated)) (/ tokens 2))
            (t (/ (* tokens estimated) measured))))))

(defun benedict-context-estimate (measurement calibration)
  "Return the input tokens expected for MEASUREMENT under CALIBRATION.
An anchored CALIBRATION whose opaque payloads begin MEASUREMENT's own gives
its reported count plus the corrected change since.  Any other CALIBRATION
only corrects the ratio."
  (let* ((tokens (plist-get measurement :tokens))
         (before (plist-get calibration :opaque))
         (now (plist-get measurement :opaque)))
    (cond
     ((null calibration) tokens)
     ((and (plist-get calibration :anchored)
           (<= (length before) (length now))
           (equal before (seq-take now (length before))))
      (let ((change (- tokens (plist-get calibration :estimated))))
        (max 1 (+ (plist-get calibration :measured)
                  (if (>= change 0)
                      (benedict-context--scale change calibration)
                    (- (benedict-context--scale (- change) calibration)))))))
     (t (benedict-context--scale tokens calibration)))))

(provide 'benedict-context)
;;; benedict-context.el ends here
