import { appendFileSync, readFileSync } from 'node:fs';

const testFile = /(^|\/)(_?tests?\/|test_[^/]+\.py$)|\.(test|spec|tftest)\.\w+$|^modules\/checks\.nix$/;
const testCase = /^\s*(?:(?:async )?def test_\w+\s*\(|(?:test|it)(?:\.(?:skip|only|todo|each))?\s*\(|run\s+"[^"]+"\s*\{)/;
const ignored = /(^|\/)(flake\.nix|\.terraform\.lock\.hcl)$|\.(md|json|lock|sops\.yaml)$/;
const hashComments = /\.(nix|py|sh|bash|ya?ml|toml|cfg|ini|envrc|gitignore|tf|tfvars|hcl)$|(^|\/)(Makefile|Dockerfile)$/;
const slashComments = /\.([cm]?[jt]sx?|scss|rs|go|c|h|cpp|java|tf|tfvars|hcl)$/;
const pinnedAction = /^\s*-?\s*uses:\s+\S+@[a-f\d]{40}\s+#\s*v?\d+(?:\.\d+)*(?:-[\w.]+)?\s*$/i;

function stripQuotes(file, line) {
  const isNixOrRust = /\.(nix|rs)$/.test(file);
  const pattern = isNixOrRust
    ? /"(?:\\.|[^"\\])*"|`(?:\\.|[^`\\])*`/g
    : /"(?:\\.|[^"\\])*"|'(?:\\.|[^'\\])*'|`(?:\\.|[^`\\])*`/g;
  return line.replace(pattern, '""');
}

function hasComment(file, line) {
  if (line.trimStart().startsWith('#!') || pinnedAction.test(line)) return false;
  const code = stripQuotes(file, line);
  return (hashComments.test(file) && /(^|[\s;)}\]])#/.test(code))
    || (slashComments.test(file) && /(^|[\s;)}\],])\/\//.test(code))
    || ((slashComments.test(file) || /\.(nix|css)$/.test(file)) && /(^|\s)\/\*(?![/.])/.test(code));
}

const comments = [];
const newFiles = [];
const added = { lines: 0, cases: 0 };
const removed = { lines: 0, cases: 0 };
let before, after, line;

for (const raw of readFileSync(0, 'utf8').split('\n')) {
  if (raw.startsWith('diff --git ')) {
    before = after = line = undefined;
  } else if (raw.startsWith('@@ ')) {
    line = Number(raw.match(/\+(\d+)/)[1]);
  } else if (line === undefined) {
    const path = raw.slice(4).trim().replace(/^"|"$/g, '').replace(/\\(["\\])/g, '$1');
    if (raw.startsWith('--- ')) before = path;
    if (raw.startsWith('+++ ')) {
      after = path;
      if (before === '/dev/null' && testFile.test(after) && !ignored.test(after)) newFiles.push(after);
    }
  } else if (raw.startsWith(' ') && line !== undefined) {
    line++;
  } else if (raw.startsWith('+') || raw.startsWith('-')) {
    const plus = raw[0] === '+';
    const file = plus ? after : before;
    const number = plus ? line++ : null;
    if (!file || ignored.test(file)) continue;

    const content = raw.slice(1);
    const check = (file.endsWith('.nix') && /^\s*checks\.(?:[\w-]+|"[^"]+")\s*=/.test(content))
      || (file === 'modules/checks.nix' && /^\s*(?:[a-zA-Z][\w-]*|"[^"]+")\s*=/.test(content));
    if (check || testFile.test(file)) {
      const count = plus ? added : removed;
      count.lines++;
      if (check || testCase.test(content)) count.cases++;
    }
    if (plus && hasComment(file, content)) {
      const last = comments.at(-1);
      if (last?.file === file && last.end + 1 === number) last.end = number;
      else comments.push({ file, start: number, end: number });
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

if (comments.length) {
  summary.push('### New comments', '');
  for (const { file, start, end } of comments) {
    summary.push(`- ${code(file)} L${start}${end === start ? '' : '-' + end}`);
  }
  for (const { file, start, end } of comments.slice(0, 10)) {
    const path = file.replaceAll('%', '%25').replaceAll(':', '%3A').replaceAll(',', '%2C').replaceAll('\r', '%0D').replaceAll('\n', '%0A');
    console.log(`::warning file=${path},line=${start},endLine=${end},title=New comment::Keep comments that explain why the code works this way.`);
  }
}

if (summary.length) {
  const text = summary.join('\n') + '\n';
  if (process.env.GITHUB_STEP_SUMMARY) appendFileSync(process.env.GITHUB_STEP_SUMMARY, text);
  else console.log(text);
}
