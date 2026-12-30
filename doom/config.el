;;; tools/benedict/config.el -*- lexical-binding: t; -*-

(when (modulep! +vercel)
  (after! benedict-chat
    (require 'benedict-vercel)))

(after! benedict-chat
  (map! :map benedict-chat-mode-map
        :n "gr" #'benedict-chat-revert))
