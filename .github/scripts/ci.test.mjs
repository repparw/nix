import assert from 'node:assert/strict';
import { mkdtempSync, readFileSync, writeFileSync, mkdirSync, rmSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join, resolve } from 'node:path';
import { spawnSync } from 'node:child_process';
import test from 'node:test';
import { classifyChanges } from './ci-impact.mjs';
import { extraBuildsForEvent, parseExtraBuilds } from './extra-builds.mjs';

const root = resolve(import.meta.dirname, '../..');
const gateScript = join(root, '.github/scripts/ci-gate.sh');

test('the aggregate respects only classifier-authorized skips', () => {
  const runGate = (overrides = {}) => spawnSync('bash', [gateScript], {
    env: {
      ...process.env,
      CHANGES_RESULT: 'success',
      CHECKS_RESULT: 'success',
      PERSISTENCE_RESULT: 'success',
      PERSISTENCE_ENABLED: 'true',
      EXTRA_BUILDS: '[]',
      EXTRA_RESULT: 'skipped',
      ...overrides,
    },
  }).status === 0;
  assert.equal(runGate(), true);
  assert.equal(runGate({ PERSISTENCE_ENABLED: 'false', PERSISTENCE_RESULT: 'skipped' }), true);
  assert.equal(runGate({ EXTRA_BUILDS: '[{"name":"x","runner":"ubuntu-24.04","command":"true"}]', EXTRA_RESULT: 'success' }), true);
  assert.equal(runGate({ EXTRA_BUILDS: '', EXTRA_RESULT: 'skipped' }), true);
  for (const env of [
    { CHANGES_RESULT: 'failure' }, { CHECKS_RESULT: 'failure' },
    { PERSISTENCE_ENABLED: 'true', PERSISTENCE_RESULT: 'skipped' },
    { PERSISTENCE_ENABLED: 'false', PERSISTENCE_RESULT: 'success' },
    { PERSISTENCE_ENABLED: 'unknown' },
    { EXTRA_BUILDS: '[{"name":"x"}]', EXTRA_RESULT: 'skipped' },
    { EXTRA_BUILDS: '[{"name":"x"}]', EXTRA_RESULT: 'failure' },
    { EXTRA_RESULT: 'failure' },
    { EXTRA_BUILDS: '[]', EXTRA_RESULT: 'success' },
    { EXTRA_BUILDS: '', EXTRA_RESULT: 'success' },
  ]) assert.equal(runGate(env), false, JSON.stringify(env));
});

function runChecks(names, available = []) {
  const directory = mkdtempSync(join(tmpdir(), 'ci-check-test-'));
  try {
    mkdirSync(join(directory, 'bin'));
    const bash = spawnSync('bash', ['-c', 'command -v bash'], { encoding: 'utf8' }).stdout.trim();
    writeFileSync(join(directory, 'bin/nix'), `#!${bash}
if [[ "$1" == eval ]]; then
  echo "$AVAILABLE_CHECKS"
  exit 0
fi
echo "$*" >> calls
echo "build output $*"
[[ "$*" != *broken* && ( "$*" != *transient* || "$*" != *--keep-going* ) ]]
`, { mode: 0o755 });
    const result = spawnSync('bash', [join(root, '.github/scripts/run-checks.sh')], {
      cwd: directory,
      encoding: 'utf8',
      env: { ...process.env, CI_CHECKS: names, AVAILABLE_CHECKS: available.join('\n'), GITHUB_STEP_SUMMARY: join(directory, 'summary'), PATH: `${join(directory, 'bin')}:${process.env.PATH}` },
    });
    const read = name => { try { return readFileSync(join(directory, name), 'utf8'); } catch { return ''; } };
    return { ...result, summary: read('summary'), calls: read('calls'), batch: read('ci-logs/batch.log'), broken: read('ci-logs/broken.log'), good: read('ci-logs/good.log') };
  } finally {
    rmSync(directory, { recursive: true, force: true });
  }
}

