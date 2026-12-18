import assert from 'node:assert/strict';
import { mkdtempSync, readFileSync, writeFileSync, mkdirSync, rmSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join, resolve } from 'node:path';
import { spawnSync } from 'node:child_process';
import test from 'node:test';
import { extraBuildsForEvent, parseExtraBuilds, upstreamBuilds } from './extra-builds.mjs';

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

function runChecks(names) {
  const directory = mkdtempSync(join(tmpdir(), 'ci-check-test-'));
  try {
    mkdirSync(join(directory, 'bin'));
    const bash = spawnSync('bash', ['-c', 'command -v bash'], { encoding: 'utf8' }).stdout.trim();
    writeFileSync(join(directory, 'bin/nix'), `#!${bash}\necho "$*" >> calls\necho "build output $2"\n[[ "$2" != *broken ]]\n`, { mode: 0o755 });
    const result = spawnSync('bash', [join(root, '.github/scripts/run-checks.sh')], {
      cwd: directory,
      encoding: 'utf8',
      env: { ...process.env, CI_CHECKS: names, GITHUB_STEP_SUMMARY: join(directory, 'summary'), PATH: `${join(directory, 'bin')}:${process.env.PATH}` },
    });
    const read = name => { try { return readFileSync(join(directory, name), 'utf8'); } catch { return ''; } };
    return { ...result, summary: read('summary'), calls: read('calls'), firstLog: read('ci-logs/broken.log'), secondLog: read('ci-logs/good.log') };
  } finally {
    rmSync(directory, { recursive: true, force: true });
  }
}

test('a failed build remains failed through tee, records evidence and continues later checks', () => {
  const result = runChecks('broken good');
  assert.equal(result.status, 1);
  assert.match(result.firstLog, /build output .#checks.x86_64-linux.broken/);
  assert.match(result.secondLog, /build output .#checks.x86_64-linux.good/);
  assert.match(result.summary, /broken: failure/);
  assert.match(result.summary, /good: success/);
  assert.match(result.stdout, /::error title=broken failed/);
  assert.equal(result.calls.trim().split('\n').length, 2);
  assert.match(result.calls, /--no-update-lock-file --no-link --print-build-logs/);
});

test('all successful checks pass and invalid or empty selections cannot pass silently', () => {
  assert.equal(runChecks('good').status, 0);
  for (const names of ['', '   ', '../bad']) {
    const result = runChecks(names);
    assert.notEqual(result.status, 0);
    assert.equal(result.calls, '');
  }
});

test('upstream automation branches expand to native x86 builds', () => {
  assert.deepEqual(extraBuildsForEvent({ eventName: 'pull_request', headRef: 'automation/upstream-tasks-org' }), [
    {
      name: 'upstream-tasks-org-x86',
      runner: 'ubuntu-24.04',
      command: 'python3 .github/scripts/upstream-validate.py tasks-org',
    },
  ]);
  assert.deepEqual(
    upstreamBuilds('ardia-bin,tasks-org').map(build => build.name),
    ['upstream-ardia-bin-x86', 'upstream-tasks-org-x86'],
  );
  assert.throws(() => extraBuildsForEvent({ eventName: 'pull_request', headRef: 'automation/upstream-' }), /Missing upstream watcher/);
  assert.throws(() => extraBuildsForEvent({ eventName: 'pull_request', headRef: 'automation/upstream-bad_name' }), /Invalid upstream watcher/);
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

test('Antigravity keeps Helium or the newest Hydrogen independently per instance', () => {
  const hydrogen = 'gemini-4-hydrogen';
  const helium = 'gemini-helium';
  const neon = 'gemini-4-neon';
  const sonnet = 'claude-sonnet-5-5';
  const opus = 'claude-opus-5-5';
  const hidden = ['gemini-4-carbon', 'gemini-pro-orchestrator-neon', 'gpt-oss-120b',
    'claude-sonnet-5-4', 'gemini-3-neon'];
  const caches = {
    antigravity: [helium, hydrogen, neon, sonnet, opus, ...hidden],
    antigravity_2: [hydrogen, 'gemini-3-hydrogen'],
    versioned: [hydrogen, 'gemini-4-helium', 'gemini-5-helium'],
    empty: [],
    codex: ['gpt-6-2-sol', 'gpt-6-3-sol'],
  };
  const drivers = Object.fromEntries(Object.keys(caches).map(key =>
    [key, key === 'codex' ? 'codex' : 'antigravity']));
  const result = spawnSync('jq', [
    '--argjson', 'caches', JSON.stringify(caches),
    '--argjson', 'drivers', JSON.stringify(drivers),
    '-f', join(root, 'modules/aspects/ai/t3code-model-hides.jq'),
  ], { input: '{}', encoding: 'utf8' });
  assert.equal(result.status, 0, result.stderr);
  const rules = JSON.parse(result.stdout);
  assert.deepEqual(rules.antigravity.keeps.sort(), [helium, neon, sonnet, opus].sort());
  assert.deepEqual(rules.antigravity.hides, [hydrogen, ...hidden].sort());
  assert.deepEqual(rules.antigravity_2, { keeps: [hydrogen], hides: ['gemini-3-hydrogen'] });
  assert.deepEqual(rules.versioned, {
    keeps: ['gemini-5-helium'], hides: ['gemini-4-helium', hydrogen],
  });
  assert.deepEqual(rules.empty, { keeps: [], hides: [] });
  assert.deepEqual(rules.codex, { keeps: ['gpt-6-3-sol'], hides: ['gpt-6-2-sol'] });
});
