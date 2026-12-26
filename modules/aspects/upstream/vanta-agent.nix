{ ... }:
let
  # Keep the local package until the pin includes NixOS/nixpkgs#602811.
  vantaAgent =
    {
      lib,
      stdenvNoCC,
      fetchurl,
      dpkg,
    }:

    stdenvNoCC.mkDerivation (finalAttrs: {
      pname = "vanta-agent";
      version = "2.21.0";

      strictDeps = true;

      src = fetchurl {
        url = "https://agent-downloads.vanta.com/targets/versions/${finalAttrs.version}/vanta-amd64.deb";
        hash = "sha256-/9g+9ANR5wE0bkQOIL509oUKKm1LftE8OnBppGyAQdE=";
      };

      nativeBuildInputs = [ dpkg ];

      unpackPhase = ''
        runHook preUnpack
        dpkg-deb -x "$src" .
        runHook postUnpack
      '';

      installPhase = ''
        runHook preInstall
        mkdir -p "$out/share/vanta" "$out/bin"
        cp -r var/vanta/. "$out/share/vanta/"
        ln -s ../share/vanta/vanta-cli "$out/bin/vanta-cli"
        runHook postInstall
      '';

      # The agent updates its own executables in /var/vanta and verifies vendor binaries.
      dontFixup = true;

      meta = {
        description = "Vanta Device Monitor compliance agent";
        homepage = "https://www.vanta.com/";
        license = lib.licenses.unfree;
        sourceProvenance = [ lib.sourceTypes.binaryNativeCode ];
        platforms = [ "x86_64-linux" ];
        mainProgram = "vanta-cli";
      };
    });
in
{
  den.aspects.nixos-services.provides.vanta.nixos.nixpkgs.overlays = [
    (
      final: prev:
      prev.lib.optionalAttrs (!(prev ? vanta-agent)) {
        vanta-agent = final.callPackage vantaAgent { };
      }
    )
  ];
}