test('the full matrix builds each check once and leaves the VM to its own job', () => {
  const { checkMatrix } = classifyChanges(null);
  const checks = [...checkMatrix.include[0].checks.split(' '), 'alpha', 'pi', 'epsilon', 'new-check'];
  const built = checkMatrix.include.flatMap(group => {
    const result = runChecks(group.checks, [...checks, 'host-persistence-vm']);
    assert.equal(result.status, 0, result.stderr);
    assert.equal(result.calls.trim().split('\n').length, 1);
    const names = [...result.calls.matchAll(/\.#checks\.x86_64-linux\.([a-z0-9-]+)/g)].map(m => m[1]);
    const summary = result.summary.trim().split('\n');
    assert.deepEqual(summary.slice(0, -1), names.map(name => name + ': success'));
    assert.match(summary.at(-1), /^batch: success \(\d+s\)$/);
    return names;
  });
  assert.deepEqual(built.sort(), checks.sort());
});

test('a failed batch records per-check logs and continues after the failure', () => {
  const result = runChecks('broken good');
  assert.equal(result.status, 1);
  assert.match(result.batch, /broken .*good/);
  assert.match(result.broken, /checks\.x86_64-linux\.broken/);
  assert.match(result.good, /checks\.x86_64-linux\.good/);
  assert.match(result.summary, /broken: failure/);
  assert.match(result.summary, /good: success/);
  assert.match(result.summary, /^batch: failure \(\d+s\)$/m);
  assert.match(result.stdout, /::error title=broken failed/);
});

test('passing diagnostic retries cannot turn a failed batch green', () => {
  const result = runChecks('transient good');
  assert.equal(result.status, 1);
  assert.match(result.summary, /transient: success/);
  assert.match(result.stdout, /::error title=batch build failed/);
});

test('a single failing check runs once and invalid selections never build', () => {
  const single = runChecks('broken');
  assert.equal(single.status, 1);
  assert.equal(single.calls.trim().split('\n').length, 1);
  assert.match(single.broken, /broken/);
  assert.equal(runChecks('good').status, 0);
  for (const names of ['', '   ', '../bad', 'good ../bad']) {
    const result = runChecks(names);
    assert.notEqual(result.status, 0);
    assert.equal(result.calls, '');
  }
});

test('a nixpkgs update builds active replacements on their native runners', () => {
  const event = {
    eventName: 'pull_request', paths: ['flake.lock'], inputChanged: name => name === 'nixpkgs',
    exists: path => !path.endsWith('/wpaperd-fix.nix'),
  };
  const [desktop, arm] = extraBuildsForEvent(event);
  assert.equal(desktop.runner, 'ubuntu-24.04');
  assert.match(desktop.command, /alpha\.pkgs\.tasks-org/);
  assert.match(desktop.command, /alpha\.config\.modules\.vanta\.package/);
  assert.doesNotMatch(desktop.command, /alpha\.pkgs\.wpaperd/);
  assert.equal(arm.runner, 'ubuntu-24.04-arm');
  assert.match(arm.command, /epsilon\.config\.containers\.glance\.config\.services\.glance\.package/);
  assert.match(arm.command, /checks\.aarch64-linux\.t3code-mcp/);
});

test('cleanup builds the replacement even after the fallback file is gone', () => {
  const event = { eventName: 'pull_request', exists: () => false };
  const [desktop] = extraBuildsForEvent({ ...event, paths: ['modules/aspects/upstream/wpaperd-fix.nix'] });
  assert.match(desktop.command, /alpha\.pkgs\.wpaperd/);
  assert.doesNotMatch(desktop.command, /tasks-org/);
  const hm = extraBuildsForEvent({ ...event, inputChanged: name => name === 'home-manager' });
  assert.deepEqual(hm.map(b => b.runner), ['ubuntu-24.04-arm']);
  assert.match(hm[0].command, /checks\.aarch64-linux\.t3code-mcp/);
  assert.deepEqual(extraBuildsForEvent({ ...event, paths: ['modules/aspects/upstream/t3code-mcp-integration.nix'] }), hm);
});

test('Hermes input changes select native ARM and x86 builds on PRs', () => {
  const event = { eventName: 'pull_request', headRef: 'automation/flake-lock', inputChanged: name => name === 'hermes-agent' };
  const builds = extraBuildsForEvent(event);
  assert.deepEqual(builds.map(build => [build.name, build.runner]), [
    ['hermes-epsilon-server', 'ubuntu-24.04-arm'],
    ['hermes-alpha-desktop', 'ubuntu-24.04'],
  ]);
  assert.match(builds[0].command, /\.epsilon\.config\.containers\.hermes\.config\.services\.hermes-agent\.package/);
  assert.match(builds[1].command, /\.alpha\.config\.home-manager\.users\.repparw\.modules\.hermes-desktop\.package/);
  assert.deepEqual(extraBuildsForEvent({ ...event, headRef: 'feat/example' }), builds);
  assert.deepEqual(extraBuildsForEvent({ ...event, eventName: 'push' }), []);
});

test('either T3 input or the recipe selects both native builds once', () => {
  const event = { eventName: 'pull_request' };
  const builds = extraBuildsForEvent({ ...event, paths: ['modules/_packages/t3code.nix'] });
  assert.deepEqual(builds.map(b => [b.name, b.runner]), [
    ['t3code-alpha-desktop', 'ubuntu-24.04'],
    ['t3code-epsilon-cli', 'ubuntu-24.04-arm'],
  ]);
  assert.match(builds[0].command, /alpha\.config\.home-manager\.users\.repparw\.programs\.t3code\.package/);
  assert.match(builds[1].command, /epsilon\.config\.home-manager\.users\.repparw\.programs\.t3code\.package/);
  for (const input of ['t3code-linux', 't3code-sums']) {
    assert.deepEqual(extraBuildsForEvent({ ...event, inputChanged: name => name === input }), builds);
  }
  assert.deepEqual(extraBuildsForEvent({ ...event, inputChanged: name => name.startsWith('t3code-') }), builds);
  assert.deepEqual(extraBuildsForEvent(event), []);
});

test('manual dispatch extra builds are validated JSON with a runner allowlist', () => {
  assert.deepEqual(parseExtraBuilds(''), []);
  assert.deepEqual(parseExtraBuilds('[]'), []);
  assert.deepEqual(
    extraBuildsForEvent({
      eventName: 'workflow_dispatch',
      headRef: 'automation/flake-lock',
      extraBuilds: '[{"name":"mine","runner":"ubuntu-24.04-arm","command":"true","ignored":1}]',
    }),
    [{ name: 'mine', runner: 'ubuntu-24.04-arm', command: 'true' }],
  );
  for (const raw of [
    'not json',
    '{"name":"x"}',
    '["x"]',
    '[{"name":"bad name","runner":"ubuntu-24.04","command":"true"}]',
    '[{"name":"x","runner":"windows-latest","command":"true"}]',
    '[{"name":"x","runner":"ubuntu-24.04","command":"  "}]',
    '[{"name":"x","runner":"ubuntu-24.04"}]',
    '[{"name":"dup","runner":"ubuntu-24.04","command":"true"},{"name":"dup","runner":"ubuntu-24.04-arm","command":"true"}]',
  ]) assert.throws(() => parseExtraBuilds(raw), Error, raw);
});

test('flake repair publishes only validated drift, including any required lock change', () => {
  const cwd = mkdtempSync(join(tmpdir(), 'flake-repair-'));
  try {
    const output = join(cwd, 'output');
    const script = join(root, '.github/scripts/regenerate-flake.sh');
    const run = mode => {
      writeFileSync(output, '');
      const result = spawnSync('bash', [script], {
        cwd, encoding: 'utf8',
        env: { ...process.env, MODE: mode, GITHUB_OUTPUT: output, PATH: `${cwd}:${process.env.PATH}` },
      });
      assert.equal(result.status, mode === 'invalid' ? 1 : 0, result.stderr);
      return readFileSync(output, 'utf8');
    };
    writeFileSync(join(cwd, 'git'), '#!/usr/bin/env bash\n[[ "$MODE" == clean ]]\n', { mode: 0o755 });
    writeFileSync(join(cwd, 'nix'), `#!/usr/bin/env bash
case "$1" in
  run) echo generated > flake.nix ;;
  flake) echo locked > flake.lock ;;
  build) [[ "$MODE" != invalid ]] ;;
  *) exit 2 ;;
esac
`, { mode: 0o755 });
    assert.equal(run('clean'), '');
    assert.equal(run('invalid'), '');
    const encode = text => Buffer.from(text).toString('base64');
    assert.equal(run('drift'), `flake=${encode('generated\n')}\nlock=${encode('locked\n')}\n`);
  } finally {
    rmSync(cwd, { recursive: true, force: true });
  }
});
