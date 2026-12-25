;;; benedict-compact.el --- Reconstruct compacted context -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Scott Trinh
;; Author: Scott Trinh <scott@scotttrinh.com>
;; Version: 0.1.0
;; Package-Requires: ((emacs "29.1") (benedict "0.1.0") (benedict-store "0.1.0"))
;; Keywords: tools, convenience, ai
;; URL: https://github.com/scotttrinh/benedict

;;; Commentary:
;; Reconstruct published summary branches without modifying the transcript.

;;; Code:
(require 'cl-lib)
(require 'seq)
(require 'benedict-session)
(require 'benedict-store)

(defun benedict-compact--marker (entry)
  "Return ENTRY's store-validated summary metadata, or nil."
  (benedict-entry-meta-get entry :benedict-store-compaction))

(defun benedict-compact-summary-candidate-p (session)
  "Return non-nil if SESSION's active path may contain a summary.
This inexpensive check does not validate metadata or establish provenance."
  (seq-some (lambda (entry)
              (benedict-entry-meta-member entry :benedict-store-compaction))
            (benedict-session-path session)))

(defun benedict-compact--source-path (transcript &optional head)
  "Return uncompacted source history in validated TRANSCRIPT at HEAD.
Summary entries are omitted; their replaced ranges and suffixes are visited
once, in chronological order.  TRANSCRIPT must have been validated by the store."
  (let ((seen (make-hash-table :test #'equal)) result)
    (cl-labels ((visit (entry)
                  (let ((id (benedict-entry-id entry)))
                    (unless (gethash id seen)
                      (puthash id t seen)
                      (let ((metadata (benedict-compact--marker entry)))
                        (if metadata
                            (dolist (source-id (append (plist-get metadata :replaced-ids)
                                                       (plist-get metadata :suffix-ids)))
                              (visit (or (benedict-transcript-entry transcript source-id)
                                         (signal 'benedict-store-error
                                                 (list "Missing summary entry" source-id)))))
                          (push entry result)))))))
      (dolist (entry (benedict-transcript-path transcript head)) (visit entry)))
    (nreverse result)))

(defun benedict-compact-history-path (session)
  "Return SESSION's selected source history, including compacted entries.
Summary entries are omitted and source entries appear once.  For an unstored
session, return its ordinary path without interpreting summary metadata.
Signal `benedict-store-error' for invalid stored history."
  (let ((store (and (benedict-compact-summary-candidate-p session)
                    (benedict-store-for-session session))))
    (if (and (benedict-store-p store)
             (eq (benedict-store-transcript store) (benedict-session-transcript session)))
        (benedict-compact--source-path (benedict-store-validated-transcript store)
                                       (benedict-session-head session))
      (benedict-session-path session))))

(defun benedict-compact--reconstruct (entries session)
  "Reconstruct published summary branches in ENTRIES for SESSION.
Only records replayed from the attached store supply summary metadata and
retained entries.  Signal `benedict-store-error' on invalid stored history."
  (let ((store (and (benedict-compact-summary-candidate-p session)
                    (benedict-store-for-session session))))
    (if (not (and (benedict-store-p store)
                  (eq (benedict-store-transcript store)
                      (benedict-session-transcript session))))
        entries
      (let* ((tree (benedict-store-validated-transcript store))
             (path (benedict-session-path session))
             (by-id (make-hash-table :test #'equal))
             (seen (make-hash-table :test #'equal))
             result extras found)
        (dolist (entry entries)
          (if (and (benedict-entry-id entry)
                   (benedict-transcript-entry tree (benedict-entry-id entry)))
              (puthash (benedict-entry-id entry) entry by-id)
            (push entry extras)))
        (setq found
              (seq-some (lambda (entry)
                          (when-let* ((stored (benedict-transcript-entry
                                              tree (benedict-entry-id entry))))
                            (benedict-compact--marker stored)))
                        path))
        (if (not found) entries
          (cl-labels
              ((stored (id)
                 (or (benedict-transcript-entry tree id)
                     (signal 'benedict-store-error (list "Missing summary entry" id))))
               (emit (entry)
                 (let ((id (benedict-entry-id entry)))
                   (unless (gethash id seen)
                     (puthash id t seen)
                     (push entry result))))
               (inherited-notes (marker)
                 (let* ((metadata (benedict-compact--marker marker))
                        (notes (plist-get metadata :note-ids)))
                   (dolist (id (plist-get metadata :replaced-ids))
                     (let ((entry (stored id)))
                       (cond ((benedict-compact--marker entry) (inherited-notes entry))
                             ((member id notes) (emit entry)))))))
               (inherited-suffix (marker)
                 (let ((metadata (benedict-compact--marker marker)))
                   (dolist (id (plist-get metadata :replaced-ids))
                     (let ((entry (stored id)))
                       (when (benedict-compact--marker entry)
                         (inherited-suffix entry))))
                   (dolist (id (plist-get metadata :suffix-ids))
                     (let ((entry (stored id)))
                       (cond ((benedict-compact--marker entry) (expand-marker entry))
                             ((benedict-entry-context-p entry) (emit entry)))))))
               (expand-marker (marker)
                 (let ((metadata (benedict-compact--marker marker)))
                   (emit (if (benedict-entry-context-p marker) marker
                           (benedict-entry-with-meta marker :context t)))
                   (dolist (id (plist-get metadata :replaced-ids))
                     (let ((entry (stored id)))
                       (cond ((benedict-compact--marker entry) (inherited-notes entry))
                             ((member id (plist-get metadata :note-ids)) (emit entry)))))
                   (dolist (id (plist-get metadata :replaced-ids))
                     (let ((entry (stored id)))
                       (when (benedict-compact--marker entry)
                         (inherited-suffix entry))))
                   (dolist (id (plist-get metadata :suffix-ids))
                     (let ((entry (stored id)))
                       (cond ((benedict-compact--marker entry) (expand-marker entry))
                             ((benedict-entry-context-p entry) (emit entry))))))))
            (dolist (entry path)
              (let* ((id (benedict-entry-id entry))
                     (verified (benedict-transcript-entry tree id)))
                (cond ((and verified (benedict-compact--marker verified))
                       (expand-marker verified))
                      ((gethash id by-id) (emit (gethash id by-id))))))
            (append (nreverse extras) (nreverse result))))))))

(defun benedict-compact-context-path (session)
  "Return SESSION's reconstructed context path from validated store history.
Signal `benedict-store-error' for invalid stored history.  The transcript is
not modified.  In an unstored session, return the ordinary context path."
  (benedict-compact--reconstruct
   (seq-filter #'benedict-entry-context-p (benedict-session-path session)) session))

(defun benedict-compact-context-history (session)
  "Return SESSION's applicable context entries in chronological source order.
Only entries present in the reconstructed context are included; summary entries
are omitted.  Signal `benedict-store-error' for invalid stored history."
  (let ((applicable (make-hash-table :test #'equal)))
    (dolist (entry (benedict-compact-context-path session))
      (puthash (benedict-entry-id entry) t applicable))
    (seq-filter (lambda (entry) (gethash (benedict-entry-id entry) applicable))
                (benedict-compact-history-path session))))

(defun benedict-compact-attach (session &optional _root _settings)
  "Mutate SESSION by installing summary reconstruction and return SESSION.
The filter runs before ordinary project and skill filters and before budget."
  (benedict-session-add-hook session 'benedict-context-filter-functions
                             #'benedict-compact--reconstruct -1000)
  session)

(defun benedict-compact-detach (session &optional _root _settings)
  "Mutate SESSION by removing summary reconstruction and return SESSION."
  (benedict-session-remove-hook session 'benedict-context-filter-functions
                                #'benedict-compact--reconstruct)
  session)

(provide 'benedict-compact)
;;; benedict-compact.el ends here
