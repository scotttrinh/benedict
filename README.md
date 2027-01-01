# Benedict

Benedict is an agent runtime and project chat for Emacs. It can inspect a project,
propose edits, run tests with approval, and resume a durable conversation. The
kernel is independently installable; the distro assembles the coding workflow.

## Install the candidate

These instructions build the current checkout's `0.1.0` artifacts; they do not
assume a published package archive. **Build and update all installed Benedict
packages from the same revision.** The candidate version is shared across
commits, so `package.el` cannot detect a stale kernel or store. Remove older
candidate builds before reinstalling, and restart Emacs after updating.

The chat UI and distro declare Emacs 31.1
or newer and require `vui` 1.3.0. The kernel and other headless artifacts declare
Emacs 29.1 or newer. The offline Nix suite exercises Emacs 31.1, **not** the
29.1 floor; that floor remains unverified and must be qualified before release.
A system `curl` executable must be on Emacs's `exec-path` for gateway requests.

### Doom and Straight

Benedict ships a [Doom module](doom/) whose [`packages.el`](doom/packages.el) is
generated from [`packages/benedict-packages.el`](packages/benedict-packages.el)
so Straight installs each split package from one shared clone using its real
`Package-Requires` headers:

1. Copy or symlink `doom/` to `$DOOMDIR/modules/tools/benedict/`.
2. Enable it under `:tools` in `$DOOMDIR/init.el`:
   - `benedict` installs the distro without a provider.
   - `(benedict +vercel)` also installs and registers `benedict-vercel` when
     `benedict-chat` loads.
3. Run `doom sync` and restart Emacs.

For non-Doom Straight setups, copy the generated declarations from
[`examples/straight/packages.el`](examples/straight/packages.el) — either the
full set or any valid dependency subset (such as just `benedict` for the
headless kernel). Regenerate both files after changing
`packages/benedict-packages.el` with:

```sh
emacs -Q --batch -L packages -l scripts/generate-recipes.el \
  -f benedict-recipes-generate
```

[Check the Doom module offline](scripts/check-straight.el) with local copies of
Doom, Straight and `vui`. The packaging suite verifies that the generated files
stay in sync with the manifest.

### Split packages

From the checkout, build the tarballs (requires `tar`):

```sh
emacs -Q --batch -L packages -l scripts/build-packages.el \
  -f benedict-package-build-all dist
```

Obtain the `vui` v1.3.0 source separately, for example:

```sh
curl -L https://github.com/d12frosted/vui.el/archive/refs/tags/v1.3.0.tar.gz -o /tmp/vui-1.3.0.tar.gz
mkdir -p /tmp/benedict-vui
tar -xzf /tmp/vui-1.3.0.tar.gz -C /tmp/benedict-vui
```

In Emacs, evaluate the following, changing both paths to absolute paths on your
machine. It installs the local source directory and then the first-party
artifacts in dependency order with `package.el`. The separate `benedict-vercel`
package is included; the distro does not load a provider for you.

```elisp
(require 'package)
(package-initialize)
(package-install-file "/tmp/benedict-vui/vui.el-1.3.0/")
(let ((dist "/absolute/path/to/benedict/dist/"))
  (dolist (name '(benedict benedict-transport benedict-auth benedict-api
                  benedict-openai-responses benedict-vercel benedict-fake
                  benedict-eval benedict-recovery benedict-approvals
                  benedict-introspect benedict-retry benedict-store
                  benedict-compact benedict-budget benedict-artifacts
                  benedict-process benedict-project benedict-files
                  benedict-models
                  benedict-headless benedict-ui benedict-distro))
    (package-install-file
     (expand-file-name (format "%s-0.1.0.tar" name) dist))))
```

`benedict-fake` is the offline scripted provider used by tests; it is not needed
for the gateway. Install just `benedict-0.1.0.tar` if you only need the kernel;
it does not reserve chat or distro command names. The UI and distro packages
provide their own generated autoloads when activated by `package.el`. The
[extension guide](docs/extending-benedict.org) describes the public APIs.

For projects without persistence, install only `benedict` and `benedict-project`.
The project artifact contains `benedict-project`, `benedict-sources` and
`benedict-skills`; there is no separate skills artifact. Instructions and skills work
without a store or writer. When compaction is installed, project context uses its
validated history reconstruction. `benedict-models` can also be installed with its
kernel, transport and retry dependencies independently of the distro.

