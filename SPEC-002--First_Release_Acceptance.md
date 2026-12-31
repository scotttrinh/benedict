# SPEC-002: First release acceptance

**Status:** Proposed. These are release requirements, not a report of passing tests.

[SPEC-001](SPEC-001--Core_Architecture.md) defines the architecture. This spec selects
what the first release must deliver. [SPEC-003](SPEC-003--Conversation_and_Composition.md)
supersedes conflicting conversation, composition and packaging requirements.
[PLAN-002](PLAN-002--First_Release.md) records the candidate and release evidence.

## The job Benedict must do

From a project buffer, ask Benedict to fix a failing test. Watch it find the relevant
instructions, inspect the file, and propose an edit. Review the change before anything
is written. See the test command, its working directory, its output, and its exit
status. Stop the agent if necessary. Restart Emacs tomorrow and continue the same
conversation without losing an entry or repeating an edit.

The supported starting point is a clean Emacs 31.1 or later with the released
`benedict-distro` and separate `benedict-vercel` packages and their declared
dependencies, including `vui` 1.3.0 or later for the UI. The user supplies a Vercel
AI Gateway API key. Benedict replaces the coding client and its model picker. It uses
the gateway as a service; it does not run a proxy for other clients. The separate
`benedict-fake` provider exercises the same workflow offline.

## What belongs where

| Owner | Release responsibility |
|---|---|
| `core/` | Own the transcript tree, run state, steering, abort, provider and tool contracts, and hooks. A suspended extension cannot leave a run stuck after its continuation fails. The kernel still installs alone. |
| First-party packages | Own transport, auth, provider catalogs, persistence, project context, coding tools, approvals, budgets, and chat. The distro composes them when a project session opens or resumes. Requiring a package does not start a conversation. |
| User's Emacs configuration | Choose model favorites, tool profiles, approval policy, budget settings, prompts, skills, and keybindings. A named profile and session-local hooks must suffice. No required personal preset, new settings format, or kernel patch. |

The only planned kernel repair is error handling in the existing tool-dispatch chain. A
proposal for another hook needs an executable example that cannot use the public
contracts. A convenient place to put a default is not evidence of a missing hook.

## Acceptance requirements

### R1. Start and resume through the installed UI

`M-x benedict-chat-new-project-session` opens a project session. The chat shows the user
entry, streamed assistant text, tool results, and a terminal state without a manual
redraw. `M-x benedict-chat-resume-project-session` restores the same working interface.
Neither command depends on `scripts/dev-init.el`, test setup, or a source-tree load
path. Without the optional Markdown grammars, chat displays plain text and does not
try to install them. With highlighting enabled, untrusted fence labels never invoke
native Emacs major modes (SPEC-001 §12.2).

The distro's replaceable default prompt identifies the agent and its working directory,
model, platform and Emacs version (SPEC-001 §10.4). Its coding guidance asks the agent
to inspect relevant code and rules, preserve user edits, use available tools, verify
changes and report what remains unverified. It must not claim unavailable capabilities.
Tool descriptions explain operations; tools and approval gates enforce restrictions.
An explicit prompt (including nil) replaces the default without hidden text. On resume
the caller supplies the current prompt; historical prompt choices are not replayed.

New project chats default to a named `coding` profile: scoped reads and search,
guarded file changes, process jobs and output inspection, and introspection. Loading
another package cannot silently add tools. `eval-elisp` requires an explicitly chosen
eval-enabled profile; approved eval uses the captured project root on create and
resume. Resume uses the current configuration, not a recorded profile; an
old eval-enabled conversation does not enable eval under ordinary coding.
Reloading local config or reopening a buffer does not double-install hooks.

Chat identifies the project and model. The user can tell whether Benedict is waiting
on the provider, awaiting approval, running a tool, or stopped. Show the active tool
and a safe target or job identifier. Keep completed results compact, with access to
failure details, available output and exit status without rerunning the command.
From an assistant reply, a keyboard action visits an existing project-relative
`path:line` at the indicated line. Rendering text never opens a file. Missing, remote
or outside-root targets, including escaping links, remain inert.

