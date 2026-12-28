# PLAN-003: Restore conversations under current configuration

**Status:** Implementation through G2 is complete at `405140c`; G3 reconciles the
release documents with that evidence. Release acceptance remains open in PLAN-002.
At that commit, 976/976 offline tests and lint
passed on Nix Emacs 31.1. This does not verify Emacs 29.1 or the separately
authorized live and manual release checks. Phase A was verified at `28dfcdb`;
B1 fixture was verified at `f766aae`. B2 was verified at `1839331` with 849/849
offline tests and lint passing.
C1 was verified at `444e986` with 859/859 offline tests and lint passing.
C2 was verified at `b1f4fcc` with 881/881 offline tests and lint passing.
C3 was verified at `16f96a4` with 883/883 offline tests, lint and GitHub
verification passing. D1 was verified at `452dbd9` with 891/891 offline tests,
lint and GitHub verification passing. D2 was verified at `bf6628a` with 894/894 offline tests,
lint and GitHub verification passing. E1 was verified at `18ae9cf` with 914/914
offline tests, lint and GitHub verification passing. E2 was verified at `0da8360` with 919/919 offline tests, lint and GitHub
verification passing. E3 was verified at `81e01d1` with 923/923 offline tests,
  lint and GitHub verification passing. E4a was verified at `05e7ce9` with
  926/926 offline tests, lint and GitHub verification passing. E4b1 was verified
  at `e725de7` with 926/926 offline tests, lint and GitHub verification passing.
  E4b2 was verified at `ec41c50` with 918/918 offline tests, lint and GitHub
  verification passing. E4b3 was verified at `3cce275` with 898/898 offline
  tests, lint and GitHub verification passing. E4c was verified at `9112a28`
  with 900/900 offline tests, lint and GitHub verification passing. At that
  checkpoint Phase E was complete; phases F–G were still open.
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
  `benedict-store-race-*` and `benedict-store-effect-approval-rechecks-intent-at-handler-entry`
  cover preserved cursor, concurrent writer and effect-boundary contracts.
- **B2 historical limitation:** At this point the workspace launch retained its
  own live registry and cleanup ownership, separate from the store lifecycle.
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
  context, compact and workspace suites passed 65/65. At `444e986` the full
  offline suite passed 859/859 and lint passed; Nix exercises Emacs 31.1, not 29.1.
  Skills/package consolidation and distro wiring remain later slices. The existing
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
- **C2 evidence:** The standalone runtime regression first failed because the
  provider used the ambient buffer's directory; missing-root dispatch and an
  uncertain bind also ran effects before the fix. A real delayed approval then
  exposed a second ambient-directory leak after the terminal hook resumed.
  Project-owned runtime binding now covers preparation and dispatch and is
  reapplied at the final operation after suspended continuations; the existing
  workspace uses it without writing project association events. Tests exercise
  relative process cwd, eval, relocation, detach, removed roots, uncertain bind,
  delayed preparation, dispatch and approval, and workspace authorization.
  The focused project, workspace, store, approval, eval, kernel and boundary
  suites passed 251/251. Follow-up regressions first showed `quit` leaving both
  resumed requests and tool dispatch stranded, an operation wrapper returning
  its own value rather than the thunk's, and a pending approval allowing rebind.
  Final-boundary cleanup now fails the still-current operation before propagating
  `quit` or `throw`; replacement runs remain untouched. Managed-writer tests
  check publication and preserve unanswered calls for recovery. Wrappers return
  the thunk's value, and every bind requires an idle session without an active
  run. The expanded focused project, workspace, store, approval, eval, kernel,
  abort and boundary suites passed 282/282. Review follow-up first reproduced a
  swallowed missing-root error stranding both resumed request and tool chains.
  Each wrapper now tracks continuation completion separately from invocation;
  tests cover nil results, caught failures, duplicate calls and replacement runs.
  The expanded focused suites passed 287/287 and lint passed. A subsequent test
  exposed NEXT returning t inside wrappers; NEXT now returns the actual inner
  value, including nil. The affected suites passed 195/195 and lint passed.
  At `b1f4fcc` the full offline suite passed 881/881 and lint passed; Nix
  exercises Emacs 31.1, not 29.1. Root-specific extension policies must be
  configured for the selected root; binding does not update them.
