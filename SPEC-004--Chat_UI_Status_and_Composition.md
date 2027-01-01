# SPEC-004: Chat UI Status, Header Line, and Message Composition

**Status:** Draft specification on `main` (baseline `c57d16b`).
[PLAN-004](PLAN-004--Chat_UI_Status_and_Composition.md) sequences the vertical
slices.
This extends [SPEC-001](SPEC-001--Core_Architecture.md) and
[SPEC-003](SPEC-003--Conversation_and_Composition.md) for the chat frontend,
budget/context reporting, Vercel AI Gateway reasoning controls, and session
queue editing.

## 1. Surface split

- **Header line (`header-line-format`)**: Owns the interactive chat status and
  statistics bar. Strictly one line tall, with left-aligned identity and
  right-aligned controls/metrics (`mode-line-format-right-align`).
- **Chat buffer mode line**: Left to Emacs and the user's modeline package
  (e.g. `doom-modeline`); no custom `mode-line-format` replacement.
- **Global mode-line approvals inbox**: Explicitly out of scope for this spec
  (tracked as a separate follow-up).

## 2. Chat header-line layout

Default left-to-right layout:

```
  <status>  <project> · <title>          [<approvals>] [<queued>]  <model>  <effort>  <context>
```

### 2.1 Fixed-width status glyph (far left)

Always occupies one fixed-width slot so text never shifts horizontally during a
run. Grouped into three user-experience states:

| UX state | Underlying session conditions | Hover (`help-echo`) | Click (`mouse-1`) |
|---|---|---|---|
| **Awaiting input** | Open session in `idle` with no abnormal `stop-reason` | `Idle` | — |
| **Working** | `provider-wait`, `tool-dispatch`, `tool-wait`, compacting in flight, `stopping`, or `retry pending` | Exact detail (e.g. `Waiting for provider`, `Running edit-file src/foo.el`, `Compacting history…`, `Stopping…`, `Retry pending`) | `benedict-chat-abort` |
| **Exceptional** | Closed stored session (`benedict-store-session-closed-p`), or `idle` with non-nil `stop-reason` (error, aborted, budget exhausted) | `Session closed (read-only)` or `Stopped: <reason>` | `benedict-chat-reopen` when closed; no-op otherwise |

All normal mid-run states share one steady "working" glyph so the header line
does not flicker between provider streaming, tool dispatch, and tool execution.

### 2.2 Project and session title

- **Project**: Last path segment of `:benedict-project-root` (e.g. `benedict`),
  omitted for rootless sessions. Hover shows the full project root path; click
  opens `dired` on the root.
- **Session title**: Displays the session's title, falling back to
  `benedict-session-id` when unset. Hover shows the session ID (and title if
  set); click invokes `benedict-chat-set-title`.
- **Title storage**: Setting a title via `benedict-session-set-title` /
  `benedict-chat-set-title` updates both:
  1. Session property `:benedict-title` (fast in-memory read).
  2. An internal transcript note with metadata `:benedict-session-title`
     (hidden when `benedict-chat-show-internal-notes` is nil), so the title is
     persisted as part of durable history and restored on resume.

### 2.3 Conditional right-cluster badges (approvals and queued messages)

Both badges appear only when their count is greater than 0, positioned near the
right-side cluster so appearing/disappearing does not shift the project/title:

- **Approvals badge** (e.g. `⚠ N`): Shown when pending approval prompts > 0.
  Hover summarizes pending count; click jumps to the inline approval prompt.
- **Queue badge** (e.g. `⇥ N`): Shown when total queued steer + follow-up
  messages > 0. Hover breaks down steer vs. follow-up counts; click opens the
  editable queued-messages buffer (`benedict-chat-edit-queue`).

### 2.4 Model, effort indicator, and context ring

- **Model**: Displays `(benedict-model-id model)`. Hover shows full
  `provider/model-id`; click invokes `benedict-chat-switch-model`.
- **Effort indicator**: Shown only when the active model declares
  `:reasoning-controls`.
  - **GUI (SVG)**: Compact signal-strength bar icon reflecting the active
    `:reasoning` control (`provider-default` / unset = dim outline bars;
    `none` = muted/empty; `minimal`, `low`, `medium`, `high`, `xhigh` = 1..5
    lit bars; `max` = 5 lit bars in accent color).
  - **TTY / no-SVG fallback**: Pie-graph glyph with distinct effort face and
    compact `R` label (e.g. `○R`, `◔R`, `◑R`, `◕R`, `●R`), using `☀R` for
    `max` and `–R` for `provider-default`/`none`.
  - Hover shows `Reasoning effort: <level> (click to change)`; click invokes
    `benedict-chat-set-model-control` for `'reasoning` and refreshes the header
    line.
