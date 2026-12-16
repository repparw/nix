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


def validate(name, architecture):
    if architecture == "arm":
        require(name == "t3code-split", "unexpected native ARM request")
        for host in ("pi", "epsilon"):
            package = build(
                f"{host}.config.home-manager.users.repparw.programs.t3code.package"
            )
            upstream = evaluate(f"{host}.pkgs.t3code-cli.outPath")
            require(str(package) == upstream, f"{host} must select the upstream CLI")
            closure = command(
                "nix", "path-info", "--recursive", str(package)
            ).splitlines()
            require(
                not any(re.search(r"-electron-[0-9]", path) for path in closure),
                f"{host} CLI closure contains Electron",
            )
        return
    if name == "t3code-connect":
        split = json.loads(
            command(
                "nix",
                "eval",
                "--json",
                "--no-update-lock-file",
                ".#nixosConfigurations.alpha.pkgs",
                "--apply",
                "p: p ? t3code-cli",
            )
        )
        package = build("alpha.pkgs.t3code-desktop" if split else "alpha.pkgs.t3code")
        entries = build("alpha.config.home-manager.users.repparw.home.path")
        desktop = (entries / "share/applications/t3code.desktop").read_text()
        require(
            "x-scheme-handler/t3code" in desktop and "%U" in desktop,
            "desktop entry must support Connect URLs",
        )
        defaults = evaluate(
            "alpha.config.home-manager.users.repparw.xdg.mimeApps.defaultApplications"
        )
        require(
            "t3code.desktop" in defaults.get("x-scheme-handler/t3code", []),
            "Connect scheme must have a default handler",
        )
        unwrapped = build(
            "alpha.pkgs.t3code-desktop.unwrapped"
            if split
            else "alpha.pkgs.t3code.unwrapped"
        )
        # Server bundles include the web client; Electron's main process only
        # embeds the publishable key and delegates relay authentication to it.
        values = (
            "pk_live_Y2xlcmsudDMuY29kZXMk",
            "t3-relay",
            "hzxSgY2cH10sDU2r",
            "https://relay.t3.codes",
        )
        for area, expected in (("server", values), ("desktop", values[:1])):
            files = [
                path
                for path in (unwrapped / f"libexec/t3code/apps/{area}").rglob("*")
                if path.suffix in (".mjs", ".js", ".cjs")
                and "node_modules" not in path.parts
            ]
            text = "\n".join(path.read_text(errors="replace") for path in files)
            require(
                all(value in text for value in expected),
                f"Connect identifiers missing in {area} bundle",
            )
    elif name == "t3code-split":
        package = build(
            "alpha.config.home-manager.users.repparw.programs.t3code.package"
        )
        require(
            str(package) == evaluate("alpha.pkgs.t3code-desktop.outPath"),
            "Alpha must select the upstream desktop package",
        )
    elif name == "t3code-bump":
        split = json.loads(
            command(
                "nix",
                "eval",
                "--json",
                "--no-update-lock-file",
                ".#nixosConfigurations.alpha.pkgs",
                "--apply",
                "p: p ? t3code-cli",
            )
        )
        for host in ("alpha", "pi", "epsilon"):
            version = evaluate(
                f"{host}.config.home-manager.users.repparw.programs.t3code.package.version"
            )
            require(
                bool(re.fullmatch(r"[0-9]+\.[0-9]+\.[0-9]+", version)),
                f"unexpected {host} T3 Code version",
            )
            require(
                tuple(map(int, version.split("."))) >= (0, 1, 16),
                f"{host} T3 Code is older than 0.1.16",
            )
        build("alpha.pkgs.t3code-desktop" if split else "alpha.pkgs.t3code")
    elif name == "t3code-mcp-integration":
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
    parser.add_argument("--architecture", choices=("x86", "arm"), default="x86")
    arguments = parser.parse_args()
    validate(arguments.watcher, arguments.architecture)
    print(f"Verified {arguments.watcher} on {arguments.architecture}")
