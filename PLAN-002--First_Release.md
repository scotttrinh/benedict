# PLAN-002: Ship the first coding release

**Status:** Release qualification remains open. Phases 0–3 were verified at the
historical checkpoints below; later implementation and offline evidence are tracked
in [PLAN-003](PLAN-003--Conversation_and_Composition.md). [SPEC-002](SPEC-002--First_Release_Acceptance.md)
defines the pass criteria, amended by [SPEC-003](SPEC-003--Conversation_and_Composition.md).
[SPEC-001](SPEC-001--Core_Architecture.md) defines the kernel and extension contracts.

## Current release ledger

At `405140c`, 976/976 offline tests and lint passed on
Nix Emacs 31.1. Installed fake-provider tests exercise the coding workflow,
streamed first reply, legacy branch selection and restart, and selected directory
and local configuration across restart; see PLAN-003 G2 and
`test/benedict-packaging-test.el`. These are offline evidence, not a live or
manual release qualification. Workspace assembly and its artifact are retired;
legacy project roots remain readable, while current configuration supplies behavior.
Quiet budget warnings, current prompts and chronological project/skill context are
covered by PLAN-003 D, F and G1.

Still unverified for release: each artifact on its declared Emacs floor (including
29.1); the clean-candidate artifact qualification and release record required by
phase 8; the separately authorized `nix run .#live` smoke check and installed,
interactive real-provider coding task. DD1/DD2 supervised-use observations remain
separate feedback, not substitutes for these gates. No release acceptance is claimed.

## Historical handoff: phase 4 installed chat

Work on `first-release` in `../.workspaces/first-release` relative to `main`.
Leave the separate `main` and `daily-driver` changes alone. Phase 2 ended at
`8b45d73`. The page contract in SPEC-001 §§5.4, 5.5 and 9.3.1, SPEC-002 R4
and phase 3 below is approved. Pages follow conversational continuations,
not writer lifetimes. A fork starts a successor page even in the same Emacs.
Phase 7 will publish a summary and its branch choice in one header so a crash
cannot strand the user at a rewind. Ordinary turns share a page.

Phase 3 uses pages only. Reopening a live workspace reuses its session and
buffer. For competing or interrupted histories, inspect or compare the tips
before continuing. Cancel leaves the store unchanged.

Phase 4 still needs to fix the installed chat's missing live reply. Emacs 29.1
package floors and both separately authorized live checks remain unverified.

## Candidate baseline

The initial implementation baseline was the clean `first-release` tree at `4e1a08f`.
`9825fb1` put the release documents on top of `663509f`. `418ebc3` integrated the
previously staged `daily-driver` skill fix and its review corrections: the loaded
instruction text and its literal-byte identity come from one snapshot, property-free
decoding is covered, and resource reads retain normal Emacs file decoding. No sibling
worktree changes are needed.

At `4e1a08f`, `flake.lock` and `flake.nix` provide Emacs 31.1, `vui` 1.3.0, and the
two Markdown Tree-sitter grammars. The manifest declares Emacs 31.1 for UI and distro
and `vui` 1.3.0 for UI. The UI uses built-in `markdown-ts-mode`, with no
`markdown-mode` package dependency. Outside Nix, grammar
installation is explicit; without both grammars, chat stays readable as plain text
with no download. A fence label never invokes a native major mode (SPEC-001 §12.2).
Nix supplies the dependencies for tests and lint without an Eask or package-archive
bootstrap. At this baseline the favorites completion test no longer included the
registered Vercel catalog, but malformed Vercel rows still needed coverage. Phase 1
addressed that separately, as recorded below.

On clean `4e1a08f`, using the Nix-pinned Emacs 31.1:

| Check | Result |
|---|---|
| `nix run --offline .#test` | Exit 0; 638/638 expected, no unexpected results. |
| `nix run --offline .#lint` | Exit 0; checkdoc and package-lint passed. |

`--offline` prevents Nix from fetching during these runs; it is not an ERT network
sandbox. The green suite includes a standalone kernel tarball install and separate
staged-artifact loads, including a Markdown render, in `test/benedict-packaging-test.el`.
It does not establish the clean `package.el` distro/provider controls or the installed
coding workflow. The declared Emacs 29.1 floor for the kernel, headless frontend,
providers, and other packages is unverified. `nix run .#live` and the installed live
coding run were not performed;
both require explicit separate permission and may incur provider charges. Phase 0 was
verified later, as recorded below.

### Historical review at `663509f`

