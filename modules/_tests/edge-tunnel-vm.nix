{ inputs, pkgs, ... }:
let
  epsilon = inputs.self.nixosConfigurations.epsilon.config;
  mockServer = pkgs.writeText "mock-traefik-tunnel.py" ''
    import http.server
    import socketserver


    class Handler(http.server.BaseHTTPRequestHandler):
        def do_GET(self):
            self.send_response(200)
            self.end_headers()
            self.wfile.write(b"ok\n")

        def log_message(self, format, *args):
            pass


    socketserver.TCPServer.allow_reuse_address = True
    http.server.ThreadingHTTPServer(("127.0.0.1", 8443), Handler).serve_forever()
  '';
in
pkgs.testers.runNixOSTest {
  name = "edge-tunnel-listener-isolation";
  nodes.epsilon = {
    users.users.cloudflared = {
      inherit (epsilon.users.users.cloudflared) isSystemUser uid group;
    };
    users.groups.cloudflared = {
      inherit (epsilon.users.groups.cloudflared) gid;
    };
    networking.nftables = {
      inherit (epsilon.networking.nftables) enable;
      tables.edge-tunnel = epsilon.networking.nftables.tables.edge-tunnel;
    };
    systemd.services.mock-traefik-tunnel = {
      description = "Mock Traefik tunnel listener on 127.0.0.1:8443";
      wantedBy = [ "multi-user.target" ];
      serviceConfig = {
        DynamicUser = true;
        ExecStart = "${pkgs.python3}/bin/python3 ${mockServer}";
      };
    };
    environment.systemPackages = [
      pkgs.curl
      pkgs.util-linux
    ];
    system.stateVersion = "26.05";
  };
  testScript = ''
    start_all()
    epsilon.wait_for_unit("nftables.service")
    epsilon.wait_for_unit("mock-traefik-tunnel.service")
    epsilon.wait_until_succeeds("ss -tlnH 'sport = :8443' | grep -q 127.0.0.1:8443")

    # An unrelated local process is rejected by nftables (TCP RST).
    epsilon.fail(
        "setpriv --reuid=nobody --regid=nogroup --clear-groups "
        "curl -fsS --max-time 5 http://127.0.0.1:8443/"
    )
    epsilon.fail("curl -fsS --max-time 5 http://127.0.0.1:8443/")

    # Legitimate cloudflared connector traffic is allowed.
    out = epsilon.succeed(
        "setpriv --reuid=cloudflared --regid=cloudflared --clear-groups "
        "curl -fsS --max-time 5 http://127.0.0.1:8443/"
    )
    assert out.strip() == "ok", f"unexpected response: {out!r}"
  '';
}
