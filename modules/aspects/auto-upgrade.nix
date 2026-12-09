{
  den,
  inputs,
  lib,
  ...
}:
{
  den.aspects.auto-upgrade.nixos =
    { config, pkgs, ... }:
    let
      ciGate = pkgs.writeShellApplication {
        name = "nixos-upgrade-ci-gate";
        runtimeInputs = with pkgs; [
          coreutils
          curl
          gawk
          jq
          config.nix.package.out
        ];
        text = ''
          set -euo pipefail
          rev_file="/run/nixos-upgrade-target-rev"
          rm -f "$rev_file"

          revision=$(nix flake metadata --json --refresh github:repparw/nix/main |
            jq -er '.revision | select(test("^[0-9a-f]{40}$"))')

          current=$(nixos-version --configuration-revision 2>/dev/null || true)
          if [ "$current" = "$revision" ]; then
            echo "nixos-upgrade-ci-gate: already on main ''${revision:0:8}" >&2
            exit 1
          fi

          url="https://api.github.com/repos/repparw/nix/actions/workflows/ci.yml/runs?head_sha=$revision"
          token_file="${config.sops.secrets.accessTokens.path}"
          token=""
          if [ -r "$token_file" ]; then
            token=$(awk '
              {
                sub(/#.*/, "")
                for (i = 1; i <= NF; i++) {
                  if ($i ~ /(^|=)github\.com=/) {
                    sub(/^.*github\.com=/, "", $i)
                    print $i
                    exit
                  }
                }
              }
            ' "$token_file" 2>/dev/null || true)
          fi

          if [[ "$token" =~ ^[A-Za-z0-9_.-]+$ ]]; then
            runs=$(printf 'header = "Authorization: Bearer %s"\n' "$token" |
              curl -fsS --max-time 30 -K - "$url")
          else
            runs=$(curl -fsS --max-time 30 "$url")
          fi

          jq -e --arg sha "$revision" '
            [.workflow_runs[]
             | select(.head_sha == $sha and
               ((.event == "push" and .head_branch == "main") or
                (.event == "workflow_dispatch" and
                 (.head_branch == "main" or .head_branch == "automation/flake-lock")) or
                (.event == "pull_request" and
                 .head_branch == "automation/flake-lock" and
                 (.head_repository.full_name // "") == "repparw/nix")))]
            | (max_by(.run_number) // {})
            | .status == "completed" and .conclusion == "success"
          ' <<<"$runs" >/dev/null

          # Pin the exact CI-verified SHA for ExecStart so nixos-rebuild cannot
          # race ahead to a newer, unverified commit on main.
          printf '%s\n' "$revision" > "''${rev_file}.tmp"
          mv "''${rev_file}.tmp" "$rev_file"
        '';
      };
    in
    {
      system.configurationRevision = inputs.self.rev or (inputs.self.dirtyRev or null);

      system.autoUpgrade = {
        enable = true;
        flake = null;
        flags = [
          "--flake"
          "github:repparw/nix/$(cat /run/nixos-upgrade-target-rev)"
        ];
        upgrade = false;
        operation = "switch";
        dates = "03:30";
        randomizedDelaySec = "10min";
        persistent = true;
        allowReboot = lib.mkDefault false;
      };

      # Only upgrade when main's exact revision has a passing ci.yml run.
      systemd.services.nixos-upgrade.serviceConfig.ExecCondition = lib.getExe ciGate;
    };

  # Headless servers reboot into new kernels/initrds during their maintenance window.
  den.aspects.server.nixos.system.autoUpgrade = {
    allowReboot = true;
    rebootWindow = {
      lower = "03:00";
      upper = "05:00";
    };
  };
}
