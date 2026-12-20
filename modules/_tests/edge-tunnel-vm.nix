{ inputs, pkgs, ... }:
let
  epsilon = inputs.self.nixosConfigurations.epsilon.config;
  connector = epsilon.systemd.services.cloudflared-tunnel-epsilon-edge-remote.serviceConfig;
  listener = epsilon.services.traefik.staticConfigOptions.entryPoints.tunnel.address;
in
pkgs.testers.runNixOSTest {
  name = "edge-tunnel-listener-isolation";
  nodes.epsilon = {
    users.users.cloudflared = {
      inherit (epsilon.users.users.cloudflared) isSystemUser group;
    };
    users.groups.cloudflared = { };
    networking.nftables = {
      inherit (epsilon.networking.nftables) enable preCheckRuleset;
      tables.edge-tunnel = epsilon.networking.nftables.tables.edge-tunnel;
    };
    systemd.services.connector-probe.serviceConfig = {
      inherit (connector) User DynamicUser;
      Type = "oneshot";
      ExecStart = "${pkgs.curl}/bin/curl -fsS --max-time 5 http://${listener}/";
    };
  };

  testScript = ''
    epsilon.wait_for_unit("nftables.service")
    host, port = "${listener}".split(":")
    epsilon.succeed(f"systemd-run ${pkgs.python3}/bin/python3 -m http.server {port} --bind {host} --directory /var/empty")
    epsilon.wait_until_succeeds(f"ss -tlnH 'sport = :{port}' | grep -Fq {host}:{port}")
    epsilon.succeed("systemctl start connector-probe.service")
    status, output = epsilon.execute(
        "${pkgs.util-linux}/bin/setpriv --reuid=nobody --regid=nogroup --clear-groups "
        "${pkgs.curl}/bin/curl -fsS --max-time 5 http://${listener}/"
    )
    assert status == 7, f"expected connection failure, got {status}: {output}"
  '';
}
