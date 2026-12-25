"""Exercise the generated stdio launcher against the real package, offline."""

import io
import json
import subprocess
import sys
import tempfile
from pathlib import Path

from lazy import ReplayInput, ReplayOutput, discover, handshake

server, launcher = sys.argv[1:]
store_path = str(Path(server).parent.parent)


def check_handoff(init, response, tools):
    # Use the actual replies to exercise fallback without starting a fresh
    # Python server for every malformed input.
    snapshot = {
        "initialize": {handshake(init, False): response},
        "discovery": {"tools/list": tools},
    }
    start = (
        json.dumps(
            {"jsonrpc": "2.0", "id": 1, "method": "initialize", "params": init}
        ).encode()
        + b"\n"
    )
    prefix = start + b'{"jsonrpc":"2.0","method":"notifications/initialized"}\n'
    request = b'{"jsonrpc":"2.0","id":2,"method":"tools/list","params":{}}\n'
    for line in [
        request.replace(b":2,", b":" + val + b",")
        for val in (b"true", b"null", b"NaN", b"1.0", b'"\\ud800"', b'2,"id":3')
    ] + [
        request.replace(b"{}", params)
        for params in (
            b"[]",
            b'{"_meta":{"progressToken":"\\ud800"}}',
            b'{"_meta":{"progressToken":NaN}}',
        )
    ]:
        assert discover(snapshot, io.BytesIO(prefix + line), io.StringIO())[:2] == (
            prefix,
            line,
        )
    for value in (b"1", b"NaN"):
        line = start.replace(b"true", value)
        assert line != start
        assert discover(snapshot, io.BytesIO(line), io.StringIO())[:2] == (b"", line)

    # A changed initialize reply must fail before the SDK can see a tool.
    output = ReplayOutput(response)
    stream = ReplayInput(prefix, b"pending tool", output)
    assert stream.read1() == prefix
    for action in (lambda: output.write(b"{}\n"), stream.read1):
        try:
            action()
        except ValueError as error:
            assert "initialization changed" in str(error)
        else:
            raise AssertionError("mismatched handshake accepted")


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
        info = (
            {"name": "antigravity-client", "version": "v1.0.0"}
            if roots
            else {"name": "codex-mcp-client", "title": "Codex", "version": "0.177.4"}
        )
        init = {
            "protocolVersion": version,
            "capabilities": caps,
            "clientInfo": info,
        }
        assert "error" in send(
            "server/discover",
            {
                "_meta": {
                    "io.modelcontextprotocol/protocolVersion": "2026-07-28",
                    "io.modelcontextprotocol/clientInfo": info,
                    "io.modelcontextprotocol/clientCapabilities": caps,
                }
            },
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
            if roots:
                check_handoff(init, replies[1], replies[2])
                p.stdin.write(
                    b'{"jsonrpc":"2.0","id":"\\ud800","method":"tools/list"}\n'
                )
                p.stdin.flush()
                assert (
                    json.loads(p.stdout.readline())["method"] == "notifications/message"
                )
                assert send("ping", {}, 9)["result"] == {}
            elif client == "thread":
                # Close during imports. The SDK can finish or cancel on EOF.
                p.stdin.write(
                    b'{"jsonrpc":"2.0","id":9,"method":"tools/call","params":{"name":"nix_versions","arguments":{}}}\n'
                )
                stdout, _ = p.communicate(timeout=60)
                assert p.returncode == 0
                assert not stdout or json.loads(stdout)["id"] == 9
                return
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