- **C3 evidence:** A clean package.el installation of only kernel and project
  first failed because `benedict-compact` was unavailable. The project artifact
  now contains both project and skills libraries, depends only on kernel, and
  falls back to ordinary session context when compact is absent. With compact
  available, both libraries use its validated context history and propagate
  validation errors. The installed test covers nested instructions, mutation
  reconsideration, project/user precedence, skill loading and contained resources
  without a writer, compact or store; the full-distro installed cases remain.
  The packaging suite passed 10/10, the association, project context, skills and
  compact suites passed 64/64, and lint passed. At `16f96a4` the full offline
  suite passed 883/883, lint passed and GitHub verification passed. These checks
  use Emacs 31.1, not the 29.1 floor.

## D. Current model and quiet budgets — SPEC-003 §§2, 5

- **D1:** Remove `benedict-models--workspace-config` and workspace mutation from
  model switching. Retain model provenance and controls. Migrate resume callers
  relying on the snapshot to explicit model choice or the switch event.
- **D1 evidence:** The public switch test first failed because its note contained
  `:benedict-workspace`; after removal the model suite passed 21/21. The expanded
  model, workspace, choice, live, compact, store lifecycle and headless suites
  passed 113/113, including selected-branch switches, configuration precedence,
  root repair, unavailable models and explicit current store configuration. The packaging suite passed
  12/12, including separately installed models and headless without workspace,
  and compacted installed chat resume. At `452dbd9` the full offline suite passed
  891/891, lint passed and GitHub verification passed. These use Emacs 31.1, not
  the 29.1 floor. At D1 the transitional workspace launcher still assembled
  recorded settings, using the branch switch as a model suggestion; the
  standalone store lifecycle did not replay them.
- **D2:** Stop `benedict-budget--prepare` publishing routine estimates. Keep estimation,
  hard stops and warning transitions. Test the accessor separately from the UI.
- **D2 evidence:** The new quiet-requests test first failed with two routine note
  entries in the transcript; it passed after the hook stopped publishing them.
  The combined-stop regression then first failed with one warning instead of two:
  a below-threshold request stopped by the tool-turn limit had not re-armed the
  warning. Re-arming now precedes the stop checks. The budget, store lifecycle and
  compaction suites passed 54/54, covering that sequence, repeated requests,
  pre-dispatch exhaustion and a deliberately unpublished real warning. The
  installed packaging suite passed 12/12, including quiet chat, the visible warning
  and hard stop, and separate actual usage in the header. At `bf6628a` the full
  offline suite passed 894/894, lint passed and GitHub verification passed. These
  checks use Emacs 31.1, not the headless 29.1 floor.
  Warning state is session-local and resets on resume.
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
- **E1 evidence:** The new public distro suite initially failed 3/3 with
  `void-function benedict-distro-new-session`. A compacted-history regression
  then showed a hidden pending operation and unanswered call bypassing the
  continuation choice; a retry-install regression exposed a leaked writer and
  partial global hooks. It now passes 14/14, exercising
  stored eval history resumed under coding, a removed profile, current model and
  explicit nil prompt, an actual session grant followed by a fresh decision,
  anonymous configuration, live reuse, missing-root byte preservation, explicit
  relocation and detach, interruption choice and recovery facts, no provider
  catalog or chat buffer on construction, setup error/quit/throw cleanup, and
  real process termination on failure and close. Validated source traversal now
  belongs to the store and supplies both interruption checks and recovery facts;
  hidden completed operations and matched calls do not create false warnings.
  Retry installation rolls back partial hooks without clearing other sessions'
  retry state, and configuration cannot start or queue work. The final distro,
  store lifecycle, project association, approvals, skills, retry, compact,
  recovery and workspace choice suites passed 112/112; lint passed. The parent
  runs the full suite. These use Emacs 31.1, not the 29.1 floor. Constructors require an
  already resolved model to avoid a provider catalog fetch during construction.
  E2 moved discovery, E3 migrated chat launch and other callers, and E4 removes
  workspace. At E1 the two live registries were still separate. Environment
  prompt work remains in G.
- **E1 review follow-up:** Persisted fake-provider regressions first reproduced
  detached requests sending old project rules, relocation reselecting a
  same-named project skill from a different directory, and a saved standalone
  root being rediscovered as its newly enclosing project. Detached instruction
  filtering now remains active without discovery, historical skills restore only
  at their original directory, and saved roots bind exactly without rediscovery.
  Tests cover ordinary and compacted history with retained instruction and skill
  notes, explicit relocation, no spurious association event, no indirect project
  discovery, and approval of a parent file as outside the saved root. The distro,
  project, skills, compact and approvals suites passed 110/110; lint passed.
