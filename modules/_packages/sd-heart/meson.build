ipa = custom_target('heart-ipa',
  input: ['Cargo.toml', 'Cargo.lock', 'src/lib.rs'],
  output: 'libheart_ipa.a',
  command: ['sh', '-ec', 'cargo build --locked --release --manifest-path "$1" --target-dir "$2" && cp "$2/release/libheart_ipa.a" "$3"',
    'build-ipa', '@INPUT0@', meson.current_build_dir() / 'cargo', '@OUTPUT@'])
executable('sd_heart', 'sd_heart.c', '../onnx-modules/kokoro/kokoro.c', module_src, ipa,
  include_directories: [speechd_inc, shim_inc, common_inc, include_directories('../onnx-modules/kokoro')],
  dependencies: module_deps + [ort, json_glib],
  install: true, install_dir: module_dir)
