import { appendFileSync, realpathSync } from 'node:fs';
import { spawnSync } from 'node:child_process';
import { pathToFileURL } from 'node:url';

const SLASH_EXTENSIONS = new Set([
  '.js', '.mjs', '.cjs', '.ts', '.tsx', '.jsx',
  '.scss', '.rs', '.go', '.c', '.h', '.cpp', '.java',
]);

const HASH_EXTENSIONS = new Set([
  '.nix', '.py', '.sh', '.bash', '.yml', '.yaml',
  '.toml', '.envrc', '.cfg', '.ini',
]);

const HCL_EXTENSIONS = new Set(['.tf', '.tfvars', '.hcl']);

const EXTENSIONLESS_HASH_FILES = new Set([
  'Makefile', 'Dockerfile', 'Containerfile', 'Justfile', 'Procfile',
  'Brewfile', 'Vagrantfile', '.envrc', '.gitignore', '.dockerignore', '.editorconfig',
]);

const IGNORED_FILES = new Set([
  'flake.nix',
  'flake.lock',
  'package-lock.json',
  '.terraform.lock.hcl',
]);

const MAX_WARNINGS = 10;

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
  if (EXTENSIONLESS_HASH_FILES.has(base)) return { hash: true, slash: false, block: false, singleQuote: true };
  const dot = base.lastIndexOf('.');
  const ext = dot > 0 ? base.slice(dot) : '';
  if (ext === '.nix') return { hash: true, slash: false, block: true, singleQuote: false };
  if (ext === '.css') return { hash: false, slash: false, block: true, singleQuote: true };
  if (HCL_EXTENSIONS.has(ext)) return { hash: true, slash: true, block: true, singleQuote: false };
  if (SLASH_EXTENSIONS.has(ext)) return { hash: false, slash: true, block: true, singleQuote: true };
  if (HASH_EXTENSIONS.has(ext)) return { hash: true, slash: false, block: false, singleQuote: true };
  return { hash: false, slash: false, block: false, singleQuote: true };
}

function isPinnedActionVersionTag(path, line) {
  if (!path.startsWith('.github/workflows/') && !path.startsWith('.github/actions/')) {
    return false;
  }
  return /^\s*-?\s*uses:\s+\S+@[0-9a-f]{40}\s+#\s*v?\d+(?:\.\d+)*(?:-[\w.]+)?\s*$/i.test(line);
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
      if ((i === 0 || /\s/.test(prev)) && after !== '/' && after !== '.') {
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

function normalizeDiffPath(raw, prefix) {
  let path = raw.trim();
  if (path.startsWith('"') && path.endsWith('"') && path.length >= 2) {
    path = path.slice(1, -1).replace(/\\(["\\])/g, '$1');
  }
  return path.startsWith(prefix) ? path.slice(prefix.length) : path;
}

const testFile = /(^|\/)(_?tests?\/|test_[^/]+\.py$)|\.(test|spec|tftest)\.\w+$|^modules\/checks\.nix$/;
const testCase = /^\s*(?:(?:async )?def test_\w+\s*\(|(?:test|it)(?:\.(?:skip|only|todo|each))?\s*\(|run\s+"[^"]+"\s*\{)/;
const nixCheck = /^\s*checks\.(?:[\w-]+|"[^"]+")\s*=/;
const checksFileEntry = /^ {10}(?:[a-z][a-z0-9-]*|"[^"]+")\s*=/;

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
      const match = rawLine.match(/\+(\d+)/);
      if (match) lineNumber = Number(match[1]);
    } else if (lineNumber === null) {
      if (rawLine.startsWith('--- ')) oldFile = normalizeDiffPath(rawLine.slice(4), 'a/');
      if (rawLine.startsWith('+++ ')) {
        currentFile = normalizeDiffPath(rawLine.slice(4), 'b/');
        if (oldFile === '/dev/null' && testFile.test(currentFile) && !isIgnoredFile(currentFile)) {
          tests.newFiles.push(currentFile);
        }
      }
    } else if (rawLine.startsWith(' ')) {
      lineNumber++;
    } else if (rawLine.startsWith('+') || rawLine.startsWith('-')) {
      const added = rawLine.startsWith('+');
      const file = added ? currentFile : oldFile;
      if (isIgnoredFile(file)) {
        if (added) lineNumber++;
        continue;
      }
      const content = rawLine.slice(1);
      const check = file.endsWith('.nix') && (
        nixCheck.test(content) || (file === 'modules/checks.nix' && checksFileEntry.test(content))
      );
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

function escapeAnnotationData(value) {
  return String(value)
    .replaceAll('%', '%25')
    .replaceAll('\r', '%0D')
    .replaceAll('\n', '%0A');
}

function escapeAnnotationProperty(value) {
  return escapeAnnotationData(value)
    .replaceAll(':', '%3A')
    .replaceAll(',', '%2C');
}

export function formatWarning({ file, line, endLine = line, lineCount = 1, comment }) {
  const snippet = comment.length > 80 ? `${comment.slice(0, 77)}...` : comment;
  const span = lineCount > 1 ? ` (${lineCount} lines)` : '';
  const message = `New comment added${span}: ${snippet} (keep only if code/tests/watchers cannot express this)`;
  const endAttr = endLine > line ? `,endLine=${endLine}` : '';
  return `::warning file=${escapeAnnotationProperty(file)},line=${line}${endAttr},title=New comment::${escapeAnnotationData(message)}`;
}

export function formatWarnings(findings, maxWarnings = MAX_WARNINGS) {
  if (findings.length <= maxWarnings) {
    return findings.map(formatWarning);
  }
  const shown = Math.max(0, maxWarnings - 1);
  const omitted = findings.length - shown;
  const lines = findings.slice(0, shown).map(formatWarning);
  lines.push(
    `::warning title=New comments truncated::${escapeAnnotationData(`${omitted} additional new comment finding(s) omitted due to GitHub annotation limits; see the job summary for the full list.`)}`,
  );
  return lines;
}

function isMainEntrypoint(argv1) {
  if (!argv1) return false;
  try {
    return import.meta.url === pathToFileURL(realpathSync(argv1)).href;
  } catch {
    return import.meta.url === pathToFileURL(argv1).href;
  }
}

function main() {
  const [baseSha, headSha = 'HEAD'] = process.argv.slice(2);
  if (!baseSha) {
    console.error('Usage: pr-feedback.mjs <base-sha> [head-sha]');
    process.exit(1);
  }

  const diff = spawnSync(
    'git',
    [
      '-c', 'core.quotePath=false',
      'diff', '--unified=0', '--no-color', '--no-ext-diff',
      '--src-prefix=a/', '--dst-prefix=b/',
      `${baseSha}...${headSha}`,
    ],
    {
      encoding: 'utf8',
      maxBuffer: 20 * 1024 * 1024,
    },
  );

  if (diff.error) {
    console.error(diff.error.message);
    process.exit(1);
  }

  if (diff.status !== 0) {
    console.error(diff.stderr || `git diff failed with status ${diff.status}`);
    process.exit(1);
  }

  const { findings, tests } = analyzeDiff(diff.stdout);
  for (const warning of formatWarnings(findings)) {
    console.log(warning);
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

if (isMainEntrypoint(process.argv[1])) {
  main();
}
