import assert from "node:assert/strict";
import test from "node:test";
import { previewModels } from "./t3-model-preview.mjs";

function makeModel(overrides = {}) {
  return {
    id: "model-a",
    available: true,
    reviewed: true,
    benchmark: "swe-bench",
    effort: "medium",
    source: "bench-v1",
    quality: 80,
    costPerTask: 1,
    seconds: 10,
    ...overrides,
  };
}

function makeSnapshot(models, poolOverrides = {}) {
  return {
    benchmark: "swe-bench",
    pools: [
      {
        name: "default",
        costUnit: "usd/task",
        minQuality: 70,
        minUpgrade: 3,
        maxCost: 10,
        models,
        ...poolOverrides,
      },
    ],
  };
}

test("selects Pareto cheap and strongest picks and breaks ties by speed then id", () => {
  const out = previewModels(makeSnapshot([
    makeModel({ id: "slow", quality: 80, costPerTask: 1, seconds: 20 }),
    makeModel({ id: "fast", quality: 80, costPerTask: 1, seconds: 5 }),
    makeModel({ id: "dominated", quality: 79, costPerTask: 2, seconds: 1 }),
    makeModel({ id: "no-sec-b", quality: 85, costPerTask: 4, seconds: null }),
    makeModel({ id: "no-sec-a", quality: 85, costPerTask: 4, seconds: undefined }),
  ]));

  const pool = out.pools.default;
  assert.deepEqual(pool.proposedFavorites.map((m) => m.id), ["fast", "no-sec-a"]);
  assert.deepEqual(pool.proposedHides, ["dominated", "no-sec-b", "slow"]);
  assert.equal(pool.retainLastGood, false);
});

test("handles floating-point minUpgrade boundary cleanly", () => {
  const out = previewModels(makeSnapshot([
    makeModel({ id: "cheap", quality: 80.1, costPerTask: 1 }),
    makeModel({ id: "strong", quality: 83.1, costPerTask: 5 }),
  ]));

  assert.deepEqual(
    out.pools.default.proposedFavorites.map((m) => m.id),
    ["cheap", "strong"],
  );
});

test("deduplicates picks by model id across effort rows and flags non-default effort", () => {
  const out = previewModels(
    makeSnapshot(
      [
        makeModel({ id: "gpt-x", effort: "low", quality: 78, costPerTask: 1 }),
        makeModel({ id: "gpt-x", effort: "high", quality: 92, costPerTask: 6 }),
        makeModel({ id: "claude-y", effort: "high", quality: 86, costPerTask: 4, defaultEffort: "medium" }),
        makeModel({ id: "other", effort: "low", quality: 72, costPerTask: 2 }),
        makeModel({ id: "other", effort: "high", quality: 74, costPerTask: 3 }),
      ],
      { defaultEffort: "medium" },
    ),
  );

  const pool = out.pools.default;
  assert.deepEqual(pool.proposedFavorites, [
    {
      id: "gpt-x",
      effort: "low",
      quality: 78,
      costPerTask: 1,
      source: "bench-v1",
      defaultEffort: "medium",
      nonDefaultEffort: true,
    },
    {
      id: "claude-y",
      effort: "high",
      quality: 86,
      costPerTask: 4,
      source: "bench-v1",
      defaultEffort: "medium",
      nonDefaultEffort: true,
    },
  ]);
  assert.deepEqual(pool.proposedHides, ["other"]);
});

test("does not emit duplicate model id when only one model is on the frontier", () => {
  const out = previewModels(makeSnapshot([
    makeModel({ id: "gpt-x", effort: "low", quality: 78, costPerTask: 1 }),
    makeModel({ id: "gpt-x", effort: "high", quality: 88, costPerTask: 4 }),
  ]));

  assert.deepEqual(
    out.pools.default.proposedFavorites.map((m) => [m.id, m.effort]),
    [["gpt-x", "low"]],
  );
  assert.deepEqual(out.pools.default.proposedHides, []);
});

test("preserves manual stars on routers and unavailable models and never hides unreviewed", () => {
  const out = previewModels(makeSnapshot([
    makeModel({ id: "openrouter/free", manual: true }),
    makeModel({ id: "custom-router", router: true, manual: true }),
    makeModel({ id: "offline", available: false, manual: true }),
    makeModel({ id: "draft-model", reviewed: false }),
    makeModel({ id: "winner", quality: 82, costPerTask: 1 }),
    makeModel({ id: "manual-loser", manual: true, quality: 71, costPerTask: 5 }),
  ]));

  const pool = out.pools.default;
  assert.deepEqual(pool.proposedFavorites.map((m) => m.id), ["winner"]);
  assert.deepEqual(pool.proposedHides, []);
  assert.deepEqual(pool.unreviewed, ["draft-model"]);
  assert.deepEqual(pool.manual, [
    "custom-router",
    "manual-loser",
    "offline",
    "openrouter/free",
  ]);
});

test("retains last good selection when no models are eligible", () => {
  const out = previewModels(makeSnapshot([
    makeModel({ id: "too-weak", quality: 50, costPerTask: 1 }),
    makeModel({ id: "too-expensive", quality: 90, costPerTask: 50 }),
  ]));

  const pool = out.pools.default;
  assert.deepEqual(pool.proposedFavorites, []);
  assert.deepEqual(pool.proposedHides, []);
  assert.equal(pool.retainLastGood, true);
});

test("throws on malformed reviewed entries and invalid top-level inputs", () => {
  assert.throws(() => previewModels(null), /Expected a snapshot object/);
  assert.throws(() => previewModels({ benchmark: "swe", pools: [null] }), /Invalid or duplicate quota pool/);
  assert.throws(
    () => previewModels(makeSnapshot([makeModel({ id: "bad-bench", benchmark: "other" })])),
    /Invalid reviewed model entry/,
  );
  assert.throws(
    () => previewModels(makeSnapshot([makeModel({ id: "bad-quality", quality: 150 })])),
    /Invalid reviewed model entry/,
  );
  assert.throws(
    () => previewModels(makeSnapshot([makeModel({ id: "bad-cost", costPerTask: -1 })])),
    /Invalid reviewed model entry/,
  );
  assert.throws(
    () => previewModels(makeSnapshot([makeModel({ id: "bad-sec", seconds: -2 })])),
    /Invalid reviewed model entry/,
  );
  assert.throws(
    () => previewModels(makeSnapshot([makeModel({ id: "bad-default", defaultEffort: " " })])),
    /Invalid reviewed model entry/,
  );
  assert.throws(
    () => previewModels(makeSnapshot([
      makeModel({ id: "dup", effort: "low" }),
      makeModel({ id: " dup ", effort: "low" }),
    ])),
    /Invalid or duplicate model entry/,
  );
});
