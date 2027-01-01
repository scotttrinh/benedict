;;; benedict-session.el --- Sessions, hooks, and hook scoping  -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Scott Trinh

;; Author: Scott Trinh <scott@scotttrinh.com>
;; Keywords: tools, convenience, ai
;; URL: https://github.com/scotttrinh/benedict

;; This file is not part of GNU Emacs.

;;; Commentary:

;; A session is one conversation: a transcript, the model it is talking to, the
;; tools it may call, its queues, and its hooks.  It is the thing every hook
;; receives and every extension scopes itself to.
;;
;; The hook variables of SPEC-001 4.4 are defined here rather than in
;; `benedict-core' -- a refinement of the module map in 3.2, made because every
;; hook is scoped by a session and the scoping mechanism is this file's.
;; Putting the variables with the reducer that fires them would mean the session
;; could not announce a fork without requiring the reducer, and the reducer
;; already requires the session.  Firing a hook is not owning it.  Nothing is
;; lost for a reader: SPEC-001 10.2 makes `apropos' on "benedict-.*-functions"
;; the way these are found, and it does not care which file they live in.
;;
;; Two scoping mechanisms, because one image holds several sessions and a
;; project-local extension loaded for one project must not intercept tool calls
;; in another:
;;
;;   - Session-local hook lists.  Every hook run concatenates the global list
;;     first and the session's own list second.  `add-hook' DEPTH orders
;;     functions within each scope; it never sorts across these scopes.
;;   - `benedict-current-session', bound around every hook invocation, so a
;;     GLOBALLY registered function can discriminate without every extension
;;     author being forced to thread a session argument.
;;
;; A local negative depth therefore cannot precede a global hook.  Policy
;; functions whose order is coupled must be installed together in the
;; appropriate scope.  These hooks compose scoped policy, but do not establish
;; an isolation boundary against image-wide Elisp.
;;
;; Buffer-local hooks are the tempting Emacs-native answer and are wrong here:
;; headless sessions have no buffer, and binding the correct buffer around every
;; asynchronous dispatch is fragile.  Extension callbacks that outlive a hook
;; invocation must capture their SESSION lexically; this dynamic binding does
;; not follow arbitrary timers created by extension code.
;;
;; See SPEC-001 4.1, 4.4, and 4.4.1.

;;; Code:

(require 'cl-lib)
(require 'seq)
(require 'subr-x)
(require 'benedict)
(require 'benedict-message)
(require 'benedict-tool)
(require 'benedict-provider)

;;;; Errors

(define-error 'benedict-session-error
  "Benedict session error"
  'benedict-error)

;;;; The current session

(defvar benedict-current-session nil
  "Session bound at Benedict extension boundaries, or nil outside them.

Bound dynamically around every hook, filter, dispatch-chain step, and handler
entry.  Observation hooks receive the session directly.  Transform and
dispatch hooks read this variable when they need to distinguish between
sessions:

  (defun my-approvals--dispatch (invocation next)
    (if (benedict-session-get benedict-current-session :trusted)
        (funcall next invocation)
      (my-approvals--confirm invocation next)))

Do not set this variable.  Bind it only when implementing a hook runner.
The binding does not follow arbitrary timers created by extension code, so
callbacks that outlive the hook invocation must capture their SESSION
lexically.")

;;;; Hooks -- observation

;; Run with every function called and every return value ignored.

(defvar benedict-run-start-functions nil
  "Functions called when a run begins, with one argument, the session.
A run is the sequence of turns from a submit until the session returns to
the `idle' state.  Return values are ignored.")

