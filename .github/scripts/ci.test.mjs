import assert from 'node:assert/strict';
import { mkdtempSync, readFileSync, writeFileSync, mkdirSync, rmSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join, resolve } from 'node:path';
import { spawnSync } from 'node:child_process';
import test from 'node:test';
import { extraBuildsForEvent, hermesBuilds, parseExtraBuilds, upstreamBuilds } from './extra-builds.mjs';
import { hermesRevision, hermesTag, stableRelease } from './lock-update.mjs';

const root = resolve(import.meta.dirname, '../..');
const validation = readFileSync(join(root, '.github/workflows/revision-validation.yml'), 'utf8');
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

test('revision-validation stays generic over extra builds', () => {
  assert.match(validation, /  extra-builds:/);
  assert.doesNotMatch(validation, /upstream_watcher|hermes_update|upstream-package-build|hermes-package-build|prepare-offline-eval|CI_OFFLINE_EVAL/);
});

test('upstream automation branches expand to native x86 builds, plus ARM for t3code-split', () => {
  assert.deepEqual(extraBuildsForEvent({ eventName: 'pull_request', headRef: 'automation/upstream-tasks-org' }), [
    {
      name: 'upstream-tasks-org-x86',
      runner: 'ubuntu-24.04',
      command: 'python3 .github/scripts/upstream-validate.py tasks-org --architecture x86',
    },
  ]);
  assert.deepEqual(extraBuildsForEvent({ eventName: 'pull_request', headRef: 'automation/upstream-t3code-split' }), [
    {
      name: 'upstream-t3code-split-x86',
      runner: 'ubuntu-24.04',
      command: 'python3 .github/scripts/upstream-validate.py t3code-split --architecture x86',
    },
    {
      name: 'upstream-t3code-split-arm',
      runner: 'ubuntu-24.04-arm',
      command: 'python3 .github/scripts/upstream-validate.py t3code-split --architecture arm',
    },
  ]);
  assert.deepEqual(
    upstreamBuilds('t3code-split,tasks-org').map(build => build.name),
    ['upstream-t3code-split-x86', 'upstream-t3code-split-arm', 'upstream-tasks-org-x86'],
  );
  assert.throws(() => extraBuildsForEvent({ eventName: 'pull_request', headRef: 'automation/upstream-' }), /Missing upstream watcher/);
  assert.throws(() => extraBuildsForEvent({ eventName: 'pull_request', headRef: 'automation/upstream-bad_name' }), /Invalid upstream watcher/);
});

test('release history identifies the stable tag even when a canary shares its commit', () => {
  const oid = 'a'.repeat(40);
  const release = { tagName: 'v1.0.9', isDraft: false, isPrerelease: false, tagCommit: { oid } };
  const canary = { ...release, tagName: 'canary.20261216' };
  assert.equal(hermesTag([canary, release], oid), 'v1.0.9');
  assert.throws(() => hermesTag([canary], oid), /No stable Hermes release/);
  assert.throws(() => hermesTag([release], 'b'.repeat(40)), /No stable Hermes release/);
});

test('only published stable releases with a resolved commit can advance a pin', () => {
  const release = { tagName: 'v1.0.10', isDraft: false, isPrerelease: false, tagCommit: { oid: 'b'.repeat(40) } };
  const select = (candidate, current = 'v1.0.9') => stableRelease('Hermes', candidate, current);
  assert.equal(select(release), 'v1.0.10');
  assert.equal(select(release, 'v1.0.10'), 'v1.0.10');
  assert.throws(() => select({ ...release, tagName: 'v1.0.9' }, 'v1.0.10'), /downgrade/);
  for (const invalid of [{ isDraft: true }, { isPrerelease: true }, { tagName: 'v1.0.11-rc1' },
    { tagCommit: null }, { tagCommit: { oid: 'main' } }, { tagName: 'v1.0.11 --impure' }]) {
    assert.throws(() => select({ ...release, ...invalid }), /stable Hermes release/);
  }
  assert.throws(() => select(null), /stable Hermes release/);
});

test('Hermes follows the root input even when the lock node is renamed', () => {
  const locked = { type: 'github', owner: 'NousResearch', repo: 'hermes-agent', rev: 'a'.repeat(40) };
  const lock = { root: 'root', nodes: { root: { inputs: { 'hermes-agent': 'agent_2' } }, agent_2: { locked } } };
  assert.equal(hermesRevision(lock), locked.rev);
  locked.owner = 'someone-else';
  assert.throws(() => hermesRevision(lock));
});

test('a Hermes revision change selects native ARM and x86 builds on the lock PR', () => {
  const event = { eventName: 'pull_request', headRef: 'automation/flake-lock' };
  const builds = extraBuildsForEvent({ ...event, hermesChanged: true });
  assert.deepEqual(builds, hermesBuilds);
  assert.deepEqual(builds.map(build => [build.name, build.runner]), [
    ['hermes-epsilon-server', 'ubuntu-24.04-arm'],
    ['hermes-alpha-desktop', 'ubuntu-24.04'],
  ]);
  assert.match(builds[0].command, /\.epsilon\.config\.containers\.hermes\.config\.services\.hermes-agent\.package/);
  assert.match(builds[1].command, /\.alpha\.config\.home-manager\.users\.repparw\.modules\.hermes-desktop\.package/);
  assert.deepEqual(extraBuildsForEvent(event), []);
  assert.deepEqual(extraBuildsForEvent({ ...event, headRef: 'feat/example', hermesChanged: true }), builds);
  assert.deepEqual(extraBuildsForEvent({ eventName: 'push', hermesChanged: true }), []);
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