- **E1 second review follow-up:** Persisted new and resume tests first showed a
  configuration callback dispatching and draining a provider run, returning idle
  and escaping the post-setup check. A temporary session run-start guard blocks
  dispatch and remembers attempts even when the callback catches errors; the
  session epoch also catches a global observer failing before the local guard.
  Setup failure retires the writer, while successful setup removes the guard and
  retains user hooks. Focused distro, store, kernel and retry suites passed
  137/137; lint passed.
- **E2 evidence:** A public discovery regression first failed with
  `void-function benedict-store-list`. Store discovery now returns validated page
  snapshots without project or executable configuration semantics; chat reads
  validated source history per tip and filters by project association. Focused
  discovery, page-only, legacy fixture, workspace, choice and compaction suites
  passed 51/51. Packaging passed
  12/12, including installed store-only discovery and installed chat; lint passed.
  Cases cover inert legacy configuration, damaged histories, detached and
  compacted associations, matching-tip recency, project-first completion,
  fallback, ambiguity, cancellation and byte-identical legacy pages. The existing
  workspace launcher was unchanged at E2; the E3 launch migration subsequently
  enabled resumption under current configuration. Nix exercises Emacs 31.1, not
  the 29.1 floor.
- **E2 picker follow-up:** A real `-Q` terminal minibuffer first showed
  `branch` before `middle` despite the recency-ordered input. Completion now
  supplies identity display and cycling sort metadata while retaining required
  matching and predicate validation. The discovery and chooser suites passed
  12/12, including the real completion display and existing scroll probe; the
  installed packaging suite passed 12/12, and lint passed.
- **E3 evidence:** The new public chat composition test first failed on the
  legacy constructor arity; the store-backed path now returns kernel sessions,
  uses current configuration and preserves a live buffer without model prompts.
  It checks closed sends, interruption and missing-root cancellation before any
  writes, relocation and detachment before model selection, and pins the
  inspected tip when another writer changes the project during a prompt. The
  picker still offers read-only inspection, comparison, refresh and cancel; its
  real minibuffer test and compacted recovery facts are retained. The focused
  chat, discovery, model, store, distro, chooser and legacy-workspace suites
  passed 145/145; installed packaging passed 12/12, including autoloads,
  scripted coding and restart, and lint passed. The parent runs the full suite.
  These checks use Emacs 31.1, not the headless 29.1 floor. At E3 legacy
  workspace constructors and their separate live registry remained for E4.
- **E4a evidence:** The new installed-closure regression first failed because the
  distro pulled in workspace; the built-in invalid-budget regression first found
  new pages written before rejection. Distro no longer registers workspace
  extensions or profiles, depends on workspace, or exposes the old constructors.
  Budget and compaction tests now configure ordinary stored sessions with explicit
  current models; built-in configurations validate the budget before a new writer,
  while live reuse ignores new settings and anonymous configurations need no budget.
  The budget, compact and model suites passed 61/61; installed packaging passed
  13/13, including lazy chat autoloads and a closure with no workspace library.
  The distro, project, skills and retained workspace suites passed 125/125; lint
  passed. Preservation coverage includes
  `benedict-budget-resume-keeps-transcript-budget`,
  `benedict-compact-budget-keeps-replaced-tool-turns-after-resume`,
  `benedict-distro-session-anonymous-and-live-reuse`, and
  `benedict-distro-session-process-cleanup`. The historical workspace test suites
  and standalone artifact remain for E4b/E4c. At `05e7ce9` the full offline
  suite passed 926/926, lint and GitHub verification passed, and an isolated fake
  two-image dogfood passed. Its checkpoint output was intercepted; no tracked
  evidence was rewritten. Nix exercises Emacs 31.1, not the 29.1 floor.
- **E4b1 evidence:** Migrated the seven chooser cases to
  `test/benedict-chat-choice-test.el`, including the real terminal minibuffer
  scroll and completion-order probe, and the 17 durable-effect cases to
  `test/benedict-store-effects-test.el`. The focused suites passed 24/24 and
  lint passed. They retain read-only previews, comparisons and cancellation,
  branch races, approval and process publication, unknown outcomes, no replay,
  intent rechecking and publication failure. The removed workspace repair gate
  has no current equivalent: its two tests now exercise failed project binding,
  writer retirement, prevention of subsequent configuration, and prevention of
  provider dispatch when an association is unpublished. The store checks at the
  deferred dispatch boundary, not necessarily synchronously on submission.
  At E4b1 the shared test helper still loaded workspace, and its standalone artifact
  and other historical suites remained for later E4 work. At `e725de7` the full offline
  suite passed 926/926, lint and GitHub verification passed. These checks use
  Emacs 31.1, not the 29.1 floor.
