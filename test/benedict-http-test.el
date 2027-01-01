;;; benedict-http-test.el --- Tests for the curl transport  -*- lexical-binding: t; -*-

;;; Commentary:

;; This suite never opens a socket.  The framer is a pure function of bytes,
;; the request is a file curl would have read, and the outcome is a header dump
;; curl would have written, so all three are testable with no service and no
;; credential.
;;
;; The property tested hardest is CHUNK-SPLIT INVARIANCE.  A streaming parser
;; is correct on the chunking it happened to be developed against and wrong on
;; every other one, and the wrong version fails in production as a truncated
;; word or a JSON payload that will not parse -- never as a crash.  Each
;; recorded fixture is therefore replayed through the framer at chunk sizes
;; from one byte upward, and every replay must produce one identical event
;; sequence.  One byte at a time is not a silly extreme: it is the only size
;; that exercises every possible boundary, including the one inside a CRLF.
;;
;; Three assertions correspond to specific defects in the transport that
;; preceded the reset, and each is written to fail if that defect returns:
;;
;;   `benedict-http-sse-field-grammar' -- the predecessor's field
;;   parser ended in a fallback that swept any unrecognized line into the data
;;   payload.  A server that also sends `id:' lines, which the SSE grammar
;;   explicitly allows, would have produced JSON that does not parse.
;;
;;   `benedict-http-outcome-represents-headers-and-body' -- the predecessor
;;   reported a hardcoded 200 whenever curl exited zero, which cannot tell a
;;   200 from a 204 and cannot see a redirect at all.
;;
;;   `benedict-http-keeps-the-request-off-the-command-line' -- headers went to
;;   curl as process arguments, which puts a bearer token in `ps' output for
;;   every local user for as long as the request runs.

;;; Code:

(require 'ert)
(require 'test-helper)

(defconst benedict-http-test-fixtures
  '("openai-responses-text.sse"
    "openai-responses-tool-call.sse"
    "openai-responses-reasoning-summary.sse"
    "openai-responses-no-reasoning.sse"
    "openai-responses-tool-result-continuation.sse")
  "Recorded streams replayed through the framer.
Every one of these is real captured output from Vercel AI Gateway; see
test/fixtures/README.md for which model produced each.")

(defconst benedict-http-test-chunk-sizes '(1 2 3 7 13 64 997 65536)
  "Chunk sizes each fixture is replayed at.
One byte splits every CRLF, every field name, and every frame boundary;
65536 delivers most fixtures whole.  The sizes between are coprime with
nothing in particular, which is the point.")

(defun benedict-http-test--replay (text &optional size)
  "Return the events framed out of TEXT, delivered SIZE bytes at a time.
SIZE defaults to the whole of TEXT.  Each event is a cons of its type and
its payload.  The parser is flushed afterwards, as the transport flushes
it in the sentinel, so this replays a whole response rather than a
prefix of one."
  (let* ((events nil)
         (parser (benedict-http-sse-parser
                  (lambda (type data) (push (cons type data) events))))
         (size (or size (max 1 (length text))))
         (position 0)
         (length (length text)))
    (while (< position length)
      (funcall parser (substring text position (min length (+ position size))))
      (setq position (+ position size)))
    (funcall parser nil)
    (nreverse events)))

(defun benedict-http-test--data-lines (text)
  "Return how many `data:' lines TEXT contains."
  (cl-count-if (lambda (line) (string-prefix-p "data:" line))
               (split-string text "\n")))

