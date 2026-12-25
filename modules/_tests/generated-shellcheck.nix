{
  config,
  inputs,
  lib,
  pkgs,
}:
let
  hosts = lib.attrNames inputs.self.nixosConfigurations;
  isGeneratedShellPackage =
    package:
    lib.isDerivation package && package ? text && package ? checkPhase && package.executable or false;
  packageRecord = source: package: {
    label = "${source}:${package.meta.mainProgram or package.name}";
    script = pkgs.writeText "${package.meta.mainProgram or package.name}-generated.sh" ''
      #!${pkgs.runtimeShell}
      ${builtins.unsafeDiscardStringContext package.text}
    '';
  };
  homePackageRecords = lib.concatMap (
    host:
    lib.concatLists (
      lib.mapAttrsToList (
        user: userConfig:
        map (packageRecord "home:${host}:${user}") (
          lib.filter isGeneratedShellPackage (lib.flatten (userConfig.home.packages or [ ]))
        )
      ) (inputs.self.nixosConfigurations.${host}.config.home-manager.users or { })
    )
  ) hosts;
  flakePackageRecords = lib.mapAttrsToList (name: package: packageRecord "flake:${name}" package) (
    lib.filterAttrs (_: isGeneratedShellPackage) config.packages
  );
  generatedShellRecords = homePackageRecords ++ flakePackageRecords;
  generatedShellsByScript = lib.foldl' (
    scripts: record:
    let
      key = builtins.unsafeDiscardStringContext record.script;
      previous =
        scripts.${key} or {
          inherit (record) script;
          labels = [ ];
        };
    in
    scripts
    // {
      ${key} = previous // {
        labels = previous.labels ++ [ record.label ];
      };
    }
  ) { } generatedShellRecords;
  generatedShellChecks = lib.concatStringsSep "\n" (
    lib.mapAttrsToList (
      _: entry:
      let
        description = lib.concatStringsSep ", " (lib.sort builtins.lessThan (lib.unique entry.labels));
      in
      ''
        printf 'ShellCheck generated application: %s\n' ${lib.escapeShellArg description}
        if ! shellcheck ${lib.escapeShellArg entry.script}; then
          printf 'ShellCheck failed for generated application: %s (%s)\n' \
            ${lib.escapeShellArg description} ${lib.escapeShellArg entry.script} >&2
          exit 1
        fi
      ''
    ) generatedShellsByScript
  );
in
pkgs.runCommandLocal "check-generated-shellcheck"
  {
    nativeBuildInputs = [ pkgs.shellcheck ];
  }
  ''
    ${generatedShellChecks}
    touch $out
  ''