### R2. Select a model and recover from a provider failure

The documented setup registers a real provider without adding a provider dependency to
`benedict`. No provider, no usable models, and no credential each produce an actionable
message. One malformed model record cannot hide healthy models. With a failed catalog
fetch, usable cached or built-in choices remain available. An idle model switch is
recorded as provenance; a resume may suggest it while current configuration selects
the model. The next assistant entry records the model actually used (SPEC-003 §2).

A transient HTTP failure uses the installed retry policy, shows that another attempt is
pending, and respects the retry limit. An authentication failure does not retry
automatically. Abort or a model switch cancels a pending retry. No credential appears in
diagnostics or release evidence.

### R3. Finish a failed asynchronous dispatch exactly once

If an extension holds `NEXT` and a later dispatch hook signals after `NEXT` resumes, the
owning run ends with an error. The session records the condition, returns to idle, and
accepts another submission. Duplicate callbacks and callbacks from a stopped or replaced
run have no effect. A tool whose dispatch failed does not run. This is the same
guarantee for a timer or approval callback as for a synchronous hook.

### R4. Resume one conversation without losing concurrent work

A canonical store directory and session ID identify a conversation. Reopening it
in one Emacs returns the live session and chat buffer without reconfiguration.
An independent Emacs can continue from the same published point on a fresh page. After both append
and fork, strict replay of each choice shows its own head and ancestry. Across
both histories every acknowledged entry has one identity and appears exactly
once in the union. Neither writer can overwrite the other's work.

An intentional fork or compaction starts a successor page, not a competing
recovery choice. A crash during compaction leaves either the previous head or
the complete summary, never an intermediate rewind. Preserve concurrent siblings.
Resume a single clean tip without prompting. For competing tips or an interrupted
writer, offer read-only previews, comparison, explicit continuation and cancel.
Headless callers get the same choices as data. Never infer a winner from dates,
merge histories, repeat unanswered calls, restart processes or restore grants.
Show unresolved operations and approvals as unknown. Choosing a history neither
isolates project writes nor rolls them back.

On supported local storage, killing Emacs at any publication step must leave all
acknowledged records recoverable. An interrupted call may have published once.
Never append to damaged data. Refuse ambiguous recovery with a reason and retain
read-only inspection under SPEC-001 §5.4. This covers process failure, not power
loss.

### R5. Apply project instructions to the paths the agent uses

The root `AGENTS.md` applies throughout the captured project. A structured file access
selects applicable ancestor instructions for its canonical path, in root-to-nearest
order. Editor snapshots and agent-initiated file access use the same rules. Discovery
does not add unrelated sibling rules. Previously sent instruction events remain
chronological and apply only within their discovery scope; changing directories does
not supersede or repeat unchanged files. A link outside the root cannot introduce
instructions.

If an edit targets a scope whose currently applicable instruction identities have not
all been sent in the producing request, or whose removed instructions have not been
revoked there, the tool makes no change. It returns enough information for the next
request to include the updates and for the model to propose the edit again. The same
applies when instructions change or when two calls in one response target scopes
whose instructions have not yet been sent. Instructions and skills are
text, not authority to execute a command or grant permission. This contract covers
structured tools; it does not imply that Benedict can interpret every path touched by
arbitrary Elisp or shell code.

### R6. Review the operation that will run

The final dispatch gate checks the operation **after** routing and rewriting. For a
write, the user can inspect the canonical target and the proposed diff. For a process,
the user can inspect the directory and exact argument list or shell text. For eval, the
user can inspect the form and see that it runs with the authority of the current Emacs
image. A compact display may fold long details, but must not conceal truncation or make
the rest unavailable.

