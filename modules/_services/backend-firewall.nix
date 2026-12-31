{
  config,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.modules.services;
  edge = cfg.hostName == cfg.publicEdgeHost;
  edgeAddress = cfg.hostAddresses.${cfg.publicEdgeHost};
  inherit (import ./lib.nix { inherit lib pkgs; }) serviceAddress;
  protected = lib.filterAttrs (
    _: s: s.hostname != null && s.auth != "bypass" && (edge || s.host == cfg.hostName)
  ) cfg.definitions;
  # Output DNAT can leave oifname pointing at lo. Match the translated address
  # too, and cover the container's IPv6 link-local address via its veth.
  deny = lib.mapAttrsToList (
    name: s:
    let
      port = toString s.port;
    in
    ''
      ip daddr ${serviceAddress cfg config name} tcp dport ${port} reject with tcp reset
    ''
    + lib.optionalString (s.host == cfg.hostName && s.containerOctet != null) ''
      oifname "ve-${name}" tcp dport ${port} reject with tcp reset
    ''
  ) protected;
  native = lib.filter (s: s.containerOctet == null) (lib.attrValues protected);
  fromEdge = ''iifname "tailscale0" ip saddr ${edgeAddress} return'';
in
{
  config.networking.nftables = lib.mkIf (protected != { }) {
    tables.service-backends = {
      family = "inet";
      content = ''
        chain backends {
          ${lib.concatStringsSep "" deny}
        }
        chain output {
          type filter hook output priority filter; policy accept;
          ${lib.optionalString edge ''meta skuid "traefik" return''}
          jump backends
        }
        chain forward {
          type filter hook forward priority filter; policy accept;
          ${lib.optionalString (!edge) fromEdge}
          jump backends
        }
        ${lib.optionalString (!edge && native != [ ]) ''
          chain input {
            type filter hook input priority filter; policy accept;
            ${fromEdge}
            tcp dport { ${lib.concatMapStringsSep ", " (s: toString s.port) native} } reject with tcp reset
          }
        ''}
      '';
    };
    preCheckRuleset = lib.mkIf edge ''
      sed -i 's/skuid "traefik"/skuid 1/g' ruleset.conf
    '';
  };
}
