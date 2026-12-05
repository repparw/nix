import assert from 'node:assert/strict';
import { mkdtempSync, readFileSync, writeFileSync, mkdirSync, rmSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join, resolve } from 'node:path';
import { spawnSync } from 'node:child_process';
import test from 'node:test';
import { classifyChanges } from './ci-impact.mjs';

const root = resolve(import.meta.dirname, '../..');
const workflow = readFileSync(join(root, '.github/workflows/ci.yml'), 'utf8');
const validation = readFileSync(join(root, '.github/workflows/revision-validation.yml'), 'utf8');
const upstreamWatch = readFileSync(join(root, '.github/workflows/upstream-watch.yml'), 'utf8');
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
  assert.match(validation, /gate:\n    if: always\(\)\n    needs: \[changes, checks, host-eval, persistence-vm, upstream-package-build, hermes-package-build\]/);
  assert.match(validation, /matrix: \$\{\{ fromJSON\(needs.changes.outputs.check_matrix\) \}\}/);
  assert.match(validation, /if: needs.changes.outputs.run_persistence_vm == 'true'/);
});

test('every checkout job verifies dispatch SHA before checking out the workflow SHA', () => {
  const jobs = validation.split(/^  [a-z-]+:\n/gm).slice(1).filter(job => job.includes('actions/checkout'));
  assert.equal(jobs.length, 6);
  for (const job of jobs) {
    assert.match(job, /if: inputs.expected_sha != ''/);
    assert.match(job, /EXPECTED_SHA: \$\{\{ inputs.expected_sha \}\}/);
    assert.ok(job.indexOf('test "$GITHUB_SHA" = "$EXPECTED_SHA"') < job.indexOf('actions/checkout'));
    assert.match(job, /ref: \$\{\{ (github.event.pull_request.head.sha \|\| )?github.sha \}\}/);
    const guard = job.match(/run: (test "\$GITHUB_SHA" = "\$EXPECTED_SHA")/)[1];
    for (const expected of ['reviewed-head', 'stale-head', '']) {
      const result = spawnSync('bash', ['-e', '-c', guard], {
        env: { ...process.env, GITHUB_SHA: 'reviewed-head', EXPECTED_SHA: expected },
      });
      assert.equal(result.status === 0, expected === 'reviewed-head');
    }
  }
  assert.match(workflow, /github.event_name == 'pull_request' && github.event.pull_request.number/);
  assert.match(workflow, /uses: \.\/\.github\/workflows\/revision-validation\.yml/);
  assert.match(workflow, /expected_sha: \$\{\{ github\.event_name == 'workflow_dispatch' && inputs\.expected_sha \|\| '' \}\}/);
  assert.match(validation, /workflow_call:/);
  assert.match(validation, /expected_sha:[\s\S]*required: false[\s\S]*type: string/);
  assert.match(workflow, /cancel-in-progress: \$\{\{ github.event_name != 'push' \}\}/);
  assert.match(workflow, /\|\| github.run_id/);
});

test('all host evaluations share one runner, and failed lock updates do not wake the watcher', () => {
  assert.match(validation, /name: host-eval \(fleet, stubbed\)/);
  assert.match(validation, /CI_CHECKS: alpha pi epsilon/);
  assert.doesNotMatch(validation, /matrix:\\n        host: \[alpha, pi, epsilon\]/);
  assert.match(upstreamWatch, /if: github.event_name != 'workflow_run' \|\| github.event.workflow_run.conclusion == 'success'/);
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

test('offline preparation requires a nonempty cache directory argument', () => {
  const script = join(root, '.github/scripts/prepare-offline-eval.sh');
  for (const args of [[], ['']]) {
    const result = spawnSync('bash', [script, ...args], { encoding: 'utf8' });
    assert.notEqual(result.status, 0);
    assert.match(result.stderr, /cache directory argument is required/);
  }
});

test('offline preparation falls back to locked GitHub and tarball archives and reuses cached inputs', () => {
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
      nixpkgs: { locked: { type: 'tarball', url: 'https://releases.nixos.org/nixos/unstable/nixos-26.11pre123.abcdef/nixexprs.tar.zst', narHash: 'tarball-hash' } },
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
      'store prefetch-file --unpack --name source --expected-hash tarball-hash https://releases.nixos.org/nixos/unstable/nixos-26.11pre123.abcdef/nixexprs.tar.zst',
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
      ...cold.slice(0, -2),
      cold.at(-1),
    ]);
  } finally {
    rmSync(directory, { recursive: true, force: true });
  }
});

test('docs-only PRs skip the workflow watcher tests but code changes retain them', () => {
  const watcherGroup = validation.match(/name: Test upstream watcher predicates and publication lifecycle\n\s+if: matrix.group == '([^']+)'/)[1];
  const runsWatcher = paths => classifyChanges(paths).checkMatrix.include.some(g => g.group === watcherGroup);
  assert.equal(runsWatcher(['docs/hosts.md', 'README.md']), false);
  for (const path of ['.github/scripts/upstream-plan.py', '.github/workflows/revision-validation.yml', 'flake.lock']) {
    assert.equal(runsWatcher([path]), true, path);
  }
});