- **E4b2 evidence:** Replaced the 17 workspace live tests with nine owner-level
  cases, including parameterized cases, in `test/benedict-distro-live-test.el`. The new suite passed
  9/9; it and the distro session, store lifecycle/effects, project association
  and chat composition suites passed 75/75. Lint passed. No production bug was
  discovered and no red regression was needed; preserved contracts had the old
  suite as their baseline. The parent runs the full suite. Checks use Emacs 31.1,
  not the 29.1 floor. At E4b2 the workspace artifact and other old suites remained
  for later E4 work.
- **E4b2 contract map:** Names below omit the `benedict-workspace-` prefix of
  the removed tests. `live-reuse-close-and-buffer-death` maps to
  `benedict-distro-live-reuse-close-and-buffer-death` (including alias lookup,
  draft, buffer death, busy close and stale close); `live-distinguishes-stores-with-equal-ids`
  maps to its distro-live namesake. `closed-session-cannot-dispatch` and
  `close-publication-failure-retires-writer` map to their distro-live namesakes;
  the former now reports `benedict-store-error`, not `benedict-workspace-closed`.
  `failed-create-retires-attachments`, `failed-resume-retires-attachments`, and
  `quit-during-assembly-unwinds` map to
  `benedict-distro-live-failed-new-configuration-retires-writer` and
  `benedict-distro-live-failed-resume-configuration-retires-writer`, for error,
  quit and throw.
- The removed repair gate has no equivalent: `closed-recovery-cannot-be-repaired`
  is replaced by current configuration and explicit missing-root relocation or
  detachment in `benedict-distro-session-current-configuration` and
  `benedict-distro-session-missing-root-requires-choice`.
  `quit-during-repair-restores-runtime` maps to
  `benedict-distro-live-failed-relocation-configuration` and
  `benedict-project-bind-failed-publication-requires-reload`: a successfully
  published relocation is durable even if later configuration quits; there is no
  transactional workspace repair or restoration of its old runtime.
  `repair-quit-keeps-retired-store-retired` maps to
  `benedict-project-bind-failed-publication-requires-reload` and
  `benedict-store-effect-retired-writer-refuses-configuration`.
- `close-continues-after-cleanup-quit`,
  `failed-construction-continues-after-cleanup-quit`,
  `failed-assembly-continues-after-cleanup-quit`,
  `close-detaches-after-cleanup-nonlocal-exit`,
  `failed-create-retires-after-cleanup-nonlocal-exit`,
  `failed-assembly-runs-cleanups-after-throw`, and
  `repair-runs-cleanups-after-throw` map to
  `benedict-distro-live-close-cleanup-nonlocal-exits` and
  `benedict-distro-live-failed-setup-cleanup-nonlocal-exits`, each parameterized
  over error/quit/throw, plus the relocation and publication cases above. Distro
  cleanup runs its remaining first-party cleanups and the store retires its writer;
  arbitrary workspace extension registration and repair cleanup are removed, not
  reproduced as an extension registry. User configuration owns any resources it
  creates outside the distro's cleanup contract.
- **E4b3 contract map:** Names omit `benedict-workspace-` unless noted.
  `restarts-on-the-same-project-and-continues` maps to
  `benedict-distro-session-restarts-project-and-continues`; `recovery-exposes-truncation-and-unknown-call`
  to `benedict-store-effect-sealed-unanswered-call-needs-choice` (unknown calls,
  explicit selection, no replay); `unsealed-tip-requires-explicit-choice` to
  `benedict-store-lifecycle-unsealed-needs-explicit-tip`; `refuses-truncated-page`
  to `benedict-store-rejects-a-truncated-record` (untouched bytes). The two chat
  tests `benedict-chat-discovery-ignores-malformed-root` and
  `benedict-chat-shows-recovery-and-unknown-outcomes` moved intact to their
  discovery and chat-composition owners.
- `missing-runtime-pieces-still-opens-history`, `recovery-gates-direct-and-headless-submission`,
  and `repair-persists-and-lifts-the-gate` map to
  `benedict-distro-session-missing-root-requires-choice`,
  `benedict-chat-composition-interruption-and-missing-root`,
  `benedict-store-lifecycle-legacy-choice-and-continuation`, and
  `benedict-project-runtime-blocks-disappeared-root-before-dispatch`. History is
  inspectable; continuation requires explicit relocation or detachment, not a
  workspace repair gate. `binds-root-for-provider-and-tool-operations`,
  `root-wrappers-enclose-async-resumption`, and `repair-encloses-assembler-added-async-hook`
  map to `benedict-project-runtime-binds-provider-and-delayed-tool` and
  `benedict-project-runtime-stored-approval-resumes-without-new-association`.
