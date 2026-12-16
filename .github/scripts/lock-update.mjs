import { execFileSync } from 'node:child_process';
import { readFileSync } from 'node:fs';
import { pathToFileURL } from 'node:url';

const repo = 'NousResearch/hermes-agent';
const t3Repo = 'pingdotgg/t3code';
const manifests = { 't3code-linux': 'latest-linux.yml', 't3code-sums': 'SHA256SUMS' };
const stable = /^v(0|[1-9]\d*)\.(0|[1-9]\d*)\.(0|[1-9]\d*)$/;
const commit = /^[a-f0-9]{40}$/;

export function hermesRevision({ nodes, root }) {
  const { locked } = nodes[nodes[root].inputs['hermes-agent']];
  if (locked.type !== 'github' || `${locked.owner}/${locked.repo}` !== repo || !commit.test(locked.rev)) {
    throw new Error('Unexpected Hermes input in flake.lock');
  }
  return locked.rev;
}

export function stableTags(refs) {
  const tags = new Map();
  for (const line of refs.trim().split('\n')) {
    const [rev, ref] = line.split('\trefs/tags/');
    if (!ref || !commit.test(rev)) continue;
    // Annotated tags point at a tag object. Nix locks the peeled commit.
    const tag = ref.replace(/\^\{\}$/, '');
    if (stable.test(tag) && (ref !== tag || !tags.has(tag))) tags.set(tag, rev);
  }
  return tags;
}

export function hermesTags() {
  return stableTags(execFileSync('git', [
    'ls-remote', '--tags', `https://github.com/${repo}.git`, 'refs/tags/v*',
  ], { encoding: 'utf8' }));
}

export function stableRelease(name, { tag_name: tag, draft, prerelease }, previous) {
  if (draft !== false || prerelease !== false || !stable.test(tag)) {
    throw new Error(`Expected a stable ${name} release, got ${tag}`);
  }
  if (tag.localeCompare(previous, 'en', { numeric: true }) < 0) {
    throw new Error(`Refusing ${name} downgrade from ${previous} to ${tag}`);
  }
  return tag;
}

export function selectRelease(release, tags, current) {
  const previous = [...tags.keys()].find(name => tags.get(name) === current);
  if (!previous) throw new Error('No stable tag for the current Hermes revision');
  const tag = stableRelease('Hermes', release, previous);
  const revision = tags.get(tag);
  if (!revision) throw new Error(`Missing Hermes tag ${tag}`);
  return revision;
}

function t3Url(tag, file) {
  return `https://github.com/${t3Repo}/releases/download/${tag}/${file}`;
}

export function t3Release({ nodes, root }) {
  const input = name => nodes[nodes[root].inputs[name]]?.locked;
  const tag = input('t3code-linux')?.url?.split('/').at(-2);
  for (const [name, file] of Object.entries(manifests)) {
    const locked = input(name);
    if (!stable.test(tag) || locked?.type !== 'file' || !locked.narHash || locked.url !== t3Url(tag, file)) {
      throw new Error('Pin both T3 Code manifests to the same stable release with the lock-update workflow');
    }
  }
  return tag;
}

function latest(repository) {
  return JSON.parse(execFileSync('gh', ['api', `repos/${repository}/releases/latest`], { encoding: 'utf8' }));
}

if (process.argv[1] && import.meta.url === pathToFileURL(process.argv[1]).href) {
  if (process.argv[2] === '--verify') {
    const candidate = JSON.parse(readFileSync(0, 'utf8'));
    if (hermesRevision(candidate) !== process.env.HERMES_REV || t3Release(candidate) !== process.env.T3_TAG) {
      throw new Error('Lock PR does not contain the selected releases');
    }
    process.exit(0);
  }
  const lock = JSON.parse(readFileSync('flake.lock', 'utf8'));
  const release = latest(repo);
  const revision = selectRelease(release, hermesTags(), hermesRevision(lock));
  const t3 = stableRelease('T3 Code', latest(t3Repo), t3Release(lock));
  const options = [
    `--override-input hermes-agent github:${repo}/${revision}`,
    ...Object.entries(manifests).map(([name, file]) => `--override-input ${name} file+${t3Url(t3, file)}`),
  ];
  console.log(`hermes=${release.tag_name}`);
  console.log(`revision=${revision}`);
  console.log(`t3code=${t3}`);
  console.log(`options=${options.join(' ')}`);
}
