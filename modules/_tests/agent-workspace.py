"""Exercise the packaged launcher's defaults without a GPU or a live desktop."""

import json
import subprocess
import sys

exe = sys.argv[1]


def check(preview, backend):
    assert preview["session"]["backend"] == backend, preview
    assert preview["missing_hidden_workspace_ack"], preview


with subprocess.Popen(
    [exe, "mcp", "--headless"], stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True
) as server:

    def send(method, params, request_id=None):
        message = {"jsonrpc": "2.0", "method": method, "params": params}
        if request_id is not None:
            message["id"] = request_id
        print(json.dumps(message), file=server.stdin, flush=True)
        if request_id is not None:
            for line in server.stdout:
                reply = json.loads(line)
                if reply.get("id") == request_id:
                    return reply["result"]
            raise RuntimeError("MCP server closed before responding")

    send(
        "initialize",
        {
            "protocolVersion": "2025-03-26",
            "capabilities": {},
            "clientInfo": {"name": "nix-check", "version": "1"},
        },
        1,
    )
    send("notifications/initialized", {})
    for index, backend in enumerate(["kwin", "x11"], 2):
        flags = [] if backend == "kwin" else ["--session", backend]
        output = subprocess.check_output(
            [exe, "workspace", "start", "--dry-run", *flags]
        )
        check(json.loads(output)["start_preview"], backend)

        args = {"dry_run": True}
        if flags:
            args["session"] = {"backend": backend}
        result = send(
            "tools/call", {"name": "workspace_start", "arguments": args}, index
        )
        check(json.loads(result["content"][0]["text"])["start_preview"], backend)
