"""Read advisory Ultimate 2C metadata. Never follow redirects or firmware URLs."""

import json
import math
import subprocess
import sys


def extract(body, device):
    data = json.loads(body)
    if data["msgState"] != 1 or data["error"] or not isinstance(data["list"], list):
        raise ValueError
    versions = []
    for entry in data["list"]:
        if entry["type"] != device or entry["beta"] != "":
            continue
        version = entry["version"]
        if type(version) not in (int, float) or not 0 < version < 100:
            raise ValueError
        # The API serializes two-decimal versions as single-precision floats.
        if not math.isclose(version, round(version, 2), rel_tol=1e-7):
            raise ValueError
        versions.append(version)
    return f"v{max(versions):.2f}"


if __name__ == "__main__":
    url, device, timeout = sys.argv[1:]
    curl = ["curl", "-q", "-gfsS", "--max-time", timeout, "--max-filesize", "65536"]
    headers = ["-H", f"Type: {device}", "-H", "Beta: 0"]
    try:
        body = subprocess.check_output([*curl, "-X", "POST", *headers, "--", url])
        print(extract(body, int(device)))
    except (subprocess.CalledProcessError, KeyError, TypeError, ValueError):
        sys.exit(f"8BitDo: no valid stable firmware metadata for type {device}")
