import { appendFileSync } from 'node:fs';
import { execFileSync } from 'node:child_process';
import { pathToFileURL } from 'node:url';

const documentation = 'formatting agent-docs';
// Host-dependent checks share the configuration evaluator via @rest.
const lightweight = 'formatting hex-annotate-t3 t3code-model-hides automations agent-docs check-flake-file ci-workflow';
const isolated = 'host-persistence-vm';

const full = (reason, { vm = true, tofu = true } = {}) => ({
  runPersistenceVm: vm,
  checkMatrix: { include: [
    { group: 'lightweight', checks: lightweight, tofu },
    { group: 'configuration', checks: ['@rest', ...`${lightweight} ${isolated}`.split(' ').map(c => `!${c}`)].join(' ') },
  ] },
  reason,
});

const documentationOnly = path =>
  path.startsWith('docs/') ||
  (path.startsWith('.agents/') && path.endsWith('.md')) ||
  ['AGENTS.md', 'README.md', 'CONTRIBUTING.md'].includes(path);

// The VM boots a fixture. Host declarations and backup hooks have separate checks.
const persistenceInputs = new Set([
  'flake.nix', 'flake.lock', 'modules/checks.nix',
  'modules/aspects/persistence.nix', 'modules/_tests/host-persistence-vm.nix',
  '.github/workflows/ci.yml', '.github/workflows/revision-validation.yml',
  '.github/actions/nix-setup/action.yml', '.github/scripts/run-checks.sh',
  '.github/scripts/ci-impact.mjs',
]);

// OpenTofu validation is relevant when infra modules or CI gating/workflows change.
const affectsTofu = path =>
  path.startsWith('infra/') ||
  path.startsWith('.github/workflows/') ||
  path.startsWith('.github/scripts/ci-impact');

export function changedPaths(cwd) {
  // Disable rename detection so removals still trigger checks for the old path.
  const diff = execFileSync('git', [
    'diff', '--no-renames', '--name-only', '-z', 'HEAD^1', 'HEAD', '--',
  ], { cwd, encoding: 'utf8', maxBuffer: 16 * 1024 * 1024 });
  return diff.split('\0').filter(Boolean);
}

export function classifyChanges(paths, eventName = 'pull_request') {
  const knownPaths = Array.isArray(paths) && paths.length > 0 &&
    paths.every(p => typeof p === 'string' && p);
  if (eventName === 'push') return full('full validation for push');
  if (eventName !== 'pull_request') return full(`full validation for ${eventName}`);
  if (!knownPaths) return full('empty or unavailable diff');
  if (paths.every(documentationOnly)) {
    return {
      runPersistenceVm: false,
      checkMatrix: { include: [{ group: 'documentation', checks: documentation }] },
      reason: 'documentation-only change',
    };
  }
  if (paths.every(path => path.startsWith('infra/') || documentationOnly(path))) {
    return {
      runPersistenceVm: false,
      // On full runs, configuration already takes longer than lightweight checks plus OpenTofu.
      checkMatrix: { include: [
        { group: 'lightweight', checks: `${lightweight} cloudflare-ingress-drift` },
        { group: 'opentofu', tofu: true },
      ] },
      reason: 'infrastructure and documentation only',
    };
  }
  return full('selected by changed paths', {
    vm: paths.some(path => persistenceInputs.has(path)),
    tofu: paths.some(affectsTofu),
  });
}

export function detect(eventName = process.env.GITHUB_EVENT_NAME, cwd) {
  if (eventName !== 'pull_request') return classifyChanges(null, eventName);
  try {
    return classifyChanges(changedPaths(cwd), eventName);
  } catch (error) {
    console.warn('Change detection failed; running full validation:', error.message);
    return full('unavailable merge diff');
  }
}

if (process.argv[1] && import.meta.url === pathToFileURL(process.argv[1]).href) {
  const impact = detect();
  const outputs = [
    `run_persistence_vm=${impact.runPersistenceVm}`,
    `check_matrix=${JSON.stringify(impact.checkMatrix)}`,
  ].join('\n') + '\n';
  appendFileSync(process.env.GITHUB_OUTPUT, outputs);
  appendFileSync(process.env.GITHUB_STEP_SUMMARY,
    `CI impact: ${impact.reason}; persistence VM: ${impact.runPersistenceVm}.\n`);
  console.log(outputs.trim());
}
