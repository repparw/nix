{
  lib,
  stdenv,
  fetchFromGitHub,
  cmake,
  pkg-config,
  bluez,
  dbus,
}:

stdenv.mkDerivation rec {
  pname = "sony-device-center";
  version = "0.1.6";

  src = fetchFromGitHub {
    owner = "marconvcm";
    repo = "sony-device-center";
    tag = "v${version}";
    hash = "sha256-z2bBW1VEm/3ki+bkKClgZVRuwVy22Nfm4EH+OTTFxbA=";
  };

  nativeBuildInputs = [
    cmake
    pkg-config
  ];

  buildInputs = [
    bluez
    dbus
  ];

  postPatch = ''
    substituteInPlace CMakeLists.txt \
      --replace-fail 'add_subdirectory(apps/device-center)' '# skipped GUI target' \
      --replace-fail 'add_subdirectory(Client)' '# skipped legacy ImGui target'
  '';

  cmakeFlags = [
    "-DBUILD_TESTING=OFF"
  ];

  installPhase = ''
    runHook preInstall
    install -Dm755 apps/sonyd/sonyd "$out/bin/sonyd"
    install -Dm755 apps/sonyctl/sonyctl "$out/bin/sonyctl"
    runHook postInstall
  '';

  meta = with lib; {
    description = "Headless daemon (sonyd) and CLI (sonyctl) for controlling Sony headphones over Bluetooth RFCOMM";
    homepage = "https://github.com/marconvcm/sony-device-center";
    license = licenses.mit;
    platforms = platforms.linux;
    maintainers = [ ];
  };
}
