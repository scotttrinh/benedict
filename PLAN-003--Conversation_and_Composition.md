# PLAN-003: Restore conversations under current configuration

**Status:** Phase A verified at `28dfcdb`; B1 fixture verified at `f766aae`.
B2 was verified at `1839331` with 849/849 offline tests and lint passing.
C1 association work is in progress; the remaining C work and phases D–G remain open.
Branch `first-release`, baseline `8906795`.
[SPEC-003](SPEC-003--Conversation_and_Composition.md) controls this refactor.
[PLAN-002](PLAN-002--First_Release.md) remains the release ledger: its unfinished
installed-chat, compatibility and live checks are not closed by this plan.

Each phase has its own acceptance check. A–D can start independently. E joins
B–D; F depends on C; G integrates all phases. Keep the existing launch path
working until its replacement takes over. No parallel compatibility framework.
For each phase add the failing case first, run affected ERT suites with
`nix run .#test -- test/<suite>.el`, then run `nix run .#test` and
`nix run .#lint` before handoff. Record actual results and remaining blockers.
Use fake providers and manual defer, never credentials or timing in ERT.

## A. Kernel-only installation — SPEC-003 §1

- Remove upward autoloads from `core/benedict.el`. Check owning cookies and
  generated autoloads in installed packages. Strengthen `test/benedict-boundaries-test.el`
  beyond `require`; align packaging tests and contributor rules.
- **Exit:** In clean Emacs with only the kernel installed, load it, confirm no
  first-party chat or distro command is claimed and supply a same-named user
  command. Separately install the full set and invoke new/resume by autoload.
  Exercise dynamic plan → build selection and dispatch against the original offer.
- **Evidence:** The installed-kernel test first failed on the pre-change
  `benedict-chat-revert` autoload, then passed after its removal. The packaging
  suite passed 8/8, including clean installed new/resume autoloads. The focused
  boundary, dispatch and session suites passed 72/72; after adding inline-cookie
  coverage the boundary suite passed 7/7. Existing session tests cover selection
  by IDs, objects and functions; dispatch tests cover policy and registry
  replacement. The new dynamic case changes selection in flight and checks the
  final filtered offer. At `28dfcdb` the full offline suite passed 820/820 and
  lint passed. These runs use Nix's Emacs 31.1, not the 29.1 floor.

## B. Store lifecycle — SPEC-003 §2

- **B1 evidence:** `test/fixtures/legacy-workspace/` captures synthetic pages
  from the `28dfcdb` writer, with two tips, different fictional roots, an
  unavailable profile and inert unknown metadata. The focused
  `test/benedict-store-legacy-fixture-test.el` first failed because the fixture
  was missing, then passed 1/1 after capture. Public store inspection selects
  both branches, rejects an ambiguous load and leaves source and temporary-copy
  bytes unchanged. The fixture README records provenance and reproduction.
- Build on `benedict-store-load`, `benedict-store-continue`, `benedict-store-attach`
  and `benedict-session-create :transcript`. Move live identity, close, publication
  verification and continuation handling out of workspace. Keep unknown operation
  detection in recovery. Let callers supply current configuration, not a catalog
  of saved assemblers. Keep project filtering outside store.
- **Exit:** Store-only round trip with a different prompt, model and tool set;
  no old behavior invoked. Test live reuse, independent writers, ambiguous tips,
  cancellation, interrupted operations, failed setup cleanup and stale cursors.
  Read-only inspection and cancellation leave the fixture byte-identical.
- **B2 evidence:** The new store-only lifecycle test first failed
  with `void-function benedict-store-new-session`. It now exercises current model,
  tool and prompt on a fake-provider request, live reuse, independent writers,
  explicit legacy selection and unchanged fixture bytes, unsealed and unknown
  histories, stale/foreign tips, ownership, setup error/quit/throw cleanup,
  publication failure and coexistence with global store hooks. A second test first
  exposed the budget's occupied terminal preparation slot. A generic synchronous
  pre-stream guard now checks publication after preparation without competing for
  that slot; the budget-note failure and run-invalidation tests pass. Focused core,
  session, store, budget and workspace suites passed 143/143; an earlier run with
  store races and legacy inspection passed 74/74. The packaging suite passed 9/9,
  including an installed store with only kernel, recovery and store installed. Existing `benedict-store-session-continue-rechecks-the-selected-cursor`,
  `benedict-store-race-*` and `benedict-workspace-approval-rechecks-intent-at-handler-entry`
  cover preserved cursor, concurrent writer and effect-boundary contracts.
- **Transitional limitation:** The existing workspace launch remains until E and
  retains its own live registry and cleanup ownership. Do not open the same
  conversation through both workspace and store lifecycle APIs in one image.
  At `1839331` the full offline suite passed 849/849 and lint passed. Nix
  exercises Emacs 31.1, not the 29.1 floor.

