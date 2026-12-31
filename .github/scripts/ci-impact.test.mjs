import assert from 'node:assert/strict';
import test from 'node:test';
import { execFileSync } from 'node:child_process';
import { mkdirSync, mkdtempSync, rmSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { changedPaths, classifyChanges, detect } from './ci-impact.mjs';

function verify(result, { vm, tofu }) {
  assert.equal(result.runPersistenceVm, vm);
  assert.deepEqual(result.checkMatrix.include.filter(g => g.tofu).map(g => g.group), tofu ? ['lightweight'] : []);
  assert.deepEqual(result.checkMatrix.include.map(g => g.group), ['lightweight', 'configuration']);
}

const full = { vm: true, tofu: true };
const regular = { vm: false, tofu: false };

test('documentation-only PRs select only formatting and documentation checks', () => {
  for (const paths of [['docs/guide.md', 'README.md'], ['AGENTS.md'], ['.agents/skills/example/SKILL.md']]) {
    const result = classifyChanges(paths);
    assert.equal(result.runPersistenceVm, false);
    assert.deepEqual(result.checkMatrix.include, [{ group: 'documentation', checks: 'formatting agent-docs' }]);
  }
});

test('mixed PRs select the VM and OpenTofu independently', () => {
  for (const path of [
    '.agents/skills/example/build.sh', 'modules/hosts/pi.nix',
    'modules/_tests/host-persistence.nix', 'modules/aspects/backup.nix',
  ]) verify(classifyChanges(['README.md', path]), regular);

  for (const path of [
    'modules/aspects/persistence.nix', 'modules/_tests/host-persistence-vm.nix',
    'flake.lock', 'flake.nix', 'modules/checks.nix',
    '.github/actions/nix-setup/action.yml', '.github/scripts/run-checks.sh',
  ]) verify(classifyChanges([path]), { vm: true, tofu: false });

  for (const path of [
    '.github/workflows/pr-title.yml', '.github/scripts/ci-impact.test.mjs',
  ]) verify(classifyChanges([path]), { vm: false, tofu: true });

  for (const path of [
    '.github/workflows/ci.yml', '.github/workflows/revision-validation.yml', '.github/scripts/ci-impact.mjs',
  ]) verify(classifyChanges([path]), full);
});

test('infra PRs keep OpenTofu and ingress drift without evaluating the configuration batch', () => {
  for (const paths of [
    ['infra/compute.tf'],
    ['infra/router/.terraform.lock.hcl', 'docs/router.md'],
    ['infra/cloudflare/services.auto.tfvars.json', 'README.md'],
  ]) {
    const impact = classifyChanges(paths);
    assert.equal(impact.runPersistenceVm, false);
    assert.deepEqual(impact.checkMatrix.include.map(g => g.group), ['lightweight', 'opentofu']);
    assert.deepEqual(impact.checkMatrix.include.filter(g => g.tofu), [{ group: 'opentofu', tofu: true }]);
    const checks = impact.checkMatrix.include[0].checks.split(' ');
    for (const name of ['cloudflare-ingress-drift', 'formatting', 'agent-docs']) assert.ok(checks.includes(name));
  }
  for (const event of ['push', 'workflow_dispatch']) {
    assert.deepEqual(classifyChanges(['infra/compute.tf'], event), classifyChanges(null, event));
  }
  for (const path of ['modules/hosts/pi.nix', 'flake.lock', '.github/workflows/ci.yml']) {
    verify(classifyChanges(['infra/compute.tf', path]), { vm: path !== 'modules/hosts/pi.nix', tofu: true });
  }
});

test('incomplete diffs and unknown events never skip validation', () => {
  for (const files of [null, [], [''], [null]]) {
    verify(classifyChanges(files), full);
  }
  verify(classifyChanges(['README.md'], 'unknown'), full);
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
  verify(detect('pull_request', cwd), full);
});

test('a complete local diff has no GitHub comparison limit', () => {
  const docs = Array.from({ length: 301 }, (_, i) => `docs/${i}.md`);
  assert.equal(classifyChanges(docs).runPersistenceVm, false);
  assert.ok(classifyChanges([...docs, 'infra/main.tf']).checkMatrix.include.some(g => g.tofu));
});

test('unavailable Git history and non-PR events run full validation', () => {
  for (const event of ['pull_request', 'push', 'workflow_dispatch']) {
    verify(detect(event, '/nonexistent'), full);
  }
});
