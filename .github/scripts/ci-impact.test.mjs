import assert from 'node:assert/strict';
import test from 'node:test';
import { mkdtempSync, rmSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { changedPaths, classifyChanges, detect } from './ci-impact.mjs';

function verify(result, { vm, tofu }) {
  assert.equal(result.runPersistenceVm, vm);
  assert.equal(result.runTofu, tofu);
  assert.deepEqual(result.checkMatrix.include.map(g => g.group), ['lightweight', 'configuration']);
}

const full = { vm: true, tofu: true };
const regular = { vm: false, tofu: false };

test('documentation-only PRs select only formatting and documentation checks', () => {
  for (const paths of [['docs/guide.md', 'README.md'], ['AGENTS.md'], ['.agents/skills/example/SKILL.md']]) {
    const result = classifyChanges(paths);
    assert.equal(result.runPersistenceVm, false);
    assert.equal(result.runTofu, false);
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
    'infra/router/.terraform.lock.hcl', '.github/workflows/pr-title.yml', '.github/scripts/ci-impact.test.mjs',
  ]) verify(classifyChanges([path]), { vm: false, tofu: true });

  for (const path of [
    '.github/workflows/ci.yml', '.github/workflows/revision-validation.yml', '.github/scripts/ci-impact.mjs',
  ]) verify(classifyChanges([path]), full);
});

test('renaming a persistence input into infra selects both checks', () => {
  const paths = changedPaths([{
    filename: 'infra/router/main.tf',
    previous_filename: 'modules/aspects/persistence.nix',
  }]);
  verify(classifyChanges(paths), full);
  verify(classifyChanges(changedPaths([{ filename: 'docs/notes.md', previous_filename: 'modules/hosts/pi.nix' }])), regular);
});

test('incomplete comparisons and unknown events never skip validation', () => {
  for (const files of [null, [], [''], [null], Array(300).fill('README.md')]) {
    verify(classifyChanges(files), full);
  }
  verify(classifyChanges(['README.md'], 'unknown'), full);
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
    verify(observed.result, full);
  }
});

test('real pull request event JSON selects PR base/head, not push SHAs', () => {
  const event = { pull_request: { base: { sha: before }, head: { sha: after } } };
  const observed = detectFixture('pull_request', event, compareResponse([
    { filename: 'modules/aspects/services/hermes.nix', status: 'modified' },
  ]));
  assert.deepEqual(observed.calls, [{ repository: 'repparw/nix', base: before, head: after }]);
  verify(observed.result, regular);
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
    verify(observed.result, full);
  }
});
