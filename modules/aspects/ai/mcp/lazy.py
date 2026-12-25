"""Answer ordinary discovery without importing FastMCP. Hand off once, in place."""

import io
import json
import os
import sys


class ReplayInput(io.BytesIO):
    # The SDK rewraps sys.stdin.buffer. Only expose the triggering request
    # after its writer has confirmed the exact initialize reply.
    def __init__(self, prefix, line, output):
        super().__init__(prefix)
        self.line = io.BytesIO(line)
        self.output = output

    def read1(self, size=-1):
        data = super().read(size)
        if data:
            return data
        if self.output:
            # Bound only the SDK's local reply after imports. A changed
            # transport must not block the reader indefinitely.
            self.output.verified.result(timeout=30)
            self.output = None
        return self.line.read(size) or sys.__stdin__.buffer.read1(size)


class ReplayOutput(io.BufferedIOBase):
    def __init__(self, expected):
        from concurrent.futures import Future

        self.expected = expected
        self.pending = bytearray()
        self.verified = Future()

    def writable(self):
        return True

    def write(self, data):
        size = len(data)
        if not self.verified.done():
            self.pending.extend(data)
            if b"\n" not in self.pending:
                return size
            first, _, data = self.pending.partition(b"\n")
            try:
                if json.loads(first) != self.expected:
                    raise ValueError("mcp-nixos initialization changed during replay")
            except ValueError as error:
                self.verified.set_exception(error)
                raise
            self.verified.set_result(None)
        sys.__stdout__.buffer.write(data)
        sys.__stdout__.buffer.flush()
        return size


def unique_fields(pairs):
    fields = dict(pairs)
    if len(fields) != len(pairs):
        raise ValueError("duplicate JSON field")
    return fields


def handshake(params, probe):
    # Match only requests verified at build time. Client releases may change
    # their version string without changing the handshake.
    if probe and not isinstance(params.get("_meta"), dict):
        return None
    info = (
        params["_meta"].get("io.modelcontextprotocol/clientInfo")
        if probe
        else params.get("clientInfo")
    )
    if not isinstance(info, dict) or not isinstance(info.get("version"), str):
        return None
    info["version"] = "1"
    if params.get("capabilities") == {} and isinstance(info.get("name"), str):
        info["name"] = "client"
    # JSON distinguishes true from 1, unlike Python dict equality.
    return json.dumps(params, sort_keys=True, allow_nan=False)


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


def discover(snapshot, stdin, stdout):
    prefix = b""
    expected = None
    initialized = False
    probed = False
    fields = {"jsonrpc", "id", "method", "params"}
    # Bound the prefix retained for replay. Longer lines pass through in
    # full, including the unread suffix in the original stream.
    while line := stdin.readline(65536):
        try:
            # Leave escapes (including unpaired surrogates) and duplicate
            # keys to the SDK. The observed discovery frames need neither.
            if b"\\" in line:
                break
            msg = json.loads(line.decode(), object_pairs_hook=unique_fields)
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
        if method in ("server/discover", "initialize") and not prefix:
            probe = method == "server/discover"
            if probe and probed:
                break
            try:
                key = handshake(params, probe)
            except (ValueError, RecursionError):
                break
            reply = snapshot[method].get(key)
            if not reply:
                break
            if probe:
                probed = True
            else:
                prefix = line
                expected = dict(reply, id=msg["id"])
        elif initialized and isinstance(method, str) and simple_params(params):
            reply = snapshot["discovery"].get(method)
            if not reply:
                break
        else:
            break
        print(json.dumps(dict(reply, id=msg["id"])), file=stdout, flush=True)
    else:
        return

    return prefix, line, expected


def handoff(prefix, line, expected):
    # Replay only the handshake, never a tool. Suppress its already delivered
    # response, then let the unmodified server own both streams until EOF.
    output = ReplayOutput(expected) if expected else None
    sys.stdin = io.TextIOWrapper(ReplayInput(prefix, line, output))
    if output:
        sys.stdout = io.TextIOWrapper(output)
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
        pending = discover(json.load(f), sys.stdin.buffer, sys.stdout)
    if pending:
        handoff(*pending)
