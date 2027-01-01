{ lib, ... }: {
  den.aspects.nix.nixos = { pkgs, ... }: {
    programs.nh = {
      enable = true;
      package = pkgs.symlinkJoin {
        name = "nh-${pkgs.nh.version}";
        # A GC root keeps the store closure alive, but nh can still unlink
        # the numbered generation needed for rollback after the next switch.
        paths = [
          (pkgs.nh.overrideAttrs (old: {
            patches = (old.patches or [ ]) ++ [ ./nh-retention.patch ];
          }))
        ];
        inherit (pkgs.nh) meta;
        nativeBuildInputs = [ pkgs.makeWrapper ];
        postBuild = ''
          wrapProgram "$out/bin/nh" --run '
            if [[ "$1" == search && ( "$2" == prs || "$2" == issues ) &&
                -z "$GH_TOKEN" && -z "$NH_GITHUB_TOKEN_FILE" &&
                ! -e "''${XDG_STATE_HOME:-$HOME/.local/state}/nh/github-token" ]] &&
                token=$(${pkgs.gh}/bin/gh auth token --hostname github.com 2>/dev/null); then
              export GH_TOKEN="$token"
            fi
          '
        '';
      };
    };
    environment.systemPackages = [
      pkgs.nix-output-monitor
      pkgs.nvd
    ];

    # Nix's default build-dir is /tmp, which is a tmpfs on this fleet
    # (boot.tmp.useTmpfs). Build trees are then bounded by half of RAM
    # instead of disk, and their pages count against RAM: pi could not
    # extract t3code's vendor tree (No space left on device on a 3.9 GiB
    # tmpfs), and tmpfs pressure contributed to earlyoom killing a
    # torchaudio test build on epsilon. Keep build trees on the store
    # filesystem instead.
    systemd.tmpfiles.rules = [ "d /nix/tmp 0755 root root -" ];

    nix = {
      settings = {
        build-dir = "/nix/tmp";
        extra-substituters = lib.mkAfter [
          "https://nix-community.cachix.org"
          "https://repparw.cachix.org"
        ];
        extra-trusted-public-keys = lib.mkAfter [
          "nix-community.cachix.org-1:mB9FSh9qf2dCimDSUo8Zy7bkq5CX+/rkCWyvRCYg3Fs="
          "repparw.cachix.org-1:QMnZnrTTNgO9m8cewBLWaPK9bLyvSI2GrLpzOpbJVrw="
        ];
        use-xdg-base-directories = true;
        trusted-users = [ "root" ];
        experimental-features = [
          "nix-command"
          "flakes"
        ];
        commit-lock-file-summary = "flake.lock: Update";
      };

      optimise.automatic = true;
    };
  };
}
