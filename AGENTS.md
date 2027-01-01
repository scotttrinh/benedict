# Project commands

- Run all tests: `nix run .#test`
- Run one test file: `nix run .#test -- test/path-to-some-file.el`
- Run multiple test files: `nix run .#test -- test/path-one.el test/path-two.el`
- Run lints: `nix run .#lint`
- Exercise a real provider: `nix run .#live`

`nix run .#test` is offline and credential-free, and every suite in it runs
unconditionally — no skips, no tags, no environment probes. Anything needing a
key is a script under `scripts/`, run by `nix run .#live`.

## Source of truth

Public docstrings describe extension contracts. Behavior tests protect the
observable invariants, including cancellation, persistence and package isolation.
Keep both up to date when changing behavior. Retired specs and plans live in
Git history; don't restore them as dependencies of the code or documentation.

## Layout

Subdirectories are added to `load-path` by `Eask`'s
`load-paths` directive; file name prefixes stay globally unique, so the layout
is organizational rather than semantic.

```
core/       benedict.el, -message, -session, -tool, -provider, -core, -schema
support/    benedict-http.el, benedict-auth.el, benedict-log.el
api/        wire protocol adapters
providers/  service catalog entries
ext/        distro extensions (store, eval, files, approvals, ...)
ui/         chat frontend and render components
distro/     aggregate package entry point (no implementation policy)
packages/   first-party package artifact manifest
skills/     agent-facing skill files
test/       ERT suites
```

Dependency direction is strictly downward: no `core/` file may `require` a file
from `support/`, `api/`, `providers/`, `ext/`, or `ui/`. This is enforced by
`test/benedict-boundaries-test.el`, which checks `require` across layers and
also prohibits kernel declarations and autoloads for higher packages.

Within `core/`, the graph is `benedict.el` (a leaf) ← `benedict-message.el`,
`benedict-schema.el` ← `benedict-tool.el`, `benedict-provider.el` ←
`benedict-session.el` ← `benedict-core.el`. The hook variables live in
`benedict-session.el` rather than with the reducer that fires them so
extensions can subscribe without loading the reducer.

## Tests

`test/test-helper.el` carries the shared fixtures. The reducer and the fake
provider both defer through `benedict-core-defer-function`, so
`benedict-test-with-manual-defer` takes both off the wall clock —
`benedict-test-step` runs one transition, `benedict-test-drain` runs to
quiescence and fails loudly on a runaway. Prefer that over timers and `sit-for`;
a state machine test that depends on timing is not testing the state machine.

Wrap anything that registers a tool, a provider, or a global hook in
`benedict-test-with-clean-registries`. Those registries are global, so a test
that leaves one dirty changes what the next test means. `benedict-test-with-run`
combines this isolation with manual deferral. `benedict-test-with-stored-session`
also creates and closes a stored session; drain it before leaving the fixture.
`benedict-test-with-chat` manages attachment and buffer cleanup, not registries.

## Coding style

- Headers & lexical-binding
  - All files start with `-*- lexical-binding: t; -*-`.
  - Provide a clear package header and `provide` symbol.
- Namespaces
  - Public functions: `module-name-...`; internal helpers: `module-name--...`.
  - Group functionality that changes together into logical modules with loose
    coupling between modules.
- Keep the kernel and headless packages compatible with Emacs 29.1+. The chat
  UI, distro, and development shell require Emacs 31.1+ for `markdown-ts-mode`.
  The Nix suite uses Emacs 31.1 and does not exercise the 29.1 floor.
- Autoloads & load order
  - Put autoload cookies in the package that owns the command. Never add
    first-party UI or distro autoloads to the kernel.
  - Libraries may `(require 'benedict)` for shared defs (defgroup, root error).
    `core/benedict.el` itself is a leaf and requires nothing from the project.

## Docstrings are load-bearing

`describe-function` and `describe-variable` are the API
documentation — the agent reads them instead of a docs directory, so they can
never drift. Concretely:

- Every public function, hook variable, and struct slot needs a docstring
  written for an agent reading it cold.
- Use `cl-defstruct` slot `:documentation`; it appends to the generated
  accessor docstring.
- Hook variable docstrings state the exact calling convention and what return
  values mean.
- Any function that mutates its arguments says so in its first sentence.
- Any function that signals names the condition.

## Commit/PR messaging

- Prefer messages that explain the "why" more than the "what".
- Group changes by phase/task; avoid mixing planning docs with code changes
  unless directly related.

## Example repos

`./example-repos/` holds symlinks to reference sources (gitignored, may be
absent):

- `emacs` — the user's Doom straight repos. `org-mode` in particular uses many
  patterns similar to ours.
- `pi-mono` — pi, a reference agent harness.
