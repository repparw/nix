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


def _validate_t3code_mcp_integration():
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
    transport = settings.get("mcpServers", {}).get("instabox", {}).get("transport", {})
    require(
        transport.get("type") == "http"
        and transport.get("url") == "https://api.instabox.sh/mcp",
        "generated T3 Code settings missing the InstaBox HTTP transport",
    )
    headers = {(h.get("name"), h.get("value")) for h in transport.get("headers", [])}
    require(
        ("X-API-Key", "${INSTABOX_API_KEY}") in headers,
        "generated T3 Code settings missing the InstaBox X-API-Key header",
    )
    build("alpha.config.home-manager.users.repparw.programs.t3code.package")


def _validate_opencode_browse():
    command(
        "nix",
        "build",
        "--no-link",
        "--no-update-lock-file",
        ".#checks.x86_64-linux.browse-mcp",
    )


def _validate_chromium_policy_mode():
    for filename in ("extra.json", "helium-nixos.json"):
        path = f"chromium/policies/managed/{filename}"
        mode = evaluate(f'alpha.config.environment.etc."{path}".mode')
        require(mode == "0644", f"Alpha must copy /etc/{path}, got mode {mode}")


def _validate_auto_upgrade_rollback():
    require(
        evaluate("alpha.config.system.autoUpgrade.rollback.enable") is True,
        "alpha auto-upgrade rollback is not enabled",
    )
    timeout = evaluate("alpha.config.system.autoUpgrade.rollback.timeout")
    require(
        timeout == "60s",
        f"alpha auto-upgrade rollback timeout mismatch: got {timeout!r}",
    )
    health_check = evaluate("alpha.config.system.autoUpgrade.rollback.healthCheck")
    require(
        isinstance(health_check, str) and bool(health_check.strip()),
        "alpha auto-upgrade rollback healthCheck must be a non-empty string",
    )


def _validate_glance_reddit_proxy():
    build("alpha.pkgs.glance")
    require(
        evaluate("epsilon.config.containers.glance.config.services.glance.enable")
        is True,
        "epsilon glance service is not enabled",
    )
    version = evaluate(
        "epsilon.config.containers.glance.config.services.glance.package.version"
    )
    require(
        isinstance(version, str) and bool(version.strip()),
        f"epsilon glance package version must be a non-empty string, got {version!r}",
    )


VALIDATORS = {
    "t3code-mcp-integration": _validate_t3code_mcp_integration,
    "opencode-browse": _validate_opencode_browse,
    "ardia-bin": lambda: build("alpha.pkgs.ardia-bin"),
    "aw-sync": lambda: build("alpha.pkgs.aw-sync"),
    "tasks-org": lambda: build("alpha.pkgs.tasks-org"),
    "chromium-policy-mode": _validate_chromium_policy_mode,
    "auto-upgrade-rollback": _validate_auto_upgrade_rollback,
    "wpaperd-fix": lambda: build("alpha.pkgs.wpaperd"),
    "glance-reddit-proxy": _validate_glance_reddit_proxy,
}


def validate(name):
    validator = VALIDATORS.get(name)
    if validator is None:
        raise ValueError(f"no package validation for {name}")
    validator()


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("watcher")
    arguments = parser.parse_args()
    validate(arguments.watcher)
    print(f"Verified {arguments.watcher}")
