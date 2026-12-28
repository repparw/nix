"""Default unprofiled starts to KWin until upstream offers a backend setting."""

import json
import os
import subprocess
import sys
import threading


def default_session(line):
    # Forward all other stdio MCP traffic byte for byte.
    try:
        request = json.loads(line)
    except ValueError:
        return line
    match request:
        case {"method": "tools/call", "params": {"name": "workspace_start"} as params}:
            args = params.setdefault("arguments", {})
            if (
                isinstance(args, dict)
                and args.get("profile") is None
                and args.get("session") is None
            ):
                args["session"] = {"backend": "kwin"}
                return json.dumps(request).encode() + b"\n"
    return line


def forward_requests(pipe):
    # Use a separate reader so an early server exit never waits for client EOF.
    try:
        with pipe, open(0, "rb", closefd=False) as client:
            for line in client:
                pipe.write(default_session(line))
                pipe.flush()
    except BrokenPipeError:
        pass


def main(argv):
    # Global permission flags precede the command. Forward them unchanged.
    command = argv[1:]
    while command and command[0].startswith("--permissions"):
        command = command[2:] if command[0] == "--permissions" else command[1:]

    if command[:2] == ["workspace", "start"]:
        if "--profile" not in command and "--session" not in command:
            argv.extend(["--session", "kwin"])
    if command[:1] != ["mcp"]:
        os.execv(argv[0], argv)

    with subprocess.Popen(argv, stdin=subprocess.PIPE) as server:
        threading.Thread(
            target=forward_requests, args=(server.stdin,), daemon=True
        ).start()
        return server.wait()


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
