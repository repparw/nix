import assert from 'node:assert/strict';
import { mkdtempSync, mkdirSync, readFileSync, writeFileSync, rmSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join, resolve } from 'node:path';
import { spawnSync } from 'node:child_process';
import test from 'node:test';

const root = resolve(import.meta.dirname, '../..');

function publish({ failure = '', omit = '', malformed = false, manifest = true, paths } = {}) {
  const dir = mkdtempSync(join(tmpdir(), 'main-packages-test-'));
  try {
    mkdirSync(join(dir, 'bin'));
    mkdirSync(join(dir, 'ci-logs'));
    const result = (type, cacheStatus, path) => ({ type, cacheStatus, success: true, outputs: { out: path } });
    if (manifest) writeFileSync(join(dir, 'ci-logs/packages.json'), malformed ? '{' : JSON.stringify({ results: paths ? paths.map(p => result('BUILD', undefined, p)) : [
      result('BUILD', undefined, '/nix/store/safe'),
      result('BUILD', undefined, '/nix/store/system'),
      result('EVAL', 'cached', '/nix/store/remote'),
      result('EVAL', 'local', '/nix/store/local'),
    ] }));
    const bash = spawnSync('bash', ['-c', 'command -v bash'], { encoding: 'utf8' }).stdout.trim();
    writeFileSync(join(dir, 'bin/nix-store'), `#!${bash}
[[ "$1" == --query ]] || exit 1
query=$2
shift 2
echo "$query $*" >> queries
for path in "$@"; do
  [[ "$query:$path" != "$OMIT" ]] || continue
  echo "$path"
  case "$query:$path" in
    --requisites:/nix/store/system) echo /nix/store/vault.sops.yaml ;;
    --requisites:/nix/store/short) echo /nix/store/vault.sops.yml ;;
    --referrers-closure:/nix/store/vault.sops.yaml) echo /nix/store/system ;;
    --referrers-closure:/nix/store/vault.sops.yml) echo /nix/store/short ;;
  esac
done
[[ "$FAILURE" != "$query" ]]
`, { mode: 0o755 });
    writeFileSync(join(dir, 'bin/nix'), `#!${bash}
echo "$*" >> shells
[[ "$1 $2 $3 $4" == "shell .#cachix --no-update-lock-file --command" ]] || exit 1
shift 4
exec "$@"
`, { mode: 0o755 });
    writeFileSync(join(dir, 'bin/cachix'), `#!${bash}
echo "$*" >> calls
[[ "$FAILURE" != upload ]]
`, { mode: 0o755 });
    const run = spawnSync('bash', [join(root, '.github/scripts/publish-main-packages.sh')], {
      cwd: dir, encoding: 'utf8', env: { ...process.env, FAILURE: failure, OMIT: omit,
        CACHIX_AUTH_TOKEN: 'test-token', PATH: `${join(dir, 'bin')}:${process.env.PATH}` },
    });
    const read = name => { try { return readFileSync(join(dir, name), 'utf8'); } catch { return ''; } };
    return { ...run, calls: read('calls'), queries: read('queries'), shells: read('shells') };
  } finally { rmSync(dir, { recursive: true, force: true }); }
}

test('publishing only sends local successful outputs with vault-free closures', () => {
  const run = publish();
  assert.equal(run.status, 0, run.stderr);
  assert.equal(run.calls.trim(), 'push repparw /nix/store/local /nix/store/safe');
  assert.doesNotMatch(run.stdout + run.stderr, /test-token/);
});

test('invalid results, failed closure inspection and upload errors fail publishing', () => {
  assert.notEqual(publish({ malformed: true }).status, 0);
  for (const failure of ['--requisites', '--referrers-closure']) {
    const run = publish({ failure });
    assert.notEqual(run.status, 0);
    assert.equal(run.shells, '');
  }
  assert.notEqual(publish({ failure: 'upload' }).status, 0);
});

test('successful closure queries must account for every requested root', () => {
  const clean = '/nix/store/safe';
  const vault = '/nix/store/vault.sops.yaml';
  for (const [omit, paths] of [
    [`--requisites:${vault}`, [vault]],
    [`--requisites:${vault}`, [clean, vault]],
    [`--referrers-closure:${vault}`, [clean, '/nix/store/system']],
    [`--referrers-closure:${vault}`, [clean, '/nix/store/system', '/nix/store/short']],
  ]) {
    const run = publish({ omit, paths });
    assert.notEqual(run.status, 0, omit);
    assert.match(run.stderr, /incomplete closure/i);
    assert.equal(run.shells, '');
    assert.equal(run.calls, '');
  }
});

test('a missing manifest fails rather than silently skipping publication', () => {
  const run = publish({ manifest: false });
  assert.notEqual(run.status, 0);
  assert.equal(run.calls, '');
});

test('clean outputs share a closure query and empty uploads skip the Cachix shell', () => {
  const clean = publish({ paths: ['/nix/store/b', '/nix/store/a', '/nix/store/b'] });
  assert.equal(clean.status, 0, clean.stderr);
  assert.equal(clean.queries, '--requisites /nix/store/a /nix/store/b\n');
  assert.equal(clean.calls.trim(), 'push repparw /nix/store/a /nix/store/b');
  for (const paths of [[], ['/nix/store/system', '/nix/store/short']]) {
    const skipped = publish({ paths });
    assert.equal(skipped.status, 0, skipped.stderr);
    assert.equal(skipped.shells, '');
    if (!paths.length) assert.equal(skipped.queries, '');
  }
});

test('mixed outputs use one reverse query and exclude vault roots themselves', () => {
  const run = publish({ paths: [
    '/nix/store/safe', '/nix/store/system', '/nix/store/short', '/nix/store/vault.sops.yml',
  ] });
  assert.equal(run.status, 0, run.stderr);
  assert.equal(run.calls.trim(), 'push repparw /nix/store/safe');
  assert.deepEqual(run.queries.trim().split('\n').map(q => q.split(' ')[0]),
    ['--requisites', '--referrers-closure']);
});

test('aliases and multi-line outputs fail before publication', () => {
  for (const path of ['result', '/nix/store/system/bin', '/nix/store/system\n/nix/store/safe']) {
    const run = publish({ paths: [path] });
    assert.notEqual(run.status, 0);
    assert.equal(run.shells, '');
  }
});

test('main-packages push trigger excludes non-package module paths after modules/**', () => {
  const workflow = readFileSync(join(root, '.github/workflows/main-packages.yml'), 'utf8');
  const block = workflow.match(/^  push:\n(?:    .*\n)*?    paths:\n((?:      - .*\n)+)/m);
  assert.ok(block, 'expected on.push.paths block');
  const paths = [...block[1].matchAll(/^      - ['"]?([^'"\n]+)['"]?$/gm)].map(m => m[1]);
  const modulesIndex = paths.indexOf('modules/**');
  assert.notEqual(modulesIndex, -1, 'expected modules/** in on.push.paths');
  for (const exclusion of [
    '!modules/_tests/**',
    '!modules/checks.nix',
    '!modules/git-hooks.nix',
    '!modules/flake-file.nix',
  ]) {
    const index = paths.indexOf(exclusion);
    assert.ok(index > modulesIndex, `expected ${exclusion} after modules/**`);
  }
});
