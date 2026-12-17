import { appendFileSync } from 'node:fs';
import { spawnSync } from 'node:child_process';
import { pathToFileURL } from 'node:url';

const SLASH_EXTENSIONS = new Set([
  '.js', '.mjs', '.cjs', '.ts', '.tsx', '.jsx',
  '.css', '.scss', '.rs', '.go', '.c', '.h', '.cpp', '.java',
]);

const HASH_EXTENSIONS = new Set([
  '.nix', '.py', '.sh', '.bash', '.yml', '.yaml',
  '.tf', '.tfvars', '.hcl', '.toml', '.envrc', '.cfg', '.ini',
]);

const IGNORED_FILES = new Set([
  'flake.nix',
  'flake.lock',
  'package-lock.json',
  '.terraform.lock.hcl',
]);

export function isIgnoredFile(path) {
  if (!path || path === '/dev/null') return true;
  const base = path.split('/').pop();
  if (IGNORED_FILES.has(path) || IGNORED_FILES.has(base)) return true;
  if (path.endsWith('.md') || path.endsWith('.sops.yaml') || path.endsWith('.json') || path.endsWith('.lock')) {
    return true;
  }
  return false;
}

function commentStyle(path) {
  const base = path.split('/').pop();
  if (base === '.envrc') return { hash: true, slash: false, block: false, singleQuote: true };
  const dot = base.lastIndexOf('.');
  const ext = dot >= 0 ? base.slice(dot) : '';
  if (ext === '.nix') return { hash: true, slash: false, block: true, singleQuote: false };
  if (SLASH_EXTENSIONS.has(ext)) return { hash: false, slash: true, block: true, singleQuote: true };
  if (HASH_EXTENSIONS.has(ext) || ext === '') return { hash: true, slash: false, block: false, singleQuote: true };
  return { hash: false, slash: false, block: false, singleQuote: true };
}

function isPinnedActionVersionTag(path, line) {
  if (!path.startsWith('.github/workflows/') && !path.startsWith('.github/actions/')) {
    return false;
  }
  return /^\s*-?\s*uses:\s+\S+@[0-9a-f]{40}\s+#\s*v?\d/i.test(line);
}

export function findCommentInLine(path, line) {
  const trimmed = line.trim();
  if (!trimmed) return null;
  if (trimmed.startsWith('#!')) return null;

  const style = commentStyle(path);
  if (!style.hash && !style.slash && !style.block) return null;
  if (isPinnedActionVersionTag(path, line)) return null;

  let quote = null;
  let escaped = false;
  for (let i = 0; i < line.length; i++) {
    const ch = line[i];
    const next = line[i + 1];

    if (quote) {
      if (escaped) {
        escaped = false;
      } else if (ch === '\\') {
        escaped = true;
      } else if (ch === quote) {
        quote = null;
      }
      continue;
    }

    if (ch === '"' || (style.singleQuote && ch === "'") || (style.slash && ch === '`')) {
      quote = ch;
      continue;
    }

    if (style.hash && ch === '#') {
      const prev = i > 0 ? line[i - 1] : '';
      if (prev === '$' || next === '{') continue;
      if (i === 0 || /\s/.test(prev) || prev === ';' || prev === ')' || prev === ']' || prev === '}') {
        return line.slice(i).trim();
      }
    }

    if (style.slash && ch === '/' && next === '/') {
      const prev = i > 0 ? line[i - 1] : '';
      if (i === 0 || /\s/.test(prev) || prev === ';' || prev === ')' || prev === ']' || prev === '}' || prev === ',') {
        return line.slice(i).trim();
      }
    }

    if (style.block && ch === '/' && next === '*') {
      const prev = i > 0 ? line[i - 1] : '';
      const after = i + 2 < line.length ? line[i + 2] : '';
      if ((i === 0 || /\s/.test(prev)) && (after === '' || /\s/.test(after))) {
        return line.slice(i).trim();
      }
    }
  }

  return null;
}

export function collapseContiguousFindings(findings) {
  const blocks = [];
  for (const finding of findings) {
    const prev = blocks[blocks.length - 1];
    if (prev && prev.file === finding.file && finding.line === prev.endLine + 1) {
      prev.endLine = finding.line;
      prev.lineCount += 1;
    } else {
      blocks.push({ ...finding, endLine: finding.line, lineCount: 1 });
    }
  }
  return blocks;
}

