;;; packages.el --- Doom package declarations  -*- lexical-binding: t; -*-
;; With Emacs 31.1+, copy recipes/benedict-distro to $DOOMDIR/recipes/benedict-distro.
;; Add these declarations to $DOOMDIR/packages.el, run doom sync and restart.
;; For a reproducible install, add :pin to benedict-distro using the same
;; first-release commit as the recipe. This does not register a provider.
(package! vui :recipe (:host github :repo "d12frosted/vui.el")
  :pin "9101db52a29c4276b45f85e63924008f0e41c39c")
(package! benedict-distro
  :recipe (with-temp-buffer
            (insert-file-contents (expand-file-name "recipes/benedict-distro" doom-user-dir))
            (cdr (read (current-buffer)))))
