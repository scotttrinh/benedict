# Benedict

Benedict is an agent runtime and project chat for Emacs. It can inspect a project,
propose edits, run tests with approval, and resume a durable conversation. The
kernel is independently installable; the distro assembles the coding workflow.

## Install the candidate

These instructions build the current checkout's `0.1.0` artifacts; they do not
assume a published package archive. The chat UI and distro declare Emacs 31.1
or newer and require `vui` 1.3.0. The kernel and other headless artifacts declare
Emacs 29.1 or newer. The offline Nix suite exercises Emacs 31.1, **not** the
29.1 floor; that floor remains unverified and must be qualified before release.
A system `curl` executable must be on Emacs's `exec-path` for gateway requests.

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
                  benedict-workspace benedict-models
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
The project artifact contains both the `benedict-project` and `benedict-skills`
libraries; there is no separate skills artifact. Instructions and skills work
without a store or writer. When compaction is installed, project context uses its
validated history reconstruction. `benedict-models` can also be installed with its
kernel, transport and retry dependencies without installing a workspace.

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
including nil. Configure with `coding` (the default), `coding-with-eval`, or an
ordinary session function such as `(lambda (session) (benedict-distro-coding
session) ...)`. The functions `benedict-distro-coding` and
`benedict-distro-coding-with-eval` may also be composed directly.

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

The existing project-chat launch still uses workspace assembly until phase E of
PLAN-003. Its live registry is separate from the store lifecycle registry: do
not open the same conversation through both APIs in one Emacs image. The old
workspace path still reconstructs its recorded configuration; the store API
does not.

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
   to investigate a failing test, propose a fix, and run the test. While a run
   is active, another submission queues steering. The header shows the project,
   model and activity.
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
   or restore grants, and does not undo project changes. The current workspace
   launcher suggests the last model switch on the selected branch; if unavailable,
   its recovery UI offers a replacement.

The default `coding` profile offers `artifact-read`, `describe`, `edit-file`,
`list-skills`, `load-skill`, `process-cancel`, `process-inspect`, `process-start`,
`process-wait`, `read-file`, `read-skill-resource`, `search`, and `write-file`.
It does not include `eval-elisp`. The finite tool-turn budget defaults to 20;
after that stop, submit new user input with `C-c C-s` to continue. A retry
alone does not reset it. Context estimates are available via
`benedict-budget-session-estimate` and are not exact provider token counts;
chat warns at the threshold instead of displaying routine estimates. Its header
shows provider-reported usage separately when available. Use `C-c C-k` for manual
compaction, or start a fresh session or choose a
larger model (`C-c C-m`) if the hard context budget is exhausted.

## Local profiles

Register a named profile in your init file after requiring the distro. This
example offers only introspection and creates a chat using that profile; it does
not modify Benedict:

```elisp
(benedict-workspace-register-tool-profile
 'my-restricted (lambda () '(describe)))

(defun my-benedict-restricted-chat ()
  (interactive)
  (let* ((directory (read-directory-name "Project directory: " default-directory nil t))
         (model (benedict-models-read "Model: "))
         (workspace (benedict-distro-new-project-session
                     :directory directory :model model :tool-profile 'my-restricted)))
    (pop-to-buffer
     (benedict-chat-for-session (benedict-workspace-session workspace)))))
```

Run `M-x my-benedict-restricted-chat`. To opt into eval instead, use the same
constructor with `:tool-profile 'coding-with-eval`; that profile adds
`eval-elisp` to the coding tools. Review its form and authority before approval.
Profiles are recorded with sessions: keep your local profile registered under
the same name on restart so it can be resolved when resuming. A restricted
profile limits offered tools, not the authority of other Emacs code.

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
