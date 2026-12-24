{ pkgs }:
let
  inherit (pkgs) lib;
  config = {
    environment.systemPackages = [ pkgs.hello ];
    home-manager.users.user.home.packages = [ pkgs.coreutils ];
    services = {
      enabled = {
        enable = true;
        package = pkgs.bash;
      };
      disabled = {
        enable = false;
        package = throw "disabled package forced";
      };
      removed = throw "removed compatibility service forced";
    };
    systemd.services = {
      worker.path = [
        pkgs.jq
        "/bin"
      ];
      minimal = { };
    };
    containers.inner.config = {
      environment.systemPackages = [ pkgs.gnugrep ];
      services = { };
      containers = { };
    };
    system.build.toplevel = throw "system assembly must never be a CI package target";
  };
  options.services = {
    enabled = {
      enable.visible = true;
      package.visible = true;
    };
    disabled = {
      enable.visible = true;
      package.visible = true;
    };
    removed = {
      enable.visible = false;
      package.visible = false;
    };
  };
  hosts = {
    x86_64-linux = {
      alpha = { };
      iota = { };
    };
    aarch64-linux = {
      pi = { };
      epsilon = { };
    };
  };
  module =
    system:
    import ../ci-packages.nix {
      inherit lib;
      den.hosts = hosts;
      inputs = {
        self.nixosConfigurations = lib.genAttrs [ "alpha" "pi" "epsilon" "iota" ] (
          name:
          if name == "iota" || !(builtins.hasAttr name hosts.${system}) then
            throw "unselected host ${name} forced on ${system}"
          else
            { inherit config options; }
        );
        self.packages = {
          x86_64-linux = {
            custom = pkgs.gawk;
            cachix = pkgs.coreutils;
            nix-fast-build = pkgs.bash;
            vmAlpha = throw "host VM image must never be a CI package target";
          };
          aarch64-linux = {
            free-games-claimer = pkgs.hello;
            cachix = pkgs.coreutils;
            nix-fast-build = pkgs.bash;
            pi-sd-image = throw "host SD image must never be a CI package target";
            vmAlpha = throw "host VM image must never be a CI package target";
          };
        };
      };
    };
  paths =
    system: map (package: package.drvPath) (lib.attrValues (module system).flake.ciPackages.${system});
  expected = map (package: package.drvPath) [
    pkgs.hello
    pkgs.coreutils
    pkgs.bash
    pkgs.jq
    pkgs.gnugrep
  ];
in
assert
  lib.sort builtins.lessThan (paths "x86_64-linux")
  == lib.sort builtins.lessThan (expected ++ [ pkgs.gawk.drvPath ]);
assert
  lib.sort builtins.lessThan (paths "aarch64-linux")
  == lib.sort builtins.lessThan (expected ++ expected ++ [ pkgs.hello.drvPath ]);
pkgs.runCommand "check-ci-package-targets" { } "touch $out"
