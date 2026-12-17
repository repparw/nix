{
  lib,
  rustPlatform,
  fetchFromGitHub,
  makeWrapper,
  pkg-config,
  perl,
  openssl,
  rust-jemalloc-sys,
  sqlite,
}:

# ActivityWatch 0.14.2 (matching nixpkgs a349d4b3ce421fa2a68b233bf13609665ebf0884)
# builds only the aw-server package: cargoBuildFlags = [ "--package aw-server" ]
# to "bypass broken aw-sync features" (nixpkgs PR #578526). Building the
# aw-sync package from the same pinned sources fails in nixpkgs'
# cargo-auditable wrapper ("package aw-client-rust does not have feature
# clap"), and the resulting binary panics at runtime when a list-valued flag
# such as --buckets is used (clap "Mismatch between definition and access").
# The latter is fixed upstream by ActivityWatch/aw-server-rust#876
# (b0422a7788fb); the type fixes below backport exactly that change.
# auditable = false is the buildRustPackage switch for the wrapper failure.
let
  version = "0.14.2";
  sources = fetchFromGitHub {
    owner = "ActivityWatch";
    repo = "activitywatch";
    rev = "v${version}";
    hash = "sha256-lAE9pTC9tGB0mIuYOPcsWyv66aOov/5uA8QblvmlrOw=";
    fetchSubmodules = true;
  };
in
rustPlatform.buildRustPackage {
  pname = "aw-sync";
  inherit version;

  src = "${sources}/aw-server-rust";

  cargoHash = "sha256-8qbH7jlduLQhfrGMbpvZYs/BMojzaGOIa3+Prv0tlO0=";

  auditable = false;
  cargoBuildFlags = [ "--package aw-sync" ];
  cargoTestFlags = [ "--package aw-sync" ];

  postPatch = ''
    substituteInPlace aw-server/src/version.rs \
      --replace-fail 'option_env!("CARGO_PKG_VERSION")' 'Some("${version}")'
    substituteInPlace aw-sync/src/main.rs \
      --replace-fail 'buckets: Option<Vec<String>>' 'buckets: Option<::std::vec::Vec<String>>' \
      --replace-fail 'host: Option<Vec<String>>' 'host: Option<::std::vec::Vec<String>>' \
      --replace-fail 'bucket: Option<Vec<String>>' 'bucket: Option<::std::vec::Vec<String>>'
  '';

  # Some tests resolve config dirs under $HOME (same fix as nixpkgs aw-server-rust).
  preCheck = ''
    export HOME="$TMPDIR"
  '';

  nativeBuildInputs = [
    makeWrapper
    pkg-config
    perl
  ];

  buildInputs = [
    openssl
    rust-jemalloc-sys
    sqlite
  ];

  meta = {
    description = "Sync tool for ActivityWatch (aw-sync CLI)";
    homepage = "https://github.com/ActivityWatch/aw-server-rust";
    license = lib.licenses.mpl20;
    mainProgram = "aw-sync";
    platforms = lib.platforms.linux;
  };
}
