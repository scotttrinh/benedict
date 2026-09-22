(:format 1
 :session-id "milestone-a-sanitized"
 :images ((:id "image-1" :entrypoint benedict-distro-new-project-session)
          (:id "image-2" :entrypoint benedict-chat-resume-project-session
           :fresh-distro-load t))
 :structured-edit
 (:tool write-file :path "dogfood-extension.el" :identity "missing"
  :result-diff "--- /dev/null\n+++ dogfood-extension.el\n+;;; dogfood-extension.el --- Dogfood fixture  -*- lexical-binding: t; -*-\n+(provide 'dogfood-extension)\n")
 :processes
 ((:job-id 1 :argv ("nix" "run" ".#test") :state exited :exit-code 0
   :output "test-output.txt")
  (:job-id 2 :argv ("nix" "run" ".#lint") :state exited :exit-code 0
   :output "lint-output.txt"))
 :switch (:role note :from "fake/dogfood-a" :to "fake/dogfood-b"
          :workspace-model "fake/dogfood-b")
 :resume (:image "image-2" :model "fake/dogfood-b" :issues nil)
 :continuation (:user "Continue on the switched model."
                :assistant "Continued after restart."
                :origin (:provider fake :api fake :model "dogfood-b")))
