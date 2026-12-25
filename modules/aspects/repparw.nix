{ den, ... }:
{
  flake-file.inputs.home-manager = {
    url = "github:nix-community/home-manager";
    inputs.nixpkgs.follows = "nixpkgs";
  };

  den.aspects.repparw = {
    includes = [
      den.batteries.define-user
      den.batteries.primary-user
      den.aspects.ssh
    ];

    provides.to-hosts =
      { user, ... }:
      {
        nixos.nix.settings.allowed-users = [ user.name ];
      };

    user = _: {
      description = "repparw";
    };

    provides.interactive = {
      nixos =
        { config, ... }:
        let
          xdg = config.home-manager.users.repparw.xdg;
        in
        {
          home-manager = {
            useGlobalPkgs = true;
            useUserPackages = true;
            backupFileExtension = "hm-backup";
          };

          environment.variables = {
            NPM_CONFIG_CACHE = "${xdg.cacheHome}/npm";
            NPM_CONFIG_USERCONFIG = "${xdg.configHome}/npm/npmrc";
            ANDROID_USER_HOME = "${xdg.dataHome}/android";
            CARGO_HOME = "${xdg.dataHome}/cargo";
            CLAUDE_CONFIG_DIR = "${xdg.configHome}/claude";
            OCI_CLI_CONFIG_FILE = "${xdg.configHome}/oci/config";
            PULSE_COOKIE = "${xdg.configHome}/pulse/cookie";
            GOPATH = "${xdg.dataHome}/go";
            GOBIN = "${xdg.dataHome}/go/bin";
            WGETRC = "${xdg.configHome}/wget/wgetrc";
            HISTFILE = "${xdg.stateHome}/bash/history";
            TF_PLUGIN_CACHE_DIR = "${xdg.cacheHome}/tofu/plugin-cache";
          };

          programs.nh.flake = "${config.home-manager.users.repparw.xdg.userDirs.projects}/nix";

          sops.secrets.accessTokens = {
            sopsFile = ../../secrets/nix.sops.yaml;
            mode = "0440";
            owner = "repparw";
          };

          nix.extraOptions = ''
            !include ${config.sops.secrets.accessTokens.path}
          '';

          sops.secrets.repparwPasswordHash = {
            sopsFile = ../../secrets + "/${config.networking.hostName}/users.sops.yaml";
            neededForUsers = true;
          };
          users.users.repparw.hashedPasswordFile = config.sops.secrets.repparwPasswordHash.path;
        };

      provides.to-users = {
        includes = [
          den.aspects.backup._.home
          den.aspects.shell
          den.aspects.fish
          den.aspects.editors
          den.aspects.tmux
          den.aspects.git
          den.aspects.secrets
          den.aspects.ai
          den.aspects.xdg
        ];

        user = _: {
          linger = true;
        };

        homeManager =
          {
            config,
            lib,
            pkgs,
            ...
          }:
          {
            xdg.enable = true;
            home.preferXdgDirectories = true;
            # OpenTofu fails if TF_PLUGIN_CACHE_DIR does not exist yet.
            home.activation.createTofuPluginCache = lib.hm.dag.entryAfter [ "writeBoundary" ] ''
              run ${lib.getExe' pkgs.coreutils "mkdir"} -p ${lib.escapeShellArg "${config.xdg.cacheHome}/tofu/plugin-cache"}
            '';
            systemd.user.tmpfiles.rules = [
              "d ${config.xdg.cacheHome}/tofu/plugin-cache 0755 - - -"
            ];
          };
      };
    };
  };
}
