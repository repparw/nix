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
      agentDocsPython = pkgs.python3.withPackages (ps: [ ps.pyyaml ]);
      bootstrapMarker = "# Managed by modules/git-hooks.nix: worktree bootstrap";
      # [ ! -e ] is true for both absent paths and dangling symlinks.
      # Preserve existing, readable foreign hooks.
      shouldInstallBootstrap = "[ ! -e \"$repo_post_checkout\" ] || ${pkgs.lib.getExe pkgs.gnugrep} -qFx ${pkgs.lib.escapeShellArg bootstrapMarker} \"$repo_post_checkout\"";
      bootstrapInputs = [
        "flake.nix"
        "flake.lock"
        ".envrc"
        "modules/dendritic.nix"
        "modules/flake-file.nix"
        "modules/git-hooks.nix"
        "modules/scripts/check-agent-docs.py"
      ];
      bootstrapFingerprint = ''
        bootstrap_fingerprint() {
          local dir="$1"
          local f
          for f in ${pkgs.lib.escapeShellArgs bootstrapInputs}; do
            if [ ! -f "$dir/$f" ]; then
              return 1
            fi
          done
          (
            cd "$dir"
            ${pkgs.lib.getExe' pkgs.coreutils "sha256sum"} -- ${pkgs.lib.escapeShellArgs bootstrapInputs}
          ) | ${pkgs.lib.getExe' pkgs.coreutils "sha256sum"} | ${pkgs.lib.getExe' pkgs.coreutils "cut"} -d ' ' -f 1
        }
      '';
      worktreeBootstrap = pkgs.writeShellScript "nix-worktree-bootstrap" ''
        ${bootstrapMarker}
        set -euo pipefail
        if [ "''${3:-0}" != 1 ] || [ ! -f flake.nix ] || [ -f .pre-commit-config.yaml ]; then
          exit 0
        fi

        while IFS= read -r variable; do
          unset "$variable"
        done < <(${pkgs.lib.getExe pkgs.git} rev-parse --local-env-vars)

        ${bootstrapFingerprint}

        seed_direnv() {
          local src_root="$1"
          local expected_fp="$2"
          local src_fp rc rc_name profile_src profile_name profile_target tmp_dir
          [ ! -e "$PWD/.direnv" ] || return 0
          [ -d "$src_root/.direnv" ] || return 0
          src_fp="$(bootstrap_fingerprint "$src_root")" || return 0
          [ "$src_fp" = "$expected_fp" ] || return 0

          rc=""
          for candidate in "$src_root"/.direnv/flake-profile-*.rc; do
            if [ -f "$candidate" ]; then
              rc="$candidate"
              break
            fi
          done
          [ -n "$rc" ] || return 0

          profile_src="''${rc%.rc}"
          [ -L "$profile_src" ] && [ -e "$profile_src" ] || return 0
          profile_target="$(${pkgs.lib.getExe' pkgs.coreutils "readlink"} -f "$profile_src")" || return 0
          [ -e "$profile_target" ] || return 0

          rc_name="''${rc##*/}"
          profile_name="''${profile_src##*/}"
          tmp_dir="$PWD/.direnv.bootstrap.$$"
          ${pkgs.lib.getExe' pkgs.coreutils "rm"} -rf "$tmp_dir"
          if ${pkgs.lib.getExe' pkgs.coreutils "mkdir"} -p "$tmp_dir/bin" \
            && ${pkgs.lib.getExe pkgs.python3} -c 'import pathlib, sys; pathlib.Path(sys.argv[2]).write_text(pathlib.Path(sys.argv[1]).read_text().replace(sys.argv[3], sys.argv[4]))' \
              "$rc" "$tmp_dir/$rc_name" "$src_root/outputs/out" "$PWD/outputs/out" \
            && ${pkgs.lib.getExe' pkgs.coreutils "touch"} "$tmp_dir/$rc_name" \
            && ${pkgs.lib.getExe' pkgs.coreutils "mv"} "$tmp_dir" "$PWD/.direnv"; then
            if ! ${pkgs.lib.getExe' pkgs.nix "nix-store"} --add-root "$PWD/.direnv/$profile_name" --indirect --realise "$profile_target" >/dev/null; then
              ${pkgs.lib.getExe' pkgs.coreutils "rm"} -rf "$PWD/.direnv"
            fi
            return 0
          fi
          ${pkgs.lib.getExe' pkgs.coreutils "rm"} -rf "$tmp_dir"
          return 0
        }

        if repo_hooks_common_dir="$(${pkgs.lib.getExe pkgs.git} rev-parse --path-format=absolute --git-common-dir 2>/dev/null)"; then
          cache_file="$repo_hooks_common_dir/hooks/.worktree-bootstrap-cache"
          if [ -f "$cache_file" ] \
            && [ -x "$repo_hooks_common_dir/hooks/pre-commit" ] \
            && [ -x "$repo_hooks_common_dir/hooks/commit-msg" ] \
            && current_fp="$(bootstrap_fingerprint "$PWD")"; then
            IFS=$'\t' read -r cached_fp cached_cfg cached_root < "$cache_file" || true
            if [ -n "''${cached_fp:-}" ] \
              && [ "$current_fp" = "$cached_fp" ] \
              && [ -n "''${cached_cfg:-}" ] \
              && [ -e "$cached_cfg" ]; then
              if ${pkgs.lib.getExe' pkgs.nix "nix-store"} --add-root "$PWD/.pre-commit-config.yaml" --indirect --realise "$cached_cfg" >/dev/null; then
                if [ -n "''${cached_root:-}" ] && [ "$cached_root" != "$PWD" ]; then
                  seed_direnv "$cached_root" "$current_fp" || true
                fi
                test -f .pre-commit-config.yaml
                exit 0
              fi
            fi
          fi
        fi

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
            ${bootstrapFingerprint}
            if repo_top="$(${pkgs.lib.getExe pkgs.git} rev-parse --show-toplevel 2>/dev/null)" \
              && [ -L "$repo_top/.pre-commit-config.yaml" ] \
              && fp="$(bootstrap_fingerprint "$repo_top")"; then
              cfg_target="$(${pkgs.lib.getExe' pkgs.coreutils "readlink"} -f "$repo_top/.pre-commit-config.yaml" || true)"
              if [ -n "$cfg_target" ] && [ -e "$cfg_target" ]; then
                cache_tmp="$(${pkgs.lib.getExe' pkgs.coreutils "mktemp"} "$repo_hooks_common_dir/hooks/.worktree-bootstrap-cache.XXXXXX")"
                printf '%s\t%s\t%s\n' "$fp" "$cfg_target" "$repo_top" > "$cache_tmp"
                ${pkgs.lib.getExe' pkgs.coreutils "mv"} -f "$cache_tmp" "$repo_hooks_common_dir/hooks/.worktree-bootstrap-cache"
              fi
            fi
          fi
        '';
      };
    };
}
