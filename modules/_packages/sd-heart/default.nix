{
  lib,
  stdenv,
  fetchurl,
  callPackage,
  autoPatchelfHook,
  unzip,
  meson,
  ninja,
  pkg-config,
  cargo,
  rustc,
  rustPlatform,
  python3,
  speechd,
  glib,
  json-glib,
  sonic,
}:
let
  model = callPackage ./model.nix { };
  # Use the same CPU runtime as the verified Fono graph. Only the C library
  # is extracted from the release wheel. No Python runs in the module.
  ort = stdenv.mkDerivation {
    pname = "kokoro-onnxruntime";
    version = "1.24.2";
    src = fetchurl {
      url = "https://files.pythonhosted.org/packages/0d/74/a1913b3a0fc2f27fe1751e9545745a3f35fd7833e3438a4208b4e215778f/onnxruntime-1.24.2-cp314-cp314-manylinux_2_27_x86_64.manylinux_2_28_x86_64.whl";
      sha256 = "2658b3ce6cb33bdeddfcd74c6da509510310717611220cf2106e6c401febabe5";
    };
    dontUnpack = true;
    nativeBuildInputs = [
      autoPatchelfHook
      unzip
    ];
    buildInputs = [ stdenv.cc.cc.lib ];
    installPhase =
      let
        header =
          name: sha256:
          fetchurl {
            url = "https://raw.githubusercontent.com/microsoft/onnxruntime/v1.24.2/include/onnxruntime/core/session/${name}";
            inherit sha256;
          };
      in
      ''
        mkdir -p "$out/lib" "$out/include"
        unzip -p "$src" onnxruntime/capi/libonnxruntime.so.1.24.2 > "$out/lib/libonnxruntime.so.1"
        ln -s libonnxruntime.so.1 "$out/lib/libonnxruntime.so"
        cp ${header "onnxruntime_c_api.h" "9ed0d7054a4e74249467365b25b415d36f51a44a6349e2a994a1812e4723d1e2"} "$out/include/onnxruntime_c_api.h"
        cp ${header "onnxruntime_ep_c_api.h" "e94ac3490697bdb107844fa9d403952ee7136134132a057eae5c1207b57ce352"} "$out/include/onnxruntime_ep_c_api.h"
      '';
  };
in
stdenv.mkDerivation {
  pname = "sd-heart";
  version = "0.1.3-unstable-2026-12-29";
  src = fetchurl {
    name = "linux-tts.tar.gz";
    url = "https://codeload.github.com/gtubolcev/linux-tts/tar.gz/7999d4f56c5adeff1d9f0f03a278e87a76a3e0c6";
    sha256 = "e9c96e494ed35d96fd90d060637c705717639e5ca6dc04dbb991b14af875a616";
  };
  patches = [ ./linux-tts.patch ];
  postPatch = ''
    mkdir heart
    cp ${./lead-in.h} common/lead-in.h
    cp -r ${./src} heart/src
    cp ${./sd_heart.c} heart/sd_heart.c
    cp ${./Cargo.toml} heart/Cargo.toml
    cp ${./Cargo.lock} heart/Cargo.lock
    cp ${./meson.build} heart/meson.build
  '';
  cargoRoot = "heart";
  cargoDeps = rustPlatform.importCargoLock { lockFile = ./Cargo.lock; };
  nativeBuildInputs = [
    meson
    ninja
    pkg-config
    rustPlatform.cargoSetupHook
    cargo
    rustc
    python3
  ];
  buildInputs = [
    speechd
    glib
    json-glib
    sonic
    ort
  ];
  env.NIX_CFLAGS_COMPILE = "-I${lib.getDev speechd}/include/speech-dispatcher";
  mesonFlags = [
    "-Dheart=true"
    "-Dsonic=enabled"
    "-Daudiocpp=disabled"
    "-Dtextnorm=disabled"
  ];
  ninjaFlags = [ "heart/sd_heart" ];
  installPhase = ''
    install -Dm755 heart/sd_heart "$out/libexec/sd_heart"
  '';
  doInstallCheck = true;
  installCheckPhase = ''
    "$CC" -I../common ${./test-lead-in.c} -o test-lead-in
    ./test-lead-in
    env -u LD_LIBRARY_PATH python3 ../tests/module-protocol.py --real "$out/libexec/sd_heart" "HeartModelDir ${model}" heart
  '';
  passthru = { inherit model; };
  meta = {
    description = "Resident Kokoro af_heart output module for Speech Dispatcher";
    homepage = "https://github.com/gtubolcev/linux-tts";
    license = lib.licenses.gpl3Plus;
    platforms = [ "x86_64-linux" ];
  };
}