test('atomic package validation reads the PR head and includes bundled ARM validation', () => {
  const job = validation.split('  upstream-package-build:')[1].split('\n  hermes-package-build:')[0];
  assert.match(job, /ref: \$\{\{ github.event.pull_request.head.sha \|\| github.sha \}\}/);
  assert.match(job, /contains\(inputs.upstream_watcher, 't3code-split'\) \|\| inputs.upstream_watcher == 'automation\/atomic-cleanup'/);
  assert.match(job, /"architecture":"arm","runner":"ubuntu-24.04-arm"/);
  const script = job.split('        run: |\n')[1].replace(/^          /gm, '');
  const directory = mkdtempSync(join(tmpdir(), 'atomic-package-test-'));
  try {
    const run = (cmd, args) => {
      const result = spawnSync(cmd, args, { cwd: directory, encoding: 'utf8' });
      assert.equal(result.status, 0, result.stderr);
      return result.stdout.trim();
    };
    run('git', ['init', '-b', 'main']);
    run('git', ['config', 'user.name', 'fixture']);
    run('git', ['config', 'user.email', 'fixture@example.test']);
    run('git', ['commit', '--allow-empty', '-m', 'base']);
    run('git', ['switch', '-c', 'candidate']);
    run('git', ['commit', '--allow-empty', '-m', 'fix(upstream): updated lock (t3code-split,qbittorrent)']);
    const head = run('git', ['rev-parse', 'HEAD']);
    run('git', ['switch', 'main']);
    run('git', ['merge', '--no-ff', 'candidate', '-m', 'Merge candidate into main']);
    mkdirSync(join(directory, 'bin'));
    const bash = spawnSync('bash', ['-c', 'command -v bash'], { encoding: 'utf8' }).stdout.trim();
    writeFileSync(join(directory, 'bin/python3'), `#!${bash}\nprintf '%s\\n' "$*" >> calls\n`, { mode: 0o755 });
    const validate = architecture => spawnSync('bash', ['-euo', 'pipefail', '-c', script], {
      cwd: directory, encoding: 'utf8',
      env: { ...process.env, PATH: `${join(directory, 'bin')}:${process.env.PATH}`, WATCHERS: 'automation/atomic-cleanup', ARCHITECTURE: architecture },
    });
    assert.notEqual(validate('x86').status, 0, 'a synthetic merge message must fail closed');
    run('git', ['checkout', '--detach', head]);
    assert.equal(validate('x86').status, 0);
    assert.equal(validate('arm').status, 0);
    assert.deepEqual(readFileSync(join(directory, 'calls'), 'utf8').trim().split('\n'), [
      '.github/scripts/upstream-validate.py t3code-split --architecture x86',
      '.github/scripts/upstream-validate.py qbittorrent --architecture x86',
      '.github/scripts/upstream-validate.py t3code-split --architecture arm',
    ]);
  } finally {
    rmSync(directory, { recursive: true, force: true });
  }
});

test('CI daemon publishing does not embed signing keys', () => {
  assert.doesNotMatch(workflow + validation + upstreamWatch, /CACHIX_SIGNING_KEY|signingKey/);
  assert.doesNotMatch(workflow, /secrets: inherit/);
  assert.match(workflow, /CACHIX_AUTH_TOKEN/);
  assert.match(validation, /workflow_call:/);
});

test('every building job publishes through the daemon with the same trust gate', () => {
  const section = (name, next) => validation.split(`  ${name}:`)[1].split(`\n  ${next}:`)[0];
  for (const [name, next] of [
    ['checks', 'host-eval'],
    ['persistence-vm', 'upstream-package-build'],
    ['upstream-package-build', 'hermes-package-build'],
    ['hermes-package-build', 'gate'],
  ]) {
    const step = section(name, next).split('      - uses: cachix/cachix-action@')[1];
    assert.match(step, /skipPush: \$\{\{ github\.actor == 'dependabot\[bot\]' \|\| \(github\.event_name == 'pull_request' && github\.event\.pull_request\.head\.repo\.full_name != github\.repository\) \}\}/, name);
    assert.match(step, /useDaemon: true/, name);
    assert.match(step, /authToken: \$\{\{ secrets\.CACHIX_AUTH_TOKEN \}\}/, name);
  }
  const watcher = upstreamWatch.split('      - uses: cachix/cachix-action@')[1];
  assert.doesNotMatch(watcher, /skipPush/);
  assert.match(watcher, /useDaemon: true/);
  assert.match(watcher, /authToken: \$\{\{ secrets\.CACHIX_AUTH_TOKEN \}\}/);
});

