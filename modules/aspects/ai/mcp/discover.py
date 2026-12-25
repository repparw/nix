"""Capture static stdio replies from the exact server shipped with this launcher."""

import json
import subprocess
import sys

from mcp.shared.version import SUPPORTED_PROTOCOL_VERSIONS


def capture(command, version):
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

        # Codex and Antigravity try the newer protocol before initialize.
        probe = request("server/discover", {}, 0)
        assert "error" in probe, (
            "revisit discovery when the server supports server/discover"
        )
        init = request(
            "initialize",
            {
                "protocolVersion": version,
                "capabilities": {},
                "clientInfo": {"name": "probe", "version": "1"},
            },
            1,
        )
        assert init["result"]["protocolVersion"] == version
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
        return probe, init, replies


snapshot = {"initialize": {}}
for version in SUPPORTED_PROTOCOL_VERSIONS:
    probe, init, replies = capture(sys.argv[1], version)
    assert snapshot.setdefault("discovery", replies) == replies
    assert snapshot.setdefault("probe", probe) == probe
    snapshot["initialize"][version] = init
json.dump(snapshot, sys.stdout, sort_keys=True)
