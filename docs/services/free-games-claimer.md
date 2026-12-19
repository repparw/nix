---
type: Runbook
title: Free games claimer login recovery
description: Recover storefront sessions when unattended checkout cannot authenticate.
when: Read when the free-games claimer needs login, is challenged by a captcha, or loses its session.
resource: modules/aspects/services/free-games-claimer.nix
tags: [services, games, authentication, recovery]
---

# Free games claimer login recovery

The [service module](../../modules/aspects/services/free-games-claimer.nix) and
[package](../../modules/_packages/free-games-claimer.nix) own the store
selection, schedule, retries, browser mode, and logs. This page does not repeat
those details.

In live testing, Epic rejected headless Chromium with a Cloudflare challenge, so
it needs a temporary headed session. GOG can normally reuse a saved Chromium
profile in headless mode. Neither store requires storing account passwords in
Nix. Browser state persists outside the store and is included in the service's
backup scope.

VNC is disabled by default (`FGC_ENABLE_VNC=0`) so unattended daily runs do not
open a listener. When a session expires or a captcha appears, enable VNC
temporarily with a runtime drop-in (add `Environment=SHOW=1` for GOG so its
browser is visible), forward loopback port 5900 over SSH, and connect while the
service runs. Starting the service changes live state, so get authorization
first.

```sh
ssh -t pi sudo systemctl edit --runtime free-games-claimer.service
```

Add:

```ini
[Service]
Environment=FGC_ENABLE_VNC=1
# Environment=SHOW=1
```

Then run these in separate terminals:

```sh
ssh -N -L 5900:127.0.0.1:5900 pi
ssh -t pi sudo systemctl start --no-block free-games-claimer.service
nix shell nixpkgs#tigervnc -c vncviewer localhost:5900
```

Complete authentication in Chromium while the service runs, then remove the
runtime drop-in so scheduled runs keep VNC disabled:

```sh
ssh -t pi sudo rm -f /run/systemd/system/free-games-claimer.service.d/override.conf
ssh -t pi sudo systemctl daemon-reload
```

VNC is unavailable outside an opt-in recovery run. Do not expose its port
publicly or embed login credentials in the module.

To diagnose a failed run:

```sh
ssh pi journalctl -u free-games-claimer.service -n 100
ssh pi systemctl list-timers free-games-claimer.timer
```
