;;; benedict-recovery.el --- Conservative transcript recovery reports  -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Scott Trinh

;; Author: Scott Trinh <scott@scotttrinh.com>
;; Version: 0.1.0
;; Package-Requires: ((emacs "29.1") (benedict "0.1.0"))
;; Keywords: tools, convenience, ai
;; URL: https://github.com/scotttrinh/benedict

;; This file is not part of GNU Emacs.

;;; Commentary:

;; A transcript can prove that a tool result was recorded.  It cannot prove
;; that an unanswered call had no effect: Emacs may have exited after the
;; handler changed the world and before its result was appended.  This module
;; reports that uncertainty without retrying anything.

;;; Code:

(require 'cl-lib)
(require 'seq)
(require 'benedict-message)
(require 'benedict-session)
(require 'benedict-core)

(defun benedict-recovery-unknown-tool-calls (session &optional history)
  "Return reports for unanswered tools on SESSION's active path.
HISTORY, if non-nil, is the selected chronological source history validated by
the caller; supply it when compaction hides entries.  Never interpret summary
metadata from an unvalidated transcript.

Each result is a plist with `:entry-id', `:id', `:name', `:arguments',
`:status' equal to `unknown', and a human-readable `:reason'.  Unknown means
the transcript does not establish whether the operation ran or produced side
effects.  Current results explicitly identify their assistant entry; older
results match the latest preceding call with the same id and name.  This
function is read-only and never retries an operation."
  (let ((pending nil))
    (dolist (entry (or history (benedict-session-path session)))
      (dolist (block (benedict-entry-content entry))
        (pcase (benedict-block-type block)
          ('tool-call
           (setq pending
                 (append pending
                         (list (list :entry-id (benedict-entry-id entry)
                                     :block block)))))
          ('tool-result
           (let ((match
                  (seq-find
                   (lambda (candidate)
                     (let ((call (plist-get candidate :block))
                           (source (plist-get (benedict-entry-meta entry)
                                              :benedict-call-entry)))
                       (and (or (null source)
                                (equal source (plist-get candidate :entry-id)))
                            (equal (plist-get call :id) (plist-get block :id))
                            (eq (plist-get call :name) (plist-get block :name)))))
                   (reverse pending))))
             (when match
               (setq pending (delq match pending))))))))
    (mapcar
     (lambda (candidate)
       (let ((call (plist-get candidate :block)))
         (list :entry-id (plist-get candidate :entry-id)
             :id (plist-get call :id)
             :name (plist-get call :name)
             :arguments (copy-tree (plist-get call :arguments))
             :status 'unknown
             :reason "No tool result was recorded; the call may not have started or may have completed with side effects")))
     pending)))

(defun benedict-recovery-record-operation (session kind id state &optional details)
  "Append an inert operation lifecycle note to SESSION and return the entry.
KIND is `approval' or `process', ID is its opaque string identity, and STATE
is `pending' or a terminal symbol.  Optional DETAILS is a plist of non-secret
metadata (such as `:tool' and `:category' for approvals) merged into the
`:benedict-operation' record; never pass commands, forms, or file contents.
Notes never restore executable state or permissions.  Propagate persistence
errors; an uncertain writer must be retired."
  (unless (and (memq kind '(approval process)) (stringp id) (symbolp state))
    (signal 'wrong-type-argument (list 'benedict-recovery-operation (list kind id state))))
  (let* ((tool (plist-get details :tool))
         (category (plist-get details :category))
         (text (if (and tool category)
                   (format "%s %s (%s, %s): %s" kind id tool category state)
                 (format "%s %s: %s" kind id state))))
    (benedict-session-note session text
                           (list :benedict-operation
                                 (append (list :kind kind :id id :state state)
                                         details)))))

(defun benedict-recovery-record-if-enabled (session kind id state &optional details)
  "Record KIND, ID, STATE, and optional DETAILS on SESSION when enabled.
Mutates SESSION by appending an inert note.  Propagate persistence errors."
  (when-let* ((verify (benedict-session-get session :benedict-recovery-journal)))
    (let ((entry (benedict-recovery-record-operation session kind id state details)))
      (funcall verify session entry)
      entry)))

(defun benedict-recovery-unknown-operations (session &optional history)
  "Return unresolved approval and process identities on SESSION's active path.
HISTORY, if non-nil, is selected chronological source history validated by the
caller; supply it when compaction hides entries.  Do not interpret unvalidated
summary metadata.  Each plist contains `:kind', `:id', `:status' equal to `unknown', and a
`:reason'.  A pending record without a later terminal record is uncertain;
this function is read-only and never restores grants or restarts processes."
  (let (pending)
    (dolist (entry (or history (benedict-session-path session)))
      (let* ((event (plist-get (benedict-entry-meta entry) :benedict-operation))
             (kind (plist-get event :kind))
             (id (plist-get event :id))
             (key (cons kind id)))
        (when (and (memq kind '(approval process)) (stringp id)
                   (symbolp (plist-get event :state)))
          (setq pending (assoc-delete-all key pending))
          (when (eq (plist-get event :state) 'pending)
            (setq pending (append pending (list (cons key event))))))))
    (mapcar (lambda (pair)
              (list :kind (caar pair) :id (cdar pair) :status 'unknown
                    :reason "No terminal record was published; inspect shared project changes"))
            pending)))

(provide 'benedict-recovery)

;;; benedict-recovery.el ends here
