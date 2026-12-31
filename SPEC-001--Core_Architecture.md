# SPEC-001: Benedict Core Architecture

**Status:** Draft
**Scope:** Full-system specification and implementation guidance for the Benedict
kernel, provider framework, extension mechanism, and packaging model.

This document describes the system to be built, not the system that exists.
[SPEC-003](SPEC-003--Conversation_and_Composition.md) supersedes conflicting
requirements for conversation restoration, composition and packaging.

---

## Table of Contents

1. [Purpose](#1-purpose)
2. [Design Principles](#2-design-principles)
3. [System Overview](#3-system-overview)
4. [The Kernel](#4-the-kernel)
5. [The Transcript Tree](#5-the-transcript-tree)
6. [Tools](#6-tools)
7. [The Provider Framework](#7-the-provider-framework)
8. [Authentication](#8-authentication)
9. [Extensions](#9-extensions)
10. [Self-Extension](#10-self-extension)
11. [Frontends](#11-frontends)
12. [Packaging and Layout](#12-packaging-and-layout)
13. [Comparison to Pi](#13-comparison-to-pi)
14. [Implementation Plan](#14-implementation-plan)
15. [Resolved Decisions](#15-resolved-decisions)
16. [Open Questions](#16-open-questions)

---

## 1. Purpose

Benedict is an agent runtime whose operating medium is Emacs Lisp.

Most agent runtimes let the model call `bash` as a general-purpose escape hatch.
Benedict instead lets the model evaluate Emacs Lisp in the running Emacs image.
That choice makes self-extension cheaper:

- A shell-based agent writes a file and reloads a runtime that must support
  reloading.
- A Lisp agent evaluates a form in an already running image. Redefinition is a
  normal operation.

The kernel contains the agent loop and the extension points around it. Policies
and product choices live outside the kernel as ordinary Emacs Lisp. This
includes approval rules, compaction, sandboxing, provider adapters, and the chat
UI. The agent can inspect, change, and load that code with the same tools used
for other Emacs Lisp.

The design builds on [pi](https://pi.dev): a small agent loop, a documented
extension API, and documentation the agent can reach through its own tools.
Section 13 compares the two systems and explains the differences required by
Emacs Lisp.

---

## 2. Design Principles

**P1. Keep policy outside the kernel.**
The kernel provides extension points around operations such as tool dispatch.
Extensions decide whether a particular operation requires approval, must run in
a sandbox, or should be rejected.

**P2. Frontends and extensions use the public API.**
The chat frontend uses the same API available to extensions. If a frontend needs
private kernel state, the public API is incomplete and must be extended.

**P3. Persist each transcript entry when it is created.**
`eval` runs in-process, so the agent can damage the running Emacs image. An
append-only transcript lets the user restart Emacs and resume from the last
persisted entry.

**P4. Treat public data structures as API.**
Frontends and extensions depend directly on entry structs. Changing a public
struct is a breaking change; adding a function is not.

**P5. Use one extension mechanism for related behavior.**
Approval, blocking, rewriting, and sandbox routing all use an asynchronous
filter around tool dispatch. The kernel does not expose a separate mechanism
for each policy.

**P6. Document APIs where Emacs can inspect them.**
Conceptual and architectural documentation belongs in prose. Function,
variable, hook, and struct-slot documentation belongs in docstrings available
through `describe-function` and `describe-variable`.

**P7. Separate providers from wire protocols.**
A provider describes a service and its model catalog. An API adapter implements
a wire protocol. A new provider that uses an existing protocol must require
only a small catalog entry.

**P8. Extensions require no build step.**
An extension is an Emacs Lisp file loaded with `load-file`. Benedict does not
add transpilation, bundling, or a separate module loader.

---

## 3. System Overview

### 3.1 Layers

```
┌─────────────────────────────────────────────────────────────┐
│  Frontends          benedict-chat, batch mode, RPC          │
├─────────────────────────────────────────────────────────────┤
│  Distro             approvals, skills, prompts, compaction, │
│  (bundled exts)     eval/files/introspect tools, store       │
├─────────────────────────────────────────────────────────────┤
│  Providers          vercel-ai-gateway, openai-codex, ...     │
│  APIs               openai-responses, anthropic-messages     │
├─────────────────────────────────────────────────────────────┤
│  KERNEL             message · tool · provider · session ·    │
│                     core (reducer + hooks)                   │
└─────────────────────────────────────────────────────────────┘
```

Dependency direction is strictly downward. The kernel requires nothing above it.
Every layer above the kernel is optional: `benedict-core` plus a fake provider is
a complete, testable agent runtime with zero tools and no UI.

### 3.2 Module map

| Module | Layer | Responsibility |
|---|---|---|
| `benedict-message.el` | kernel | Entry structs, content blocks, tree accessors |
| `benedict-session.el` | kernel | Session struct, transcript head, queues, hook definitions and scoping (D15) |
| `benedict-tool.el` | kernel | Tool struct, registry, invocation protocol |
| `benedict-provider.el` | kernel | Provider/API registry, dispatch, model records |
| `benedict-core.el` | kernel | Reducer, run state machine |
| `benedict-schema.el` | kernel | Parameter DSL → JSON Schema |
| `benedict-http.el` | support | SSE reader, result filters, low-level request retry, error-body extraction |
| `benedict-log.el` | support | Level-gated logging and a debug ring |
| `benedict-api-transform.el` | provider | Canonical→wire lowering, cross-model degradation |
| `benedict-api-stream.el` | provider | The shared auth→build→HTTP→parse path (D19) |
| `benedict-api-*.el` | provider | Wire protocol adapters |
| `benedict-provider-*.el` | provider | Service catalog entries |
| `benedict-auth.el` | provider | Credential store, OAuth refresh serialization |
| `benedict-store.el` | distro | Append-only transcript log and conversation lifecycle |
| `benedict-eval.el` | distro | `eval-elisp` tool |
| `benedict-project.el` | distro | Captured project identity, scoped instructions, editor snapshots |
| `benedict-files.el` | distro | structured `read-file`, `write-file`, `edit-file`, and `search` tools |
| `benedict-artifacts.el` | distro | session-owned retained output and ranged reads |
| `benedict-process.el` | distro | asynchronous subprocess jobs and lifecycle cleanup |
| `benedict-introspect.el` | distro | bounded live function/variable documentation and apropos data |
| `benedict-approvals.el` | distro | session-scoped dispatch approval policy and sanitized decision records |
| `benedict-retry.el` | distro | Visible request-attempt retry policy above sessions |
| `benedict-retry-http.el` | distro | Safe HTTP failure classification for request retry |
| `benedict-compact.el` | distro | context compaction |
| `benedict-skills.el` | distro | Agent Skills discovery, selection, and inert instruction loading |
| `benedict-prompts.el` *(planned)* | distro | planned prompt template commands |
| `benedict-chat*.el`, `ui/` | frontend | Chat buffer and render components |

### 3.3 Responsibilities outside the kernel

- **Approval, permission, budget, and audit.** These are dispatch filters and
  observation hooks. See §6.4.
- **Compaction.** A context filter. See §5.6.
- **Persistence.** The kernel emits entries; the store subscribes. The kernel
  never touches the filesystem.
- **Worker/sandbox delegation.** A tool whose handler routes elsewhere. The
  kernel cannot tell the difference between a local and a remote tool.
- **Provider adapters.** The kernel defines the normalized event protocol, not
  its wire-format implementations.
- **Model catalogs, pricing, token counting.** Provider-layer concerns.
- **Slash commands, skills, prompt templates.** Text expansion above the kernel.
- **User interfaces.** The approval extension owns approval prompts and asks the
  attached frontend to present them.

---

## 4. The Kernel

The six kernel modules must contain fewer than 1,500 lines of code. Exceeding
that limit is a reason to check whether a responsibility from §3.3 has entered
the kernel.

This limit excludes docstrings, comments, and blank lines. §10.2 requires
detailed API docstrings, so total file length is not a useful measure of kernel
scope. At the end of Phase 2, the six modules contained 1,226 lines of code and
3,069 total lines.

### 4.1 Public API

The entire kernel surface:

```elisp
;; Lifecycle
(benedict-session-create &key system-prompt model provider tools store transcript)
(benedict-session-submit session input)      ; user text/content -> starts a run
(benedict-session-steer session content)     ; queue for injection mid-run
(benedict-session-follow-up session content) ; queue for after the run would stop
(benedict-session-abort session)

;; Transcript
(benedict-session-head session)              ; current tip entry id
(benedict-session-path session &optional id) ; root..head list of entries
(benedict-session-entry session id)
(benedict-session-children session id)
(benedict-session-fork session id)           ; move head; next append branches
(benedict-session-streaming-entry session)   ; the live partial entry (§4.3)
(benedict-session-note session content &optional meta)   ; append + announce

;; Tool availability (§6.6)
(benedict-session-tool-list session)         ; the tools offered, resolved now

;; Scoped hooks (§4.4.1)
(benedict-session-add-hook session hook fn &optional depth)
(benedict-session-remove-hook session hook fn)

;; Extension state
(benedict-session-get session key &optional default)
(benedict-session-put session key value)

;; Registries
(benedict-tool-register tool)
(benedict-tool-unregister id)
(benedict-tool-get id)
(benedict-tool-list)
(benedict-provider-register provider)
(benedict-api-register api)
(benedict-model-resolve spec)                ; "vercel-ai-gateway/openai/gpt-5" -> model

;; Provider dispatch (§7.2)
(benedict-provider-stream model request handler)  ; -> cancel thunk
```

The public contract also includes the hook variables in §4.4, the dynamic
variable `benedict-current-session`, and `benedict-core-defer-function` (D13).
Request identity and dispatch capture semantics are fixed by D27: filters may
replace the canonical request, but the final model origin and offered tools are
captured once for the outstanding request before provider dispatch.

`benedict-session-model` is configuration for the **next request**, not a
rewrite of an in-flight stream.  The kernel captures the final request's model
origin and offered tool objects at dispatch.  A request filter may override that
model and tool list for this particular request; the filtered request is
authoritative and is validated at the kernel/provider boundary.

`:transcript` adopts an existing tree rather than creating one, which is how a
session is resumed from a log: `benedict-store-load` returns a transcript and
the session keeps its conversation ID. Writable continuation supplies a fresh
entry namespace (§5.5).

`benedict-session-note` is the only public function that both appends and
announces an entry (D24). By contrast, `benedict-session-append` only changes the
tree; it does not notify the store or renderer. Extensions may create notes to
persist their state (§9.3) or record forms that changed the running image
(§10.3). They may not create `user` or `assistant` entries, because those roles
must remain a record of the conversation.

The registry API includes `benedict-tool-unregister` so callers never need to
modify its private hash table. This does not conflict with §9.2: extensions do
not need a teardown lifecycle, but a caller may still withdraw a tool.

With live tool lists (D23), unregistering a tool removes it from the next request
of every session that selects the registry. To remove a tool from only one
session, change that session's selection instead.

`benedict-session-tool-list` computes a session's available tools on demand, as
required by D23. A tool registered during a run is therefore available on the
next request. Frontends must call this function instead of reading the session
slot, whose value may be a selector rather than a current list.

`benedict-session-get` and `benedict-session-put` give extensions a place to
store session-local state. Without them, each extension would need its own weak
hash table keyed by session. §4.4.1 shows a global filter reading a `:trusted`
session property.

The `:store` slot is an opaque handle. The kernel keeps it so extensions can find
a session's store without a registry, but never calls it or accesses the
filesystem. Persistence remains an `ext/` responsibility implemented through
observation hooks.

### 4.2 Run state machine

Emacs is single-threaded and has no `await`, so the kernel uses a reducer. Each
call inspects the session state, dispatches one asynchronous action, and arranges
for its callback to re-enter the reducer. This makes every transition explicit
and lets tests drive the kernel synchronously with a scripted provider.

**States:**

| State | Meaning |
|---|---|
| `idle` | No active run |
| `provider-wait` | Request in flight, stream events arriving |
| `tool-dispatch` | Tool calls passing through the dispatch filter chain |
| `tool-wait` | One or more tools outstanding (executing, or suspended on approval) |
| `stopping` | Abort requested; draining outstanding work |

**Transitions:**

```
idle ──submit──────────────────────────────────► provider-wait
provider-wait ──stream :done, no tool calls────► [continue?] ──► provider-wait
                                                              └► idle
provider-wait ──stream :done, tool calls───────► tool-dispatch
provider-wait ──stream :error──────────────────► idle
tool-dispatch ──all dispatched─────────────────► tool-wait
tool-wait ──last tool result appended──────────► [continue?] ──► provider-wait
                                                              └► idle
any ──abort────────────────────────────────────► stopping ────► idle
```

`[continue?]` runs `benedict-continue-predicate-functions`, then drains the
steering queue, then the follow-up queue. If a predicate vetoes and both queues
are empty, the run ends.

Two continuation rules are not visible in the diagram:

1. **The default depends on the incoming edge.** A turn that produced tool
   results continues by default because the model has not seen them yet. Stopping
   there would strand the work. A turn that produced only text stops by default.
2. **Queued input overrides a veto.** A drained steering or follow-up message
   continues the run whatever a predicate returned. A budget filter is a policy
   about the agent's own momentum; a human's queued message is not the agent's
   momentum. The veto is still recorded as the stop reason, so if the queues
   empty and the predicate still objects, the run ends with the reason intact.

Steering drains before follow-ups, and only when steering had nothing does a
follow-up get taken: a steering message has already kept the run alive, so the
follow-up can wait for the next boundary rather than piling in behind it.

**Central function:**

```elisp
(defun benedict-core--advance (session)
  "Dispatch the next action for SESSION based on its run state.
Called on submit and re-entered from every asynchronous completion."
  (pcase (benedict-session-state session)
    ('provider-wait  (benedict-core--request session))
    ('tool-dispatch  (benedict-core--dispatch-next-tool session))
    ('tool-wait      nil)                       ; waiting on callbacks
    ('stopping       (benedict-core--drain session))
    ('idle           (benedict-core--maybe-start session))))
```

**Turn and run.** A *turn* is one assistant message plus the tool results it
produced. A *run* is the sequence of turns from a submit until the state returns
to `idle`. Both have start/end hooks.

**Queue drain semantics.** Both queues drain **one message per boundary** by
default, controlled by `benedict-queue-drain-mode` (`one-at-a-time` or `all`).

One-at-a-time is the default because it produces finer interleaving: if the user
types three corrections while the agent works, injecting all three at a single
boundary means the agent never gets to act on the first before seeing the third,
and the later messages were often written without knowledge of what the first
would change. Draining one preserves the conversational structure the user
intended. `all` exists for scripted and batch use, where the messages are a
prepared sequence rather than reactions.

**Reentrancy.** `benedict-core--advance` must never be called from within itself.
Asynchronous callbacks that complete synchronously (a fast fake provider, a sync
tool) must defer re-entry via `run-at-time 0 nil` to keep the stack flat and the
state machine legible. This is a hard rule; violating it produces stack overflows
under scripted providers in tests.

**Callback ownership and failure.** Every outstanding operation belongs to one
immutable run object, request generation, and (for a tool call) tool-operation
identity (D27).  A callback is checked against all three and consumed before it
calls provider, tool, or extension code; a consumed or stale callback is a no-op.
Run-start observers see an active run, so resubmission queues steering, and an
abort from run-start prevents provider dispatch.  After any observer that can
end or replace a run, the reducer rechecks run identity.  Queued input is not
silently restarted during failure cleanup and remains queued for explicit later
handling.

A request-preparation failure yields one failed assistant attempt.  A lifecycle
or persistence observer failure stops the run with `error`; the first Elisp
condition data is available through `benedict-session-last-error`.  Already
completed side effects are never retried implicitly.

### 4.3 Streaming and the partial entry

The kernel owns the accumulator. When a provider stream opens, the kernel creates
an assistant entry with empty content and installs it as the session's
*streaming entry*. Stream events mutate it in place and are then re-emitted as
hooks carrying only a block index and a delta.

```elisp
(benedict-session-streaming-entry session)  ; the live, partially-built entry
```

Frontends re-render the referenced block from the streaming entry rather than
accumulating deltas themselves. This is a deliberate divergence from pi, which
attaches a complete `partial` message to every stream event; that is correct for
an immutable-message TypeScript runtime and wasteful in Emacs, where in-place
mutation plus region re-render is the idiom.

The streaming entry is **not** appended to the transcript or written to the store
until the stream terminates. A failed or aborted stream still produces a terminal
entry (with `stop-reason` of `error` or `aborted` and an `error-message`), so the
transcript never contains a half-written entry and never silently loses a turn.
Provider-stream attempts are never retried inside the transport.  Every failed
attempt becomes one such visible, persisted terminal entry.  A retry is a new run
from the current head, started with `(benedict-session-submit session nil)`; it is
neither a kernel state nor a transcript fork.  This preserves partial failed
output for the reader while structural repair (§7.8.6) keeps that entry out of
the next model request.

Callback invalidation is terminal: abort bumps the generation before invoking
cancellation, and late provider events cannot mutate a later run.  Cleanup is
non-recursive: cancellation is attempted at most once, the session reaches
`idle`, and remaining terminal observers are each attempted once even when one
signals.  The first condition is preserved in `benedict-session-last-error`;
provider-reported errors remain in their terminal entry and do not populate that
slot.  Persistence failures are reported visibly, and the contract never
claims that an error record was saved when its write failed.

**A streaming entry has no id.** Ids are minted at append time, so the entry
carried by `benedict-entry-start-functions` for a stream is identified only by
object identity until `benedict-entry-end-functions` fires with the same object,
appended. Renderers must key their regions on the object, not on the id. This is
not an accident of implementation: reserving an id up front would either mint ids
that a failed stream never uses or need a second counter to reconcile, and the
tree's id contract (§5.5) is worth more than saving renderers an `eq`.

**A superseded stream's events are discarded.** The session carries a generation
counter that an abort and each new request bump; the kernel drops any event, and
any tool continuation, arriving under a stale one. Providers are asked to stop
via a cancel thunk (§7.2) but are never trusted to stop promptly, which is what
makes abort correct against an adapter that is mid-buffer when it is cancelled.

### 4.4 Hooks

Emacs already distinguishes the three hook kinds this system needs, and the
kernel uses each idiomatically.

**Observation** — `run-hook-with-args`, return values ignored:

| Hook | Arguments |
|---|---|
| `benedict-run-start-functions` | `(session)` |
| `benedict-run-end-functions` | `(session)` |
| `benedict-turn-start-functions` | `(session)` |
| `benedict-turn-end-functions` | `(session entry results)` |
| `benedict-entry-start-functions` | `(session entry)` |
| `benedict-entry-update-functions` | `(session entry block-index delta)` |
| `benedict-entry-end-functions` | `(session entry)` |
| `benedict-head-change-functions` | `(session old-id new-id)` |
| `benedict-tool-start-functions` | `(session invocation)` |
| `benedict-tool-end-functions` | `(session invocation result)` |
| `benedict-state-change-functions` | `(session old new)` |

`benedict-head-change-functions` fires whenever the transcript head moves other
than by an append — that is, on every fork. Two subscribers need it and neither
can be served by the entry hooks: the store must write a head marker (§5.4) or a
session that ends on a fork reloads on the wrong branch, and the renderer must
re-draw the branch affordance (§11.3). An append moves head too, but
`benedict-entry-end-functions` already covers that case, so this hook fires only
for the moves nothing else reports.

**Veto** — `run-hook-with-args-until-success`, first non-nil wins:

| Hook | Arguments | Non-nil means |
|---|---|---|
| `benedict-continue-predicate-functions` | `(session)` | stop after this turn; value is the reason |

**Transform** — filter chain, each function takes and returns a value:

| Hook | Signature |
|---|---|
| `benedict-context-filter-functions` | `(entries session) -> entries` |
| `benedict-request-filter-functions` | `(request model session) -> request` |
| `benedict-request-prepare-functions` | `(request next fail) -> cancel-thunk-or-nil` |
| `benedict-tool-result-filter-functions` | `(result invocation) -> result` |

**Synchronous execution guards** — return values are ignored; a signal blocks
execution. Guards are effect-free. `benedict-request-execution-guard-functions`
receives `(session request)` after preparation and validation immediately before
provider dispatch. `benedict-tool-execution-guard-functions` receives
`(session invocation)` immediately before tool execution. A request invalidated
by a guard is not dispatched.

**Synchronous operation context** — `benedict-operation-context-functions`
receives `(session next)` and calls the zero-argument `next` exactly once before
returning. Its dynamic bindings surround the final provider or tool operation,
including after asynchronous preparation or authorization has resumed. Invalid,
repeated, retained, or caught-but-incomplete continuations signal
`benedict-session-error`; hook failures follow the owning operation's failure
path. A quit or throw before the operation begins fails its still-current run
before propagating; cleanup must not fail a replacement run. Wrapper return
values are ignored in favor of the
operation's result. The kernel supplies the boundary, not a directory policy.

**Async intercept** — continuation-passing chain:

| Hook | Signature |
|---|---|
| `benedict-tool-dispatch-functions` | `(invocation next)` |

The dispatch chain is the load-bearing one. See §6.4.

Request preparation runs after synchronous context and request filters and
before provider dispatch.  NEXT and FAIL share once-only ownership, are bound
to the active run and generation, and become inert after abort.  A preparer may
return a cancellation thunk for held work.  The kernel provides this lifecycle
seam but no summarization or compaction policy.

Hook failures are terminal when caught by the kernel.  A tool handler failure
before DONE yields one failed tool result; a downstream result-filter failure
after DONE is a terminal run error and appends no tool result.  A lifecycle or
persistence observer failure likewise stops the run with `error`.  Terminal
notification is attempted once per observer and is not described as successful
when an observer signals.  The opaque extension properties plist remains
extension owned; the kernel does not reserve keys there.

#### 4.4.1 Scope: global and session-local

Hooks are global variables, but multiple sessions coexist in one image — an
always-on assistant alongside an ad-hoc coding session, or an interactive session
alongside a sandboxed worker. A project-local extension loaded for one project
must not intercept tool calls in another, and a worker session must not inherit
the interactive session's approval prompts.

Two mechanisms, both cheap:

**Session-local hook lists.** Each session carries its own hook table. Every
hook run concatenates the default global value first and the session-local list
second, independently of the current buffer. A global hook's `t` marker, when
present, is discarded; buffer-local values are not consulted. The session-local
table is the only session scope.

Buffer-local hooks are the tempting Emacs-native answer and are wrong here:
headless sessions have no buffer, and binding the correct buffer around every
asynchronous dispatch is fragile.

```elisp
(benedict-session-add-hook session 'benedict-tool-dispatch-functions #'fn &optional depth)
(benedict-session-remove-hook session 'benedict-tool-dispatch-functions #'fn)
(benedict-session-set-terminal-hook session 'benedict-tool-dispatch-functions #'fn)
(benedict-session-clear-terminal-hook session 'benedict-tool-dispatch-functions #'fn)
```

This is the mechanism for scoped policy. It does not establish an isolation
boundary against image-wide Elisp: global hooks, advice, variables, and
registries remain image-wide.

**Dynamic binding of the current session.** The kernel binds
`benedict-current-session` at every hook invocation, every resumed dispatch
chain step, and every tool-handler entry, so a *globally* registered function
can discriminate without every extension author being forced to thread a
session argument.

```elisp
(defun my-approvals--dispatch (invocation next)
  (if (benedict-session-get benedict-current-session :trusted)
      (funcall next invocation)
    (my-approvals--confirm invocation next)))
```

Observation hooks already receive `session` as their first argument; the dynamic
variable exists for the transform and dispatch chains, whose signatures are
shaped by the value they operate on rather than by the session. The dynamic
binding does not follow arbitrary timers created by extension code: callbacks
that outlive the hook invocation must capture `SESSION` lexically.

**Ordering across scopes.** Global hooks always run before session-local hooks.
`add-hook`'s `DEPTH` applies within each scope only; there is no cross-scope
depth sort. Thus a local negative depth cannot precede a global hook. Equal
depths retain Emacs's existing global tie behavior and session-local insertion
order; repeated named session-local registration replaces and re-inserts the
function. Authors whose policy chain depends on order should install those
functions together in the appropriate scope.

A session may additionally own one terminal function per hook. It always runs
after global and ordinary session functions, including a greatest-depth function
registered later. Installing a different terminal owner signals rather than
silently weakening the existing boundary. Approval uses this position so no
later router or rewriter can change an invocation after authorization.

### 4.5 Data model

```elisp
(cl-defstruct (benedict-entry (:constructor benedict-entry-create)
                              (:copier nil))
  id          ; unique string, stable across restarts
  parent      ; id of the preceding entry, nil at root
  role        ; user | assistant | tool-result | note
  content     ; list of content blocks
  timestamp   ; float-time
  meta)       ; plist: provider, api, model, usage, stop-reason, error-message, ...

;; Content blocks are plists tagged by :type.
;;   (:type text     :text "..." :signature "...")
;;   (:type thinking :thinking "..." :signature "..." :redacted nil)
;;   (:type image    :data "<base64>" :mime-type "image/png")
;;   (:type tool-call   :id "..." :name eval-elisp :arguments (:form "...") :signature "...")
;;   (:type tool-result :id "..." :name eval-elisp :content (...) :error-p nil)
```

**Roles are exactly those four.** There is deliberately no `system` role: the
system prompt is a property of the session (§4.1 `:system-prompt`), not an entry
in its transcript. It is not part of the branching history, it is not produced by
a turn, and giving it an entry would mean every consumer of the transcript had to
special-case the first one.

**Origin tagging.** Every assistant entry records the `provider`, `api`, and
`model` that produced it, in `meta`. This is not diagnostic metadata — it is
load-bearing. A transcript may contain entries from several different models, and
each must be lowered to the wire according to its own origin, not the
conversation's current model. See §7.8.

**Signatures** are provider-opaque blobs attached to content blocks: an OpenAI
reasoning item id, an Anthropic thinking signature, a Google thought signature.
They are meaningless to Benedict and must never be interpreted — only stored,
replayed to the model that issued them, and discarded for any other model.

Content blocks are plists rather than structs because they cross the JSON
boundary constantly and because frontends dispatch on `:type` in `pcase`.
Entries are structs because they are long-lived, carry identity, and benefit from
typed accessors.

**`role note`** is for entries that are part of the record but not ordinarily
sent to a provider: extension annotations, git checkpoints, model-change markers
(§7.8.8), UI markers, and evaluated forms that modified the runtime (§10.3).

By default the context filter drops them. A note may opt *into* provider context
with `:context t` in its meta:

```elisp
(benedict-entry-create :role 'note
                       :content '((:type text :text "User prefers ISO dates."))
                       :meta '(:context t :source my-extension))
```

Context-flagged notes are what make durable instructions possible, so they
interact with compaction deliberately: **compaction re-emits context-flagged
notes from the compacted range after the summary entry.** A reminder injected at
turn three survives a compaction at turn forty. Un-flagged notes are summarized
away with everything else. Without this rule, "remember X for the rest of this
session" silently stops working at the first compaction, which is the failure
mode worth engineering against.

---

## 5. The Transcript Tree

### 5.1 Model

Every entry carries a `parent` id. The in-memory transcript indexes a tree of
entries, and its `head` identifies the current tip.

- **Append:** Create an entry with `:parent head`, add it, and move `head` to it.
- **Fork:** Move `head` to an earlier entry. The next append creates a
  sibling.
- **Materialize:** Follow `parent` from `head` to the root, then reverse the
  result to produce the conversation.

Persistence publishes immutable page records (§5.4). A fork publishes a
successor header recording the head move; existing records are never rewritten.
This supports the durability requirement in P3.

### 5.2 Why day one

Retrofitting a tree would require changes to the store, reducer, renderer, and
every extension that walks the transcript. Supporting it from the start adds an
`id`, a `parent`, a `head`, and a path function, roughly sixty lines.

### 5.3 What it buys

| Capability | Implementation |
|---|---|
| Undo | Move `head` to an ancestor |
| Retry with a different model | Fork, change model, resume |
| Edit-and-resubmit | Fork at the user entry's parent, append the edited entry |
| A/B comparison | Two branches from one fork point |
| Non-destructive compaction | §5.6 |

"Undo" here is conversation-only: it changes which transcript branch is sent
to the model.  It does not reverse buffer edits, files, definitions, subprocess
effects, network calls, or any other tool side effect.

### 5.4 Page format and replay

A page represents a conversational continuation. Start one on creation,
independent writable resume, an actual fork or successful compaction. Ordinary
turns stay on the current page. Resolve
`benedict/sessions` under `xdg-data-home` at call time unless overridden.
Discover sessions only from `<session-id>.pages/` directories. Ignore and leave
`<session-id>.eld` files untouched, including when a page directory shares the ID.

Format 3 stores each page as a single append-only file within
`<session-id>.pages/`: `root.page` for the initial page and `<page>.page` for
each continuation page (32 lowercase hex digits). Reserve `root` as the initial
page ID. Each record in a `.page` file is framed in `utf-8-emacs-unix` bytes as:

```text
<byte-length>\n<exact-prin1-bytes>\n
```

where `<byte-length>` is the unsigned decimal byte length of
`<exact-prin1-bytes>` (one `prin1` plist, framed unambiguously even when symbols
contain literal newlines), followed by a single LF. Reject trailing garbage or
malformed framing. Ordinal 0 is the first record (header); subsequent records
have consecutive decimal ordinals starting at 1:

```elisp
(:format 3 :session-id S :page P :n 0 :kind KIND :base CURSOR :head H)
(:prev CURSOR :type entry :entry ENTRY)
(:prev CURSOR :type seal)
```

Readers also support legacy format 2 pages (`root`, `<page>.0`, `<page>.<n>`,
one `prin1` plist per file) without rewriting them. New pages and continuations
always write format 3 `.page` files, and may pin a format 2 `:base` cursor.

A cursor is `(page ordinal sha256-of-exact-record-bytes)` within one
conversation (for format 2, the exact file bytes; for format 3, the exact
`<exact-prin1-bytes>` payload).
The base cursor pins all history consumed, including branches outside the
starting head's path. The header kind determines how to start replay:

- `root` starts empty with nil base and head.
- `resume` inherits the selected cursor's resulting head.
- `fork` selects an existing entry in the base or nil. Moving to the current
  head does nothing. The header itself persists the move, even before a turn.
- `summary` selects the parent of the replacement and includes `:entry` with
  the summary and reconstruction metadata. Replay this entry at ordinal zero
  after selecting its parent. The resulting head is the summary.

For fork and summary, publish the new header against the writer's current
cursor, then retire its prior page without a separate seal. The link transfers
writing to the new namespace. Never append to the old page after this point.
Before publication, failure leaves the previous head intact. On uncertainty
reload rather than rolling back a possibly published transition. A `resume`
never retires another writer. Compute tips from ancestry for all kinds: an
intentional successor supersedes its base, never a concurrent sibling.

A successor names the immediately preceding cursor on its page.
Replay the base prefix, then local events in numeric order. An entry carries
its original ID, parent, role, timestamp, content and metadata. Validate its
parent against the current head, index it once and advance. A seal ends the page.
Reject unknown versions or events, missing dependencies, cycles, gaps, digest
mismatches, duplicate IDs, impossible moves and records after seal. Strict load
signals on damage. Inspection may show validated prefixes with diagnostics,
never pass them off as clean. Never evaluate forms. A conversation does not
require a recorded agent configuration to be inspected or resumed.

#### Publication

Require a private local directory, exclusive creation and atomic no-replace hard
links for page headers. Reject unsafe path components, symlink escapes, remote
handlers and unsupported operations. Network and synced directories are
unsupported, even when mounted locally. Create directories as 0700 and files as
0600 from birth.
Reserve a new conversation by exclusive directory creation. Publish the root
header (`root.page`) before any entries. An empty reservation is incomplete,
never a reusable ID. Claim each subsequent page (`<page>.page`) by publishing
its header exclusively. Never reopen an existing page for writing.

For a page header (ordinal 0), write the framed record to a private sibling
temporary file exclusively with `create-lockfiles` bound to nil, close it,
verify the bytes and decoded record, then call `add-name-to-file` with overwrite
nil to claim `<page>.page`. The link is publication. Unlink only the writer's
own temporary name. Ignore staging names on replay.

For subsequent events on an owned page (ordinal ≥ 1), verify the serialized
bytes and round-trip decode before writing, then append the framed record
`<byte-length>\n<exact-prin1-bytes>\n` to `<page>.page` with `create-lockfiles`
nil and `write-region-inhibit-fsync` nil. Acknowledge only after successful
publication. A crash during or after an append can leave an unacknowledged or
truncated trailing record; never overwrite earlier bytes or retry blindly. A
write error or uncertain publication retires the handle, reports failure and
blocks further dispatch until reload. A cleanup error cannot undo publication.
Serialize callbacks within a writer and reject reentrant writes. Close once
after pending writes, seal and retire. A crash needs no takeover, truncation or
lock recovery (continuation starts a fresh page from the last valid cursor).

P3 covers Emacs process failure. Request file sync on every write. Neither
readability nor successful publication proves a caller saw success or that
file and directory changes will survive power loss.

The following print bindings are part of the file format. Their default values
can produce a truncated, unreadable, or non-durable log:

| Binding | What it prevents |
|---|---|
| `print-length`, `print-level` nil | Prevents interactive print settings from truncating long content to `...`. |
| `float-output-format` nil | Preserves float precision regardless of the user's display format. |
| `print-circle t` | Prevents `prin1` from looping on a cyclic value and emits labels that `read` understands. |
| `print-escape-newlines`, `print-escape-control-characters` | Escapes newlines and control characters in strings. Symbols can still contain literal newlines. |
| `coding-system-for-write 'utf-8-emacs-unix` | Preserves Emacs's internal representation and uses LF on every platform. Pair it with an explicit `coding-system-for-read`. |
| `write-region-inhibit-fsync` nil | Requests file sync in batch and `--script` runs, where this variable defaults to non-nil. |

#### Snapshots and recovery

Capture published names once, resolve dependencies directly even if omitted
by a racing listing, and validate immutable prefixes. Retry an inconsistent
scan or report damage, never skip a gap. This is a dependency-closed view,
not a global instant. Refresh to see later publication. Compute maximal event
cursors by ancestry, not entry leaves, timestamps or a shared latest pointer.
Treat a seal as status on the preceding cursor, not a competing continuation.
A continuation always pins the pre-seal cursor. A header counts as a position, even before the first entry. If B continues
A:4 and A publishes A:5, both tips survive. If A merely seals at 4, only B
remains maximal. Recheck a selected cursor and head before continuing. Never
silently advance a selection. A concurrent advance creates another branch.

#### Session reconstruction

Persistence records conversation data, not executable session state. The store
loads the selected transcript and creates a session with the original ID and the
caller’s current model, tools, prompt and setup. History is not a recipe for
restoring hooks, profiles, permissions or extensions. Project association is
extension-owned data; old metadata remains inert. Closures, pending callbacks,
process objects and credentials are never restored, and recorded forms are never
auto-evaluated. Read-only inspection does not attach a writer. Live sessions are
reused by store directory and ID without applying new settings.

### 5.5 Identity

The canonical store directory and validated session ID identify the conversation.
Generate new session IDs with a UTC timestamp and 128-bit random hex suffix.
Generate continuation page names as 32 lowercase hex digits. On definite
reservation collision retry generated names, never silently change a supplied
session ID. Exclusive publication, not randomness, establishes ownership.

`core/benedict-message.el` accepts an opaque namespace on the transcript before
minting. Stored IDs use `<session-id>-e<decimal>@<page>`. The local counter
starts at one in each fresh namespace. A summary consumes counter one. Parse
unstored `<session-id>-e<decimal>` separately. Reject namespace conflicts before
writing. Core knows nothing about files or scans.

### 5.6 Compaction as a fork

Compaction does not delete history. It replaces a context prefix by a new branch:

1. Choose the path segment to replace, ending immediately before a preserved
   suffix (or at the current head for a complete-prefix replacement).
2. Append a summary entry whose `parent` is the entry immediately before that
   segment, or nil when the replacement starts at the root.
3. Move `head` to the summary entry and retain the old branch, suffix entries,
   ids, and parent links unchanged.

Prepare the summary off the live path. Recheck both the source cursor and
head before publication. If either changed, discard the candidate. Publish
one `summary` header (§5.4), never a separate rewind followed by an append.
Store the original head, replaced range, retained suffix IDs and applicable
note IDs in that same record. Reconstruct each retained instruction once.

The original branch remains in the log and can still be navigated and rendered.
Compaction therefore changes the active context without destroying history.

Context-flagged notes (§4.5) from the replaced range are re-emitted after the
summary entry, so durable instructions survive.  A context filter may record
the retained suffix and note ids in namespaced metadata for reconstruction; it
does not mutate the transcript directly. The manual summary request uses
validated source entries, excludes the contextual notes retained separately,
and includes earlier validated summary entries. This avoids sending retained
foreign project instructions to the summarizer after detach or relocation; it
does not erase material already present in conversation or older summaries. A
prefix containing only retained notes is not itself a summarizable prefix.

#### Trigger points

Compaction uses both hooks for different purposes:

| Hook | Role | Fires when |
|---|---|---|
| `benedict-request-prepare-functions` | Generate or await a summary, fork, and resume with the replacement request. | Estimated context exceeds a soft threshold (default 70% of the model's window) |
| `benedict-context-filter-functions` | Synchronously reconstruct an existing compacted context from durable metadata. | A later request or resumed session sees a compaction marker. |
| `benedict-continue-predicate-functions` | Safety net. Stop the run cleanly. | A hard limit is hit, or compaction itself cannot free enough |

The preparation chain lets the run continue after adding a visible compaction
marker. The continuation predicate stops the run with a reason when compaction
cannot make the next request fit. Request preparation must also check the hard
limit before dispatch: the first request has no preceding turn boundary, and
queued input can override a continuation veto (§4.2).

The table describes the automatic policy. For the first release,
[SPEC-002 R7](SPEC-002--First_Release_Acceptance.md#r7-stop-a-runaway-run-and-continue-a-long-conversation)
requires a warning on crossing the soft threshold and a manual compaction command,
not an automatic model call or routine estimate notes. The warning re-arms below
the threshold; the estimate remains available separately. Both policies preserve
the original branch and enforce the hard limit. Thresholds belong to the extension.

---

## 6. Tools

### 6.0 Why tools exist

Every Benedict tool is an Emacs Lisp function, and `eval-elisp` can call any
function. Tools still provide two properties that arbitrary evaluation cannot:
explicit availability and decidable calls.

`benedict-deftool` marks a function as intended for a model to call. The tool
registry is therefore a curated set, not a second function namespace. A tool's
description is prompt text written for the model; a function docstring is API
documentation written for a programmer or agent inspecting Emacs. One cannot be
derived reliably from the other.

A tool call also has a fixed meaning before execution: its name identifies the
operation and every argument is already a literal value. An arbitrary
s-expression does not have that property:

```elisp
(delete-file (compute-target))                      ; the argument is not in the form
(my-macro x)                                        ; the surface is not the expansion
(funcall (intern (concat "delete-" "file")) target) ; the head is not in the form either
```

`macroexpand-all` can run arbitrary code, and the values that determine behavior
may not appear in the original form. A policy can either judge such forms with
heuristics or restrict itself to a decidable subset. Tool calls define that
subset: a literal operation name applied to literal arguments.

The wire format is not what makes this safe to inspect. A quoted list is as inert
as JSON. The relevant property is that no evaluation remains before the call's
meaning is known.

Policies can also define narrower subsets of `eval-elisp`. For example, a
dispatch filter could allow a whitelisted function with literal arguments, such
as `(project-find-files "src")`, while rejecting
`(project-find-files (compute-path))`. This belongs in an extension (§9.7), not
the kernel.

Before approval, sandboxing, and delegation arrive in Phase 6, a tool's immediate
value is its explicit promotion to the model. Promotion should therefore be
cheap. The common case should lift an existing function, derive its schema from
the argument list, and ask the author only for the description shown to the
model. The DSL in §6.1 remains available for definitions that need more control.

### 6.1 Definition

```elisp
(benedict-deftool eval-elisp
  :label "Evaluate Elisp"
  :description "Evaluate an Emacs Lisp form in the running image and return the
result. This is the primary mechanism for inspecting and modifying Benedict
itself."
  :parameters '((form :type string :required t
                      :description "A single Emacs Lisp form."))
  :handler (lambda (invocation done)
             (funcall done (benedict-eval--run
                            (benedict-tool-arg invocation :form)))))
```

`benedict-eval--run` returns a whole result rather than content, because it has
to be able to set `error-p`: a form that signals is answered, not raised (§6.4),
and only the handler knows the difference.

`:parameters` is a small DSL compiled by `benedict-schema.el` into JSON Schema.
Supported: `:type` (`string`/`integer`/`number`/`boolean`/`array`/`object`),
`:required`, `:description`, `:enum`, `:items`, `:properties`. Anything more
exotic is passed through as a literal schema fragment.

`:type` is **mandatory** on every parameter (D8), and the six listed types are
the whole set — no `int`/`float`/`bool` aliases, because `describe-function` is
the DSL's documentation (§10.2) and it is worth more that the documented set is
the real one than that a convenience alias happens to work. Pass-through is
**per key** (D7): an unrecognized key is copied verbatim into that parameter's
own fragment, so `:minimum 1` and `:minLength 3` work with no support from the
compiler. Pass-through values are not validated or converted and must already be
JSON-shaped.

`:properties` nests the same DSL recursively, so a nested `:required t` collects
into that object's own `required` array rather than escaping to the top level.

The compiler emits a keyword plist for `json-serialize`, and four of its
behaviors are sharp enough to be worth stating: object keys must be symbols,
JSON arrays must be vectors, symbols are not values (so `:type` is the *string*
`"string"`), and nil serializes to `{}`. That last one is why `required` is
omitted entirely when nothing is required — an emitted `:required nil` becomes
`"required":{}`, which no provider accepts. Each of these produces a schema that
satisfies `equal` in a test and then fails at request time, so schema fixtures
must be round-tripped through `json-serialize`, not merely compared as plists.

### 6.2 Async by contract

**Every** handler takes `(invocation done)` and calls `done` with a result. This
is not negotiable and it is the key to §6.4: a handler that never calls `done`
simply leaves the run suspended, which is exactly what an approval prompt needs.

For the common synchronous case, sugar:

```elisp
(benedict-deftool read-file
  :sync t
  :handler (lambda (invocation) (benedict-tool-result :content ...)))
```

`:sync t` wraps the handler so it still satisfies the async contract. The kernel
has one code path.

The kernel consumes each DONE callback before applying result filters or
observers.  A consumed or stale DONE is a no-op, so a handler that calls DONE
twice, or calls DONE and then signals, cannot create a second result or advance
another operation.  A handler failure before completion yields one failed tool
result; an active downstream filter or observer failure stops the run rather
than being swallowed as a second result.


### 6.3 Execution order

Tool calls execute **sequentially** in the order the model emitted them. Emacs
cannot run elisp concurrently, and the practical answer to "I need to do many
things" in this medium is one `eval-elisp` call containing a `dolist`, not many
parallel tool calls. Parallelism for process-backed tools is a possible later
addition and is explicitly out of scope for v1.

Sequential execution does not weaken ownership: each outstanding tool operation
has its own identity bound to the active run and request generation.  A late
completion from an earlier operation is discarded while the next tool waits, so
one operation cannot progress another.

### 6.4 The dispatch chain

`benedict-tool-dispatch-functions` is a continuation-passing filter chain. Each
member receives the invocation and a `next` continuation, and may:

| Action | How |
|---|---|
| Allow | `(funcall next invocation)` |
| Modify then allow | `(funcall next (modified invocation))` |
| Deny | `(funcall next (benedict-tool-blocked invocation "reason"))` |
| Suspend | Hold `next`; call it later from a callback |
| Reroute | `(funcall next (benedict-invocation-with invocation :tool stand-in))` |

This single mechanism implements approval, permission policy, path protection,
sandbox delegation, and worker routing. There is no separate yield concept, no
approval state in the kernel, and no resume entry point — a suspended run is
simply one where a continuation has not yet been called.

Each continuation is consumed at most once and is bound to its run, request
generation, and tool operation.  Consumption happens before downstream
extension code runs.  A stale or consumed continuation is a no-op, including a
resume after abort or after a replacement run opens; it cannot revive work or
advance another operation.

Reroute deserves a note, because it is the row that looks like it should need
machinery and does not. Execution funcalls the handler of whatever tool the
invocation carries, so a filter that substitutes a stand-in whose handler ships
the call to a subordinate Emacs has moved the work, and nothing in the kernel
can tell. `name` and `arguments` are untouched, so the stand-in still knows what
was asked for; the stand-in need not be registered, so it is reachable only
through the filter that installed it; and holding `done` until the subprocess
answers is the same suspension an approval uses.

An earlier design gave the invocation a `target` slot and kept a registry of
executors keyed by it. That was deleted: it was a second spelling of tool
substitution, and the worse one, since a registered executor ran outside the
`condition-case` that turns a broken handler into a failed result — so a routing
failure wedged the run instead of reaching the model. It was also, on its own
terms, backwards. A table of execution targets is the kernel holding a model of
"somewhere else," when the property wanted is that the kernel has no such model.

Example — an approval policy as an extension:

```elisp
(defun my-approvals--dispatch (invocation next)
  (if (my-approvals--safe-p invocation)
      (funcall next invocation)
    (benedict-ui-confirm
     (format "Allow %s?" (benedict-invocation-name invocation))
     (lambda (ok)
       (funcall next (if ok invocation
                       (benedict-tool-blocked invocation "Denied by user")))))))

(benedict-session-set-terminal-hook
 session 'benedict-tool-dispatch-functions #'my-approvals--dispatch)
```

The terminal registration is load-bearing: an ordinary global or session hook
can be followed by a router registered later, so it cannot safely authorize the
final invocation. A session has one terminal owner for this reason.

**Durability caveat.** A continuation is in-memory. If Emacs exits while a run is
suspended on an approval, the continuation is lost. The transcript is intact
(P3), but an unanswered tool call has status unknown: it may not have started,
or it may have completed with side effects before its result was recorded.
`benedict-recovery-unknown-tool-calls` reports those calls on the active path.
Recovery never retries them implicitly; the relevant extension or user must
reconcile the outside world before choosing whether to resubmit.

### 6.5 Built-in tool set

The distro ships six tools. Deliberately small.

| Tool | Purpose |
|---|---|
| `eval-elisp` | The universal escape hatch. Equivalent to `bash` elsewhere. |
| `read-file` | Token-efficient file read with line ranges and truncation. |
| `write-file` | Whole-file write. |
| `edit-file` | Anchored string replacement, returns a structured diff. |
| `search` | Bounded regexp search over an explicit file or directory. |
| `describe` | `describe-function` / `describe-variable` / `apropos` as data. |

`eval-elisp` is extension-owned and requires an explicit execution context for
session use. `benedict-eval-attach` captures an absolute project root and an
optional target buffer. Nil target means a fresh temporary buffer; a target
killed before execution produces a failed tool result rather than falling back
to the ambient current buffer. The project root is dynamically bound as
`default-directory` for evaluation and does not mutate the target buffer's
buffer-local value.

`eval-elisp` takes **one** form. Several are the caller's `progn`, which also
makes it explicit which value comes back, and trailing input is refused before
anything is evaluated — a call that is going to be rejected must not have
already had half its effect.

Its result carries the printed value together with whatever the form wrote with
`princ` or logged with `message`, including when the form fails partway: a form
whose work is output returns nil, a result holding only that nil throws away
what was asked for, and the output a half-finished loop produced is often the
only diagnostic there is.

There is no timeout, deliberately. `with-timeout` needs the form to yield and an
elisp loop does not, so one here would look like a safety net without being one.
§13.3 is where that risk is accepted and where the mitigations that do work are
named.

`read`/`write`/`edit` are technically redundant with `eval-elisp`, and are kept
because they produce structured, reviewable, renderable results — a diff the UI
can display and an approval policy can reason about — where an arbitrary elisp
form produces an opaque string. That is the §6.0 argument applied to results
rather than to calls, and note that "opaque" is fair here in a way it is not
there: a printed value really has lost its structure, whereas a form never lacked
any.

`describe` is the replacement for shipping a documentation directory. See §10.

File reads prefer an existing visiting buffer and return both its source and
modified status, so an agent cannot mistake unsaved text for disk content.
Writes and edits apply only to disk, require the SHA-256 identity of the exact
disk bytes from a prior read (or `missing` for creation), preserve the detected
coding system and EOL convention, and refuse a modified visiting buffer.  A
buffer-text identity is reported separately and is never accepted as the disk
guard.
An anchored edit must match exactly once.  The extension rechecks disk directly
before mutation, refreshes a clean visiting buffer after success, and returns
changed paths and a textual diff.  These mutations are outside transcript
branching: switching or forking the transcript never claims to undo a file.

### 6.6 Session tool availability

The registry (§6.1) is one per image. What a *session* offers is a separate
question, because sessions coexist and are not alike: two conversations in one
image can want different tools for reasons the registry has no way to express.

`:tools` therefore accepts two things — a **selection**:

| `:tools` | Semantics |
|---|---|
| a list of ids and tool structs | Exactly these. Resolved per request, not frozen at creation. |
| a function of `(session)` | Whatever it returns, called per request. |

The live view of the whole registry — how a session sees tools registered after
it was created — is `(lambda (_session) (benedict-tool-list))`. It needs no
keyword of its own: an earlier draft of this section had a third row, the symbol
`all`, which turned out to be that lambda with vocabulary wrapped around it.

The wrapper is not decoration. A selection is called with its session, which is
what lets one answer from session state rather than only from the registry:

```elisp
(lambda (session)
  (if (benedict-session-get session :reviewing) my/read-only-tools (benedict-tool-list)))
```

`benedict-tool-list` takes no arguments and should not learn to — it answers a
question about the registry, and the registry has never heard of sessions.

Ids in a list resolve through the registry at request time rather than being
frozen, so reloading an extension file updates the schema a long-lived session
sends. A list is a fixed selection, not a fixed set of definitions.

At the kernel boundary the final filtered `:tools` value is normalized to tool
objects, with duplicate ids resolved **first-wins** (D27).  Those objects are
borrowed read-only for that request: replacing a registry definition after
dispatch cannot change the in-flight call, while the next request resolves the
selection again.  An explicitly supplied `:tool nil` in a response invocation
is unresolved; only an omitted keyword performs standalone global lookup.

A **session-scoped tool** falls out of this with no further mechanism: a
selection may contain a `benedict-tool` that was never registered, so an
extension can offer a tool to one session without putting it where every session
sees it.

```elisp
;; image scope: in the registry, offered to every session selecting the whole of it
(benedict-deftool project-lint ...)

;; session scope: never registered, offered here only
(lambda (_session)
  (cons (benedict-tool-create :id 'project-lint ...) (benedict-tool-list)))
```

There is deliberately no `add-tool` or `remove-tool`. A drafted version of this
section carried both, recording additions and removals alongside the selection —
but a function selection already expresses union and difference, so the pair was
redundant API, and it brought composition rules that had to be invented rather
than derived: whether an addition overrides a selection entry of the same id,
whether it keeps its position or moves, what removing an absent tool means. The
selection is the whole mechanism, and adding is `cons`.

`benedict-session-tool-list` is what `benedict-core--build-request` and every
frontend read. Nothing reads the slot.

**The kernel picks no default.** There is no "interactive session" here to
default for — which selection suits a session is a product decision belonging to
whoever constructs one, and §9.6 is where that kind of decision is framed. Note
one consequence here because it is invisible from the call site: a selection that
changes mid-conversation invalidates the provider's cached prefix from the tools
block onward, so a live view trades cache warmth for self-extension. That is
also why `benedict-tool-list` sorts by id (§6.1) — a stable order keeps the
cache across everything that is *not* a registration.

---

## 7. The Provider Framework

### 7.1 Provider is not API

Two levels, and conflating them is the single most expensive architectural
mistake available here.

- An **API** is a wire protocol: request shape, header set, streaming event
  grammar. Expensive — roughly 800–1,500 lines each.
- A **Provider** is a service that speaks one: id, base URL, auth method, model
  catalog. Cheap — roughly a dozen lines.

For reference, pi ships 44 providers over ~10 APIs. Vercel AI Gateway,
OpenRouter, Groq, Together, Fireworks, DeepSeek, and Cerebras are all catalog
entries over the same handful of protocol implementations.

### 7.2 Definitions

```elisp
;; benedict-api-openai-responses.el
(benedict-defapi openai-responses
  :endpoint     #'benedict-api-openai-responses--endpoint    ; (model auth) -> url
  :headers      #'benedict-api-openai-responses--headers     ; (model auth) -> alist
  :build        #'benedict-api-openai-responses--build       ; (request model) -> JSON string
  :make-parser  #'benedict-api-openai-responses--parser)     ; () -> (lambda (sse-event) -> events)

;; benedict-provider-vercel.el
(benedict-defprovider vercel-ai-gateway
  :name     "Vercel AI Gateway"
  :base-url "https://ai-gateway.vercel.sh/v1"
  :api      'openai-responses
  :auth     (benedict-auth-env-api-key
             :name "Vercel AI Gateway API key"
             :env '("AI_GATEWAY_API_KEY"))
  :models   #'benedict-provider-vercel--catalog)
```

`:make-parser` returns a **closure** holding the parser's mutable state (partial
JSON accumulators, block index mapping, reasoning-item ids). This is more
idiomatic in elisp than threading an explicit state object and keeps the API
module's internals genuinely private.

Filters are authoritative for that dispatch: the provider receives the final
filtered `:model` and canonical `:tools`, not the session's pre-filter values.
Before `benedict-provider-stream` runs, the kernel validates the final model,
session, and tool object types.  Invalid filtered requests become visible
failed attempts; unknown extension keys remain available to adapters.

**The kernel reaches all of this through exactly one function:**

```elisp
(benedict-provider-stream model request handler)  ; -> cancel thunk or nil
```

`request` is the canonical plist the kernel assembles and
`benedict-request-filter-functions` transforms — `(:entries :system-prompt
:tools :model :session)` — carrying canonical entries, never a wire payload.
`handler` receives §7.3 events. The return value is a nullary thunk that asks
the provider to stop.

A provider may carry a `:stream` function of its own, which is how the fake
provider (§7.7) supplies a transport with no HTTP; when it does not, dispatch
falls through to the shared HTTP path over the provider's `:api`. The kernel
cannot tell the two apart, which is the same property that lets a dispatch
filter reroute a tool call to a sandbox without the kernel learning what a
sandbox is.

When neither path is available — a provider with no `:stream` function and no
API adapter loaded — `benedict-provider-stream` signals
`benedict-provider-no-transport`. In practice this means "the `api/` layer is
not loaded," not "this model has no transport." A model whose API IS loaded but
whose transport fails (missing credential, network error, non-2xx response)
arrives as a terminal `:error` event through `benedict-api-stream`, which is
what §7.3 requires.

### 7.3 Normalized event protocol

Every API adapter emits the same event vocabulary. The kernel and every frontend
know only this:

```elisp
(:type :start)
(:type :block-start   :index 0 :block-type text)
(:type :block-delta   :index 0 :delta "Hel")
(:type :block-end     :index 0)
(:type :done  :reason stop|length|tool-use  :usage (...) :response-id "...")
(:type :error :reason error|aborted :message "..." :error-data (...))
```

`block-type` is one of `text`, `thinking`, `tool-call`. Tool-call deltas carry
partial JSON argument text; the adapter is responsible for assembling and parsing
complete arguments before emitting `:block-end`, so the kernel never sees invalid
JSON.

Two events carry more than the skeleton above, and both are consequences of that
last rule:

- `:block-start` for a `tool-call` carries `:id` and `:name`, which are known
  when the item opens.
- `:block-end` carries `:arguments` — the assembled, parsed plist — and
  `:signature` for a block that has one. Arguments arrive here rather than
  through deltas precisely because the deltas are partial text: an adapter that
  emitted them as arguments would be handing the kernel invalid JSON, which is
  the thing the kernel must never see.

The kernel keeps a tool call's raw partial JSON on the block while it streams,
so a frontend can render an argument list arriving, and strips it at
`:block-end`. It is display state and never reaches the transcript or the log.

**Stream contract.** An adapter must never signal an elisp error to its caller
for a request, model, or network failure. Failures are encoded as a terminal
`:error` event. This keeps the reducer's error path singular: every stream ends
in exactly one of `:done` or `:error`, and the kernel finalizes the streaming
entry identically in both cases.

`:error-data` is optional, opaque to the kernel, and must already be safe for
persistence.  The shared transport path may attach classifications and delay
suggestions, but never raw response bodies, response headers, authorization
values, or credentials.  The reducer stores the value unchanged as terminal
assistant-entry metadata so extensions can make policy decisions without
teaching the kernel about a transport.

### 7.3.1 Transport result filters

`benedict-http-result-filter-functions` is a global filter chain.  Each function
takes a completed HTTP result plist and returns the result delivered to the
caller's `on-end`; filters compose in hook order.  It is the neutral seam for an
HTTP integration to classify failures and attach sanitized `:error-data`.

The shared model-stream path always passes `:retry 0` to
`benedict-http-stream`.  Catalog, authentication, and other non-streaming HTTP
operations retain `benedict-http`'s low-level retries because those operations
have no transcript attempt to expose.

### 7.4 First API: `openai-responses`

Vercel AI Gateway is the initial target and is addressed through the OpenAI
Responses API across its whole catalog — including non-OpenAI models. This is
confirmed against the live service (§7.4.1), not inferred, and it means **v1
needs exactly one wire API.** A second API is a later expansion for a second
provider, not a Phase 4 risk.

Implementation notes for the adapter:

**Request.** `POST /responses` with `input` as an array of typed items (not
`messages`), `stream: t`, `tools` as flat function definitions with
`{type: "function", name, description, parameters}`.

**Stream events to handle.** The Responses grammar is verbose; the subset that
matters:

| Upstream event | Maps to |
|---|---|
| `response.created` | `:start`, capture `response.id` |
| `response.in_progress` | ignored |
| `response.output_item.added` | `:block-start` — inspect `item.type` |
| `response.content_part.added` / `.done` | ignored; the item events bracket the block |
| `response.output_text.delta` | `:block-delta` (text) |
| `response.reasoning.delta` | `:block-delta` (thinking) |
| `response.reasoning_summary_text.delta` | `:block-delta` (thinking) |
| `response.reasoning_summary_part.added` / `.done` | ignored |
| `response.function_call_arguments.delta` | `:block-delta` (tool-call) |
| `response.function_call_arguments.done` | assemble + parse arguments |
| `response.output_item.done` | `:block-end`; capture reasoning item id |
| `response.completed` / `.incomplete` | `:done` with usage |
| `response.failed` | `:error` |

**Reasoning continuity.** Reasoning items must be echoed back on the next request
for multi-turn continuity. Store the item id (and `encrypted_content`, when the
provider returns it) in the thinking block's `:signature`, and re-emit those items
in `input` when building the next request. This is not an optimization: the
gateway returns `store: false` and `previous_response_id: null`, so there is no
server-side conversation state to fall back on. Getting it wrong degrades quality
silently rather than erroring, so it warrants a dedicated test with a scripted
two-turn stream.

**Usage.** `usage.input_tokens` includes cached tokens; subtract
`input_tokens_details.cached_tokens` to get the uncached input count, or
accounting will overstate cost. `input_tokens_details.cache_write_tokens` is
present for some models and absent for others, and
`output_tokens_details.reasoning_tokens` is reported as 0 by some models that
demonstrably reasoned — treat both as optional and never infer behavior from
them.

#### 7.4.1 What the gateway normalizes, and what it does not

Measured across five models with one identical request. The distinction matters
because it is the difference between what an adapter may assume and what it must
detect.

**Normalized — safe to rely on.** Item `type` values (`reasoning`, `message`,
`function_call`), item id prefixes (`rs_`, `msg_`, `fc_`), the presence of both
`id` and `call_id` on a function call, and `arguments` as a JSON string.

**Not normalized — the adapter must handle every variant:**

| Variation | Observed |
|---|---|
| Reasoning event family | `response.reasoning.delta` (DeepSeek, Qwen) vs. `response.reasoning_summary_text.delta` (Grok). Both must be handled; neither is the "real" one. |
| Reasoning at all | A model tagged `reasoning` in the catalog may emit no reasoning items. The tag is a catalog claim, not a guarantee. |
| Item interleaving | Two of five models open a `function_call` item while a `message` item is still streaming. See below. |
| Argument delta count | One delta carrying the whole argument string, or a dozen carrying a character each. |
| `call_id` shape | `call_9b5b…` (underscore, hex), `call_69904KpBB7…` (mixed case), `call-49b6…-0` (**hyphens**, UUID-shaped, 44 chars). |
| Text alongside a tool call | Usually absent; one model emitted a text block containing only `"\n\n"`. |
| `content_part` / `output_text` events | Emitted only when a text block exists. |

**Output items interleave, and this is the sharp one.** An adapter must key block
state on `output_index`, never on arrival order or a single "current block"
pointer:

```
seq 15  response.output_text.delta              output_index 1
seq 16  response.output_item.added              output_index 2   <- opens while 1 is open
seq 17  response.function_call_arguments.delta  output_index 2
seq 26  response.output_text.done               output_index 1   <- 1 closes only now
```

The table above reads as a linear sequence and, taken that way, implies exactly
the parser that breaks here. Recorded fixtures for each of these variants live in
`test/fixtures/`; see its README for provenance and the re-capture command.

### 7.5 Capability flags, not branches

Providers that speak the same protocol still differ. Encode differences as
declarative flags on the provider or model record, consulted by the adapter —
never as `if provider-is-x` branches inside the adapter.

```elisp
(benedict-defprovider vercel-ai-gateway
  ...
  :compat '(:supports-developer-role t
            :supports-strict-tools   nil
            :session-affinity        openai))
```

This is what keeps one adapter serving many services without accumulating
provider-specific conditionals. When a new service needs a behavior no flag
expresses, add a flag; do not add a branch.

### 7.6 Model catalog

pi generates model catalogs at build time from provider APIs. Benedict does not
need a build step (P8): resolve catalogs at runtime with an on-disk cache.

```elisp
(defun benedict-provider-vercel--catalog (&optional force)
  "Return the gateway model catalog, refreshing the cache when stale or FORCE.")
```

Cache at `~/.cache/benedict/models/<provider>.eld` with a TTL. On cache miss or
network failure, fall back to a small hardcoded list of known-good model ids so
the system remains usable offline.

Model records carry: `id`, `name`, `context-window`, `max-tokens`, `reasoning-p`,
`input-modalities`, `cost` (per-million rates for input/output/cache-read/
cache-write), and the `:compat` plist from §7.5.

Two things the Vercel catalog made concrete, both likely to recur:

**Catalog rates are per token, model records are per million.** The gateway
reports `"0.00000013"` — a *string*, at that. Convert on the way in, so that
nothing downstream has to know which unit it is holding.

**A catalog flag describes intent, not behavior.** A model tagged `reasoning`
may emit no reasoning items at all (§7.4.1). `reasoning-p` is therefore a hint
for a frontend and a budget filter, and never a premise an adapter branches on.

Catalog resolution is the one place a **blocking** request is acceptable:
`benedict-model-resolve` is synchronous and the transport is not. Keep it
cache-first so the blocking path is reached only on a cold cache, and never call
it from inside a stream callback.

### 7.7 The fake provider

`benedict-provider-fake` is a first-class deliverable, not a test fixture
afterthought. It takes a script of normalized events (or a higher-level
description — "emit this text, then call this tool with these args") and replays
it synchronously.

Everything in the kernel, the tool layer, the extension mechanism, the store, and
the frontend must be testable against it with no network and no credentials. If a
behavior can only be tested against a live provider, that is a design smell in
the boundary.

The fake provider must be able to impersonate **any** `provider`/`api`/`model`
triple, so that cross-model degradation (§7.8) is testable without a second real
provider.

### 7.8 Model and provider switching within a conversation

Switching models mid-conversation is a first-class operation, not an edge case:
it is how "retry this turn with a stronger model" works, and combined with
forking (§5) it is how A/B comparison works. The transcript must survive it.

#### 7.8.1 One canonical format, N serializers

There is no conversion *between* wire formats. Benedict never turns an
Anthropic-shaped message into an OpenAI-shaped one. There is exactly one
canonical representation — the entry structs of §4.5 — and each API adapter
lowers canonical entries into its own wire format at request time.

```
                        ┌──► openai-responses   ──► wire
canonical transcript ───┼──► anthropic-messages ──► wire
                        └──► google-generative  ──► wire
```

This is why switching models is cheap: the next request simply goes through a
different serializer over the same unchanged transcript. It also means the cost
of adding an API is O(1), not O(N) in the number of existing APIs — the
alternative, pairwise conversion, is the mistake this structure exists to avoid.

The kernel stores canonical entries and never mutates them. Lowering is entirely
a provider-layer concern.

#### 7.8.2 Two distinct pipeline stages

These are separate and must not be conflated:

| Stage | Operates on | Owner | Purpose |
|---|---|---|---|
| **Context filtering** | canonical → canonical | extensions (`benedict-context-filter-functions`) | compaction, injection, pruning |
| **Lowering** | canonical → canonical (degraded) → wire | API adapter | cross-model degradation, structural repair, serialization |

Lowering itself has two steps, and keeping them separate is what makes the logic
testable: **degrade in canonical space first, then serialize.** The shared
degradation pass lives in `benedict-api-transform.el` and is called by every
adapter; only the final serialization is adapter-specific.

```elisp
(benedict-api-lower entries model &optional normalize-tool-call-id)
;; -> degraded canonical entries, ready for this adapter to serialize
```

#### 7.8.3 The origin test

The model origin is copied from the final request when dispatch begins (D27).
Changing `benedict-session-model` while that stream is open therefore affects
only the next request; completion and abort tag the in-flight entry with the
captured triple.  The scalar values are copied so later model-slot mutation
cannot alter completed-entry provenance.

Everything hinges on a per-entry comparison, evaluated at lowering time:

```elisp
(defun benedict-api--same-origin-p (entry model)
  (and (eq    (benedict-entry-meta-get entry :provider) (benedict-model-provider model))
       (eq    (benedict-entry-meta-get entry :api)      (benedict-model-api model))
       (equal (benedict-entry-meta-get entry :model)    (benedict-model-id model))))
```

All three must match. This is evaluated **per entry**, not per conversation — a
transcript containing entries from four different models lowers each according to
its own origin in a single pass.

#### 7.8.4 Degradation rules

When an entry is same-origin, everything is preserved verbatim, including
signatures. When it is foreign:

| Block | Same origin | Foreign origin |
|---|---|---|
| `thinking`, `:redacted t` | keep | **drop entirely** |
| `thinking` with `:signature` | keep, even if text is empty | → plain `text` block |
| `thinking`, empty text | drop | drop |
| `thinking`, ordinary | keep | → plain `text` block |
| `text` | keep with `:signature` | rebuild as bare text, signature stripped |
| `tool-call` | keep | strip `:signature`, rewrite `:id` (§7.8.5) |
| `image`, model lacks vision | → placeholder text | → placeholder text |

Two rules deserve explanation because they look arbitrary:

**Redacted thinking is dropped, not converted.** It is opaque ciphertext that
only the issuing model can decrypt. Sending it to another model is at best a
rejected request and at worst a confusing one.

**Ordinary thinking becomes visible text rather than being dropped.** The
reasoning has value to the new model as context; what it cannot accept is the
*protocol artifact* of a thinking block bearing a signature it did not issue.
Converting preserves the content and discards the protocol.

Empty thinking blocks with signatures are kept same-origin because some providers
(OpenAI with encrypted reasoning) return a signature and no text, and dropping the
block breaks replay continuity.

#### 7.8.5 Tool call identifiers

The sharpest practical hazard. Each API constrains ids differently:

| API | Constraint |
|---|---|
| `anthropic-messages` | `^[a-zA-Z0-9_-]+$`, ≤64 chars |
| `openai-completions` | ≤40 chars |
| `openai-responses` | composite `call_id|item_id`; item id must begin `fc_` |
| `google-generative-ai` | only required for some models |

An OpenAI Responses id can exceed 450 characters and contain `|`. Replaying that
transcript into Anthropic requires rewriting it. The adapter supplies a
normalizer; the shared pass applies it and — critically — **records old→new in a
map and applies the same rewrite to the matching `tool-result` entry.** Rewriting
a call id without rewriting its result produces an orphaned result and a rejected
request.

For a foreign tool call replayed into `openai-responses`, a synthetic item id is
derived from a short hash of the original, since no real upstream item exists.

`benedict-api-lower` therefore takes the normalizer as an argument rather than
owning the policy, and the id map is internal to a single lowering pass.

#### 7.8.6 Structural repair

The same pass repairs transcript states that every API rejects. These apply
regardless of model switching, but a switch makes them more likely:

1. **Orphaned tool calls get synthetic error results.** A tool call with no
   matching result is invalid everywhere. Insert
   `(:content "No result provided" :error-p t)` — at the next assistant entry, at
   the next user entry, and at the end of the transcript. This is what makes
   aborting mid-tool-execution recoverable.
2. **Errored and aborted assistant entries are skipped entirely.** They may carry
   partial content — reasoning with no following item, half-formed tool call
   arguments — that causes provider errors on replay. The transcript keeps them
   (they are real history and the UI shows them); the lowering pass omits them.
3. **Images become placeholder text for non-vision models,** collapsing
   consecutive placeholders so a ten-image turn does not become ten lines of
   noise. Tool results carrying images use a distinct placeholder, so the model
   can tell an image it was shown from one a tool produced.
4. **Nil content is normalized to an empty list,** since hand-built entries and
   older session logs may violate the struct contract. *This rule needs no code
   in elisp: nil is the empty list, and `benedict-entry-create` already runs
   `benedict-entry-normalize-content`. It is retained because it is a real
   requirement of the pass, discharged by the data model rather than by the
   lowering module.*
5. **Tool results orphaned by rule 2 are dropped.** An errored turn whose tools
   had already run leaves results answering a call that rule 2 just removed. A
   provider rejects an orphaned result exactly as hard as an orphaned call, so
   removing one without the other trades a broken request for a different broken
   request. Rules 1 and 5 are the two halves of one invariant: after the pass,
   every tool call has a result and every result has a call.

The set of surviving call ids is computed in its own sweep before the repair
walk, so whether a result is orphaned does not depend on where it sits relative
to its call.

#### 7.8.7 Interaction with forking

Fork-and-switch is the primary use for both features together:

```elisp
(benedict-session-fork session entry-id)
(setf (benedict-session-model session) other-model)
(benedict-session-submit session nil)   ; resume from the fork
```

Because lowering runs at request time over the materialized path (§5.1), and the
path only contains ancestors of the current head, signatures from the abandoned
branch are structurally unreachable. No special handling is required — but this
warrants an explicit test, since a bug here fails at the provider with an opaque
error rather than locally.

#### 7.8.8 What the user sees

Model switching should be visible in the transcript, not silent. When the active
model changes mid-conversation, append a `role note` entry recording the change.
The renderer marks the boundary; the lowering pass ignores it. Without this,
reading back a session where quality changed at turn six is a mystery.

#### 7.8.9 Notes have no wire role

`note` is one of the four canonical roles (§4.5) and none of the wire protocols
have anything to map it to. Lowering is where notes stop existing:

- A note without `:context` is **dropped** — model-change markers, UI markers,
  extension annotations. This is the same decision `benedict-entry-context-p`
  makes for the kernel's context filter, applied again because
  `benedict-api-lower` must be safe to call on a raw transcript path.
- A note with `:context t` becomes a **`user` entry** with its content intact.

The promotion is what makes "remember X for the rest of this session" (D4)
actually reach a model. It happens once here rather than in each adapter for the
same reason the degradation table does: the mapping is not a protocol difference,
so expressing it in canonical space keeps every adapter's serializer dealing only
with roles its protocol has. A promoted note is a user entry in every respect
afterwards, including closing an open tool flow the way a typed message does.

---

## 8. Authentication

### 8.1 The auth value type

Resolved authentication is exactly three fields:

```elisp
(:api-key "..." :headers (("X-Foo" . "bar")) :base-url "https://...")
```

The rule, worth enforcing in review: **if a value cannot be expressed as
`api-key`, `headers`, or `base-url`, it is provider configuration, not auth.**
This prevents the auth layer from becoming a general provider-config dumping
ground, which is how auth code in these systems typically rots.

`base-url` is present because some credentials determine their own endpoint —
GitHub Copilot does this, and subscription-backed providers generally may.

### 8.2 Credential store

```elisp
(benedict-auth-read provider-id)                    ; -> credential or nil
(benedict-auth-list)                                ; -> metadata, no secrets
(benedict-auth-modify provider-id fn callback)      ; the ONLY write path
(benedict-auth-delete provider-id)
```

`benedict-auth-modify` calls `fn` with the current credential and expects the new
one. Making it the sole write path is what allows refresh to be serialized
correctly (§8.4).

Storage is `~/.config/benedict/auth.json`, mode `600`:

```json
{
  "vercel-ai-gateway": { "type": "api_key", "key": "..." },
  "openai-codex": { "type": "oauth", "refresh": "...", "access": "...", "expires": 1785000000 }
}
```

Environment variables are consulted only when nothing is stored. (`auth-source`
is designed in but not implemented: `auth-source-search` can block on a GPG
passphrase, and the resolve path is callback-driven inside a stream — not a
place to discover a blocking prompt — and the descriptor has no host to search
on yet. It arrives with Phase 7's OAuth work.) A stored credential owns its
provider — no silent env fallback after a failed refresh, because that turns an
auth error into a confusing wrong-account error.

### 8.3 The OAuth contract

An OAuth method is three functions. This factoring is the important part: it
leaves the *hard* part — serialized refresh — owned by the framework, so a
provider never writes locking code.

```elisp
(benedict-defoauth openai-codex
  :name    "OpenAI Codex"
  :subscription-p t
  :login   (lambda (interaction callback) ...)   ; -> credential
  :refresh (lambda (credential callback) ...)    ; -> credential; errors on invalid_grant
  :to-auth (lambda (credential) ...))            ; -> auth plist; PURE
```

- `login` runs the interactive flow.
- `refresh` exchanges the refresh token. Network call. Fails loudly.
- `to-auth` derives request auth from a valid credential. Must be pure and
  side-effect free — it runs on every request, and it is where per-credential
  `base-url` is handled.

### 8.4 The refresh race

Emacs is single-threaded, which makes it tempting to skip refresh locking. Do
not.

The reducer is callback-driven. Two in-flight requests can both observe an
expiring token, both call `refresh`, and the second can persist a credential
derived from a refresh token the first already rotated — invalidating the
session. The concurrency is real; it is just cooperative rather than preemptive.

Required behavior in `benedict-auth-resolve`:

1. Read the credential. If it is an API key, resolve and return.
2. If OAuth and expiry is more than five minutes out, `to-auth` and return.
3. Otherwise, check a per-provider **in-flight table**. If a refresh is already
   pending for this provider, enqueue this request's callback on it and return.
4. Otherwise, register in-flight, call `refresh`, and on completion: persist via
   `benedict-auth-modify`, then flush every enqueued callback with the new
   credential.
5. Re-check expiry inside `modify` before refreshing — another Emacs process may
   have rotated it.

Cross-process safety needs a lock file around `auth.json` read-modify-write. A
`.lock` directory created with `make-directory` is atomic on POSIX and adequate.

### 8.5 Interactive login

Login flows are **headless**. The provider describes what it needs; a frontend
supplies the interaction:

```elisp
;; Interaction protocol
(benedict-auth-prompt interaction
                      :type 'secret        ; text | secret | select | manual-code
                      :message "Enter API key"
                      :callback fn)
(benedict-auth-notify interaction
                      :type 'auth-url      ; info | auth-url | device-code | progress
                      :url "https://...")
```

The chat frontend maps these to `read-passwd`, `completing-read`, `browse-url`,
and a status line. A batch-mode frontend maps them to stdin. Tests supply a stub.
The OAuth implementation itself never touches Emacs UI, which is what makes it
testable.

### 8.6 OAuth in Emacs — mechanics

Everything needed is native to Emacs 29:

| Requirement | Primitive |
|---|---|
| PKCE verifier | random bytes → `base64url-encode-string` |
| PKCE challenge | `(base64url-encode-string (secure-hash 'sha256 v nil nil t) t)` |
| Loopback redirect server | `make-network-process :server t :service port :family 'ipv4` |
| Open browser | `browse-url` |
| Token exchange | `benedict-http` POST |
| JSON | `json-parse-string` / `json-serialize` |

No shelling out to `openssl` for any part of the cryptography — PKCE verifier,
challenge, and base64url are all native, and a subprocess for them would be
embarrassing rather than pragmatic. The *transport* is a separate question and
is answered by `benedict-http` (D18), which does use `curl`; token exchange
goes through it like every other request. The loopback flow —
which OpenAI Codex, Google Antigravity, and similar subscription providers use —
is: start the server on a fixed or ephemeral port, `browse-url` the authorize URL
with `redirect_uri=http://localhost:<port>/callback`, parse the code from the
first request's query string, respond with a small HTML page, close the server,
exchange the code.

Provide a shared `benedict-oauth-loopback-flow` helper so each OAuth provider
supplies only its URLs, scopes, and client id.

### 8.7 Sequencing

API-key auth for Vercel AI Gateway is the v1 requirement and is roughly thirty
lines. The OAuth machinery in §8.3–§8.6 should be **designed** into the interfaces
from the start — specifically the `refresh`/`to-auth` split, the in-flight table,
and the headless interaction protocol — but implemented against real subscription
providers only after the kernel is proven. Retrofitting the split is cheap;
retrofitting the serialization is not.

---

## 9. Extensions

### 9.1 What an extension is

An Emacs Lisp file that requires `benedict` and registers things. There is no
manifest format, no build, no sandbox, and no lifecycle protocol.

```elisp
;;; benedict-ext-checkpoint.el --- Git checkpoints per turn -*- lexical-binding: t; -*-
(require 'benedict)

(benedict-defextension checkpoint
  :description "Stash a git checkpoint at each turn boundary"
  :version "1.0")

(benedict-deftool checkpoint-restore
  :description "Restore the working tree to a prior turn's checkpoint."
  :parameters '((turn :type integer :required t))
  :sync t
  :handler #'checkpoint--restore)

(defun checkpoint--on-turn-start (session)
  (checkpoint--stash session))

(add-hook 'benedict-turn-start-functions #'checkpoint--on-turn-start)

(provide 'benedict-ext-checkpoint)
```

`benedict-defextension` is metadata only — it exists so extensions are listable
and toggleable in a UI. It has no effect on behavior. Everything else is ordinary
elisp using ordinary Emacs mechanisms.

### 9.2 Reload by idempotence

Reloading is `load-file`. Resource-free definitions and registrations are
idempotent:

- `defun` — redefinition replaces.
- `add-hook` with a named function symbol — no-op if already present.
- `benedict-tool-register` — keyed by tool id, replaces.
- `benedict-defprovider` / `benedict-defapi` — keyed by id, replaces.

The rule for extension authors: **never `add-hook` a lambda.** Always a named
function.  Extensions owning timers, processes, watches, removable hooks, or
other resources expose idempotent `install`/`uninstall`; session resources use
`attach`/`detach`. Reloading does not remove registrations deleted from the new
file and cannot clean up resources captured by an old closure. Existing store,
retry, and frontend functions are the reference convention; no lifecycle
manager is added.

Request construction captures the tool object, not the implementation behind a
handler symbol. If that symbol is redefined before execution, the invocation
calls the new definition. An extension needing an immutable implementation
snapshot uses a closure handler deliberately.

### 9.3 Capabilities

An extension can:

| Capability | Mechanism |
|---|---|
| Add a tool | `benedict-deftool` |
| Offer a tool to one session only | an unregistered tool in that session's selection (§6.6) |
| Intercept, block, or reroute a tool call | `benedict-tool-dispatch-functions` |
| Rewrite a tool result | `benedict-tool-result-filter-functions` |
| Transform context before a request | `benedict-context-filter-functions` |
| Stop a run early | `benedict-continue-predicate-functions` |
| Observe anything | The observation hooks (§4.4) |
| Add a provider or wire API | `benedict-defprovider` / `benedict-defapi` |
| Add a slash command | `benedict-defcommand` (distro) |
| Add an interactive command | Ordinary `defun` + `interactive` |
| Change rendering | Frontend-provided renderer hooks |
| Persist state across restarts | `benedict-session-note` (§4.1) |
| Retry a failed model attempt | observe run/head hooks, then submit nil from idle |

Because everything is elisp, the honest answer to "can an extension do X" is
"yes, including things this table does not anticipate." `advice-add` on kernel
functions is available and occasionally correct. The hooks exist so that the
common cases do not require advice, not to prevent it.

The store extension's attachment contract is explicit.  A session's `:store'
slot is the fallback; `benedict-store-attach' adds a weak-table attachment
that takes precedence, and `benedict-store-detach' removes both sources for a
real session and returns the previously effective store.  It removes only the
weak attachment for arbitrary identity objects, preserving standalone store
support.  Detachment neither closes nor deletes the returned log.  Installing
the store adds its named entry and head observers globally; uninstalling
removes those observers but does not clear session slots or close stores.
Reinstalling resumes persistence for still-attached sessions, while detaching
always makes persistence stop for that session.

### 9.3.1 Conversation assembly and recovery

`benedict-store-new-session` and `benedict-store-resume-session` own the stored
session lifecycle independently of project, distro and chat. The caller supplies
current behavior; recorded profiles, prompts, extensions and tools are not
replayed. `benedict-distro-new-session` and `benedict-distro-resume-session`
configure these ordinary kernel sessions with a current resolved model and an
ordinary session configuration function. Requiring the distro does not create a
session or contact a provider.

The project package captures an absolute root via `project.el`, falling back to
the requested directory, and records association on the selected branch. On
resume, it uses that branch's last association, including explicit detachment;
legacy `:benedict-workspace` roots are read only until a project event supersedes
them. If a saved root is missing, inspection remains possible and continuation
requires explicit relocation or detachment. A recorded model, profile or
extension being unavailable does not prevent inspection or continuation under
current configuration.

`benedict-store-list` discovers validated page snapshots without interpreting
project or executable configuration. Chat filters each tip using validated source
history and project association, sorting conversations by newest matching tip for
display only. Recency never selects a continuation. A single sealed tip with no
unresolved work resumes silently. Otherwise `benedict-store-resume-session`
signals `benedict-store-choice-required` unless given a selected `:tip`. Chat
shows each tip's page, head, time, last message and reason, marking an unsealed
page "possibly still active". Offer refresh, inspection in separate read-only
buffers, comparison from the common cursor, explicit continuation and cancel.
Selection creates a child, not a merge; other maximal tips remain. Inspection and
cancellation do not attach a writer or write pages.

A live session and its chat buffer win over new settings until closed. Killing
the buffer does not close the session; recreate it around the same live session.
`benedict-store-close-session` refuses busy sessions and retires idle writers.
A repeated or stale close cannot unregister a replacement session. Uncertain
publication retires the writer rather than permitting further effects; reload
published history before continuing. Failed setup unwinds owned attachments and
retires any claimed writer.

Use the assistant entry ID and call ID together as intent before dispatch, and matching tool
results as outcomes. Require a published intent before effects. Include pending
approval and process identities in inert notes when their lifetime extends past
the call, with terminal notes on resolution. Missing outcomes remain unknown,
including after selection. Never reconstruct grants, retry calls or restart
processes. Show the uncertainty and warn that project changes are shared.

Project request preparation, provider dispatch, and tool handler entry
dynamically bind the captured absolute root as `default-directory`.  Final-depth session-local preparation and dispatch hooks
place the binding directly around provider and handler entry, so an earlier
asynchronous filter may resume from any ambient buffer without retargeting the
operation.  Callbacks that initiate later project operations must
capture and bind the root again, as with other dynamic execution context.
Binding validates and uses that exact captured absolute directory; it never
reruns `project-current` or otherwise rediscovers a different project root.

### 9.3.2 Project instructions and editor context

`benedict-project-attach-instructions` gives each project session an independent
instruction scope.  The root `AGENTS.md` applies throughout the project.  For a
specific accessed path, an `AGENTS.md` in each ancestor directory applies from
the root outward; the nearest file is last and therefore has the most specific
precedence.  Files in sibling directories are not loaded.  Canonical path
containment rejects paths outside the captured root, so sessions in the same
Emacs image cannot exchange roots or instruction state accidentally.

Instruction files are inert text. They do not grant permissions, select tools,
evaluate forms, or load project Lisp. Discovery records the canonical file,
discovery location, SHA-256 content identity, and text. Each discovery location is
tracked separately, even when multiple `AGENTS.md` symlinks share a canonical
file. `benedict-project-refresh-instructions` rereads the selected scope before
each provider request and scoped editor snapshot. It appends contextual updates
for newly discovered, changed, removed, or restored origins in root-to-nested
order; moving between scopes with unchanged already-seen origins adds no note. An empty project requires no empty-scope note.
Earlier updates remain in chronological context, and updates identify changed
or removed files without deactivating unrelated rules. Scoped access during tool
dispatch publishes after all results in that turn, so the notes do not split the
call/result group; a stopped run publishes its pending selections at run end.
Selections are published in discovery order. Pending selections are run- and
branch-local. Disabling instruction handling filters all historical project
instruction notes even if the project association remains; snapshots do not
rediscover rules while disabled. If instruction handling is disabled while a
request is being prepared, that request is rejected before dispatch even if
subsequent hooks alter its entries.

For a structured mutation, compare each current applicable record against
validated instruction events in the producing request's actual filtered entries,
including rendered text and identities. A mismatch or unreported applicable
removal requires reconsideration and makes no change. Compaction and branch
selection reconstruct seen records from selected context history; detached or
relocated sessions do not replay another root's instructions.
`benedict-project-active-instructions` exposes the selected applicable records.
These contextual notes are retained through compaction under §5.6; project
instruction handling preserves the ordinary conversation prefix.

Every instruction candidate and editor source resolves existing symlinks before
containment is checked.  A missing future source resolves its existing parent.
An `AGENTS.md` whose resolved target lies outside the captured root is ignored;
its contents never enter transcript or provider context.

Editor context is always an explicit immutable snapshot.
`benedict-chat-attach-region`, `benedict-chat-attach-buffer`, and
`benedict-chat-attach-diagnostics` copy the selected buffer state at command
time; a region therefore includes unsaved text rather than rereading its file.
Each durable context note records its snapshot kind, canonical source path,
buffer modification tick, SHA-256 content identity, and encoded byte count.
Sources must lie inside the receiving session's captured root.  The default
limit is 64 KiB and oversize content signals
`benedict-project-context-too-large` instead of truncating silently.  Diagnostic
snapshots contain the current Flymake severity, buffer range, and message.

### 9.3.3 Asynchronous processes and retained artifacts

`benedict-process-start` creates an extension-owned job and returns promptly.
Every job has a stable opaque id, a captured absolute working directory, and
one of two visible execution modes.  `argv` mode passes a nonempty string list
directly to `make-process`; `shell` mode passes an explicitly labelled command
to the configured shell.  The process environment is inherited at execution
time but is never copied into configuration, results, or logs.  Configuration
records contain neither credentials nor process objects.

`benedict-process-inspect` is nonblocking.  It reports running, exited,
signaled, or cancelled state, an exit status once known, bounded inline stdout
and stderr, and the identifiers of their complete retained artifacts.
`benedict-process-wait` retains a callback and completes it from the sentinel;
it never polls synchronously or blocks the Emacs event loop.  Completion is
published only after the main process terminates and the separate stderr pipe
reaches EOF, so a terminal inspection is a stable complete-output boundary.
Every pending callback and completed-job timer revalidates both the installed
job object's identity and its generation immediately before delivery.  Abort,
close, and invalidation increment that generation and cancel deferred timers;
ordinary explicit cancellation retains its waiter and reports `cancelled`.
Terminal inspection failures are delivered as condition data rather than
escaping the sentinel; the `process-wait` tool converts them to a structured
failed tool result.  Each waiter has its own error boundary, so a callback that
signals is logged and cannot suppress later waiters.
Duplicate sentinel delivery, repeated cancellation, and callbacks retained by
an older run or attachment are therefore inert.  The `process-wait` tool uses
this asynchronous contract while start, inspect, and cancel are immediate tools.

`benedict-artifacts` stores append-only process streams beneath a directory
named by the owning session id.  Artifact ids and owner ids are validated
before deriving a path.  Every create, append, read, delete, and metadata lookup
canonicalizes the configured root and requires the owner directory to resolve
to exactly that session's child directory.  Symlinked owner directories and
artifact leaves, including dangling leaves, are rejected; an artifact cannot
alias another session or escape the canonical owner.  Multiply-linked artifact
leaves are also rejected on every operation, preventing a hard link in another
owner namespace from reading, changing, or deleting retained output.  A
dangling owner-directory symlink is an ownership violation rather than a
missing directory.  Reads always receive the current session implicitly,
accept a zero-based byte start and optional byte length, and return the exact
range, total size, and truncation status.  A different owner therefore resolves
in a different directory.  Missing output signals
`benedict-artifacts-missing`; callers never synthesize replacement text.

`benedict-process-attach` installs named session-local state-change and run-end
hooks.  Entering `stopping` cancels owned jobs immediately, and an aborted
run-end repeats cancellation harmlessly.  `benedict-process-detach` is the
close/invalidation operation: it cancels every live job, increments generations,
drops waiters and handles, and removes both hooks. Distro session setup and
cleanup use this pair without recording an executable extension registry.

Live jobs are indexed first by session object identity and then by stable job-id
string.  Normal mutation of a session's transcript, hooks, queues, or properties
therefore cannot change lookup semantics.  A separately reconstructed session
with the same durable id remains a different owner and sees runtime jobs as
unknown.

For a local POSIX process, startup reads the actual process group and accepts it
for tree signaling only when it equals the child pid and differs from Emacs's
group.  Cancellation then sends TERM to that validated negative group id and
first schedules a separately guarded later KILL for the same group.  A TERM
delivery error therefore cannot prevent escalation.  Main-process
termination and stderr EOF do not cancel that escalation: a descendant may
close inherited streams and resist TERM after job output is complete.  Abort
preserves escalation, while detach synchronously sends the final KILL before it
removes the job identity.  This includes descendants rather than only the
immediate shell.  When a dedicated group cannot be verified, cancellation
targets the immediate process and reports tree cleanup as `unverifiable`.

Start is one cleanup transaction covering lifecycle-hook attachment, both
artifact creations, the stderr endpoint, the main process, and job registration.
Failure closes every created process endpoint, removes every unreturned
artifact whose path was absent before this attempt, unregisters the job, and
removes only hooks introduced by that start before signaling
`benedict-process-error`.  An artifact creator that creates its path and then
signals is covered, while a pre-existing collision is preserved.  Failure
after spawning synchronously KILLs a validated group before its identity or
endpoints are discarded.  After an Emacs crash or restart no
process handle is reconstructed: inspection and waiting report an unknown job,
no command is restarted, and already-written artifacts remain readable by their
owning session when their ids are known from the transcript.

### 9.3.4 Visible request retry

The shipped `benedict-retry` extension observes terminal assistant entries and
schedules a new run; it does not extend the session state machine.  Its
replaceable `benedict-retry-policy-function` receives `(session entry attempt)`
and returns seconds to wait or nil.  The default permits two automatic retries,
uses jittered exponential backoff capped at 20 seconds, and accepts a safe delay
suggestion in the entry's opaque error data.

`benedict-retry-install` and `benedict-retry-uninstall` manage hooks and timers
idempotently.  `benedict-retry-eligible-p` means the session is idle and its head
is an assistant entry whose `:stop-reason` is `error`; aborted entries do not
qualify.  `benedict-retry-pending-p` lets a UI or batch consumer distinguish
ordinary idle from idle with an automatic retry pending.  Thus every attempt's
run ends normally even while the extension intends another.

A scheduled retry snapshots the failed entry id and current model.  It fires
only while the session remains idle at that same head with that same model, and
then calls `(benedict-session-submit session nil)`.  New user input, head or
model changes, explicit retry, uninstall, and stale timer callbacks cancel or
drop it.  `benedict-retry-now` explicitly retries any eligible failure, whether
or not its transport metadata was transient or its automatic budget was
exhausted; it cancels a pending timer and begins a fresh automatic-attempt
budget.  Frontends report ineligible active/head states as user errors.

`benedict-retry-http` supplies the initial transport integration.  Its result
filter classifies 408, 425, 429, all 5xx statuses, and the existing retryable
curl transport exits as transient.  A numeric `Retry-After` is retained as a
suggested delay.  Only namespaced, persistence-safe metadata is attached.
Install and uninstall add or remove both the classifier and generic retry policy
idempotently.  Equivalent WebSocket or custom-transport modules can attach their
own metadata through an equivalent result seam without changing retry policy.

### 9.3.5 Model selection and request controls

`benedict-models` owns catalog selection rather than adding policy to the
kernel.  It combines every registered provider catalog, validates model
identity, positive context/output limits, modality symbols, and compatibility
metadata, and offers configurable provider-prefixed favorites first.  Catalog
refresh remains provider-owned and completion never invents a missing favorite.
Current status is the selected model plus usage from the latest assistant entry.

`benedict-models-switch` accepts only an idle session.  It cancels and forgets
any pending automatic retry before replacing the model, rejects a model that
explicitly declares no tool support when the session exposes tools, and appends
a non-context `:benedict-model-switch` note containing the old and new
provider-prefixed names.  This is provenance, not a workspace configuration
snapshot.  A writer may persist it; a resume caller supplies current behavior and
may use the selected branch's last switch as a model suggestion (SPEC-003 §2).
The next request lowers the same canonical transcript through the target model
using §7.8; switching adds no pairwise conversion path.
Catalog lookup and capability validation may call provider or extension code.
The switch therefore requires idle state with no run object, snapshots the
terminal epoch, and after those callbacks rechecks idle state, a nil run, and
the unchanged epoch before retry cancellation or any session mutation.

Reasoning and output controls are absent unless effective model compatibility
metadata explicitly declares `:reasoning-controls` or `:output-controls`.
`benedict-models-set-control` accepts only an advertised value and the attached
terminal request filter carries it as `:model-controls` only when the final routed
request model advertises the value; each API maps those families to
its wire shape.  Vercel advertises Responses reasoning effort and text verbosity
only for its OpenAI GPT-5 family because its catalog has no general control
capability field.  A `reasoning-p` hint alone never implies control support.

`benedict-distro-new-session` and `benedict-distro-resume-session` share current
configuration for fresh and restored conversations. `coding` is the default;
`coding-with-eval` is explicit, and callers can supply ordinary session functions.
Chat selects a current model and handles project and continuation choices before
attaching a writer. Live reuse does not reconfigure the session. Each package owns
the autoloads for its commands; the kernel does not name UI or distro commands.

### 9.3.6 Agent Skill discovery and loading

`benedict-skills` discovers immediate child directories containing `SKILL.md`
under `<project>/.agents/skills/` and `~/.agents/skills/`. Discovery performs a
bounded literal read that stops at the closing YAML delimiter, without consuming
body bytes; complete instruction bodies and their identities are deferred until
selection. The bound includes the delimiter and rejects unterminated or oversized
headers. Project
definitions precede user definitions with the same directory name; callers may
explicitly select a shadowed source.
Directory iteration and duplicate handling are deterministic. Malformed entries
are excluded from the catalog with inspectable diagnostics, and every listing
refreshes the catalog so a running session sees additions and repairs.

Loading is explicit. It reads the complete `SKILL.md` as inert text and appends
a context-flagged note carrying the name, source, canonical directory, captured
project association for project skills, and SHA-256 identity of the literal
`SKILL.md` bytes. Historical association roots are compared as saved text; they
are not resolved or contacted when another project is current. Instruction text is decoded
from that same single byte snapshot and remains inert, so body and identity
cannot straddle a concurrent rewrite. A byte-level rewrite that decodes
identically is still a visible source change. Applicable skill notes remain in
chronological provider context: a later selection explicitly supersedes earlier
instructions for that name. Project skill events from a different association are
filtered after detachment or relocation, including events retained by compaction;
user skills remain eligible. If the filtered selection leaves any earlier skill
instructions for the same name visibly active while no skill is selected, a
path-free removal event marks them inactive until selected again. If a context
filter drops that event, preparation restores it at its reconstructed position
without duplicating history or splitting tool calls and results. Boundary checks
use adjacent tool groups, so completed turns may reuse call IDs. Ambiguous or
unsafe placement is rejected rather than moving user content. Final prepared
requests with stale, altered, missing, or foreign skill events are rejected.
Existing conversation, tool output, and summary text are opaque and are not redacted. Selections made during tool execution
are published in discovery order after the complete call/result group. An unchanged
selection adds no note.
Resource reads are separate and use normal Emacs file decoding. The note metadata
also lets a later child-session extension receive selected skills explicitly,
without copying closures or the parent's extension state.

Resume resolves definitions from the current filesystem. When selected bytes
changed it appends a visible reload note before continuing; unavailable skills
are never fabricated or evaluated. Request preparation rechecks selected
definitions, preserving their current instructions across the compaction contract
in §5.6. Each refresh rebuilds active selection from definitions that resolve at
the recorded canonical directory and, for project skills, association. A deleted,
unreadable, newly malformed, or relocated skill receives a removal event; earlier
text is no longer active. Same-association events remain in provider context,
while foreign project events do not. Restoring the recorded definition and
association makes the historical selection resolvable again.

Supporting resources resolve relative to an actively selected canonical skill
directory and may not escape it through `..` or symlinks. Resolution rechecks the
selected source and literal identity, so discovered-only, deleted, and stale
definitions cannot authorize resource access. The `read-skill-resource` tool
routes that canonical path through terminal approval, including outside-project
policy for user skills. `load-skill` is otherwise an unknown capability under
the default approval policy and therefore asks when model-invoked. Loading or
resuming a skill never grants permissions. Bundled scripts must be invoked by
the ordinary process tool and receive its ordinary approval; bundled Lisp is
never automatically loaded or evaluated.

### 9.4 Discovery

**Benedict has no discovery mechanism, and loads nothing on its own.** Emacs
already has one: `load-path`, `require`, and the user's init. `package.el`,
`straight`, `elpaca`, and Doom handle installation, versioning, and load order,
and an extension is an ordinary elisp file, so there is nothing left for
Benedict to invent. This is a significant simplification over harnesses that
must ship an npm-alike; §12 covers what it saves.

An earlier draft of this section specified a discovery table — a scanned global
directory, a project-local directory, a trust file, an explicit file list. Every
row of it was a package loader with implicit ordering and an implicit trust
boundary, which is three mechanisms Emacs already has and one policy the kernel
has no business holding. The affordances the table was reaching for are real;
they are just not the kernel's, and §9.7 shows them written as ordinary
extensions instead.

What replaces it: **the root of all loading is the user's init.** An agent that
has written an extension makes it durable by saying which `require` or `load`
line activates it.

Preferring that to editing init directly is a convention, not a boundary, and
the spec should not pretend otherwise: `eval-elisp` can write any file this
Emacs can write, and no rule stated here changes that. The convention is worth
following because the failure is asymmetric. Bad elisp in an extension file
means a tool does not work and Benedict says so. Bad elisp in init means Emacs
does not start, and the user cannot launch Benedict to repair what Benedict
broke — the one failure this medium cannot talk its way out of.

The mitigation is the one that actually works: **keep init under version
control.** That is a property of the user's setup rather than of Benedict, which
is exactly the shape of every other mitigation in §13.3 — the risks this medium
takes on are answered structurally, by things being recoverable, not by the
runtime forbidding what it cannot forbid.

### 9.5 Ordering

Hook order matters for dispatch filters — a router must run before the approval
gate so the gate authorizes the exact operation that will execute. Global hooks
always run before session-local hooks;
`add-hook`'s `DEPTH` orders functions within each scope only, so a local
negative depth cannot precede a global hook. Equal-depth global ties retain
Emacs's existing behavior, while session-local ties retain insertion order.
Repeated named session-local registration replaces and re-inserts the function.
The convention is routing filters at depth 90, approval in the session's sole
terminal position, and observation-only wrappers at depth -90. No mutating
filter can run after approval. Install coupled routing and policy functions in
the same scope; a global mutating filter cannot satisfy this ordering against a
session policy.

### 9.6 Scope: how long a change lives

Every extension mechanism answers to one question, and it is the only question
an author — human or agent — has to get right: **how long should this live?**
The three answers are the same for all of them, which is what makes four
mechanisms one idea:

| I want to… | **session** (dies with the conversation) | **image** (until Emacs restarts) | **disk** (survives restart) |
|---|---|---|---|
| Add a tool | a `benedict-tool-create` struct in the session's selection | `benedict-deftool` | either, in a file the init loads |
| Change behavior at a hook | `benedict-session-add-hook` | `add-hook` | `add-hook`, in a file the init loads |
| Patch a kernel function | — | `advice-add` | `advice-add`, in a file the init loads |
| Change a setting | `benedict-session-put`, `setf` on a slot | `setopt` | the file, or `custom-file` |

Two things in that table are worth stating out loud.

Advice has no session column, and that is honest rather than a gap: advice
patches a function, functions are image-wide, and a mechanism that pretended
otherwise would be lying about what it does. An author who needs session-scoped
interception wants a dispatch filter (§6.4), which is what the filter chains are
for.

The disk column is not a fourth mechanism. It is the *same* elisp in a file,
plus a line in the user's init that loads it (§9.4). "Make this durable" is
never a new API; it is the question of who writes that line, and the answer is
the user.

An agent that has just written itself a tool is making a scope decision whether
or not it knows it, so the `docs/extending-benedict.org` guide leads with this table.

### 9.7 The affordances are extensions, not core

The behaviors a harness usually hard-codes are, here, ordinary packages a user
opts into by name. Three worked examples, because the point is not the packages
but that none of them needs anything the kernel does not already publish:

| Package | What it does | What it uses |
|---|---|---|
| directory loader | loads `*.el` from a configured directory, isolating errors | `load`. Nothing from Benedict. |
| project extensions | loads `<project>/.benedict/extensions` for a session, gated on a trust file it owns | the session's tool selection, `benedict-session-add-hook`, `benedict-current-session` |
| skills | puts skill descriptions in the system prompt, or ships a finder tool for progressive disclosure | `benedict-request-filter-functions`, or `benedict-deftool` |

The skills row is the one that settles the question. **Core never learns what a
skill is.** `system-prompt` is a session slot, but it reaches the wire through
`benedict-request-filter-functions` as part of the request plist, so a package
rewrites it per request without owning it. Whether descriptions are eager or
discovered through a finder tool, whether they come from `~/.agents/skills` or
`.claude/skills` or somewhere else entirely, is settled by which package the
user loads — not by this document, and not now.

The project-extensions row is the one that tests the API hardest, because it has
real requirements: per-session scoping, persistent trust, and a gate somebody
will treat as a boundary. It scopes hooks by binding `benedict-current-session`
around each `load`, so a project file's idiom is `(benedict-session-add-hook
benedict-current-session ...)`, and it scopes tools by composing the session's
selection when it attaches. Its trust file is its own; the kernel neither reads
it nor knows it exists. Trust and loading shipping in the same package is a
stronger arrangement than a core loader with a defcustom to disable the gate,
because there is no configuration in which project code runs without it.

**There is deliberately no session-creation hook.** Two of these three packages
want a moment when a session is born, and the moment already exists: the
function that constructs the session, which lives in the user's own config.

```elisp
(defun my/benedict-session (model)
  (let ((session (benedict-session-create :model model :tools my/benedict-tools)))
    (my/project-extensions-attach session)
    (my/skills-attach session)
    session))
```

A hook would be strictly worse here — unordered, invisible at the call site, and
it would give the kernel a session lifecycle it otherwise does not have. The
cost is that a session created by one of the distro's own commands does not go
through that function, and the answer is that those commands belong to the
distro rather than the kernel and should be thin enough to replace. §12.2's
package split is the same principle one level up.

---

## 10. Self-Extension

Self-extension is a required workflow, not an incidental effect of running in
Emacs.

### 10.1 The loop

A user asks for a capability that does not exist. The agent:

1. **Reads the concepts.** The `docs/extending-benedict.org` guide explains what a
   dispatch filter is, what `next` means, the named-function rule, and where
   files go.
2. **Reads the live API.** `describe` on `benedict-tool-dispatch-functions`,
   `apropos` on `benedict-tool-`, `describe-function` on `benedict-deftool`.
3. **Writes the file** to `~/.config/benedict/extensions/`.
4. **Loads it.** `eval-elisp` → `(load-file "...")`.
5. **Tests it** by invoking the new tool or triggering the hook.

Loading the file changes the running image without restarting or losing the
session. Writing a file is optional: a session using the live tool selection
(§6.6) advertises a tool as soon as it is registered. A file makes the change
survive an Emacs restart; it is not required to test or use the change (§10.3).

A user-specific tool does not need to become an upstream contribution. The
guide presents personal configuration as a normal destination, not as a staging
area for project code.

### 10.2 Introspection over documentation

A TypeScript runtime cannot answer "what does `registerTool` accept?" at runtime,
so pi ships `docs/extensions.md` and points the system prompt at its path on
disk. Benedict ships `docs/extending-benedict.org` for concepts and exposes the
API surface through `describe`/`apropos`. Emacs can answer current signatures
directly, so the guide does not duplicate an API reference:

| Question | Source |
|---|---|
| "What is a dispatch filter? Why would I write one?" | `docs/extending-benedict.org` |
| "What arguments does `benedict-deftool` take?" | `describe-function` |
| "What hooks exist?" | `apropos` `"benedict-.*-functions"` |
| "What does this hook's contract say?" | `describe-variable` docstring |

The sources in the second column are part of the implementation, which reduces
the chance that API documentation drifts. Every public function, hook variable,
and struct accessor needs a docstring that an agent can understand without other
context. A hook docstring must state its calling convention and explain how
return values are used.

### 10.3 Ephemeral extension

The agent can evaluate a change in the live image, verify it, and then decide
whether to persist it. For example, it can redefine a function to add tracing,
run one turn, and restore the original definition without writing a file.

`role note` entries should record evaluated forms that modify the runtime. This
lets the transcript explain why the running image differs from the files on
disk. `benedict-session-note` (§4.1, D24) announces the entry so it reaches the
store and renderer as well as the transcript tree. Recording these forms makes
the accepted risk in §13.3 inspectable after the fact.

### 10.4 System prompt

The kernel supplies no system prompt text. The distro's replaceable default
identifies Benedict and includes the working directory, model, platform and Emacs
version, with coding guidance matching the available capabilities. It does not
claim eval is enabled when it is not. An explicit prompt, including nil, replaces
the default without a hidden prefix or suffix. Project context and native tool
schemas are separate. Guidance about in-image eval and change lifetimes (§9.6)
may be supplied where appropriate; tools and approval policies enforce restrictions.

The kernel does not know where extensions live or how they are loaded (§9.4).
The package selected by the user supplies that information when needed.

The skills package makes the same decision for skill descriptions (§9.3.6). It
exposes descriptions through discovery and reads full skill text on demand. It
implements the Agent Skills directory and `SKILL.md` convention so skills remain
portable across runtimes (§12.4). None of this belongs in the kernel.

---

## 11. Frontends

### 11.1 The falsifiable boundary

**The chat UI must be implementable using only the public API of §4.1 and the
hooks of §4.4.** If it needs a private accessor, the kernel API is incomplete and
grows. This is the test that keeps P2 honest, and it should be checked at every
milestone rather than asserted once.

The corollary is that a second frontend must be cheap. A batch/non-interactive
mode — submit a prompt, print the result, exit — is worth building early
specifically as a boundary check, not because anyone will use it much.

Both landed in Phase 5 and the boundary held: the chat buffer and the headless
frontend are written against §4.1 and §4.4 only, and no kernel file gained an
accessor for either. The one change to `core/` was a package manifest header
(§12.2), which is a packaging fact rather than an API one. Two details are worth
carrying forward, because each was a place the boundary could have leaked and did
not. A streamed entry has no id until it is appended, so the renderer keys on
object identity and redraws the header once the id exists — the kernel did not
need to mint ids early. And the branch affordance needed nothing beyond
`benedict-session-siblings`, which already returns the entry among its siblings
in append order, so "2 of 3" is a position in a list the API already hands over.

### 11.2 Rendering model

The chat buffer renders **a path**, not the whole tree. It subscribes to:

- `benedict-entry-start-functions` — insert a region for the new entry
- `benedict-entry-update-functions` — re-render block `index` from the streaming
  entry (§4.3)
- `benedict-entry-end-functions` — finalize the region
- `benedict-tool-start/end-functions` — render tool call and result blocks
- `benedict-state-change-functions` — status line

Because the kernel owns the accumulator, the update handler re-renders one block
rather than reconstructing the message. Keeping re-render scoped to a block is
what makes streaming feel responsive in a buffer.

#### 11.2.1 How the scoping is actually enforced

"Re-render one block" is advice until something makes the wide path impossible,
and Phase 5 found that the wide path is the *default* in a declarative renderer:
vui commits by erasing the buffer and re-emitting the tree, so a delta costs
O(transcript) — measured at 0.6 ms for ten entries and 32 ms for two hundred.
That is the mechanism behind the pre-reset frontend, which the repository
recorded as broken in interactive use while its test suite stayed green.

The frontend therefore renders the transcript through vui's **stream** API rather
than as tree children. Each content block owns a stream node; a delta is an
append to that node, which inserts only the new characters and marks only those
dirty. Measured per delta: 0.010 ms at ten entries and 0.010 ms at five hundred —
flat, because cost depends on the one node rather than on the buffer.

Three consequences worth stating, because each is a way to lose the property:

1. **A node per block, not per entry.** Block indexes interleave (§7.4.1), so
   keying on the index is what makes an out-of-order block a lookup rather than a
   special case.
2. **Nodes are finalized when their entry ends.** A live node holds buffer
   markers and every later append pays for every live marker, so finalizing is
   what bounds the live set by concurrency instead of by transcript length.
3. **Nothing re-renders the root after mount.** A root re-render re-emits content
   items *and silently drops component rows* — so a redraw would faithfully
   restore the prose and lose every tool card, a failure no assertion about
   buffer text can see. Anything that changes every turn (run state, model,
   usage) belongs in the header line, which Emacs redraws on its own.

The regression test for all of this is a **marker** placed in an already-rendered
region: an erase-and-rebuild commit strands it. That assertion is structural and
machine-independent, where a millisecond threshold would be neither.

### 11.3 Branch affordances

Since the transcript is a tree, the renderer needs to indicate when an entry has
siblings — "2/3" with bindings to cycle. `benedict-session-children` provides
this. The affordance should be present from the first version of the UI; it is
much harder to add to a renderer built around a linear list.

### 11.4 Approval UI

The approval extension owns the *decision*; the frontend owns the *presentation*.
`benedict-approvals-set-presenter` attaches an asynchronous function of
`(REQUEST RESPOND)` to one session.  REQUEST carries an opaque request id, the
session and optional child identity, the final routed tool, policy category,
canonical target, a SHA-256 fingerprint of the private exact invocation, and a
sanitized summary. It does not expose arguments, file contents, forms, or
commands. RESPOND accepts that id and one of `allow-once`, `allow-session`, or
`deny`.  The chat frontend presents inline
buttons.  Headless callers queue explicit decisions; an absent or exhausted
queue denies immediately and never leaves an invisible prompt waiting.

Policy is session scoped. Reads inside the canonical project root are allowed
by default. Writes are configurable and initially ask. Process execution,
explicit shell mode, unrestricted in-image eval, unknown capabilities, and any
path outside the root ask independently. Existing symlinks and the nearest
existing ancestor of missing targets are resolved before containment checks;
string-prefix path checks are insufficient. A session grant is visibly scoped
to its category and canonical target. There are no persistent grants and no
model-generated approval decisions.

Routing and rewriting precede the gate. The extension privately holds the exact
invocation snapshot identified by the request fingerprint. Path and cwd targets
are canonicalized in that snapshot, canonical resolution is checked again when
approval arrives, and the same canonicalized invocation is released. A symlink
retarget while the prompt is pending therefore denies the call. Abort cancels
requests synchronously on the transition to `stopping`, before deferred drain;
after target and exact-invocation fingerprint validation, run identity,
generation, and state are checked again before recording a decision or
installing a grant. A mismatch records a sanitized denial and can never install
a session grant. Detach and chat-buffer death deny visible prompts, while chat rebuilds
re-render them. Stale responses are inert. Records include identity, category,
target, decision, and time, but never arguments, file contents, forms, or commands.
Project instructions, skills, and child output are text and cannot mutate this
state or grant authority.

This is mediation for cooperating tools, not confinement. A grant for
`eval-elisp` trusts code with the authority of the running Emacs image,
including access to hooks and policy state. A shell grant similarly trusts a
program whose filesystem effects cannot be constrained by structured file-tool
ownership. The kernel is not involved in presentation or decision making.
Chat can inspect the final pending operation locally before the user decides.
The approval record remains sanitized. The kernel owns neither the preview nor
the policy. [SPEC-002 R6](SPEC-002--First_Release_Acceptance.md#r6-review-the-operation-that-will-run)
defines the first-release behavior.

---

## 12. Packaging and Layout

### 12.1 Repository layout

```
benedict/
  core/          benedict.el, -message, -session, -tool, -provider, -core, -schema
  support/       benedict-http.el, benedict-auth.el, benedict-log.el
  api/           benedict-api-openai-responses.el, ...
  providers/     benedict-provider-vercel.el, benedict-provider-fake.el, ...
  ext/           benedict-eval.el, benedict-retry.el, benedict-retry-http.el,
                 benedict-store.el, -files, -introspect, -approvals, -models,
                 -process, -artifacts, -project, -skills, -compact (current);
                 benedict-prompts is a planned extension
  ui/            benedict-chat*.el and render components
  docs/          extending-benedict.org (the shipped extension guide)
  skills/        repository placeholder; see §9.3.6 for runtime discovery
  test/          ERT suites mirroring the above
```

Subdirectories are added to `load-path` at build and test time. File name
prefixes remain globally unique, so the layout is organizational rather than
semantic.

### 12.2 Package boundaries

The artifact manifest, `packages/benedict-packages.el`, is authoritative for
exact `Package-Requires`. The release package boundaries are:

| Package | Role | Dependency boundary |
|---|---|---|
| `benedict` | Kernel in `core/` | Emacs 29.1; no sibling package |
| `benedict-transport`, `benedict-auth`, `benedict-api`, `benedict-openai-responses` | Shared HTTP/logging, credentials, protocol lowering, and a reusable Responses adapter | Kernel and declared lower-layer packages; HTTP also needs system `curl` (D18) |
| `benedict-vercel`, `benedict-fake` | Separate service and scripted providers | Vercel uses the Responses adapter, transport, and auth; the fake provider only needs the kernel |
| First-party extensions | Independently installable packages; project includes skills | Declared lower-layer packages |
| `benedict-headless` | Independently installable headless frontend | Emacs 29.1 and declared first-party dependencies; no chat UI or `vui` |
| `benedict-ui` | Interactive chat frontend | Emacs 31.1, `vui` 1.3.0, and declared first-party dependencies |
| `benedict-distro` | Composes the default environment | Emacs 31.1, `benedict-ui`, `benedict-headless`, and declared kernel and extension packages; no provider package |

A user who wants the kernel and nothing else installs `benedict`. The default
experience is `benedict-distro`; the user separately opts into a provider (§7.1).
The Emacs 29.1 floors are package declarations, not verified by the Emacs 31.1
Nix suite. SPEC-002 R8 requires verification on the supported versions.

The chat UI uses Emacs's built-in `markdown-ts-mode`, not the `markdown-mode`
package. Optional highlighting requires the `markdown` and `markdown-inline`
Tree-sitter grammars, not additional `Package-Requires` entries. Nix supplies
both; outside Nix, install them explicitly with
`M-x markdown-ts-mode-install-parsers`. If either grammar is missing, chat
shows plain text and does not attempt a download. Completed text blocks are
parsed independently; streaming deltas and transcript chrome are not passed to
the parser. Fences retain Markdown styling, but a language label in untrusted
input must never invoke a native Emacs major mode for syntax highlighting.

`curl` is a *system* dependency, not a `Package-Requires` entry — package.el has
no vocabulary for one. `benedict-http` must therefore fail with a message naming
`curl` and `benedict-http-curl-program` when it is absent, rather than with
whatever `make-process` signals; a missing binary is the one dependency failure
a user can act on immediately.

`scripts/build-packages.el` builds ordinary package tarballs from the manifest.
The root `Eask` describes aggregate development, not runtime dependencies.
Artifact tests install the kernel alone and load every package from staged
artifact contents, so source-tree load paths cannot hide undeclared files.
Staged-artifact loads do not replace the clean `package.el` installation and
workflow proof in SPEC-002 R8.

### 12.3 Distribution

Extensions distribute as **Emacs packages**. `package.el`, `straight`, `elpaca`,
and Doom already solve installation, versioning, pinning, and load ordering.
Benedict adds nothing here and must resist the urge to. This is one of the
clearest wins the medium provides: pi needs `pi install`, npm/git source
resolution, shrinkwrap generation, and a lifecycle-script allowlist. Benedict
needs `(package-install 'benedict-ext-foo)`.

### 12.4 User-facing paths

Paths something in this repository actually reads:

| Path | Contents | Read by |
|---|---|---|
| `~/.config/benedict/auth.json` | Credentials, mode 600 | `benedict-auth` |
| `~/.local/share/benedict/sessions/` | Session logs | `benedict-store` |
| `~/.cache/benedict/models/` | Model catalog cache | `benedict-provider` |

Additional conventions are listed so that independent packages agree with each
other rather than each inventing a location. Most are read only by a package the
user opted into (§9.4, §9.7); the default distro reads the Agent Skills paths:

| Path | Contents |
|---|---|
| `~/.config/benedict/settings.eld` | Settings, for a planned settings package |
| `~/.config/benedict/prompts/*.md` | Prompt templates → slash commands, for a planned prompts package |
| `~/.config/benedict/extensions/` | User extensions, for a directory-loading package |
| `<project>/.benedict/extensions/` | Project extensions, for a project package |
| `~/.config/benedict/trust.eld` | Trusted project roots, owned by that same package |
| `~/.agents/skills/`, `<project>/.agents/skills/` | Skills, shared across harnesses |

Reading the standard `~/.agents/skills/` location means skills written for Claude
Code or pi work in Benedict unmodified, and vice versa. This is free
interoperability and should not be given up for a bespoke location.

### 12.5 Testing

ERT throughout, run by `nix run .#test`. Requirements:

- Kernel, tools, store, extensions, and frontend are all testable against
  `benedict-provider-fake` with no network and no credentials.
- Provider adapters are tested against **recorded** SSE streams checked into the
  repo — real captured bytes, replayed through the parser. This catches wire
  format drift without spending tokens. Fixtures live in `test/fixtures/` with a
  README recording, per fixture, which model produced it and the command that
  re-captures it; recorded bytes with no provenance rot silently.
- **ERT makes no network requests and reads no credentials.** Every suite
  runs unconditionally — no skips, tags, or environment probes for live
  services. The Nix test and lint apps use the flake's provisioned Emacs and
  dependencies; they do not bootstrap Eask, refresh package archives, or
  download grammars at runtime. With the Nix inputs and build closure already
  available, use `nix run --offline .#test` and `nix run --offline .#lint` to
  disallow Nix fetches. `--offline` does not sandbox the Emacs process.
- Exercising a real service is a **script**, not a test: `nix run .#live` runs
  `scripts/live-smoke.el` with credentials resolved by `benedict-auth`. It is
  a separately authorized, potentially billable smoke check, not a CI step or
  a substitute for the installed coding run in SPEC-002 R8. A credentialed
  ERT suite would make the test guarantees depend on the runner's environment.
- A dependency test asserts the §12.2 boundaries: no kernel file may `require` a
  file from `ext/`, `ui/`, `api/`, or `providers/`.
- The reducer is tested by driving it with synthetic events and asserting state
  transitions directly, independent of any provider.

The boundary test checks `require` across layers and, per SPEC-003 §1,
prohibits kernel `declare-function` and `autoload` references to higher-layer
libraries. It walks read forms so that references inside `eval-when-compile`,
`eval-and-compile`, `with-eval-after-load`, or a conditional are caught.

---

## 13. Comparison to Pi

Benedict's architecture is derived from pi's. This section records what carries
over and what changes, so that future divergence is deliberate.

### 13.1 What carries over

| Concept | Benedict form |
|---|---|
| Tiny core, large periphery | §3.1 — kernel under 1,500 lines |
| Core owns mechanism, extensions own policy | §2 P1, §6.4 |
| Provider/API separation | §7.1 |
| Normalized stream event vocabulary | §7.3 |
| One canonical format, N serializers | §7.8.1 |
| Per-entry origin tagging and degradation | §7.8.3–§7.8.4 |
| Tool-call id normalization with result remapping | §7.8.5 |
| Structural repair of replayed transcripts | §7.8.6 |
| `refresh`/`to-auth`/`login` OAuth split | §8.3 |
| Three-field resolved auth | §8.1 |
| `modify` as the sole credential write path | §8.2 |
| Headless auth interaction protocol | §8.5 |
| Capability flags instead of provider branches | §7.5 |
| Agent Skills, progressive disclosure | §10.4, §12.4 |
| Prompt templates as markdown slash commands | §12.4 |
| A first-class fake provider | §7.7 |
| Tree-structured sessions with forking | §5 |
| No permission system in the core | §3.3 |
| Documentation addressed to the agent | §10 |

### 13.2 What changes, and why

**Reducer instead of an async loop.**
pi's `runAgentLoop` is a `while` loop with `await`. Emacs has no `await`, so the
kernel is a state machine re-entered from callbacks (§4.2). Forced by the medium,
but it yields better observability — every transition is an explicit,
interceptable point — and makes the kernel synchronously testable.

**Async tools subsume yields, approvals, and delegation.**
pi handles approval by awaiting a UI promise inside `beforeToolCall`. Without
`await`, Benedict makes every tool handler continuation-passing, which turns
suspension into "the continuation has not been called yet" (§6.4). The result is
strictly smaller: no yield concept, no approval state, no resume entry point, and
one mechanism covering approval, blocking, rewriting, and sandbox routing.

**The kernel owns the stream accumulator.**
pi attaches a full `partial` message to every stream event, correct for an
immutable-message runtime. Benedict mutates a streaming entry in place and emits
`(index, delta)`, because in-place mutation with scoped region re-render is the
Emacs idiom and avoids per-token consing (§4.3).

**Session tree lives in the kernel, not a layer above.**
pi's agent core holds a flat `messages` array; branching lives in the harness's
session layer. Benedict puts `parent`/`head` in the kernel's entry struct because
retrofitting a tree through a reducer, a store, and a renderer is expensive, and
because compaction-as-fork (§5.6) depends on it (§5.2).

**Introspection replaces the documentation directory.**
pi's system prompt carries filesystem paths to `README.md`, `docs/`, and
`examples/`. Benedict ships `docs/extending-benedict.org` for prose concepts and
exposes the API surface through `describe`/`apropos` (§10.2). Emacs can answer
current signatures directly, so the guide does not duplicate an API reference.
Trades a maintenance burden for a docstring quality requirement.

**`load-file` replaces the reload subsystem.**
pi's `/reload` has documented footguns around stale in-memory state and handler
call frames. Benedict requires idempotent registration and a named-function
convention, and reload becomes a one-line operation with no lifecycle (§9.2).

**Emacs packages replace the package manager.**
pi implements npm/git package installation, filtering, shrinkwrap, and a
lifecycle-script allowlist. Benedict uses the existing Emacs ecosystem (§12.3).

**Sequential tool execution.**
pi executes tool calls in parallel by default. Emacs cannot run elisp
concurrently, and the natural expression of bulk work here is one `eval-elisp`
containing a loop (§6.3).

**Runtime model catalogs.**
pi generates catalogs at build time. Benedict resolves them at runtime with an
on-disk cache and an offline fallback, preserving P8 (§7.6).

**S-expression session logs.**
pi uses JSONL. Benedict appends `read`-able forms with native types and no
schema translation; `read` reconstructs each entry directly (§5.4).

### 13.3 One risk pi does not have

`bash` runs in a subprocess; a catastrophic command cannot corrupt the harness's
own memory. `eval-elisp` runs in-process and *can* redefine `benedict-core--advance`
mid-run.

This is accepted rather than prevented — preventing it would forfeit the entire
advantage of the medium. It is mitigated structurally:

- **P3, write-through durability.** Every entry hits disk as it is created, so a
  corrupted image loses at most the in-flight turn.
- **Sessions are resumable.** Restart, reload the log, continue.
- **Process separation is available when wanted.** A dispatch filter can route
  `eval-elisp` to a subordinate Emacs (§6.4). This protects the parent image
  from some crashes and mutations. It is not a filesystem, network, credential,
  or operating-system sandbox unless the extension launches it inside one.

In-process `eval-elisp` has the authority of the Emacs image.  That includes
access to approval hooks and policy state, so no permission extension can claim
to confine arbitrary in-process Elisp.  Dispatch approval is useful mediation
for cooperating tools. Coupled routing and approval compute the final
invocation first, authorize that exact snapshot, and execute the same snapshot;
later arbitrary hooks or advice remain trusted code, not a security boundary.

---

## 14. Implementation Plan

Each phase has an exit criterion that is a *test*, not a feeling.

**Phase 0 — Data model**
`benedict-message.el`, `benedict-schema.el`. Entry structs, content blocks, tree
accessors, parameter DSL → JSON Schema.
*Exit:* build a branching transcript in a test, materialize two different paths,
assert both.

**Phase 1 — Store**
`benedict-store.el`. Append-only s-expression log, per-entry write-through, load
and reconstruct.
*Exit:* write a forked session, reload from disk, assert the tree and head are
identical.

**Phase 2 — Reducer**
`benedict-session.el`, `benedict-core.el`, `benedict-tool.el`,
`benedict-provider.el`, `benedict-provider-fake.el`. Run state machine, hooks
(global and session-local, §4.4.1), tool registry, dispatch chain, queue drain.
`benedict-provider.el` belongs here rather than in Phase 4 because the fake
provider needs a registry to register into and a model record to be resolved
through; only the registries and the §7.2 dispatch function land now, and the
HTTP-backed path waits for the first real adapter.
*Exit:* a multi-turn run with tool calls, driven entirely by the fake provider,
with assertions on the state transition sequence. A dispatch filter that suspends
and later resumes a run. An abort mid-stream that produces a well-formed terminal
entry. Two concurrent sessions where a session-local dispatch filter fires for one
and not the other, and a global filter discriminates via
`benedict-current-session`.

**Phase 2b — Lowering**
`benedict-api-transform.el`. Origin test, degradation rules, note handling,
tool-call id remapping, structural repair.
*Exit:* with the fake provider impersonating two different model triples, build a
transcript containing entries from both, lower it for each, and assert the
degradation table of §7.8.4 holds in both directions. Assert a rewritten tool-call
id propagates to its result. Assert an orphaned tool call yields a synthetic
error result, and that a result orphaned by a skipped errored turn is dropped
(§7.8.6 rule 5). Assert a plain note vanishes and a context-flagged one arrives
as a user entry (§7.8.9). Assert the fork-and-switch case of §7.8.7 — it is a
fork, a model swap, and a lowering assertion, none of which need a network, and
a bug there fails at the provider with an opaque error rather than locally, so
it belongs in the phase that can catch it cheaply. This is pure data
transformation and needs no network — it should be one of the most heavily
tested modules in the system.

**Phase 3 — First tool**
`benedict-eval.el`.
*Exit:* the fake provider requests `eval-elisp`, the result is appended, and the
next request carries it — asserted on the request rather than on the transcript,
since "the next turn sees it" is a claim about what goes out on the wire and a
context filter dropping tool results would satisfy the weaker reading.
Separately: the agent defines a tool by evaluating a form and calls it on the
following turn, which is §10.1 steps 4 and 5 with no file written and no reload.

**Phase 4 — First real provider**
`benedict-http.el`, `benedict-auth.el` (API key path only),
`benedict-api-openai-responses.el`, `benedict-provider-vercel.el`.
*Exit:* a real multi-turn conversation with tool use against a cheap Vercel AI
Gateway model. Separately: the adapter parses a recorded SSE stream fixture with
byte-identical results. A two-turn test asserting reasoning-item continuity
(§7.4). The fork-and-switch case (§7.8.7) re-asserted over the real adapter,
where what Phase 2b proved about the lowered entries is now proved about the
bytes on the wire. This phase answers whether the API/provider split (§7.1) and
the normalized event vocabulary (§7.3) actually hold — and it needs only one wire
API to answer it (§7.4).

**Phase 5 — Frontend**
`benedict-chat` and render components, built only on §4.1 and §4.4.
*Exit:* streaming renders incrementally; branch siblings are visible and
navigable; **no kernel file was modified to add a private accessor.** If one was,
that is the finding, and the API grows.

**Phase 6 — Distro**
Kernel first, because everything below depends on it: `benedict-session-tool-list`
with its per-request selection (D23) and `benedict-session-note` (D24). There
are no `benedict-session-add-tool` or `benedict-session-remove-tool` APIs.

Then the packages — `benedict-files`, `benedict-introspect`, `benedict-approvals`,
`benedict-skills`, `benedict-prompts`, `benedict-compact` — and the extension
guide at `docs/extending-benedict.org`. The guide leads with §9.6's scope table,
states the never-`add-hook`-a-lambda rule in bold (§9.2), gives §9.5's depth
convention, and then hands off to `describe-function` and `apropos` (§10.2).
The package split and asynchronous request preparation belong to the kernel
baseline. Session assembly, skills, coding tools, model selection, and a
compaction policy belong to packages above it. This phase describes their
design, not their implementation status. [SPEC-002](SPEC-002--First_Release_Acceptance.md)
selects the first-release requirements. [PLAN-002](PLAN-002--First_Release.md)
tracks the candidate and the remaining work. Phase 7 is not a first-release gate.

*Exit:* the self-extension loop of §10.1 completes end to end — ask the agent for
a capability, and it reads the guide, introspects the API, writes the tool,
scopes it deliberately, and uses it, without human intervention. Writing a file
is not part of the criterion: a session on the live view (§6.6) completes the
loop in the image alone, and whether the change is made durable is a separate
decision the agent should be able to name.

**Phase 7 — OAuth**
Refresh serialization, loopback flow helper, first subscription provider.
*Exit:* two concurrent in-flight requests against an expiring token produce
exactly one refresh call.

Phases 0–3 require no network and no credentials. Phase 4 is the first point at
which the architecture can be wrong in an expensive way, which is why the fake
provider (§7.7) is built in Phase 2 rather than retrofitted.

---

## 15. Resolved Decisions

Recorded so the reasoning survives, and so a future revisit is a deliberate
reversal rather than a rediscovery.

**D1. One wire API for v1.** *(§7.4, §7.4.1)*
Vercel AI Gateway serves its entire catalog, including non-OpenAI models, through
the OpenAI Responses API. `openai-responses` is the only adapter v1 requires; a
second exists only when a second provider does.

Verified in Phase 4 against the live service across five models from four
vendors — DeepSeek, OpenAI, xAI, and Alibaba — including a full two-turn
tool-use round trip. Worth recording that pi routes this same provider through
`anthropic-messages` instead: the gateway serves several protocol front doors
and either choice works, so this is a decision rather than a discovery. It was
kept because §7.4's grammar is the richer one and therefore the better test of
the §7.1 boundary. What the verification did change is §7.4's event table, which
was written from OpenAI's documentation and did not survive contact — see
§7.4.1 for what the gateway normalizes and what it leaves to vary.

**D2. Fixed degradation rules, no override hook.** *(§7.8.4)*
The cross-model degradation table is not configurable. A hook here is easy to add
and hard to remove, and there is no concrete need without a second real provider.
*Revisit when:* a second provider demonstrably needs different handling — not
speculatively.

**D3. Queues drain one message per boundary.** *(§4.2)*
`benedict-queue-drain-mode` defaults to `one-at-a-time`. Draining all queued
messages at one boundary means the agent never acts on the first before seeing
the third, and later messages were usually written without knowledge of what the
first would change. `all` exists for scripted and batch use.

**D4. Notes may opt into context, and survive compaction.** *(§4.5, §5.6)*
`:context t` in a note's meta includes it in provider context. Compaction
re-emits context-flagged notes from the compacted range after the summary. This
is what makes "remember X for this session" durable; without it, such
instructions silently stop working at the first compaction.

**D5. Hooks are global plus session-local, with a dynamic current session.**
*(§4.4.1)*
Sessions coexist in one image, so scoping is required: session-local hook lists
provide it, and `benedict-current-session` is dynamically bound around every hook
invocation so global functions can discriminate. Buffer-local hooks were rejected
— headless sessions have no buffer, and binding the right buffer around every
asynchronous dispatch is fragile. This is a Phase 2 concern, not Phase 5, because
it shapes the hook-running helpers themselves.

**D6. Separate compaction from the hard stop.** *(§5.6)*
Summary generation may suspend and must preserve history. Use request
preparation for asynchronous work and the context filter to reconstruct a
summary branch, not to rewrite entries in place. Stop automatic continuation
when the next request cannot fit, and check the budget before dispatch. Whether
the user or the soft threshold requests a summary is extension policy.

**D7. Schema pass-through is per key, not per parameter.** *(§6.1)*
"Anything more exotic is passed through as a literal schema fragment" reads two
ways. It means an unrecognized *key* is copied into that parameter's own
fragment, not that a parameter carrying one is emitted wholesale. Per key means
`:minimum 1` composes with `:type` and `:description` instead of replacing them,
and it keeps the compiler's behavior describable in one sentence.

**D8. `:type` is mandatory, and the six types are the whole set.** *(§6.1)*
A typeless property is unusable by a provider's strict-tool mode, so a missing
`:type` is an error rather than an open schema. No `int`/`float`/`bool` aliases:
`describe-function` is the DSL's documentation (§10.2), and a documented set that
is also the real set is worth more than a convenience that only some authors find.

**D9. Namespace entries by writer page.** (§5.5)
Two resumes can inherit the same counter. Exclusive page names separate them.

**D10. Continue from published records only.** (§5.4, P3)
A complete staged form is not a commit. Keep damaged data for inspection and
refuse ambiguous recovery rather than silently losing a later record.

**D11. The transcript tree is session-independent.** *(§3.2, §4.1)*
§3.2 assigns tree accessors to `benedict-message.el` and §4.1 lists them on the
session. Both: `benedict-message.el` owns a `benedict-transcript` with no
knowledge of sessions, and `benedict-session.el` holds one in a slot and
delegates. The tree is then testable, forkable, and serializable with no session
at all — which is what let Phase 0 land before Phase 2 existed.

**D12. One `tool-result` entry per tool call.** *(§4.5, §6.3)*
A turn emitting three tool calls appends three `tool-result` entries as each
completes, not one entry holding three blocks. Tools run sequentially, so a
per-call entry is durable the moment its call returns rather than only once the
slowest sibling has; a frontend subscribed to the entry hooks shows results
appearing rather than a batch materializing; and an abort partway leaves a clean
prefix instead of losing the results already computed. The tidier tree the
alternative produces is not worth any of that.

**D13. The reducer's deferral is a variable, not a convention.** *(§4.2)*
`benedict-core-defer-function` is called with a thunk and must never run it
synchronously; the default wraps `run-at-time 0 nil`. §4.2's "must never be
called from within itself" is otherwise a rule enforced by review, and the
failure it prevents — a stack overflow under a fast provider — appears only
under load. Making it a variable also makes the machine steppable: a test binds
it to a queue, runs one transition at a time, and asserts on the sequence,
which is what turns "abort mid-stream" from a race into an assertion.
The fake provider paces itself through the same variable for the same reason.

**D14. The store is wired at Phase 2, not later.** *(§3.3, P3)*
`benedict-store-install` subscribes `benedict-store-on-entry-end` and
`benedict-store-on-head-change` to the kernel's hooks. Phase 2 is the first
point at which P3 can be demonstrated rather than asserted — run a session, drop
it, reload the log, compare the tree and the head — and the store's handlers
already existed with the right arities, so leaving them unsubscribed would have
meant shipping dead code past the phase that could prove it. The kernel gained
nothing but an opaque `:store` slot.

**D15. Hook variables live with the session, not the reducer.** *(§3.2, §4.4)*
§3.2's module map assigns "hook definitions" to `benedict-core.el`; they are in
`benedict-session.el` instead. Every hook is scoped by a session (§4.4.1) and
the session owns that scoping mechanism, so a session cannot announce a fork
without the hook — and the reducer already requires the session, so putting the
variables with the reducer creates a cycle. Firing a hook is not owning it.
Nothing is lost for a reader, because §10.2 makes `apropos` on
`"benedict-.*-functions"` the way these are found and it does not care which
file they are in.

**D16. Notes are dropped or promoted to `user` at lowering.** *(§7.8.9, §4.5)*
§7.8.8 said the lowering pass "ignores" model-change notes and §4.5 said a note
may opt into provider context; together they left a role no wire protocol can
express arriving at every adapter. Lowering resolves it in canonical space:
plain notes are dropped, context-flagged notes become `user` entries. The
alternative — each adapter inventing the same note-to-message mapping — is a
protocol difference that is not one, and D4's durable instructions would depend
on every adapter having remembered to implement it.

**D17. The tool-call id map is collected in its own pass.** *(§7.8.5, §7.8.6)*
pi builds its id map while rewriting, in a single forward walk, so a result is
only rewritten when its call was already visited. The same is true of its
orphaned-call bookkeeping. Both are correct for a well-ordered transcript and
fragile otherwise, and a transcript is exactly the thing this pass exists
because it cannot assume about. Collecting the id map, and separately the set of
surviving call ids, before either is applied costs a few lines in elisp and
makes both rules order-independent.

**D18. `benedict-http` shells out to `curl`.** *(§8.6, §12.2)*
Emacs has no usable native SSE story. `url.el` can be made to stream by
attaching a filter to its internal process, but the internals are undocumented
and the attachment is delicate; raw `make-network-process` means owning chunked
transfer-encoding, redirects, and proxies. `curl` is what gptel and plz both do,
and it is what this project's own pre-reset transport did successfully across
four providers. It costs a **system** dependency — not a `Package-Requires`
entry, since it is not an Emacs package — which is the price of not
reimplementing HTTP. §8.6's prohibition is narrowed to the cryptography, which
is where it was actually load-bearing.
*Revisit when:* a supported platform lacks `curl`, or Emacs grows a real
streaming HTTP primitive.

**D19. The shared HTTP path is `benedict-api-stream.el`, in `api/`.** *(§3.2, §7.2)*
`benedict-provider.el` reaches it by `fboundp` precisely so the kernel does not
depend on it. It needs the core registries *and* `support/`, which puts it in
`api/` — it is the composition of auth, an adapter's `endpoint`/`headers`/
`build`, the transport, and the adapter's parser, and it is where §7.3's "an
adapter must never signal" is actually enforced, by wrapping the parser in
`condition-case`. That wrapper is not defensive tidiness: an error signalled
inside a process filter propagates nowhere useful, so without it a parser bug
leaves the session wedged in `provider-wait` rather than failing visibly.

**D20. Model-stream retries are visible new runs.** *(§4.3, §7.3.1, §9.3.2)*
An invisible retry hides a real provider attempt, and after delivered deltas it
would also append retried content on top of the kernel's accumulator. Therefore
the shared provider-stream path disables transport retry altogether: every
failure is a terminal `:error`, visible and persisted, and an optional extension
may start a separate run with `benedict-session-submit` and nil input. Low-level
retry remains correct for non-streaming catalog, authentication, and similar
HTTP operations that do not represent model attempts in the transcript.

**D21. Live service exercise is a script, not a test.** *(§12.5)*
`nix run .#live` over `scripts/live-smoke.el`, outside `test/`. The alternative
— an ERT test gated on an environment variable — would have made `test/` gain
its first conditional suite and made the suite's guarantees depend on the
runner's environment. The fake provider exists so those guarantees are
unconditional; a credentialed test in the same directory quietly undoes that.
The cost is that the script is not maintained by the test runner and can rot,
which is accepted because its job is to demonstrate a phase exit once, not to
guard against regression — the recorded fixtures do that.

**D22. The frontend renders through `vui`, and through its stream API.**
*(§11.2.1, §12.2)*
`vui` is a declarative, component-based render library, pinned to **v1.3.0** by
git tag rather than tracked on MELPA. It is a dependency of the frontend only;
no layer below `ui/` may require it.

Two halves, and the second is the load-bearing one. Choosing vui is an
ergonomics decision — components compose, state is local, and the alternative is
hand-rolled marker arithmetic. Choosing its **stream** API over its tree is a
correctness decision: the tree path erases and rebuilds the buffer on every
render, which is O(transcript) per token and is what made the pre-reset frontend
unusable. §11.2.1 has the measurements and the three rules that keep the property.

Pinned because the pre-reset bridge accumulated `fboundp` cascades against a
moving API, and 1.3.0 itself moved button activation from `widget.el` to
`button.el` underneath the old test helpers. A render layer that shifts beneath
the bridge is how that code rotted; bump deliberately.

The experimental `vui-incremental-render` flag stays **off**. It patches changed
segments of a flat content container, which is the same problem the stream API
solves outright and with no restriction on nesting.
*Revisit when:* vui's commit phase diffs rather than rebuilds, at which point the
tree path becomes viable and the stream becomes an optimization rather than a
requirement.

**D23. A session's tools are a selection, resolved per request.** *(§6.6, §4.1)*
*Resolves Q2.* `:tools` takes a list or a function of the session, and
`benedict-session-tool-list` resolves it at request time. That is the entire
mechanism. A selection function is called with its session, and the live view is
`(lambda (_session) (benedict-tool-list))` rather than a keyword of its own.

The resolved objects in the final request are borrowed read-only for that
request.  Duplicate ids are normalized first-wins, and tool calls resolve
against those offered objects rather than consulting the mutable global
registry.  A request filter may replace the model or tools for one request;
setting the session model schedules the next request.  Explicit nil tool values
remain unresolved, while omitted constructor keywords retain standalone global
lookup.  The kernel validates the final request types before dispatch.

Snapshot semantics lost because a tool the agent writes mid-run was callable but
never advertised, so §10.1 completed only for an agent that remembered its own
registration — a property nothing should be built on.

Two drafted additions lost, and both for the same reason: they were vocabulary
over something the two accepted forms already said. The symbol `all` was
the live-view lambda with a keyword around it. `benedict-session-add-tool` and
`-remove-tool` were union and difference, which a function selection expresses
directly — and they carried composition rules that would have had to be invented
rather than derived, since nothing decides on its own whether an addition
overrides a selection entry of the same id or where it sits in the order. A
session-scoped tool needs neither: a selection may contain a `benedict-tool`
that was never registered.

Note for anyone revisiting this: an earlier draft argued for the pair on the
grounds that a constrained session should not be able to widen itself. That
argument does not belong here. The kernel has no notion of a constrained
session, and capability containment is an extension's concern (§9.7) — the
redundancy is the whole reason.

The kernel picks no default selection: which one suits a session is the
constructor's decision, and the kernel has no notion of an interactive session
to default for. The cost of a live view is a provider cache invalidated from the
tools block onward whenever the selection changes, which is why the alternative
was worth writing down rather than dismissing.

**D24. `benedict-session-note` is the public entry-emitting function.** *(§4.1,
§10.3)* *Resolves Q1.* It appends and announces, so an entry written through it
reaches the store and the renderer; `benedict-session-append` is a tree
operation and fires nothing.

Notes only. An extension has business creating a note — §9.3 offers them for
state that outlives a restart, §10.3 for recording forms that changed the
running image — and no business minting a `user` or `assistant` entry. A
transcript in which those can appear from anywhere is not a record of a
conversation, and the generalized "emit any entry" function was rejected for
that reason rather than for being harder to write.

A note appended mid-turn lands where head is, which is the assistant entry that
made the call — so it falls between a tool call and its result. Harmless on the
wire, since lowering drops it (§7.8.9), but the tree and the renderer both see
it, and a renderer that assumes a call is followed by its result is wrong. That
is a rendering constraint, not a reason to buffer the note to a turn boundary:
the timestamp of "when the image changed" is worth more than tidiness.

**D25. Extension discovery and loading are not the kernel's.** *(§9.4, §9.7)*
Benedict loads nothing on its own and has no discovery mechanism. `load-path`,
`require`, and the user's init are the mechanism; a scanned directory, a trust
file, and an explicit file list are a package loader, and Emacs already has one.

The directory loader, project-scoped extensions, and skills are ordinary
packages the user opts into by name (§9.7), and the audit that decided this
found the kernel already sufficient for all three once D23 and D24 landed. The
skills case is the load-bearing one: `system-prompt` reaches the wire through
`benedict-request-filter-functions`, so a package rewrites it per request and
the kernel never learns what a skill is — leaving eager-vs-discovered and
`.agents/` vs `.claude/` to the package rather than to this document.

No session-creation hook accompanies this, deliberately. Two of those three
packages want a moment when a session is born, and it already exists in the
function that constructs one, which lives in the user's config. A hook would be
unordered, invisible at the call site, and would hand the kernel a session
lifecycle it does not otherwise have.
*Revisit when:* a package demonstrably cannot be written against the published
surface — that is the signal the surface is short something, and it should be
answered by publishing that thing, not by moving the package into core.

**D26. The tool concept survives, on normal form rather than on structure.**
*(§6.0, §6.4)*
Tools are kept in a medium where every tool is a function and `eval-elisp` can
call any function. The usual justification — structured and inspectable versus
opaque — is false in Lisp, where an s-expression is data and inspection is
trivial. The one that holds is that deciding what an arbitrary form does is
undecidable, so a policy must restrict itself to forms already in normal form:
named head, literal arguments, nothing left to evaluate. That restriction is
what a tool is, which makes the concept derived rather than invented.

Recorded because the question recurs and the wrong answer is available and
plausible. Two things follow that are easy to get backwards: the wire format is
incidental, so nothing here changes if tool calls are ever expressed as
s-expressions; and the tool/`eval-elisp` split is a gradient with writable
middle ground (§6.0), not a binary.

Also recorded honestly: before Phase 6 there is no approval policy, so the
decidability argument buys nothing yet and tools earn their keep on promotion —
the designation that a function is meant to be reached for agentically — alone.
*Revisit when:* Phase 6 ships and the middle-ground filter is writable. If it
turns out nobody wants it, the gradient claim was wrong even though the
normal-form argument was right.

**D27. Request identity is captured at dispatch, after filtering.** *(§4.1,
§4.2, §6.6, §7.8.3)*

Each outstanding run, request, and tool operation has private identity made from
the run object, a monotonically fresh generation, and (for tool work) its
operation token.  The kernel applies request filters first, validates the final
canonical plist, then captures the final model origin and normalized offered
tools before invoking the provider.  The captured scalar origin and borrowed
tool objects define that operation even if the session model or registries later
change; the next request resolves current selections again.

Tool calls resolve only against the captured offered tools.  An explicitly
supplied `:tool nil` remains unresolved; omitted `:tool` retains standalone
global lookup for callers of the public constructor.  Duplicate offered ids are
first-wins.  A stale or consumed callback is a no-op, so a late completion
cannot advance a replacement run or mutate another operation.  This is call
identity and provenance, not an isolation boundary around in-image Elisp.

*Revisit when:* a provider needs an explicit request-id protocol field rather
than the private operation identity; that wire concern belongs to its adapter.

---

## 16. Open Questions

New questions are added here and promoted to §15 when resolved, with the
rationale preserved.

**Q1. What should a frontend do about a run it did not start?** *(§4.4.1, §11.1)*
Phase 5's renderer keys buffers on sessions through a weak table and no-ops for
sessions it has not been attached to, so two coexisting sessions cannot write
into each other's buffers. That covers the case the hooks were scoped for. It
does not answer what should happen when a session with an attached buffer is
driven from somewhere else entirely — a scheduled job, an RPC frontend, another
Emacs frame — and the buffer's user is mid-scroll when entries begin arriving.
Appending is right; moving point is not obviously right. No mechanism is missing,
so this is a policy question, and it is the kind that is cheaper to answer before
a second frontend is driving shared sessions than after.
