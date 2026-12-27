{
  lib,
  stdenvNoCC,
  fetchurl,
  unzip,
  archisteamfarm,
}:

stdenvNoCC.mkDerivation rec {
  pname = "freepackages";
  version = "1.7.2.4";

  src = fetchurl {
    url = "https://github.com/Citrinate/FreePackages/releases/download/${version}/FreePackages.zip";
    hash = "sha256-qS4TNq6rYgjyMV5a+6e392otV1WsdBX6xDExwl8xIFk=";
  };

  dontUnpack = true;
  nativeBuildInputs = [ unzip ];

  installPhase = ''
    mkdir -p $out/lib/FreePackages
    unzip -q "$src" -d "$out/lib/FreePackages"
  '';

  doInstallCheck = true;
  nativeInstallCheckInputs = [ archisteamfarm ];
  installCheckPhase = ''
    export HOME=$TMPDIR/home
    mkdir -p config plugins
    echo '{}' > config/ASF.db
    echo '{"IPC":false,"UpdatePeriod":0}' > config/ASF.json
    ln -s "$out/lib/FreePackages" plugins/
    # ASF stays running after loading plugins, even without any bots.
    status=0
    timeout 15s ArchiSteamFarm --no-restart --service --path "$PWD" > asf.log 2>&1 || status=$?
    if [[ $status != 124 ]] || ! grep -Fq 'FreePackages has been loaded successfully!' asf.log; then
      cat asf.log
      exit 1
    fi
  '';

  meta = with lib; {
    description = "ASF plugin for finding and redeeming free Steam games";
    homepage = "https://github.com/Citrinate/FreePackages";
    license = licenses.asl20;
    platforms = platforms.linux;
    maintainers = [ ];
  };
}
