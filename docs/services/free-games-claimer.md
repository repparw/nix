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
unattended daily runs do not expose a listener. Run a one-shot recovery
invocation with a named runtime drop-in
(`/run/systemd/system/free-games-claimer.service.d/vnc-recovery.conf`) that
sets `FGC_ENABLE_VNC=1` (and `SHOW=1` if recovering GOG so its browser is
visible) and automatically removes only that drop-in when the run exits.
Starting the service changes live state, so get authorization first.

Forward loopback port 5900 in one terminal, open a root shell on `pi` in a
second terminal and run the one-shot recovery subshell block there, and read the
per-run mode `0600` password as `fgc` from `$FGC_STATE_DIR/vnc.passwd` (default
`/home/containers/config/free-games-claimer/vnc.passwd`) and connect in a third:

```sh
# Terminal 1: forward loopback VNC port
ssh -N -L 5900:127.0.0.1:5900 pi

# Terminal 2: open a root shell on pi, then paste the subshell block below
# (cleans up only vnc-recovery.conf on exit; add `Environment=SHOW=1\n` for GOG)
ssh -t pi sudo -i
(
  set -euo pipefail
  dropin=/run/systemd/system/free-games-claimer.service.d/vnc-recovery.conf
  cleanup() {
    rm -f "$dropin"
    rmdir --ignore-fail-on-non-empty /run/systemd/system/free-games-claimer.service.d 2>/dev/null || true
    systemctl daemon-reload
  }
  trap cleanup EXIT
  trap 'exit 1' INT TERM HUP
  install -d /run/systemd/system/free-games-claimer.service.d
  printf '[Service]\nEnvironment=FGC_ENABLE_VNC=1\n' > "$dropin"
  systemctl daemon-reload
  systemctl start free-games-claimer.service
)

# Terminal 3: read the per-run password as fgc and connect
ssh -t pi sudo -u fgc cat -- /home/containers/config/free-games-claimer/vnc.passwd
nix shell nixpkgs#tigervnc -c vncviewer localhost:5900
```

Complete authentication in Chromium while the service runs, entering the
per-run password when prompted. When the run finishes (or is interrupted), the
trap removes only `vnc-recovery.conf` and reloads systemd so scheduled daily
runs keep VNC disabled without disturbing any other overrides. If the recovery
shell was killed abruptly before cleanup ran, remove only the named drop-in
directly (avoid `systemctl revert`, which removes unrelated overrides):

```sh
ssh -t pi sudo rm -f /run/systemd/system/free-games-claimer.service.d/vnc-recovery.conf
ssh -t pi sudo systemctl daemon-reload
```

VNC is unavailable outside an opt-in recovery run, and `vnc.passwd` is removed
when the run exits. Do not expose its port publicly or embed login credentials
in the module.

To diagnose a failed run:

```sh
ssh pi journalctl -u free-games-claimer.service -n 100
ssh pi systemctl list-timers free-games-claimer.timer
```