const testFile = /(^|\/)(_?tests?\/|test_[^/]+\.py$)|\.(test|spec|tftest)\.\w+$|^modules\/checks\.nix$/;
const testCase = /^\s*(?:(?:async )?def test_\w+\s*\(|(?:test|it)\s*\(|run\s+"[^"]+"\s*\{)/;
const nixCheck = /^\s*checks\.[\w-]+\s*=/;

export function analyzeDiff(diffText) {
  const findings = [];
  const tests = { newFiles: [], added: 0, removed: 0, addedCases: 0, removedCases: 0 };
  let oldFile = null;
  let currentFile = null;
  let lineNumber = null;

  for (const rawLine of diffText.split('\n')) {
    if (rawLine.startsWith('diff --git ')) {
      oldFile = currentFile = lineNumber = null;
    } else if (rawLine.startsWith('@@ ')) {
      lineNumber = Number(rawLine.match(/\+(\d+)/)[1]);
    } else if (lineNumber === null) {
      if (rawLine.startsWith('--- ')) oldFile = rawLine.slice(4).trim().replace(/^a\//, '');
      if (rawLine.startsWith('+++ ')) {
        currentFile = rawLine.slice(4).trim().replace(/^b\//, '');
        if (oldFile === '/dev/null' && testFile.test(currentFile) && !isIgnoredFile(currentFile)) {
          tests.newFiles.push(currentFile);
        }
      }
    } else if (rawLine.startsWith(' ')) {
      lineNumber++;
    } else if (rawLine.startsWith('+') || rawLine.startsWith('-')) {
      const added = rawLine.startsWith('+');
      const file = added ? currentFile : oldFile;
      if (isIgnoredFile(file)) continue;
      const content = rawLine.slice(1);
      const check = file.endsWith('.nix') && nixCheck.test(content);
      if (testFile.test(file) || check) {
        tests[added ? 'added' : 'removed']++;
        if (check || testCase.test(content)) tests[added ? 'addedCases' : 'removedCases']++;
      }
      if (!added) continue;
      const comment = findCommentInLine(file, content);
      if (comment) findings.push({ file, line: lineNumber, comment });
      lineNumber++;
    }
  }

  return { findings: collapseContiguousFindings(findings), tests };
}

export function testSummary({ newFiles, added, removed, addedCases, removedCases }) {
  if (!added && !removed && !newFiles.length) return '';
  return [
    '### Test changes',
    '',
    `Test cases and checks **+${addedCases} / −${removedCases}** · Test lines **+${added} / −${removed}** · New test files **${newFiles.length}**`,
    ...newFiles.map(file => `- \`${file.replaceAll('`', "'")}\``),
    '',
    'Case counts are estimates from the diff. Keep tests for consequential regressions that existing checks miss. Extend existing coverage first. Record one-off proof in the PR.',
    '',
  ].join('\n');
}

function escapeAnnotation(value) {
  return String(value)
    .replaceAll('%', '%25')
    .replaceAll('\r', '%0D')
    .replaceAll('\n', '%0A');
}

export function formatWarning({ file, line, endLine = line, lineCount = 1, comment }) {
  const snippet = comment.length > 80 ? `${comment.slice(0, 77)}...` : comment;
  const span = lineCount > 1 ? ` (${lineCount} lines)` : '';
  const message = `New comment added${span}: ${snippet} (keep only if code/tests/watchers cannot express this)`;
  const endAttr = endLine > line ? `,endLine=${endLine}` : '';
  return `::warning file=${escapeAnnotation(file)},line=${line}${endAttr},title=New comment::${escapeAnnotation(message)}`;
}

function main() {
  const [baseSha, headSha = 'HEAD'] = process.argv.slice(2);
  if (!baseSha) {
    console.error('Usage: pr-feedback.mjs <base-sha> [head-sha]');
    process.exit(1);
  }

  const diff = spawnSync('git', ['diff', '--unified=0', '--no-color', `${baseSha}...${headSha}`], {
    encoding: 'utf8',
    maxBuffer: 20 * 1024 * 1024,
  });

  if (diff.status !== 0) {
    console.error(diff.stderr || `git diff failed with status ${diff.status}`);
    process.exit(1);
  }

  const { findings, tests } = analyzeDiff(diff.stdout);
  for (const finding of findings) {
    console.log(formatWarning(finding));
  }

  const summary = testSummary(tests);
  if (summary) {
    if (process.env.GITHUB_STEP_SUMMARY) appendFileSync(process.env.GITHUB_STEP_SUMMARY, summary);
    else console.log(summary);
  }

  if (process.env.GITHUB_STEP_SUMMARY && findings.length > 0) {
    const lines = [
      '### New comments detected',
      '',
      ...findings.map(f => {
        const range = f.endLine > f.line ? `${f.line}-${f.endLine}` : `${f.line}`;
        return `- \`${f.file}:${range}\`: \`${f.comment.replaceAll('`', "'")}\``;
      }),
      '',
    ];
    appendFileSync(process.env.GITHUB_STEP_SUMMARY, lines.join('\n'));
  }
}

if (process.argv[1] && import.meta.url === pathToFileURL(process.argv[1]).href) {
  main();
}
