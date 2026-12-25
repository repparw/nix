"""Exercise the generated stdio launcher against the real package, offline."""

import json
import subprocess
import sys
import tempfile
from pathlib import Path

server, launcher = sys.argv[1:]
store_path = str(Path(server).parent.parent)


def session(command, version, client, discovery_only=False):
    with (
        tempfile.TemporaryFile() as log,
        subprocess.Popen(
            [command], stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=log
        ) as p,
    ):
        replies = []

        def send(method, params=None, number=None):
            msg = {"jsonrpc": "2.0", "method": method}
            if params is not None:
                msg["params"] = params
            if number is not None:
                msg["id"] = number
            p.stdin.write(json.dumps(msg).encode() + b"\n")
            p.stdin.flush()
            if number is None:
                return
            reply = json.loads(p.stdout.readline())
            assert reply["id"] == number, reply
            replies.append(reply)
            return reply

        # Both clients probe before initialize. Codex also requests resources.
        caps = {"elicitation": {"form": {}, "url": {}}}
        roots = client == "antigravity"
        if client == "thread":
            caps["experimental"] = {"codex/auth-change": {}}
            caps["extensions"] = {"codex/connection-lease": {}}
        if roots:
            caps["roots"] = {"listChanged": True}
        init = {
            "protocolVersion": version,
            "capabilities": caps,
            "clientInfo": {"name": "test", "version": "1"},
        }
        assert "error" in send(
            "server/discover",
            {"_meta": {"io.modelcontextprotocol/protocolVersion": "2026-07-28"}},
            0,
        )
        assert "result" in send("initialize", init, "init")
        send("notifications/initialized", {} if roots else None)
        methods = ["tools/list"]
        if client == "status":
            methods.extend(["resources/templates/list", "resources/list"])
        for i, method in enumerate(methods, 1):
            params = {} if roots else {"_meta": {"progressToken": i - 1}}
            assert "result" in send(method, params, i)
        assert {t["name"] for t in replies[2]["result"]["tools"]} == {
            "nix",
            "nix_versions",
        }
        if discovery_only:
            # FastMCP emits a startup banner on stderr even before the first request.
            assert log.tell() == 0
        else:
            params = {
                "name": "nix",
                "arguments": {"action": "store", "query": store_path, "type": "ls"},
            }
            # Exceed the discovery read limit and queue another line before
            # receiving the first response. Neither may be lost during replay.
            first = {
                "jsonrpc": "2.0",
                "id": 5,
                "method": "tools/call",
                "params": params,
            }
            padding = b" " * 131072 if roots else b""
            p.stdin.write(padding + json.dumps(first).encode() + b"\n")
            p.stdin.write(b'{"jsonrpc":"2.0","id":"queued","method":"ping"}\n')
            p.stdin.flush()
            batch = [json.loads(p.stdout.readline()) for _ in range(2)]
            results = {r["id"]: r["result"] for r in batch}
            assert (
                results["queued"] == {} and "bin/" in results[5]["content"][0]["text"]
            )
            replies.append(results)
            result = send("tools/call", params, 6)["result"]
            assert not result["isError"] and "bin/" in result["content"][0]["text"]
            assert send("tools/call", {"name": "nix_versions", "arguments": {}}, 7)[
                "result"
            ]["isError"]
            p.stdin.write(b"{malformed}\n")
            p.stdin.flush()
            error = json.loads(p.stdout.readline())
            assert error["method"] == "notifications/message"
            replies.append(error)
            assert send("ping", {}, 8)["result"] == {}
        p.stdin.close()
        assert not p.stdout.read() and p.wait() == 0
        return replies


for version, client in [
    ("2025-06-18", "status"),
    ("2025-06-18", "thread"),
    ("2025-11-25", "antigravity"),
]:
    session(launcher, version, client, discovery_only=True)
    assert session(launcher, version, client) == session(server, version, client)
# Unknown versions must negotiate with the package.
assert session(launcher, "unknown", "thread") == session(server, "unknown", "thread")
