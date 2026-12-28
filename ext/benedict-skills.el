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

(defun benedict-skills--selected-from-history (session)
  "Return newest applicable skill origins from SESSION's source history."
  (let (names result)
    (dolist (entry (reverse (benedict-project--context-history session)))
      (when-let* ((origin (benedict-skills--origin entry))
                  (name (plist-get origin :name)))
        (unless (member name names)
          (push name names)
          (push origin result))))
    (nreverse result)))

(defun benedict-skills--note (session skill text &optional changed)
  "Append SKILL instruction TEXT to SESSION, visibly marking CHANGED reloads."
  (let ((origin (list :name (benedict-skill-name skill)
                      :source (benedict-skill-source skill)
                      :directory (benedict-skill-directory skill)
                      :identity (benedict-skill-identity skill))))
    (benedict-session-note
     session
     (format "%sSkill instructions for %s from %s:\n\n%s"
             (if changed "Reloaded changed " "")
             (benedict-skill-name skill) (benedict-skill-file skill) text)
     (list :context t :source 'benedict-skills :benedict-skill origin))))

(defun benedict-skills-load (session name &optional source)
  "Select and load skill NAME into SESSION, optionally from SOURCE.

Return the selected `benedict-skill' with its complete inert BODY.  Loading
reads only `SKILL.md'; it never evaluates Lisp or runs bundled scripts.  SOURCE
may explicitly select `project' or `user', including a shadowed user skill.
Signal `benedict-skills-unknown' when the requested definition is unavailable."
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
                 (eq (plist-get prior :source) (benedict-skill-source skill))
                 (equal (plist-get prior :directory) (benedict-skill-directory skill))
                 (equal (plist-get prior :identity) identity))
      (benedict-skills--note session skill text (and prior t)))
    (setf (alist-get name (plist-get state :selected) nil nil #'equal) skill)
    (benedict-session-put session benedict-skills--state-key state)
    skill))

(defun benedict-skills--restore-origin (session origin)
  "Restore SESSION's selected skill from ORIGIN only at its original directory."
  (let* ((name (plist-get origin :name))
         (source (plist-get origin :source))
         (skill (benedict-skills--find session name source)))
    (when (equal (benedict-skill-directory skill) (plist-get origin :directory))
      (benedict-skills-load session name source))))

(defun benedict-skills-selected (session)
  "Return SESSION's selected skills with loaded instruction bodies.

This persistence-safe seam is intended for later explicit child-session
selection; it does not copy other extension state."
  (mapcar #'cdr (copy-sequence (plist-get (benedict-skills--state session) :selected))))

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
  "Replace skill notes in ENTRIES with SESSION's current selected notes."
  (let ((ordinary (seq-remove #'benedict-skills--origin entries)) notes)
    (dolist (skill (benedict-skills-selected session))
      (when-let* ((entry
                   (seq-find
                    (lambda (candidate)
                      (let ((origin (benedict-skills--origin candidate)))
                        (and origin
                             (equal (benedict-skill-name skill) (plist-get origin :name))
                             (eq (benedict-skill-source skill) (plist-get origin :source))
                             (equal (benedict-skill-directory skill) (plist-get origin :directory))
                             (equal (benedict-skill-identity skill)
                                    (plist-get origin :identity)))))
                    (reverse (benedict-project--context-history session)))))
        (push entry notes)))
    (append (nreverse notes) ordinary)))

(defun benedict-skills--prepare (request next _fail)
  "Refresh selected skills before passing REQUEST to NEXT."
  (let* ((session benedict-current-session)
         (selected (copy-tree (benedict-skills--selected-from-history session))))
    ;; Reconstruct executable state from current files every time.  A selected
    ;; definition that vanished or became malformed stays only in history.
    (setf (plist-get (benedict-skills--state session) :selected) nil)
    (dolist (origin selected)
      (condition-case nil
          (benedict-skills--restore-origin session origin)
        ((benedict-skills-error file-error) nil)))
    (setq request (copy-sequence request))
    (plist-put request :entries
               (benedict-skills--filter (plist-get request :entries) session))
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
    (setf (plist-get (benedict-skills--state session) :selected) nil)
    (dolist (origin (benedict-skills--selected-from-history session))
      (condition-case nil
          (benedict-skills--restore-origin session origin)
        ((benedict-skills-error file-error) nil)))
    (dolist (name (plist-get settings :selected))
      (benedict-skills-load session name)))
  (benedict-session-add-hook session 'benedict-context-filter-functions
                             #'benedict-skills--filter)
  (benedict-session-add-hook session 'benedict-request-prepare-functions
                             #'benedict-skills--prepare -90)
  (benedict-session-add-hook session 'benedict-tool-dispatch-functions
                             #'benedict-skills--route-resource)
  session)

(defun benedict-skills-detach (session _root _settings)
  "Detach Agent Skill runtime state from SESSION and return SESSION."
  (benedict-session-remove-hook session 'benedict-context-filter-functions
                                #'benedict-skills--filter)
  (benedict-session-remove-hook session 'benedict-request-prepare-functions
                                #'benedict-skills--prepare)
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

(benedict-deftool read-skill-resource :label "Read skill resource"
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
                  (list :path path :content (benedict-skills--read-text path)))))))

(provide 'benedict-skills)
;;; benedict-skills.el ends here
