#!/usr/bin/env node
import { readFileSync } from "node:fs";

const [file] = process.argv.slice(2);
if (!file || process.argv.length !== 3) {
  console.error("Usage: node .github/scripts/t3-model-preview.mjs snapshot.json");
  process.exit(2);
}
const { benchmark, pools } = JSON.parse(readFileSync(file, "utf8"));
const validString = (x) => typeof x === "string" && x.trim().length > 0;
const nonnegative = (x) => Number.isFinite(x) && x >= 0;
if (!validString(benchmark) || !Array.isArray(pools) || !pools.length) {
  throw new Error("Expected one benchmark and a nonempty pools array");
}
const idOrder = (a, b) => a.id < b.id ? -1 : a.id > b.id ? 1 : 0;
const tie = (a, b) =>
  (a.seconds ?? Infinity) - (b.seconds ?? Infinity) || idOrder(a, b);
const qualityOrder = (a, b) =>
  b.quality - a.quality || a.costPerTask - b.costPerTask || tie(a, b);

const result = Object.create(null);
for (const { name, costUnit, minQuality, minUpgrade = 3, maxCost, models } of pools) {
  if (!validString(name) || Object.hasOwn(result, name) ||
      !["usd/task", "requests/task", "allowance/task"].includes(costUnit) ||
      !nonnegative(minQuality) || minQuality > 100 ||
      !Number.isFinite(minUpgrade) || minUpgrade <= 0 ||
      !nonnegative(maxCost) || !Array.isArray(models)) {
    throw new Error("Invalid or duplicate quota pool");
  }
  const reviewed = [], unreviewed = [], manual = [], seen = new Set();
  for (const m of models) {
    if (!validString(m.id) || seen.has(m.id)) throw new Error("Invalid or duplicate model ID");
    seen.add(m.id);
    if (m.id === "openrouter/free" || m.id === "openrouter/openrouter/free") continue;
    if (m.manual === true) manual.push(m.id);
    // A manual favorite does not waive the evidence requirements for a recommendation.
    if (m.available === false) continue;
    if (m.available !== true || m.reviewed !== true || m.benchmark !== benchmark ||
        !validString(m.effort) || !validString(m.source) ||
        !nonnegative(m.quality) || m.quality > 100 || !nonnegative(m.costPerTask) ||
        (m.seconds != null && !nonnegative(m.seconds))) {
      unreviewed.push(m.id);
      continue;
    }
    reviewed.push(m);
  }
  const eligible = reviewed.filter(m => m.quality >= minQuality && m.costPerTask <= maxCost);
  const sorted = eligible.sort((a, b) => a.costPerTask - b.costPerTask || qualityOrder(a, b));
  // At a given cost only the best row can be on the frontier.
  let best = -Infinity;
  const frontier = sorted.filter(m => {
    if (m.quality <= best) return false;
    best = m.quality;
    return true;
  });
  const cheap = frontier[0];
  const strongest = frontier.at(-1);
  const picks = cheap ? [cheap] : [];
  if (strongest && strongest.quality - cheap.quality >= minUpgrade) picks.push(strongest);
  const kept = new Set([...manual, ...picks.map(m => m.id)]);
  result[name] = {
    costUnit,
    proposedFavorites: picks.map(({id, effort, quality, costPerTask, source}) =>
      ({id, effort, quality, costPerTask, source})),
    // An empty result is not permission to replace a last-good selection.
    proposedHides: picks.length
      ? reviewed.filter(m => !kept.has(m.id)).map(m => m.id).sort()
      : [],
    unreviewed: unreviewed.sort(),
    manual: manual.sort(),
    retainLastGood: picks.length === 0,
  };
}
console.log(JSON.stringify({ benchmark, pools: result }, null, 2));
