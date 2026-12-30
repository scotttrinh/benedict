;; -*- no-byte-compile: t; lexical-binding: t; -*-
;;; tools/benedict/packages.el
;; Generated from packages/benedict-packages.el by scripts/generate-recipes.el.
;; Do not edit by hand.

(package! vui
  :recipe (:host github :repo "d12frosted/vui.el")
  :pin "9101db52a29c4276b45f85e63924008f0e41c39c")

(package! benedict
  :recipe (:host github :repo "scotttrinh/benedict" :branch "first-release"
           :files ("core/benedict.el"
                   "core/benedict-message.el"
                   "core/benedict-schema.el"
                   "core/benedict-tool.el"
                   "core/benedict-provider.el"
                   "core/benedict-session.el"
                   "core/benedict-core.el"
                   "docs/extending-benedict.org")))

(package! benedict-transport
  :recipe (:host github :repo "scotttrinh/benedict" :branch "first-release"
           :files ("support/benedict-log.el"
                   "support/benedict-http.el"
                   "support/benedict-transport.el")))

(package! benedict-eval
  :recipe (:host github :repo "scotttrinh/benedict" :branch "first-release"
           :files ("ext/benedict-eval.el")))

(package! benedict-recovery
  :recipe (:host github :repo "scotttrinh/benedict" :branch "first-release"
           :files ("ext/benedict-recovery.el")))

(package! benedict-approvals
  :recipe (:host github :repo "scotttrinh/benedict" :branch "first-release"
           :files ("ext/benedict-approvals.el")))

(package! benedict-introspect
  :recipe (:host github :repo "scotttrinh/benedict" :branch "first-release"
           :files ("ext/benedict-introspect.el")))

(package! benedict-retry
  :recipe (:host github :repo "scotttrinh/benedict" :branch "first-release"
           :files ("ext/benedict-retry.el"
                   "ext/benedict-retry-http.el")))

(package! benedict-store
  :recipe (:host github :repo "scotttrinh/benedict" :branch "first-release"
           :files ("ext/benedict-store.el")))

(package! benedict-compact
  :recipe (:host github :repo "scotttrinh/benedict" :branch "first-release"
           :files ("ext/benedict-compact.el")))

(package! benedict-budget
  :recipe (:host github :repo "scotttrinh/benedict" :branch "first-release"
           :files ("ext/benedict-budget.el")))

(package! benedict-artifacts
  :recipe (:host github :repo "scotttrinh/benedict" :branch "first-release"
           :files ("ext/benedict-artifacts.el")))

(package! benedict-process
  :recipe (:host github :repo "scotttrinh/benedict" :branch "first-release"
           :files ("ext/benedict-process.el")))

(package! benedict-project
  :recipe (:host github :repo "scotttrinh/benedict" :branch "first-release"
           :files ("ext/benedict-project.el"
                   "ext/benedict-skills.el")))

(package! benedict-files
  :recipe (:host github :repo "scotttrinh/benedict" :branch "first-release"
           :files ("ext/benedict-files.el")))

(package! benedict-models
  :recipe (:host github :repo "scotttrinh/benedict" :branch "first-release"
           :files ("ext/benedict-models.el")))

(package! benedict-headless
  :recipe (:host github :repo "scotttrinh/benedict" :branch "first-release"
           :files ("ui/benedict-headless.el")))

(package! benedict-ui
  :recipe (:host github :repo "scotttrinh/benedict" :branch "first-release"
           :files ("ui/benedict-chat-widgets.el"
                   "ui/benedict-chat-blocks.el"
                   "ui/benedict-chat-render.el"
                   "ui/benedict-chat.el"
                   "ui/benedict-ui.el")))

(package! benedict-distro
  :recipe (:host github :repo "scotttrinh/benedict" :branch "first-release"
           :files ("distro/benedict-distro.el")))

(when (modulep! +vercel)
  (package! benedict-auth
    :recipe (:host github :repo "scotttrinh/benedict" :branch "first-release"
             :files ("support/benedict-auth.el")))

  (package! benedict-api
    :recipe (:host github :repo "scotttrinh/benedict" :branch "first-release"
             :files ("api/benedict-api-transform.el"
                     "api/benedict-api-stream.el"
                     "api/benedict-api.el")))

  (package! benedict-openai-responses
    :recipe (:host github :repo "scotttrinh/benedict" :branch "first-release"
             :files ("api/benedict-api-openai-responses.el"
                     "api/benedict-openai-responses.el")))

  (package! benedict-vercel
    :recipe (:host github :repo "scotttrinh/benedict" :branch "first-release"
             :files ("providers/benedict-provider-vercel.el"
                     "providers/benedict-vercel.el"))))
