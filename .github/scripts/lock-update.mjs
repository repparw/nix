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

if (process.argv[1] && import.meta.url === pathToFileURL(process.argv[1]).href) {
  const releases = JSON.parse(process.env.RELEASES);
  const candidate = JSON.parse(readFileSync(0, 'utf8'));
  const hermes = `github:${repo}/${hermesRevision(candidate)}`;
  const t3 = t3Release(candidate);
  if (releases['hermes-agent']?.url !== hermes || Object.keys(manifests).some(name => releases[name]?.tag !== t3)) {
    throw new Error('Lock PR does not contain the selected releases');
  }
}
