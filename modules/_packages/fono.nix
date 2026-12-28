{
  lib,
  stdenv,
  stdenvNoCC,
  fetchurl,
  autoPatchelfHook,
}:

stdenvNoCC.mkDerivation (finalAttrs: {
  pname = "fono";
  version = "0.24.0";

  src = fetchurl {
    url = "https://github.com/bogdanr/fono/releases/download/v${finalAttrs.version}/fono-v${finalAttrs.version}-x86_64";
    sha256 = "b22b7c95e2d914d7f7584038db8bbf3fbf8f8e8931e8f5b73d0242cf3c5c167f";
  };

  dontUnpack = true;
  nativeBuildInputs = [ autoPatchelfHook ];
  buildInputs = [ stdenv.cc.cc.lib ];
  installPhase = ''
    install -Dm755 "$src" "$out/bin/fono"
  '';

  meta = {
    description = "Local voice stack with CPU inference";
    homepage = "https://github.com/bogdanr/fono";
    license = lib.licenses.gpl3Only;
    platforms = [ "x86_64-linux" ];
    mainProgram = "fono";
  };
})
