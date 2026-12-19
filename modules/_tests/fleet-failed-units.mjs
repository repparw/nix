import { test } from 'node:test';
import assert from 'node:assert/strict';
import { mkdtempSync, mkdirSync, writeFileSync, readFileSync, existsSync, rmSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { spawnSync } from 'node:child_process';

const source = process.env.FLEET_UNIT_SOURCE;
function fixture() {
  const root = mkdtempSync(join(tmpdir(), 'fleet-units-'));
  const bin = join(root, 'bin');
  const evidence = join(root, 'evidence');
  mkdirSync(bin); mkdirSync(evidence);
  const env = { ...process.env, PATH: `${bin}:${process.env.PATH}`,
    FLEET_UNIT_STATE_DIRECTORY: evidence, MOCK_ROOT: root };
  function mock(name, body) { writeFileSync(join(bin, name), `#!${process.env.TEST_BASH || '/usr/bin/env bash'}\nset -euo pipefail\n${body}\n`, { mode: 0o755 }); }
  mock('systemctl', `case "$1" in
    list-units) [ ! -f "$MOCK_ROOT/list-error" ]; cat "$MOCK_ROOT/live";;
    *) exit 2;; esac`);
  writeFileSync(join(root, 'live'), '');
  function run(script, args = [], extra = {}) {
    return spawnSync('bash', ['-euo', 'pipefail', script, ...args], { env: { ...env, ...extra }, encoding: 'utf8' });
  }
  return { root, evidence, run, set: (name, text) => writeFileSync(join(root, name), text), cleanup: () => rmSync(root, { recursive: true, force: true }) };
}

test('snapshot reads live failed units only and record persists only backup success timestamps', () => {
  const f = fixture(); try {
    let r = f.run(join(source, 'record.sh'), ['backup.service'], { SERVICE_RESULT: 'exit-code' });
    assert.equal(r.status, 0, r.stderr);
    assert.equal(existsSync(join(f.evidence, 'backup.service')), false);
    // Stale failure marker files on disk are ignored by snapshot.sh.
    writeFileSync(join(f.evidence, 'retired.service'), '2026-01-01T00:00:00Z exit-code\n');
    r = f.run(join(source, 'snapshot.sh')); assert.equal(r.status, 0, r.stderr); assert.equal(r.stdout, '');
    f.set('live', 'z.service loaded failed failed description\na.service loaded failed failed description\n');
    r = f.run(join(source, 'snapshot.sh')); assert.equal(r.status, 0, r.stderr); assert.equal(r.stdout, 'a.service\nz.service\n');
    f.set('live', '');
    r = f.run(join(source, 'record.sh'), ['backup.service'], { SERVICE_RESULT: 'success' }); assert.equal(r.status, 0, r.stderr);
    const success = Number(readFileSync(join(f.evidence, '.success', 'backup.service'), 'utf8'));
    assert.ok(success > 0 && success <= Math.floor(Date.now() / 1000));
    r = f.run(join(source, 'record.sh'), ['backup.service'], { SERVICE_RESULT: 'exit-code' }); assert.equal(r.status, 0, r.stderr);
    assert.equal(existsSync(join(f.evidence, 'backup.service')), false);
    assert.equal(Number(readFileSync(join(f.evidence, '.success', 'backup.service'), 'utf8')), success);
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
    // Seed legacy top-level markers on disk and recorded .success timestamps for tracked, template-instance, and retired units.
    writeFileSync(join(f.evidence, 'restic-backups-offsite.service'), '2026-01-01T00:00:00Z exit-code\n');
    writeFileSync(join(f.evidence, 'fleet-deploy-run.service'), '2026-01-01T00:00:00Z exit-code\n');
    writeFileSync(join(f.evidence, 'btrfs-scrub@-.service'), '2026-01-01T00:00:00Z exit-code\n');
    assert.equal(f.run(join(source, 'record.sh'), ['retired-success.service'], { SERVICE_RESULT: 'success' }).status, 0);
    assert.equal(f.run(join(source, 'record.sh'), ['btrfs-scrub@mnt-hdd.service'], { SERVICE_RESULT: 'success' }).status, 0);
    assert.equal(f.run(join(source, 'record.sh'), ['restic-backups-offsite.service'], { SERVICE_RESULT: 'success' }).status, 0);
    // Simulate in-flight temporary dotfiles and filenames with glob characters or spaces.
    writeFileSync(join(f.evidence, '.result.inflight'), 'pending\n');
    writeFileSync(join(f.evidence, '.success', '.result.inflight'), '123\n');
    writeFileSync(join(f.evidence, 'weird * unit?.service'), 'stale\n');

    const r = f.run(join(source, 'prune.sh'), ['restic-backups-offsite.service', 'btrfs-scrub@.service']);
    assert.equal(r.status, 0, r.stderr);

    // Untracked units are pruned from both state and .success directories.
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
