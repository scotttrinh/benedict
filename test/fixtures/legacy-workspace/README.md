# Synthetic legacy workspace pages

`legacy-workspace.pages/` contains format-2 page records captured from the
pre-refactor writer at commit `28dfcdb59c4ec106f6e1fd5bfad549a06cd6d1a7`
using `scripts/capture-legacy-workspace-fixture.el`. The generator uses the
existing store open, append, snapshot, continue, and close operations; fixed
page names and timestamps make this capture reproducible. It supplies the
legacy workspace configuration shape directly as note metadata, without
assembling or executing a workspace.

Both sealed tips descend from the same synthetic question. Their workspace
notes contain different fictional absolute roots (`/benedict-fixture/alpha/`
and `/benedict-fixture/beta/`), an unavailable profile and model, an old prompt,
and an unknown inert metadata value. All content is invented: there is no real
conversation, credential, or host-derived path. The paths are not expected to
exist. The data is intended for store migration and installed-experience tests;
it does not prescribe today's configuration or grant permissions.

To reproduce, use the commit containing this fixture and its capture script;
its writer is unchanged from `28dfcdb`. Capture to a **new empty private
directory**, not over this fixture:

```sh
out=$(mktemp -d)
nix develop -c emacs --batch -Q -L core -L ext \
  -l scripts/capture-legacy-workspace-fixture.el "$out"
diff -r test/fixtures/legacy-workspace/legacy-workspace.pages \
  "$out/legacy-workspace.pages"
rm -r "$out"
```

Do not regenerate these checked-in bytes after the writer changes. Git does not
preserve private file modes; tests must copy the pages to a private temporary
store and set the copied directory to 0700 and its records to 0600 before
inspection. Never write into the fixture itself.
