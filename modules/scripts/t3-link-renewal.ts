import { execFile } from "node:child_process";
import { readFile } from "node:fs/promises";
import { homedir } from "node:os";
import { join } from "node:path";
import { promisify } from "node:util";

const { workflow, every, Tick, step, stop } = T3;
const exec = promisify(execFile);
const Link = Schema.Struct({
  environmentId: Schema.String,
  label: Schema.String,
  status: Schema.String,
  expiresAt: Schema.String,
});
const parseLinks = Schema.decodeUnknownSync(Schema.fromJsonString(Schema.Array(Link)));

async function t3(args: string[], env = process.env) {
  const { stdout } = await exec("t3", args, { env, timeout: 30_000 });
  return stdout;
}

async function links() {
  return parseLinks(await t3(["environment", "list", "--json"]));
}

async function renew() {
  const peers = await links();
  if (!peers.length) return [];

  const home = process.env.T3CODE_HOME ?? join(homedir(), ".t3");
  const { origin } = JSON.parse(await readFile(join(home, "userdata/server-runtime.json"), "utf8"));
  if (!/^http:\/\/(127\.0\.0\.1|\[::1\]):\d+$/.test(origin)) {
    throw new Error("Expected a loopback T3 server");
  }

  // Keep the short-lived local credential out of workflow inputs and step results.
  const { sessionId, token } = JSON.parse(await t3([
    "auth", "session", "issue", "--subject=mcp-client", "--scope=orchestration:read",
    "--ttl=2m", "--label=T3 link renewal", "--json",
  ]));
  const errors: string[] = [];
  try {
    for (const { environmentId, label, status } of peers) {
      if (status === "expired") {
        errors.push(`${label} needs pairing`);
        continue;
      }
      try {
        const reply = JSON.parse(await t3(
          ["acp-mcp-call", "t3_environment_read", JSON.stringify({ environmentId })],
          { ...process.env, T3_ACP_MCP_ENDPOINT: `${origin}/mcp`, T3_ACP_MCP_AUTHORIZATION: `Bearer ${token}` },
        ));
        if (reply.isError || reply.structuredContent?.environmentId !== environmentId) {
          errors.push(`${label} did not confirm its identity`);
        }
      } catch {
        errors.push(`${label} could not be reached`);
      }
    }
  } finally {
    await t3(["auth", "session", "revoke", sessionId]);
  }

  // T3 advances the 30-day expiry at most once a day.
  const updated = new Map((await links()).map(link => [link.environmentId, link.expiresAt]));
  const minimum = Date.now() + 28 * 86_400_000;
  const results = [];
  for (const { environmentId, label, status } of peers) {
    if (status === "expired") continue;
    const expiry = updated.get(environmentId);
    if (expiry && Date.parse(expiry) >= minimum) results.push(`${label} valid until ${expiry}`);
    else errors.push(`${label} renewal unconfirmed`);
  }
  if (errors.length) throw new Error(errors.join(", "));
  return results;
}

workflow(
  "t3-link-renewal",
  { version: 1, payload: Tick, triggers: [every("1 day")], concurrency: 1 },
  Effect.fn(function* () {
    const result = yield* step.try(
      "renew",
      { returns: Schema.Array(Schema.String) },
      Effect.tryPromise({ try: renew, catch: (error) => error }),
    );
    if (result.outcome === "failed") return yield* stop(result.reason);
    return result.value;
  }),
);
