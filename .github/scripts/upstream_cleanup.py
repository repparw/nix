"""Map a watcher to its single removable module."""

import re


def module_path(name):
    if not re.fullmatch(r"[a-z0-9-]+", name):
        raise ValueError("invalid removable upstream watcher")
    return f"modules/aspects/upstream/{name}.nix"
