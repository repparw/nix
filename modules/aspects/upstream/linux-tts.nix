{ ... }:
let
  # Backport the proposed NixOS/nixpkgs recipe (linux-tts-init, 5b748adfc12f)
  # until the fleet pin ships gtubolcev/linux-tts with sd_audiocpp.
  linux-tts =
    {
      lib,
      stdenv,
      fetchFromGitHub,
      callPackage,
      meson,
      ninja,
      pkg-config,
      python3,
      jq,
      glib,
      speechd,
      sonic,
      zlib,
    }:

    let
      libaudiocpp = callPackage (
        {
          lib,
          stdenv,
          fetchFromGitHub,
          cmake,
          ninja,
        }:

        stdenv.mkDerivation (finalAttrs: {
          pname = "libaudiocpp";
          version = "0.9.9";

          src = fetchFromGitHub {
            owner = "0xShug0";
            repo = "audio.cpp";
            tag = "v${finalAttrs.version}";
            hash = "sha256-SAgLUJJHoQP+RjxI1x7L4Ky0PEVZBaYww4UcX4iONfs=";
          };

          strictDeps = true;
          __structuredAttrs = true;

          nativeBuildInputs = [
            cmake
            ninja
          ];

          cmakeFlags = [
            (lib.cmakeFeature "AUDIOCPP_VERSION" finalAttrs.version)
            (lib.cmakeBool "AUDIOCPP_BUILD_C_API" true)
            (lib.cmakeFeature "AUDIOCPP_MODEL_SET" "custom")
            (lib.cmakeFeature "AUDIOCPP_MODELS" "pocket_tts,supertonic")
            (lib.cmakeBool "AUDIOCPP_BUILD_NATIVE_MODEL_MANAGER" false)
            (lib.cmakeBool "AUDIOCPP_BUILD_SERVER_FRONTENDS" false)
            (lib.cmakeBool "ENGINE_ENABLE_CPU_ALL_VARIANTS" true)
          ];

          ninjaFlags = [ "audiocpp" ];

          installPhase = ''
            runHook preInstall
            install -Dm644 ../include/audiocpp.h "$out/include/audiocpp.h"
            mkdir -p "$out/lib"
            cp -P bin/libaudiocpp.so* bin/libggml*.so* "$out/lib/"
            runHook postInstall
          '';

          meta = {
            description = "Audio.cpp C library with Pocket TTS and Supertonic CPU backends";
            homepage = "https://github.com/0xShug0/audio.cpp";
            license = lib.licenses.asl20;
            maintainers = [ lib.maintainers.repparw ];
            platforms = [ "x86_64-linux" ];
          };
        })
      ) { };
      zyphra-textnorm = callPackage (
        {
          lib,
          rustPlatform,
          fetchFromGitHub,
        }:

        rustPlatform.buildRustPackage {
          pname = "zyphra-textnorm";
          version = "0.3.2";

          src = fetchFromGitHub {
            owner = "Zyphra";
            repo = "zyphra-textnorm";
            rev = "8a73d05042fee39808a1899522281e0f3d51387e";
            hash = "sha256-YvcVjfl4+tdL9oXRvRGNCQS87vx6aZ07D/xVpokc6RI=";
          };
          cargoHash = "sha256-iwQfQ3y4vka57hNBwdIbtrazpBSSeclkqjCabA9rGQ8=";

          postPatch = ''
            substituteInPlace Cargo.toml --replace-fail '[lib]' $'[lib]\ncrate-type = ["cdylib"]'
          '';

          cargoTestFlags = [ "--lib" ];
          checkType = "debug";
          buildFeatures = [ "capi" ];
          cargoBuildFlags = [ "--lib" ];
          env = {
            CARGO_PROFILE_RELEASE_LTO = "off";
            CARGO_PROFILE_RELEASE_CODEGEN_UNITS = "16";
          };

          postInstall = ''
            install -Dm644 include/zyphra_textnorm.h "$out/include/zyphra_textnorm.h"
          '';

          meta = {
            description = "Text normalization for TTS in 43 languages";
            homepage = "https://github.com/Zyphra/zyphra-textnorm";
            license = with lib.licenses; [
              mit
              asl20
              unicode-30
            ];
            maintainers = [ lib.maintainers.repparw ];
            platforms = lib.platforms.linux;
          };
        }
      ) { };
    in
    stdenv.mkDerivation {
      pname = "linux-tts";
      version = "0.1.3-unstable-2026-12-31";

      src = fetchFromGitHub {
        owner = "gtubolcev";
        repo = "linux-tts";
        rev = "7d25771c3614a3fb4df99a87ee7f8d49b19228de";
        hash = "sha256-VYvUS+X6KBjySTzHgJjPGPxwC8ku//qYScx5j62sIaQ=";
      };

      strictDeps = true;
      __structuredAttrs = true;

      nativeBuildInputs = [
        meson
        ninja
        pkg-config
        python3
        jq
      ];

      buildInputs = [
        glib
        speechd
        sonic
        zlib
        zyphra-textnorm
      ];

      postPatch = ''
        substituteInPlace meson.build \
          --replace-fail /usr/include/speech-dispatcher ${lib.getDev speechd}/include/speech-dispatcher
      '';

      mesonFlags = [
        "-Daudiocpp=enabled"
        "-Daudiocpp_dir=${libaudiocpp}"
        "-Daudiocpp_rpath=${libaudiocpp}/lib"
        "-Dsonic=enabled"
        "-Dtextnorm=disabled"
        "-Dzt_lib=${zyphra-textnorm}/lib/libzyphra_textnorm.so"
      ];

      ninjaFlags = [
        "sd_audiocpp"
        "sd_dummy"
      ];

      doCheck = true;
      checkPhase = ''
        runHook preCheck
        python3 ../tests/module-protocol.py ./sd_dummy
        $CC ../packaging/zyphra-textnorm/debian/ctest.c -lzyphra_textnorm -o test-textnorm
        ./test-textnorm
        runHook postCheck
      '';

      installPhase = ''
        runHook preInstall
        install -Dm755 sd_audiocpp "$out/lib/speech-dispatcher-modules/sd_audiocpp"
        cd ../audiocpp
        patchShebangs --build audiocpp-models.py
        install -Dm644 audiocpp.conf "$out/etc/speech-dispatcher/modules/audiocpp.conf"
        share="$out/share/speech-dispatcher-audiocpp"
        install -Dm755 audiocpp-models.py "$share/audiocpp-models.py"
        install -Dm644 -t "$share/models" models/pocket-*.ini models/supertonic3.ini
        jq '.models |= map(select(.model == "pocket" or .id == "supertonic3"))' \
          models/models.json > "$share/models/models.json"
        mkdir -p "$out/bin"
        ln -s "$share/audiocpp-models.py" "$out/bin/audiocpp-models"
        runHook postInstall
      '';

      doInstallCheck = true;
      installCheckPhase = ''
        runHook preInstallCheck
        export HOME="$TMPDIR"
        install -Dm644 "$out/share/speech-dispatcher-audiocpp/models/pocket-en.ini" \
          "$HOME/.local/share/audiocpp-tts/pocket-en/audiocpp.ini"
        "$out/bin/audiocpp-models" list | jq -e 'any(.models[]; .id == "pocket-en") and any(.models[]; .id == "supertonic3")'
        python3 ../tests/module-protocol.py --real "$out/lib/speech-dispatcher-modules/sd_audiocpp" "" quit
        runHook postInstallCheck
      '';

      meta = {
        description = "Speech Dispatcher module for Pocket TTS and Supertonic 3 using audio.cpp";
        homepage = "https://github.com/gtubolcev/linux-tts";
        license = lib.licenses.gpl3Plus;
        maintainers = [ lib.maintainers.repparw ];
        platforms = [ "x86_64-linux" ];
        mainProgram = "audiocpp-models";
      };
    };
in
{
  den.aspects.ai.provides.speech.nixos.nixpkgs.overlays = [
    (
      final: prev:
      prev.lib.optionalAttrs (!(prev ? linux-tts)) {
        linux-tts = final.callPackage linux-tts { };
      }
    )
  ];
}
