import { execFileSync } from 'node:child_process';
import { readFileSync } from 'node:fs';
import { pathToFileURL } from 'node:url';

const repo = 'NousResearch/hermes-agent';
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

export function selectRelease({ tag_name: tag, draft, prerelease }, tags, current) {
  if (draft !== false || prerelease !== false || !stable.test(tag)) {
    throw new Error(`Expected a stable Hermes release, got ${tag}`);
  }
  const previous = [...tags.keys()].find(name => tags.get(name) === current);
  if (!previous) throw new Error('No stable tag for the current Hermes revision');
  if (tag.localeCompare(previous, 'en', { numeric: true }) < 0) {
    throw new Error(`Refusing Hermes downgrade from ${previous} to ${tag}`);
  }
  const revision = tags.get(tag);
  if (!revision) throw new Error(`Missing Hermes tag ${tag}`);
  return revision;
}

if (process.argv[1] && import.meta.url === pathToFileURL(process.argv[1]).href) {
  const current = hermesRevision(JSON.parse(readFileSync('flake.lock', 'utf8')));
  const release = JSON.parse(execFileSync('gh', ['api', `repos/${repo}/releases/latest`], { encoding: 'utf8' }));
  const revision = selectRelease(release, hermesTags(), current);
  console.log(`hermes=${release.tag_name}`);
  console.log(`revision=${revision}`);
  console.log(`options=--override-input hermes-agent github:${repo}/${revision}`);
}