The December 4, 2026 review compared `main` at `ffebb4c` with the committed
`daily-driver` tree at `663509f`. `git rev-list --left-right --count ffebb4c...663509f`
returned `0 38`. That tree already had guarded file tools, process jobs and artifacts,
project workspaces, approval presenters, skills, and model selection. Only
`core/benedict.el` and `core/benedict-session.el` changed under `core/` between those
commits. Do not rebuild those extensions on `main`.

These observations are historical, not release evidence. The individual probes were
not repeated on `4e1a08f`:

| Probe at `663509f` | Observed result |
|---|---|
| Fresh distro, then project chat with an explicitly registered fake model | No provider registered by the distro alone. After submit, the session had the reply but the chat buffer did not. Eval was offered without an execution context. The default system prompt was nil. |
| Delayed tool dispatch followed by a signaling hook | The error escaped the callback. The session remained in `tool-wait` without `last-error`. |
| Open and resume the same session, then append one note from each | Both writers assigned the same entry ID. Only the first note appeared on reload. |
| Direct ERT on Emacs 31.1 | 632 of 633 results were as expected. `benedict-models-completion-orders-available-favorites-first` failed on a `scaledown/toolcall` catalog row with `max-tokens=0`. With a cold cache and a mock transport, the same test attempted three catalog requests. |
| Prior Milestone A checkpoint | The fake provider requested a real write and a second Emacs resumed the session. The driver started the test processes itself. Its recorded 622 tests and successful lint apply to that checkpoint, not this candidate. |

The pinned Nix suite was not verified in that review. Its offline build scheduled
1,405 uncached derivations and was stopped before ERT. The staged changes to
`SPEC-001--Core_Architecture.md`, `ext/benedict-skills.el`, and
`test/benedict-skills-test.el` were outside `663509f`; see `418ebc3` for the integrated
version.

## Work sequence

The sequence below is the historical plan, not a current API or completion ledger;
PLAN-003 records the replacement of workspace assembly, saved profiles and routine
estimate display. Paths and caller sketches below refer to the candidate at that time.
Keep each change with its regression test. Run
the focused tests with `nix run .#test -- FILE...` before moving on. Do not add a
skipped acceptance suite while its implementation is pending. Expand the
installed-workflow test as each step starts passing.

### 0. Identify the exact release input

- Record the exact clean input SHA, Emacs version, and package manifest. Compare any
  further changes with the `4e1a08f` baseline. Recheck the historical failures before
  relying on them as current evidence. Do not depend on a sibling worktree's
  uncommitted files.
- Keep the numbered documents with the implementation. Preserve the detailed approval
  contract in SPEC-001 §11.4 alongside the local preview rule.
- Use `scripts/build-packages.el` and the fresh-process helpers in
  `test/benedict-packaging-test.el`. Give each child Emacs a temporary package
  directory, project, store, and XDG directories. Supply `vui` offline; provision the
  grammars offline for the highlighting check. Install the Benedict tarballs with
  `package.el`; no checkout directories on the child's `load-path`.
- Recheck the standalone kernel control: the installed artifact works without UI or
  transport. In a separate clean image, load the installed distro and check that no
  provider is registered. Then explicitly load the separately installed `benedict-fake`
  package, whose load registers `fake`. Record `locate-library` paths to distinguish
  installed files from checkout files. Staged-artifact loads do not substitute for this
  install check.

**Exit:** The installed controls pass from a clean candidate. Record the exact input SHA
for subsequent phases. Neither a green source suite nor the preparatory commits alone
close this phase.

**Verified input:** Clean `d560cc27580adc8f43dbb8b5ecabc7a982f8df24`, Nix Emacs 31.1;
`packages/benedict-packages.el` SHA-256
`b78677c3ee18592e4b9923e5cfe0be43ecfe1141e7f23581a6e59dfbc81b606f`.
`nix run --offline .#test -- test/benedict-packaging-test.el` passed 4/4, exit 0;
`nix run --offline .#lint` passed, exit 0. The tests print installed library paths and
check a second Emacs can resume the stored chat. The initial live chat still fails to
show the reply; phase 4 must test and fix that separately.

### 1. Isolate the catalog and fix model selection (R2)

- Keep `test/benedict-models-test.el` on fixture catalogs, not the global Vercel
  catalog. Extend the isolation at `4e1a08f`: start with a cold cache and fail the
  test if it tries to open the real transport. HTTP tests can use explicit fixture
  transports.
