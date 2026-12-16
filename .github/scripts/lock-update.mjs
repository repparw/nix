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

export function githubReleases() {
  const query = `
    query($endCursor: String) {
      hermes: repository(owner: "NousResearch", name: "hermes-agent") {
        latestRelease { ...release }
        releases(first: 100, after: $endCursor) {
          nodes { ...release }
          pageInfo { hasNextPage endCursor }
        }
      }
      t3code: repository(owner: "pingdotgg", name: "t3code") {
        latestRelease { ...release }
      }
    }
    fragment release on Release { tagName isDraft isPrerelease tagCommit { oid } }
  `;
  const pages = JSON.parse(execFileSync('gh', [
    'api', 'graphql', '--paginate', '--slurp', '-f', `query=${query}`,
  ], { encoding: 'utf8' }));
  return {
    hermes: pages[0].data.hermes.latestRelease,
    t3code: pages[0].data.t3code.latestRelease,
    history: pages.flatMap(page => page.data.hermes.releases.nodes),
  };
}

function isStable(release) {
  return release?.isDraft === false && release.isPrerelease === false
    && stable.test(release.tagName) && commit.test(release.tagCommit?.oid);
}

export function hermesTag(history, revision) {
  const release = history.find(item => isStable(item) && item.tagCommit.oid === revision);
  if (!release) throw new Error(`No stable Hermes release for ${revision}. Use the lock-update workflow.`);
  return release.tagName;
}

export function stableRelease(name, release, previous) {
  if (!isStable(release)) throw new Error(`Expected a stable ${name} release`);
  const tag = release.tagName;
  if (tag.localeCompare(previous, 'en', { numeric: true }) < 0) {
    throw new Error(`Refusing ${name} downgrade from ${previous} to ${tag}`);
  }
  return tag;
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
  const lock = JSON.parse(readFileSync('flake.lock', 'utf8'));
  const { hermes, history, t3code } = githubReleases();
  const tag = stableRelease('Hermes', hermes, hermesTag(history, hermesRevision(lock)));
  const revision = hermes.tagCommit.oid;
  const t3 = stableRelease('T3 Code', t3code, t3Release(lock));
  const options = [
    `--override-input hermes-agent github:${repo}/${revision}`,
    ...Object.entries(manifests).map(([name, file]) => `--override-input ${name} file+${t3Url(t3, file)}`),
  ];
  console.log(`hermes=${tag}`);
  console.log(`revision=${revision}`);
  console.log(`t3code=${t3}`);
  console.log(`options=${options.join(' ')}`);
}
