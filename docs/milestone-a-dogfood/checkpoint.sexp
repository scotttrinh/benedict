(:format 1 :generated-by "scripts/milestone-a-dogfood.el" :session-id "sanitized" :images ((:id "image-1") (:id "image-2" :separate-process t)) :structured-edit (:tool write-file :path "dogfood-extension.el" :disk-match t :result-diff "(:path \"<work>/project/dogfood-extension.el\" :changed t :changed-paths (\"<work>/project/dogfood-extension.el\") :disk-identity \"66e766ee5fef180c97b67d59c42300e43525f712b9ec063f4f7c7197d36bd8d5\" :dirty-visitors nil :diff \"--- <work>/project/dogfood-extension.el
+++ <work>/project/dogfood-extension.el
@@ character 0 @@
-
+;;; dogfood-extension.el --- Dogfood fixture  -*- lexical-binding: t; -*-
(provide 'dogfood-extension)
;;; dogfood-extension.el ends here
\")") :processes ((:job-id "job-1" :command ("nix" "run" ".#test") :status exited :exit-status 0 :stdout-artifact "job-1-stdout.log" :stderr-artifact "job-1-stderr.log" :stdout "............................................................................................................................................................................................................................................................................................................................................................................................................................................................................................................................................................................................................................................

Ran 620 tests in 18.624 seconds
" :stderr "warning: Git tree '<repo>/' has uncommitted changes

Branch 1/2

logged 7

before the evaluation
during

~/.eask/30.2/elpa/ert-runner-20231110.1358/ert-runner.elc: Warning: argument ‘_request’ not left unused
~/.eask/30.2/elpa/ert-runner-20231110.1358/ert-runner.elc: Warning: argument ‘_model’ not left unused
") (:job-id "job-2" :command ("nix" "run" ".#lint") :status exited :exit-status 0 :stdout-artifact "job-2-stdout.log" :stderr-artifact "job-2-stderr.log" :stdout "" :stderr "warning: Git tree '<repo>/' has uncommitted changes
`core/benedict.el` with checkdoc (0.6.2)
No issues found

`core/benedict-core.el` with checkdoc (0.6.2)
No issues found

`core/benedict-message.el` with checkdoc (0.6.2)
No issues found

`core/benedict-provider.el` with checkdoc (0.6.2)
No issues found

`core/benedict-schema.el` with checkdoc (0.6.2)
No issues found

`core/benedict-session.el` with checkdoc (0.6.2)
No issues found

`core/benedict-tool.el` with checkdoc (0.6.2)
No issues found

`support/benedict-auth.el` with checkdoc (0.6.2)
No issues found

`support/benedict-http.el` with checkdoc (0.6.2)
No issues found

`support/benedict-log.el` with checkdoc (0.6.2)
No issues found

`support/benedict-transport.el` with checkdoc (0.6.2)
No issues found

`api/benedict-api-openai-responses.el` with checkdoc (0.6.2)
No issues found

`api/benedict-api-stream.el` with checkdoc (0.6.2)
No issues found

`api/benedict-api-transform.el` with checkdoc (0.6.2)
No issues found

`api/benedict-api.el` with checkdoc (0.6.2)
No issues found

`api/benedict-openai-responses.el` with checkdoc (0.6.2)
No issues found

`providers/benedict-fake.el` with checkdoc (0.6.2)
No issues found

`providers/b")) :switch (:from "fake/dogfood-a" :to "fake/dogfood-b") :resume (:image "image-2" :directory "project" :model "fake/dogfood-b" :issues nil :assistant "Continued after restart." :origin (:provider fake :api fake :model "dogfood-b")))
