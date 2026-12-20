{ den, ... }:
let
  inherit (den.lib.policy) pipe;
in
{
  den.quirks.service-registry.description = "Service-owned routing, monitoring, and backup metadata";

  den.policies.collect-service-registry =
    { ... }:
    [
      (pipe.from "service-registry" [
        # Den inspects builtins.functionArgs to match host scopes; reference host to satisfy deadnix.
        (pipe.collectAll ({ host, ... }: host != null))
        pipe.withProvenance
      ])
    ];
}
