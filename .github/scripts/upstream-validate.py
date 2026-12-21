#!/usr/bin/env python3
"""Build cleanup packages and inspect generated behavior on the candidate SHA."""

import argparse
import json
from pathlib import Path
import re
import subprocess


def command(*args):
    return subprocess.run(
        args, check=True, capture_output=True, text=True
    ).stdout.strip()


def evaluate(attribute):
    return json.loads(
        command(
            "nix",
            "eval",
            "--json",
            "--no-update-lock-file",
            f".#nixosConfigurations.{attribute}",
        )
    )


def build(attribute):
    return Path(
        command(
            "nix",
            "build",
            "--no-link",
            "--print-out-paths",
            "--no-update-lock-file",
            f".#nixosConfigurations.{attribute}",
        )
    )


def require(condition, message):
    if not condition:
        raise ValueError(message)


def validate(name):
    if name == "t3code-mcp-integration":
        for host in ("alpha", "epsilon", "pi"):
            require(
                evaluate(
                    f"{host}.config.home-manager.users.repparw.programs.t3code.enableMcpIntegration"
                )
                is True,
                f"{host} T3 Code MCP integration is not enabled",
            )
            servers = evaluate(
                f"{host}.config.home-manager.users.repparw.programs.mcp.servers"
            )
            instabox = servers.get("instabox", {})
            require(
                instabox.get("url") == "https://api.instabox.sh/mcp",
                f"{host} InstaBox MCP URL mismatch",
            )
            require(
                instabox.get("headers", {}).get("X-API-Key") == "${INSTABOX_API_KEY}",
                f"{host} InstaBox MCP header mismatch",
            )
        activation = evaluate(
            "alpha.config.home-manager.users.repparw.home.activation.t3codeSettingsActivation.data"
        )
        match = re.search(r"/nix/store/[^\s\"']+-t3code-user-settings", activation)
        require(match is not None, "generated T3 Code settings not found in activation")
        build("alpha.config.home-manager.users.repparw.home.activationPackage")
        settings_path = Path(match.group(0))
        require(settings_path.exists(), "generated T3 Code settings were not realised")
        settings = json.loads(settings_path.read_text())
        transport = (
            settings.get("mcpServers", {}).get("instabox", {}).get("transport", {})
        )
        require(
            transport.get("type") == "http"
            and transport.get("url") == "https://api.instabox.sh/mcp",
            "generated T3 Code settings missing the InstaBox HTTP transport",
        )
        headers = {
            (h.get("name"), h.get("value")) for h in transport.get("headers", [])
        }
        require(
            ("X-API-Key", "${INSTABOX_API_KEY}") in headers,
            "generated T3 Code settings missing the InstaBox X-API-Key header",
        )
        build("alpha.config.home-manager.users.repparw.programs.t3code.package")
    elif name == "opencode-browse":
        command(
            "nix",
            "build",
            "--no-link",
            "--no-update-lock-file",
            ".#checks.x86_64-linux.browse-mcp",
        )
    elif name in ("tasks-org", "wpaperd-fix"):
        build(
            {"tasks-org": "alpha.pkgs.tasks-org", "wpaperd-fix": "alpha.pkgs.wpaperd"}[
                name
            ]
        )
    elif name == "ardia-bin":
        build("alpha.pkgs.ardia-bin")
    elif name == "vanta-agent":
        package = build("alpha.config.modules.vanta.package")
        for file in (
            "launcher",
            "metalauncher",
            "osqueryd",
            "osquery-vanta.ext",
            "vanta-cli",
            "cert.pem",
        ):
            require(
                (package / "share/vanta" / file).is_file(),
                f"Missing Vanta file: {file}",
            )
        command(str(package / "bin/vanta-cli"), "--version")
    elif name == "chromium-policy-mode":
        for filename in ("extra.json", "helium-nixos.json"):
            path = f"chromium/policies/managed/{filename}"
            mode = evaluate(f'alpha.config.environment.etc."{path}".mode')
            require(mode == "0644", f"Alpha must copy /etc/{path}, got mode {mode}")
    else:
        raise ValueError(f"no package validation for {name}")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("watcher")
    arguments = parser.parse_args()
    validate(arguments.watcher)
    print(f"Verified {arguments.watcher}")
