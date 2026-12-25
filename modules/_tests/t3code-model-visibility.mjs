import assert from "node:assert/strict";
import { spawn } from "node:child_process";
import { existsSync, mkdirSync, mkdtempSync, readFileSync, renameSync, rmSync, statSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { setTimeout as sleep } from "node:timers/promises";

const [reconcile, watcher, ...args] = process.argv.slice(2);
const home = mkdtempSync(join(tmpdir(), "t3-watch-"));
process.chdir(home);
for (const dir of [".t3/caches", ".t3/userdata", ".cache/t3code"]) mkdirSync(dir, { recursive: true });
const settings = ".t3/userdata/settings.json";
const state = ".cache/t3code/model-ranking.json";
const read = path => JSON.parse(readFileSync(path, "utf8"));
function write(path, value) {
  writeFileSync(path + ".tmp", JSON.stringify(value));
  renameSync(path + ".tmp", path);
}
function catalog(slug, extra = {}, directory = ".t3/caches") {
  write(join(directory, "codex.json"), {
    instanceId: "codex", driver: "codex", status: "ready", ...extra,
    models: [slug, "mid", "low", "favorite"].map(slug => ({ slug })),
  });
}
write("policy", {
  instances: { codex: { driver: "codex", subscription: true } },
  minQualityRatio: 0.55, maxCost: 2,
});
write(state, { snapshot: { costs: {}, scores: {
  first: { quality: 95 }, last: { quality: 90 }, mid: { quality: 80 },
  low: { quality: 60 }, favorite: { quality: 55 },
} } });
catalog("first");

// Hold the first workflow publication open while the last catalog arrives.
writeFileSync("t3", `#!/bin/sh
set -eu
test "$1 $2 $3 $4" = "workflow store set roles/frontier"
echo "$5" >> roles
while ! test -e release; do sleep 0.02; done
`, { mode: 0o755 });
writeFileSync("run", `#!/bin/sh
set -e
"$@"
echo done >> passes
`, { mode: 0o755 });
const child = spawn(watcher, [
  ...args, "--", join(home, "run"),
  process.execPath, reconcile, join(home, "policy"), join(home, "t3"), "--watch",
], { stdio: "inherit", env: { ...process.env, HOME: home, XDG_CACHE_HOME: join(home, ".cache") } });

const passes = () => existsSync("passes") ? readFileSync("passes", "utf8").trim().split("\n").length : 0;
async function until(predicate, message) {
  for (let i = 0; i < 250; i++) {
    assert.equal(child.exitCode, null);
    if (predicate()) return;
    await sleep(20);
  }
  assert.fail(message);
}
try {
  await sleep(500);
  assert.equal(passes(), 0);
  assert(!existsSync(settings));
  assert(!existsSync("roles"));
  write(settings, { favorites: [{ provider: "codex", model: "favorite" }] });
  await until(() => existsSync("roles"), "settings creation should release the pending catalog");
  for (let i = 0; i < 10; i++) catalog("last", { health: i });
  await sleep(500);
  assert.equal(passes(), 0, "publication should be serialized");
  writeFileSync("release", "");
  await until(() => passes() >= 2, "queued publication");
  assert.equal(read(state).roles.frontier.model, "last");
  assert.deepEqual(read(state).catalogs.codex, ["favorite", "last", "low", "mid"]);
  assert.deepEqual(read(settings).providerModelPreferences.codex.hiddenModels, ["low"]);

  const unchanged = () => [settings, state].map(path => statSync(path).mtimeMs);
  const before = unchanged();
  for (const extra of [{ enabled: false }, { modelsIncomplete: true }, { modelsRetained: true }, { health: 42 }]) {
    const count = passes();
    catalog(extra.health ? "last" : "first", extra);
    await until(() => passes() > count, "catalog was not processed");
    assert.deepEqual(unchanged(), before);
  }
  write(settings, { ...read(settings), unrelated: true });
  write(".t3/caches/other.json", {});
  write(".t3/codex.json", {});
  await sleep(500);
  assert.equal(passes(), 6, "expected only two publications and four no-op passes");

  // A pre-populated replacement must be read even without another file event.
  mkdirSync(".t3/new");
  catalog("first", {}, ".t3/new");
  renameSync(".t3/caches", ".t3/old");
  renameSync(".t3/new", ".t3/caches");
  await until(() => read(state).roles.frontier.model === "first", "replacement directory");
  catalog("last");
  await until(() => read(state).roles.frontier.model === "last", "reattached after replacement");
  rmSync(".t3/caches", { recursive: true });
  await sleep(500);
  mkdirSync(".t3/caches");
  catalog("first");
  await until(() => read(state).roles.frontier.model === "first", "recreated directory");
  catalog("last");
  await until(() => read(state).roles.frontier.model === "last", "reattached after recreation");
  assert.equal(read(settings).unrelated, true);
  assert.deepEqual(readFileSync("roles", "utf8").trim().split("\n").map(line => JSON.parse(line)),
    ["first", "last", "first", "last", "first", "last"].map(model => ({ instanceId: "codex", model })));
} finally {
  child.kill();
}