- **Context progress ring**:
  - **GUI (SVG)**: Inline SVG progress circle drawn with built-in `svg.el`,
    colored by threshold: normal below soft threshold, warning at/above soft
    threshold, error at/above 90%.
  - **TTY / no-SVG fallback**: Pie-graph glyph with distinct context face and
    compact `C` label (`○C`, `◔C`, `◑C`, `◕C`, `●C`), using the same
    threshold faces.
  - Hover shows exact numbers: context used / window (%), whether
    provider-reported or estimated, last-turn input/cache-read/output,
    cumulative session tokens, estimated cost (when model `:cost` rates exist),
    and tool-turn count (`N/limit`).
  - Click invokes `benedict-chat-compact`.

## 3. Compaction-accurate context statistics and budget threshold

### 3.1 Context calculation

`benedict-budget-context-stats` computes current context occupancy for a
session:

1. Inspect the reconstructed post-compaction path
   (`benedict-compact-context-path`).
2. If an assistant entry with `:usage` appears **after** the most recent
   compaction summary on that path, use the latest such entry's provider-reported
   tokens: `used = input + cache-read + cache-write + output` (`:source 'provider`).
3. Otherwise (fresh session, or immediately after compaction before a new
   assistant turn completes), compute `benedict-budget-estimate` over the
   reconstructed context path (`:source 'estimate`). This guarantees the ring
   drops immediately when compaction finishes.

### 3.2 Flexible soft budget threshold

`benedict-budget-soft-ratio` (retained for backward compatibility) accepts
either:
- A **float** in `(0.0, 1.0]` representing a fraction of the model's context
  window (e.g. `0.7`), or
- A **positive integer** (`>= 1`) representing an explicit token count (e.g.
  `120000`).

Both the budget soft-warning guard and the header-line context ring warning
color consult the same resolved token threshold.

## 4. AI Gateway 8-level reasoning controls

- Expand `providers/benedict-provider-vercel.el` so reasoning-capable models
  (`:reasoning-p t`) advertise all 8 AI SDK 7 reasoning levels:
  `(provider-default none minimal low medium high xhigh max)`.
- Update `api/benedict-api-openai-responses.el` so `'provider-default` omits
  `:reasoning` from the serialized request body, while `none`, `minimal`,
  `low`, `medium`, `high`, `xhigh`, and `max` serialize as
  `:reasoning (:effort "<level>")`.

## 5. Reopening a closed session

- `benedict-chat-reopen` reopens a closed stored session from its chat buffer
  by resuming its sealed tip under the session's current model and project
  root, rebinding the chat buffer to the newly live session, rebuilding the
  transcript/header, and transitioning status from closed back to idle.

## 6. Magit-style compose buffer and editable queued messages

### 6.1 Kernel queue primitives (`core/benedict-session.el`)

- Each queued steer or follow-up item carries a stable opaque ID.
- Public inspection and mutation functions:
  - `benedict-session-queue-list (session)` → ordered list of plists
    `(:id ID :kind steer|follow-up :content CONTENT)`.
  - `benedict-session-queue-count (session)` → plist `(:steer N :follow-up M :total (+ N M))`.
  - `benedict-session-queue-apply (session edits)` → applies edits (update
    content, change kind, drop, join) by item ID against the still-pending
    queues; items already drained by the reducer are safely ignored and never
    re-inserted.
- New observation hook `benedict-queue-change-functions`, called with
  `(SESSION)` whenever items are enqueued, modified, dropped, joined, or
  drained.

### 6.2 Compose buffer (`benedict-chat-compose`)

- Default interactive affordance for sending messages (`C-c C-s` opens a
  dedicated compose buffer `*benedict-compose: <id>*` in
  `benedict-chat-compose-mode`).
- Keybindings mirror `git-commit` / Magit:
  - `C-c C-c`: Submit to the session (or enqueue when busy) and close the
    compose buffer.
  - `C-c C-k`: Cancel and discard draft.
- `benedict-chat-send` remains available for programmatic callers and quick
  minibuffer send (e.g. `C-u C-c C-s` or `M-x benedict-chat-send`).

### 6.3 Editable queued-messages buffer (`benedict-chat-edit-queue`)

- Reuses the same Magit-style commit/cancel interaction (`C-c C-c` applies
  changes to still-pending queue items, `C-c C-k` cancels).
- Displays all pending steer and follow-up items as delimited editable blocks
  identified by their stable IDs.
- Provides explicit commands for:
  - Editing message text in place
  - **Dropping** the item at point (`C-c C-d`)
  - **Joining** the item at point with the next item (`C-c C-j`)
  - **Toggling** an item between `steer` and `follow-up` (`C-c C-t`)
- If the agent drains an item while the user is editing, `C-c C-c` applies
  edits only to items still queued and reports any already-drained items in the
  echo area without erroring or re-queuing them.
