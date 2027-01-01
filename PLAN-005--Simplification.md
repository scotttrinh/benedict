# Benedict simplification

Baseline: `017ff89`, 1,224 offline ERT tests in 105 s. Keep the public extension
surface stable except for raw queue slots, dormant OAuth/interaction APIs and
transport retry. No compatibility shims for those. Persisted conversations,
unknown credential records and the API-key path must keep working.

**Results:** The first three phases and provider fixture pass left 1,191 tests.
Phase 4 reduced that to 1,026. Instrumenting both suites against the same
implementation (`18a5f2e`) observed the same 915 production functions in the
parent Emacs process. This measures reach, not assertion or branch equivalence.
Batch packaging built 23 tarballs instead of 202, still installing in fresh
roots. Phase 5 added seven regressions (1,033 tests total). Keep distinct
cancellation, recovery and reentrancy cases rather than targeting a lower number.

Review also exposed behavior worth protecting: attached sessions keep their
user skill roots, API-key constructors retain `:kind`, startup failures cancel
returned work, stale approvals cannot authorize replacement runs, and compaction
keeps overlapping call IDs in the suffix. The default prompt reads the current
user rules; an explicit prompt still replaces the default.

## 1. Retire historical scaffolding

- Remove the four old specs and three plans. Make contributor guidance, public
  docstrings and behavior tests self-contained. Keep live examples and captured
  compatibility fixtures. Remove uncalled private helpers.
- Delete dormant OAuth registration, interaction and refresh machinery. New
  login flows belong to provider packages; add a shared OAuth/OIDC library only
  when a real implementation needs it.
- One HTTP attempt per invocation. Keep cancellation, single terminal delivery
  and safe HTTP failure classification. Session retry alone owns scheduling,
  visibility, limits and cancellation. If a provider needs a stricter policy,
  use the dispatched provider's identity, not a global policy change on load.
  Don't invent a Gateway policy without a concrete rule.
- Check API-key resolution, unrelated auth record preservation, HTTP, stream,
  retry and installed-provider scenarios. Search for removed names and links.

## 2. Make queued input authoritative

Replace mutable content slots and cons-cell reconciliation with one sequence
of stable-ID items. Use the queue operations everywhere, including tests.
Protect steering priority, FIFO within kind, one/all drains, atomic validation,
ID preservation on edit/move, notifications, abort/discard and stale edits.
A composer must not duplicate already-drained text in a partial join. Check
session, reducer, process, compose and header suites together.

## 3. Share instruction and skill discovery

- Follow fx's `src/core/skills/skill_contract.zig` bounded metadata read (64 KiB
  + one byte, parse only the header). Discovery may read ahead but must not
  decode, expose or execute the body. Explicit loading still uses one snapshot
  for identity and content. Test exact limits, malformed input and large bodies.
- Put source discovery and transcript suffix selection in a private module in
  the existing `benedict-project` package, not the kernel or budget estimator.
  Use `$XDG_CONFIG_HOME/benedict` (default `~/.config/benedict`) for user
  `AGENTS.md` and `skills/`; `~/.agents/skills` is the shared fallback. fx
  does not establish `~/.agents/AGENTS.md` as a universal rules file.
  Load global instructions before project root and nested instructions.
  Prefer project `.agents/skills`, then Benedict, then shared skills. Explicit
  user-directory settings replace default user roots. Isolate test homes.
- Preserve provenance, session scope, lazy nested instructions, wire prefix,
  removals, revocation, symlink boundaries and fork/resume behavior. Verify
  with temporary roots, project/skills suites and isolated package installs.

## 4. Test behaviors rather than construction details

- Replay each recorded provider response once; assert the complete normalized
  behavior, including interleaving, usage, signatures and paired IDs. Group
  catalog fields and fallback checks; use named cases for validation matrices.
- Share deterministic session, stored-session and attached-chat fixtures in
  `test/test-helper.el`. Keep submit, step, drain and abort visible. Retire
  migration-only absence assertions, standalone keymap checks and duplicate
  streaming/framing scenarios once stronger tests cover their unique behavior.
- Reduce repeated package builds, not fresh images or isolated install roots.
  Preserve real subprocess and minibuffer integration. Compare count, suite
  runtime and setup size; 900–1,000 tests is a guide, not a quota.

## 5. Consolidate decisions, not safety checkpoints

- Replace global post-command polling with notification on store retirement.
  Share local path checks and remove renderer checks already guaranteed by parsing.
- Share adapter deltas, tool condition conversion, private mode checks and file
  search source selection where they have identical contracts.
- Normalize requests after filtering and preparation with the same operation.
  Claim pending work once; keep ownership checks across reentrant callbacks.
- Name approval execution state and share validation outcomes. Recheck after
  callbacks and immediately before execution. Keep file identity and audit guards.
- Compute compaction groups once. Exclude unresolved calls and never split a
  pair. Preserve independent store verification and legacy recovery.

Run focused suites before simplifying regression coverage for each change.
Finish with `nix run .#test`, `nix run .#lint`, `git diff --check`, review of
public API changes and a measured comparison against baseline. No live calls.