Markdown highlighting is optional. Nix supplies the `markdown` and
`markdown-inline` tree-sitter grammars. Outside Nix, install both explicitly
with `M-x markdown-ts-mode-install-parsers` if desired. Without them chat stays
readable as plain text; no separate `markdown-mode` package is needed.

## Store sessions without the distro

Install the `benedict`, `benedict-recovery`, and `benedict-store` artifacts in
that order. The store returns ordinary kernel sessions; the caller supplies the
current model, tools, prompt, and optional setup function. It does not execute
configuration recorded in a transcript.

```elisp
(require 'benedict-store)
(let* ((session (benedict-store-new-session :model my-model :tools my-tools
                                             :system-prompt "Current instructions"))
       (id (benedict-session-id session)))
  (benedict-session-note session "Remember this")
  (benedict-store-close-session session)
  (benedict-store-resume-session id :model my-model :tools my-tools))
```

A live session is reused without reconfiguration. For competing, unsealed, or
uncertain histories, `benedict-store-resume-session` signals
`benedict-store-choice-required` before writing; inspect
`benedict-store-snapshot` and pass the chosen `:tip` to continue. Selecting a
tip acknowledges uncertainty; it does not retry effects or restore grants.
`benedict-store-load` remains read-only, and low-level `benedict-store-open`
continues to create a writer rather than a session. Close a session only when
idle. A setup callback can pair external resources with `:cleanup`, called on
failed setup and retirement; the store also rolls back session hooks and
properties and retires the writer on failure.

## Compose a first-party session

`benedict-distro-new-session` and `benedict-distro-resume-session` return ordinary
stored kernel sessions, without opening chat or contacting a provider. Supply an
already resolved model object (for example, selected with `benedict-models-read`
before construction). `:store-directory` selects the store; `:directory`
selects the project. The current prompt can be replaced with `:system-prompt`,
including nil, a string, or a function of a context plist (`:session`, `:model`,
`:entries`) returning a string or nil. The default is generated per request; its
environment function and coding text are separately customizable as `benedict-distro-environment-prompt-function`
and `benedict-distro-coding-prompt`. Configure with `coding` (the default),
`coding-with-eval`, or an ordinary session function such as `(lambda (session) (benedict-distro-coding
session) ...)`. The functions `benedict-distro-coding` and
`benedict-distro-coding-with-eval` may also be composed directly.

The default prompt reads `$XDG_CONFIG_HOME/benedict/AGENTS.md` (normally
`~/.config/benedict/AGENTS.md`) each request. An explicit system prompt replaces
it. Project `AGENTS.md` files remain scoped to the project and its subdirectories.
Skills are discovered by name in this order: project `.agents/skills/`,
`$XDG_CONFIG_HOME/benedict/skills/`, then `~/.agents/skills/`. Set
`benedict-skills-user-directory` to replace both user directories. Discovery
parses a bounded metadata prefix; loading the instructions is explicit.

On resume, omitted `:directory` retains the saved branch's exact project root,
without rediscovering a newly enclosing project; explicit nil detaches, and a
directory relocates it using current project discovery. A missing root requires
one of those explicit choices before continuation. Detached sessions exclude
historical project rules and skills from provider context, and file targets are
outside the approval root. A historical skill selection is restored only from
its original directory, not a same-named skill in a relocated project. The store
requires an explicit tip for competing or interrupted histories; such a
choice acknowledges unknown outcomes, never restores grants or retries effects.
Close idle sessions with `benedict-store-close-session`.

The project-chat commands use these same store-backed sessions and return the
kernel session. On resume, a live session and its buffer are reused without
prompting for configuration. Otherwise chat inspects uncertain continuations,
asks how to handle a missing project root, and selects a current model before
attaching a writer. Historical profiles, prompts, extensions and grants are never
replayed; old project roots remain readable as legacy data.

## Configure a provider

Put the following in your Emacs init file after package activation:

```elisp
(require 'benedict-distro)
(require 'benedict-vercel)
```

