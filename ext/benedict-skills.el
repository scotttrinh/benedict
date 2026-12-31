;;; benedict-skills.el --- Agent Skill discovery and loading  -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Scott Trinh
;; Author: Scott Trinh <scott@scotttrinh.com>
;; Version: 0.1.0
;; Keywords: tools, convenience, ai
;; URL: https://github.com/scotttrinh/benedict

;;; Commentary:
;; Discover project and user Agent Skills, then load selected instructions as
;; durable, inert context.  Supporting files remain ordinary approved reads or
;; process inputs; this library never loads or evaluates skill code.

;;; Code:

(require 'cl-lib)
(require 'seq)
(require 'subr-x)
(require 'benedict-core)
(require 'benedict-project)
(require 'benedict-session)
(require 'benedict-tool)

(declare-function benedict-compact-history-path "benedict-compact" (session))
(declare-function benedict-compact-context-path "benedict-compact" (session))

(define-error 'benedict-skills-error "Benedict skills error" 'benedict-error)
(define-error 'benedict-skills-unknown "Unknown Benedict skill" 'benedict-skills-error)
(define-error 'benedict-skills-malformed "Malformed Benedict skill" 'benedict-skills-error)
(define-error 'benedict-skills-resource-error
  "Invalid Benedict skill resource" 'benedict-skills-error)

(defcustom benedict-skills-user-directory
  (expand-file-name "~/.agents/skills/")
  "Directory containing user Agent Skills.

Each immediate child directory is a skill and must contain `SKILL.md'."
  :type 'directory
  :group 'benedict)

(defcustom benedict-skills-front-matter-byte-limit 16384
  "Maximum bytes read while discovering one skill's YAML front matter."
  :type 'integer
  :group 'benedict)

(cl-defstruct (benedict-skill (:constructor benedict-skill--create) (:copier nil))
  "One discovered Agent Skill definition."
  (name nil :documentation "Skill name, taken from its directory basename.")
  (description nil :documentation "Short description parsed from `SKILL.md'.")
  (source nil :documentation "Origin symbol, either `project' or `user'.")
  (directory nil :documentation "Canonical absolute skill directory.")
  (file nil :documentation "Canonical absolute `SKILL.md' path.")
  (identity nil :documentation "SHA-256 identity of the literal `SKILL.md' bytes.")
  (body nil :documentation "Complete instruction text, populated only when loaded."))

(defconst benedict-skills--state-key :benedict-skills
  "Session property holding skill discovery and selection state.")

(defun benedict-skills--read-literal-bytes (file)
  "Return FILE's literal bytes or signal `benedict-skills-error'."
  (condition-case error
      (with-temp-buffer
        (set-buffer-multibyte nil)
        (insert-file-contents-literally file)
        (buffer-string))
    (file-error
     (signal 'benedict-skills-error
             (list "Cannot read skill instructions" file
                   (error-message-string error))))))

(defun benedict-skills--read-snapshot (file)
  "Return decoded text and literal-byte identity from one FILE snapshot.

The result is (TEXT . IDENTITY).  FILE is opened exactly once."
  (let* ((bytes (benedict-skills--read-literal-bytes file))
         (coding (or (detect-coding-string bytes t) 'utf-8))
         (text (decode-coding-string bytes coding)))
    (cons (substring-no-properties text) (secure-hash 'sha256 bytes))))

(defun benedict-skills--read-text (file)
  "Return FILE contents decoded by Emacs, or signal `benedict-skills-error'."
  (condition-case error
      (with-temp-buffer
        (insert-file-contents file)
        (buffer-substring-no-properties (point-min) (point-max)))
    (file-error
     (signal 'benedict-skills-error
             (list "Cannot read skill resource" file
                   (error-message-string error))))))

(defun benedict-skills--literal-identity (file)
  "Return SHA-256 identity of FILE's literal bytes.

Signal `benedict-skills-error' when FILE cannot be read."
  (secure-hash 'sha256 (benedict-skills--read-literal-bytes file)))

(defun benedict-skills--read-front-matter (file)
  "Return FILE's YAML front matter without consuming body bytes.

Read through the closing delimiter's newline one literal byte at a time and no
farther.  Signal `benedict-skills-malformed' if the opening delimiter is absent,
the closing delimiter is unterminated, or the header exceeds
`benedict-skills-front-matter-byte-limit'."
  (let (bytes line-bytes
        (offset 0)
        opening closed)
    (condition-case error
        (while (and (not closed)
                    (< offset benedict-skills-front-matter-byte-limit))
          (let ((byte (with-temp-buffer
                        (set-buffer-multibyte nil)
                        (insert-file-contents-literally file nil offset (1+ offset))
                        (buffer-string))))
            (when (string-empty-p byte)
              (signal 'benedict-skills-malformed
                      (list "SKILL.md has unterminated YAML front matter" file)))
            (push byte bytes)
            (push byte line-bytes)
            (setq offset (1+ offset))
            (when (= (aref byte 0) ?\n)
              (let ((line (apply #'concat (nreverse line-bytes))))
                (setq line-bytes nil)
                (if (not opening)
                    (if (member line '("---\n" "---\r\n"))
                        (setq opening t)
                      (signal 'benedict-skills-malformed
                              (list "SKILL.md has no YAML front matter" file)))
                  (when (member line '("---\n" "---\r\n"))
                    (setq closed t)))))))
      (file-error
       (signal 'benedict-skills-malformed
               (list "Cannot read SKILL.md front matter" file
                     (error-message-string error)))))
    (unless closed
      (signal 'benedict-skills-malformed
              (list "SKILL.md YAML front matter exceeds byte limit" file
                    benedict-skills-front-matter-byte-limit)))
    (decode-coding-string (apply #'concat (nreverse bytes)) 'utf-8)))

(defun benedict-skills--description (text file)
  "Parse and return Agent Skill description from TEXT in FILE.

Signal `benedict-skills-malformed' when YAML front matter or a nonempty
description is absent.  Quoted and block YAML values are deliberately rejected
instead of pretending to implement a general YAML parser."
  (unless (string-match
           (rx string-start "---" (* blank) line-end
               (group (*? anything))
               line-start "---" (* blank) line-end)
           text)
    (signal 'benedict-skills-malformed
            (list "SKILL.md has no YAML front matter" file)))
  (let ((front (match-string 1 text)))
    (unless (string-match (rx line-start "description:" (* blank)
                              (group (+ nonl)) line-end)
                          front)
      (signal 'benedict-skills-malformed
              (list "SKILL.md has no description" file)))
    (let ((description (string-trim (match-string 1 front))))
      (when (or (string-empty-p description)
                (member (substring description 0 1) '("|" ">")))
        (signal 'benedict-skills-malformed
                (list "SKILL.md description must be a plain scalar" file)))
      (if (and (> (length description) 1)
               (member (substring description 0 1) '("\"" "'"))
               (equal (substring description -1) (substring description 0 1)))
          (substring description 1 -1)
        description))))

(defun benedict-skills--scan-directory (directory source)
  "Return (SKILLS ERRORS) found below DIRECTORY for SOURCE."
  (let (skills errors)
    (when (file-directory-p directory)
      (dolist (child (sort (directory-files directory t directory-files-no-dot-files-regexp)
                           #'string<))
        (when (file-directory-p child)
          (let ((file (expand-file-name "SKILL.md" child)))
            (when (file-exists-p file)
              (condition-case error
                  (let* ((file (file-truename file))
                         (header (benedict-skills--read-front-matter file)))
                    (push (benedict-skill--create
                           :name (file-name-nondirectory (directory-file-name child))
                           :description (benedict-skills--description header file)
                           :source source :directory (file-name-directory file)
                           :file file)
                          skills))
                (error
                 (push (list :path file :source source
                             :message (error-message-string error)) errors))))))))
    (list (nreverse skills) (nreverse errors))))

(defun benedict-skills--state (session)
  "Return SESSION's skill state, creating it when absent."
  (or (benedict-session-get session benedict-skills--state-key)
      (benedict-session-put session benedict-skills--state-key
                            (list :skills nil :all nil :errors nil :selected nil))))

(defun benedict-skills-discover (session)
  "Refresh and return SESSION's available Agent Skills.

Project skills in ROOT/.agents/skills take deterministic precedence over user
skills with the same name.  A detached session discovers only user skills.
Within one source, lexically first directories win.
Malformed entries are omitted and reported by `benedict-skills-errors'."
  (let* ((state (benedict-skills--state session))
         (root (benedict-session-get session :benedict-project-root))
         (project (and root (benedict-skills--scan-directory
                             (expand-file-name ".agents/skills/" root) 'project)))
         (user-directory (or (benedict-session-get session
                                                   :benedict-skills-user-directory)
                             benedict-skills-user-directory))
         (user (benedict-skills--scan-directory user-directory 'user))
         names skills)
    (setf (plist-get state :all) (append (car project) (car user)))
    (dolist (skill (plist-get state :all))
      (unless (member (benedict-skill-name skill) names)
        (push (benedict-skill-name skill) names)
        (push skill skills)))
    (setf (plist-get state :skills) (nreverse skills)
          (plist-get state :errors) (append (cadr project) (cadr user)))
    (benedict-session-put session benedict-skills--state-key state)
    (copy-sequence (plist-get state :skills))))

(defun benedict-skills-errors (session)
  "Return malformed discovery records from SESSION's latest refresh."
  (copy-tree (plist-get (benedict-skills--state session) :errors)))

(defun benedict-skills-list (session)
  "Return persistence-safe summaries of skills available to SESSION."
  (mapcar (lambda (skill)
            (list :name (benedict-skill-name skill)
                  :description (benedict-skill-description skill)
                  :source (benedict-skill-source skill)))
          (benedict-skills-discover session)))

(defun benedict-skills--find (session name &optional source)
  "Return refreshed skill NAME from SESSION, optionally requiring SOURCE."
  (unless (or (null source) (memq source '(project user)))
    (signal 'benedict-skills-unknown (list name source)))
  (benedict-skills-discover session)
  (or (seq-find (lambda (skill)
                  (and (equal name (benedict-skill-name skill))
                       (or (null source) (eq source (benedict-skill-source skill)))))
                (if source
                    (plist-get (benedict-skills--state session) :all)
                  (plist-get (benedict-skills--state session) :skills)))
      (signal 'benedict-skills-unknown (list name source))))

(defun benedict-skills--origin (entry)
  "Return ENTRY's skill origin metadata, or nil."
  (benedict-entry-meta-get entry :benedict-skill))

(defun benedict-skills--canonical-root (root)
  "Return canonical ROOT with a trailing slash, or nil."
  (and root (file-name-as-directory (file-truename root))))

(defun benedict-skills--history-origins (session)
  "Return SESSION's context skill origins annotated with their historical roots."
  (let ((context (make-hash-table :test #'equal)) association result)
    (dolist (entry (benedict-project--context-history session))
      (puthash (benedict-entry-id entry) t context))
    (dolist (entry (if (fboundp 'benedict-compact-history-path)
                       (benedict-compact-history-path session)
                     (benedict-session-path session)))
      (setq association (benedict-project--advance-history-association association entry))
      (when-let* (((gethash (benedict-entry-id entry) context))
                  (origin (benedict-skills--origin entry)))
        (setq origin (copy-sequence origin))
        (when (and (eq (plist-get origin :source) 'project)
                   (not (plist-get origin :inactive))
                   (not (plist-member origin :root))
                   (plist-get association :seen))
          (setq origin (plist-put origin :root (plist-get association :root))))
        (push (cons (benedict-entry-id entry) origin) result)))
    (nreverse result)))

(defun benedict-skills--root-key (root)
  "Return absolute ROOT with a trailing slash without filesystem access."
  (and (benedict-project--history-root-value root)
       (if (string-suffix-p "/" root) root (concat root "/"))))

(defun benedict-skills--current-origin-p (session origin)
  "Return non-nil if ORIGIN belongs to SESSION's current project association."
  (if (not (eq (plist-get origin :source) 'project)) t
    (let ((root (benedict-session-get session :benedict-project-root)))
      (and root
           (if (plist-member origin :root)
               (let ((saved (benedict-skills--root-key (plist-get origin :root))))
                 (and saved
                      (or (equal saved (benedict-skills--root-key root))
                          (equal saved (benedict-skills--canonical-root root)))))
             (let ((directory (plist-get origin :directory)))
               (and (stringp directory)
                    (not (string-match-p (rx "/" (or "." "..") (or "/" string-end))
                                         directory))
                    (string-prefix-p (concat (benedict-skills--canonical-root root)
                                             ".agents/skills/")
                                     directory))))))))

(defun benedict-skills--selected-from-history (session)
  "Return newest skill origins from SESSION's history and pending events."
  (let* ((state (benedict-session-get session benedict-skills--state-key))
         (queue (benedict-session-get session benedict-project--context-queue-key))
         (pending (and (benedict-session-run session)
                       (eq (benedict-session-run session) (plist-get queue :run))
                       (mapcar (lambda (event) (car (nth 3 event)))
                               (seq-filter (lambda (event)
                                             (and (eq (car event) benedict-skills--state-key)
                                                  (eq (nth 1 event) state)
                                                  (eq (nth 2 event) #'benedict-skills--publish-event)))
                                           (plist-get queue :events)))))
         (origins (append pending (mapcar #'cdr (reverse (benedict-skills--history-origins session)))))
         names result)
    (dolist (origin origins)
      (when-let* ((name (plist-get origin :name)))
        (unless (member name names)
          (push name names)
          (push origin result))))
    (nreverse result)))

(defun benedict-skills--publish-event (session origin text)
  "Publish a skill ORIGIN and its event TEXT to SESSION."
  (benedict-session-note session text
                         (list :context t :source 'benedict-skills
                               :benedict-skill origin)))

(defun benedict-skills--event (session origin text)
  "Publish ORIGIN and TEXT to SESSION after any pending tool results."
  (let ((run (benedict-session-run session)))
    (if (and run (not (benedict-run-preparation-active run)))
        (benedict-project--queue-context session benedict-skills--state-key
                                         #'benedict-skills--publish-event origin text)
      (benedict-skills--publish-event session origin text))))

(defun benedict-skills--revocation-text (name)
  "Return the path-free removal text for skill NAME."
  (format "Skill %s is no longer selected. Earlier instructions for this skill are inactive." name))

(defun benedict-skills--removal-name (entry)
  "Return ENTRY's skill removal name, when it is a visible context note."
  (when (and (benedict-entry-note-p entry) (benedict-entry-context-p entry))
    (let* ((origin (benedict-skills--origin entry))
           (name (benedict-entry-meta-get entry :benedict-skill-revocation)))
      (or (and (plist-get origin :inactive) (stringp (plist-get origin :name))
               (plist-get origin :name))
          (and (stringp name)
               (equal (benedict-entry-content entry)
                      (benedict-entry-normalize-content (benedict-skills--revocation-text name)))
               name)))))

(defun benedict-skills--publish-revocation (session name)
  "Publish a path-free removal for skill NAME in SESSION."
  (benedict-session-note
   session (benedict-skills--revocation-text name)
   (list :context t :source 'benedict-skills :benedict-skill-revocation name)))

(defun benedict-skills--revoke-visible-context (session name)
  "Publish a path-free removal of NAME in SESSION after pending tool results."
  (let ((run (benedict-session-run session)))
    (if (and run (not (benedict-run-preparation-active run)))
        (benedict-project--queue-context session benedict-skills--state-key
                                         #'benedict-skills--publish-revocation name)
      (benedict-skills--publish-revocation session name))))

(defun benedict-skills--update-visible-context (active origin revocation)
  "Update ACTIVE with a visible skill ORIGIN or a REVOCATION name."
  (let ((name (or revocation (plist-get origin :name))))
    (when (stringp name)
      (if (or revocation (plist-get origin :inactive))
          (remhash name active)
        (puthash name origin active)))))

(defun benedict-skills--visible-context (session)
  "Return the active skill origins in SESSION's filtered context chronology."
  (let* ((active (make-hash-table :test #'equal))
         (queue (benedict-session-get session benedict-project--context-queue-key))
         (state (benedict-session-get session benedict-skills--state-key))
         (pending (and (benedict-session-run session)
                       (eq (benedict-session-run session) (plist-get queue :run))
                       (reverse (plist-get queue :events)))))
    (dolist (entry (benedict-skills--filter (benedict-project--context-history session) session))
      (benedict-skills--update-visible-context
       active (benedict-skills--origin entry) (benedict-skills--removal-name entry)))
    (dolist (event pending)
      (when (and (eq (car event) benedict-skills--state-key) (eq (nth 1 event) state))
        (cond ((eq (nth 2 event) #'benedict-skills--publish-revocation)
               (benedict-skills--update-visible-context active nil (car (nth 3 event))))
              ((eq (nth 2 event) #'benedict-skills--publish-event)
               (let ((origin (car (nth 3 event))))
                 (when (benedict-skills--current-origin-p session origin)
                   (benedict-skills--update-visible-context active origin nil)))))))
    active))

(defun benedict-skills--note (session skill text &optional changed)
  "Append SKILL instruction TEXT to SESSION, visibly marking CHANGED reloads."
  (let ((origin (list :name (benedict-skill-name skill)
                      :source (benedict-skill-source skill)
                      :directory (benedict-skill-directory skill)
                      :identity (benedict-skill-identity skill)
                      :root (and (eq (benedict-skill-source skill) 'project)
                                 (benedict-session-get session :benedict-project-root)))))
    (benedict-skills--event
     session origin
     (format "%sSkill instructions for %s from %s:%s\n\n%s"
             (if changed "Reloaded changed " "")
             (benedict-skill-name skill) (benedict-skill-file skill)
             (if changed " These supersede earlier instructions for this skill." "") text))))

(defun benedict-skills-load (session name &optional source)
  "Mutate SESSION by selecting skill NAME, optionally from SOURCE.

Return the selected `benedict-skill' with its complete inert BODY.  Loading
reads only `SKILL.md'; it never evaluates Lisp or runs bundled scripts.  SOURCE
may explicitly select `project' or `user', including a shadowed user skill.
Signal `benedict-skills-unknown' when the requested definition is unavailable,
or `benedict-skills-error' when its instructions cannot be read."
  (let* ((state (benedict-skills--state session))
         (skill (benedict-skills--find session name source))
         (snapshot (benedict-skills--read-snapshot (benedict-skill-file skill)))
         (text (car snapshot))
         (identity (cdr snapshot))
         (prior (seq-find (lambda (origin) (equal name (plist-get origin :name)))
                          (benedict-skills--selected-from-history session))))
    (setf (benedict-skill-body skill) text)
    (setf (benedict-skill-identity skill) identity)
    (unless (and prior
                 (not (plist-get prior :inactive))
                 (benedict-skills--current-origin-p session prior)
                 (eq (plist-get prior :source) (benedict-skill-source skill))
                 (equal (plist-get prior :directory) (benedict-skill-directory skill))
                 (equal (plist-get prior :identity) identity))
      (benedict-skills--note session skill text (and prior t)))
    (setf (alist-get name (plist-get state :selected) nil nil #'equal) skill)
    (benedict-session-put session benedict-skills--state-key state)
    skill))

(defun benedict-skills--restore-origin (session origin)
  "Restore SESSION's selected skill from ORIGIN only at its original directory."
  (when (benedict-skills--current-origin-p session origin)
    (let* ((name (plist-get origin :name))
           (source (plist-get origin :source))
           (skill (benedict-skills--find session name source)))
      (when (equal (benedict-skill-directory skill) (plist-get origin :directory))
        (benedict-skills-load session name source)))))

(defun benedict-skills--origin-matches-skill-p (origin skill)
  "Return non-nil if ORIGIN describes SKILL's source, directory, and identity."
  (and (eq (plist-get origin :source) (benedict-skill-source skill))
       (equal (plist-get origin :directory) (benedict-skill-directory skill))
       (equal (plist-get origin :identity) (benedict-skill-identity skill))))

(defun benedict-skills-selected (session)
  "Return SESSION's selected skills with loaded instruction bodies.

This persistence-safe seam is intended for later explicit child-session
selection; it does not copy other extension state.  Only selections on the
current branch are returned.  Signal `benedict-store-error' for invalid history."
  (let ((origins (benedict-skills--selected-from-history session)))
    (seq-filter
     (lambda (skill)
       (let ((origin (seq-find (lambda (item)
                                 (equal (benedict-skill-name skill) (plist-get item :name)))
                               origins)))
         (and origin (not (plist-get origin :inactive))
              (benedict-skills--current-origin-p session origin)
              (benedict-skills--origin-matches-skill-p origin skill))))
     (mapcar #'cdr (copy-sequence (plist-get (benedict-skills--state session) :selected))))))

(defun benedict-skills-resource-path (session name relative &optional source)
  "Return canonical supporting resource RELATIVE to skill NAME.

SESSION supplies the discovered definitions.  SOURCE optionally selects a
shadowed definition.  Signal
`benedict-skills-resource-error' if RELATIVE is absolute, escapes the selected
skill directory through components or symlinks, or does not name a regular
file."
  (when (file-name-absolute-p relative)
    (signal 'benedict-skills-resource-error (list "Resource must be relative" relative)))
  (let* ((selected (seq-find
                    (lambda (skill)
                      (and (equal name (benedict-skill-name skill))
                           (or (null source)
                               (eq source (benedict-skill-source skill)))))
                    (benedict-skills-selected session)))
         (_ (or selected
                (signal 'benedict-skills-resource-error
                        (list "Skill is not actively selected" name source))))
         (current (condition-case error
                      (benedict-skills--find session name
                                             (benedict-skill-source selected))
                    (benedict-skills-error
                     (signal 'benedict-skills-resource-error (cdr error)))))
         (current-identity
          (condition-case error
              (benedict-skills--literal-identity (benedict-skill-file current))
            (benedict-skills-error
             (signal 'benedict-skills-resource-error (cdr error)))))
         (_ (unless (and (equal (benedict-skill-directory selected)
                                (benedict-skill-directory current))
                         (equal (benedict-skill-identity selected)
                                current-identity))
              (signal 'benedict-skills-resource-error
                      (list "Selected skill instructions are stale" name source))))
         (skill selected)
         (directory (file-name-as-directory (file-truename (benedict-skill-directory skill))))
         (path (file-truename (expand-file-name relative directory))))
    (unless (and (file-regular-p path) (file-in-directory-p path directory))
      (signal 'benedict-skills-resource-error
              (list "Resource is missing or outside the skill directory" relative)))
    path))

(defun benedict-skills--filter (entries session)
  "Remove foreign project skill events from ENTRIES for SESSION."
  (let ((origins (benedict-skills--history-origins session)))
    (seq-remove
     (lambda (entry)
       (when-let* ((origin (or (cdr (assoc (benedict-entry-id entry) origins))
                               (benedict-skills--origin entry))))
         (not (benedict-skills--current-origin-p session origin))))
     entries)))

(defun benedict-skills--request-visibility (session entries)
  "Return visible origins and their ordered names in SESSION's ENTRIES."
  (let ((origins (benedict-skills--history-origins session))
        (visible (make-hash-table :test #'equal)) names)
    (dolist (entry entries)
      (let* ((origin (or (cdr (assoc (benedict-entry-id entry) origins))
                         (benedict-skills--origin entry)))
             (name (plist-get origin :name)))
        (benedict-skills--update-visible-context
         visible origin (benedict-skills--removal-name entry))
        (when (and (stringp name) (not (member name names)))
          (push name names))))
    (cons visible (nreverse names))))

(defun benedict-skills--stale-visible-names (visibility selected)
  "Return names in VISIBILITY that are not among SELECTED skills."
  (let ((visible (car visibility)) (selected (mapcar #'benedict-skill-name selected)))
    (seq-filter (lambda (name) (and (gethash name visible) (not (member name selected))))
                (cdr visibility))))

(defun benedict-skills--tool-boundary-safe-p (entries boundary)
  "Return non-nil if BOUNDARY in ENTRIES does not split a tool call and result."
  (cl-labels ((visible-p (entry)
                (or (not (benedict-entry-note-p entry)) (benedict-entry-context-p entry)))
              (call-ids (entry)
                (when (and entry (benedict-entry-assistant-p entry)
                           (not (memq (benedict-entry-meta-get entry :stop-reason) '(error aborted))))
                  (mapcar (lambda (block) (plist-get block :id)) (benedict-entry-tool-calls entry)))))
    (let ((left (reverse (seq-filter #'visible-p (seq-take entries boundary))))
          (right (seq-filter #'visible-p (seq-drop entries boundary)))
          left-results right-results)
      (while (and left (benedict-entry-tool-result-p (car left)))
        (dolist (block (benedict-entry-tool-results (pop left)))
          (push (plist-get block :id) left-results)))
      (while (and right (benedict-entry-tool-result-p (car right)))
        (dolist (block (benedict-entry-tool-results (pop right)))
          (push (plist-get block :id) right-results)))
      (let ((left-calls (call-ids (car left)))
            (right-calls (call-ids (car right))))
        (not (or (seq-some (lambda (id) (member id left-calls)) right-results)
                 (seq-some (lambda (id) (and (not (member id left-calls))
                                             (member id right-calls)))
                           left-results)))))))

(defun benedict-skills--reconstructed-context (session)
  "Return SESSION's reconstructed context with project and skill privacy filters."
  (let ((context (if (fboundp 'benedict-compact-context-path)
                     (benedict-compact-context-path session)
                   (seq-filter #'benedict-entry-context-p (benedict-session-path session)))))
    (when (memq #'benedict-project--filter-instructions
                (benedict-session-hook-functions session 'benedict-context-filter-functions))
      (setq context (benedict-project--filter-instructions context session)))
    (benedict-project--order-context-events (benedict-skills--filter context session) session)))

(defun benedict-skills--restore-event (context entries event)
  "Restore EVENT in ENTRIES according to reconstructed CONTEXT.
Signal `benedict-skills-error' if ordering or tool pairs make placement unsafe."
  (let* ((ranks (make-hash-table :test #'equal))
         (id (benedict-entry-id event)) (index 0) target retained
         original-position original-entry (original-count 0))
    (dolist (entry context)
      (puthash (benedict-entry-id entry) index ranks)
      (cl-incf index))
    (setq target (gethash id ranks))
    (unless target
      (signal 'benedict-skills-error (list "Missing skill event in source history")))
    (setq index 0)
    (dolist (entry entries)
      (if (equal id (benedict-entry-id entry))
          (progn
            (unless (benedict-entry-note-p entry)
              (signal 'benedict-skills-error (list "Skill event ID collides with user content")))
            (cl-incf original-count)
            (unless original-position
              (setq original-position index original-entry entry)))
        (push entry retained)
        (cl-incf index)))
    (setq retained (nreverse retained))
    (let ((lower 0) (upper (length retained)) (index 0) anchored)
      (dolist (entry retained)
        (when-let* ((rank (gethash (benedict-entry-id entry) ranks)))
          (cond ((< rank target) (setq lower (1+ index) anchored t))
                ((> rank target) (setq upper (min upper index) anchored t))))
        (cl-incf index))
      (when (or (and (not anchored) (null original-position)) (> lower upper))
        (signal 'benedict-skills-error (list "Cannot restore skill event in reordered context")))
      (unless (and original-position (<= lower original-position upper))
        (when (seq-some (lambda (entry) (not (gethash (benedict-entry-id entry) ranks)))
                        (seq-take (seq-drop retained lower) (- upper lower)))
          (signal 'benedict-skills-error (list "Cannot place skill event among unanchored entries"))))
      (let ((position (if (and original-position (<= lower original-position upper))
                          original-position
                        (if (< upper (length retained)) upper lower))))
        (unless (benedict-skills--tool-boundary-safe-p retained position)
          (signal 'benedict-skills-error (list "Skill event would split tool calls and results")))
        (if (and (= original-count 1) (equal position original-position)
                 (equal (benedict-entry-content original-entry) (benedict-entry-content event))
                 (equal (benedict-skills--origin original-entry) (benedict-skills--origin event))
                 (equal (benedict-skills--removal-name original-entry)
                        (benedict-skills--removal-name event)))
            entries
          (append (seq-take retained position) (list event) (seq-drop retained position)))))))

(defun benedict-skills--restore-events (context entries &optional selections)
  "Place durable removals from CONTEXT in ENTRIES, and retained SELECTIONS if non-nil.
Do not mutate either argument.  Signal `benedict-skills-error' if placement is unsafe."
  (when entries
    (dolist (entry context)
      (when (or (benedict-skills--removal-name entry)
                (and selections (benedict-skills--origin entry)
                     (seq-some (lambda (item) (equal (benedict-entry-id item) (benedict-entry-id entry)))
                               entries)))
        (setq entries (benedict-skills--restore-event context entries entry)))))
  entries)

(defun benedict-skills--reconcile-request-entries (session entries)
  "Reconcile visible ENTRIES with SESSION's selected skills."
  (let* ((context (benedict-skills--reconstructed-context session))
         (history (reverse context)))
    (setq entries (benedict-skills--restore-events context entries))
    (dolist (name (benedict-skills--stale-visible-names
                   (benedict-skills--request-visibility session entries)
                   (benedict-skills-selected session)))
      (let ((removal (seq-find (lambda (entry)
                                 (equal (benedict-skills--removal-name entry) name))
                               history)))
        (unless removal
          (setq removal (benedict-skills--publish-revocation session name)
                context (benedict-skills--reconstructed-context session)))
        (setq entries (benedict-skills--restore-event context entries removal)))))
  entries)

(defun benedict-skills--request-content-valid-p (session entries)
  "Return non-nil when skill event content in ENTRIES matches SESSION's history."
  (let ((source (make-hash-table :test #'equal)))
    (dolist (entry (benedict-project--context-history session))
      (when (or (benedict-skills--origin entry)
                (benedict-entry-meta-member entry :benedict-skill-revocation))
        (puthash (benedict-entry-id entry) entry source)))
    (seq-every-p
     (lambda (entry)
       (let ((original (gethash (benedict-entry-id entry) source)))
         (if original
             (and (benedict-entry-note-p entry) (benedict-entry-context-p entry)
                  (equal (benedict-entry-content entry) (benedict-entry-content original)))
           (not (benedict-skills--origin entry)))))
     entries)))

(defun benedict-skills--guard-request (session request)
  "Reject REQUEST when SESSION's final skill context is unsafe."
  (let* ((entries (plist-get request :entries))
         (visibility (benedict-skills--request-visibility session entries))
         (visible (car visibility))
         (selected (benedict-skills-selected session)))
    (when (or (/= (length entries) (length (benedict-skills--filter entries session)))
              (not (benedict-skills--request-content-valid-p session entries))
              (not (equal entries
                          (benedict-skills--restore-events
                           (benedict-skills--reconstructed-context session) entries t)))
              (benedict-skills--stale-visible-names visibility selected)
              (seq-some (lambda (skill)
                          (let ((origin (gethash (benedict-skill-name skill) visible)))
                            (not (and origin (benedict-skills--origin-matches-skill-p origin skill)))))
                        selected))
      (signal 'benedict-skills-error (list "Prepared skill context is inconsistent")))))

(defun benedict-skills--refresh (session)
  "Refresh SESSION's selections and reconcile its visible skill chronology."
  (let ((selected (copy-tree (benedict-skills--selected-from-history session))))
    (setf (plist-get (benedict-skills--state session) :selected) nil)
    (dolist (origin selected)
      (unless (condition-case nil
                  (benedict-skills--restore-origin session origin)
                ((benedict-skills-error file-error) nil))
        (unless (plist-get origin :inactive)
          (let ((removed (plist-put (copy-sequence origin) :inactive t)))
            (benedict-skills--event
             session removed
             (format "Skill %s is unavailable or relocated. Its earlier instructions are no longer active."
                     (plist-get origin :name)))))))
    (let ((visible (benedict-skills--visible-context session))
          (active (mapcar #'benedict-skill-name (benedict-skills-selected session))))
      (dolist (origin selected)
        (let ((name (plist-get origin :name)))
          (when (and (stringp name) (gethash name visible) (not (member name active)))
            (benedict-skills--revoke-visible-context session name)
            (remhash name visible)))))))

(defun benedict-skills--prepare (request next _fail)
  "Refresh selected skills before passing REQUEST to NEXT."
  (let* ((session benedict-current-session)
         (before (benedict-session-head session)))
    (benedict-project--publish-context session)
    (benedict-skills--refresh session)
    (unless (equal before (benedict-session-head session))
      (let* ((path (benedict-session-path session))
             (new (if before
                      (cdr (seq-drop-while
                            (lambda (entry) (not (equal (benedict-entry-id entry) before)))
                            path))
                    path)))
        (setq request (copy-sequence request))
        (plist-put request :entries
                   (append (plist-get request :entries)
                           (seq-filter (lambda (entry)
                                         (or (benedict-skills--origin entry)
                                             (benedict-entry-meta-get entry :benedict-skill-revocation)))
                                       new)))))
    (setq request (copy-sequence request))
    (plist-put request :entries
               (benedict-skills--reconcile-request-entries
                session (benedict-skills--filter (plist-get request :entries) session)))
    (funcall next request))
  nil)

(defun benedict-skills--route-resource (invocation next)
  "Resolve a resource INVOCATION path before passing it to NEXT.

The exact canonical path is added for terminal approval review."
  (if (eq (or (and (benedict-invocation-tool invocation)
                   (benedict-tool-id (benedict-invocation-tool invocation)))
              (benedict-invocation-name invocation))
          'read-skill-resource)
      (condition-case error
          (let* ((source (when-let* ((value (benedict-tool-arg invocation :source)))
                           (intern value)))
                 (path (benedict-skills-resource-path
                        benedict-current-session
                        (benedict-tool-arg invocation :name)
                        (benedict-tool-arg invocation :relative) source))
                 (arguments (copy-sequence (benedict-invocation-arguments invocation))))
            (funcall next (benedict-invocation-with
                           invocation :arguments (plist-put arguments :path path))))
        (error (funcall next (benedict-tool-blocked
                              invocation (error-message-string error)))))
    (funcall next invocation)))

(defun benedict-skills-attach (session root settings)
  "Attach Agent Skill discovery to SESSION using durable SETTINGS.

ROOT is the captured project directory, or nil for user skills only.  SETTINGS
accepts `:selected', a list of names, and `:user-directory'.  Restore a durable
selection only when its current definition remains at its recorded directory;
missing or relocated definitions remain inactive historical data.  Return SESSION."
  (unless (benedict-session-get session :benedict-project-root)
    (benedict-session-put session :benedict-project-root root))
  (let ((benedict-skills-user-directory
         (or (plist-get settings :user-directory) benedict-skills-user-directory)))
    (benedict-session-put session :benedict-skills-user-directory
                          benedict-skills-user-directory)
    (benedict-skills-discover session)
    (benedict-skills--refresh session)
    (dolist (name (plist-get settings :selected))
      (benedict-skills-load session name)))
  (benedict-session-add-hook session 'benedict-context-filter-functions
                             #'benedict-skills--filter)
  (benedict-session-add-hook session 'benedict-context-filter-functions
                             #'benedict-project--order-context-events 100)
  (benedict-session-add-hook session 'benedict-request-prepare-functions
                             #'benedict-skills--prepare -90)
  (benedict-session-add-hook session 'benedict-request-execution-guard-functions
                             #'benedict-skills--guard-request most-positive-fixnum)
  (benedict-session-add-hook session 'benedict-tool-dispatch-functions
                             #'benedict-skills--route-resource)
  (benedict-project--install-context-queue session)
  session)

(defun benedict-skills-detach (session _root _settings)
  "Detach Agent Skill runtime state from SESSION and return SESSION."
  (benedict-session-remove-hook session 'benedict-context-filter-functions
                                #'benedict-skills--filter)
  (benedict-session-remove-hook session 'benedict-request-prepare-functions
                                #'benedict-skills--prepare)
  (benedict-session-remove-hook session 'benedict-request-execution-guard-functions
                                #'benedict-skills--guard-request)
  (benedict-session-remove-hook session 'benedict-tool-dispatch-functions
                                #'benedict-skills--route-resource)
  (benedict-session-put session benedict-skills--state-key nil)
  session)

(defun benedict-skills--tool-result (thunk)
  "Call THUNK and return a structured tool result, converting every signal."
  (condition-case error
      (let ((value (funcall thunk)))
        (benedict-tool-result :content (prin1-to-string value) :meta value))
    (error (benedict-tool-result-error (error-message-string error)
                                       (list :condition (car error))))))

(benedict-deftool list-skills :label "List skills"
  :description "Refresh and list project and user Agent Skills with source and description."
  :parameters nil :sync t
  :handler (lambda (_invocation)
             (benedict-skills--tool-result
              (lambda () (benedict-skills-list benedict-current-session)))))

(benedict-deftool load-skill :label "Load skill"
  :description "Explicitly select and load inert SKILL.md instructions; never runs bundled code."
  :parameters '((name :type string :required t) (source :type string)) :sync t
  :handler (lambda (invocation)
             (benedict-skills--tool-result
              (lambda ()
                (let ((skill (benedict-skills-load
                              benedict-current-session
                              (benedict-tool-arg invocation :name)
                              (when-let* ((source (benedict-tool-arg invocation :source)))
                                (intern source)))))
                  (list :name (benedict-skill-name skill)
                        :source (benedict-skill-source skill)
                        :instructions (benedict-skill-body skill)))))))

(let ((tool (benedict-deftool read-skill-resource :label "Read skill resource"
              :description "Resolve and read one relative regular file inside an explicitly selected skill directory."
              :parameters '((name :type string :required t) (relative :type string :required t)
                            (source :type string)) :sync t
              :handler (lambda (invocation)
                         (benedict-skills--tool-result
                          (lambda ()
                            (let* ((source (when-let* ((value (benedict-tool-arg invocation :source)))
                                             (intern value)))
                                   (path (benedict-skills-resource-path
                                          benedict-current-session
                                          (benedict-tool-arg invocation :name)
                                          (benedict-tool-arg invocation :relative) source)))
                              (unless (equal path (benedict-tool-arg invocation :path))
                                (signal 'benedict-skills-resource-error
                                        (list "Resource path was not approved" path)))
                              (list :path path :content (benedict-skills--read-text path)))))))))
  ;; `benedict-skills--route-resource' injects the canonical `:path' after
  ;; model invocation for approval review, so keep execution open to it.
  (setf (benedict-tool-schema tool)
        (plist-put (benedict-tool-schema tool) :additionalProperties t)))

(provide 'benedict-skills)
;;; benedict-skills.el ends here
