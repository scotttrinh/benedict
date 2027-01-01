# PLAN-004: Chat UI Status, Header Line, and Message Composition

**Status:** Draft plan on `main` (baseline `c57d16b`).
[SPEC-004](SPEC-004--Chat_UI_Status_and_Composition.md) defines the target
behavior.

## Workflow & verification rules

- Work directly on `main` in `/Users/scotttrinh/github.com/scotttrinh/benedict/main`.
- One tested vertical slice per commit; write failing behavior tests first.
- Every slice must pass its focused ERT suite (`nix run .#test -- test/<file>.el`),
  the full test suite (`nix run .#test`), and lints (`nix run .#lint`) before
  committing.
- Respect layer boundaries enforced by `test/benedict-boundaries-test.el` (no
  `core/` file may require `support/`, `api/`, `providers/`, `ext/`, or `ui/`).

---

## Slice 1 — Expand Vercel AI Gateway to 8-level reasoning controls

**Scope:**
- Update `providers/benedict-provider-vercel.el` so reasoning-capable models
  (`:reasoning-p t`, both fallback and parsed catalog) declare
  `:reasoning-controls (provider-default none minimal low medium high xhigh max)`.
- Update `api/benedict-api-openai-responses.el` so `'provider-default` omits
  `:reasoning` from the serialized payload, while the remaining 7 levels emit
  `:reasoning (:effort "<level>")`.

**Exclusions:** No UI changes yet.

**Done means:**
- Tests in `test/benedict-provider-vercel-test.el` and
  `test/benedict-api-openai-responses-test.el` verify all 8 levels, including
  omission of `:reasoning` for `'provider-default`.
- `nix run .#test` and `nix run .#lint` pass.

---

## Slice 2 — Flexible soft budget threshold and compaction-aware context stats

**Scope:**
- Update `ext/benedict-budget.el`:
  - Allow `benedict-budget-soft-ratio` to be a float in `(0.0, 1.0]` OR a
    positive integer token count (`>= 1`), with a helper resolving the effective
    threshold in tokens.
  - Add `benedict-budget-context-stats (session)` returning provider-reported
    context usage from the latest post-compaction assistant entry, or falling
    back to `benedict-budget-estimate` over `benedict-compact-context-path`
    when fresh or immediately post-compaction, plus cumulative tokens,
    estimated cost, and tool-turn counts.
- Expose `benedict-compact-active-p` and `benedict-compact-state-change-functions`
  in `ext/benedict-compact.el` so frontends can observe compaction start/end.

**Exclusions:** No header-line rendering yet.

**Done means:**
- Tests in `test/benedict-budget-test.el` and `test/benedict-compact-test.el`
  verify float ratio vs. integer token threshold, post-compaction stats drop
  and recovery on next turn, cost calculation, and compaction state hook.
- `nix run .#test` and `nix run .#lint` pass.

---

## Slice 3 — Session titles and reopening closed sessions

**Scope:**
- Add session title support: `:benedict-title` property, internal transcript
  note `:benedict-session-title` (hidden by `benedict-chat--internal-note-p`),
  restoration on transcript load/resume, and `benedict-chat-set-title`.
- Add `benedict-chat-reopen` to reopen a closed stored session in its chat
  buffer by resuming its sealed tip under its current model/project settings
  and rebinding the buffer to the newly live session.

**Exclusions:** Header-line click wiring happens in Slice 4.

**Done means:**
- Tests in `test/benedict-chat-notes-test.el` and `test/benedict-chat-test.el`
  verify title setting, internal-note hiding, persistence across resume, and
  reopening a closed session back to idle.
- `nix run .#test` and `nix run .#lint` pass.

---

## Slice 4 — Interactive chat header line (status glyph, effort icon, context ring, badges)

**Scope:**
- Redesign `benedict-chat-header-line` (`ui/benedict-chat-render.el`) and
  `benedict-chat--refresh-header` (`ui/benedict-chat.el`) per SPEC-004 §2:
  - Fixed-width 3-state status glyph (`awaiting input` / `working` /
    `exceptional`) with detailed `help-echo` and click actions (abort when
    working, reopen when closed).
  - Project basename (hover: full path, click: dired) and session title/ID
    (click: set title).
  - Right-aligned cluster (`mode-line-format-right-align`): conditional
    approvals badge (`⚠ N`), conditional queue badge (`⇥ N`), model ID,
    effort signal-bar SVG (TTY `◑R` / `☀R`), and context progress ring SVG
    (TTY `◔C`) with threshold coloring and rich stats `help-echo`.
- Subscribe to `benedict-compact-state-change-functions` and refresh header on
  `benedict-chat-set-model-control` and `benedict-chat-set-title`.

**Exclusions:** Queue editor buffer (Slice 6); global mode-line inbox (future).

**Done means:**
- Dedicated header-line tests verify GUI SVG and TTY fallback rendering,
  hover text (`help-echo`), click maps, compaction-accurate ring updates, and
  no layout shift across mid-run state transitions.
- Existing header-line assertions in `test/benedict-chat-test.el` and
  `test/fixtures/benedict-installed-artifacts.el` updated to match SPEC-004.
- `nix run .#test` and `nix run .#lint` pass.

---

## Slice 5 — Kernel queue inspection, mutation by ID, and change hook

**Scope:**
- Update `core/benedict-session.el` and `core/benedict-core.el`:
  - Assign stable opaque IDs to queued steer and follow-up items internally
    while preserving `benedict-session-steer`, `benedict-session-follow-up`,
    `benedict-session-queued-p`, and drain semantics.
  - Add `benedict-session-queue-list`, `benedict-session-queue-count`,
    `benedict-session-queue-apply`, and `benedict-queue-change-functions`.
- Subscribe `ui/benedict-chat.el` to `benedict-queue-change-functions` so the
  header-line queue badge updates live on enqueue, edit, drop, join, and drain.

**Exclusions:** Compose and queue-editor buffers (Slice 6).

**Done means:**
- Tests in `test/benedict-session-test.el` and `test/benedict-core-test.el`
  verify ID stability, edit/drop/join/re-kind, safe reconciliation when an item
  drains concurrently, and hook firing.
- `test/benedict-boundaries-test.el`, `nix run .#test`, and `nix run .#lint`
  pass.

---

## Slice 6 — Magit-style compose buffer and editable queued-messages buffer

**Scope:**
- Add `ui/benedict-chat-compose.el`:
  - `benedict-chat-compose-mode` (`C-c C-c` commit, `C-c C-k` cancel).
  - `benedict-chat-compose` bound to `C-c C-s` in `benedict-chat-mode`
    (with `C-u C-c C-s` / `benedict-chat-send` kept for quick minibuffer send
    and programmatic callers).
  - `benedict-chat-edit-queue` (bound in `benedict-chat-mode` and wired to the
    header-line `[⇥ N]` badge click) supporting in-place editing, drop
    (`C-c C-d`), join with next (`C-c C-j`), and steer/follow-up toggle
    (`C-c C-t`), reconciling cleanly if items drain while editing.
- Wire `ui/benedict-ui.el` / `packages/benedict-packages.el` if new UI file
  needs packaging manifest registration.

**Exclusions:** Global mode-line approvals inbox (separate future effort).

**Done means:**
- Tests in `test/benedict-chat-compose-test.el` cover compose submit/cancel,
  minibuffer quick-send, queue edit/drop/join/toggle, mid-edit drain race, and
  header-line badge updates.
- `nix run .#test` and `nix run .#lint` pass.
