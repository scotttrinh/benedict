# SPEC-003: Conversations and agent composition

**Status:** Target for `first-release`, not a description of shipped behavior.
[PLAN-003](PLAN-003--Conversation_and_Composition.md) sequences the changes.
This amends [SPEC-001](SPEC-001--Core_Architecture.md) and
[SPEC-002](SPEC-002--First_Release_Acceptance.md) where they conflict below.
In particular, replace workspace configuration replay, upward kernel autoloads,
R1's recorded-profile requirement and R7's routine estimate display. Keep the
page, concurrency, recovery, approval, project safety and installed release tests.

**A conversation is durable data. An agent is today's configuration of behavior.
A live session brings them together.** Opening yesterday's conversation should
work after removing yesterday's profile from `init.el`.

## 1. The kernel is independently installable

An extension is ordinary code using public Benedict APIs. A distribution is a
choice of code and configuration, possibly just a user's `init.el`. These are
ways of using and shipping software, not types the kernel recognizes. First-party
packages have no privileged registration or startup path.

The kernel owns the transcript, execution lifecycle, tool and provider contracts,
session properties and hooks. It carries optional system instructions, default
nil, but supplies no text. It knows no profile, project, distro or UI names.
Loading the kernel alone must not claim even an autoload for a higher package's
symbol. Owners ship their own autoloads. A user may supply the same names.

Keep `benedict-session-tool-list`: a selection may contain tool objects or IDs,
or be a function of the session evaluated per request. Dispatch against the final
offer for that request, even if the next request changes from planning to editing.
Execution policy still applies. No kernel concept of a mode or profile is needed.

## 2. Store restores a conversation, not an executable image

`benedict-store` owns serialization, history inspection, writable continuation,
live session lookup and writer cleanup. Its session lifecycle must work without
project, distro or chat. Adopt the selected transcript with its original session
ID via `benedict-session-create`; supply current behavior from the caller. Keep
read-only inspection separate from attaching a writer.

- Identity is store directory plus conversation ID, not a project or profile.
  Reopening a live session in one image returns it without reconfiguring it.
  Separate clients can continue independently. Preserve page boundaries, tip
  validation, explicit choice for competing/interrupted histories and publication
  checks. Cancellation must not write. A failed setup must leave no live writer
  or installed hooks behind. Never replay side effects to reconstruct state.
- Preserve messages, results, branches, compaction, operation records and
  extension-owned data. History describes what happened; it does not grant
  permissions. Never restore grants, callbacks, credentials or live processes.
  Recovery still surfaces unknown outcomes before unsafe continuation.
- A model switch is provenance, not a replacement configuration snapshot.
  A distro may suggest the last model. An unavailable historical model, tool,
  profile or extension must not prevent inspection or require configuration
  repair to use another current agent. Validate today's choices before running.
- Read existing page histories without rewriting them. On the selected branch,
  the project package can recover the last legacy `:benedict-workspace` root
  until superseded by a project event. Never instantiate recorded extensions,
  prompts or tool profiles. Unknown metadata remains inert and round-trips.
  Compaction must retain the facts needed to resume the selected branch.

The kernel offers synchronous `benedict-request-execution-guard-functions` with
`(SESSION REQUEST)` after final request validation and preparation, immediately
before provider dispatch; `REQUEST` is borrowed read-only. Return values are
ignored; a signal or invalidation of
the owning run prevents dispatch. Guards do not perform effects. This permits a
store to verify publication after another extension's terminal preparation,
without the kernel depending on persistence or changing terminal-hook ownership.

Retire `benedict-workspace` once its callers migrate. Its single root and tip
filter never represented a group of projects. No new workspace abstraction.

## 3. One first-party project package

`benedict-project` owns root discovery, working directory binding, `AGENTS.md`
and skills. Separate libraries within the package are fine. It can be used
without persistence. A stored conversation can also run without it.

Resolve the requested directory through `project.el`, falling back to the
existing directory. Capture it, not the selected buffer. Record association as
project-owned data. On resume use the selected history's association. If the
root is missing, allow inspection and explicit relocation or detachment; never
silently run in the caller's directory. Record a changed association on that
continuation. Keep tools, processes, optional eval and first-party chat aligned.

Preserve root-to-nested `AGENTS.md` scope, refresh and pre-mutation reconsideration
from R5. Treat files as data, not permissions or executable configuration.
Discover `<root>/.agents/skills/` and `~/.agents/skills/`, preferring the project
on name collisions. Preserve skill resource boundaries. Neither project discovery
nor instruction handling requires a profile registry.

## 4. The first-party distro and its chat

A profile is a name for an ordinary function that configures a session. The
first-party distro may offer completion and show the selected name in chat.
Neither the store nor the kernel requires that name. A user can call a function
directly, compose it with another or skip profiles. Do not introduce a profile
schema, inheritance system or serialized extension registry.

Resolve the current model and directory from explicit choices or current defaults
before configuring the session. Use the same configuration path for fresh and
restored conversations. Configure once before submission, without opening a
buffer or contacting a provider as a side effect. A function can select tools,
set prompt behavior, attach approval policies and other extensions. Keep `coding`
as the first-party default; `coding-with-eval` is explicit. Resuming a formerly
eval-enabled conversation under `coding` must not enable eval.

Chat is the first-party distro's renderer. It may understand projects, skills,
model selection, approvals, recovery, artifacts and profile names directly. Keep
new/resume commands and the live-buffer experience. No requirement to render an
arbitrary session, no generic renderer API, no mandatory widget framework for
other distributions. Other frontends consume documented kernel data and hooks.
Extract shared helpers only for demonstrated reuse.

## 5. Model context and human feedback

The default distro prompt identifies the agent and includes the actual working
directory, model ID, platform and Emacs version. Include a distinct project root
only when useful. Guidance must match enabled capabilities. Users can replace the
entire system prompt, including with nil, without a hidden prefix or suffix.
Project context and native tool schemas are separate from that text.

Use provider-native tool descriptions and schemas in deterministic order. Do not
duplicate schemas in prose. For ordinary turns preserve the previous request's
conversation prefix. Append newly discovered instructions and selected skills at
the point of discovery, not ahead of prior conversation. Explicitly identify scope
changes, superseded rules and removals. Check mutations against **currently
applicable rules actually sent**, not every historical instruction note. Rebuild
active state after compaction or branch selection. Never retain a stale permission
or ignore changed rules to preserve cache hits. Deliberate changes to tools,
model, prompt or compaction may change the prefix. Test serialized inputs, not
provider-specific hit rates.

Keep budget enforcement and `benedict-budget-session-estimate`. No routine
estimate notes in chat or model context. Warn when crossing the actionable
threshold, avoid repeated warnings while above it, and explain blocked requests.
Keep actual provider usage distinct from estimates and available to the user.

## 6. Scope

No multi-project grouping, general directory-switch workflow, subagent scheduler,
new renderer toolkit or automatic replay of old agent configurations. A future
subagent can start another configured session; it needs no profile semantics in
core today. Other first-release requirements remain in force.