- `resume-reports-profile-with-unregistered-tool`, `collects-root-and-extension-issues-together`,
  `missing-extension-prevents-partial-attachment`, `rejects-propertized-durable-strings`,
  `ready-workspace-rejects-repair-without-effects`, and
  `rejects-executable-extension-settings` map to
  `benedict-distro-session-current-configuration`,
  `benedict-distro-session-historical-executable-settings-stay-inert`, and
  `benedict-store-lifecycle-current-configuration`. The old profile, extension
  registry, serialized prompt and repair API are gone: historical settings are
  inert data, while current configuration supplies executable behavior. They are
  not validated as current settings or used to reconstruct attachments.
- `persistence-failure-rolls-back-repair` and `assembler-failure-rolls-back-earlier-attachment`
  map to `benedict-project-bind-failed-publication-requires-reload`,
  `benedict-distro-live-failed-resume-configuration-retires-writer`, and
  `benedict-distro-live-failed-setup-cleanup-nonlocal-exits`. A failed published
  association retires its writer; first-party setup cleanup replaces transactional
  workspace repair, not arbitrary extension rollback.
- **E4b3 evidence:** Model tests now retain branch-specific switch provenance,
  explicit current choice and a fresh batch Emacs dispatch, rather than selecting
  an executable model from an old workspace snapshot. Project instruction, delayed
  approval and changed/unreadable skill restart tests now configure current sessions.
  Shared fixtures no longer require workspace, bind its live registry, or expose its
  close helper. The focused migrated and owner suites passed 183/183; lint passed. Existing owner tests were the preservation baseline; no new
  production issue was discovered and no red regression was necessary. Nix uses
  Emacs 31.1, not the 29.1 floor. At `3cce275` the full offline suite passed
  898/898, lint passed and GitHub verification passed. The workspace implementation
  and manifest remained at that checkpoint for E4c.
- **E4c evidence:** The new package manifest and source absence regressions first
  failed independently because both the standalone manifest entry and source file
  remained; the other 13 packaging cases passed. Both are removed. The package
  suite passed 15/15, including clean installed distro, store, project, models and
  headless artifacts, the workspace-free distro closure and both absence checks.
  The focused distro session/live, chat composition, discovery, project association,
  store legacy fixture and lifecycle suites passed 68/68. Lint passed. Legacy root
  metadata, fixture generation, absence assertions and historical records remain;
  current behavior is documented in SPEC-001/002 and the extension guide. Nix uses
  Emacs 31.1, not the headless 29.1 floor. At `9112a28` the full offline suite
  passed 900/900, lint and GitHub verification passed. Phase E is complete.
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
- **F1 evidence:** The new Responses JSON prefix test first failed on a nested
  read (23/24 focused tests passed); the old filter moved newly discovered rules
  ahead of prior input. Chronological project scope snapshots now name current
  rules and explicitly supersede or remove prior origins. A stronger wire test
  then exposed scope notes splitting calls from results and producing the
  synthetic `No result provided`; publication now waits until all results in a
  turn or run end. Tests cover multiple calls, real outputs, ordered native
  tools, unchanged repeats, sibling scopes, edits, removal and reversion; final
  filtered and text-tampered requests fail closed for mutations. Empty initial
  requests, abort, active fork and unstored sessions are covered. Repeated summary
  reconstruction, nested scopes, resume and an old selected branch are covered;
  scope events are reordered into source order when summary reconstruction
  interleaves inherited notes. Empty scopes also have an event, so filtering one
  cannot authorize a write; repeated empty requests do not add notes. The focused
  project, compact, distro safety, association, runtime, skills, budget and
  installed-package suites passed 122/122, including bounded compaction. Lint
  passed. Nix uses Emacs 31.1, not the 29.1 floor. F1 at `ee3b49b` passed the
  full offline suite 921/921, lint and GitHub verification. F2 owns skills'
  prepend behavior; F1 alone did not establish a stable prefix across skill loads.
