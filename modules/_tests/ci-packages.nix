{ pkgs, cachedChecks }:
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
      workstation = { };
      micro = { };
    };
    aarch64-linux = {
      server = { };
      device = { };
    };
    riscv64-linux = {
      newHost = { };
    };
  };
  backupCheck = pkgs.runCommand "mock-backup-exports" { } "touch $out";
  backupCheckArm = pkgs.runCommand "mock-backup-exports-arm" { } "touch $out";
  localBackupCheck = pkgs.runCommandLocal "mock-local-backup-exports" { } "touch $out";
  moduleWithChecks =
    checks: system:
    import ../ci-packages.nix {
      inherit lib;
      den.hosts = hosts;
      inputs = {
        self.nixosConfigurations = lib.genAttrs (lib.concatMap lib.attrNames (lib.attrValues hosts)) (
          name:
          if !(builtins.hasAttr name hosts.${system}) then
            throw "foreign host ${name} forced on ${system}"
          else if name == "micro" then
            {
              inherit options;
              config = {
                environment.systemPackages = [ pkgs.gzip ];
                services = { };
                containers = { };
              };
            }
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
        self.checks = checks;
      };
    };
  module = moduleWithChecks {
    x86_64-linux = {
      backup-exports = backupCheck;
      uncached = throw "uncached check forced";
    };
    aarch64-linux = {
      backup-exports = backupCheckArm;
      uncached = throw "uncached check forced";
    };
  };
  paths =
    system: map (package: package.drvPath) (lib.attrValues (module system).flake.ciPackages.${system});
  localCheckRejected =
    !(builtins.tryEval (
      builtins.deepSeq (map (package: package.drvPath) (
        lib.attrValues
          (moduleWithChecks { x86_64-linux.backup-exports = localBackupCheck; } "x86_64-linux")
          .flake.ciPackages.x86_64-linux
      )) true
    )).success;
  expected = map (package: package.drvPath) [
    pkgs.hello
    pkgs.coreutils
    pkgs.bash
    pkgs.jq
    pkgs.gnugrep
  ];
in
assert lib.all (check: check.allowSubstitutes or true) cachedChecks;
assert localCheckRejected;
assert
  lib.sort builtins.lessThan (paths "x86_64-linux") == lib.sort builtins.lessThan (
    expected
    ++ [
      pkgs.gzip.drvPath
      pkgs.gawk.drvPath
      backupCheck.drvPath
    ]
  );
assert
  lib.sort builtins.lessThan (paths "aarch64-linux")
  == lib.sort builtins.lessThan (expected ++ [ backupCheckArm.drvPath ]);
assert lib.sort builtins.lessThan (paths "riscv64-linux") == lib.sort builtins.lessThan expected;
pkgs.runCommandLocal "check-ci-package-targets" { } "touch $out"
