{ ... }:
{
  den.aspects.nixos-services.provides.hermes.nixos.nixpkgs.overlays = [
    (_: prev: {
      # Before vercel-labs/agent-browser#2773, install exits on Linux ARM64
      # before reading the CA file. Hermes uses the system Chromium.
      agent-browser =
        if prev.stdenv.hostPlatform.system == "aarch64-linux" && prev.agent-browser.version == "0.45.0" then
          prev.agent-browser.overrideAttrs (old: {
            checkFlags = old.checkFlags ++ [
              "--skip=install_rejects_an_invalid_explicit_ca_before_network_or_daemon"
            ];
          })
        else
          prev.agent-browser;
    })
  ];
}
