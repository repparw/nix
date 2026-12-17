import assert from 'node:assert/strict';
import { mkdtempSync, readFileSync, rmSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { spawnSync } from 'node:child_process';
import { fileURLToPath } from 'node:url';
import test from 'node:test';
import {
  analyzeDiff,
  findCommentInLine,
  formatWarning,
  formatWarnings,
  isIgnoredFile,
  testSummary,
} from './pr-feedback.mjs';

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

test('flags new comments in nix, shell, python, yaml, hcl, css, and js including upstream/', () => {
  assert.equal(findCommentInLine('modules/aspects/ai/opencode.nix', '  # stale workaround'), '# stale workaround');
  assert.equal(findCommentInLine('modules/aspects/upstream/foo.nix', '  # https://github.com/org/repo/pull/1'), '# https://github.com/org/repo/pull/1');
  assert.equal(findCommentInLine('modules/aspects/ai/opencode.nix', '  /* block comment */'), '/* block comment */');
  assert.equal(findCommentInLine('modules/aspects/ai/opencode.nix', '  /*compact*/'), '/*compact*/');
  assert.equal(findCommentInLine('modules/aspects/ai/opencode.nix', '  enable = true; # trailing note'), '# trailing note');
  assert.equal(findCommentInLine('modules/checks.nix', "  x = lib.foldl' f init list; # trailing note"), '# trailing note');
  assert.equal(findCommentInLine('.github/scripts/foo.mjs', '  // narration'), '// narration');
  assert.equal(findCommentInLine('.github/scripts/foo.mjs', '  /** jsdoc */'), '/** jsdoc */');
  assert.equal(findCommentInLine('.github/scripts/foo.mjs', '  const x = 1; // inline'), '// inline');
  assert.equal(findCommentInLine('infra/main.tf', '  // hcl slash'), '// hcl slash');
  assert.equal(findCommentInLine('infra/main.tf', '  /* hcl block */'), '/* hcl block */');
  assert.equal(findCommentInLine('web/style.css', '  /* css block */'), '/* css block */');
  assert.equal(findCommentInLine('Makefile', '# makefile note'), '# makefile note');
  assert.equal(
    findCommentInLine('.github/workflows/ci.yml', '      - uses: actions/checkout@3d3c42e5aac5ba805825da76410c181273ba90b1 # v7 extra note'),
    '# v7 extra note',
  );
});

test('skips shebangs, strings, globs, regex literals, shell expansion, URLs, plain extensionless files, and pinned action tags', () => {
  assert.equal(findCommentInLine('modules/scripts/foo.sh', '#!/usr/bin/env bash'), null);
  assert.equal(findCommentInLine('modules/scripts/foo.sh', 'echo "$# ${#arr[@]}"'), null);
  assert.equal(findCommentInLine('modules/aspects/ai/opencode.nix', 'color = "#ff00aa";'), null);
  assert.equal(findCommentInLine('modules/aspects/ai/opencode.nix', 'url = "https://example.com/#section";'), null);
  assert.equal(findCommentInLine('modules/checks.nix', '  actionlint -shellcheck= .github/workflows/*.yml'), null);
  assert.equal(findCommentInLine('modules/aspects/upstream/t3code-bump.nix', '  patchShebangs apps/*/node_modules'), null);
  assert.equal(findCommentInLine('modules/aspects/obsidian.nix', '  - /.git/**'), null);
  assert.equal(findCommentInLine('modules/aspects/obsidian.nix', '  /*/foo'), null);
  assert.equal(findCommentInLine('web/style.css', '  // not a css comment'), null);
  assert.equal(findCommentInLine('LICENSE', '# not a script'), null);
  assert.equal(findCommentInLine('.github/scripts/foo.mjs', 'const u = "https://example.com//path";'), null);
  assert.equal(findCommentInLine('modules/_tests/fleet-failed-units.mjs', 'assert.match(allCalls, /https:\\/\\/home\\.repparw\\.com\\//);'), null);
  assert.equal(
    findCommentInLine('.github/workflows/ci.yml', '      - uses: actions/checkout@3d3c42e5aac5ba805825da76410c181273ba90b1 # v7'),
    null,
  );
  assert.equal(
    findCommentInLine('.github/workflows/ci.yml', '      - uses: actions/checkout@3d3c42e5aac5ba805825da76410c181273ba90b1 # v4.2.1'),
    null,
  );
  assert.equal(
    findCommentInLine('.github/workflows/ci.yml', '  # Ordinary PR/push runs get compact titles.'),
    '# Ordinary PR/push runs get compact titles.',
  );
});

test('reports test changes including modules/checks.nix entries, quoted paths, and collapses adjacent comments', () => {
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
    'diff --git a/modules/checks.nix b/modules/checks.nix',
    '+++ b/modules/checks.nix',
    '@@ -100,0 +101,2 @@',
    '+          new-check = pkgs.runCommand "check-new" {} "touch $out";',
    '+          helperBinding = 1;',
    'diff --git "a/dir/my file.nix" "b/dir/my file.nix"',
    '--- "a/dir/my file.nix"',
    '+++ "b/dir/my file.nix"',
    '@@ -0,0 +1,1 @@',
    '+# quoted path note',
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
    "-test.skip('old', run);",
  ].join('\n');

  const { findings, tests } = analyzeDiff(diff);
  assert.deepEqual(tests, { newFiles: ['test_example.py'], added: 5, removed: 1, addedCases: 3, removedCases: 1 });
  assert.match(testSummary(tests), /test_example\.py/);
  assert.deepEqual(findings, [
    { file: 'modules/aspects/ai/opencode.nix', line: 56, endLine: 57, lineCount: 2, comment: '# line one of block' },
    { file: 'modules/aspects/ai/opencode.nix', line: 59, endLine: 59, lineCount: 1, comment: '# standalone note' },
    { file: 'dir/my file.nix', line: 1, endLine: 1, lineCount: 1, comment: '# quoted path note' },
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

test('escapes annotation property delimiters and caps emitted warnings', () => {
  const warning = formatWarning({
    file: 'modules/foo,bar:baz.nix',
    line: 3,
    comment: '# note 100%',
  });
  assert.match(warning, /^::warning file=modules\/foo%2Cbar%3Abaz\.nix,line=3,title=New comment::.*100%25/);

  const many = Array.from({ length: 12 }, (_, i) => ({
    file: `a${i}.nix`,
    line: 1,
    endLine: 1,
    lineCount: 1,
    comment: `# note ${i}`,
  }));
  const warnings = formatWarnings(many, 10);
  assert.equal(warnings.length, 10);
  assert.match(warnings[9], /^::warning title=New comments truncated::3 additional new comment finding\(s\) omitted/);
});

test('CLI runs git diff end-to-end and writes annotations and step summary', () => {
  const dir = mkdtempSync(join(tmpdir(), 'pr-feedback-test-'));
  const summaryPath = join(dir, 'summary.md');
  try {
    const git = (...args) => {
      const r = spawnSync('git', args, { cwd: dir, encoding: 'utf8' });
      assert.equal(r.status, 0, r.stderr);
    };
    git('init', '-b', 'main');
    git('config', 'user.email', 'test@example.com');
    git('config', 'user.name', 'Test');
    writeFileSync(join(dir, 'base.nix'), '{ }\n');
    git('add', 'base.nix');
    git('commit', '-m', 'base');
    git('checkout', '-b', 'pr');
    writeFileSync(join(dir, 'base.nix'), '{ # new note\n}\n');
    writeFileSync(join(dir, 'sample.test.mjs'), 'test("ok", () => {});\n');
    git('add', '.');
    git('commit', '-m', 'pr');

    const scriptPath = fileURLToPath(new URL('./pr-feedback.mjs', import.meta.url));
    const res = spawnSync(process.execPath, [scriptPath, 'main', 'HEAD'], {
      cwd: dir,
      encoding: 'utf8',
      env: { ...process.env, GITHUB_STEP_SUMMARY: summaryPath },
    });
    assert.equal(res.status, 0, res.stderr);
    assert.match(res.stdout, /::warning file=base\.nix,line=1,title=New comment::New comment added: # new note/);
    const summary = readFileSync(summaryPath, 'utf8');
    assert.match(summary, /### Test changes/);
    assert.match(summary, /sample\.test\.mjs/);
    assert.match(summary, /### New comments detected/);
    assert.match(summary, /`base\.nix:1`/);
  } finally {
    rmSync(dir, { recursive: true, force: true });
  }
});
