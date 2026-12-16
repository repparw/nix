import assert from 'node:assert/strict';
import { mkdtempSync, readFileSync, writeFileSync, mkdirSync, rmSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join, resolve } from 'node:path';
import { spawnSync } from 'node:child_process';
import test from 'node:test';
import { extraBuildsForEvent, hermesBuilds, parseExtraBuilds, t3Changed, upstreamBuilds } from './extra-builds.mjs';
import { hermesRevision, releasePins, t3Release } from './lock-update.mjs';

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

function resolvedReleases() {
  const asset = file => ({
    tag: 'v0.1.16',
    url: `file+https://github.com/pingdotgg/t3code/releases/download/v0.1.16/${file}`,
  });
  return {
    'hermes-agent': { tag: 'v1.0.5', url: `github:NousResearch/hermes-agent/${'a'.repeat(40)}` },
    't3code-linux': asset('latest-linux.yml'),
    't3code-sums': asset('SHA256SUMS'),
  };
}

test('the updater accepts a stable Hermes commit and discovered T3 assets', () => {
  const releases = resolvedReleases();
  assert.deepEqual(releasePins(releases), { tag: 'v1.0.5', revision: 'a'.repeat(40), t3: 'v0.1.16' });
  const hermes = releases['hermes-agent'];
  for (const invalid of [null, { ...hermes, tag: 'v1.0.6-rc1' }, { ...hermes, url: 'github:NousResearch/hermes-agent/main' },
    { ...hermes, url: hermes.url.replace('NousResearch', 'someone-else') }]) {
    assert.throws(() => releasePins({ ...releases, 'hermes-agent': invalid }), /stable Hermes release/);
  }
});

test('the updater rejects missing, mixed or misdirected T3 release assets before opening a PR', () => {
  const releases = resolvedReleases();
  const sums = releases['t3code-sums'];
  for (const invalid of [null, { ...sums, tag: 'v0.1.17' }, releases['t3code-linux'],
    { ...sums, url: sums.url.replace('pingdotgg', 'someone-else') }]) {
    assert.throws(() => releasePins({ ...releases, 't3code-sums': invalid }), /stable T3 Code release/);
  }
  for (const tag of ['v0.1.17-rc1', 'v0.1.16 --impure']) {
    assert.throws(() => releasePins({ ...releases, 't3code-linux': { tag } }), /stable T3 Code release/);
  }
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

function t3Lock(tag) {
  const manifest = file => ({
    locked: { type: 'file', narHash: 'hash', url: `https://github.com/pingdotgg/t3code/releases/download/${tag}/${file}` },
  });
  return {
    root: 'root',
    nodes: {
      root: { inputs: { 't3code-linux': 'desktop', 't3code-sums': 'sums' } },
      desktop: manifest('latest-linux.yml'),
      sums: manifest('SHA256SUMS'),
    },
  };
}

test('T3 requires two immutable manifests from the same stable release', () => {
  const lock = t3Lock('v0.1.16');
  assert.equal(t3Release(lock), 'v0.1.16');
  for (const tag of ['latest', 'v0.1.16-rc.1', 'v0.1.16 --impure']) {
    assert.throws(() => t3Release(t3Lock(tag)), /stable release/);
  }
  for (const url of [
    'https://github.com/pingdotgg/t3code/releases/latest/download/SHA256SUMS',
    'https://github.com/untrusted/t3code/releases/download/v0.1.16/SHA256SUMS',
    t3Lock('v0.1.15').nodes.sums.locked.url,
  ]) {
    lock.nodes.sums.locked.url = url;
    assert.throws(() => t3Release(lock), /stable release/);
  }
  delete lock.nodes.sums;
  assert.throws(() => t3Release(lock), /stable release/);
});

test('T3 updates build the selected ARM CLI and x86 desktop alongside any Hermes jobs', () => {
  const current = t3Lock('v0.1.16');
  const event = { eventName: 'pull_request', headRef: 'automation/flake-lock' };
  assert.deepEqual(extraBuildsForEvent({ ...event, t3Tag: t3Changed(current, current) }), []);
  const t3Tag = t3Changed(t3Lock('v0.1.15'), current);
  assert.equal(t3Changed({ root: 'root', nodes: { root: { inputs: {} } } }, current), t3Tag);
  const builds = extraBuildsForEvent({ ...event, hermesChanged: true, t3Tag });
  assert.deepEqual(builds.slice(0, 2), hermesBuilds);
  assert.deepEqual(builds.slice(2).map(b => [b.name, b.runner]), [
    ['t3code-alpha-desktop', 'ubuntu-24.04'],
    ['t3code-epsilon-cli', 'ubuntu-24.04-arm'],
  ]);
  assert.match(builds[2].command, /alpha\.config\.home-manager\.users\.repparw\.programs\.t3code\.package/);
  assert.match(builds[3].command, /epsilon\.config\.home-manager\.users\.repparw\.programs\.t3code\.package/);
  current.nodes.sums.locked.narHash = 'changed';
  assert.throws(() => t3Changed(t3Lock('v0.1.16'), current), /existing tag/);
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
