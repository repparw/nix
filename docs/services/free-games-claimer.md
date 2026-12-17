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

When a session expires or a captcha appears, VNC is disabled by default so
unattended daily runs do not expose a listener. Enable `FGC_ENABLE_VNC=1`
temporarily with a runtime systemd override (and `SHOW=1` if recovering GOG so
its browser is visible). Starting the service changes live state, so get
authorization first:

```sh
ssh -t pi sudo systemctl edit --runtime free-games-claimer.service
```

Add the temporary override:

```ini
[Service]
Environment=FGC_ENABLE_VNC=1
# Add Environment=SHOW=1 as well when recovering GOG.
```

Then forward loopback port 5900, start the service, read the per-run mode
`0600` password from `$FGC_STATE_DIR/vnc.passwd` (default
`/home/containers/config/free-games-claimer/vnc.passwd`), and connect in
separate terminals:

```sh
ssh -N -L 5900:127.0.0.1:5900 pi
ssh -t pi sudo systemctl start --no-block free-games-claimer.service
ssh -t pi sudo cat /home/containers/config/free-games-claimer/vnc.passwd
nix shell nixpkgs#tigervnc -c vncviewer localhost:5900
```

Complete authentication in Chromium while the service runs, entering the
per-run password when prompted. After recovery finishes, remove the temporary
runtime override so scheduled daily runs keep VNC disabled:

```sh
ssh -t pi sudo systemctl revert free-games-claimer.service
```

VNC is unavailable outside an opt-in recovery run, and `vnc.passwd` is removed
when the run exits. Do not expose its port publicly or embed login credentials
in the module.

To diagnose a failed run:

```sh
ssh pi journalctl -u free-games-claimer.service -n 100
ssh pi systemctl list-timers free-games-claimer.timer
```
