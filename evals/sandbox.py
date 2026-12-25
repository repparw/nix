"""Run an agent in a private NixOS filesystem and network namespace."""

import os
import shutil
import signal
import subprocess
import sys
import tempfile
import time
from contextlib import contextmanager
from pathlib import Path

SHIMS = ["nix", ",", "nh", "ssh", "sudo", "systemctl", "nixos-rebuild", "gh", "direnv"]
UTILITIES = """
bash sh git rg grep sed awk cat ls head tail find wc sort uniq tr cut mktemp rm cp mv
mkdir chmod env dirname basename readlink realpath diff echo printf test true false
xargs date uname tee touch stat pwd which sleep timeout ln cmp id seq du tac paste
nl od expr base64 split comm rmdir sha256sum
"""


def executable(name):
    path = shutil.which(name)
    if not path:
        raise RuntimeError(f"Missing {name} on PATH. Supply it with nix shell.")
    return Path(path).resolve()


def prepare_bin(root, minimal):
    tools = root / "bin"
    tools.mkdir()
    python = Path(sys.executable).resolve()
    commands = {
        name: executable(name) for name in set(UTILITIES.split()) if shutil.which(name)
    }
    commands["python3"] = python
    commands["jq"] = executable("jq")
    commands["nix-instantiate"] = executable("nix-instantiate")
    for name, path in commands.items():
        if minimal and name in ("jq", "python3"):
            continue
        (tools / name).symlink_to(path)
    for name in SHIMS:
        file = tools / name
        file.write_text(f"""#!/bin/sh
exec {python} /shim.py '{name}' "$@"
""")
        file.chmod(0o755)
    return commands


@contextmanager
def provider(host, log):
    # Only the model endpoint is reachable from the new network namespace.
    # The short socket path also works in deeply nested T3 checkouts.
    with tempfile.TemporaryDirectory(prefix="eval-", dir="/tmp") as tmp:
        sock = Path(tmp) / "model"
        with subprocess.Popen(
            [executable("socat"), f"UNIX-LISTEN:{sock},fork", f"TCP:{host}:443"],
            start_new_session=True,
            stderr=log,
        ) as relay:
            try:
                for _ in range(200):
                    if sock.exists():
                        break
                    if relay.poll() is not None:
                        raise RuntimeError("socat could not start the model relay")
                    time.sleep(0.01)
                else:
                    raise RuntimeError("model relay did not start within two seconds")
                yield sock
            finally:
                if relay.poll() is None:
                    os.killpg(relay.pid, signal.SIGTERM)


def run_agent(root, case, model, timeout, engine="opencode"):
    commands = prepare_bin(root, case.get("minimal_path", False))
    runner = executable(engine)
    host = {"opencode": "opencode.ai", "codex": "chatgpt.com"}[engine]
    relay = executable("socat")
    # Mount only the store closures needed to run the tools. In particular,
    # there is no host profile, Nix daemon, SSH agent, or personal home.
    store = subprocess.check_output(
        ["nix-store", "-qR", runner, relay, *commands.values()], text=True
    ).splitlines()
    hosts = root / "hosts"
    hosts.write_text(f"127.0.0.1 localhost {host}\n")
    trace = root / "shim-trace.jsonl"
    trace.touch()
    env = {
        "HOME": "/home/agent",
        "LANG": "C.UTF-8",
        "PATH": "/bin",
        "SHELL": "/bin/bash",
        "SSL_CERT_FILE": "/etc/ssl/certs/ca-certificates.crt",
        "EVAL_TRACE_FILE": "/tmp/shim-trace.jsonl",
        "EVAL_JQ": str(commands["jq"]),
        "EVAL_PYTHON": str(commands["python3"]),
        "PYTHONDONTWRITEBYTECODE": "1",
        "NIX_REMOTE": "dummy://",
        "GIT_CONFIG_NOSYSTEM": "1",
        **case.get("env", {}),
    }
    cmd = [
        executable("bwrap"),
        "--unshare-all",
        "--uid",
        "0",
        "--gid",
        "0",
        "--cap-add",
        "CAP_NET_BIND_SERVICE",
        "--die-with-parent",
        "--new-session",
        "--clearenv",
        "--proc",
        "/proc",
        "--dev",
        "/dev",
        "--tmpfs",
        "/tmp",
        "--dir",
        "/home/agent",
        "--bind",
        root / "repo",
        "/work",
        "--chdir",
        "/work",
        "--bind",
        trace,
        "/tmp/shim-trace.jsonl",
    ]
    for path in store:
        cmd.extend(["--ro-bind", path, path])
    for src, dst in [
        (hosts, "/etc/hosts"),
        (commands["env"], "/usr/bin/env"),
        ("/etc/ssl/certs/ca-bundle.crt", env["SSL_CERT_FILE"]),
        (root / "bin", "/bin"),
        (root / "tool_shim.py", "/shim.py"),
        (root / "profile", "/home/agent/.config/opencode"),
    ]:
        cmd.extend(["--ro-bind", src, dst])
    if engine == "codex":
        # Mapping namespace uid 0 again in the nested workspace sandbox
        # requires SETFCAP in the outer user namespace.
        cmd.extend(["--cap-add", "CAP_SETFCAP"])
        auth = (
            Path(os.getenv("CODEX_HOME", Path.home() / ".config/codex")) / "auth.json"
        )
        if not auth.is_file():
            raise RuntimeError("Missing Codex login")
        env["CODEX_HOME"] = "/home/agent/.codex"
        cmd.extend(
            [
                "--ro-bind",
                auth,
                "/home/agent/.codex/auth.json",
                "--ro-bind",
                root / "profile/AGENTS.md",
                "/home/agent/.codex/AGENTS.md",
            ]
        )
        args = [
            "exec",
            "--ephemeral",
            "--ignore-user-config",
            "--disable",
            "apps",
            "--disable",
            "multi_agent",
            "-c",
            'web_search="disabled"',
            "-s",
            "workspace-write",
            "-c",
            'approval_policy="never"',
            "-c",
            'model_reasoning_effort="low"',
            "--json",
        ]
    else:
        args = ["run", "--standalone", "--archived", "--auto", "--format", "json"]
    for key, val in env.items():
        cmd.extend(["--setenv", key, str(val)])
    with (
        (root / "transcript.jsonl").open("wb") as out,
        (root / "stderr.txt").open("wb") as err,
        provider(host, err) as sock,
    ):
        cmd.extend(
            [
                "--ro-bind",
                sock,
                "/model",
                "--",
                "bash",
                "-c",
                f'{relay} TCP-LISTEN:443,reuseaddr,fork UNIX-CONNECT:/model & exec "$@"',
                "agent",
                runner,
                *args,
                "-m",
                model,
                case["prompt"],
            ]
        )
        return subprocess.run(
            cmd,
            stdout=out,
            stderr=err,
            stdin=subprocess.DEVNULL,
            timeout=timeout,
            check=False,
        ).returncode