(defvar benedict-run-end-functions nil
  "Functions called when a run ends, with one argument, the session.
The session is already in `idle', but the ending run remains attached while
observers are attempted once.  Submissions made reentrantly are queued instead
of replacing that run.  Read `benedict-session-stop-reason' to distinguish
completed, vetoed, failed, and aborted outcomes.  Return values are ignored.")
(defvar benedict-turn-end-functions nil
  "Functions called when a turn ends, with (SESSION ENTRY RESULTS).

ENTRY is the assistant entry that turn produced.  RESULTS is the list of
`benedict-tool-result-value' objects its tool calls returned, in call order,
and is nil for a turn that called no tools.  Terminal failure cleanup attempts
this notification once for a started turn.  Return values are ignored.")

(defvar benedict-turn-start-functions nil
  "Functions called when a turn begins, with one argument, the session.
A turn is one assistant message plus the tool results it produced.
Return values are ignored.")


(defvar benedict-entry-start-functions nil
  "Functions called when an entry begins, with (SESSION ENTRY).

For a streamed assistant entry, functions run when the stream opens, before the
entry has content or an id.  Use the entry object's identity until
`benedict-entry-end-functions' runs.  For other entries, functions run
immediately before append.  Return values are ignored.")

(defvar benedict-entry-update-functions nil
  "Functions called as a streamed entry grows, with (SESSION ENTRY INDEX DELTA).

INDEX is the changed content block's position.  DELTA is the text just added.
ENTRY has already been mutated, so renderers should read block INDEX from ENTRY
instead of accumulating DELTA.  Return values are ignored.")

(defvar benedict-entry-end-functions nil
  "Functions called when an entry is complete, with (SESSION ENTRY).

Functions run after append, when ENTRY has an id and is the transcript head.
Failed and aborted streams also produce a terminal entry and call these
functions.  Stores use this hook to persist completed entries.  Return values
are ignored.")

(defvar benedict-head-change-functions nil
  "Functions called when the transcript head moves, with (SESSION OLD-ID NEW-ID).

Functions run for explicit head moves, including forks, but not for append;
`benedict-entry-end-functions' reports append.  Stores use this hook to persist
the selected branch, and renderers use it to update branch controls.  Return
values are ignored.")

(defvar benedict-tool-start-functions nil
  "Functions called before a tool call is dispatched, with (SESSION INVOCATION).

Functions run before `benedict-tool-dispatch-functions', so they observe calls
that a dispatch filter later denies.  Return values are ignored; use a dispatch
filter to block a call.")

(defvar benedict-tool-end-functions nil
  "Functions called when a tool call finishes, with (SESSION INVOCATION RESULT).

INVOCATION is the final, possibly rewritten call.  RESULT is its
`benedict-tool-result-value', including a result produced for a denied or
unknown tool.  Return values are ignored.")

(defvar benedict-state-change-functions nil
  "Functions called on every run-state transition, with (SESSION OLD NEW).

OLD and NEW are the state symbols `idle', `provider-wait',
`tool-dispatch', `tool-wait', and `stopping'.  Return values are
ignored.")

(defvar benedict-queue-change-functions nil
  "Functions called when queued input changes, with one argument, the session.
Functions run after steering or follow-up input is enqueued, after
`benedict-session-queue-apply' changes the queues (once per call), after the
reducer drains input into the transcript, and after `benedict-session-abort'
discards queued input.  Read the new state with `benedict-session-queue-list'
or `benedict-session-queue-count'.  Operations that change nothing notify
nobody.  Return values are ignored.  An error in one function is reported as
a warning and does not prevent later functions from running.")

;;;; Hooks -- veto

(defvar benedict-continue-predicate-functions nil
  "Functions asked whether a run should stop, with one argument, the session.

Called at every turn boundary.  The first non-nil return value stops the run
after the current turn and becomes `benedict-session-stop-reason'.  Return a
string or symbol that explains the reason.  Nil means no opinion.

A veto does not discard queued input.  A steering or follow-up message still
continues the run.")

;;;; Hooks -- transform

;; Filter chains.  Each function takes the value being transformed as its first
;; argument and returns a replacement.  A function that returns nil returns nil;
;; there is no "no opinion" convention here, so a filter that declines to act
;; must return its input unchanged.

(defvar benedict-context-filter-functions nil
  "Functions that transform the entries sent to a provider, as (ENTRIES SESSION).

Each function receives the previous function's output and must return a list of
canonical `benedict-entry' objects.  Use this hook for compaction, injection,
and pruning.  Wire-format conversion happens later in the API adapter.

The transcript itself is not modified; this shapes one request.")

(defvar benedict-request-filter-functions nil
  "Functions that transform an outgoing request, as (REQUEST MODEL SESSION).

Each returns a replacement request plist and is passed the previous
function's output.  REQUEST is the canonical plist described by
`benedict-provider-stream', not a wire payload.")

(defvar benedict-request-prepare-functions nil
  "Asynchronous filter chain preparing a canonical request before dispatch.

Each function receives (REQUEST NEXT FAIL).  It may call NEXT immediately with
a replacement request, retain NEXT and call it later, or call FAIL with Elisp
condition data.  It may return a cancellation thunk for work it started.  NEXT
and FAIL share one once-only completion: the first call wins.  A cancellation
thunk is called when the run is aborted or otherwise invalidated while that
function is holding the chain.  Return nil when there is no work to cancel;
returning a retained NEXT or FAIL continuation is invalid because any returned
function is treated as cancellation.

Use this hook for work that must finish before a provider request, such as
model-assisted compaction.  Ordinary synchronous context and request shaping
belongs in `benedict-context-filter-functions' and
`benedict-request-filter-functions'.  The kernel supplies no compaction policy.")

(defvar benedict-operation-context-functions nil
  "Synchronous wrappers around the final request or tool operation.

Each function receives (SESSION NEXT) and calls the zero-argument NEXT once while
its operation context is active.  NEXT returns the operation's value, including
nil; wrapper return values are ignored.  These run after asynchronous
preparation or dispatch resumes, immediately around request
dispatch or tool execution.  NEXT must be called exactly once before the wrapper
returns.  If it is not called, or if it exits nonlocally and the wrapper catches
that exit and returns, signal `benedict-session-error'.  Errors follow the owning
chain's failure path; an error after NEXT cannot undo an operation already run.")

(defvar benedict-tool-result-filter-functions nil
  "Functions that transform a tool result, as (RESULT INVOCATION).

Each returns a replacement `benedict-tool-result-value' and is passed the
previous function's output.  Truncation, redaction, and result
summarizing live here.")

;;;; Hooks -- asynchronous intercept

(defvar benedict-request-execution-guard-functions nil
  "Synchronous guards called as (SESSION REQUEST) immediately before dispatch.
REQUEST is the final validated request after preparation, borrowed read-only.
Return values are ignored; a guard signals to prevent the provider stream from
starting.  Guards must not perform effects and may invalidate the run, which
prevents dispatch.")

(defvar benedict-tool-execution-guard-functions nil
  "Synchronous guards called as (SESSION INVOCATION) immediately before execution.
Return values are ignored.  A guard signals to prevent the handler from running;
its condition stops the owning run.  Guards must not perform effects and may
also be called earlier when an asynchronous authorization is resolved.")

(defvar benedict-tool-dispatch-functions nil
  "Filter chain around tool dispatch, each function taking (INVOCATION NEXT).

A function may:

  allow             (funcall next invocation)
  modify and allow  (funcall next (benedict-invocation-with invocation ...))
  deny              (funcall next (benedict-tool-blocked invocation \"reason\"))
  reroute           (funcall next (benedict-invocation-with invocation
                                    :tool a-tool-that-runs-it-elsewhere))
  suspend           hold NEXT and call it later, from a callback

A function suspends the run by retaining NEXT and calling it later.  NEXT must
be called exactly once; until then, the run remains suspended.  An error in
the chain stops the owning run, including when a retained NEXT resumes it.

Return values are ignored -- the chain advances through NEXT.  The
`benedict-current-session' binding identifies the session at every resumed
chain step and handler entry.  It does not follow arbitrary timers created by
extension code, so those callbacks must capture SESSION lexically.

The exact order is global functions first, ordinary session functions ordered
by DEPTH, then the session's sole terminal function.  DEPTH does not sort
across global and session scopes, so a local negative depth cannot precede a
global hook.  Routers and rewriters belong in the ordinary chain.  An approval
owner that must authorize the final invocation uses
`benedict-session-set-terminal-hook'; ordinary depth, including depth 0 or
`most-positive-fixnum', cannot make approval terminal.  Observation-only
wrappers conventionally use depth -90 and routers depth 90.")

;;;; The session

(defconst benedict-session-states
  '(idle provider-wait tool-dispatch tool-wait stopping)
  "The run states a session may be in.

  `idle'           no active run
  `provider-wait'  request in flight, stream events arriving
  `tool-dispatch'  tool calls passing through the dispatch filter chain
  `tool-wait'      a tool is outstanding: executing, or suspended on approval
  `stopping'       abort requested, draining outstanding work

See SPEC-001 4.2 for the transitions.")

(cl-defstruct (benedict-session (:constructor benedict-session--create)
                                (:copier nil))
  "One conversation, with its transcript, configuration, and hooks.

Create with `benedict-session-create'.  The struct is the primary
contract for frontends and extensions, so its shape changes are breaking
changes while added functions are not."
  (id nil
      :documentation "String identifying this session.
Shared with the transcript, so entry ids and the log filename all derive
from it.")
  (transcript nil
              :documentation "The `benedict-transcript' holding this conversation.
Session-independent by design, so it can be built, forked, and
serialized with no session at all.  Reach it through the delegating
accessors -- `benedict-session-head', `benedict-session-path',
`benedict-session-entry', `benedict-session-children',
`benedict-session-fork' -- rather than through this slot, which does not
announce head movement.")
  (state 'idle
         :documentation "Current run state, one of `benedict-session-states'.")
  (system-prompt nil
                 :documentation "Instructions sent with every request.
A property of the session rather than an entry in its transcript: it is
not part of the branching history and is not produced by a turn, so
giving it an entry would make every consumer special-case the first one.")
  (model nil
         :documentation "The `benedict-model' this session currently talks to.
Changing it mid-conversation is a first-class operation -- it is how
\"retry with a stronger model\" works -- and the transcript survives it,
because each entry records its own origin and is lowered accordingly.")
  (tool-selection nil
                  :documentation "What this session offers, before resolution.
Either a list of tool ids and `benedict-tool' objects, or a function of
the session returning such a list.  A function is called on every
resolution, so (lambda (_session) (benedict-tool-list)) is the live view
of every registered tool, and the selection that lets a session see a
tool registered after it was created.

Read through `benedict-session-tool-list', which resolves this.  Nothing
should read this slot: resolution is what makes the answer current, and a
list taken from here is unresolved rather than merely stale.")
  (store nil
         :documentation "Opaque handle on this session's persistence, or nil.

The kernel keeps it in this slot so that an extension can find a
session's store without a registry, and NEVER CALLS ANYTHING ON IT.
Persistence happens entirely through `benedict-entry-end-functions' and
`benedict-head-change-functions', which is why the store lives outside
the kernel.")
  (steer-queue nil
               :documentation "Content queued for injection at the next turn boundary.
FIFO.  Append with `benedict-session-steer' and edit with
`benedict-session-queue-apply'; writing this slot directly announces nothing.")
  (follow-up-queue nil
                   :documentation "Content queued for after the run would otherwise stop.
FIFO.  Append with `benedict-session-follow-up' and edit with
`benedict-session-queue-apply'; writing this slot directly announces nothing.")
  (stop-reason nil
               :documentation "Why the last run ended: nil, `error', `aborted',
or the value a continue predicate returned.")
  (last-error nil
              :documentation "The first Elisp condition data caught during the current or last run, or nil.
Cleared when a new run starts.  This records kernel-caught conditions only;
provider-reported error events remain on their terminal transcript entry.")
  (terminal-epoch 0
                  :documentation "Private terminal-boundary epoch for deferred idle restarts.
Bumped at each run start and finish so an idle thunk belongs only to one
terminal boundary of this session.")
  (run nil
       :documentation "Reducer bookkeeping for the run in flight, or nil.
Opaque here; `benedict-core' defines its shape and reads it.")
  (hooks nil
         :documentation "Alist of hook symbol to this session's own entries.
Manage with `benedict-session-add-hook' and
`benedict-session-remove-hook'; read with
`benedict-session-hook-functions'.")
  (terminal-hooks nil
                  :documentation "Alist of hook symbol to its sole terminal session function.
Manage with `benedict-session-set-terminal-hook' and
`benedict-session-clear-terminal-hook'.  A terminal function always runs after
global and ordinary session functions, regardless of later registrations.")
  (properties nil
              :documentation "Property list of extension-defined session state.
Read and write with `benedict-session-get' and `benedict-session-put'.
The kernel interprets only `:benedict-title'; see `benedict-session-title'.")
  (queue-items nil
               :documentation "Private identities of queued content.
An alist mapping each cons cell of the queue slots to its id.  Read through
`benedict-session-queue-list'."))

(cl-defun benedict-session-create (&key id system-prompt model provider tools
                                        store transcript)
  "Create and return a session.

MODEL is a `benedict-model' or a \"PROVIDER-ID/MODEL-ID\" string resolved
through `benedict-model-resolve'.  PROVIDER, when given, is the provider
id used as the prefix for a MODEL string that has none, so a caller
holding the two separately need not concatenate them.

TOOLS selects what the session may call.  It is either a list of tool ids
and `benedict-tool' objects, or a function that receives the session and
returns such a list.  Use (lambda (_session) (benedict-tool-list)) to
select the live registry.  A list is validated now and resolved again for
every request; see `benedict-session-tool-list'.

SYSTEM-PROMPT is the instruction text sent with every request.  STORE is
an opaque persistence handle the kernel never calls into.

When TRANSCRIPT is non-nil, the session adopts it and uses its session id
instead of ID.  This resumes a transcript without changing how later entry
ids are minted.  Otherwise, the function creates an empty transcript using
ID or a new session id.

Signal `benedict-model-unknown' or `benedict-provider-unknown' when MODEL
cannot be resolved, and `benedict-tool-unknown' for an unregistered tool
id."
  (let* ((transcript (or transcript
                         (benedict-transcript-create
                          :session-id (or id (benedict-generate-session-id)))))
         (id (benedict-transcript-session-id transcript)))
    (benedict-session--create
     :id id
     :transcript transcript
     :state 'idle
     :system-prompt system-prompt
     :model (benedict-session--resolve-model model provider)
     :tool-selection (benedict-session--check-tools tools)
     :store store)))

(defun benedict-session--check-tools (tools)
  "Return the tool selection TOOLS, having validated a list one.

A list is resolved and the result discarded: the point is to signal
`benedict-tool-unknown' for a misspelled id while the caller is still
holding the stack that named it, rather than on the first request.  The
resolution is thrown away because the selection is resolved again per
request, which is what keeps a long-lived session current.

A function cannot be checked without calling it, and calling it here
would run it against a session that does not exist yet."
  (unless (functionp tools)
    (benedict-tool-resolve tools))
  tools)

(defun benedict-session--resolve-model (model provider)
  "Return the `benedict-model' MODEL names, prefixing with PROVIDER if needed.
Returns nil when MODEL is nil, so a session may be created before a model
is chosen."
  (cond
   ((null model) nil)
   ((and provider (stringp model) (not (string-search "/" model)))
    (benedict-model-resolve (format "%s/%s" provider model)))
   (t (benedict-model-resolve model))))

(defun benedict-session-tool-list (session)
  "Return the `benedict-tool' objects currently available to SESSION.

Every request uses this function.  Frontends must also call it instead of
caching the result because a session may use a dynamic selection.  Returned
objects are borrowed read-only values for the request; do not mutate them.

Ids resolve through the current registry.  An explicit list fixes which tools
are offered, but re-registering one of those tools updates the object returned
for the next request.

Signal `benedict-tool-unknown' when the selection names an unregistered id."
  (let ((selection (benedict-session-tool-selection session)))
    (benedict-tool-resolve
     (if (functionp selection) (funcall selection session) selection))))

(defun benedict-session-provider (session)
  "Return the id of the provider SESSION's model belongs to, or nil.
Derived from the model rather than stored, so the two can never disagree."
  (when-let* ((model (benedict-session-model session)))
    (benedict-model-provider model)))

;;;; Session properties

(defun benedict-session-get (session key &optional default)
  "Return the value of KEY in SESSION's properties, or DEFAULT when absent.
Distinguishes an absent key from one present with a nil value.  SESSION
may be nil, which returns DEFAULT -- convenient for a globally registered
hook reading `benedict-current-session' outside any run."
  (if (null session)
      default
    (let ((properties (benedict-session-properties session)))
      (if (plist-member properties key) (plist-get properties key) default))))

(defun benedict-session-put (session key value)
  "Set KEY to VALUE in SESSION's properties and return VALUE.
This is the sanctioned place for extension state that should live and die
with a session.  The kernel reads only `:benedict-title'; use
`benedict-session-set-title' to change that one durably."
  (setf (benedict-session-properties session)
        (plist-put (benedict-session-properties session) key value))
  value)

;;;; Transcript delegation

;; SPEC-001 3.2 puts the tree accessors on the message module and 4.1 lists
;; them on the session.  Both: the transcript is session-independent, and these
;; delegate to it.  Only `benedict-session-fork' does anything extra, because
;; only a fork moves head in a way no other hook reports.

(defun benedict-session-head (session)
  "Return the id of SESSION's current transcript tip, or nil when empty."
  (benedict-transcript-head (benedict-session-transcript session)))

(defun benedict-session-entry (session id)
  "Return SESSION's entry with ID, or nil when there is none."
  (benedict-transcript-entry (benedict-session-transcript session) id))

(defun benedict-session-children (session id)
  "Return the entries in SESSION whose parent is ID, in append order.
ID may be nil, which returns the transcript's root entries.  This is what
a renderer showing \"2 of 3\" branch affordances reads."
  (benedict-transcript-children (benedict-session-transcript session) id))

(defun benedict-session-siblings (session id)
  "Return SESSION's entry with ID together with its siblings, in append order."
  (benedict-transcript-siblings (benedict-session-transcript session) id))

(defun benedict-session-path (session &optional id)
  "Return the entries from a root down to ID in SESSION, root first.
ID defaults to SESSION's head, so with no ID this is the current
conversation.  Entries from abandoned branches are structurally
unreachable here, which is what makes fork-and-switch safe without
special handling."
  (benedict-transcript-path (benedict-session-transcript session) id))

(defun benedict-session-entries (session)
  "Return every entry in SESSION's transcript, in append order.
This is the whole tree; see `benedict-session-path' for one conversation."
  (benedict-transcript-entries (benedict-session-transcript session)))

(defun benedict-session-append (session entry)
  "Append ENTRY to SESSION's transcript and return ENTRY.

Modifies ENTRY in place, assigning its id and parent, and moves head to
it.  Does not run any hook: `benedict-core' announces entries, because it
is what knows when one is complete.  Callers outside the kernel almost
always want the kernel's entry path instead of this."
  (benedict-transcript-append (benedict-session-transcript session) entry))

(defun benedict-session-fork (session id)
  "Move SESSION's head to ID and return ID.

The next append extends the branch at ID.  Existing entries remain in the
transcript.

ID may be nil, which makes the next append a new root.  Runs
`benedict-head-change-functions' unless head was already at ID.  Signal
`benedict-transcript-unknown-entry' when ID is not in SESSION."
  (let ((old (benedict-session-head session)))
    (benedict-transcript-fork (benedict-session-transcript session) id)
    (unless (equal old id)
      (benedict-hook-run session 'benedict-head-change-functions old id))
    id))

;;;; Usage

(defconst benedict-session--usage-keys '(:input :cache-read :cache-write :output)
  "Token keys shared by entry usage and model cost rates.")

(defun benedict-session--usage-plist (value)
  "Return VALUE when it is a non-empty, well-formed plist, else nil."
  (let ((size (proper-list-p value)))
    (and size (> size 0) (cl-evenp size)
         (cl-loop for (key _) on value by #'cddr always (and key (symbolp key)))
         value)))

(defun benedict-session--tokens (usage key)
  "Return the token count at KEY in USAGE, or nil when absent or invalid."
  (let ((value (plist-get usage key)))
    (and (natnump value) value)))

(defun benedict-session--entry-usage (entry)
  "Return assistant ENTRY's usable provider usage plist, or nil."
  (when (and (benedict-entry-p entry) (benedict-entry-assistant-p entry))
    (let ((meta (benedict-entry-meta entry)))
      (when-let* (((proper-list-p meta))
                  (usage (benedict-session--usage-plist (plist-get meta :usage)))
                  ((cl-some (lambda (key) (benedict-session--tokens usage key))
                            (append benedict-session--usage-keys
                                    '(:total :total-tokens)))))
        usage))))

(defun benedict-session--usage-rate (rates key)
  "Return the per-million rate at KEY in RATES, or nil when unusable."
  (let ((rate (plist-get rates key)))
    (and (numberp rate) (<= 0 rate) (< rate 1.0e+INF) rate)))

(cl-defun benedict-session-usage
    (session &optional (context-entries (benedict-session-path session))
                       history-entries)
  "Return a plist of SESSION's provider-reported token usage and cost.

This reads the `:usage' metadata of assistant entries and applies no
budget policy.  Odd provider data never signals: an entry counts only when
`:usage' is a well-formed plist holding at least one non-negative integer
token count, and any other count in it is treated as absent.

CONTEXT-ENTRIES is a list of entries, oldest first, whose latest usable
entry measures context occupancy.  It defaults to `benedict-session-path'
only when omitted; an explicit nil means an empty context.
HISTORY-ENTRIES is the list whose usage is summed, and defaults to
`benedict-session-path' when omitted or nil.

`:input', `:cache-read', `:cache-write' and `:output' are that latest
entry's counts, 0 when absent.  `:used' is their sum.  When none of the
four is usable, a `:total' or `:total-tokens' count serves as `:used'
and the four counts are 0.  `:extras' is a fresh plist of every other key
in that usage, or nil.  All of these are nil without usable usage.

`:window' is the context window of SESSION's model, or nil when unknown.
`:ratio' is the float quotient of `:used' and `:window', or nil when
either is nil.

`:total-input', `:total-output', `:total-cache-read' and
`:total-cache-write' sum those counts over HISTORY-ENTRIES, so a lone
`:total' adds nothing to them.  `:cost' is a float pricing the totals in
USD at the current model's per-million rates, counting missing or invalid
rates as 0, or nil when the model has no usable rate."
  (let* ((model (benedict-session-model session))
         (model (and (benedict-model-p model) model))
         (window (and model (benedict-model-context-window model)))
         (window (and (integerp window) (> window 0) window))
         (rates (and model (benedict-session--usage-plist (benedict-model-cost model))))
         (latest (cl-some #'benedict-session--entry-usage (reverse context-entries)))
         (count (lambda (usage key) (or (benedict-session--tokens usage key) 0)))
         (current (mapcar (lambda (key) (and latest (funcall count latest key)))
                          benedict-session--usage-keys))
         (used (and latest
                    (if (cl-some (lambda (key) (benedict-session--tokens latest key))
                                 benedict-session--usage-keys)
                        (apply #'+ current)
                      (or (benedict-session--tokens latest :total)
                          (benedict-session--tokens latest :total-tokens)))))
         (history (delq nil (mapcar #'benedict-session--entry-usage
                                    (or history-entries (benedict-session-path session)))))
         (totals (mapcar (lambda (key)
                           (cl-loop for usage in history sum (funcall count usage key)))
                         benedict-session--usage-keys))
         (prices (mapcar (lambda (key) (benedict-session--usage-rate rates key))
                         benedict-session--usage-keys)))
    (cl-destructuring-bind (input cache-read cache-write output) current
      (cl-destructuring-bind (total-input total-cache-read total-cache-write total-output)
          totals
        (list :used used
              :window window
              :ratio (and used window (/ (float used) window))
              :input input
              :cache-read cache-read
              :cache-write cache-write
              :output output
              :extras (cl-loop for (key value) on latest by #'cddr
                               unless (memq key benedict-session--usage-keys)
                               append (list key value))
              :total-input total-input
              :total-output total-output
              :total-cache-read total-cache-read
              :total-cache-write total-cache-write
              :cost (and (cl-some #'identity prices)
                         (/ (cl-loop for total in totals
                                     for price in prices
                                     sum (* total (or price 0)))
                            1000000.0)))))))

(defun benedict-session-entry-input-tokens (entry)
  "Return the input tokens ENTRY's provider reported, cached ones included.
Return nil when ENTRY is not an assistant entry or reports no positive count."
  (when-let* ((usage (benedict-session--entry-usage entry)))
    (let ((total (cl-loop for key in '(:input :cache-read :cache-write)
                          sum (or (benedict-session--tokens usage key) 0))))
      (and (> total 0) total))))

(defun benedict-session-entry-overflow-p (entry)
  "Return non-nil when assistant ENTRY failed because its request was too large.
See `benedict-provider-context-overflow-p'."
  (and (benedict-entry-p entry)
       (benedict-entry-assistant-p entry)
       (proper-list-p (benedict-entry-meta entry))
       (eq (benedict-entry-meta-get entry :stop-reason) 'error)
       (benedict-provider-context-overflow-p
        (benedict-entry-meta-get entry :error-message)
        (benedict-entry-meta-get entry :error-data))))

;;;; Request size

(defun benedict-request-text-bytes (value)
  "Return the UTF-8 size of VALUE as text sent to a model.
Strings count their bytes, nil counts nothing, and other values count their
printed form, unaffected by ambient printer settings."
  (cond
   ((null value) 0)
   ((stringp value) (string-bytes value))
   ((symbolp value) (string-bytes (symbol-name value)))
   (t (let ((print-length nil) (print-level nil) (print-circle nil)
            (print-escape-multibyte nil) (print-escape-newlines nil))
        (string-bytes (prin1-to-string value))))))

(defun benedict-request-opaque-id (payload)
  "Return a short, stable identifier for the opaque PAYLOAD."
  (substring (secure-hash 'sha256 (if (stringp payload) payload
                                    (prin1-to-string payload)))
             0 16))

(defun benedict-request--measure-canonical (request tools)
  "Measure REQUEST and its resolved TOOLS from canonical content."
  (let ((bytes (benedict-request-text-bytes (plist-get request :system-prompt)))
        (items 0) opaque)
    (cl-labels ((add (value) (cl-incf bytes (benedict-request-text-bytes value)))
                (block (block)
                  (pcase (benedict-block-type block)
                    ('text (add (plist-get block :text)))
                    ('thinking (add (plist-get block :thinking)))
                    ('image (push (benedict-request-opaque-id (plist-get block :data))
                                  opaque))
                    ('tool-call (add (plist-get block :name))
                                (add (plist-get block :arguments)))
                    ('tool-result
                     (let ((content (plist-get block :content)))
                       (if (and (consp content) (consp (car content)))
                           (mapc #'block content)
                         (add content)))))))
      (dolist (tool tools)
        (cl-incf items)
        (add (benedict-tool-id tool))
        (add (benedict-tool-description tool))
        (add (benedict-tool-schema tool)))
      (dolist (entry (plist-get request :entries))
        (when (and (benedict-entry-context-p entry)
                   (not (and (benedict-entry-assistant-p entry)
                             (memq (benedict-entry-meta-get entry :stop-reason)
                                   '(error aborted)))))
          (cl-incf items)
          (mapc #'block (benedict-entry-content entry)))))
    (list :bytes bytes :items items :opaque (nreverse opaque))))

(defun benedict-request-measure (request)
  "Return the size of what canonical REQUEST sends, as a plist.
The model's wire API measures it when that API has a `measure' function,
whose documentation describes the result.  Otherwise, or when that function
signals, measure the canonical content, skipping entries that are not sent.
Signal `benedict-tool-unknown' for an unregistered tool id."
  (let* ((tools (benedict-tool-resolve (plist-get request :tools)))
         (model (plist-get request :model))
         (api (and (benedict-model-p model) (benedict-api-get (benedict-model-api model))))
         (measure (and api (benedict-api-measure api)))
         (size (and measure
                    (condition-case nil
                        (funcall measure
                                 (plist-put (copy-sequence request) :tools tools)
                                 model)
                      (error nil)))))
    (if (and (proper-list-p size) (natnump (plist-get size :bytes))
             (natnump (plist-get size :items)) (proper-list-p (plist-get size :opaque)))
        size
      (benedict-request--measure-canonical request tools))))

;;;; Queues

;; The queue slots stay plain lists of content.  Each id is bound to the cons
;; cell holding its content, never to the content itself, which several items
;; may share.  Edits work on immutable (ID KIND CONTENT) items, steering first.

(defvar benedict-session--queue-counter 0
  "Source of queued item ids, shared so that ids never repeat across sessions.")

(defun benedict-session--queue-id ()
  "Return a queue item id never used before."
  (format "queue-%d" (cl-incf benedict-session--queue-counter)))

(defun benedict-session--queue-of-kind (items kind)
  "Return the members of ITEMS whose kind is KIND."
  (seq-filter (lambda (item) (eq (cadr item) kind)) items))

(defun benedict-session--queue-items (session)
  "Return SESSION's queue items in drain order, in step with its queue slots.
A cons cell written directly into a queue slot receives a new id here."
  (let ((known (benedict-session-queue-items session))
        bound items)
    (pcase-dolist (`(,kind . ,cell) `((steer . ,(benedict-session-steer-queue session))
                                      (follow-up . ,(benedict-session-follow-up-queue session))))
      (while (consp cell)
        (let* ((match (assq cell known))
               (id (or (cdr match) (benedict-session--queue-id))))
          ;; A cell shared by both slots must not give two items one id.
          (when match (setq known (remq match known)))
          (push (cons cell id) bound)
          (push (list id kind (car cell)) items))
        (setq cell (cdr cell))))
    (setf (benedict-session-queue-items session) (nreverse bound))
    (nreverse items)))

(defun benedict-session--set-queue-items (session items)
  "Replace SESSION's queues with ITEMS, without announcing the change.
Each item is bound to the fresh cons cell now holding its content."
  (let* ((bound nil)
         (build (lambda (kind)
                  (let (cells)
                    (dolist (item (reverse (benedict-session--queue-of-kind items kind)))
                      (push (caddr item) cells)
                      (push (cons cells (car item)) bound))
                    cells))))
    (setf (benedict-session-steer-queue session) (funcall build 'steer)
          (benedict-session-follow-up-queue session) (funcall build 'follow-up)
          (benedict-session-queue-items session) bound)))

(defun benedict-session--notify-queue-change (session)
  "Announce that SESSION's queues changed, isolating each observer's errors."
  (let ((benedict-current-session session))
    (dolist (function (benedict-session-hook-functions
                       session 'benedict-queue-change-functions))
      (condition-case err
          (funcall function session)
        (error (display-warning 'benedict-session (error-message-string err)))))))

(defun benedict-session--enqueue (session kind content)
  "Append CONTENT to SESSION's queue of KIND, announce it, and return CONTENT."
  (benedict-session--set-queue-items
   session (append (benedict-session--queue-items session)
                   (list (list (benedict-session--queue-id) kind content))))
  (benedict-session--notify-queue-change session)
  content)

(defun benedict-session--queue-take (session kind &optional all)
  "Remove the first item, or ALL items, from SESSION's queue of KIND.
Return the removed content.  The caller announces the change."
  (let* ((items (benedict-session--queue-items session))
         (queue (benedict-session--queue-of-kind items kind))
         (taken (if all queue (seq-take queue 1))))
    (benedict-session--set-queue-items
     session (seq-remove (lambda (item) (memq item taken)) items))
    (mapcar #'caddr taken)))

(defun benedict-session--queue-clear (session)
  "Empty SESSION's queues and return non-nil when anything was removed.
The caller announces the change."
  (prog1 (benedict-session-queued-p session)
    (benedict-session--set-queue-items session nil)))

(defun benedict-session-steer (session content)
  "Queue CONTENT for injection into SESSION at the next turn boundary.
Returns CONTENT.  CONTENT is anything `benedict-entry-create' accepts,
including a bare string.

Steering is drained before follow-ups.  `benedict-queue-drain-mode' controls
whether one or all queued messages are consumed at a boundary.  Runs
`benedict-queue-change-functions'."
  (benedict-session--enqueue session 'steer content))

(defun benedict-session-follow-up (session content)
  "Queue CONTENT for SESSION for after the run would otherwise stop.
Returns CONTENT.  Unlike steering, a follow-up does not interrupt a
working agent; it keeps the run alive once the agent is done.  Runs
`benedict-queue-change-functions'."
  (benedict-session--enqueue session 'follow-up content))

(defun benedict-session-queued-p (session)
  "Return non-nil when SESSION has steering or follow-up content waiting."
  (and (or (benedict-session-steer-queue session)
           (benedict-session-follow-up-queue session))
       t))

(defun benedict-session-queue-list (session)
  "Return SESSION's queued items in drain order.
Each is a fresh plist (:id ID :kind KIND :content CONTENT).

Steering items come first, then follow-ups, each in FIFO order.  KIND is
`steer' or `follow-up'.  ID is an opaque string, compared with `equal', that
stays with its item through edits, kind changes, and the draining of other
items, and is never reused.  Pass it to `benedict-session-queue-apply'.
CONTENT is the queued content as given, with list structure copied."
  (mapcar (lambda (item)
            (list :id (car item) :kind (cadr item) :content (copy-tree (caddr item))))
          (benedict-session--queue-items session)))

(defun benedict-session-queue-count (session)
  "Return how many items SESSION has queued, as (:steer N :follow-up M :total T)."
  (let ((steer (length (benedict-session-steer-queue session)))
        (follow-up (length (benedict-session-follow-up-queue session))))
    (list :steer steer :follow-up follow-up :total (+ steer follow-up))))

(defun benedict-session--queue-id-p (id)
  "Return non-nil when ID has the form of a queue item id."
  (and (stringp id) (not (string-empty-p id))))

(defun benedict-session--check-queue-edit (edit)
  "Signal `wrong-type-argument' unless EDIT is a well-formed queue edit."
  (unless (and (proper-list-p edit) (cl-evenp (length edit)))
    (signal 'wrong-type-argument (list 'plistp edit)))
  (let ((op (plist-get edit :op))
        (kind (plist-get edit :kind)))
    (unless (memq op '(update drop join))
      (signal 'wrong-type-argument (list '(member update drop join) op)))
    (unless (memq kind '(nil steer follow-up))
      (signal 'wrong-type-argument (list '(member steer follow-up) kind)))
    (let ((ids (if (eq op 'join) (plist-get edit :ids) (list (plist-get edit :id)))))
      (unless (and (consp ids) (proper-list-p ids))
        (signal 'wrong-type-argument (list 'consp ids)))
      (dolist (id ids)
        (unless (benedict-session--queue-id-p id)
          (signal 'wrong-type-argument (list 'benedict-session--queue-id-p id)))))))

(defun benedict-session--queue-edit (items edit ids)
  "Return ITEMS after applying EDIT to IDS, all of which are pending.
The first of IDS survives an `update' or `join'; the others are removed."
  (let* ((item (assoc (car ids) items))
         (rest (seq-remove (lambda (other) (member (car other) (cdr ids))) items)))
    (if (eq (plist-get edit :op) 'drop)
        (remq item rest)
      (let* ((kind (or (plist-get edit :kind) (cadr item)))
             (content (if (plist-member edit :content)
                          (plist-get edit :content)
                        (caddr item)))
             (edited (list (car item) kind content)))
        (if (eq kind (cadr item))
            (cl-substitute edited item rest :test #'eq)
          (let ((moved (append (remq item rest) (list edited))))
            (nconc (benedict-session--queue-of-kind moved 'steer)
                   (benedict-session--queue-of-kind moved 'follow-up))))))))

(defun benedict-session-queue-apply (session edits)
  "Mutate SESSION's queues by applying EDITS in order, and return the outcome.

EDITS is a list of plists naming items by the ids that
`benedict-session-queue-list' reports:

  (:op update :id ID :content CONTENT [:kind KIND])
      Replace the item's content.
  (:op drop :id ID)
      Remove the item.
  (:op join :ids (ID ...) :content CONTENT [:kind KIND])
      Replace every still-pending item among the ids with one item holding
      CONTENT.  It keeps the id, place, and kind of the first pending id.

KIND is `steer' or `follow-up'.  When it differs from the item's kind, the
item keeps its id and moves to the end of the other queue; otherwise it stays
in place.  Omitting `:content' keeps the current content.

Items no longer pending, typically because the reducer drained them, are
skipped and never re-inserted.  A join with no pending item inserts nothing.

Return (:applied N :skipped-drained IDS).  N counts the edits that reached at
least one pending item.  IDS lists each skipped id once, in edit order.

Run `benedict-queue-change-functions' once afterwards when the queues
changed.  Signal `wrong-type-argument', before applying anything, for an
unknown `:op', an invalid `:kind', or a malformed edit.  Every ID must be a
non-empty string, and a join must name at least one."
  (unless (proper-list-p edits)
    (signal 'wrong-type-argument (list 'listp edits)))
  (mapc #'benedict-session--check-queue-edit edits)
  (let* ((before (benedict-session--queue-items session))
         (items before)
         (applied 0)
         skipped)
    (dolist (edit edits)
      (let* ((ids (if (eq (plist-get edit :op) 'join)
                      (delete-dups (copy-sequence (plist-get edit :ids)))
                    (list (plist-get edit :id))))
             (pending (seq-filter (lambda (id) (assoc id items)) ids)))
        (dolist (id ids)
          (unless (or (member id pending) (member id skipped))
            (push id skipped)))
        (when pending
          (cl-incf applied)
          (setq items (benedict-session--queue-edit items edit pending)))))
    (unless (equal before items)
      (benedict-session--set-queue-items session items)
      (benedict-session--notify-queue-change session))
    (list :applied applied :skipped-drained (nreverse skipped))))

;;;; Session-local hooks

;; Each session carries its own hook table.  Every hook run concatenates the
;; default global list first and the session's list second, independently of
;; the current buffer.  DEPTH orders functions only within their own scope;
;; there is no cross-scope sort.

(defun benedict-session-add-hook (session hook function &optional depth)
  "Add FUNCTION to SESSION's local list for HOOK.  Return FUNCTION.

HOOK is the symbol of one of the hook variables in this file.  FUNCTION is
called with the argument signature documented by HOOK; its return value is
interpreted according to that hook's contract.  DEPTH orders functions within
this session's scope: a lower value runs earlier, the default is 0, and
equal-depth functions retain session-local insertion order.  A repeated
FUNCTION replaces its earlier entry and is re-inserted at the requested depth.

All session-local functions run after every global function, regardless of
depth.  A local negative depth therefore cannot precede a global hook.
Session-local hooks compose scoped policy; they do not establish an isolation
boundary against image-wide hooks, advice, variables, or registries.
Registration mutates SESSION's hook table and lasts until FUNCTION is removed
or SESSION is discarded.  This function does not invoke FUNCTION or signal
on its behalf; return values and signalling are governed by the later hook
run.

Use a named function when it must be removable or survive extension reloads
without duplication."
  (let* ((depth (or depth 0))
         (cell (assq hook (benedict-session-hooks session)))
         (kept (seq-remove (lambda (entry) (equal (car entry) function)) (cdr cell)))
         ;; The new entry goes last, then a stable sort by depth; `sort' on a
         ;; list is a merge sort, so equal depths keep insertion order.
         (updated (sort (append kept (list (cons function depth)))
                        (lambda (a b) (< (cdr a) (cdr b))))))
    (if cell
        (setcdr cell updated)
      (push (cons hook updated) (benedict-session-hooks session)))
    function))

(defun benedict-session-remove-hook (session hook function)
  "Remove FUNCTION from SESSION's local list for HOOK.
Return non-nil when FUNCTION was present."
  (let* ((entries (assq hook (benedict-session-hooks session)))
         (present (and entries (assoc function (cdr entries)) t)))
    (when entries
      (setcdr entries (seq-remove (lambda (entry) (equal (car entry) function))
                                  (cdr entries))))
    present))

(defun benedict-session-local-hook-functions (session hook)
  "Return SESSION's own functions for HOOK, in run order.
Excludes the global list; see `benedict-session-hook-functions' for the
list that actually runs."
  (mapcar #'car (cdr (assq hook (benedict-session-hooks session)))))

(defun benedict-session-set-terminal-hook (session hook function)
  "Set FUNCTION as SESSION's sole terminal function for HOOK.

The terminal function always runs after global and ordinary session functions,
including functions registered later at the greatest depth.  Reinstalling the
same FUNCTION is idempotent.  Signal `benedict-session-error' when another
terminal function already owns HOOK or FUNCTION is not callable.  Return
FUNCTION."
  (unless (functionp function)
    (signal 'benedict-session-error (list "Terminal hook is not callable" function)))
  (let ((existing (assq hook (benedict-session-terminal-hooks session))))
    (when (and existing (not (equal (cdr existing) function)))
      (signal 'benedict-session-error
              (list "Terminal hook is already owned" hook (cdr existing))))
    (if existing
        (setcdr existing function)
      (push (cons hook function) (benedict-session-terminal-hooks session))))
  function)

(defun benedict-session-clear-terminal-hook (session hook function)
  "Clear FUNCTION as SESSION's terminal function for HOOK.
Return non-nil when FUNCTION owned the terminal position."
  (let* ((entry (assq hook (benedict-session-terminal-hooks session)))
         (owned (and entry (equal (cdr entry) function))))
    (when owned
      (setf (benedict-session-terminal-hooks session)
            (assq-delete-all hook (benedict-session-terminal-hooks session))))
    owned))

(defun benedict-session-hook-functions (session hook)
  "Return every function HOOK will call for SESSION, in run order.

The default global value of HOOK comes first, then SESSION's ordinary additions,
then its sole terminal function when one is installed.
SESSION may be nil, which returns the default global list alone.  The
global value is read with `default-value', never from the active buffer;
the t marker that `add-hook' uses for a buffer-local list is discarded.
Session scope is the session hook table, never the current buffer.  There is
no cross-scope depth sort.  Session-local hooks compose scoped policy; they do
not establish an isolation boundary against image-wide hooks, advice, variables,
or registries.  This function does not invoke callbacks or mutate SESSION; the
returned list is a fresh concatenation, and its functions remain registered
until removed or until SESSION is discarded."
  (let ((global (and (default-boundp hook) (default-value hook))))
    (append
     (seq-remove (lambda (function) (eq function t))
                 (cond ((null global) nil)
                       ((eq global t) nil)
                       ((functionp global) (list global))
                       (t global)))
     (and session (benedict-session-local-hook-functions session hook))
     (when-let ((terminal (and session
                               (assq hook (benedict-session-terminal-hooks session)))))
       (list (cdr terminal))))))

;;;; Hook runners

;; Four kinds of hook, four runners.  Every one of them binds
;; `benedict-current-session' so that a globally registered function can tell
;; which session it is running for.
;;
;; The observation and veto runners pass SESSION as the first argument
;; themselves, because every hook of those two kinds takes it there.  The filter
;; and dispatch chains do not: their signatures are shaped by the value being
;; transformed, which is exactly why `benedict-current-session' exists.

(defun benedict-hook-run (session hook &rest args)
  "Run HOOK for SESSION, calling each function with SESSION and ARGS.
This is the observation-hook runner.  Return values are ignored; returns
nil."
  (let ((benedict-current-session session))
    (dolist (function (benedict-session-hook-functions session hook))
      (apply function session args)))
  nil)

(defun benedict-hook-run-until-success (session hook &rest args)
  "Run HOOK for SESSION with SESSION and ARGS, stopping at the first non-nil.
Return that result, or nil when every function declined.  This is the
veto-hook runner."
  (let ((benedict-current-session session)
        (result nil)
        (functions (benedict-session-hook-functions session hook)))
    (while (and functions (null result))
      (setq result (apply (pop functions) session args)))
    result))

(defun benedict-hook-filter (session hook value &rest args)
  "Pass VALUE through HOOK's filter chain for SESSION and return the result.

Each function is called with the running value followed by ARGS, and its
return value replaces the running value.  A filter that declines to act
must return its input; there is no \"no opinion\" return here."
  (let ((benedict-current-session session))
    (dolist (function (benedict-session-hook-functions session hook))
      (setq value (apply function value args))))
  value)

(defun benedict-hook-operation-context (session thunk)
  "Call THUNK inside SESSION's synchronous operation context wrappers.
Return THUNK's value, including nil.  Conditions from wrappers or THUNK
propagate unless a wrapper catches them.  Signal `benedict-session-error' if a
wrapper returns without its continuation completing normally."
  (let ((benedict-current-session session))
    (letrec ((step (lambda (functions)
                     (if (null functions)
                         (funcall thunk)
                       (let ((active t) called completed result)
                         (unwind-protect
                             (progn
                               (funcall (car functions) session
                                        (lambda ()
                                          (unless (and active (not called))
                                            (signal 'benedict-session-error
                                                    (list "Invalid operation context continuation")))
                                          (setq called t
                                                result (funcall step (cdr functions))
                                                completed t)
                                          result))
                               (unless completed
                                 (signal 'benedict-session-error
                                         (list "Operation context did not complete")))
                               result)
                           (setq active nil)))))))
      (funcall step (benedict-session-hook-functions
                     session 'benedict-operation-context-functions)))))

(defun benedict-hook--guard-operation-context (session thunk fail)
  "Call THUNK in SESSION's context; call FAIL on a nonlocal exit before THUNK."
  (let (completed started)
    (unwind-protect
        (condition-case condition
            (prog1
                (benedict-hook-operation-context
                 session (lambda () (setq started t) (funcall thunk)))
              (setq completed t))
          (error (setq completed t) (signal (car condition) (cdr condition))))
      (when (and (not completed) (not started) fail)
        (funcall fail '(benedict-session-error
                        "Operation context exited nonlocally"))))))

(defun benedict-hook-dispatch (session invocation done &optional valid-p fail)
  "Run INVOCATION through SESSION's dispatch chain, then call DONE with it.

Each `benedict-tool-dispatch-functions' member receives the current invocation
and a continuation.  The chain advances when the member calls that continuation.
DONE receives the final invocation, which may be rewritten, blocked, or routed
to another tool.  When VALID-P is non-nil, it is checked before every filter
and continuation step; an invalidated operation makes all captured continuations
no-ops, including those resumed after a replacement run.

If a step signals an `error', call FAIL with the condition data, even after
asynchronous resume.  FAIL must recheck ownership before acting, because a
hook may invalidate its run before signaling.  With no FAIL, signal the
original condition.  If an operation-context wrapper quits or throws before
calling its continuation, call FAIL first with `benedict-session-error' when
provided, then propagate the nonlocal exit.  FAIL must recheck ownership.

This function rebinds `benedict-current-session' at each step so an asynchronous
continuation receives the correct session.  Continuations remain valid only
while VALID-P returns non-nil (or, when omitted, for the lifetime of the chain)."
  (let ((functions (benedict-session-hook-functions
                    session 'benedict-tool-dispatch-functions)))
    (letrec
        ((step
          (lambda (remaining current)
            (when (or (null valid-p) (funcall valid-p))
              (let ((benedict-current-session session))
                (condition-case condition
                    (if (null remaining)
                        (benedict-hook--guard-operation-context
                         session (lambda () (funcall done current)) fail)
                      (let ((consumed nil))
                        (funcall (car remaining) current
                                 (lambda (next)
                                   (when (and (not consumed)
                                              (or (null valid-p) (funcall valid-p)))
                                     (setq consumed t)
                                     (funcall step (cdr remaining) next))))))
                  (error
                   (if fail
                       (funcall fail condition)
                     (signal (car condition) (cdr condition))))))))))
      (funcall step functions invocation))))

(defun benedict-hook-prepare (session request done fail &optional valid-p)
  "Prepare REQUEST asynchronously for SESSION, then call DONE with the result.

Run `benedict-request-prepare-functions' as a continuation chain.  FAIL is
called with condition data when a function signals, including after an
asynchronous resume.  VALID-P, when non-nil, is checked before each step.
If a final operation-context wrapper quits or throws before continuing, FAIL is
called with `benedict-session-error' while the operation is current, and the
nonlocal exit propagates.

Return an idempotent cancellation thunk.  It cancels the currently suspended
function when that function returned a thunk.  Every NEXT continuation and the
DONE and FAIL paths are consumed at most once; late or duplicate callbacks are
no-ops."
  (let ((functions (benedict-session-hook-functions
                    session 'benedict-request-prepare-functions))
        (cancelled nil)
        (finished nil)
        (current-stage nil)
        (current-cancel nil))
    (letrec
        ((valid (lambda ()
                  (and (not cancelled)
                       (not finished)
                       (or (null valid-p) (funcall valid-p)))))
         (reject (lambda (condition)
                   (when (funcall valid)
                     (let ((cancel current-cancel))
                       (setq finished t current-cancel nil current-stage nil)
                       (when cancel
                         (condition-case nil
                             (funcall cancel)
                           (error nil))))
                     (funcall fail condition))))
         (step
          (lambda (remaining current)
            (when (funcall valid)
              (if (null remaining)
                  (condition-case condition
                      (progn
                        (setq finished t current-cancel nil current-stage nil)
                        (benedict-hook--guard-operation-context
                         session (lambda () (funcall done current))
                         (lambda (failure)
                           (setq finished nil)
                           (funcall reject failure))))
                    (error
                     (setq finished nil)
                     (funcall reject condition)))
                (let ((stage (cons nil nil))
                      (consumed nil)
                      (returned nil))
                  (setq current-stage stage current-cancel nil)
                  (condition-case condition
                      (setq returned
                            (let ((benedict-current-session session))
                              (funcall
                               (car remaining) current
                               (lambda (next)
                                 (when (and (not consumed) (funcall valid))
                                   (setq consumed t)
                                   (when (eq current-stage stage)
                                     (setq current-stage nil current-cancel nil))
                                   (funcall step (cdr remaining) next)))
                               (lambda (condition)
                                 (when (and (not consumed) (funcall valid))
                                   (setq consumed t)
                                   (funcall reject condition))))))
                    (error (funcall reject condition)))
                  ;; A synchronous NEXT may already have advanced to another
                  ;; stage.  Do not overwrite that stage's cancellation thunk.
                  (when (and (eq current-stage stage)
                             (not consumed)
                             (functionp returned)
                             (funcall valid))
                    (setq current-cancel returned))
                  ;; The hook may abort the run reentrantly before returning
                  ;; its cancellation thunk.  In that case the outer owner
                  ;; could not have installed our aggregate cancel thunk yet.
                  (when (and (functionp returned)
                             (not consumed)
                             (not (funcall valid)))
                    (condition-case nil
                        (funcall returned)
                      (error nil)))))))))
      (funcall step functions request)
      (lambda ()
        (unless cancelled
          (setq cancelled t finished t current-stage nil)
          (when-let ((cancel current-cancel))
            (setq current-cancel nil)
            (funcall cancel)))))))

;;;; Notes and titles

(defun benedict-session-note (session content &optional meta)
  "Append a note carrying CONTENT to SESSION, announce it, and return the entry.

This is the public entry-creation path for extensions.  CONTENT accepts the
forms documented by `benedict-entry-create', including a string.  Entry hooks
run around the append, so stores and renderers observe the note.

META is the entry's metadata plist.  A note stays out of provider context
unless META contains a non-nil `:context'.

This function may be called during a run.  It appends at the current head, so a
note created by a tool handler may appear between the assistant call and its
tool result."
  (let ((entry (benedict-entry-create :role 'note :content content :meta meta)))
    (benedict-hook-run session 'benedict-entry-start-functions entry)
    (benedict-session-append session entry)
    (benedict-hook-run session 'benedict-entry-end-functions entry)
    entry))

(defun benedict-session--normalize-title (title)
  "Return TITLE without surrounding whitespace, or nil when blank or invalid."
  (when (stringp title)
    (let ((trimmed (string-trim (substring-no-properties title))))
      (unless (string-empty-p trimmed) trimmed))))

(defun benedict-session-history-title (entries)
  "Return the latest title recorded in ENTRIES, or nil when unset or cleared.
ENTRIES is a list of transcript entries in chronological order.  Only notes
written by `benedict-session-set-title' count.  Malformed records read as nil."
  (let (title)
    (dolist (entry entries)
      (when (and (benedict-entry-note-p entry)
                 (benedict-entry-meta-member entry :benedict-session-title))
        (let ((record (benedict-entry-meta-get entry :benedict-session-title)))
          (setq title (and (proper-list-p record)
                           (benedict-session--normalize-title
                            (plist-get record :title)))))))
    title))

(defun benedict-session-title (session)
  "Return SESSION's title string, or nil when it has none.
The `:benedict-title' session property wins when present, even if nil.
Otherwise the latest title recorded by `benedict-session-set-title' on
SESSION's current path is used, so a session adopting a transcript recovers
its title.  Does not modify SESSION."
  (if-let* ((cached (plist-member (benedict-session-properties session)
                                  :benedict-title)))
      (cadr cached)
    (benedict-session-history-title (benedict-session-path session))))

(defun benedict-session-set-title (session title)
  "Mutate SESSION by setting its title to TITLE and return the stored title.
TITLE is a string; surrounding whitespace is removed.  Nil or a blank string
clears the title, returning nil.  Each call appends a non-context note whose
`:benedict-session-title' metadata is (:title TITLE), so the change persists
with the transcript, and then caches the result in the `:benedict-title'
session property.  May be called during a run.
Signal `wrong-type-argument' when TITLE is neither nil nor a string.  Errors
from entry hooks propagate and leave the cached title unchanged."
  (unless (or (null title) (stringp title))
    (signal 'wrong-type-argument (list 'stringp title)))
  (let ((normalized (benedict-session--normalize-title title)))
    (benedict-session-note
     session
     (if normalized (concat "Session title: " normalized) "Session title cleared")
     (list :benedict-session-title (list :title normalized)))
    (benedict-session-put session :benedict-title normalized)))

(provide 'benedict-session)

;;; benedict-session.el ends here