- **F1 review follow-up:** The serialized sibling-call regression first failed
  because only the last of two requested scopes reached the next request. A
  separate manual-summary regression first exposed both old scoped and legacy
  rule text after detachment. Run-local pending scopes now publish in discovery
  order after the complete result group, retaining each blocked mutation's
  reconsideration while the final scope alone governs future writes. Manual
  summaries exclude separately retained context notes from their payload, using
  validated stored entries and keeping real prior summaries. They still retain
  all replaced IDs and durable note IDs; an unpublished head is rejected before
  provider dispatch. The tests cover both read/write orders, two blocked writes,
  real serialized tool outputs, a blocked retry in a different active scope,
  detach/relocation and resumed compacted history. Prior summary and ordinary
  conversation text are opaque and may already contain old rules; this change
  does not redact them. The focused project, distro safety, compact, store
  summary/session/race, files, boundaries, budget, skills and packaging suites
  passed 187/187. The additional serialized-summary assertion passed in the
  distro safety suite (3/3); lint and `git diff --check` passed. Nix exercises
  Emacs 31.1, not the 29.1 floor.
- **F1 second review follow-up:** The forged-context summary regression first
  sent a stored non-context private note, and a separate disabled-attachment
  regression first sent the current root's instruction note. Summary selection
  now derives eligibility, ordering and content solely from the validated stored
  path, retaining stored tool-call and result content. Disabling instructions
  filters all legacy and scope notes, regardless of the retained association;
  snapshots do not re-enable discovery. Tests also exposed stale scopes when
  disabling during queued publication or suspended request preparation. Queued
  publication now stops on disable; a request disabled during preparation is
  rejected before dispatch even when a later hook strips its origin metadata.
  Reattachment, snapshots, ordinary and compacted histories, actual serialized
  requests, and real disabled mutations are covered. The focused project, distro
  safety, association/runtime, compact, store summary/session/race, files,
  boundaries, budget, skills and packaging suites passed 216/216; lint and
  `git diff --check` passed. Nix exercises Emacs 31.1, not the 29.1 floor.
- **F2 evidence:** A serialized Responses regression first showed a direct skill
  selection moved ahead of the prior request. Project scopes and selected skills
  now publish through one run-local queue in discovery order after all tool results;
  unchanged selections add no event. Changed selections explicitly supersede their
  predecessors; missing, unreadable and relocated definitions receive removal
  events and cannot authorize resource access. Selected state follows the branch,
  including pending selections, compaction and restart. Wire tests cover direct and
  tool selection, repeated calls, project reads in both orders, real tool outputs,
  source switches, edits, deletions and unchanged requests. The first combined
  focused run passed 222/223; installed two-project recovery failed without its
  diagnostic being retained in the captured output, then the packaging suite
  passed 15/15 on rerun, and a combined rerun passed 223/223. The original failure's
  cause remains unknown. A further regression first exposed a fork during event
  publication leaking a later queued skill onto the new branch; a queue generation
  now cancels the remaining publications. The final focused suite, including installed
  artifacts, passed 224/224; lint and `git diff --check` passed. The full suite remains
  for the parent; Nix exercises Emacs 31.1, not the headless 29.1 floor.
- **F2 pre-review follow-up:** Restored the E1 assertion that detached or relocated
  project skill instructions do not reach provider context. Project skill events
  now carry their original project association, with legacy events resolved from
  selected history; foreign events are filtered even after compaction. User skill
  events and same-association edits/removals remain chronological. A single shared
  ordering pass interleaves project and skill events in source order after repeated
  summaries. Regressions first failed for detached/relocated wire context, skill-only
  sessions and interleaved scope/skill reconstruction; they now pass. Legacy
  association and symlink cases verify identity without substituting a same-named
  skill, including retained legacy notes across detach and relocation. Filtering
  uses source provenance even if another hook strips the origin metadata. The focused
  suites including packaging passed 227/227, followed by 49/49 skills, compact and
  distro-safety tests after adding retained-legacy and unbound-deletion coverage.
- **F2 association follow-up:** Project history and skill origins now share one
  project-owned per-entry association transition. Recorded roots remain lexical;
  foreign remote and missing roots are never resolved or contacted. The transition
  distinguishes an invalid recorded root from an absent association, and canonical
  origins recorded earlier still work through a current root alias. The hook test
  now checks the real shared queue hooks remain attached when instructions are
  disabled and that preparation is removed and restored. The remote-root and invalid
  legacy regressions failed before the fix. Focused suites including packaging passed
  232/232; an additional canonical-alias case passed in 104/104 affected tests.
  Lint and `git diff --check` passed. Nix uses Emacs 31.1, not the 29.1 floor.
