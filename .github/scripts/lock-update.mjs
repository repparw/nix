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

export function releasePins(releases) {
  const { tag, url } = releases['hermes-agent'] ?? {};
  const revision = url?.split('/').at(-1);
  if (!stable.test(tag) || !commit.test(revision) || url !== `github:${repo}/${revision}`) {
    throw new Error('Expected a stable Hermes release with a commit');
  }
  const t3 = releases['t3code-linux']?.tag;
  for (const [name, file] of Object.entries(manifests)) {
    if (!stable.test(t3) || releases[name]?.tag !== t3 || releases[name].url !== `file+${t3Url(t3, file)}`) {
      throw new Error('Expected both manifests from the same stable T3 Code release');
    }
  }
  return { tag, revision, t3 };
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
  if (process.argv[2] === '--verify') {
    const candidate = JSON.parse(readFileSync(0, 'utf8'));
    if (hermesRevision(candidate) !== process.env.HERMES_REV || t3Release(candidate) !== process.env.T3_TAG) {
      throw new Error('Lock PR does not contain the selected releases');
    }
    process.exit(0);
  }
  const { tag, revision, t3 } = releasePins(JSON.parse(process.env.RELEASES));
  console.log(`hermes=${tag}`);
  console.log(`revision=${revision}`);
  console.log(`t3code=${t3}`);
}
