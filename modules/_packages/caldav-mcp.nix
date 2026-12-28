{
  lib,
  stdenvNoCC,
  deno,
  jq,
  cacert,
  fetchFromGitHub,
  fetchurl,
  radicale,
  makeWrapper,
}:
let
  src = fetchFromGitHub {
    owner = "spy4x";
    repo = "caldav-mcp";
    rev = "cc69066d3b454fdb2d589c079e5bcac45360e5e3"; # v3.1.0
    hash = "sha256-cBqI7cq4RSzBjvebjyAs9gKk2pO0nmO7gjZHD45+HhI=";
  };
  jose = fetchurl {
    url = "https://registry.npmjs.org/jose/-/jose-6.3.1.tgz";
    hash = "sha512-mk93iX+xGxYGLrE4ClUZQ7ejfBIr6BO8ZZJ0/sFHlMAA1lJJRkVTN1eOOf+OWHvX6d0yEAixxyPOE7P6oZhOEg==";
  };
  vendor = stdenvNoCC.mkDerivation {
    name = "tasks-mcp-vendor";
    inherit src;
    nativeBuildInputs = [
      cacert
      deno
      jq
    ];
    buildPhase = ''
      export HOME=$TMPDIR DENO_NO_UPDATE_CHECK=1
      cp ${../aspects/services/tasks-mcp/readers.ts} readers.ts
      deno cache --vendor --no-npm --frozen readers.ts
      # JSR package indexes change on every release. Keep just the version
      # downloaded under deno.lock and the original immutable version manifest.
      for index in vendor/jsr.io/*/*/meta.json; do
        version=$(basename "$(dirname "$index")"/*_meta.json _meta.json)
        jq -c --arg v "$version" '{scope,name,latest:$v,versions:{($v):{}}}' "$index" > "$index.new"
        mv "$index.new" "$index"
      done
      mv vendor "$out"
    '';
    dontInstall = true;
    dontFixup = true;
    outputHashMode = "recursive";
    outputHash = "sha256-PaucSCRzTIqwhqec5JZns4jjYRUGG7E6ESbju/1H/o8=";
  };
in
stdenvNoCC.mkDerivation {
  pname = "tasks-mcp";
  version = "3.1.0";
  inherit src;
  nativeBuildInputs = [
    makeWrapper
    deno
  ];
  installPhase = ''
    export HOME=$TMPDIR DENO_NO_UPDATE_CHECK=1
    mkdir -p "$out/lib/jose" "$out/bin"
    cp -r caldav tools deno.jsonc deno.lock LICENSE ${../aspects/services/tasks-mcp}/*.ts "$out/lib/"
    tar xf ${jose} -C "$out/lib/jose" --strip-components=1
    ln -s ${vendor} "$out/lib/vendor"
    cd "$out/lib"
    deno check --vendor --no-npm --frozen --cached-only gate.ts
    makeWrapper ${lib.getExe deno} "$out/bin/tasks-mcp" \
      --chdir "$out/lib" --set DENO_NO_UPDATE_CHECK 1 \
      --set RADICALE_BIN ${radicale}/bin/radicale \
      --add-flags "run --no-prompt --vendor --no-npm --frozen --cached-only --allow-net --allow-env=RADICALE_BIN,TMPDIR,CREDENTIALS_DIRECTORY --allow-run=${radicale}/bin/radicale --allow-read=/tmp,/run/credentials --allow-write=/tmp gate.ts"
  '';
  passthru = { inherit vendor; };
  meta.mainProgram = "tasks-mcp";
}
