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
    }
    fragment release on Release { tagName isDraft isPrerelease tagCommit { oid } }
  `;
  const pages = JSON.parse(execFileSync('gh', [
    'api', 'graphql', '--paginate', '--slurp', '-f', `query=${query}`,
  ], { encoding: 'utf8' }));
  return {
    hermes: pages[0].data.hermes.latestRelease,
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

if (process.argv[1] && import.meta.url === pathToFileURL(process.argv[1]).href) {
  const current = hermesRevision(JSON.parse(readFileSync('flake.lock', 'utf8')));
  const { hermes, history } = githubReleases();
  const tag = stableRelease('Hermes', hermes, hermesTag(history, current));
  const revision = hermes.tagCommit.oid;
  console.log(`hermes=${tag}`);
  console.log(`revision=${revision}`);
  console.log(`options=--override-input hermes-agent github:${repo}/${revision}`);
}
