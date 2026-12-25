import { appendFileSync, readFileSync } from 'node:fs';

const testFile = /(^|\/)(_?tests?\/|test_[^/]+\.py$)|\.(test|spec|tftest)\.\w+$|^modules\/checks\.nix$/;
const testCase = /^\s*(?:(?:async )?def test_\w+\s*\(|(?:test|it)(?:\.(?:skip|only|todo|each))?\s*\(|run\s+"[^"]+"\s*\{)/;
const ignored = /(^|\/)(flake\.nix|\.terraform\.lock\.hcl)$|\.(md|json|lock|sops\.yaml)$/;
const newFiles = [];
const added = { lines: 0, cases: 0 };
const removed = { lines: 0, cases: 0 };
let before, after, inHunk;

for (const raw of readFileSync(0, 'utf8').split('\n')) {
  if (raw.startsWith('diff --git ')) {
    before = after = undefined;
    inHunk = false;
  } else if (raw.startsWith('@@ ')) {
    inHunk = true;
  } else if (!inHunk) {
    const path = raw.slice(4).trim().replace(/^"|"$/g, '').replace(/\\(["\\])/g, '$1');
    if (raw.startsWith('--- ')) before = path;
    if (raw.startsWith('+++ ')) {
      after = path;
      if (before === '/dev/null' && testFile.test(after) && !ignored.test(after)) newFiles.push(after);
    }
  } else if (raw.startsWith('+') || raw.startsWith('-')) {
    const plus = raw[0] === '+';
    const file = plus ? after : before;
    if (!file || ignored.test(file)) continue;

    const content = raw.slice(1);
    const check = (file.endsWith('.nix') && /^\s*checks\.(?:[\w-]+|"[^"]+")\s*=/.test(content))
      || (file === 'modules/checks.nix' && /^\s*(?:[a-zA-Z][\w-]*|"[^"]+")\s*=/.test(content));
    if (check || testFile.test(file)) {
      const count = plus ? added : removed;
      count.lines++;
      if (check || testCase.test(content)) count.cases++;
    }
  }
}

const summary = [];
const code = value => '`' + value.replaceAll('`', "'") + '`';
if (added.lines || removed.lines) {
  summary.push(
    '### Test changes', '',
    `Estimated cases and checks **+${added.cases} / −${removed.cases}** · Test lines **+${added.lines} / −${removed.lines}** · New test files **${newFiles.length}**`,
    ...newFiles.map(file => `- ${code(file)}`), '',
    'Keep tests for consequential regressions that existing checks miss. Extend existing coverage first. Record one-off proof in the PR.', '',
  );
}

if (summary.length) {
  const text = summary.join('\n') + '\n';
  if (process.env.GITHUB_STEP_SUMMARY) appendFileSync(process.env.GITHUB_STEP_SUMMARY, text);
  else console.log(text);
}
