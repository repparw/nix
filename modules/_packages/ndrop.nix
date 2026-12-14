{
  coreutils,
  fetchFromGitHub,
  iputils,
  jq,
  lib,
  libnotify,
  makeWrapper,
  niri,
  nix-update-script,
  scdoc,
  stdenvNoCC,
  util-linux,
  withNiri ? true,
}:

stdenvNoCC.mkDerivation {
  pname = "ndrop";
  version = "0-unstable-2026-01-24";

  src = fetchFromGitHub {
    owner = "Schweber";
    repo = "ndrop";
    rev = "f2fb1c611811c48b48cd0f0fecab4f3f935e7405";
    hash = "sha256-/Xco1sr76+F3mAIGq29yp5Y6FPcXS/AVXDpwZ1+rLQk=";
  };

  nativeBuildInputs = [
    makeWrapper
    scdoc
  ];

  makeFlags = [ "PREFIX=$(out)" ];

  postInstall = ''
    wrapProgram $out/bin/ndrop --prefix PATH ':' \
      "${
        lib.makeBinPath (
          [
            coreutils
            iputils
            jq
            libnotify
            util-linux
          ]
          ++ lib.optional withNiri niri
        )
      }"
  '';

  passthru.updateScript = nix-update-script {
    extraArgs = [ "--version=branch" ];
  };

  meta = {
    description = "Emulate 'tdrop' in niri (run, show and hide programs via keybind - similar to a dropdown terminal)";
    homepage = "https://github.com/Schweber/ndrop";
    license = lib.licenses.agpl3Only;
    platforms = lib.platforms.linux;
    maintainers = [ ];
    mainProgram = "ndrop";
  };
}
