"""Answer ordinary discovery without importing FastMCP. Hand off once, in place."""

import io
import json
import os
import sys


class ReplayInput(io.BytesIO):
    # The SDK wraps sys.stdin.buffer in its own UTF-8 TextIOWrapper. Keep
    # reading from the original buffer, including any bytes read ahead.
    def read1(self, size=-1):
        return super().read(size) or sys.__stdin__.buffer.read1(size)


class ReplayOutput(io.BufferedIOBase):
    def __init__(self, expected):
        self.expected = expected
        self.pending = bytearray()

    def writable(self):
        return True

    def write(self, data):
        size = len(data)
        if self.expected is not None:
            self.pending.extend(data)
            if b"\n" not in self.pending:
                return size
            first, _, data = self.pending.partition(b"\n")
            if json.loads(first) != self.expected:
                raise RuntimeError("mcp-nixos initialization changed during replay")
            self.expected = None
        sys.__stdout__.buffer.write(data)
        sys.__stdout__.buffer.flush()
        return size


def ordinary_client(params):
    info = params.get("clientInfo")
    elicitation = {"elicitation": {"form": {}, "url": {}}}
    # Codex threads advertise extra capabilities absent from its status query.
    thread = {
        **elicitation,
        "experimental": {"codex/auth-change": {}},
        "extensions": {"codex/connection-lease": {}},
    }
    return (
        params.keys() == {"protocolVersion", "capabilities", "clientInfo"}
        and isinstance(params["protocolVersion"], str)
        and isinstance(info, dict)
        and {"name", "version"} <= info.keys() <= {"name", "version", "title"}
        and all(isinstance(v, str) for v in info.values())
        and params["capabilities"]
        in ({}, elicitation, thread, {**elicitation, "roots": {"listChanged": True}})
    )


def simple_params(params):
    if not params:
        return True
    meta = params.get("_meta")
    return (
        params.keys() == {"_meta"}
        and isinstance(meta, dict)
        and meta.keys() == {"progressToken"}
        and type(meta["progressToken"]) in (int, str)
    )


def discover(snapshot):
    prefix = b""
    expected = None
    initialized = False
    fields = {"jsonrpc", "id", "method", "params"}
    # Bound the prefix retained for replay. Longer lines pass through in
    # full, including the unread suffix in the original stream.
    while line := sys.stdin.buffer.readline(65536):
        try:
            msg = json.loads(line.decode())
        except (ValueError, RecursionError):
            break
        if (
            not line.endswith(b"\n")
            or not isinstance(msg, dict)
            or msg.get("jsonrpc") != "2.0"
        ):
            break
        method = msg.get("method")
        params = msg.get("params", {})
        if not isinstance(params, dict) or msg.keys() - fields:
            break

        if method == "notifications/initialized":
            if not expected or initialized or "id" in msg or params:
                break
            initialized = True
            prefix += line
            continue
        if type(msg.get("id")) not in (int, str):
            break
        if method == "server/discover" and not prefix and params.keys() <= {"_meta"}:
            reply = snapshot["probe"]
        elif method == "initialize" and not prefix and ordinary_client(params):
            reply = snapshot["initialize"].get(params["protocolVersion"])
            if not reply:
                break
            prefix = line
            expected = dict(reply, id=msg["id"])
        elif initialized and isinstance(method, str) and simple_params(params):
            reply = snapshot["discovery"].get(method)
            if not reply:
                break
        else:
            break
        print(json.dumps(dict(reply, id=msg["id"])), flush=True)
    else:
        return

    # Replay only the handshake, never a tool. Suppress its already delivered
    # response, then let the unmodified server own both streams until EOF.
    sys.stdin = io.TextIOWrapper(ReplayInput(prefix + line))
    if expected:
        sys.stdout = io.TextIOWrapper(ReplayOutput(expected))
    from mcp_nixos.server import main

    main()


if __name__ == "__main__":
    _, command, snapshot, *args = sys.argv
    paths = os.environ.pop("MCP_SERVER_PATH")
    if args or any(
        key != "FASTMCP_CHECK_FOR_UPDATES"
        and key.startswith(("FASTMCP_", "MCP_NIXOS_"))
        for key in os.environ
    ):
        os.execv(command, [command, *args])
    sys.path.extend(paths.split(os.pathsep))
    sys.argv = [command]
    with open(snapshot) as f:
        discover(json.load(f))