Set `AI_GATEWAY_API_KEY` in the environment **before starting Emacs**, using a
Vercel AI Gateway API key. Do not put the key in a transcript or commit it.
Choose a gateway model in the model prompt. The catalog may be fetched over the
network; if refresh fails, usable cached or built-in models are offered. Actual
provider requests require network access and may incur charges. Merely
installing the distro does not register the gateway.

## Coding in a project

1. From a project buffer, run `M-x benedict-chat-new-project-session`. Confirm
   the directory and choose a provider-prefixed model. The default profile is
   `coding`.
2. In the chat, press `C-c C-s` and enter a request, such as asking the agent
   to investigate a failing test, propose a fix, and run the test. Send it with
   `C-c C-c`, or use `C-u C-c C-s` for a quick minibuffer prompt. While a run
   is active, another submission queues steering; `C-c C-q` edits queued
   messages. The header shows status,
   project, title, model and context use; hover for details or click to act.
3. For a proposed edit or process, activate **Review details** to inspect the
   diff or the working directory and exact command. Choose **Approve once**,
   **Grant for session**, or **Deny**. Review the displayed category, base
   category and target before granting: a session grant can authorize later
   matching operations without another prompt. Grants are image-local and are
   not restored on resume. A file grant takes effect only after the approved
   operation succeeds. Approval is not a sandbox; commands and eval have the
   authority of your Emacs user. A stale edit or changed buffer requires a new
   review.
4. Expand a process result to inspect its output and exit status; where offered,
   use **View full stdout** or **View full stderr** for retained output. You can
   also ask the agent to inspect a job by its displayed job ID. In an assistant
   reply, put point on an existing project-relative `path:line` and press
   `C-c C-o` to visit it. Unsafe or unavailable references are not opened.
5. Use `C-c C-c` to abort. To continue later, start Emacs with the same config
   and run `M-x benedict-chat-resume-project-session`; choose the session. A
   clean tip resumes directly; competing or interrupted histories offer
   inspection and an explicit continuation. Resuming does not replay operations
   or restore grants, and does not undo project changes. Select a current model;
   a missing project root requires relocation, detachment, or cancellation.

The default `coding` profile offers `artifact-read`, `describe`, `edit-file`,
`list-skills`, `load-skill`, `process-cancel`, `process-inspect`, `process-start`,
`process-wait`, `read-file`, `read-skill-resource`, `search`, and `write-file`.
It does not include `eval-elisp`. The finite tool-turn budget defaults to 20;
after that stop, submit new user input with `C-c C-s` to continue. A retry
alone does not reset it. Context estimates are available via
`benedict-budget-session-estimate`. They are corrected by the usage the
provider reported but are not exact counts;
chat adds a warning to the transcript at the threshold. The header's context
ring uses provider-reported usage when available and an estimate otherwise;
hover over it for the breakdown. Use `C-c C-k` for manual
compaction, or start a fresh session or choose a
larger model (`C-c C-m`) if the hard context budget is exhausted or the
provider refuses a request as too large. Benedict does not compact
automatically. A long history may take several summary requests.

## Local profiles

A configuration is an ordinary function of one session. For example:

```elisp
(defun my-benedict-restricted (session)
  (benedict-distro-coding session)
  (setf (benedict-session-tool-selection session) '(describe)))

(defun my-benedict-restricted-chat ()
  (interactive)
  (let ((session (benedict-chat-new-project-session
                  (read-directory-name "Project directory: " default-directory nil t)
                  (benedict-models-read "Model: ") #'my-benedict-restricted)))
    (pop-to-buffer (benedict-chat-for-session session))))
```

For eval, pass `coding-with-eval` as the configuration instead. Review its form
and authority before approval. Supply current configuration again on resume;
restricting offered tools does not limit other Emacs code.

## Development and offline checks

With Nix installed, `nix develop` provides the development Emacs, `vui`, and
both Markdown grammars. Run `nix run .#test` for the offline, credential-free
suite, or `nix run .#test -- test/benedict-packaging-test.el` for the installed
artifact workflows. Run `nix run .#lint` for lint. The installed tests use a
scripted provider in disposable projects, including a failing-to-passing edit,
approval denial, interruption, and restart. `scripts/dev-init.el` is a developer
launcher, **not** an installation recipe. `nix run .#live` calls a real provider
and may cost money; it is separate from the offline suite and is not a substitute
for an interactive installed coding check.
