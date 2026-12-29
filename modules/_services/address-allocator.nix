{ config, lib, ... }:
let
  cfg = config.modules.services;
  prefix = cfg.bridgePrefix;
  localContainers = lib.filterAttrs (_: s: s.host == cfg.hostName && s.container) cfg.definitions;
  names = builtins.attrNames localContainers;
  available = lib.subtractLists cfg.reservedContainerOctets (lib.range 2 254);
in
{
  config.containers = lib.listToAttrs (
    lib.imap0 (
      i: name:
      lib.nameValuePair name {
        hostAddress = lib.mkDefault "${prefix}.1";
        localAddress = lib.mkDefault "${prefix}.${toString (builtins.elemAt available i)}";
      }
    ) names
  );
}
