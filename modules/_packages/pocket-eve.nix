{
  fetchurl,
  runCommand,
  writeText,
}:
let
  base = "https://huggingface.co/audio-cpp/audio.cpp-gguf/resolve/d10b30545a7488e023baf7e34833c26a431734d7/PocketTTS-GGUF/english";
  eve = fetchurl {
    url = "${base}/embeddings/eve.safetensors";
    sha256 = "ea9c2faf862a6c9d2cb61910fdf02842ae56940382cc8c1000fdb1b43269692b";
  };
  manifest = writeText "audiocpp.ini" ''
    [model]
    family=pocket_tts
    file=pocket-tts-english-q8_0.gguf
    name=pocket
    language=en

    [voice eve]
    gender=female
    voice-id=eve
  '';
  model = fetchurl {
    url = "${base}/pocket-tts-english-q8_0.gguf";
    sha256 = "3f71cf6a51f93c2f2e554e98970a3f49fb9a98d0c64bed5a815e65be3d2ff588";
  };
  readme = fetchurl {
    url = "https://huggingface.co/kyutai/pocket-tts/resolve/64d365c78d353ddeadadf12dd2a2baaeeb7ae602/README.md";
    sha256 = "c01f4a60dca73aa844473181096618fe9b3bf6a148986c8c368190ba03627054";
  };
  licences = fetchurl {
    name = "VOICES-LICENCES.md";
    url = "https://huggingface.co/kyutai/tts-voices/resolve/323332d33f997de8394f24a193e1a76df720e01a/README.md";
    sha256 = "47c610f38e0e0bfb4b353a2afa84a5277b748b1b808d5f77fb8ef74fb836689b";
  };
in
# audio.cpp resolves the model's real path before looking for embeddings beside it.
runCommand "pocket-eve" { } ''
  dir="$out/pocket-en"
  install -Dm644 ${model} "$dir/pocket-tts-english-q8_0.gguf"
  mkdir "$dir/embeddings"
  ln -s ${eve} "$dir/embeddings/eve.safetensors"
  ln -s ${manifest} "$dir/audiocpp.ini"
  ln -s ${readme} "$dir/README.md"
  ln -s ${licences} "$dir/VOICES-LICENCES.md"
''
