"""Capture static stdio replies from the exact server shipped with this launcher."""

import json
import subprocess
import sys

from mcp.shared.version import SUPPORTED_PROTOCOL_VERSIONS


def capture(command, init, probe):
    with subprocess.Popen(
        [command], stdin=subprocess.PIPE, stdout=subprocess.PIPE
    ) as p:

        def request(method, params, number):
            msg = {"jsonrpc": "2.0", "method": method, "params": params}
            if number is not None:
                msg["id"] = number
            p.stdin.write(json.dumps(msg).encode() + b"\n")
            p.stdin.flush()
            if number is None:
                return
            reply = json.loads(p.stdout.readline())
            assert reply.pop("id") == number and reply["jsonrpc"] == "2.0"
            return reply

        if probe:
            reply = request("server/discover", probe, 0)
            assert "error" in reply, (
                "revisit discovery when server/discover is supported"
            )
            snapshot["server/discover"][json.dumps(probe, sort_keys=True)] = reply
        reply = request("initialize", init, 1)
        assert reply["result"]["protocolVersion"] == init["protocolVersion"]
        snapshot["initialize"][json.dumps(init, sort_keys=True)] = reply
        request("notifications/initialized", {}, None)
        replies = {}
        for i, method in enumerate(
            ("tools/list", "resources/list", "resources/templates/list", "ping"), 2
        ):
            reply = request(method, {}, i)
            assert "result" in reply and "nextCursor" not in reply["result"]
            replies[method] = reply
        p.stdin.close()
        assert not p.stdout.read() and p.wait() == 0
        assert snapshot.setdefault("discovery", replies) == replies


snapshot = {"initialize": {}, "server/discover": {}}
for version in SUPPORTED_PROTOCOL_VERSIONS:
    capture(
        sys.argv[1],
        {
            "protocolVersion": version,
            "capabilities": {},
            "clientInfo": {"name": "client", "version": "1"},
        },
        None,
    )

# Exercise the observed Codex status, Codex thread and Antigravity handshakes.
codex = {"name": "codex-mcp-client", "title": "Codex", "version": "1"}
agy = {"name": "antigravity-client", "version": "1"}
caps = {"elicitation": {"form": {}, "url": {}}}
thread = {
    **caps,
    "experimental": {"codex/auth-change": {}},
    "extensions": {"codex/connection-lease": {}},
}
for client, version, capabilities in [
    (codex, "2025-06-18", caps),
    (codex, "2025-06-18", thread),
    (agy, "2025-11-25", {**caps, "roots": {"listChanged": True}}),
]:
    capture(
        sys.argv[1],
        {
            "protocolVersion": version,
            "capabilities": capabilities,
            "clientInfo": client,
        },
        {
            "_meta": {
                "io.modelcontextprotocol/protocolVersion": "2026-07-28",
                "io.modelcontextprotocol/clientCapabilities": capabilities,
                "io.modelcontextprotocol/clientInfo": client,
            }
        },
    )
json.dump(snapshot, sys.stdout, sort_keys=True)
