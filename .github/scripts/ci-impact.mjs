import { appendFileSync, readFileSync } from 'node:fs';
import { spawnSync } from 'node:child_process';
import { pathToFileURL } from 'node:url';

const documentation = 'formatting agent-docs';
const lightweight = 'formatting hex-annotate-t3 automations agent-docs check-flake-file ci-workflow cloudflare-ingress-drift home-state-backup';
const isolated = 'host-persistence-vm';

const full = reason => ({
  runPersistenceVm: true,
  runUpstreamTests: true,
  runTofu: true,
  checkMatrix: { include: [
    { group: 'lightweight', checks: lightweight },
    { group: 'configuration', checks: ['@rest', ...`${lightweight} ${isolated}`.split(' ').map(c => `!${c}`)].join(' ') },
  ] },
  reason,
});

const documentationOnly = path =>
  path.startsWith('docs/') ||
  (path.startsWith('.agents/') && path.endsWith('.md')) ||
  ['AGENTS.md', 'README.md', 'CONTRIBUTING.md'].includes(path);

// Match the inputs actually used by the persistence/recovery VM, plus host
// boot/storage changes and tooling that could affect how it is evaluated.
// Prefix rules cover future hosts, backup aspects and workflows without
// enumerating every file in those trees.
const affectsPersistence = path =>
  ['flake.nix', 'flake.lock', 'modules/checks.nix', 'modules/entities.nix',
    'modules/pi-image.nix', 'modules/aspects/nix.nix',
    'modules/aspects/nixpkgs.nix'].includes(path) ||
  path.startsWith('modules/hosts/') ||
  path.startsWith('modules/aspects/persistence') ||
  path.startsWith('modules/_tests/host-persistence') ||
  path.startsWith('.github/workflows/') ||
  path.startsWith('.github/scripts/ci-impact') ||
  (!documentationOnly(path) && /(^|\/)[^/]*backup/.test(path));

// Watcher fixtures are relevant when their own code or the pinned inputs move.
const affectsUpstream = path =>
  ['flake.lock', 'flake.nix', 'modules/checks.nix', '.github/scripts/extra-builds.mjs'].includes(path) ||
  path.startsWith('.github/workflows/') ||
  path.startsWith('.github/scripts/ci-impact') ||
  path.startsWith('.github/scripts/upstream') ||
  path.startsWith('modules/aspects/upstream/');

// OpenTofu validation is relevant when infra modules or CI gating/workflows change.
const affectsTofu = path =>
  path.startsWith('infra/') ||
  path.startsWith('.github/workflows/') ||
  path.startsWith('.github/scripts/ci-impact');

// A rename can remove a persistence input even when the new name is unrelated.
export const changedPaths = files =>
  files.flatMap(file => [file.filename, file.previous_filename].filter(Boolean));

export function classifyChanges(paths, eventName = 'pull_request') {
  // GitHub's compare API exposes at most 300 changed files. Unknown or
  // truncated comparisons must still prebuild rather than risk cache misses.
  const knownPaths = Array.isArray(paths) && paths.length > 0 && paths.length < 300 &&
    paths.every(p => typeof p === 'string' && p);
  if (eventName === 'push') return full('full validation for push');
  if (eventName !== 'pull_request') return full(`full validation for ${eventName}`);
  if (!knownPaths) return full('unknown or truncated comparison');
  if (paths.every(documentationOnly)) {
    return {
      runPersistenceVm: false,
      runUpstreamTests: false,
      runTofu: false,
      checkMatrix: { include: [{ group: 'documentation', checks: documentation }] },
      reason: 'documentation-only change',
    };
  }
  return {
    runPersistenceVm: paths.some(affectsPersistence),
    runUpstreamTests: paths.some(affectsUpstream),
    runTofu: paths.some(affectsTofu),
    checkMatrix: full().checkMatrix,
    reason: 'selected by changed paths',
  };
}

// Dependency injection lets tests exercise real event JSON and comparison
// handling without requiring authenticated GitHub access.
export function detect({
  eventName = process.env.GITHUB_EVENT_NAME,
  eventPath = process.env.GITHUB_EVENT_PATH,
  repo = process.env.GITHUB_REPOSITORY,
  compare = (repository, base, head) => spawnSync('gh', [
    'api', '--method', 'GET', `repos/${repository}/compare/${base}...${head}`,
  ], { encoding: 'utf8', maxBuffer: 16 * 1024 * 1024 }),
} = {}) {
  // Pushes always need full validation; do not fetch a comparison we will ignore.
  if (eventName !== 'pull_request') return classifyChanges(null, eventName);
  try {
    const event = JSON.parse(readFileSync(eventPath, 'utf8'));
    const base = event.pull_request?.base?.sha;
    const head = event.pull_request?.head?.sha;
    if (!/^[a-f0-9]{40}$/i.test(base ?? '') || !/^[a-f0-9]{40}$/i.test(head ?? '') ||
        !/^[A-Za-z0-9_.-]+\/[A-Za-z0-9_.-]+$/.test(repo ?? '')) return classifyChanges(null, eventName);
    const result = compare(repo, base, head);
    if (result.status !== 0 || result.error) {
      console.warn('Change lookup failed; running full validation:', result.stderr || result.error);
      return classifyChanges(null, eventName);
    }
    const comparison = JSON.parse(result.stdout);
    if (!Array.isArray(comparison.files) || comparison.files.length >= 300)
      return classifyChanges(null, eventName);
    return classifyChanges(changedPaths(comparison.files), eventName);
  } catch (error) {
    console.warn('Change detection failed; running full validation:', error);
    return classifyChanges(null, eventName);
  }
}

if (process.argv[1] && import.meta.url === pathToFileURL(process.argv[1]).href) {
  const impact = detect();
  const outputs = [
    `run_persistence_vm=${impact.runPersistenceVm}`,
    `run_upstream_tests=${impact.runUpstreamTests}`,
    `run_tofu=${impact.runTofu}`,
    `check_matrix=${JSON.stringify(impact.checkMatrix)}`,
  ].join('\n') + '\n';
  appendFileSync(process.env.GITHUB_OUTPUT, outputs);
  appendFileSync(process.env.GITHUB_STEP_SUMMARY,
    `CI impact: ${impact.reason}; persistence VM: ${impact.runPersistenceVm}.\n`);
  console.log(outputs.trim());
}
