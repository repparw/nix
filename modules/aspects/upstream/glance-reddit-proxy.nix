{ den, lib, ... }:
{
  # Temporary: apply glanceapp/glance#1142 (repparw/glance@4b8a729) to the
  # pinned glance 0.8.8 so the reddit widget's guest-token challenge fetch
  # honors the configured `proxy` (see #1141). Without it, Epsilon Glance
  # cannot fetch Reddit through the Pi proxy: the challenge request goes
  # direct from the datacenter IP and gets a 403. The watcher
  # `glance-reddit-proxy` deletes this file once nixpkgs pins a glance
  # release containing the fix.
  den.aspects.nixos-services.provides.edge.nixos.nixpkgs.overlays = [
    (_final: prev: {
      glance = prev.glance.overrideAttrs (old: {
        patches =
          (old.patches or [ ])
          ++ lib.optional (old.version == "0.8.8") (
            prev.fetchpatch {
              url = "https://github.com/repparw/glance/commit/4b8a7291bb5426259c8a129bfacb046de304ca7e.patch";
              includes = [
                "internal/glance/config-fields.go"
                "internal/glance/widget-reddit.go"
              ];
              hash = "sha256-nhvxhuBp+H4dRMxpHzlDLUPDdFLlvF1ED9PHdvVa3Qw=";
            }
          );
      });
    })
  ];
}
