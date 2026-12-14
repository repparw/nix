{
  inputs,
  pkgs,
  ...
}:
{
  imports = [
    (inputs.git-hooks.flakeModule or { })
  ];

  perSystem =
    { config, pkgs, ... }:
    let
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
              entry = pkgs.lib.getExe (
                pkgs.writeShellApplication {
                  name = "format-hook";
                  runtimeInputs = [ pkgs.git ];
                  text = ''
                    cd "$(git rev-parse --show-toplevel)"

                    staged=()
                    while IFS= read -r -d "" file; do
                      [ -n "$file" ] || continue
                      if [ -f "$file" ] && [ ! -L "$file" ]; then
                        staged+=("$file")
                      fi
                    done < <(git diff --cached --name-only -z --diff-filter=ACMR)
                    wait "$!"

                    if [ "''${#staged[@]}" -eq 0 ]; then
                      exit 0
                    fi

                    declare -A unstaged_before=()
                    while IFS= read -r -d "" file; do
                      [ -n "$file" ] || continue
                      unstaged_before["$file"]=1
                    done < <(git diff --name-only -z)
                    wait "$!"

                    declare -A hash_before=()
                    for file in "''${staged[@]}"; do
                      hash_before["$file"]="$(git hash-object -- "$file")"
                    done

                    ${pkgs.lib.getExe config.formatter} --tree-root . --walk filesystem --no-cache -- "''${staged[@]}"

                    partially_staged=()
                    for file in "''${staged[@]}"; do
                      hash_after="$(git hash-object -- "$file")"
                      if [ "$hash_after" = "''${hash_before[$file]}" ]; then
                        continue
                      fi
                      if [ -n "''${unstaged_before[$file]+x}" ]; then
                        partially_staged+=("$file")
                      else
                        git add -- "$file"
                      fi
                    done

                    if [ "''${#partially_staged[@]}" -ne 0 ]; then
                      {
                        echo "format: partially staged files were formatted on disk but not re-staged:"
                        printf "  %s\n" "''${partially_staged[@]}"
                        echo "Review the working-tree changes and re-stage them manually with git add before committing."
                      } >&2
                      exit 1
                    fi
                  '';
                }
              );
              language = "system";
              pass_filenames = false;
              require_serial = true;
              before = [ "write-flake" ];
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
                    set -euo pipefail
                    cd "$(git rev-parse --show-toplevel)"
                    if nix --extra-experimental-features 'nix-command flakes' run .#write-flake 2>/dev/null; then
                      git add flake.nix
                    else
                      echo "write-flake: failed to run nix (offline sandbox?). Skipping flake.nix regeneration."
                    fi
                  '';
                }
              )}";
              language = "system";
              pass_filenames = false;
              files = "\\.nix$";
            };
          };
        };
      };

      checks.worktree-bootstrap-guard = pkgs.runCommand "check-worktree-bootstrap-guard" { } ''
        set -euo pipefail
        repo_post_checkout="$TMPDIR/post-checkout"

        expect_install() {
          if ${shouldInstallBootstrap}; then
            return 0
          fi
          echo "Expected to install bootstrap: $repo_post_checkout" >&2
          exit 1
        }
        expect_preserve() {
          if ${shouldInstallBootstrap}; then
            echo "Foreign post-checkout hook would be overwritten" >&2
            exit 1
          fi
        }

        # Absent and dangling targets are safe to replace.
        expect_install
        ln -s "$TMPDIR/no-longer-exists" "$repo_post_checkout"
        test -L "$repo_post_checkout"
        test ! -e "$repo_post_checkout"
        expect_install

        # A live, foreign hook must be preserved.
        rm "$repo_post_checkout"
        printf '#!/bin/sh\necho foreign\n' > "$repo_post_checkout"
        expect_preserve

        # Owned hooks can be refreshed, including through a valid symlink.
        printf '%s\n' ${pkgs.lib.escapeShellArg bootstrapMarker} > "$repo_post_checkout"
        expect_install
        mv "$repo_post_checkout" "$TMPDIR/managed-hook"
        ln -s "$TMPDIR/managed-hook" "$repo_post_checkout"
        expect_install
        touch "$out"
      '';

      packages.convco-ci = pkgs.convco;

      devShells.default = pkgs.mkShell {
        nativeBuildInputs = [
          config.pre-commit.settings.package
          pkgs.opentofu
        ];
        shellHook = ''
          ${config.pre-commit.installationScript}
          if repo_hooks_common_dir="$(${pkgs.lib.getExe pkgs.git} rev-parse --path-format=absolute --git-common-dir 2>/dev/null)"; then
            ${pkgs.lib.getExe pkgs.git} config --local core.hooksPath "$repo_hooks_common_dir/hooks"
            repo_post_checkout="$repo_hooks_common_dir/hooks/post-checkout"
            if ${shouldInstallBootstrap}; then
              ${pkgs.lib.getExe' pkgs.nix "nix-store"} --add-root "$repo_post_checkout" --indirect --realise ${worktreeBootstrap} >/dev/null
            else
              echo "Preserving existing post-checkout hook: $repo_post_checkout" >&2
            fi
          fi
        '';
      };
    };
}
