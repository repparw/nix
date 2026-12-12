#!/usr/bin/env python3
"""HTTP CONNECT proxy restricted to Reddit hosts, for Epsilon Glance.

Reddit blocks unauthenticated API access from Epsilon's datacenter IP,
so Glance's native reddit widgets route through this proxy on Pi
(residential egress). The proxy only tunnels CONNECT requests to
Reddit hosts on port 443 and binds to Pi's Tailscale address, so it
is reachable from the tailnet only and cannot be used as a general
open proxy.
"""

import argparse
import select
import socket
import socketserver
import sys

ALLOWED_TARGETS = frozenset({
    ("www.reddit.com", 443),
    ("oauth.reddit.com", 443),
})


def parse_connect_request(line):
    """Return (host, port) for a CONNECT request line, or None."""
    parts = line.split()
    if len(parts) < 2 or parts[0] != "CONNECT":
        return None
    host, sep, port = parts[1].rpartition(":")
    if not sep:
        return None
    try:
        return host, int(port)
    except ValueError:
        return None


def is_allowed(host, port):
    return (host, port) in ALLOWED_TARGETS


def relay(client, upstream):
    for sock in (client, upstream):
        sock.setblocking(False)
    try:
        while True:
            readable, _, _ = select.select([client, upstream], [], [], 60)
            if not readable:
                return
            for sock in readable:
                try:
                    data = sock.recv(65536)
                except OSError:
                    return
                if not data:
                    return
                (upstream if sock is client else client).sendall(data)
    except OSError:
        return


class RedditConnectHandler(socketserver.BaseRequestHandler):
    def handle(self):
        self.request.settimeout(30)
        try:
            raw = self.request.recv(65536)
        except OSError:
            return
        if not raw:
            return

        line = raw.split(b"\r\n", 1)[0].decode("latin1")
        target = parse_connect_request(line)
        if target is None:
            self.request.sendall(b"HTTP/1.1 405 Method Not Allowed\r\n\r\n")
            return

        host, port = target
        if not is_allowed(host, port):
            self.request.sendall(b"HTTP/1.1 403 Forbidden\r\n\r\n")
            return

        try:
            upstream = socket.create_connection((host, port), timeout=15)
        except OSError:
            self.request.sendall(b"HTTP/1.1 502 Bad Gateway\r\n\r\n")
            return

        with upstream:
            self.request.sendall(b"HTTP/1.1 200 Connection Established\r\n\r\n")
            relay(self.request, upstream)


class ThreadingProxyServer(socketserver.ThreadingTCPServer):
    daemon_threads = True
    allow_reuse_address = True


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--bind", required=True, help="address to bind (Pi Tailscale IP)")
    parser.add_argument("--port", type=int, default=3128)
    args = parser.parse_args(argv)

    with ThreadingProxyServer((args.bind, args.port), RedditConnectHandler) as server:
        print(f"reddit-connect-proxy listening on {args.bind}:{args.port}", flush=True)
        server.serve_forever()


if __name__ == "__main__":
    sys.exit(main())
