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
  entries = lib.attrValues generatedShellsByScript;
  scriptLabels = lib.concatMapStringsSep "\n" (
    entry:
    let
      description = lib.concatStringsSep ", " (lib.sort builtins.lessThan (lib.unique entry.labels));
    in
    "${entry.script}: ${description}"
  ) entries;
in
pkgs.runCommandLocal "check-generated-shellcheck"
  {
    nativeBuildInputs = [ pkgs.shellcheck ];
  }
  ''
    ${lib.optionalString (entries != [ ]) ''
      if ! shellcheck ${lib.escapeShellArgs (map (entry: entry.script) entries)}; then
        printf '%s\n' ${lib.escapeShellArg scriptLabels} >&2
        exit 1
      fi
    ''}
    touch $out
  ''
