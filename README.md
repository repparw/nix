# NixOS infrastructure

My NixOS homelab: five hosts, pull-based updates with rollback, and encrypted
offsite backups.

## Hosts

| Host      | Hardware           | Role                                                                                                 |
| --------- | ------------------ | ---------------------------------------------------------------------------------------------------- |
| `alpha`   | x86-64 workstation | Game streaming, backend services, and local workload backups.                                        |
| `pi`      | Raspberry Pi 5     | Home Assistant, LAN HTTPS ingress, service probes, and the free-games claimer.                       |
| `epsilon` | Arm VPS            | Public HTTPS ingress and services including Miniflux, Glance, Hermes, ArchiSteamFarm, and Paperless. |
| `mu`      | x86-64 OCI VM      | Spare host.                                                                                          |
| `iota`    | x86-64 OCI VM      | Spare host.                                                                                          |

## How it runs

- **Deployment:** GitHub Actions promotes validated `main` commits to `deploy`.
  Hosts pull that branch with `system.autoUpgrade`; the upgrade path supports
  rollback.
- **Services:** NixOS flakes and shared modules define the hosts. Home Manager
  configures user environments where enabled. Services run under systemd or in
  systemd-nspawn containers.
- **Ingress:** Public and LAN HTTPS take separate paths. Cloudflare Access
  protects selected public apps.
- **Operations:** Grafana Cloud tracks fleet health, Restic makes encrypted
  offsite backups, and `sops-nix` manages secrets.

## Where to look

- [Host inventory](modules/entities.nix) and [shared host defaults](modules/defaults.nix)
- [Service modules](modules/aspects/services/)
- [CI and promotion](.github/workflows/ci.yml) and [host upgrades](modules/aspects/auto-upgrade.nix)
- [Fleet operations](.agents/skills/fleet-operations/SKILL.md),
  [offsite recovery](docs/runbooks/host-recovery.md), and
  [host persistence](docs/runbooks/host-persistence.md)

## Local commands

```sh
nix flake show    # List flake outputs
nix flake check   # Run flake checks
nh os switch      # Manually activate the configuration on this host
```

See [AGENTS.md](AGENTS.md) for the source-of-truth and validation rules.

The configuration started from the `vic/den` template. Licensed under the
[MIT License](LICENSE).