- Add one unusable model beside a valid favorite in the same Vercel response. Normalize
  unknown optional metadata if the provider defines it as unknown; otherwise omit the
  bad row with a useful diagnostic. Keep valid models selectable. Test empty and failed
  responses independently of a populated user cache.
- Cover no registered provider, missing key, and an idle model switch through the
  selection path. Name the package or credential setting that the user needs. Do not
  fetch a credential to enumerate models.

**Exit:** Run `test/benedict-models-test.el` and
`test/benedict-provider-vercel-test.el`. A bad row does not hide the favorite. The
favorites test makes zero unmocked catalog calls. The switched model and its origin
agree on the following turn.

**Verified input:** Clean `05aa0c3`, Nix Emacs 31.1. The focused command
`nix run --offline .#test -- test/benedict-models-test.el test/benedict-provider-vercel-test.el`
passed 42/42, exit 0. The same suites passed with runtime network access denied.
`nix run --offline .#test -- test/benedict-packaging-test.el test/benedict-boundaries-test.el`
passed 8/8, and `nix run --offline .#lint` passed; both exited 0. Tests cover a bad
row alongside a favorite, isolated cold and stale caches, missing provider and key,
and a switch followed by resume and a matching request origin in a second Emacs.
Retry display and cancellation remain part of phase 4.

### 2. Contain errors after asynchronous dispatch resumes (R3)

- In `test/benedict-core-dispatch-test.el`, submit a fake tool call. Have one session
  hook retain `NEXT`. After the reducer yields, resume `NEXT` into a second hook that
  signals. Use `benedict-test-with-manual-defer` rather than a sleep.
- Route that condition to the owning run's existing failure cleanup in
  `core/benedict-core.el` and `core/benedict-session.el`. Keep the dispatch hook calling
  convention. Check run identity and generation so an old callback cannot fail a new
  run.
- Count terminal notifications and tool invocations. Try the same continuation twice,
  and again after abort and replacement. Submit a fresh user message after the failure.

**Exit:** Run `test/benedict-core-dispatch-test.el` and
`test/benedict-core-abort-test.el`. The owned failure records one condition and one run
end, executes no tool, and returns to idle. A stale callback changes nothing. The next
run completes.

**Verified input:** Clean `8b45d73`, Nix Emacs 31.1. The focused command
`nix run --offline .#test -- test/benedict-core-dispatch-test.el test/benedict-core-abort-test.el`
passed 46/46, exit 0. The additional boundary, core, provider, fake-provider, and
approval suites passed 95/95, exit 0. All seven suites passed with runtime network
access denied; `nix run --offline .#lint` passed, exit 0. The tests cover synchronous
and resumed failure, duplicate continuations, replacement runs, and a fresh submission.

### 3. Continue a conversation on independent pages (R4)

#### Caller sketch

```elisp
(benedict-workspace-resume id :directory dir)
(benedict-store-snapshot id :directory dir)
(benedict-store-load id :directory dir :tip tip)
(benedict-workspace-resume id :directory dir :tip tip)
(benedict-workspace-close workspace)
```

The first call returns the live workspace or resumes one clean tip. On
`benedict-workspace-choice-required`, chat can refresh the snapshot, load two
transcripts for comparison and pass the chosen tip back. Cancel writes nothing.
Headless callers can handle the same condition without a minibuffer.

`ext/benedict-store.el` owns snapshot discovery and validation. A snapshot
contains immutable tips and diagnostics. A tip carries store identity, session
ID, opaque cursor, head, display metadata and recovery reasons. Load is read-only.
Load without a tip requires one unambiguous history.
`benedict-store-open` creates only. `benedict-store-continue TIP` returns a new
store and its matching transcript together, never a writer for a separately
loaded tree. Both paths supply the reserved namespace to core before any note.
`ext/benedict-workspace.el` owns the live registry and assembly. The distro
forwards the selection. `ui/benedict-chat.el` owns buffers and comparison.

#### Synthesis decision

The independent review and design pass picked candidate 4, immutable numbered
records with explicit operation tracking. Use candidate 1's core namespace
and dependency walk, candidate 2's distinction between publication and caller
acknowledgment, and candidate 3's intent-before-effect rule. Use existing call
records where possible. Extra files cost directory scans but avoid a mutable
byte-offset manifest and copying the entire transcript on each append.

A local Emacs 31.1 probe linked a temporary file with `add-name-to-file` and
nil overwrite. Repeating it signaled `file-already-exists`. Neither `fsync` nor
`file-sync` was bound as a function. This checks collision behavior only.
The approved scope covers local process-crash recovery, not a power-loss
guarantee.

