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
[[ "$*" != *broken* ]]
`, { mode: 0o755 });
    const result = spawnSync('bash', [join(root, '.github/scripts/run-checks.sh')], {
      cwd: directory,
      encoding: 'utf8',
      env: { ...process.env, CI_CHECKS: names, AVAILABLE_CHECKS: available.join('\n'), GITHUB_STEP_SUMMARY: join(directory, 'summary'), PATH: `${join(directory, 'bin')}:${process.env.PATH}` },
    });
    const read = name => { try { return readFileSync(join(directory, name), 'utf8'); } catch { return ''; } };
    return {
      ...result,
      summary: read('summary'),
      calls: read('calls'),
      batchLog: read('ci-logs/batch.log'),
      firstLog: read('ci-logs/broken.log'),
      secondLog: read('ci-logs/good.log'),
    };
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
    return result.summary.trim().split('\n').map(line => line.split(':')[0]);
  });
  assert.deepEqual(built.sort(), checks.sort());
});

test('a passing multi-check run batches all checks into one nix build invocation', () => {
  const result = runChecks('good other');
  assert.equal(result.status, 0);
  const calls = result.calls.trim().split('\n');
  assert.equal(calls.length, 1);
  assert.match(calls[0], /^build \.#checks\.x86_64-linux\.good \.#checks\.x86_64-linux\.other --no-update-lock-file --no-link --keep-going --print-build-logs$/);
  assert.match(result.batchLog, /build output build \.#checks\.x86_64-linux\.good \.#checks\.x86_64-linux\.other/);
  assert.match(result.summary, /good: success/);
  assert.match(result.summary, /other: success/);
});

test('a failed batch falls back to per-check attribution, records evidence and continues later checks', () => {
  const result = runChecks('broken good');
  assert.equal(result.status, 1);
  assert.match(result.batchLog, /build output build \.#checks\.x86_64-linux\.broken \.#checks\.x86_64-linux\.good/);
  assert.match(result.firstLog, /build output build \.#checks\.x86_64-linux\.broken/);
  assert.match(result.secondLog, /build output build \.#checks\.x86_64-linux\.good/);
  assert.match(result.summary, /broken: failure/);
  assert.match(result.summary, /good: success/);
  assert.match(result.stdout, /::error title=broken failed::See broken\.log in this job's artifacts/);
  const calls = result.calls.trim().split('\n');
  assert.equal(calls.length, 3);
  assert.match(calls[0], /--no-update-lock-file --no-link --keep-going --print-build-logs/);
  assert.match(calls[1], /--no-update-lock-file --no-link --print-build-logs/);
  assert.match(calls[2], /--no-update-lock-file --no-link --print-build-logs/);
});

test('a single check runs directly without batch or retry overhead', () => {
  const passing = runChecks('good');
  assert.equal(passing.status, 0);
  assert.equal(passing.calls.trim().split('\n').length, 1);
  assert.doesNotMatch(passing.calls, /--keep-going/);
  assert.equal(passing.batchLog, '');
  assert.match(passing.secondLog, /build output build \.#checks\.x86_64-linux\.good/);
  assert.match(passing.summary, /good: success/);

  const failing = runChecks('broken');
  assert.equal(failing.status, 1);
  assert.equal(failing.calls.trim().split('\n').length, 1);
  assert.doesNotMatch(failing.calls, /--keep-going/);
  assert.equal(failing.batchLog, '');
  assert.match(failing.firstLog, /build output build \.#checks\.x86_64-linux\.broken/);
  assert.match(failing.summary, /broken: failure/);
  assert.match(failing.stdout, /::error title=broken failed::See broken\.log in this job's artifacts/);
});

test('invalid or empty selections fail before invoking nix', () => {
  for (const names of ['', '   ', '../bad', 'good ../bad']) {
    const result = runChecks(names);
    assert.notEqual(result.status, 0, JSON.stringify(names));
    assert.equal(result.calls, '', JSON.stringify(names));
  }
});

test('a nixpkgs update builds active replacements on their native runners', () => {
  const event = {
    eventName: 'pull_request', paths: ['flake.lock'], inputChanged: name => name === 'nixpkgs',
    exists: path => !path.endsWith('/ardia-bin.nix'),
  };
  const [desktop, arm] = extraBuildsForEvent(event);
  assert.equal(desktop.runner, 'ubuntu-24.04');
  assert.match(desktop.command, /alpha\.pkgs\.tasks-org/);
  assert.match(desktop.command, /alpha\.pkgs\.wpaperd/);
  assert.doesNotMatch(desktop.command, /ardia-bin/);
  assert.equal(arm.runner, 'ubuntu-24.04-arm');
  assert.match(arm.command, /epsilon\.config\.containers\.glance\.config\.services\.glance\.package/);
  assert.match(arm.command, /checks\.aarch64-linux\.t3code-mcp/);
});

test('cleanup builds the replacement even after the fallback file is gone', () => {
  const event = { eventName: 'pull_request', exists: () => false };
  const [desktop] = extraBuildsForEvent({ ...event, paths: ['modules/aspects/upstream/ardia-bin.nix'] });
  assert.match(desktop.command, /alpha\.pkgs\.ardia-bin/);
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
