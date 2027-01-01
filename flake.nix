{
  description = "Benedict - Agent in Emacs";

  inputs = {
    nixpkgs.url = "github:nixos/nixpkgs/nixos-unstable";
    flake-utils.url = "github:numtide/flake-utils";
  };

  outputs = { self, nixpkgs, flake-utils }:
    flake-utils.lib.eachDefaultSystem (system:
      let
        pkgs = import nixpkgs { inherit system; };
        grammars = epkgs: epkgs.treesit-grammars.with-grammars (p: [
          p.tree-sitter-markdown
          p.tree-sitter-markdown-inline
        ]);
        vui = epkgs: epkgs.trivialBuild {
          pname = "vui";
          version = "1.3.0";
          src = pkgs.fetchFromGitHub {
            owner = "d12frosted";
            repo = "vui.el";
            rev = "9101db52a29c4276b45f85e63924008f0e41c39c"; # v1.3.0
            hash = "sha256-SyCE3Bo0TC6aU2NxUzl9DmpA+QQXnRwpSJdw6Wu6lvY=";
          };
        };
        emacs = (pkgs.emacsPackagesFor pkgs.emacs).emacsWithPackages (p: [
          (vui p)
          (grammars p)
          p.package-lint
        ]);

        runBatch = name: script:
          pkgs.writeShellScript name ''
            set -euo pipefail
            unset EMACSLOADPATH EMACSNATIVELOADPATH
            ${script}
          '';

      in
      {
        devShells.default = pkgs.mkShell {
          packages = [ emacs pkgs.eask-cli pkgs.git pkgs.ripgrep ];
          EASK_EMACS = "${emacs}/bin/emacs";
          EASK_NONINTERACTIVE = "1";
        };

        apps.test = {
          type = "app";
          program = toString (runBatch "run-tests" ''
            export PATH="${pkgs.ripgrep}/bin''${PATH:+:$PATH}"
            if (( $# == 0 )); then
              set -- test/*-test.el
            fi
            args=()
            for file in "$@"; do args+=(-l "$file"); done
            test_home=$(mktemp -d)
            trap 'rm -rf "$test_home"' EXIT
            export HOME="$test_home" XDG_CONFIG_HOME="$test_home/.config"
            ${emacs}/bin/emacs --batch -q -L test -L packages \
              -l test/test-helper.el "''${args[@]}" -f ert-run-tests-batch-and-exit
          '');
        };

        # Exercises a real provider, with credentials and real costs. Not a test.
        apps.live = {
          type = "app";
          program = toString (runBatch "run-live" ''
            exec ${emacs}/bin/emacs --batch -q \
              -L core -L support -L api -L providers -L ext \
              -l scripts/live-smoke.el -f benedict-live-smoke "$@"
          '');
        };

        apps.lint = {
          type = "app";
          program = toString (runBatch "run-lint" ''
            exec ${emacs}/bin/emacs --batch -q -L packages \
              -l scripts/lint-packages.el -f benedict-package-lint-batch "$@"
          '');
        };

        apps.default = self.apps.${system}.test;
      }
    );
}
