;;; benedict-log-test.el --- Tests for level-gated logging  -*- lexical-binding: t; -*-

;;; Commentary:

;; A logger is easy to write and easy to write wrongly, and both of its wrong
;; versions are quiet.  These tests pin the three claims the rest of the system
;; makes about this one.
;;
;; The two thresholds are independent.  `benedict-http' traces every SSE frame,
;; and the whole reason that is affordable is that recording and echoing are
;; separate decisions.  A logger where one threshold governs both is a logger
;; whose useful level cannot be left on.
;;
;; The level macros do not evaluate their arguments when the level is off.  If
;; they did, a disabled trace would still cost a `format' of a payload, once
;; per frame, and the level would be a filter on output rather than on work.
;; `benedict-log-level-gating-and-lazy-arguments' asserts it directly
;; by putting a side effect in an argument.
;;
;; The ring is bounded and says so.  A history that silently loses its old end
;; is worse than one that admits to it, because the thing being debugged is
;; usually whatever happened first.

;;; Code:

(require 'ert)
(require 'test-helper)

(defmacro benedict-log-test--with-log (&rest body)
  "Evaluate BODY with an empty ring, recording everything and echoing nothing.
The ring, both thresholds, and the limit are global, so a test that left
one changed would change what the next test means."
  (declare (indent 0) (debug body))
  `(let ((benedict-log--records nil)
         (benedict-log--length 0)
         (benedict-log--dropped 0)
         (benedict-log-level 'trace)
         (benedict-log-echo-level nil)
         (benedict-log-limit 500))
     ,@body))

(defun benedict-log-test--messages ()
  "Return the messages of every retained record, oldest first."
  (mapcar (lambda (record) (plist-get record :message))
          (benedict-log-history)))

;;;; The thresholds are independent

(ert-deftest benedict-log-records-and-echoes-on-separate-thresholds ()
  "Recording at `debug' while echoing at `error' must keep both records."
  (benedict-log-test--with-log
    (let ((echoed nil))
      (cl-letf (((symbol-function 'message)
                 (lambda (format &rest args) (push (apply #'format format args) echoed))))
        (let ((benedict-log-level 'debug)
              (benedict-log-echo-level 'error))
          (benedict-log-debug "quiet %d" 1)
          (benedict-log-error "loud %d" 2)))
      (should (equal (benedict-log-test--messages) '("quiet 1" "loud 2")))
      (should (equal (mapcar (lambda (line) (string-suffix-p "loud 2" line)) echoed)
                     '(t))))))

;;;; Level gating

(ert-deftest benedict-log-level-gating-and-lazy-arguments ()
  "Nil disables all records; filtered levels do not evaluate their arguments."
  (dolist (case '((warn warn ("error" "warning") 0)
                  (disabled nil nil 0)
                  (trace trace ("error" "warning" "info" "trace 1") 1)))
    (ert-info ((symbol-name (car case)))
      (benedict-log-test--with-log
        (let ((benedict-log-level (nth 1 case))
              (evaluated 0))
          (benedict-log-error "error")
          (benedict-log-warn "warning")
          (benedict-log-info "info")
          (benedict-log-trace "trace %d" (cl-incf evaluated))
          (should (equal (benedict-log-test--messages) (nth 2 case)))
          (should (= evaluated (nth 3 case))))))))

(ert-deftest benedict-log-signals-on-an-unknown-level ()
  "An unknown level is a programming error and says so."
  (should-error (benedict-log-record 'verbose "nope") :type 'benedict-error))

;;;; The ring

(ert-deftest benedict-log-ring-retains-filters-and-clears ()
  "History is chronological and bounded; filtering and clear preserve its contract."
  (benedict-log-test--with-log
    (let ((benedict-log-limit 3))
      (dotimes (index 5)
        (benedict-log-info "record %d" index))
      (ert-info ("bounded chronological history")
        (should (equal (benedict-log-test--messages)
                       '("record 2" "record 3" "record 4")))
        (should (= (benedict-log-dropped) 2)))
      (benedict-log-error "bad")
      (benedict-log-debug "chatty")
      (ert-info ("history filter")
        (should (equal (mapcar (lambda (record) (plist-get record :message))
                               (benedict-log-history 'warn))
                       '("bad"))))
      (ert-info ("clear")
        (should (= (benedict-log-dropped) 4))
        (benedict-log-clear)
        (should-not (benedict-log-history))
        (should (= (benedict-log-dropped) 0))))))

(ert-deftest benedict-log-lines-are-readable ()
  "`benedict-log-lines' is for a human or an agent, not for a parser."
  (benedict-log-test--with-log
    (benedict-log-warn "something happened")
    (let ((line (car (benedict-log-lines))))
      (should (string-match-p "\\`[0-9][0-9]:[0-9][0-9]:[0-9][0-9]\\." line))
      (should (string-match-p "warn" line))
      (should (string-suffix-p "something happened" line)))))

(provide 'benedict-log-test)

;;; benedict-log-test.el ends here
