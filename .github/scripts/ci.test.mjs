import assert from 'node:assert/strict';
import { mkdtempSync, readFileSync, writeFileSync, mkdirSync, rmSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join, resolve } from 'node:path';
import { spawnSync } from 'node:child_process';
import test from 'node:test';
import { classifyChanges } from './ci-impact.mjs';
import { extraBuildsForEvent, parseExtraBuilds } from './extra-builds.mjs';

const root = resolve(import.meta.dirname, '../..');

test('the aggregate respects only classifier-authorized skips', () => {
  const workflow = readFileSync(join(root, '.github/workflows/revision-validation.yml'), 'utf8');
  const gate = workflow.split(' - name: Require every validation group\n')[1];
  const script = gate.match(/^        run: \|\n((?:          .*\n)+)/m)[1];
  const runGate = (overrides = {}) => spawnSync('bash', ['-c', script], {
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
  for (const env of [
    { CHANGES_RESULT: 'failure' }, { CHECKS_RESULT: 'failure' },
    { PERSISTENCE_ENABLED: 'true', PERSISTENCE_RESULT: 'skipped' },
    { PERSISTENCE_ENABLED: 'false', PERSISTENCE_RESULT: 'success' },
    { PERSISTENCE_ENABLED: 'unknown' },
    { EXTRA_BUILDS: '[{"name":"x"}]', EXTRA_RESULT: 'skipped' },
    { EXTRA_BUILDS: '[{"name":"x"}]', EXTRA_RESULT: 'failure' },
    { EXTRA_RESULT: 'failure' },
    { EXTRA_BUILDS: '[]', EXTRA_RESULT: 'success' },
    { EXTRA_BUILDS: '', EXTRA_RESULT: 'skipped' },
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
  const hostChecks = ['alpha', 'pi', 'epsilon', 'cloudflare-ingress-drift', 'home-state-backup'];
  const checks = [...checkMatrix.include[0].checks.split(' '), ...hostChecks, 'new-check'];
  const built = checkMatrix.include.flatMap(group => {
    const result = runChecks(group.checks, [...checks, 'host-persistence-vm']);
    assert.equal(result.status, 0, result.stderr);
    assert.equal(result.calls.trim().split('\n').length, 1);
    const names = [...result.calls.matchAll(/\.#checks\.x86_64-linux\.([a-z0-9-]+)/g)].map(m => m[1]);
    if (group.group === 'configuration') {
      for (const name of hostChecks) assert.ok(names.includes(name), name);
    }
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

test('nixpkgs updates and workaround deletions build the selected packages natively', () => {
  const event = { eventName: 'pull_request' };
  const builds = extraBuildsForEvent({ ...event, inputChanged: name => name === 'nixpkgs' });
  const [desktop, arm] = builds;
  assert.equal(desktop.runner, 'ubuntu-24.04');
  assert.match(desktop.command, /alpha\.pkgs\.tasks-org/);
  assert.match(desktop.command, /alpha\.pkgs\.vanta-agent/);
  assert.match(desktop.command, /alpha\.pkgs\.wpaperd/);
  assert.match(desktop.command, /\.#opencode-browse\b/);
  assert.equal(arm.runner, 'ubuntu-24.04-arm');
  assert.match(arm.command, /epsilon\.config\.containers\.glance\.config\.services\.glance\.package/);
  assert.match(arm.command, /checks\.aarch64-linux\.t3code-mcp/);
  assert.deepEqual(extraBuildsForEvent({ ...event, paths: ['modules/aspects/upstream/removed.nix'] }), builds);
});

test('Tasks MCP packaging, service and fixture changes each run the native ARM stack', () => {
  for (const path of ['modules/_packages/caldav-mcp.nix', 'modules/aspects/services/tasks-mcp.nix',
    'modules/aspects/services/tasks-mcp/gate.ts', 'modules/aspects/services/tasks-mcp/test/stack_test.ts']) {
    const builds = extraBuildsForEvent({ eventName: 'pull_request', paths: [path] });
    assert.deepEqual(builds.map(b => b.runner), ['ubuntu-24.04-arm']);
    assert.match(builds[0].command, /checks\.aarch64-linux\.tasks-mcp/);
  }
});

test('Home Manager and AI changes still check ARM MCP settings independently', () => {
  const event = { eventName: 'pull_request' };
  const builds = extraBuildsForEvent({ ...event, inputChanged: name => name === 'home-manager' });
  assert.deepEqual(builds.map(b => b.runner), ['ubuntu-24.04-arm']);
  assert.match(builds[0].command, /checks\.aarch64-linux\.t3code-mcp/);
  assert.doesNotMatch(builds[0].command, /glance/);
  assert.deepEqual(extraBuildsForEvent({ ...event, paths: ['modules/aspects/ai/mcp.nix'] }), builds);
});

test('Hermes input or recipe changes select native ARM and x86 builds once on PRs', () => {
  const event = { eventName: 'pull_request', inputChanged: name => name === 'hermes-agent' };
  const builds = extraBuildsForEvent(event);
  assert.deepEqual(builds.map(build => [build.name, build.runner]), [
    ['hermes-epsilon-server', 'ubuntu-24.04-arm'],
    ['hermes-alpha-desktop', 'ubuntu-24.04'],
  ]);
  assert.match(builds[0].command, /\.epsilon\.config\.containers\.hermes\.config\.services\.hermes-agent\.package/);
  assert.match(builds[1].command, /\.alpha\.config\.home-manager\.users\.repparw\.modules\.hermes-desktop\.package/);
  const recipe = { eventName: 'pull_request', paths: ['modules/_packages/hermes-agent.nix'] };
  assert.deepEqual(extraBuildsForEvent(recipe), builds);
  assert.deepEqual(extraBuildsForEvent({ ...event, ...recipe }), builds);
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

test('cached nix-setup extends tarball-ttl while lock-update opts out', () => {
  const action = readFileSync(join(root, '.github/actions/nix-setup/action.yml'), 'utf8');
  const extraConf = action.match(/^        extra-conf: \|\n((?:          .*\n)+)/m)?.[1] ?? '';
  assert.match(extraConf, /\$\{\{\s*inputs\.cache-inputs == 'true' && 'tarball-ttl = 604800' \|\| ''\s*\}\}/);
  const lockUpdate = readFileSync(join(root, '.github/workflows/lock-update.yml'), 'utf8');
  assert.match(lockUpdate, /uses:\s*\.\/\.github\/actions\/nix-setup\n\s+with:\n\s+cache-inputs:\s*'false'/);
});

test('lock PRs restore the same inputs without publishing a PR cache', () => {
  const action = readFileSync(join(root, '.github/actions/nix-setup/action.yml'), 'utf8');
  assert.equal(action.match(/^\s*(?:-\s+)?uses:\s*['"]?actions\/cache(?:\/\w+)?@/gim)?.length, 2);
  const caches = [...action.matchAll(/^      if: (.+)\n      uses: actions\/cache(\/restore)?@\S+.*\n      with:\n((?:        .+\n)+)/gm)];
  assert.equal(caches.length, 2);
  const restore = caches.find(match => match[2] === '/restore');
  const save = caches.find(match => !match[2]);
  assert.equal(restore[1], "inputs.cache-inputs == 'true' && github.head_ref == 'automation/flake-lock'");
  assert.equal(save[1], "inputs.cache-inputs == 'true' && github.head_ref != 'automation/flake-lock'");
  assert.equal(restore[3], save[3]);
});
