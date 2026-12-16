import { execFileSync } from 'node:child_process';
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

export function releasePins({ hermes }) {
  const tag = hermes?.latestRelease?.tagName;
  const revision = hermes?.latestRelease?.tagCommit?.oid;
  if (!stable.test(tag) || !commit.test(revision)) throw new Error('Expected a stable Hermes release with a commit');
  return { tag, revision };
}

if (process.argv[1] && import.meta.url === pathToFileURL(process.argv[1]).href) {
  const query = `{
    hermes: repository(owner: "NousResearch", name: "hermes-agent") {
      latestRelease { tagName tagCommit { oid } }
    }
  }`;
  const { data } = JSON.parse(execFileSync('gh', ['api', 'graphql', '-f', `query=${query}`], { encoding: 'utf8' }));
  const { tag, revision } = releasePins(data);
  console.log(`hermes=${tag}`);
  console.log(`revision=${revision}`);
  console.log(`options=--override-input hermes-agent github:${repo}/${revision}`);
}
