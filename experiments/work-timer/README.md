# Experimental work timer

Keep Python in production. This standalone Blood 0.0.26 package has no entry
point, Nix dependency or deployment path. It models the timing rules from
[work_timer.py](../../modules/aspects/activity-tracking/work_timer.py).
The caller supplies whole Unix seconds after acquiring any lock. Use modern
Argentina time, the default thresholds and ordered keypresses. Probes may
arrive late. Display reads a snapshot and leaves the original state intact.

This excludes persistence, session events, notification delivery, formatting
and system probes. The [Blood security policy](https://github.com/anomalyco/blood/security/policy)
documents known ownership gaps. Passing the tests does not establish safety.

## Run in a disposable directory

From this directory on Linux ARM64 with Clang and LLD available, use a
fresh cache and the [pinned release](https://github.com/anomalyco/blood/releases/tag/v0.0.26).
Run the tools in an isolated environment without secrets or network access
after downloading the archive.

```sh
set -eu
tmp=$(mktemp -d)
cp -R src package.blood "$tmp/"
cd "$tmp"
curl -fL https://github.com/anomalyco/blood/releases/download/v0.0.26/blood-0.0.26-linux-arm64.tar.gz -o sdk.tgz
echo '5dfb7513c951b806aa32caf6c2bfedefd07e509571634624f5f27062ad219870  sdk.tgz' | sha256sum -c -
mkdir sdk home project
tar -xzf sdk.tgz -C sdk
mv src package.blood project/
export HOME="$tmp/home" BLOOD_TOOLCHAIN=local PATH="$tmp/sdk:$PATH"
cd project
blood --version
blood test --engine vm
blood test --engine vm --seeds 256
blood test --engine native
blood check
blood lint
```

The seeds command selects only the property test. Run the full suite too.
