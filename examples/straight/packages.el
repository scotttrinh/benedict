;;; packages.el --- Straight declarations for Benedict  -*- lexical-binding: t; -*-
;; Generated from packages/benedict-packages.el by scripts/generate-recipes.el.
;; Copy all declarations for the full distro + Vercel provider, or any valid
;; dependency subset (for example, just `benedict' for the headless kernel).

;; vui v1.3.0 (9101db52a29c4276b45f85e63924008f0e41c39c)
(straight-use-package
 '(vui :type git :host github :repo "d12frosted/vui.el"))

(straight-use-package
 '(benedict :type git :host github :repo "scotttrinh/benedict" :branch "first-release"
   :files ("core/benedict.el"
           "core/benedict-message.el"
           "core/benedict-schema.el"
           "core/benedict-tool.el"
           "core/benedict-provider.el"
           "core/benedict-session.el"
           "core/benedict-core.el"
           "docs/extending-benedict.org")))

(straight-use-package
 '(benedict-transport :type git :host github :repo "scotttrinh/benedict" :branch "first-release"
   :files ("support/benedict-log.el"
           "support/benedict-http.el"
           "support/benedict-transport.el")))

(straight-use-package
 '(benedict-eval :type git :host github :repo "scotttrinh/benedict" :branch "first-release"
   :files ("ext/benedict-eval.el")))

(straight-use-package
 '(benedict-recovery :type git :host github :repo "scotttrinh/benedict" :branch "first-release"
   :files ("ext/benedict-recovery.el")))

(straight-use-package
 '(benedict-approvals :type git :host github :repo "scotttrinh/benedict" :branch "first-release"
   :files ("ext/benedict-approvals.el")))

(straight-use-package
 '(benedict-introspect :type git :host github :repo "scotttrinh/benedict" :branch "first-release"
   :files ("ext/benedict-introspect.el")))

(straight-use-package
 '(benedict-retry :type git :host github :repo "scotttrinh/benedict" :branch "first-release"
   :files ("ext/benedict-retry.el"
           "ext/benedict-retry-http.el")))

(straight-use-package
 '(benedict-store :type git :host github :repo "scotttrinh/benedict" :branch "first-release"
   :files ("ext/benedict-store.el")))

(straight-use-package
 '(benedict-compact :type git :host github :repo "scotttrinh/benedict" :branch "first-release"
   :files ("ext/benedict-compact.el")))

(straight-use-package
 '(benedict-budget :type git :host github :repo "scotttrinh/benedict" :branch "first-release"
   :files ("ext/benedict-budget.el")))

(straight-use-package
 '(benedict-artifacts :type git :host github :repo "scotttrinh/benedict" :branch "first-release"
   :files ("ext/benedict-artifacts.el")))

(straight-use-package
 '(benedict-process :type git :host github :repo "scotttrinh/benedict" :branch "first-release"
   :files ("ext/benedict-process.el")))

(straight-use-package
 '(benedict-project :type git :host github :repo "scotttrinh/benedict" :branch "first-release"
   :files ("ext/benedict-project.el"
           "ext/benedict-skills.el")))

(straight-use-package
 '(benedict-files :type git :host github :repo "scotttrinh/benedict" :branch "first-release"
   :files ("ext/benedict-files.el")))

(straight-use-package
 '(benedict-models :type git :host github :repo "scotttrinh/benedict" :branch "first-release"
   :files ("ext/benedict-models.el")))

(straight-use-package
 '(benedict-headless :type git :host github :repo "scotttrinh/benedict" :branch "first-release"
   :files ("ui/benedict-headless.el")))

(straight-use-package
 '(benedict-ui :type git :host github :repo "scotttrinh/benedict" :branch "first-release"
   :files ("ui/benedict-chat-widgets.el"
           "ui/benedict-chat-blocks.el"
           "ui/benedict-chat-render.el"
           "ui/benedict-chat.el"
           "ui/benedict-ui.el")))

(straight-use-package
 '(benedict-distro :type git :host github :repo "scotttrinh/benedict" :branch "first-release"
   :files ("distro/benedict-distro.el")))

;; Optional: Vercel AI Gateway provider
(straight-use-package
 '(benedict-auth :type git :host github :repo "scotttrinh/benedict" :branch "first-release"
   :files ("support/benedict-auth.el")))

(straight-use-package
 '(benedict-api :type git :host github :repo "scotttrinh/benedict" :branch "first-release"
   :files ("api/benedict-api-transform.el"
           "api/benedict-api-stream.el"
           "api/benedict-api.el")))

(straight-use-package
 '(benedict-openai-responses :type git :host github :repo "scotttrinh/benedict" :branch "first-release"
   :files ("api/benedict-api-openai-responses.el"
           "api/benedict-openai-responses.el")))

(straight-use-package
 '(benedict-vercel :type git :host github :repo "scotttrinh/benedict" :branch "first-release"
   :files ("providers/benedict-provider-vercel.el"
           "providers/benedict-vercel.el")))
