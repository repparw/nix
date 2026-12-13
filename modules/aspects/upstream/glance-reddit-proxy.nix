{ den, lib, ... }:
{
  # Temporary: glanceapp/glance#1142 (dropped by glance-reddit-proxy watcher once pinned).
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
