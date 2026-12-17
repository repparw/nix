import assert from 'node:assert/strict';
import test from 'node:test';
import { analyzeDiff, findCommentInLine, formatWarning, isIgnoredFile, testSummary } from './pr-feedback.mjs';

test('ignores generated, encrypted, lock, and markdown files', () => {
  for (const file of [
    'flake.nix',
    'flake.lock',
    'README.md',
    '.agents/skills/watch-upstream/SKILL.md',
    'secrets/alpha.sops.yaml',
    'modules/aspects/upstream/watchers.json',
    'infra/.terraform.lock.hcl',
  ]) {
    assert.equal(isIgnoredFile(file), true, file);
  }
  for (const file of [
    'modules/aspects/ai/opencode.nix',
    'modules/aspects/upstream/wpaperd-fix.nix',
    '.github/workflows/ci.yml',
    '.github/scripts/ci-impact.mjs',
  ]) {
    assert.equal(isIgnoredFile(file), false, file);
  }
});

test('flags new comments in nix, shell, python, yaml, and js including upstream/', () => {
  assert.equal(findCommentInLine('modules/aspects/ai/opencode.nix', '  # stale workaround'), '# stale workaround');
  assert.equal(findCommentInLine('modules/aspects/upstream/foo.nix', '  # https://github.com/org/repo/pull/1'), '# https://github.com/org/repo/pull/1');
  assert.equal(findCommentInLine('modules/aspects/ai/opencode.nix', '  /* block comment */'), '/* block comment */');
  assert.equal(findCommentInLine('modules/aspects/ai/opencode.nix', '  enable = true; # trailing note'), '# trailing note');
  assert.equal(findCommentInLine('modules/checks.nix', "  x = lib.foldl' f init list; # trailing note"), '# trailing note');
  assert.equal(findCommentInLine('.github/scripts/foo.mjs', '  // narration'), '// narration');
  assert.equal(findCommentInLine('.github/scripts/foo.mjs', '  const x = 1; // inline'), '// inline');
});

test('skips shebangs, strings, globs, regex literals, shell expansion, URLs, and pinned action tags', () => {
  assert.equal(findCommentInLine('modules/scripts/foo.sh', '#!/usr/bin/env bash'), null);
  assert.equal(findCommentInLine('modules/scripts/foo.sh', 'echo "$# ${#arr[@]}"'), null);
  assert.equal(findCommentInLine('modules/aspects/ai/opencode.nix', 'color = "#ff00aa";'), null);
  assert.equal(findCommentInLine('modules/aspects/ai/opencode.nix', 'url = "https://example.com/#section";'), null);
  assert.equal(findCommentInLine('modules/checks.nix', '  actionlint -shellcheck= .github/workflows/*.yml'), null);
  assert.equal(findCommentInLine('modules/aspects/upstream/t3code-bump.nix', '  patchShebangs apps/*/node_modules'), null);
  assert.equal(findCommentInLine('modules/aspects/obsidian.nix', '  - /.git/**'), null);
  assert.equal(findCommentInLine('.github/scripts/foo.mjs', 'const u = "https://example.com//path";'), null);
  assert.equal(findCommentInLine('modules/_tests/fleet-failed-units.mjs', 'assert.match(allCalls, /https:\\/\\/home\\.repparw\\.com\\//);'), null);
  assert.equal(
    findCommentInLine('.github/workflows/ci.yml', '      - uses: actions/checkout@3d3c42e5aac5ba805825da76410c181273ba90b1 # v7'),
    null,
  );
  assert.equal(
    findCommentInLine('.github/workflows/ci.yml', '  # Ordinary PR/push runs get compact titles.'),
    '# Ordinary PR/push runs get compact titles.',
  );
});

test('reports test changes and collapses adjacent comments at their new line numbers', () => {
  const diff = [
    'diff --git a/flake.nix b/flake.nix',
    '+++ b/flake.nix',
    '@@ -1,0 +1,1 @@',
    '+# DO-NOT-EDIT.',
    'diff --git a/modules/aspects/ai/opencode.nix b/modules/aspects/ai/opencode.nix',
    '+++ b/modules/aspects/ai/opencode.nix',
    '@@ -55,0 +56,5 @@',
    '+            # line one of block',
    '+            # line two of block',
    '+            enable = true;',
    '+            # standalone note',
    '+  checks.example = pkgs.runCommand "example" {} "touch $out";',
    'diff --git a/test_example.py b/test_example.py',
    '--- /dev/null',
    '+++ b/test_example.py',
    '@@ -0,0 +1,2 @@',
    '+def test_example():',
    '+    assert example()',
    'diff --git a/modules/_tests/old.mjs b/modules/_tests/old.mjs',
    '--- a/modules/_tests/old.mjs',
    '+++ /dev/null',
    '@@ -1 +0,0 @@',
    "-test('old', run);",
  ].join('\n');

  const { findings, tests } = analyzeDiff(diff);
  assert.deepEqual(tests, { newFiles: ['test_example.py'], added: 3, removed: 1, addedCases: 2, removedCases: 1 });
  assert.match(testSummary(tests), /test_example\.py/);
  assert.deepEqual(findings, [
    { file: 'modules/aspects/ai/opencode.nix', line: 56, endLine: 57, lineCount: 2, comment: '# line one of block' },
    { file: 'modules/aspects/ai/opencode.nix', line: 59, endLine: 59, lineCount: 1, comment: '# standalone note' },
  ]);
  assert.match(
    formatWarning(findings[0]),
    /^::warning file=modules\/aspects\/ai\/opencode\.nix,line=56,endLine=57,title=New comment::New comment added \(2 lines\): # line one of block/,
  );
  assert.match(
    formatWarning(findings[1]),
    /^::warning file=modules\/aspects\/ai\/opencode\.nix,line=59,title=New comment::New comment added: # standalone note/,
  );
});