- **F2 round-one follow-up:** A serialized regression first showed that filtering
  a foreign project selection left an older same-name user skill apparently active.
  When that user text remains visible, a durable path-free removal event now marks
  it inactive without exposing the foreign origin. An already visible user removal
  needs no duplicate; explicit user reselection reactivates resources and appends a
  superseding event. Wire tests cover detach and relocation, repeated compaction,
  restart, unchanged requests, explicit reselection, skill-only sessions and both
  user/project resource checks. The focused suites including packaging passed
  236/236; the final skills, compact and distro-safety suites passed 57/57. Existing
  conversation, tool-result and summary text remain opaque and are not redacted.
- **F2 round-two follow-up:** A serialized A → B → A regression first exposed an
  older A skill as apparently active after B's superseding selection was filtered.
  Reconciliation now folds filtered skill selections and removals for every source,
  compares them with current selection, and adds a path-free removal only when
  needed. Public bind/load tests cover current and legacy histories, restart,
  unchanged requests, explicit reselection and resources. Filtered or rewritten
  removals reuse the existing durable event; a final guard blocks stale, altered,
  missing or reintroduced foreign skill events before dispatch. The focused suites,
  including packaging, passed 241/241; lint and `git diff --check` passed. Nix uses
  Emacs 31.1, not the 29.1 floor.
- **F2 round-three follow-up:** Serialized consecutive requests first showed a
  filtered durable revocation moving to the end of each request, breaking both
  prefixes. Restoration now uses the filtered, reconstructed context position,
  preserving retained user order and complete tool-call/result groups. Ambiguous
  ordering, unanchored entries, user-ID collisions and split pairs fail closed.
  Tests cover removal, rewriting and reordering filters, empty context, repeated
  summaries, unchanged requests and real multi-call outputs. The focused suites
  including packaging passed 248/248; the full offline suite passed 953/953. Lint
  passed. Nix uses Emacs 31.1, not the 29.1 floor.
- **F2 pre-final grouping follow-up:** A serialized regression first rejected two
  complete independent tool turns that reused the same call ID across a revocation.
  Boundary checking now follows the adjacent call/result groups, preserving split
  and malformed-pair rejection without assuming IDs are globally unique. An intact,
  correctly placed revocation retains its request entries unchanged. The focused
  suites including packaging passed 250/250; lint passed. The prior 953/953 full
  suite preceded this follow-up. Nix uses Emacs 31.1, not the 29.1 floor.
- **F2 reselection follow-up:** With an unchanged removal filter, the extended
  serialized A → B → A regression failed at input index 2 after two `load-skill`
  results: reselection discarded a previously sent removal. Reconciliation now
  restores all durable removals from the same privacy-filtered reconstructed context
  used for placement, independently of current selection, before checking for new
  stale selections. Empty filtered context stays empty even with a durable removal.
  The requested skills, compact, project-context and distro-safety suites passed
  111/111; lint passed. The full suite was not rerun; Nix uses Emacs 31.1, not the
  29.1 floor. A separate in-memory investigation found that a later request-prepare
  hook could move an intact revocation across a tool call/result pair after this
  reconciliation, causing serialization to synthesize a missing result.
- **F2 final-guard follow-up:** The late-hook regression first dispatched that split
  pair. The execution guard now compares final entries with the same pure durable
  restoration loop used during preparation, rejecting changes rather than publishing
  or mutating entries. Tests cover a split pair, a moved or removed revocation and
  an unchanged request with the real result. The requested focused suites passed
  112/112; lint and `git diff --check` passed. The full suite and Emacs 29.1 were not
  exercised in this follow-up.
- **F2 inactive-event follow-up:** A same-source deletion with an unchanged filter
  first lost its previously transmitted unavailable event at serialized input index 2
  and published a duplicate path-free removal. A separate late hook first dispatched
  that inactive event between a tool call and result. Both removal representations
  now use the same privacy-filtered reconstruction, placement and final guard. The
  guard also validates surviving active-selection placement; a late hook moving one
  across a tool group likewise first dispatched. Filtered selection bodies are not
  reintroduced, and foreign project inactive events and their paths remain excluded.
  Same-source inactive events contain their original skill directory and are restored
  despite a filter removing them, as required for the unchanged prefix. The requested
  focused suites passed 116/116; lint passed. An intermediate cleanup rename briefly
  broke 31 tests with an undefined function and was corrected before the final run.
  The full suite and Emacs 29.1 were not exercised in this follow-up.

- **F2 legacy removals:** Both legacy directory assertions failed before the fix.
  Inactive events no longer inherit the project at removal time, and new notices
  omit directories. New, historical and orphan cases pass across two requests.
  Focused suites passed 117/117; lint passed. F2 was published at `04482fd`;
  the full offline suite passed 961/961 and lint passed.

