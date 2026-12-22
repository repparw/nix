import { execFileSync } from 'node:child_process';
import { appendFileSync, existsSync, readFileSync } from 'node:fs';
import { pathToFileURL } from 'node:url';
import { isDeepStrictEqual } from 'node:util';

// Caller-side policy for generic extra builds. revision-validation only
// executes the JSON this planner emits; automation branch names and the
// native package attributes are translated here, not in the reusable workflow.
const runners = new Set(['ubuntu-24.04', 'ubuntu-24.04-arm']);

// Build the fleet's selected, patched Hermes derivations natively on each
// target architecture (Epsilon's server package on aarch64-linux and
// Alpha's desktop package on x86_64-linux), not stubbed NixOS toplevels.
const hermesBuilds = [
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

// A pin can supersede a fallback before its file is removed. Build the
// selected packages on both changes, then stop once the file is gone.
function upstreamBuilds(inputChanged, paths, exists) {
  const desktop = [];
  const arm = [];
  const nixpkgs = inputChanged('nixpkgs');
  const affected = name => {
    const path = `modules/aspects/upstream/${name}.nix`;
    return paths.includes(path) || (nixpkgs && exists(path));
  };
  if (affected('tasks-org')) desktop.push('.#nixosConfigurations.alpha.pkgs.tasks-org');
  if (affected('ardia-bin')) desktop.push('.#nixosConfigurations.alpha.pkgs.ardia-bin');
  if (affected('vanta-agent')) desktop.push('.#nixosConfigurations.alpha.config.modules.vanta.package');
  if (affected('aw-sync')) desktop.push('.#nixosConfigurations.alpha.pkgs.aw-sync');
  if (affected('wpaperd-fix')) desktop.push('.#nixosConfigurations.alpha.pkgs.wpaperd');
  if (affected('glance-reddit-proxy')) {
    arm.push('.#nixosConfigurations.epsilon.config.containers.glance.config.services.glance.package');
  }
  // Regular x86 checks cover Browse, rollback, Chromium and Alpha's MCP settings.
  if (nixpkgs || inputChanged('home-manager') || paths.some(path =>
    path.startsWith('modules/aspects/ai/') || path === 'modules/aspects/upstream/t3code-mcp-integration.nix'
  )) arm.push('.#checks.aarch64-linux.t3code-mcp');

  return [
    ['ubuntu-24.04', desktop],
    ['ubuntu-24.04-arm', arm],
  ].filter(([, targets]) => targets.length).map(([runner, targets]) => ({
    name: `upstream-${runner}`,
    runner,
    command: `nix build --no-link --print-build-logs --no-update-lock-file ${targets.join(' ')}`,
  }));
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

export function extraBuildsForEvent({ eventName, extraBuilds = '', inputChanged = () => false, paths = [], exists = existsSync } = {}) {
  if (eventName === 'workflow_dispatch') return parseExtraBuilds(extraBuilds);
  if (eventName !== 'pull_request') return [];
  const builds = inputChanged('hermes-agent') ? [...hermesBuilds] : [];
  if (inputChanged('anomaly-hex')) {
    builds.push({
      name: 'hex-alpha',
      runner: 'ubuntu-24.04',
      command: 'out=$(nix build --no-link --print-out-paths --print-build-logs --no-update-lock-file ".#nixosConfigurations.alpha.pkgs.anomaly-hex") && "$out/bin/hex" --version',
    });
  }
  if (inputChanged('t3code-linux') || inputChanged('t3code-sums') || paths.includes('modules/_packages/t3code.nix')) {
    for (const [host, variant, runner] of [
      ['alpha', 'desktop', 'ubuntu-24.04'],
      ['epsilon', 'cli', 'ubuntu-24.04-arm'],
    ]) {
      const attr = `.#nixosConfigurations.${host}.config.home-manager.users.repparw.programs.t3code.package`;
      builds.push({
        name: `t3code-${host}-${variant}`,
        runner,
        command: `nix build --no-link --print-build-logs --no-update-lock-file "${attr}"`,
      });
    }
  }
  return [...builds, ...upstreamBuilds(inputChanged, paths, exists)];
}

function changesInMerge(headRef) {
  const git = (...args) => execFileSync('git', args, { encoding: 'utf8' });
  const paths = git('diff', '--name-only', 'HEAD^1', 'HEAD').trim().split('\n');
  if (headRef === 'automation/flake-lock' && (paths.length !== 1 || paths[0] !== 'flake.lock')) {
    throw new Error('The lock updater may only change flake.lock');
  }
  const base = JSON.parse(git('show', 'HEAD^1:flake.lock'));
  const candidate = JSON.parse(readFileSync('flake.lock', 'utf8'));
  const locked = (lock, name) => lock.nodes[lock.nodes[lock.root].inputs[name]]?.locked;
  const inputChanged = name => !isDeepStrictEqual(locked(base, name), locked(candidate, name));
  return { paths, inputChanged };
}

if (process.argv[1] && import.meta.url === pathToFileURL(process.argv[1]).href) {
  try {
    const builds = extraBuildsForEvent({
      eventName: process.env.EVENT_NAME,
      ...(process.env.EVENT_NAME === 'pull_request' && changesInMerge(process.env.HEAD_REF)),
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
