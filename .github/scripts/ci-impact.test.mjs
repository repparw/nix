import assert from 'node:assert/strict';
import test from 'node:test';
import { execFileSync } from 'node:child_process';
import { mkdirSync, mkdtempSync, rmSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { changedPaths, classifyChanges, detect } from './ci-impact.mjs';

function verify(paths, { vm, groups }) {
  const result = classifyChanges(paths);
  assert.equal(result.runPersistenceVm, vm);
  assert.deepEqual(result.checkMatrix.include.map(g => g.group), groups);
}

const both = ['lightweight', 'configuration'];
test('documentation-only PRs select only formatting and documentation checks', () => {
  for (const paths of [['docs/runbooks/host-persistence.md', 'README.md'],
    ['docs/runbooks/monitoring.md'],
    ['AGENTS.md'], ['.agents/skills/verify-fleet-change/SKILL.md']]) {
    const result = classifyChanges(paths);
    assert.equal(result.runPersistenceVm, false);
    assert.equal(result.runTofu, false);
    assert.deepEqual(result.checkMatrix.include, [{ group: 'documentation', checks: 'formatting agent-docs' }]);
  }
});

test('agent skill scripts are not treated as documentation-only', () => {
  verify(['.agents/skills/verify-nixos-config/scripts/build.sh'],
    { vm: false, groups: both });
});

test('host, backup and unrelated workflow changes still run configuration checks without the VM', () => {
  for (const path of ['modules/hosts/pi.nix', 'modules/aspects/services/hermes.nix',
    'modules/_tests/host-persistence.nix', 'modules/aspects/backup.nix',
    'modules/scripts/prepare-backup-exports.py', 'modules/_tests/service-backup.py',
    '.github/workflows/pr-title.yml', '.github/workflows/lock-update.yml']) {
    verify([path], { vm: false, groups: both });
  }
});

test('the VM runs for persistence, dependencies and the jobs that run it', () => {
  for (const path of ['modules/aspects/persistence.nix', 'modules/_tests/host-persistence-vm.nix',
    'flake.lock', 'flake.nix', 'modules/checks.nix',
    '.github/workflows/ci.yml', '.github/workflows/revision-validation.yml',
    '.github/actions/nix-setup/action.yml', '.github/scripts/run-checks.sh',
    '.github/scripts/ci-impact.mjs']) {
    verify([path], { vm: true, groups: both });
  }
});

test('infra PRs keep OpenTofu and ingress drift without evaluating the configuration batch', () => {
  for (const paths of [
    ['infra/compute.tf'],
    ['infra/router/.terraform.lock.hcl', 'docs/router.md'],
    ['infra/cloudflare/services.auto.tfvars.json', 'README.md'],
  ]) {
    const impact = classifyChanges(paths);
    assert.equal(impact.runPersistenceVm, false);
    assert.equal(impact.runTofu, true);
    assert.deepEqual(impact.checkMatrix.include.map(g => g.group), ['lightweight']);
    const checks = impact.checkMatrix.include[0].checks.split(' ');
    for (const name of ['cloudflare-ingress-drift', 'formatting', 'agent-docs']) assert.ok(checks.includes(name));
  }
  for (const event of ['push', 'workflow_dispatch']) {
    assert.deepEqual(classifyChanges(['infra/compute.tf'], event), classifyChanges(null, event));
  }
  for (const path of ['modules/hosts/pi.nix', 'flake.lock', '.github/workflows/ci.yml']) {
    const impact = classifyChanges(['infra/compute.tf', path]);
    assert.equal(impact.runTofu, true);
    assert.deepEqual(impact.checkMatrix.include.map(g => g.group), both);
  }
});

test('OpenTofu validation runs only for relevant changes', () => {
  for (const path of [
    'infra/providers.tf', 'infra/cloudflare/versions.tf', 'infra/router/.terraform.lock.hcl',
    '.github/workflows/revision-validation.yml', '.github/workflows/ci.yml',
    '.github/scripts/ci-impact.mjs', '.github/scripts/ci-impact.test.mjs',
  ]) assert.equal(classifyChanges([path]).runTofu, true, path);
  for (const path of [
    'modules/aspects/gui/browser.nix', 'modules/aspects/services/hermes.nix',
    'flake.lock', 'docs/runbooks/host-persistence.md', 'README.md', 'AGENTS.md',
  ]) assert.equal(classifyChanges([path]).runTofu, false, path);
  assert.equal(classifyChanges(null).runTofu, true);
  assert.equal(classifyChanges(['README.md'], 'push').runTofu, true);
  assert.equal(classifyChanges(['README.md'], 'workflow_dispatch').runTofu, true);
});

test('mixed diffs use the most conservative classification', () => {
  verify(['docs/notes.md', 'modules/aspects/persistence.nix'], { vm: true, groups: both });
  verify(['docs/notes.md', 'modules/aspects/ai/default.nix'], { vm: false, groups: both });
  verify(['docs/backup-notes.md', 'modules/aspects/ai/default.nix'], { vm: false, groups: both });
});

test('untrusted or incomplete comparisons never skip validation', () => {
  for (const files of [null, undefined, [], [''], [null]]) {
    verify(files, { vm: true, groups: both });
  }
  for (const event of ['push', 'workflow_dispatch', 'unknown']) {
    const result = classifyChanges(['README.md'], event);
    assert.equal(result.runPersistenceVm, true);
    assert.deepEqual(result.checkMatrix.include.map(g => g.group), both);
  }
});

test('the merge diff includes both sides of renames and preserves unusual paths', t => {
  const cwd = mkdtempSync(join(tmpdir(), 'impact-'));
  t.after(() => rmSync(cwd, { recursive: true, force: true }));
  const git = (...args) => execFileSync('git', [
    '-c', 'user.name=CI', '-c', 'user.email=ci@example.org', '-c', 'commit.gpgsign=false',
    '-c', 'core.hooksPath=/dev/null', ...args,
  ], { cwd });
  git('init', '-q', '-b', 'main');
  for (const path of ['modules/aspects', 'infra', 'docs']) mkdirSync(join(cwd, path), { recursive: true });
  const old = ['infra/main.tf', 'modules/aspects/persistence.nix', 'modules/aspects/upstream/fix.nix'];
  mkdirSync(join(cwd, 'modules/aspects/upstream'));
  old.forEach(path => writeFileSync(join(cwd, path), path));
  git('add', '.');
  git('commit', '-qm', 'base');
  git('checkout', '-qb', 'feature');
  const moved = old.map(path => 'docs/renamed ' + path.split('/').at(-1) + '\n.md');
  old.forEach((path, i) => git('mv', path, moved[i]));
  git('commit', '-qm', 'rename');
  git('checkout', '-q', 'main');
  git('merge', '--no-ff', '-qm', 'merge', 'feature');

  const paths = changedPaths(cwd);
  assert.deepEqual(paths.sort(), [...old, ...moved].sort());
  const impact = detect('pull_request', cwd);
  assert.equal(impact.runPersistenceVm, true);
  assert.equal(impact.runTofu, true);
});

test('a complete local diff has no GitHub comparison limit', () => {
  const docs = Array.from({ length: 301 }, (_, i) => `docs/${i}.md`);
  assert.equal(classifyChanges(docs).runPersistenceVm, false);
  assert.equal(classifyChanges([...docs, 'infra/main.tf']).runTofu, true);
});

test('unavailable Git history and non-PR events run full validation', () => {
  for (const event of ['pull_request', 'push', 'workflow_dispatch']) {
    const result = detect(event, '/nonexistent');
    assert.equal(result.runPersistenceVm, true);
    assert.equal(result.runTofu, true);
    assert.deepEqual(result.checkMatrix.include.map(x => x.group), both);
  }
});