#### Implementation commits

Run these in order. Each commit starts with a failing public behavior test and
includes its callers, docstrings and regression tests. Done means the stated
outcome passes with the focused suites and `nix run .#lint`.

1. **Round-trip a new conversation through immutable records.** Create, append,
   fork onto a successor page, close, strictly reload and continue a single sealed tip. Migrate store
   callers and close simulated restarts in this commit. Exercise generated and supplied collisions,
   namespace parsing, permissions, embedded symbol newlines, bad links and gaps.
   Update the installed artifact fixture to check actual storage under XDG.
2. **Continue two snapshots independently.** Use two batch Emacsen with explicit
   ready and release signals. Fork at identical counters, advance the source,
   move only the head and race a seal. Check the exact union of IDs, parent paths
   and selected heads. Kill before and after linking and before acknowledgment.
   Verify staging stays invisible and uncertain writers cannot append again.
3. **Reuse and close a live workspace.** Exercise directory aliases, equal IDs
   in distinct stores, failed construction, busy close, double close and buffer
   death. Check direct and distro resume.
4. **Recover without repeating effects.** Interrupt calls, approvals and jobs at
   dispatch and completion. Check blocked dispatch on persistence failure, unknown
   status, zero retries and no restored grants. Verify headless choice and repair.
5. **Choose a continuation in chat.** Test silent clean resume, same-buffer reuse,
   refresh, read-only comparison, cancel, explicit choice and preserved siblings.
   Exercise installed restart as well as source tests. Leave live rendering to phase 4.

**Exit:** Run the message, store, store-session, extension-contract, workspace,
recovery and chat suites, then `nix run .#test` and `nix run .#lint`. Record
versions, results and remaining filesystem limits. Do not infer Emacs 29.1
support from the Nix run.

**Verified:** On Nix Emacs 31.1, `nix run .#test` passed 736/736 and
`nix run .#lint` exited 0 on the final phase 3 code. Coverage includes concurrent
writers, process death around publication, installed restart, and scrolling the
chooser from a real terminal minibuffer. Only local filesystems supporting
atomic no-replace hard links are in scope. Network and synced stores and
power-loss durability remain unsupported.

**Deferred:** A lossless defragmenter may export a sealed linear chain as a
verified optional replay cache keyed by original cursors. Compare every ID,
parent, head move and branch before use. Fall back to originals on mismatch.
Never replace or delete sources. Physical reclamation needs a separate design.
Phase 7 summary branches cannot substitute for this helper.

### 4. Assemble the documented project chat (R1, R2)

- Use `benedict-chat-new-project-session` and `benedict-chat-resume-project-session` as
  the UI entry points. Have opening the UI subscribe its renderer idempotently. Keep
  package load free of UI subscriptions for headless consumers.
- Complete the shared create/resume assembly in `distro/benedict-distro.el`. Capture an
  eval context at the workspace root when the selected tool profile offers eval. Supply
  the small default prompt on create without overwriting an explicit user prompt or a
  restored one. Install the HTTP retry classifier in the gateway setup, not in the
  reducer.
- In the installed test from phase 0, submit through the mounted chat. Assert on buffer
  text during and after streaming, not just `benedict-session-path`. Exercise approved
  eval on create and resume. In a second session, use a local profile without eval and
  inspect the outgoing request's tool list. Simulate a 429 followed by success, a 401
  with no retry, and cancellation while a retry is pending.

**Exit:** Run `test/benedict-chat-test.el`, `test/benedict-eval-session-test.el`,
`test/benedict-retry-test.el`, and `test/benedict-packaging-test.el`. The installed user
path shows the reply without a redraw, executes only the offered tools, and reports
retry state without developer setup.

### 4b. Make the installed chat useful for everyday coding (R1)

Keep this follow-up separate from phase 4 assembly. Use first-party packages and
public session interfaces; no new kernel hooks or personal init file.

- In `distro/benedict-distro.el`, extend the short default prompt with R1's coding
  workflow. Check the actual first request, an explicit replacement, explicit nil and
  resume. Test intent rather than freezing exact wording. Keep job handling and
  stale-edit recovery in tool descriptions.
- Register a named `coding` profile with an explicit tool list. Use it by default in
  both the distro constructor and interactive project chat. Move phase 4's positive
  eval cases to an explicitly selected eval-enabled profile. Register an unrelated
  fixture tool and inspect requests from both sessions before and after restart:
  neither the extra tool nor eval leaks into `coding`. Preserve saved profile choices.
