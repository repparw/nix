{ den, lib, ... }:
{
  # Temporary: glanceapp/glance#1142 (dropped by glance-reddit-proxy watcher once pinned).
  den.aspects.nixos-services.provides.edge.nixos.containers.glance.config.nixpkgs.overlays = [
    (_final: prev: {
      glance = prev.glance.overrideAttrs (old: {
        patches =
          (old.patches or [ ])
          ++ lib.optional (old.version == "0.8.8") (
            prev.fetchpatch {
              url = "https://github.com/repparw/glance/commit/16e154dda7cd1067a37bf15ee5d988e265271256.patch";
              includes = [
                "internal/glance/config-fields.go"
                "internal/glance/widget-reddit.go"
              ];
              hash = "sha256-H3HwV2jltR9W2HPEwkkiCZlIMVcZJQz6zuJbD6EzGmk=";
            }
          );
      });
    })
  ];
}
