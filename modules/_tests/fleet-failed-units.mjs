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
