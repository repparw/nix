{ fetchurl, linkFarm }:
let
  voices = "https://github.com/bogdanr/fono-voice/releases/download";
  core = "https://raw.githubusercontent.com/bogdanr/fono/v0.24.0/crates/fono-tts/assets/espeak-core";
  asset =
    base: file: sha256:
    fetchurl {
      url = "${base}/${file}";
      inherit sha256;
    };
in
linkFarm "kokoro-v1-af-heart" {
  "kokoro-v1.0-q8f16.ort" =
    asset "${voices}/ort-1.24.2" "kokoro-v1.0-q8f16.ort"
      "65143671df8bf52331652798c9871c7c4fd44a0cc16a864399df48e03d0e4dd7";
  "af_heart.style.bin" =
    asset "${voices}/ort-1.24.2" "af_heart.style.bin"
      "d583ccff3cdca2f7fae535cb998ac07e9fcb90f09737b9a41fa2734ec44a8f0b";
  "config.json" =
    asset "https://huggingface.co/hexgrad/Kokoro-82M/resolve/f3ff357179" "config.json"
      "5abb01e2403b072bf03d04fde160443e209d7a0dad49a423be15196b9b43c17f";
  "espeak/en_dict" =
    asset "${voices}/espeak-ng-1.52" "en_dict"
      "1053f74a34af38abb6fbd64b7838dacbc655a687c48ce1bb663d364a127b05de";
  "espeak/intonations" =
    asset core "intonations"
      "031a105bf6bb2ebcd73a2c579ccfb42469b27266db0078af65ae298fd3588b21";
  "espeak/phondata" =
    asset core "phondata"
      "503571e83260f306c31b25bc92cfad9548fce56a5b25f504267ea106e0f0c8d6";
  "espeak/phonindex" =
    asset core "phonindex"
      "384e5fa6f714ba5356c58008249b78699c31c1ad044b243068d263fb806b7d73";
  "espeak/phontab" =
    asset core "phontab"
      "1b40690667e1e9aa1ba5e5234773c799e7e72ea751426e5150423d53c3f24fa2";
}