- In `ui/benedict-chat.el`, drive a delayed provider, pending approval, running job,
  failed job and stopped run. Assert on visible project, model, state and safe tool
  summaries. Expand a long failure to inspect output and exit status without another
  process launch. Keep private preview details out of summaries (R6).
- Exercise keyboard navigation from a streamed `path:line` after completion and
  redraw. Resolve against the captured project, not the chat buffer's directory.
  Reject remote names before file access; test missing files, `..` escapes and an
  outside-root symlink. Rendering alone must not visit anything.

**Exit:** Run `test/benedict-chat-test.el`, `test/benedict-workspace-test.el` and
`test/benedict-packaging-test.el`. From the installed default chat, follow a reference,
inspect a failed command and start another session without developer setup.

### 5. Deliver nested rules before file mutation (R5)

- Use `ext/benedict-project.el` for canonical path resolution and instruction
  identities. Connect structured reads, searches, writes, and edits to it through
  first-party packages. Scope a directory search to its requested directory; do not load
  the rules of every matching sibling. Do not read outside-root instructions during
  discovery.
- Compare the rules applicable to the final target with the rules sent on the request
  that produced the tool call. When they differ, refresh context and return a structured
  result asking the model to reconsider the mutation on its next turn. Do not write and
  then announce the new rules. Recheck identity when an approval returns after a delay.
- Test a root, a nested directory, and a sibling with different instructions. Let the
  **model's tools**, not the test, select the scope. Inspect the next provider request.
  Cover a direct write with no prior read, two target scopes in one response, an
  instruction changed during approval, and an outside-root symlink.

**Exit:** Run `test/benedict-project-context-test.el` and `test/benedict-files-test.el`.
The first stale-scope write leaves disk unchanged. The reconsidered edit succeeds under
the right rules. Existing dirty-buffer, stale-identity, and ambiguous-anchor checks
still reject unsafe edits.

### 6. Show exactly what approval authorizes (R6)

- In `ext/benedict-approvals.el`, build the review from the private invocation held by
  the terminal dispatch gate. Add on-demand inspection for the trusted presenter, keyed
  to the pending request. Keep raw content out of the public request record and audit;
  invalidate inspection on decision, detach, abort, and close.
- In `ui/benedict-chat.el`, show the effective tool and canonical target. Show the
  proposed edit against the checked file version, process working directory and
  arguments or shell text, or the Elisp form. Identify the scope of a session grant. Let
  the user open long details before deciding. Do not treat a preview as approval.
- Route a harmless-looking call to a different final action in a test. Inspect the
  preview, deny it, and check disk and process state. Then approve a fresh call once. In
  separate cases, retarget a link, change the file bytes, and dirty a visiting buffer
  after preview. Confirm that none of the old approvals writes anything. Put a unique
  marker in the private arguments and assert it is absent from approval records and
  diagnostics, not from the original model tool call.

**Exit:** Run `test/benedict-approvals-test.el`, `test/benedict-chat-test.el`, and
`test/benedict-headless-test.el`. The displayed action matches what executes. Denied and
stale requests have no side effects. Headless operation with no decision terminates with
a denial.

### 7. Bound tool loops and add manual compaction (R7)

1. Ship the budget first. Count consecutive tool-bearing turns. Reset the counter when
   new user input enters the conversation, including queued steering, but not on a tool
   result or automatic retry. Give the distro a finite default and explain how to
   continue. Estimate the final request size including prompt, tool schemas, and
   retained entries. Reserve output room. Use SPEC-001's 70% soft threshold as the
   starting warning; document the hard threshold, output reserve, fallback for unknown
   windows, and local overrides. Test with small injected limits, not a large paid
   request.
2. Enforce the hard context check at request preparation. A turn-boundary veto alone
   cannot protect the first request or a queued steering message. Do not issue an
   automatic retry for a local budget stop. Display the estimate and the next action in
   chat; expose the reason to headless callers.

**DD1 — start supervised use, before compaction.** Reuse the phase 8 fixture and
installed fake-provider harness. From ordinary chat, investigate the failing test,
deny a proposal, steer the correction, approve the new diff and verify the passing
exit and visible file contents. Check a dirty buffer stays untouched, abort a pending
operation, then start fresh. Prove the loop limit and oversized first request make no
extra provider calls. Until compaction lands, offer a fresh session at the limit.

