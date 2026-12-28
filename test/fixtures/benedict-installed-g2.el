;;; benedict-installed-g2.el --- Installed conversation composition checks -*- lexical-binding: t; -*-

;;; Code:

(defvar benedict-store-directory)
(defvar benedict-core-defer-function)

(defun benedict-installed-g2--bytes (directory)
  "Return sorted literal files in DIRECTORY."
  (mapcar (lambda (file)
            (cons (file-relative-name file directory)
                  (with-temp-buffer
                    (set-buffer-multibyte nil)
                    (insert-file-contents-literally file)
                    (buffer-string))))
          (sort (directory-files-recursively directory ".") #'string<)))

(defun benedict-installed-g2--tip (store text)
  "Find the tip in STORE whose visible history includes TEXT."
  (or (seq-find
       (lambda (tip)
         (seq-some (lambda (entry) (equal (benedict-entry-text entry) text))
                   (benedict-transcript-path
                    (benedict-store-load "legacy-workspace" :directory store :tip tip))))
       (benedict-store-snapshot-tips (benedict-store-snapshot "legacy-workspace" :directory store)))
      (error "No tip containing %s" text)))

(defun benedict-installed-g2--resume (tip resolution replacement model expected-root)
  "Interactively select TIP, RESOLUTION and REPLACEMENT with MODEL.
EXPECTED-ROOT is the missing root that must be shown before any model prompt."
  (let ((answers (list "legacy-workspace" "Continue" 'tip resolution))
        (model-calls 0))
    (prog1
        (cl-letf (((symbol-function 'display-buffer) (lambda (&rest _) nil))
                  ((symbol-function 'pop-to-buffer) (lambda (buffer &rest _) buffer))
                  ((symbol-function 'read-directory-name)
                   (lambda (&rest _) (should (equal resolution "Relocate")) replacement))
                  ((symbol-function 'benedict-models-read)
                   (lambda (&rest _) (cl-incf model-calls) model))
                  ((symbol-function 'completing-read)
                   (lambda (prompt collection &rest _)
                     (let ((answer (pop answers)))
                       (when (string-prefix-p "Project " prompt)
                         (should (string-search expected-root prompt)))
                       (if (eq answer 'tip)
                           (car (seq-find (lambda (pair)
                                            (equal (benedict-store-tip-cursor (cdr pair))
                                                   (benedict-store-tip-cursor tip)))
                                          collection))
                         answer)))))
          (call-interactively #'benedict-chat-resume-project-session))
      (should-not answers)
      (should (= model-calls (if (equal resolution "Cancel") 0 1))))))

(defun benedict-installed-g2-legacy (store branch restart)
  "Exercise BRANCH of captured pages in STORE, before or after RESTART."
  (let* ((benedict-store-directory store)
         (model (benedict-installed-artifacts--select-model))
         (root (format "/benedict-fixture/%s/" branch))
         (answer (if (eq branch 'alpha) "Alpha answer" "Beta answer"))
         (replacement (expand-file-name "replacement/" store))
         (benedict-installed-artifacts--queue nil)
         (benedict-core-defer-function
          (lambda (thunk) (setq benedict-installed-artifacts--queue
                                (append benedict-installed-artifacts--queue (list thunk)))))
         (tip (benedict-installed-g2--tip store (if restart "Legacy continued" answer)))
         (before (benedict-installed-g2--bytes store))
         session)
    (unless restart
      (make-directory replacement t)
      (setq before (benedict-installed-g2--bytes store))
      (should-not (benedict-installed-g2--resume tip "Cancel" replacement model root))
      (should (equal before (benedict-installed-g2--bytes store)))
      (let ((answers '("legacy-workspace" "Cancel")))
        (cl-letf (((symbol-function 'display-buffer) (lambda (&rest _) nil))
                  ((symbol-function 'benedict-models-read) (lambda (&rest _) (error "Unexpected model prompt")))
                  ((symbol-function 'completing-read) (lambda (&rest _) (pop answers))))
          (should-not (call-interactively #'benedict-chat-resume-project-session)))
        (should-not answers)
        (should (equal before (benedict-installed-g2--bytes store)))))
    (cl-letf (((symbol-function 'benedict-tool-execute)
               (lambda (&rest _) (error "Unexpected tool replay")))
              ((symbol-function 'make-process)
               (lambda (&rest _) (error "Unexpected process replay"))))
      (if restart
          (setq session (benedict-chat-resume-project-session
                         "legacy-workspace" :model model :tip tip))
        (setq session (benedict-installed-g2--resume
                       tip (if (eq branch 'alpha) "Relocate" "Detach") replacement model root)))
      (benedict-installed-artifacts--drain))
    (let ((buffer (benedict-chat-buffer-for-session session))
          (expected (and (eq branch 'alpha) (benedict-project-root replacement))))
      (should (equal (benedict-session-get session :benedict-project-root) expected))
      (should (eq (benedict-session-model session) model))
      (should-not (benedict-session-get session :benedict-eval-context))
      (should-not (benedict-provider-fake-requests (benedict-provider-fake-script-of model)))
      (with-current-buffer buffer
        (should (string-search answer (buffer-string)))
        (should-not (string-search (if (eq branch 'alpha) "Beta answer" "Alpha answer") (buffer-string))))
      (should (eq session (benedict-chat-resume-project-session
                           "legacy-workspace" :configure (lambda (_) (error "Reconfigured live session")))))
      (should (eq buffer (benedict-chat-buffer-for-session session)))
      (benedict-installed-artifacts--send-and-check
       session buffer (if restart "Legacy after restart" "Legacy continued"))
      (let* ((request (benedict-provider-fake-last-request (benedict-provider-fake-script-of model)))
             (tools (mapcar #'benedict-tool-id (plist-get request :tools))))
        (should (memq 'read-file tools))
        (should-not (memq 'eval-elisp tools))
        (should-not (string-search "Synthetic old prompt" (plist-get request :system-prompt))))
      (benedict-store-close-session session))))

(defvar benedict-installed-g2--configured 0)

(defun benedict-installed-g2-local-config (session)
  "Configure SESSION using ordinary locally defined code."
  (cl-incf benedict-installed-g2--configured)
  (benedict-distro-coding session)
  (setf (cl-struct-slot-value 'benedict-session 'tool-selection session) '(read-file))
  (setf (cl-struct-slot-value 'benedict-session 'system-prompt session)
        "Local named configuration"))

(defun benedict-installed-g2--exercise-directory (session model root restart)
  "Compare SESSION's chat, tool and MODEL request with ROOT across RESTART."
  (let* ((buffer (benedict-chat-buffer-for-session session))
         (directory-id (if restart "g2-directory-restart" "g2-directory"))
         (read-id (if restart "g2-read-restart" "g2-read"))
         (reply (if restart "Directory verified after restart" "Directory verified"))
         (file (expand-file-name "marker.txt" root))
         (tool (benedict-tool-create :id 'g2-directory :description "Report working directory"
                                     :parameters nil :sync t
                                     :handler (lambda (_) (benedict-tool-result :content default-directory))))
         (script (benedict-installed-coding--script
                  model `(((:tool-call g2-directory nil :id ,directory-id))
                          ((:tool-call read-file (:path ,file) :id ,read-id))
                          ((:text ,reply))))))
    (setf (cl-struct-slot-value 'benedict-session 'tool-selection session)
          (cons tool (benedict-session-tool-selection session)))
    (should (equal (buffer-local-value 'default-directory buffer) root))
    (dolist (entry (benedict-session-path session))
      (dolist (result (benedict-entry-tool-results entry))
        (should-not (member (plist-get result :id) (list directory-id read-id)))))
    (with-current-buffer buffer
      (should-not (string-search reply (buffer-string)))
      (benedict-chat-send "Read selected project"))
    (benedict-installed-artifacts--drain)
    (should (eq (benedict-session-state session) 'tool-wait))
    (benedict-installed-coding--click buffer "Approve once")
    (benedict-installed-artifacts--drain)
    (should (eq (benedict-session-state session) 'idle))
    (should (equal (plist-get (benedict-installed-coding--result session directory-id) :content) root))
    (should (equal (plist-get (benedict-installed-coding--value session read-id) :content)
                   "SELECTED PROJECT"))
    (let ((request (car (benedict-provider-fake-requests script))))
      (should (equal (benedict-model-id (plist-get request :model)) "installed-artifacts"))
      (should (string-search root (plist-get request :system-prompt))))
    (should (equal (benedict-entry-text (car (last (benedict-session-path session)))) reply))
    (with-current-buffer buffer (should (string-search reply (buffer-string))))))

(defun benedict-installed-g2-directory (restart)
  "Check interactive directory selection and a named local function across RESTART."
  (let* ((origin (file-name-as-directory (file-truename default-directory)))
         (chosen (expand-file-name "chosen/" origin))
         (model (benedict-installed-artifacts--select-model))
         (benedict-installed-artifacts--queue nil)
         (benedict-core-defer-function
          (lambda (thunk) (setq benedict-installed-artifacts--queue
                                (append benedict-installed-artifacts--queue (list thunk)))))
         (id-file (expand-file-name "g2-id" user-emacs-directory))
         (local-file (expand-file-name "g2-local-id" user-emacs-directory))
         session local)
    (make-directory chosen t)
    (setq chosen (file-name-as-directory (file-truename chosen)))
    (with-temp-file (expand-file-name "marker.txt" chosen) (insert "SELECTED PROJECT"))
    (if restart
        (setq session (benedict-chat-resume-project-session
                       (with-temp-buffer (insert-file-contents id-file) (buffer-string)) :model model))
      (cl-letf (((symbol-function 'read-directory-name) (lambda (&rest _) chosen))
                ((symbol-function 'benedict-models-read) (lambda (&rest _) model))
                ((symbol-function 'pop-to-buffer) (lambda (buffer &rest _) buffer)))
        (setq session (call-interactively #'benedict-chat-new-project-session)))
      (with-temp-file id-file (insert (benedict-session-id session))))
    (should-not (equal origin chosen))
    (benedict-installed-g2--exercise-directory session model chosen restart)
    (benedict-store-close-session session)
    (setq local (if restart
                    (benedict-chat-resume-project-session
                     (with-temp-buffer (insert-file-contents local-file) (buffer-string))
                     :model model :configure #'benedict-installed-g2-local-config)
                  (benedict-chat-new-project-session chosen model #'benedict-installed-g2-local-config)))
    (should (= benedict-installed-g2--configured 1))
    (unless restart (with-temp-file local-file (insert (benedict-session-id local))))
    (let* ((buffer (benedict-chat-buffer-for-session local))
           (reply (if restart "Local reply after restart" "Local reply"))
           (script (benedict-installed-coding--script model `(((:text ,reply))))))
      (with-current-buffer buffer
        (should-not (string-search reply (buffer-string)))
        (benedict-chat-send "Local configuration"))
      (benedict-installed-artifacts--drain)
      (let ((request (benedict-provider-fake-last-request script)))
        (should (equal (plist-get request :system-prompt) "Local named configuration"))
        (should (equal (mapcar #'benedict-tool-id (plist-get request :tools)) '(read-file))))
      (should (equal (benedict-entry-text (car (last (benedict-session-path local)))) reply))
      (with-current-buffer buffer (should (string-search reply (buffer-string)))))
    (benedict-store-close-session local)))

(provide 'benedict-installed-g2)
;;; benedict-installed-g2.el ends here