(defmacro benedict-http-test--quietly (&rest body)
  "Evaluate BODY with the log recording nothing and echoing nothing."
  (declare (indent 0) (debug body))
  `(let ((benedict-log-level nil)
         (benedict-log-echo-level nil))
     ,@body))

;;;; Exit criterion: a recorded stream frames identically at any chunking

(ert-deftest benedict-http-frames-recorded-streams ()
  "Recorded fixtures yield valid JSON events regardless of chunk boundaries.

Checking JSON catches unknown fields folded into otherwise correctly counted
payloads.  Every chunking must yield the same events as a whole stream."
  (dolist (fixture benedict-http-test-fixtures)
    (ert-info (fixture)
      (let* ((text (benedict-test-fixture-contents fixture))
             (events (benedict-http-test--replay text)))
        (should (= (length events) (benedict-http-test--data-lines text)))
        (should (equal (car (car events)) "response.created"))
        (should (equal (car (car (last events))) "response.completed"))
        (dolist (event events)
          (should (json-parse-string (cdr event))))
        (dolist (size benedict-http-test-chunk-sizes)
          (ert-info ((format "%d-byte chunks" size))
            (should (equal (benedict-http-test--replay text size) events))))))))

;;;; SSE field handling

(ert-deftest benedict-http-sse-field-grammar ()
  "Frame known fields, line endings, and incomplete events per the SSE grammar."
  (dolist (case '((unknown-fields
                   ": a comment\nid: 42\nretry: 3000\nx-vendor: whatever\nevent: tick\ndata: {\"n\":1}\n\n"
                   (("tick" . "{\"n\":1}")))
                  (joined-data "data: one\ndata: two\ndata:\n\n" ((nil . "one\ntwo\n")))
                  (one-space "data:  padded\n\n" ((nil . " padded")))
                  (no-space "data:tight\n\n" ((nil . "tight")))
                  (crlf "event: tick\r\ndata: {\"n\":1}\r\n\r\n" (("tick" . "{\"n\":1}")))
                  (cr "event: tick\rdata: {\"n\":1}\r\r" (("tick" . "{\"n\":1}")))
                  (lf "event: tick\ndata: {\"n\":1}\n\n" (("tick" . "{\"n\":1}")))
                  (event-without-data "event: ping\n\n" nil)
                  (comment-only ": keepalive\n\n" nil)
                  (empty-data "data:\n\n" nil)
                  (partial "data: whole\n\ndata: partial\n" ((nil . "whole")))
                  (missing-event "data: bare\n\n" ((nil . "bare")))))
    (ert-info ((symbol-name (car case)))
      (should (equal (benedict-http-test--replay (nth 1 case)) (nth 2 case))))))

(ert-deftest benedict-http-defers-ambiguous-trailing-carriage-returns ()
  "A trailing CR waits for a possible LF or for the transport's flush."
  (dolist (case '((split-crlf "data: one\r" "\ndata: two\r\n\r\n"
                   ((nil . "one\ntwo")))
                  (bare-cr-flush "event: tick\rdata: {\"n\":1}\r\r" nil
                   (("tick" . "{\"n\":1}")))))
    (ert-info ((symbol-name (car case)))
      (let* ((events nil)
             (parser (benedict-http-sse-parser
                      (lambda (type data) (push (cons type data) events)))))
        (funcall parser (nth 1 case))
        (should-not events)
        (funcall parser (nth 2 case))
        (should (equal (nreverse events) (nth 3 case)))))))

;;;; What curl is asked to do

(defvar benedict-http-test--capture nil
  "What the stubbed `make-process' saw, as a plist.")

(defun benedict-http-test--make-process (&rest arguments)
  "Record ARGUMENTS instead of running curl.  Return a stand-in process."
  (let* ((command (plist-get arguments :command))
         (config (nth 2 command)))
    (setq benedict-http-test--capture
          (list :command command
                :config-file config
                :config (benedict-http-test--file-contents config)
                :modes (file-modes config))))
  'benedict-http-test--process)

(defun benedict-http-test--file-contents (file)
  "Return the contents of FILE as a string."
  (with-temp-buffer
    (insert-file-contents file)
    (buffer-string)))

(defmacro benedict-http-test--with-stubbed-curl (&rest body)
  "Evaluate BODY with curl stubbed out; return what it would have been sent.

The result is a plist of `:command', `:config', `:modes', and `:stdin'.
`benedict-http-timeout' is bound to nil so that no stall timer outlives
the test -- there is no process for it to kill and no sentinel to disarm
it, and a timer that fires during a later test is a hard failure to read."
  (declare (indent 0) (debug body))
  `(let ((benedict-http-test--capture nil)
         (benedict-http-timeout nil))
     (benedict-http-test--quietly
       (cl-letf (((symbol-function 'make-process)
                  #'benedict-http-test--make-process)
                 ((symbol-function 'process-send-string)
                  (lambda (_process text)
                    (setq benedict-http-test--capture
                          (plist-put benedict-http-test--capture :stdin text))))
                 ((symbol-function 'process-send-eof) #'ignore))
         ,@body))
     (benedict-http-test--clean-up benedict-http-test--capture)
     benedict-http-test--capture))

(defun benedict-http-test--clean-up (capture)
  "Delete the temporary files the request in CAPTURE created.
Nothing ran, so no sentinel deleted them."
  (let ((config (plist-get capture :config))
        (start 0))
    (while (string-match "\"\\(/[^\"]*benedict-http-[^\"]*\\)\"" (or config "") start)
      (ignore-errors (delete-file (match-string 1 config)))
      (setq start (match-end 0))))
  (when-let* ((file (plist-get capture :config-file)))
    (ignore-errors (delete-file file))))

(ert-deftest benedict-http-keeps-the-request-off-the-command-line ()
  "Nothing but a config file path may appear in curl's arguments.

A header passed as a process argument is readable by every other process
on the machine, which for an `Authorization' header means the API key is
readable by every other process on the machine."
  (let* ((capture (benedict-http-test--with-stubbed-curl
                    (benedict-http-stream
                     "https://example.invalid/v1/responses"
                     :method "POST"
                     :headers '(("Authorization" . "Bearer sk-secret-value"))
                     :body "{\"model\":\"m\"}"
                     :on-event #'ignore :on-end #'ignore)))
         (command (plist-get capture :command))
         (config (plist-get capture :config)))
    (should (= (length command) 3))
    (should (equal (nth 1 command) "--config"))
    (should-not (seq-find (lambda (argument)
                            (string-match-p "sk-secret-value" argument))
                          command))
    (should (string-match-p "sk-secret-value" config))
    ;; `make-temp-file' creates mode 600; assert it rather than assume it,
    ;; since the whole argument above depends on it.
    (should (equal (plist-get capture :modes) #o600))
    (should (equal (plist-get capture :stdin) "{\"model\":\"m\"}"))))

(ert-deftest benedict-http-sends-the-body-on-standard-input ()
  "A body is read from stdin, so its size is not an argument-length limit."
  (let ((config (plist-get (benedict-http-test--with-stubbed-curl
                             (benedict-http-stream "https://example.invalid/"
                                                   :body "{}"
                                                   :on-event #'ignore
                                                   :on-end #'ignore))
                           :config)))
    (should (string-match-p "^--data-binary @-$" config)))
  (let ((config (plist-get (benedict-http-test--with-stubbed-curl
                             (benedict-http-stream "https://example.invalid/"
                                                   :method "GET"
                                                   :on-event #'ignore
                                                   :on-end #'ignore))
                           :config)))
    (should-not (string-match-p "--data-binary" config))))

(ert-deftest benedict-http-asks-for-an-event-stream-only-when-streaming ()
  (let ((streaming (plist-get (benedict-http-test--with-stubbed-curl
                                (benedict-http-stream "https://example.invalid/"
                                                      :on-event #'ignore
                                                      :on-end #'ignore))
                              :config))
        (plain (plist-get (benedict-http-test--with-stubbed-curl
                            (benedict-http-request "https://example.invalid/"
                                                   :on-end #'ignore))
                          :config)))
    (should (string-match-p "Accept: text/event-stream" streaming))
    (should-not (string-match-p "text/event-stream" plain))))

(ert-deftest benedict-http-defaults-the-method-to-the-presence-of-a-body ()
  (let ((with-body (plist-get (benedict-http-test--with-stubbed-curl
                                (benedict-http-stream "https://example.invalid/"
                                                      :body "{}"
                                                      :on-event #'ignore
                                                      :on-end #'ignore))
                              :config))
        (without (plist-get (benedict-http-test--with-stubbed-curl
                              (benedict-http-stream "https://example.invalid/"
                                                    :on-event #'ignore
                                                    :on-end #'ignore))
                            :config)))
    (should (string-match-p "^--request \"POST\"$" with-body))
    (should (string-match-p "^--request \"GET\"$" without))))

(ert-deftest benedict-http-quotes-values-curl-would-otherwise-misread ()
  "A quote, a backslash, or a newline in a header must survive the config file."
  (should (equal (benedict-http--quote "plain") "\"plain\""))
  (should (equal (benedict-http--quote "a\"b") "\"a\\\"b\""))
  (should (equal (benedict-http--quote "a\\b") "\"a\\\\b\""))
  (should (equal (benedict-http--quote "a\nb") "\"a\\nb\""))
  ;; A newline written literally would end the config line and turn the rest
  ;; of the value into an option curl does not have.
  (should-not (string-match-p "\n" (benedict-http--quote "a\nb"))))

(ert-deftest benedict-http-names-curl-when-it-cannot-be-found ()
  "A missing system dependency reports itself; it does not signal.

Curl is a system dependency package.el has no vocabulary
for, so the failure has to name the binary and the variable that points
at it."
  (benedict-http-test--quietly
    (let ((benedict-http-curl-program "benedict-definitely-not-curl")
          (result 'unset))
      (let ((cancel (benedict-http-stream "https://example.invalid/"
                                          :on-event #'ignore
                                          :on-end (lambda (r) (setq result r)))))
        (should (functionp cancel)))
      (should (eq (plist-get result :reason) 'no-curl))
      (should (string-match-p "benedict-definitely-not-curl"
                              (plist-get result :error)))
      (should (string-match-p "benedict-http-curl-program"
                              (plist-get result :error))))))

;;;; What curl reported

(defun benedict-http-test--outcome (exit body headers &optional stderr sse)
  "Return the result plist for a run that wrote HEADERS, BODY, and STDERR.
EXIT is curl's exit status and SSE marks the request as streaming."
  (let ((header-file (make-temp-file "benedict-http-test-head-"))
        (stderr-file (make-temp-file "benedict-http-test-err-")))
    (unwind-protect
        (progn
          (write-region (or headers "") nil header-file nil 'silent)
          (write-region (or stderr "") nil stderr-file nil 'silent)
          (benedict-http-test--quietly
            (benedict-http--outcome exit body header-file stderr-file sse)))
      (delete-file header-file)
      (delete-file stderr-file))))

(ert-deftest benedict-http-outcome-represents-headers-and-body ()
  "Report the final status, normalized headers and appropriate response body."
  (dolist (case '((no-content 0 "" "HTTP/2 204 \r\ncontent-length: 0\r\n\r\n" nil
                   (:status 204 :headers (("content-length" . "0")) :body ""))
                  (http-error 22 "{\"error\":\"nope\"}"
                   "HTTP/1.1 404 Not Found\r\ncontent-type: application/json\r\n\r\n" nil
                   (:status 404 :headers (("content-type" . "application/json"))
                    :body "{\"error\":\"nope\"}"))
                  (header-case 0 "" "HTTP/2 429 \r\nRetry-After: 30\r\n\r\n" nil
                   (:status 429 :headers (("retry-after" . "30")) :body ""))
                  (last-header-block 0 ""
                   "HTTP/1.1 100 Continue\r\n\r\nHTTP/1.1 200 OK\r\ncontent-type: text/event-stream\r\n\r\n" nil
                   (:status 200 :headers (("content-type" . "text/event-stream")) :body ""))
                  (stream-success 0 "ignored" "HTTP/2 200 \r\n\r\n" t
                   (:status 200 :headers nil))
                  (stream-error 22 "{\"error\":1}" "HTTP/2 500 \r\n\r\n" t
                   (:status 500 :headers nil :body "{\"error\":1}"))))
    (ert-info ((symbol-name (car case)))
      (should (equal (benedict-http-test--outcome
                      (nth 1 case) (nth 2 case) (nth 3 case) nil (nth 4 case))
                     (nth 5 case))))))

(ert-deftest benedict-http-reports-a-transport-failure-with-curls-reason ()
  "With no status line there was no response, so curl's own message is all there is."
  (let ((result (benedict-http-test--outcome
                 7 "" ""
                 "curl: (7) Failed to connect to localhost port 1")))
    (should-not (plist-member result :status))
    (should (eq (plist-get result :reason) 'process))
    (should (equal (plist-get result :exit) 7))
    (should (string-match-p "could not connect to host" (plist-get result :error)))
    (should (string-match-p "Failed to connect" (plist-get result :error)))))

(ert-deftest benedict-http-reports-an-unknown-exit-code-by-number ()
  (let ((result (benedict-http-test--outcome 91 "" "" "")))
    (should (string-match-p "91" (plist-get result :error)))))

;;;; Finishing exactly once

(defun benedict-http-test--request (&rest keys)
  "Return a request for a test URL with KEYS."
  (apply #'benedict-http--request-create :url "https://example.invalid/" keys))

(ert-deftest benedict-http-reports-transient-failures-immediately ()
  "Streaming and ordinary requests deliver the first failure without a timer."
  (dolist (send '(benedict-http-stream benedict-http-request))
    (dolist (failure '((:status 503) (:error "connection failed" :reason process :exit 7)))
      (ert-info ((format "%s: %S" send failure))
        (let ((benedict-http-result-filter-functions nil)
              delivered)
          (cl-letf (((symbol-function 'benedict-http-available-p) (lambda () t))
                    ((symbol-function 'benedict-http--start)
                     (lambda (request) (benedict-http--sentinel request 'curl)))
                    ((symbol-function 'process-status) (lambda (_) 'exit))
                    ((symbol-function 'process-exit-status) (lambda (_) 7))
                    ((symbol-function 'benedict-http--outcome) (lambda (&rest _) failure))
                    ((symbol-function 'run-at-time) (lambda (&rest _) (ert-fail "Unexpected timer"))))
            (funcall send "https://example.invalid/"
                     :on-end (lambda (result) (push result delivered)))
            (should (equal delivered (list failure)))))))))

(ert-deftest benedict-http-does-not-rearm-timeout-after-synchronous-completion ()
  "The sentinel can finish a request while Emacs is writing the body."
  (let ((request (benedict-http-test--request :process 'curl :timeout 10)))
    (cl-letf (((symbol-function 'process-send-string)
               (lambda (_process _body) (benedict-http--finish request '(:status 503))))
              ((symbol-function 'process-live-p) (lambda (_) nil))
              ((symbol-function 'run-at-time) (lambda (&rest _) (ert-fail "Unexpected timer"))))
      (benedict-http--send-body request 'curl "{}")
      (should (benedict-http--request-finished request)))))

(ert-deftest benedict-http-result-filters-compose-before-delivery ()
  "Each filter sees the prior result and the caller sees only the final value."
  (let ((benedict-http-result-filter-functions
         (list (lambda (result) (plist-put result :first t))
               (lambda (result)
                 (should (plist-get result :first))
                 (plist-put result :second t))))
        delivered)
    (benedict-http--finish
     (benedict-http-test--request :on-end (lambda (result) (setq delivered result)))
     '(:status 503))
    (should (equal delivered '(:status 503 :first t :second t)))))

(ert-deftest benedict-http-calls-its-callback-exactly-once ()
  "A second completion cannot deliver another terminal result."
  (let* ((calls 0)
         (request (benedict-http-test--request
                   :on-end (lambda (_result) (cl-incf calls)))))
    (benedict-http--finish request '(:status 200))
    (benedict-http--finish request '(:status 200))
    (should (= calls 1))))

(ert-deftest benedict-http-does-not-call-its-callback-after-cancelling ()
  "Cancelling is the caller saying it stopped caring, not a failure to report."
  (let* ((calls 0)
         (request (benedict-http-test--request
                   :on-end (lambda (_result) (cl-incf calls)))))
    (benedict-http-test--quietly
      (benedict-http--cancel request)
      (benedict-http--cancel request)
      (benedict-http--finish request '(:status 200)))
    (should (= calls 0))))

(provide 'benedict-http-test)

;;; benedict-http-test.el ends here
