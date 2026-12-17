import { test } from 'node:test';
import assert from 'node:assert/strict';
import { mkdtempSync, mkdirSync, writeFileSync, readFileSync, existsSync, rmSync, statSync, utimesSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { spawnSync } from 'node:child_process';

const probe = process.env.FLEET_HEALTH_PROBE;
const source = process.env.FLEET_UNIT_SOURCE;
function fixture() {
  const root = mkdtempSync(join(tmpdir(), 'fleet-units-'));
  const probeBody = join(root, 'probe.sh');
  writeFileSync(probeBody, readFileSync(probe, 'utf8').replace(/^export PATH=.*\n/m, ''));
  const bin = join(root, 'bin');
  const state = join(root, 'state');
  const evidence = join(root, 'evidence');
  mkdirSync(bin); mkdirSync(state); mkdirSync(evidence);
  const env = { ...process.env, PATH: `${bin}:${process.env.PATH}`, HOSTNAME: 'pi', STATE_DIRECTORY: state,
    FLEET_UNIT_STATE_DIRECTORY: evidence, MOCK_ROOT: root };
  function mock(name, body) { writeFileSync(join(bin, name), `#!${process.env.TEST_BASH || '/usr/bin/env bash'}\nset -euo pipefail\n${body}\n`, { mode: 0o755 }); }
  mock('systemctl', `case "$1" in
    is-active) printf '%s\\n' "$*" >> "$MOCK_ROOT/units-checked"; [ ! -f "$MOCK_ROOT/unit-inactive" ];;
    is-failed) echo inactive; exit 0;;
    list-units) [ ! -f "$MOCK_ROOT/list-error" ]; cat "$MOCK_ROOT/live";;
    *) exit 2;; esac`);
  mock('curl', `printf '%s\\n' "$*" >> "$MOCK_ROOT/curl-requests"
    if [[ " $* " == *"http://127.0.0.1:18129/"* ]]; then
      if [[ " $* " == *" -H Host: market.repparw.com "* ]]; then
        printf '%s' "$(cat "$MOCK_ROOT/backend-status" 2>/dev/null || echo 200)"
      else
        printf '400'
      fi
    elif [[ " $* " == *"https://home.repparw.com/"* ]]; then
      printf '%s' "$(cat "$MOCK_ROOT/home-status" 2>/dev/null || echo 200)"
    else
      printf '%s' "$(cat "$MOCK_ROOT/http-status" 2>/dev/null || echo 200)"
    fi`);
  mock('fleet-unit-snapshot', '[ ! -f "$MOCK_ROOT/pi-error" ]; cat "$MOCK_ROOT/pi"');
  mock('nixos-container', 'echo 192.0.2.7');
  mock('ssh', `printf '%s\\n' "$*" >> "$MOCK_ROOT/ssh-requests"
    for arg in "$@"; do case "$arg" in root@*) target="$arg";; esac; done
    case "$target" in root@100.80.210.20) host=alpha;; *) host=epsilon;; esac
    if [[ " $* " == *" bash -s -- "* ]]; then
      [ ! -f "$MOCK_ROOT/backend-error" ]
      printf '%s\\n' "$*" >> "$MOCK_ROOT/backend-probes"
      while [[ "$1" != bash ]]; do shift; done
      exec "$@"
    fi
    [ ! -f "$MOCK_ROOT/$host-error" ]; cat "$MOCK_ROOT/$host"`);
  mock('discord-notify', `printf '%s|%s\n' "$1" "$2" >> "$MOCK_ROOT/messages"
    [ ! -f "$MOCK_ROOT/$1-error" ]
    if [ "$1" = post ]; then echo "id-$(wc -l < "$MOCK_ROOT/messages")"; fi`);
  for (const host of ['pi', 'alpha', 'epsilon', 'live']) writeFileSync(join(root, host), '');
  function run(script, args = [], extra = {}) {
    return spawnSync('bash', ['-euo', 'pipefail', script, ...args], { env: { ...env, ...extra }, encoding: 'utf8' });
  }
  function sweep(args = []) { return run(probeBody, args); }
  function messages() { return existsSync(join(root, 'messages')) ? readFileSync(join(root, 'messages'), 'utf8') : ''; }
  return { root, state, evidence, mock, run, sweep, messages, set: (name, text) => writeFileSync(join(root, name), text), cleanup: () => rmSync(root, { recursive: true, force: true }) };
}

test('read-only probe reports local and remote retained failures without notifying', () => {
  const f = fixture(); try {
    f.set('pi', 'local.service\n'); f.set('alpha', 'backup.service\n');
    const r = f.sweep(); assert.notEqual(r.status, 0);
    assert.match(r.stderr, /local.service/); assert.match(r.stderr, /backup.service/);
    assert.equal(f.messages(), ''); assert.equal(existsSync(join(f.state, '.failed-units')), false);
  } finally { f.cleanup(); }
});

test('snapshot failure is visible and local mode avoids remote snapshots', () => {
  const f = fixture(); try {
    f.set('alpha-error', '');
    assert.notEqual(f.sweep().status, 0);
    assert.equal(f.sweep(['--local']).status, 0);
    f.set('pi-error', ''); assert.notEqual(f.sweep(['--local']).status, 0);
    assert.equal(f.messages(), '');
  } finally { f.cleanup(); }
});


test('failed-unit snapshots and private backends use service addresses', () => {
  const f = fixture(); try {
    const r = f.sweep();
    assert.equal(r.status, 0, r.stderr);
    const ssh = readFileSync(join(f.root, 'ssh-requests'), 'utf8');
    assert.match(ssh, /root@100\.80\.210\.20 fleet-unit-snapshot/);
    assert.match(ssh, /root@100\.98\.41\.63 fleet-unit-snapshot/);
    assert.match(ssh, /root@100\.98\.41\.63 bash -s -- market-desk 18129 market\.repparw\.com/);
  } finally { f.cleanup(); }
});

test('strict health checks retain container and proxy systemd readiness', () => {
  const f = fixture(); try {
    const r = f.sweep(['--strict', '--local']);
    assert.equal(r.status, 0, r.stderr);
    const units = readFileSync(join(f.root, 'units-checked'), 'utf8');
    assert.match(units, /is-active --quiet container@homeassistant/);
    assert.match(units, /is-active --quiet traefik/);
  } finally { f.cleanup(); }
});

test('strict deployment readiness remains independent of alert state and remote units', () => {
  const f = fixture(); try {
    f.set('alpha-error', ''); f.set('pi', 'unrelated-job.service\n');
    assert.equal(f.sweep(['--strict', '--local']).status, 0);
    f.set('unit-inactive', ''); assert.notEqual(f.sweep(['--strict', '--local']).status, 0);
    assert.equal(f.messages(), '');
  } finally { f.cleanup(); }
});

test('required HTTP health response still gates strict readiness', () => {
  const f = fixture(); try {
    f.set('http-status', '503');
    assert.notEqual(f.sweep(['--strict']).status, 0);
    assert.equal(f.messages(), '');
  } finally { f.cleanup(); }
});

test('home HTTPS probe uses public DNS, rejects HTTP errors, and skips --local', () => {
  const f = fixture(); try {
    f.set('home-status', '503');
    const local = f.sweep(['--strict', '--local']);
    assert.equal(local.status, 0, local.stderr);
    const localCalls = readFileSync(join(f.root, 'curl-requests'), 'utf8');
    assert.doesNotMatch(localCalls, /https:\/\/home\.repparw\.com\//);
    const remote = f.sweep(['--strict']);
    assert.notEqual(remote.status, 0);
    assert.match(remote.stderr, /home: got 503 want 200/);
    const allCalls = readFileSync(join(f.root, 'curl-requests'), 'utf8');
    assert.match(allCalls, /https:\/\/home\.repparw\.com\//);
    assert.doesNotMatch(allCalls, /--resolve home\.repparw\.com:443/);
  } finally { f.cleanup(); }
});

test('private backend checks run on the owning host and reject backend errors', () => {
  const f = fixture(); try {
    const r = f.sweep(['--strict']); assert.equal(r.status, 0, r.stderr);
    assert.match(readFileSync(join(f.root, 'backend-probes'), 'utf8'), /root@100\.98\.41\.63 bash -s -- market-desk 18129 market\.repparw\.com/);
    f.set('backend-status', '503');
    const failed = f.sweep(['--strict']); assert.notEqual(failed.status, 0);
    assert.match(failed.stderr, /market-desk: backend returned 503/);
    f.set('backend-error', '');
    assert.notEqual(f.sweep(['--strict']).status, 0);
    assert.equal(f.sweep(['--strict', '--local']).status, 0);
    assert.equal(f.messages(), '');
  } finally { f.cleanup(); }
});

test('failed job survives cleared systemd state and clears only after successful rerun', () => {
  const f = fixture(); try {
    let r = f.run(join(source, 'record.sh'), ['backup.service'], { SERVICE_RESULT: 'exit-code' });
    assert.equal(r.status, 0, r.stderr);
    r = f.run(join(source, 'snapshot.sh')); assert.equal(r.status, 0, r.stderr); assert.equal(r.stdout, 'backup.service\n');
    f.set('live', 'other.service loaded failed failed description\n');
    r = f.run(join(source, 'snapshot.sh')); assert.equal(r.stdout, 'backup.service\nother.service\n');
    f.set('live', '');
    r = f.run(join(source, 'record.sh'), ['backup.service'], { SERVICE_RESULT: 'success' }); assert.equal(r.status, 0, r.stderr);
    const success = Number(readFileSync(join(f.evidence, '.success', 'backup.service'), 'utf8'));
    assert.ok(success > 0 && success <= Math.floor(Date.now() / 1000));
    r = f.run(join(source, 'record.sh'), ['backup.service'], { SERVICE_RESULT: 'exit-code' }); assert.equal(r.status, 0, r.stderr);
    assert.equal(Number(readFileSync(join(f.evidence, '.success', 'backup.service'), 'utf8')), success);
    r = f.run(join(source, 'record.sh'), ['backup.service'], { SERVICE_RESULT: 'success' }); assert.equal(r.status, 0, r.stderr);
    r = f.run(join(source, 'snapshot.sh')); assert.equal(r.status, 0, r.stderr); assert.equal(r.stdout, '');
  } finally { f.cleanup(); }
});

test('snapshot command failure is distinguishable from an empty healthy snapshot', () => {
  const f = fixture(); try {
    f.set('list-error', ''); const r = f.run(join(source, 'snapshot.sh')); assert.notEqual(r.status, 0);
  } finally { f.cleanup(); }
});

test('activation prune removes untracked unit markers while retaining tracked units and template instances', () => {
  const f = fixture(); try {
    // Record failures and successes for tracked, template-instance, and retired units.
    assert.equal(f.run(join(source, 'record.sh'), ['restic-backups-offsite.service'], { SERVICE_RESULT: 'exit-code' }).status, 0);
    assert.equal(f.run(join(source, 'record.sh'), ['fleet-deploy-run.service'], { SERVICE_RESULT: 'exit-code' }).status, 0);
    assert.equal(f.run(join(source, 'record.sh'), ['btrfs-scrub@-.service'], { SERVICE_RESULT: 'exit-code' }).status, 0);
    assert.equal(f.run(join(source, 'record.sh'), ['retired-success.service'], { SERVICE_RESULT: 'success' }).status, 0);
    assert.equal(f.run(join(source, 'record.sh'), ['btrfs-scrub@mnt-hdd.service'], { SERVICE_RESULT: 'success' }).status, 0);
    assert.equal(f.run(join(source, 'record.sh'), ['restic-backups-offsite.service'], { SERVICE_RESULT: 'success' }).status, 0);
    assert.equal(f.run(join(source, 'record.sh'), ['restic-backups-offsite.service'], { SERVICE_RESULT: 'exit-code' }).status, 0);
    // Simulate in-flight temporary dotfiles and filenames with glob characters or spaces.
    writeFileSync(join(f.evidence, '.result.inflight'), 'pending\n');
    writeFileSync(join(f.evidence, '.success', '.result.inflight'), '123\n');
    writeFileSync(join(f.evidence, 'weird * unit?.service'), 'stale\n');

    const r = f.run(join(source, 'prune.sh'), ['restic-backups-offsite.service', 'btrfs-scrub@.service']);
    assert.equal(r.status, 0, r.stderr);

    // Untracked units are pruned from both failure and .success directories.
    assert.equal(existsSync(join(f.evidence, 'fleet-deploy-run.service')), false);
    assert.equal(existsSync(join(f.evidence, 'weird * unit?.service')), false);
    assert.equal(existsSync(join(f.evidence, '.success', 'retired-success.service')), false);

    // Tracked units, template instances, and dotfiles survive pruning.
    assert.equal(existsSync(join(f.evidence, 'restic-backups-offsite.service')), true);
    assert.equal(existsSync(join(f.evidence, 'btrfs-scrub@-.service')), true);
    assert.equal(existsSync(join(f.evidence, '.success', 'restic-backups-offsite.service')), true);
    assert.equal(existsSync(join(f.evidence, '.success', 'btrfs-scrub@mnt-hdd.service')), true);
    assert.equal(existsSync(join(f.evidence, '.result.inflight')), true);
    assert.equal(existsSync(join(f.evidence, '.success', '.result.inflight')), true);

    // Snapshot reflects only the surviving tracked failures.
    const snap = f.run(join(source, 'snapshot.sh'));
    assert.equal(snap.status, 0, snap.stderr);
    assert.equal(snap.stdout, 'btrfs-scrub@-.service\nrestic-backups-offsite.service\n');
  } finally { f.cleanup(); }
});

test('activation prune exits cleanly when state directory does not exist yet', () => {
  const f = fixture(); try {
    const missingDir = join(f.root, 'nonexistent-state');
    const r = f.run(join(source, 'prune.sh'), ['restic-backups-offsite.service'], {
      FLEET_UNIT_STATE_DIRECTORY: missingDir,
    });
    assert.equal(r.status, 0, r.stderr);
    assert.equal(existsSync(missingDir), false);
  } finally { f.cleanup(); }
});
