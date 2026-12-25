{
  inputs,
  ...
}:
{
  imports = [
    (inputs.git-hooks.flakeModule or { })
  ];

  perSystem =
    { config, pkgs, ... }:
    let
      commentPython = pkgs.python3.withPackages (ps: [ ps.ast-grep-py ]);
      agentDocsPython = pkgs.python3.withPackages (ps: [ ps.pyyaml ]);
      bootstrapMarker = "# Managed by modules/git-hooks.nix: worktree bootstrap";
      # [ ! -e ] is true for both absent paths and dangling symlinks.
      # Preserve existing, readable foreign hooks.
      shouldInstallBootstrap = "[ ! -e \"$repo_post_checkout\" ] || ${pkgs.lib.getExe pkgs.gnugrep} -qFx ${pkgs.lib.escapeShellArg bootstrapMarker} \"$repo_post_checkout\"";
      worktreeBootstrap = pkgs.writeShellScript "nix-worktree-bootstrap" ''
        ${bootstrapMarker}
        set -euo pipefail
        if [ "''${3:-0}" != 1 ] || [ ! -f flake.nix ] || [ -f .pre-commit-config.yaml ]; then
          exit 0
        fi

        while IFS= read -r variable; do
          unset "$variable"
        done < <(${pkgs.lib.getExe pkgs.git} rev-parse --local-env-vars)

        echo "Initializing Nix worktree Git hooks in $PWD" >&2
        if ! ${pkgs.lib.getExe pkgs.nix} develop --no-update-lock-file --command true; then
          echo "Worktree created, but hook setup failed. Retry: nix develop --no-update-lock-file --command true" >&2
          exit 1
        fi
        test -f .pre-commit-config.yaml
      '';
    in
    {
      pre-commit = {
        check.enable = false;
        settings = {
          package = pkgs.prek;
          hooks = {
            convco = {
              enable = true;
              package = pkgs.convco;
              entry = pkgs.lib.getExe (
                pkgs.writeShellApplication {
                  name = "convco-hook";
                  text = ''
                    message_file="$1"
                    IFS= read -r subject < "$message_file" || true

                    case "$subject" in
                      flake.lock:\ Update | fixup\!\ * | squash\!\ * | amend\!\ * | Merge\ * | Revert\ \"*)
                        exit 0
                        ;;
                    esac

                    ${pkgs.lib.getExe pkgs.convco} check --from-stdin < "$message_file"
                  '';
                }
              );
            };
            format = {
              enable = true;
              entry = "${pkgs.lib.getExe config.formatter} --tree-root . --walk filesystem --no-cache";
              require_serial = true;
              before = [ "write-flake" ];
              raw.stage_fixed = true;
            };
            no-new-comments = {
              enable = true;
              name = "no-new-comments";
              entry = "${pkgs.lib.getExe commentPython} ${./scripts/check-staged-comments.py}";
              language = "system";
              pass_filenames = false;
              after = [ "format" ];
            };
            agent-docs = {
              enable = true;
              name = "agent-docs";
              entry = "${pkgs.lib.getExe agentDocsPython} ${./scripts/check-agent-docs.py} .";
              language = "system";
              pass_filenames = false;
              files = "^(AGENTS\\.md|docs/.*\\.md|\\.agents/.*\\.md|modules/scripts/check-agent-docs(\\.test)?\\.py)$";
            };
            shellcheck = {
              enable = true;
              # treefmt handles *.sh; retain shebang-detected scripts without that extension.
              excludes = [ "\\.sh$" ];
              types_or = [
                "shell"
                "bash"
              ];
            };
            write-flake = {
              enable = true;
              name = "write-flake";
              entry = "${pkgs.lib.getExe (
                pkgs.writeShellApplication {
                  name = "write-flake-hook";
                  runtimeInputs = [
                    pkgs.nix
                    pkgs.git
                  ];
                  text = ''
                    # Check whole files on both sides for multiline inputs and removed declarations.
                    mapfile -d "" -t paths < <(git diff --cached --no-renames --name-only -z -- '*.nix')
                    (( ''${#paths[@]} )) || exit 0
                    if git rev-parse --verify --quiet HEAD >/dev/null \
                      && git diff --cached --quiet -- flake.nix \
                      && ! git --literal-pathspecs grep -qF --cached flake-file -- "''${paths[@]}" \
                      && ! git --literal-pathspecs grep -qF flake-file HEAD -- "''${paths[@]}"; then
                      exit 0
                    fi

                    nix --extra-experimental-features 'nix-command flakes' run --no-update-lock-file .#write-flake
                    git add flake.nix
                  '';
                }
              )}";
              language = "system";
              pass_filenames = false;
              # prek excludes deleted files from its filename filter.
              always_run = true;
            };
          };
        };
      };

      devShells.default = pkgs.mkShell {
        nativeBuildInputs = [
          config.formatter
          config.pre-commit.settings.package
          pkgs.nixfmt
          pkgs.opentofu
          pkgs.shellcheck
          pkgs.sqlite
        ];
        shellHook = ''
          ${config.pre-commit.installationScript}
          if repo_hooks_common_dir="$(${pkgs.lib.getExe pkgs.git} rev-parse --path-format=absolute --git-common-dir 2>/dev/null)"; then
            if [ "$(${pkgs.lib.getExe pkgs.git} config --local --get core.hooksPath)" != "$repo_hooks_common_dir/hooks" ]; then
              ${pkgs.lib.getExe pkgs.git} config --local core.hooksPath "$repo_hooks_common_dir/hooks"
            fi
            repo_post_checkout="$repo_hooks_common_dir/hooks/post-checkout"
            if [ ! "$repo_post_checkout" -ef ${worktreeBootstrap} ]; then
              if ${shouldInstallBootstrap}; then
                ${pkgs.lib.getExe' pkgs.nix "nix-store"} --add-root "$repo_post_checkout" --indirect --realise ${worktreeBootstrap} >/dev/null
              else
                echo "Preserving existing post-checkout hook: $repo_post_checkout" >&2
              fi
            fi
          fi
        '';
      };
    };
}
