{ inputs, pkgs, ... }:
let
  epsilon = inputs.self.nixosConfigurations.epsilon.config;
  minifluxAddr = epsilon.containers.miniflux.localAddress;
  minifluxPort = epsilon.modules.services.definitions.miniflux.port;
  paperlessAddr = epsilon.containers.paperless.localAddress;
  paperlessPort = epsilon.modules.services.definitions.paperless.port;
  mockServer = pkgs.writeText "mock-http-listener.py" ''
    import http.server
    import socketserver
    import sys

    host = sys.argv[1]
    port = int(sys.argv[2])
    body = (sys.argv[3] + "\n").encode()


    class Handler(http.server.BaseHTTPRequestHandler):
        def do_GET(self):
            self.send_response(200)
            self.end_headers()
            self.wfile.write(body)

        def log_message(self, format, *args):
            pass


    socketserver.TCPServer.allow_reuse_address = True
    http.server.ThreadingHTTPServer((host, port), Handler).serve_forever()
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
    users.users.traefik = {
      inherit (epsilon.users.users.traefik) isSystemUser group;
    };
    users.groups.traefik = { };
    networking.interfaces.lo.ipv4.addresses = [
      {
        address = minifluxAddr;
        prefixLength = 32;
      }
      {
        address = paperlessAddr;
        prefixLength = 32;
      }
    ];
    networking.nftables = {
      inherit (epsilon.networking.nftables) enable preCheckRuleset;
      tables.edge-tunnel = epsilon.networking.nftables.tables.edge-tunnel;
    };
    systemd.services.mock-traefik-tunnel = {
      description = "Mock Traefik tunnel listener on 127.0.0.1:8443";
      wantedBy = [ "multi-user.target" ];
      serviceConfig = {
        DynamicUser = true;
        ExecStart = "${pkgs.python3}/bin/python3 ${mockServer} 127.0.0.1 8443 ok";
      };
    };
    systemd.services.mock-miniflux = {
      description = "Mock Miniflux backend listener";
      wantedBy = [ "multi-user.target" ];
      after = [ "network-online.target" ];
      wants = [ "network-online.target" ];
      serviceConfig = {
        DynamicUser = true;
        ExecStart = "${pkgs.python3}/bin/python3 ${mockServer} ${minifluxAddr} ${toString minifluxPort} miniflux-ok";
      };
    };
    systemd.services.mock-paperless = {
      description = "Mock Paperless backend listener";
      wantedBy = [ "multi-user.target" ];
      after = [ "network-online.target" ];
      wants = [ "network-online.target" ];
      serviceConfig = {
        DynamicUser = true;
        ExecStart = "${pkgs.python3}/bin/python3 ${mockServer} ${paperlessAddr} ${toString paperlessPort} paperless-ok";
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
    epsilon.wait_for_unit("mock-miniflux.service")
    epsilon.wait_for_unit("mock-paperless.service")
    epsilon.wait_until_succeeds("ss -tlnH 'sport = :8443' | grep -q 127.0.0.1:8443")
    epsilon.wait_until_succeeds("ss -tlnH 'sport = :${toString minifluxPort}' | grep -q ${minifluxAddr}:${toString minifluxPort}")
    epsilon.wait_until_succeeds("ss -tlnH 'sport = :${toString paperlessPort}' | grep -q ${paperlessAddr}:${toString paperlessPort}")

    # Traefik tunnel listener: unrelated local processes (and traefik itself) are rejected.
    epsilon.fail(
        "setpriv --reuid=nobody --regid=nogroup --clear-groups "
        "curl -fsS --max-time 5 http://127.0.0.1:8443/"
    )
    epsilon.fail("curl -fsS --max-time 5 http://127.0.0.1:8443/")
    epsilon.fail(
        "setpriv --reuid=traefik --regid=traefik --clear-groups "
        "curl -fsS --max-time 5 http://127.0.0.1:8443/"
    )

    # Legitimate cloudflared connector traffic is allowed.
    out = epsilon.succeed(
        "setpriv --reuid=cloudflared --regid=cloudflared --clear-groups "
        "curl -fsS --max-time 5 http://127.0.0.1:8443/"
    )
    assert out.strip() == "ok", f"unexpected tunnel response: {out!r}"

    # Identity-trusting backends: unrelated local processes (and cloudflared) are rejected,
    # while Traefik's service identity is allowed.
    for url, expected in [
        ("http://${minifluxAddr}:${toString minifluxPort}/", "miniflux-ok"),
        ("http://${paperlessAddr}:${toString paperlessPort}/", "paperless-ok"),
    ]:
        epsilon.fail(
            f"setpriv --reuid=nobody --regid=nogroup --clear-groups "
            f"curl -fsS --max-time 5 {url}"
        )
        epsilon.fail(f"curl -fsS --max-time 5 {url}")
        epsilon.fail(
            f"setpriv --reuid=cloudflared --regid=cloudflared --clear-groups "
            f"curl -fsS --max-time 5 {url}"
        )
        out = epsilon.succeed(
            f"setpriv --reuid=traefik --regid=traefik --clear-groups "
            f"curl -fsS --max-time 5 {url}"
        )
        assert out.strip() == expected, f"unexpected response from {url}: {out!r}"
  '';
}
