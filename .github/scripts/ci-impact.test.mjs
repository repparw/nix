import assert from 'node:assert/strict';
import test from 'node:test';
import { mkdtempSync, rmSync, writeFileSync } from 'node:fs';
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

test('unrelated service, AI and GUI changes do not run the persistence VM', () => {
  for (const path of ['modules/aspects/ai/codex.nix', 'modules/aspects/gui/browser.nix',
    'modules/aspects/services/hermes.nix', 'modules/_tests/free-model-watch.py']) {
    verify([path], { vm: false, groups: both });
  }
});

test('persistence, recovery, boot and CI infrastructure changes run the VM', () => {
  for (const path of ['modules/pi-image.nix', 'modules/aspects/persistence.nix', 'modules/_tests/host-persistence-vm.nix',
    'modules/_tests/host-persistence.nix', 'modules/_home-backup.nix',
    'modules/scripts/prepare-backup-exports.py', 'modules/scripts/backup/backup_tree.py',
    'modules/_tests/backup-exports.py',
    'modules/aspects/backup.nix', 'modules/hosts/pi.nix', 'modules/hosts/epsilon.nix',
    'modules/entities.nix', 'flake.lock', 'flake.nix', 'modules/checks.nix',
    '.github/workflows/ci.yml', '.github/workflows/revision-validation.yml',
    '.github/scripts/ci-impact.mjs']) {
    verify([path], { vm: true, groups: both });
  }
});

test('watcher tests run only for relevant changes', () => {
  for (const path of [
    'flake.lock', 'modules/aspects/upstream/watchers.json',
    '.github/scripts/upstream-publish.py', '.github/scripts/upstream-readiness.test.py', '.github/scripts/upstream_cleanup.py',
    'modules/aspects/upstream/tasks-org.nix', '.github/workflows/lock-update.yml',
    '.github/workflows/revision-validation.yml', '.github/scripts/ci-impact.mjs',
    '.github/scripts/extra-builds.mjs',
  ]) assert.equal(classifyChanges([path]).runUpstreamTests, true, path);
  for (const path of [
    'modules/aspects/gui/niri.nix', 'modules/aspects/services/hermes.nix',
    '.agents/skills/watch-upstream/SKILL.md', 'docs/runbooks/host-persistence.md',
  ]) assert.equal(classifyChanges([path]).runUpstreamTests, false, path);
  assert.equal(classifyChanges(null).runUpstreamTests, true);
  assert.equal(classifyChanges(['README.md'], 'push').runUpstreamTests, true);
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
  assert.equal(classifyChanges(changedPaths([{
    filename: 'docs/notes.md',
    previous_filename: 'infra/providers.tf',
    status: 'renamed',
  }])).runTofu, true);
  assert.equal(classifyChanges(changedPaths([{
    filename: 'infra/router/main.tf',
    previous_filename: 'modules/aspects/gui/browser.nix',
    status: 'renamed',
  }])).runTofu, true);
  assert.equal(classifyChanges(null).runTofu, true);
  assert.equal(classifyChanges(Array(300).fill('docs/notes.md')).runTofu, true);
  assert.equal(classifyChanges(['README.md'], 'push').runTofu, true);
  assert.equal(classifyChanges(['README.md'], 'workflow_dispatch').runTofu, true);
});

test('renames trigger checks for both the old and new file paths', () => {
  verify(changedPaths([{
    filename: 'modules/aspects/renamed.nix',
    previous_filename: 'modules/aspects/persistence.nix',
    status: 'renamed',
  }]), { vm: true, groups: both });
  verify(changedPaths([{
    filename: 'docs/renamed.md',
    previous_filename: 'modules/aspects/ai/codex.nix',
    status: 'renamed',
  }]), { vm: false, groups: both });
});

test('mixed diffs use the most conservative classification', () => {
  verify(['docs/notes.md', 'modules/aspects/persistence.nix'], { vm: true, groups: both });
  verify(['docs/notes.md', 'modules/aspects/ai/default.nix'], { vm: false, groups: both });
  verify(['docs/backup-notes.md', 'modules/aspects/ai/default.nix'], { vm: false, groups: both });
});

test('untrusted or incomplete comparisons never skip validation', () => {
  for (const files of [null, undefined, [], [''], [null], Array(300).fill('docs/notes.md')]) {
    verify(files, { vm: true, groups: both });
  }
  for (const event of ['push', 'workflow_dispatch', 'unknown']) {
    const result = classifyChanges(['README.md'], event);
    assert.equal(result.runPersistenceVm, true);
    assert.deepEqual(result.checkMatrix.include.map(g => g.group), both);
  }
});

const before = 'a'.repeat(40);
const after = 'b'.repeat(40);
const compareResponse = files => ({ status: 0, stdout: JSON.stringify({ files }) });
function detectFixture(eventName, event, response = compareResponse([])) {
  const dir = mkdtempSync(join(tmpdir(), 'impact-event-'));
  const calls = [];
  try {
    const eventPath = join(dir, 'event.json');
    writeFileSync(eventPath, JSON.stringify(event));
    const result = detect({
      eventName,
      eventPath,
      repo: 'repparw/nix',
      compare: (repository, base, head) => {
        calls.push({ repository, base, head });
        return response;
      },
    });
    return { result, calls };
  } finally {
    rmSync(dir, { recursive: true, force: true });
  }
}

test('push and manual runs skip comparison and run full validation', () => {
  for (const event of ['push', 'workflow_dispatch']) {
    const observed = detectFixture(event, { before, after });
    assert.deepEqual(observed.calls, []);
    assert.equal(observed.result.runPersistenceVm, true);
    assert.equal(observed.result.runTofu, true);
    assert.deepEqual(observed.result.checkMatrix.include.map(x => x.group), both);
  }
});

test('real pull request event JSON selects PR base/head, not push SHAs', () => {
  const event = { pull_request: { base: { sha: before }, head: { sha: after } } };
  const observed = detectFixture('pull_request', event, compareResponse([
    { filename: 'modules/aspects/services/hermes.nix', status: 'modified' },
  ]));
  assert.deepEqual(observed.calls, [{ repository: 'repparw/nix', base: before, head: after }]);
  assert.deepEqual(observed.result.checkMatrix.include.map(x => x.group), both);
});

test('pull request comparison failures fail closed', () => {
  const event = { pull_request: { base: { sha: before }, head: { sha: after } } };
  for (const response of [
    { status: 1, stderr: 'compare failed' },
    { status: 0, stdout: '{invalid-json' },
    compareResponse(Array.from({ length: 300 }, (_, n) => ({ filename: `docs/${n}.md` }))),
    compareResponse([]),
  ]) {
    const observed = detectFixture('pull_request', event, response);
    assert.equal(observed.result.runPersistenceVm, true);
    assert.equal(observed.result.runTofu, true);
  }
});
