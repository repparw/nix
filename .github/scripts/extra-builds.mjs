import { execFileSync } from 'node:child_process';
import { appendFileSync, readFileSync } from 'node:fs';
import { pathToFileURL } from 'node:url';
import { hermesRevision, hermesTags, t3Release } from './lock-update.mjs';

// Caller-side policy for generic extra builds. revision-validation only
// executes the JSON this planner emits; automation branch names and the
// native package attributes are translated here, not in the reusable workflow.
const runners = new Set(['ubuntu-24.04', 'ubuntu-24.04-arm']);

// Build the fleet's selected, patched Hermes derivations natively on each
// target architecture (Epsilon's server package on aarch64-linux and
// Alpha's desktop package on x86_64-linux), not stubbed NixOS toplevels.
export const hermesBuilds = [
  {
    name: 'hermes-epsilon-server',
    runner: 'ubuntu-24.04-arm',
    command: 'nix build --no-link --print-build-logs --no-update-lock-file ".#nixosConfigurations.epsilon.config.containers.hermes.config.services.hermes-agent.package"',
  },
  {
    name: 'hermes-alpha-desktop',
    runner: 'ubuntu-24.04',
    command: 'nix build --no-link --print-build-logs --no-update-lock-file ".#nixosConfigurations.alpha.config.home-manager.users.repparw.modules.hermes-desktop.package"',
  },
];

export function upstreamBuilds(list) {
  const watchers = String(list ?? '').split(',').map(watcher => watcher.trim()).filter(Boolean);
  if (watchers.length === 0) throw new Error('Missing upstream watcher; refusing to skip validation.');
  const builds = [];
  for (const watcher of watchers) {
    if (!/^[a-z0-9-]+$/.test(watcher)) throw new Error(`Invalid upstream watcher '${watcher}'.`);
    builds.push({
      name: `upstream-${watcher}-x86`,
      runner: 'ubuntu-24.04',
      command: `python3 .github/scripts/upstream-validate.py ${watcher}`,
    });
  }
  return builds;
}

export function parseExtraBuilds(raw) {
  if (!String(raw ?? '').trim()) return [];
  let parsed;
  try {
    parsed = JSON.parse(raw);
  } catch {
    throw new Error('extra_builds must be a JSON array of {name, runner, command} objects.');
  }
  if (!Array.isArray(parsed)) throw new Error('extra_builds must be a JSON array.');
  const seenNames = new Set();
  return parsed.map((item, index) => {
    if (!item || typeof item !== 'object' || Array.isArray(item)) {
      throw new Error(`extra_builds[${index}] must be an object with name, runner and command.`);
    }
    const { name, runner, command } = item;
    if (typeof name !== 'string' || !/^[A-Za-z0-9][A-Za-z0-9._-]*$/.test(name)) {
      throw new Error(`extra_builds[${index}] has an invalid name.`);
    }
    if (seenNames.has(name)) {
      throw new Error(`extra_builds[${index}] duplicates name '${name}'.`);
    }
    seenNames.add(name);
    if (!runners.has(runner)) throw new Error(`extra_builds[${index}] has an unsupported runner '${runner}'.`);
    if (typeof command !== 'string' || !command.trim()) {
      throw new Error(`extra_builds[${index}] must have a nonempty command.`);
    }
    return { name, runner, command };
  });
}

export function extraBuildsForEvent({ eventName, headRef = '', extraBuilds = '', hermesChanged = false, t3Tag } = {}) {
  if (eventName === 'workflow_dispatch') return parseExtraBuilds(extraBuilds);
  if (eventName !== 'pull_request') return [];
  const builds = hermesChanged ? [...hermesBuilds] : [];
  if (t3Tag) {
    for (const [host, variant, runner] of [
      ['alpha', 'desktop', 'ubuntu-24.04'],
      ['epsilon', 'cli', 'ubuntu-24.04-arm'],
    ]) {
      const attr = `.#nixosConfigurations.${host}.config.home-manager.users.repparw.programs.t3code.package`;
      builds.push({
        name: `t3code-${host}-${variant}`,
        runner,
        command: `out=$(nix build --no-link --print-out-paths --print-build-logs --no-update-lock-file "${attr}")\n[[ "$out" == *-t3code-${variant}-bin-${t3Tag.slice(1)} ]]`,
      });
    }
  }
  if (headRef.startsWith('automation/upstream-')) {
    builds.push(...upstreamBuilds(headRef.slice('automation/upstream-'.length)));
  }
  return builds;
}

export function t3Changed(base, candidate) {
  const tag = t3Release(candidate);
  if (!base.nodes[base.root].inputs['t3code-linux']) return tag;
  if (tag !== t3Release(base)) return tag;
  for (const name of ['t3code-linux', 't3code-sums']) {
    const hash = lock => lock.nodes[lock.nodes[lock.root].inputs[name]].locked.narHash;
    if (hash(candidate) !== hash(base)) throw new Error(`T3 Code manifest changed for existing tag ${tag}`);
  }
}

function releasesInMerge(headRef) {
  const git = (...args) => execFileSync('git', args, { encoding: 'utf8' });
  const paths = git('diff', '--name-only', 'HEAD^1', 'HEAD').trim().split('\n');
  if (headRef === 'automation/flake-lock' && (paths.length !== 1 || paths[0] !== 'flake.lock')) {
    throw new Error('The lock updater may only change flake.lock');
  }
  const base = JSON.parse(git('show', 'HEAD^1:flake.lock'));
  const candidate = JSON.parse(readFileSync('flake.lock', 'utf8'));
  const revision = hermesRevision(candidate);
  const hermesChanged = hermesRevision(base) !== revision;
  if (hermesChanged && ![...hermesTags().values()].includes(revision)) {
    throw new Error('Hermes must stay on a stable tag. Use the lock-update workflow to select a release.');
  }
  const changed = t3Changed(base, candidate);
  return { hermesChanged, t3Tag: paths.includes('modules/_packages/t3code.nix') ? t3Release(candidate) : changed };
}

if (process.argv[1] && import.meta.url === pathToFileURL(process.argv[1]).href) {
  try {
    const builds = extraBuildsForEvent({
      eventName: process.env.EVENT_NAME,
      headRef: process.env.HEAD_REF ?? '',
      ...(process.env.EVENT_NAME === 'pull_request' && releasesInMerge(process.env.HEAD_REF)),
      extraBuilds: process.env.EXTRA_BUILDS_INPUT ?? '',
    });
    const output = `extra_builds=${JSON.stringify(builds)}\n`;
    appendFileSync(process.env.GITHUB_OUTPUT, output);
    console.log(output.trim());
  } catch (error) {
    console.error(error.message);
    process.exit(1);
  }
}
