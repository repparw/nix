---
type: Runbook
title: Free games claimer login recovery
description: Recover the GOG session when unattended checkout cannot authenticate.
when: Read when GOG requires login or a captcha during a claim.
resource: modules/aspects/services/free-games-claimer.nix
tags: [services, games, authentication, recovery]
---

# Free games claimer login recovery

The [service module](../../modules/aspects/services/free-games-claimer.nix) runs
the [fleet fork](https://github.com/repparw/free-games-claimer/tree/fleet)
pinned in `flake.lock` for GOG only.

When GOG needs login or a captcha, get authorization before starting the
service (it can claim games and send Discord notifications). Set `SHOW=1` and
`FGC_ENABLE_VNC=1` in a temporary systemd override, then run these in separate
terminals:

```sh
ssh -N -L 5900:127.0.0.1:5900 pi
ssh -t pi sudo systemctl start --no-block free-games-claimer.service
nix shell nixpkgs#tigervnc -c vncviewer localhost:5900
```

Complete authentication in Chromium while the service runs, then remove the
temporary `SHOW=1` and `FGC_ENABLE_VNC=1` override. Keep VNC on loopback and
browser state outside the Nix store.

To diagnose a failed run:

```sh
ssh pi journalctl -u free-games-claimer.service -n 100
ssh pi systemctl list-timers free-games-claimer.timer
```