## C. Project package — SPEC-003 §3

- Move root binding and restoration into project. Define branch-local association
  and explicit detach events, with a read-only fallback for legacy root metadata.
  Combine skills and instructions under one package in `packages/benedict-packages.el`.
  Audit the skills → compact dependency so basic project use works without store.
  Update package headers, install order, fixtures and consumers together.
- **Exit:** Exercise a non-repository directory, nested project, missing root,
  relocation and explicit detach. Verify tools and eval use the captured root
  after switching buffers. Test nested instructions, project/user skill precedence,
  resource containment and project use without a writer. Use synthetic transcript
  branches here; G checks persisted legacy pages.
- **C1 evidence:** The new public association test first failed with
  `void-function benedict-project-history-root`. It now covers selected synthetic
  branches, missing and successive legacy roots, relocation, explicit detach,
  unchanged association, project discovery, non-repository fallback and sessions
  without a writer. A read-only store load after repeated summaries exercises
  validated source history and detach preservation. Focused association, project
  context, compact and workspace suites passed 65/65. Full suite and lint remain
  for integration; Nix exercises Emacs 31.1, not 29.1. Directory dispatch wrappers,
  skills/package consolidation and distro wiring remain later slices. The existing
  project library's compact dependency predates C1; association lookup and binding
  themselves do not require store operations. Callers must supply validated source
  history when compaction hides events.
- **C1 publication follow-up:** A managed-writer regression first failed because
  retrying a detach after a pre-persistence entry hook error returned nil despite
  the old root remaining on disk. Binding now checks an optional journal before
  its unchanged check and after a new event; any nonlocal exit during event
  publication requires a new session from published history. Tests cover error,
  quit and throw before and after the writer hook, successful reload and retry,
  silent append failure, an already-unpublished head, and unstored sessions.
  The association, project context, compact and workspace suites passed 69/69.

## D. Current model and quiet budgets — SPEC-003 §§2, 5

- Remove `benedict-models--workspace-config` and workspace mutation from model
  switching. Retain model provenance and controls. Migrate any resume callers
  relying on the snapshot to explicit model choice or the switch event.
- Stop `benedict-budget--prepare` publishing routine estimates. Keep estimation,
  hard stops and warning transitions. Test the accessor separately from the UI.
- **Exit:** Switch models without workspace installed. Multiple normal requests
  add no estimate entries; warn once on crossing, re-arm below threshold, and
  block exhaustion before provider dispatch. Preserve actual usage reporting.

## E. Distro composition and workspace removal — B, C, D; SPEC-003 §§2–4

- Replace workspace registries with named session configuration functions in
  `distro/benedict-distro.el`. Share setup for new/resume. Test direct anonymous
  configuration too. Keep choice of model and root outside the one-session
  callback. Ensure failure unwinds resources and live reuse skips configuration.
- Move the picker, continuation choice, recovery and root-specific UI to their
  first-party owners. Keep chat opinionated. Update headless and model callers,
  tests, recipes, installed artifacts and README. Replace workspace tests with
  equivalent owner-level coverage before deleting `ext/benedict-workspace.el`.
- **Exit:** Resume an eval-enabled history under ordinary coding with no eval or
  grants. A removed profile needs no repair. Check prompt replacement and current
  defaults. Search for workspace dependencies: only deliberate legacy data readers,
  fixtures and historical documentation may remain. No generic UI work required.

## F. Stable model context — C; SPEC-003 §5

- Test consecutive provider-bound requests across nested reads, sibling changes,
  rule edits/deletions and skill loads. Replace the project and skills filters'
  prepend behavior with contextual events. Update mutation checks in the same
  phase. Retain active scope across compaction and branch selection.
- **Exit:** Compare serialized `input` prefixes and ordered native tools, not just
  transcript order. Confirm superseded rules no longer govern writes, the guard
  stops an unseen rule change, and unchanged requests add no duplicate notes.

## G. Installed experience — A–F; SPEC-003 §§1–6

- Supply replaceable distro environment and coding prompts. Inspect the first
  outbound request for directory, model, platform, Emacs version and truthful
  guidance. Test model changes, explicit text and explicit nil. No kernel prompt.
- Run the old page fixture through installed chat. Verify tip-specific roots,
  missing-root handling, no replay, fresh configuration, live reuse and the first
  streamed reply. Start in one directory, choose another and compare chat,
  tool and model context. Repeat after restart. Verify a local named function
  can customize the experience without patching packages.
- **Exit:** Full offline tests and lint pass. Reconcile affected SPEC-001/002
  passages and PLAN-002 status against evidence. Record Emacs version coverage;
  do not infer 29.1 compatibility from 31.1. Keep paid `nix run .#live` checks
  separate and require explicit authorization. Do not claim release acceptance
  until the outstanding PLAN-002 checks are actually satisfied.