Once those checks pass, try small reviewed tasks in a disposable worktree with
explicit permission for billable calls. Record the SHA, model, task, where the user
had to intervene and any workaround, without private content. This is a feedback
checkpoint, not release qualification or a live dependency of ERT.

**Optional usage observer (not a gate).** In a first-party extension, display reported
input/output counts for the last request and session. Test missing usage and redraws:
mark incomplete totals partial and never count a response twice. Keep estimates separate.

### 7b. Continue long sessions (R7)

1. Implement `benedict-compact` as a first-party extension. Start with an explicit
   command in an idle session. Select a prefix without splitting a tool call from its
   results. Prepare the summary with bounded input and no tools. Check the original head
   and cursor before publishing the summary header. Kill before and after the
   link and verify either the original or complete summary, never a bare rewind. On failure, cancellation, or a changed head,
   discard the pending summary, not history. Reconstruct the suffix and active
   instructions on the next request and after restart.
2. Start from `benedict-extension-contract-compaction-preserves-suffix-and-branches`.
   Add tests of the **installed policy**: hit the limit on a tool loop, attempt an
   oversized first request, switch to a smaller model, abort compaction, compact
   successfully, reload, and inspect the fake provider's next request. Use a fixture
   summary and verify the IDs and contents of the old branch.

**Exit:** Run `test/benedict-extension-contract-test.el` and the **new**
`test/benedict-compact-test.el`. A stopped loop makes no extra request. The summarized
conversation fits, preserves instruction and tool history as specified, and can continue
after restart. No budget or summary policy lives in `core/`.

**DD2 — assess primary daily use.** Repeat DD1 across two projects with different
profiles. Check tools, instructions and approvals stay local. Switch models, recover
from a provider failure and a stale edit, compact, restart and continue the intended
history. Record any reason to switch clients. DD1 and DD2 guide development; neither
replaces the clean-candidate proofs below.

### 8. Run the installed coding task and qualify the artifacts (R1–R8)

- Give a disposable fixture project a nested `AGENTS.md`, a buggy source file, and a
  small executable test with a known nonzero exit before the edit. Script the fake
  provider to use `search`, `read-file`, `edit-file`, `process-start`, and
  `process-wait`. Drive the ordinary chat approval controls. Deny one proposed action,
  then approve a corrected one. Observe the diff, actual bytes on disk, both exit
  statuses, and the reply in the buffer. The script must not patch the file or launch
  the commands directly.
- Interrupt a pending operation. Confirm that late callbacks do not write or launch
  anything. Close the workspace and continue in a second clean Emacs using the same package
  artifacts and store. Assert that the earlier calls were not replayed. Keep this test
  offline and unconditional under `nix run .#test`; do not launch Nix recursively from
  ERT.
- Write the root README against this exact workflow. Document the artifact install order
  or package archive, supported Emacs versions, `vui` 1.3.0, system `curl`,
  `AI_GATEWAY_API_KEY`, the separate provider package, start/resume commands, and a local
  restricted-profile example.
  Explain that Markdown highlighting uses the two Nix-supplied grammars, that users
  outside Nix can install them with `M-x markdown-ts-mode-install-parsers`, and that
  chat otherwise shows plain text. Link the [extension guide](docs/extending-benedict.org)
  rather than copying its API reference. Label `scripts/dev-init.el` as a developer
  launcher, not the install recipe.
- From a clean candidate run `nix run .#test` and `nix run .#lint`. Build the tarballs
  with
  `emacs -Q --batch -L packages -l scripts/build-packages.el -f benedict-package-build-all dist`.
  Exercise the documented chat and distro install on the pinned Emacs 31.1, including
  highlighted Markdown with the grammars and readable plain text without them.
  Verify every released artifact on its declared Emacs floor, including all packages
  claiming Emacs 29.1. If a floor cannot be verified, resolve the support claim before
  publishing.
- Get explicit permission for each paid provider check. Run `nix run .#live` as the
  wire smoke check in a disposable project. Separately follow the README in an
  interactive Emacs with a real gateway model and a disposable project: reproduce the
  failing-test edit, inspect the approval, run the test, and continue after restart. Do
  not substitute the arithmetic smoke result for the coding task.

**Exit:** Record the SHA, package versions and checksums, Emacs versions, commands and
exit codes, selected model, and observed workflow outcomes. Keep only sanitized
evidence. Mark any unrun gate as unverified. The candidate is ready to publish only when
all eight requirements pass on its artifacts. Choosing the release version, tagging, and
publishing are separate maintainer actions.