## G. Installed experience — A–F; SPEC-003 §§1–6

- Supply replaceable distro environment and coding prompts. Inspect the first
  outbound request for directory, model, platform, Emacs version and truthful
  guidance. Test model changes, explicit text and explicit nil. No kernel prompt.
  **G1 evidence:** The initial serialized Responses tests failed on the missing
  directory and an unresolved custom prompt function. The distro now generates
  replaceable environment and coding text per request without claiming eval is
  enabled. Fresh, switched and resumed fake-provider requests check serialized
  instructions and native tools; explicit nil, text, functions, routing, filter
  replacement and configuration overrides are covered. A filter regression first
  received a function instead of text; a tool-selection regression first evaluated
  a dynamic selection twice. Both now pass. The focused prompt, session, safety,
  budget, models and packaging suites passed 81/81; a second focused prompt,
  project-context, skills, compact and boundaries run passed 124/124. Lint
  passed. The full suite was not rerun for G1; Nix uses Emacs 31.1, not the
  29.1 floor.
  **G1 round-one follow-up:** Serialized prepend and append cases first sent
  `first-model` in the generated instructions with `routed-model` on the wire.
  Preparation now replaces only one uniquely identifiable, intact generated span;
  surrounding guidance and wholesale overrides, including nil, remain unchanged.
  An empty source is refreshed only when the entire prompt is empty; nil is not
  used as a marker. Multiple copies are ambiguous and filter-owned, so they remain
  unchanged and may contain the old model. Serialized tests cover these cases and
  a generator returning nil. The focused prompt, session, safety, budget, models
  and packaging suites passed 89/89; lint passed. G1 was published at `63d52c9`;
  the full offline suite passed 974/974 and lint passed.
- Run the old page fixture through installed chat. Verify tip-specific roots,
  missing-root handling, no replay, fresh configuration, live reuse and the first
  streamed reply. Start in one directory, choose another and compare chat,
  tool and model context. Repeat after restart. Verify a local named function
  can customize the experience without patching packages.
  **G2 evidence:** The installed packaging harness copies the B1 pages into
  private stores and selects each tip through chat. Both fictional missing roots
  appear in the choice prompt; continuation and root cancellation preserve bytes
  and do not prompt for a model. Alpha relocates, beta detaches, and both resume
  again in fresh Emacs processes. The tests check the selected history, current
  fake model and coding tools rather than the unavailable profile or old prompt,
  no provider, tool or process dispatch on resume, live session and buffer reuse,
  and the first incremental and completed reply. Original page records and the
  source fixture remain byte-identical. The captured pages contain no historical
  tool call; the existing installed coding workflow separately exercises interrupted
  calls and no replay after restart. An interactive start from one directory
  selects another; chat directory, approved local tool's actual working directory,
  file result and model prompt agree before and after restart. A locally defined
  named function restricts tools and replaces the prompt in new and resumed chats
  without package edits. The focused offline packaging suite passed 17/17 and lint
  passed on Nix Emacs 31.1. Initial failures were test-harness binding, setter and
  duplicate-prompt mistakes, not reproduced production regressions; no production
  change was needed. The full suite was not rerun for G2; 29.1 and live checks remain
  unverified.
  **G2 round-one follow-up:** Restart checks previously reused tool-call IDs and
  reply text, allowing historical results or rendering to satisfy them. Expecting
  a restart-specific ID first failed with `Missing tool result g2-directory-restart`;
  expecting distinct resumed directory and local-configuration replies then failed
  separately while their scripts still emitted the old text. The scripts now use
  distinct IDs and replies on restart, and tests assert those IDs and replies are
  absent before sending, then check the new results, rendered replies and final
  transcript entries. The legacy streaming helper already searches after a distinct
  user prompt for each run. The focused offline packaging suite passed 17/17 and
  lint passed on Nix Emacs 31.1; no production code changed. The full suite and
  Emacs 29.1 were not run in that focused follow-up, and live checks remained
  unverified. The subsequent full offline suite passed
  976/976 and lint passed at `405140c` on Nix Emacs 31.1.
- **Exit:** Full offline tests and lint pass. Reconcile affected SPEC-001/002
  passages and PLAN-002 status against evidence. Record Emacs version coverage;
  do not infer 29.1 compatibility from 31.1. Keep paid `nix run .#live` checks
  separate and require explicit authorization. Do not claim release acceptance
  until the outstanding PLAN-002 checks are actually satisfied.
