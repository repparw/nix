import assert from "node:assert/strict";
import { spawnSync } from "node:child_process";
import { mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { test } from "node:test";

const script = new URL("./t3-model-preview.mjs", import.meta.url).pathname;
const fixture = JSON.parse(readFileSync(new URL(
  "../../docs/architecture/t3-model-preview.example.json", import.meta.url), "utf8"));
function run(edit = () => {}) {
  const input = structuredClone(fixture);
  edit(input);
  const dir = mkdtempSync(join(tmpdir(), "t3-preview-"));
  try {
    const path = join(dir, "input.json");
    writeFileSync(path, JSON.stringify(input));
    return spawnSync(process.execPath, [script, path], { encoding: "utf8" });
  } finally {
    rmSync(dir, { recursive: true, force: true });
  }
}
function preview(edit) {
  const out = run(edit);
  assert.equal(out.status, 0, out.stderr);
  return JSON.parse(out.stdout).pools;
}

test("two useful frontier points, no speed bonus except a tie, manual stars preserved", () => {
  const paid = preview()["openrouter-paid"];
  assert.deepEqual(paid.proposedFavorites.map(x => x.id),
    ["openrouter/lab/value", "openrouter/lab/strong"]);
  assert.deepEqual(paid.proposedHides, ["openrouter/lab/dominated", "openrouter/lab/tie"]);
  assert.deepEqual(paid.manual, ["openrouter/lab/manual"]);
  assert.deepEqual(paid.unreviewed, ["openrouter/lab/new"]);
});
test("previously unseen NVIDIA variant is not hidden with a reviewed sibling", () => {
  const { "nvidia-free": nvidia } = preview(({ pools }) => {
    pools[1].models.push(
      { id: "nvidia/lab/leader", reviewed: true, available: true, benchmark: "synthetic-1",
        effort: "high", quality: 44, costPerTask: 8, source: "test" },
      { id: "nvidia/lab/family-v1", reviewed: true, available: true, benchmark: "synthetic-1",
        effort: "high", quality: 38, costPerTask: 9, source: "test" },
      { id: "nvidia/lab/family-v2", available: true },
    );
  });
  assert.deepEqual(nvidia.proposedHides, ["nvidia/lab/family-v1"]);
  assert(nvidia.unreviewed.includes("nvidia/lab/family-v2"));
});
test("never hide from a pool with no usable comparable rows", () => {
  const paid = preview(({ pools }) => {
    for (const model of pools[0].models) model.benchmark = "older";
  })["openrouter-paid"];
  assert.equal(paid.retainLastGood, true);
  assert.deepEqual(paid.proposedHides, []);
});
test("a higher-priced close call is not promoted just for speed", () => {
  const paid = preview(({ pools }) => {
    for (const m of pools[0].models) {
      if (m.id === "openrouter/lab/strong") m.quality = 42;
      if (m.id === "openrouter/lab/dominated") m.quality = 41;
    }
  })["openrouter-paid"];
  assert.deepEqual(paid.proposedFavorites.map(x => x.id), ["openrouter/lab/value"]);
});
test("duplicate exact IDs fail without a proposal", () => {
  const out = run(({ pools }) => pools[0].models.push(pools[0].models[0]));
  assert.notEqual(out.status, 0);
  assert.equal(out.stdout, "");
});
