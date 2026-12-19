import assert from "node:assert/strict";
import test from "node:test";
import { previewModels } from "./t3-model-preview.mjs";

function makeModel(overrides = {}) {
  return {
    id: "model-a",
    available: true,
    reviewed: true,
    benchmark: "aa-intelligence",
    effort: "medium",
    source: "bench-v1",
    quality: 50,
    costPerTask: 1,
    seconds: 10,
    ...overrides,
  };
}

function makeSnapshot(models, poolOverrides = {}) {
  return {
    benchmark: "aa-intelligence",
    pools: [
      {
        name: "default",
        costUnit: "usd/task",
        minQuality: 35,
        maxCost: 50,
        models,
        ...poolOverrides,
      },
    ],
  };
}

test("HSSP skips false bargains and flat tails while picking the optimal pair", () => {
  const out = previewModels(makeSnapshot([
    makeModel({ id: "gpt-6.1-terra", quality: 47, costPerTask: 1.08 }),
    makeModel({ id: "gpt-6.2-sol", quality: 54, costPerTask: 1.15 }),
    makeModel({ id: "gpt-6.3-astra", quality: 61.5, costPerTask: 8.1 }),
    makeModel({ id: "claude-fable-5.2", quality: 61.6, costPerTask: 33 }),
  ]));

  const pool = out.pools.default;
  assert.deepEqual(
    pool.proposedFavorites.map((m) => m.id),
    ["gpt-6.2-sol", "gpt-6.3-astra"],
  );
  assert.deepEqual(pool.proposedHides, ["claude-fable-5.2", "gpt-6.1-terra"]);
  assert.equal(pool.retainLastGood, false);
});

test("flat-cost free pools pick top 2 distinct models by quality then speed", () => {
  const out = previewModels(makeSnapshot(
    [
      makeModel({ id: "deepseek-v4.1-flash", quality: 38, costPerTask: 0, seconds: 12 }),
      makeModel({ id: "muse-ember-1.1", quality: 37, costPerTask: 0, seconds: 4 }),
      makeModel({ id: "mistral-5-flash", quality: 37, costPerTask: 0, seconds: 9 }),
      makeModel({ id: "nemotron-3.5", quality: 12.5, costPerTask: 0, seconds: 3 }),
    ],
    { costUnit: "requests/task", maxCost: 1 },
  ));

  const pool = out.pools.default;
  assert.deepEqual(
    pool.proposedFavorites.map((m) => m.id),
    ["deepseek-v4.1-flash", "muse-ember-1.1"],
  );
  assert.deepEqual(pool.proposedHides, ["mistral-5-flash", "nemotron-3.5"]);
});

test("prefers default-effort row when present and flags non-default fallback", () => {
  const out = previewModels(makeSnapshot(
    [
      makeModel({ id: "gpt-x", effort: "medium", quality: 52, costPerTask: 1.2 }),
      makeModel({ id: "gpt-x", effort: "max", quality: 62, costPerTask: 8 }),
      makeModel({ id: "gemini-y", effort: "xhigh", quality: 59, costPerTask: 7.5 }),
    ],
    { defaultEffort: "medium" },
  ));

  assert.deepEqual(out.pools.default.proposedFavorites, [
    {
      id: "gpt-x",
      effort: "medium",
      quality: 52,
      costPerTask: 1.2,
      source: "bench-v1",
    },
    {
      id: "gemini-y",
      effort: "xhigh",
      quality: 59,
      costPerTask: 7.5,
      source: "bench-v1",
      defaultEffort: "medium",
      nonDefaultEffort: true,
    },
  ]);
});

test("supports manualHide veto and preserves manual stars and unreviewed entries", () => {
  const out = previewModels(makeSnapshot([
    makeModel({ id: "gemini-carbon", quality: 60, costPerTask: 4, manualHide: true }),
    makeModel({ id: "gemini-helium", quality: 55, costPerTask: 3.75 }),
    makeModel({ id: "gemini-neon", quality: 59, costPerTask: 7.5 }),
    makeModel({ id: "openrouter/free", manual: true }),
    makeModel({ id: "offline", available: false, manual: true }),
    makeModel({ id: "draft-model", reviewed: false }),
  ]));

  const pool = out.pools.default;
  assert.deepEqual(
    pool.proposedFavorites.map((m) => m.id),
    ["gemini-helium", "gemini-neon"],
  );
  assert.deepEqual(pool.proposedHides, ["gemini-carbon"]);
  assert.deepEqual(pool.unreviewed, ["draft-model"]);
  assert.deepEqual(pool.manual, ["offline", "openrouter/free"]);
});

test("supports scale-invariant minQualityRatio anchored to snapshot global max", () => {
  const out = previewModels({
    benchmark: "aa-intelligence",
    pools: [
      {
        name: "paid",
        costUnit: "usd/task",
        minQualityRatio: 0.55,
        maxCost: 50,
        models: [
          makeModel({ id: "top-model", quality: 60, costPerTask: 8 }),
        ],
      },
      {
        name: "free-weak",
        costUnit: "requests/task",
        minQualityRatio: 0.55,
        maxCost: 1,
        models: [
          makeModel({ id: "weak-a", quality: 20, costPerTask: 0 }),
          makeModel({ id: "weak-b", quality: 25, costPerTask: 0 }),
        ],
      },
    ],
  });

  assert.deepEqual(out.pools.paid.proposedFavorites.map((m) => m.id), ["top-model"]);
  assert.deepEqual(out.pools["free-weak"].proposedFavorites, []);
  assert.equal(out.pools["free-weak"].retainLastGood, true);
});

test("does not emit duplicate model id when only one model is on the frontier", () => {
  const out = previewModels(makeSnapshot([
    makeModel({ id: "gpt-x", effort: "low", quality: 45, costPerTask: 1 }),
    makeModel({ id: "gpt-x", effort: "high", quality: 58, costPerTask: 4 }),
  ]));

  assert.equal(out.pools.default.proposedFavorites.length, 1);
  assert.equal(out.pools.default.proposedFavorites[0].id, "gpt-x");
  assert.deepEqual(out.pools.default.proposedHides, []);
});

test("throws on malformed reviewed entries and invalid top-level inputs", () => {
  assert.throws(() => previewModels(null), /Expected a snapshot object/);
  assert.throws(() => previewModels({ benchmark: "aa", pools: [null] }), /Invalid or duplicate quota pool/);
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
    () => previewModels(makeSnapshot([
      makeModel({ id: "dup", effort: "low" }),
      makeModel({ id: " dup ", effort: "low" }),
    ])),
    /Invalid or duplicate model entry/,
  );
});
