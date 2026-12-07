import assert from 'node:assert/strict';
import { mkdtempSync, readFileSync, writeFileSync, mkdirSync, rmSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join, resolve } from 'node:path';
import { spawnSync } from 'node:child_process';
import test from 'node:test';

const root = resolve(import.meta.dirname, '../..');
const validation = readFileSync(join(root, '.github/workflows/revision-validation.yml'), 'utf8');
const gate = validation.match(/      - name: Require every validation group[\s\S]*?        run: \|\n([\s\S]*)$/)[1].replace(/^          /gm, '');

test('the aggregate respects only classifier-authorized skips', () => {
  const runGate = (overrides = {}) => spawnSync('bash', ['-e', '-c', gate], {
    env: {
      ...process.env,
      CHANGES_RESULT: 'success',
      CHECKS_RESULT: 'success',
      HOSTS_RESULT: 'success',
      PERSISTENCE_RESULT: 'success',
      HOSTS_ENABLED: 'true',
      PERSISTENCE_ENABLED: 'true',
      UPSTREAM_WATCHER: '',
      UPSTREAM_RESULT: 'skipped',
      HERMES_UPDATE: 'false',
      HERMES_RESULT: 'skipped',
      ...overrides,
    },
  }).status === 0;
  assert.equal(runGate(), true);
  assert.equal(runGate({ HOSTS_ENABLED: 'false', HOSTS_RESULT: 'skipped', PERSISTENCE_ENABLED: 'false', PERSISTENCE_RESULT: 'skipped' }), true);
  assert.equal(runGate({ PERSISTENCE_ENABLED: 'false', PERSISTENCE_RESULT: 'skipped' }), true);
  assert.equal(runGate({ UPSTREAM_WATCHER: 'tasks-org', UPSTREAM_RESULT: 'success' }), true);
  assert.equal(runGate({ HERMES_UPDATE: 'true', HERMES_RESULT: 'success' }), true);
  for (const env of [
    { CHANGES_RESULT: 'failure' }, { CHECKS_RESULT: 'failure' },
    { HOSTS_ENABLED: 'true', HOSTS_RESULT: 'skipped' },
    { HOSTS_ENABLED: 'false', HOSTS_RESULT: 'success' },
    { HOSTS_ENABLED: 'unknown' },
    { PERSISTENCE_ENABLED: 'true', PERSISTENCE_RESULT: 'skipped' },
    { PERSISTENCE_ENABLED: 'false', PERSISTENCE_RESULT: 'success' },
    { PERSISTENCE_ENABLED: 'unknown' },
    { UPSTREAM_WATCHER: 'tasks-org', UPSTREAM_RESULT: 'skipped' },
    { UPSTREAM_WATCHER: 'tasks-org', UPSTREAM_RESULT: 'failure' },
    { UPSTREAM_RESULT: 'failure' },
    { HERMES_UPDATE: 'true', HERMES_RESULT: 'failure' },
    { HERMES_UPDATE: 'true', HERMES_RESULT: 'skipped' },
    { HERMES_UPDATE: 'false', HERMES_RESULT: 'success' },
  ]) assert.equal(runGate(env), false, JSON.stringify(env));
});

function runChecks(names, { discovered = 'good\nlight\nbroken' } = {}) {
  const directory = mkdtempSync(join(tmpdir(), 'ci-check-test-'));
  try {
    mkdirSync(join(directory, 'bin'));
    const bash = spawnSync('bash', ['-c', 'command -v bash'], { encoding: 'utf8' }).stdout.trim();
    writeFileSync(join(directory, 'bin/nix'), `#!${bash}
echo "$*" >> calls
if [[ "$1" == eval ]]; then
  printf '%s\\n' "${discovered}"
  exit 0
fi
echo "build output $2"
[[ "$2" != *broken ]]
`, { mode: 0o755 });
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

test('@rest discovers flake checks, filters exclusions, and fails closed when empty', () => {
  const result = runChecks('@rest !light !broken', { discovered: 'good\nlight\nbroken' });
  assert.equal(result.status, 0, result.stderr);
  assert.match(result.calls, /^eval --no-update-lock-file --raw .#checks.x86_64-linux/m);
  assert.match(result.calls, /^build .#checks.x86_64-linux.good /m);
  assert.doesNotMatch(result.calls, /light|broken/);
  const empty = runChecks('@rest !good', { discovered: 'good' });
  assert.notEqual(empty.status, 0);
  assert.match(empty.stderr, /No checks discovered/);
});

test('offline preparation requires a nonempty cache directory argument', () => {
  const script = join(root, '.github/scripts/prepare-offline-eval.sh');
  for (const args of [[], ['']]) {
    const result = spawnSync('bash', [script, ...args], { encoding: 'utf8' });
    assert.notEqual(result.status, 0);
    assert.match(result.stderr, /cache directory argument is required/);
  }
});

test('offline preparation falls back to locked GitHub archives and reuses cached inputs', () => {
  const directory = mkdtempSync(join(tmpdir(), 'ci-input-test-'));
  try {
    const cache = join(directory, 'cache');
    const bash = spawnSync('bash', ['-c', 'command -v bash'], { encoding: 'utf8' }).stdout.trim();
    writeFileSync(join(directory, 'nix'), `#!${bash}
echo "$*" >> calls
case "$1 $2" in
  'flake archive')
    [[ -f prefetched || -f restored ]] || exit 1
    echo '{"path":"/nix/store/root","inputs":{"child":{"path":"/nix/store/child"}}}'
    ;;
  'store prefetch-file') touch prefetched ;;
  'copy --to') mkdir -p cache; touch cache/nix-cache-info ;;
  'copy --all') [[ ! -f reject-cache ]] || exit 1; touch restored ;;
esac
`, { mode: 0o755 });
    writeFileSync(join(directory, 'flake.lock'), JSON.stringify({ nodes: {
      source: { locked: { type: 'github', owner: 'example', repo: 'source', rev: 'commit', narHash: 'locked-hash' } },
      other: { locked: { type: 'gitlab', owner: 'example', repo: 'other', rev: 'commit', narHash: 'other-hash' } },
    } }));
    const run = () => {
      const result = spawnSync('bash', [join(root, '.github/scripts/prepare-offline-eval.sh'), cache], {
        cwd: directory, encoding: 'utf8', env: { ...process.env, PATH: `${directory}:${process.env.PATH}` },
      });
      assert.equal(result.status, 0, result.stderr);
      return readFileSync(join(directory, 'calls'), 'utf8').trim().split('\n');
    };
    const cold = run();
    assert.deepEqual(cold, [
      'flake archive --no-update-lock-file --json',
      'store prefetch-file --unpack --name source --expected-hash locked-hash https://codeload.github.com/example/source/tar.gz/commit',
      'flake archive --no-update-lock-file --json',
      `copy --to file://${cache}?compression=zstd /nix/store/child`,
      'build --no-update-lock-file --no-link --inputs-from . nixpkgs#base16-schemes',
    ]);
    rmSync(join(directory, 'prefetched'));
    const warm = run();
    assert.deepEqual(warm.slice(cold.length), [
      `copy --all --from file://${cache}`,
      'flake archive --no-update-lock-file --json',
      cold.at(-1),
    ]);
    rmSync(join(directory, 'restored'));
    writeFileSync(join(directory, 'reject-cache'), '');
    assert.deepEqual(run().slice(warm.length), [
      `copy --all --from file://${cache}`,
      ...cold.slice(0, 3),
      cold.at(-1),
    ]);
  } finally {
    rmSync(directory, { recursive: true, force: true });
  }
});
