{
  inputs,
  lib,
  pkgs,
}:
let
  readLockedVersion =
    lockPath: provider:
    let
      lockFile = builtins.readFile lockPath;
      marker = "provider \"registry.opentofu.org/${provider}\" {";
      parts = lib.splitString marker lockFile;
      block = builtins.head (lib.splitString "}" (lib.last parts));
      versions = builtins.filter (v: v != null) (
        map (builtins.match "[[:space:]]*version[[:space:]]*=[[:space:]]*\"([^\"]+)\"[[:space:]]*") (
          lib.splitString "\n" block
        )
      );
    in
    if parts == [ lockFile ] then
      throw "checks.tofu: ${toString lockPath} has no ${provider} provider block"
    else if versions == [ ] then
      throw "checks.tofu: the ${provider} provider block in ${toString lockPath} has no version"
    else
      builtins.head (builtins.head versions);
  ociLock = ../../infra/.terraform.lock.hcl;
  cfLock = ../../infra/cloudflare/.terraform.lock.hcl;
  routerLock = ../../infra/router/.terraform.lock.hcl;
  ociVersion = readLockedVersion ociLock "oracle/oci";
  ociProvider = pkgs.fetchurl {
    url = "https://github.com/oracle/terraform-provider-oci/releases/download/v${ociVersion}/terraform-provider-oci_${ociVersion}_linux_amd64.zip";
    sha256 = "3e3017f035fac18114e0b1d29c72430958054def0f800c22d36e1144d0c76422";
  };
  cloudflareVersion = readLockedVersion cfLock "cloudflare/cloudflare";
  cloudflareProvider = pkgs.fetchurl {
    url = "https://github.com/cloudflare/terraform-provider-cloudflare/releases/download/v${cloudflareVersion}/terraform-provider-cloudflare_${cloudflareVersion}_linux_amd64.zip";
    sha256 = "800cf3c99cb3a40132eb73295cea67b99b8133162e464de58775332854b41a41";
  };
  tplinkVersion = readLockedVersion routerLock "repparw/tplink";
  tplinkProvider = pkgs.fetchurl {
    url = "https://github.com/repparw/terraform-provider-tplink/releases/download/v${tplinkVersion}/terraform-provider-tplink_${tplinkVersion}_linux_amd64.zip";
    sha256 = "31eae21e84e8aa9357f4be7c86a596959550c3ce106edfe546a4aa2ea00fa8dd";
  };
  tplinkRuntimeLibs = lib.makeLibraryPath [
    pkgs.zlib
    pkgs.stdenv.cc.cc.lib
  ];
in
pkgs.runCommand "check-tofu"
  {
    nativeBuildInputs = [
      pkgs.opentofu
      pkgs.patchelf
      pkgs.unzip
    ];
  }
  ''
    export HOME=$TMPDIR
    export TF_IN_AUTOMATION=1

    # OpenTofu's filesystem mirror expects provider binaries at
    # <dir>/<host>/<namespace>/<type>/<version>/<os>_<arch>/.
    oci_dir=$TMPDIR/plugins/registry.opentofu.org/oracle/oci/${ociVersion}/linux_amd64
    cf_dir=$TMPDIR/plugins/registry.opentofu.org/cloudflare/cloudflare/${cloudflareVersion}/linux_amd64
    tplink_dir=$TMPDIR/plugins/registry.opentofu.org/repparw/tplink/${tplinkVersion}/linux_amd64
    mkdir -p "$oci_dir" "$cf_dir" "$tplink_dir"
    unzip -q -j ${ociProvider} -d "$oci_dir"
    unzip -q -j ${cloudflareProvider} -d "$cf_dir"
    unzip -q -j ${tplinkProvider} -d "$tplink_dir"

    cat > "$TMPDIR/tofu.rc" <<EOF
    provider_installation {
      filesystem_mirror {
        path    = "$TMPDIR/plugins"
        include = ["registry.opentofu.org/*/*"]
      }
    }
    EOF
    export TF_CLI_CONFIG_FILE="$TMPDIR/tofu.rc"

    cp -r ${inputs.self}/infra module
    chmod -R u+w module
    cd module
    mkdir -p .terraform
    tofu init -backend=false -input=false
    tofu fmt -check -recursive .
    tofu validate .

    (
      cd cloudflare
      mkdir -p .terraform
      export TF_VAR_state_encryption_passphrase="disposable-ci-validation-passphrase"
      tofu init -backend=false -input=false
      tofu validate .
      tofu test
    )

    (
      cd router
      mkdir -p .terraform
      tofu init -backend=false -input=false
      # tofu init above verifies the unmodified mirrored archive against
      # .terraform.lock.hcl. OpenTofu also re-checks .terraform/providers
      # hashes during tofu validate, so patch a separate copy and point
      # tofu validate at it via dev_overrides so the frozen binary can run
      # in the Nix sandbox without /lib64/ld-linux-x86-64.so.2.
      tplink_bin=.terraform/providers/registry.opentofu.org/repparw/tplink/${tplinkVersion}/linux_amd64/terraform-provider-tplink_v${tplinkVersion}
      tplink_patched_dir=$TMPDIR/patched-tplink
      mkdir -p "$tplink_patched_dir"
      cp "$tplink_bin" "$tplink_patched_dir/terraform-provider-tplink"
      chmod u+w "$tplink_patched_dir/terraform-provider-tplink"
      patchelf \
        --set-interpreter "${pkgs.stdenv.cc.bintools.dynamicLinker}" \
        --set-rpath "${tplinkRuntimeLibs}" \
        "$tplink_patched_dir/terraform-provider-tplink"
      cat > "$TMPDIR/tofu-router-validate.rc" <<EOF
    provider_installation {
      dev_overrides {
        "registry.opentofu.org/repparw/tplink" = "$tplink_patched_dir"
      }
      filesystem_mirror {
        path    = "$TMPDIR/plugins"
        include = ["registry.opentofu.org/*/*"]
      }
    }
    EOF
      TF_CLI_CONFIG_FILE="$TMPDIR/tofu-router-validate.rc" tofu validate .
    )
    touch $out
  ''