SPEC-001 §11.4 keeps raw arguments out of approval records. A trusted local presenter
can inspect the private pending operation while it is awaiting a decision. The request
summary, approval audit, and diagnostic logs remain sanitized. A preview is not another
transcript entry. A session grant states its scope before the user accepts it. Denial,
abort, a stale decision, or a changed target cannot release the operation. If the file
bytes change or a visiting buffer acquires unsaved edits after preview, the old approval
cannot write the file. A new edit needs a fresh review. Headless sessions with no
decision deny rather than wait. Approval is not a sandbox.

### R7. Stop a runaway run and continue a long conversation

The default coding profile has a finite budget for consecutive tool-bearing turns.
Without new user input it stops at the limit and shows the reason. A new user
submission, including queued steering when delivered, starts a fresh tool-turn budget.
Tool results and automatic retries do not. New input never overrides the hard context
limit. Estimates remain available through `benedict-budget-session-estimate`; routine
estimates are not published as chat or model-context notes. An unknown model window
uses a documented fallback. A soft-threshold crossing warns and offers manual compaction;
it does not repeatedly warn while above the threshold and re-arms below it. Warning
state is session-local and resets on resume. A hard pre-dispatch check explains and
prevents a request estimated to exceed the configured
budget, including after steering or a model switch. Estimates are not exact provider
token counts.

Manual compaction creates a summary branch using SPEC-001 §5.6. The old branch stays
navigable. The new request retains the recent suffix, complete tool-call/result pairs,
and reconstructs active project and skill context without duplicating retained notes.
Previously sent, superseded events and opaque conversation or summary text are not
necessarily erased. Resume reconstructs the selected branch's active context. Aborting
or failing to generate a summary leaves the original head usable.
Automatic summary generation at a soft threshold is optional for this release. The user
chooses the thresholds and automation outside core.

Optional first-party usage reporting may show provider-reported input and output
counts for the last request and session. Distinguish them from context estimates;
missing counts are unknown, not zero. Neither pricing nor usage reporting gates release.

### R8. Ship the workflow, not just loadable packages

A new user can follow the root README to install the artifacts, configure one provider,
open a project chat, and resume it. The README explains system `curl`, the supported
Emacs and package versions, what approval grants mean, and how to use a local profile
without modifying Benedict. Show the default `coding` tools, how to opt into eval,
how to inspect a job and follow a source reference, and how to continue after a budget
stop. Document the optional `markdown` and `markdown-inline` grammars:
Nix supplies both; outside Nix, `M-x markdown-ts-mode-install-parsers` is an explicit,
optional step. There is no separate `markdown-mode` package to install.

Qualify the installed UI and distro on Emacs 31.1. Verify every released artifact on
its declared Emacs floor, including packages claiming Emacs 29.1, which the Nix suite
does not exercise. The kernel must load without the distro, UI, or transport. Resolve
any unverified version claim before publishing.

The release requires both proofs below on the same candidate:

1. **Offline:** A fresh `emacs -Q` installs the tarballs through `package.el`,
   uses no checkout load paths, and explicitly loads the scripted provider. Through
   the ordinary chat and tool paths, it changes a failing fixture to passing,
   handles denial and interruption, and resumes in a second Emacs. The file bytes, exit
   statuses, visible reply, and reloaded history are evidence. Test setup may script
   replies and user decisions. It may not perform the edit, start the test process on
   the model's behalf, or install hooks the public startup path omits. ERT never needs
   network access or credentials.
2. **Live:** A person repeats the coding task from the installed UI with the documented
   gateway setup in a disposable project. The release record identifies the candidate,
   Emacs version, provider/model, approved change, test result, and restart outcome. The
   run is separate from ERT and requires explicit permission for potentially billable
   calls. The `nix run .#live` arithmetic smoke check is also separately authorized
   from offline work and does not meet this requirement by itself.

## Outside this release

A standalone AI gateway, another provider or wire protocol, subscription OAuth, subagent
orchestration, a prompt marketplace, and real-time collaboration on one shared head are not release
gates. Neither are automatic compaction, OS-level confinement, or undoing project
changes by rewinding chat. They require separate proposals if a concrete workflow needs
them.
