import { readFileSync } from "node:fs";
import { pathToFileURL } from "node:url";

const COST_UNITS = new Set(["usd/task", "requests/task", "allowance/task"]);
const ROUTER_IDS = new Set(["openrouter/free", "openrouter/openrouter/free"]);
const EPSILON = 1e-9;

const isObject = (x) => x !== null && typeof x === "object" && !Array.isArray(x);
const validString = (x) => typeof x === "string" && x.trim().length > 0;
const nonnegative = (x) => Number.isFinite(x) && x >= 0;

const idOrder = (a, b) => (a.id < b.id ? -1 : a.id > b.id ? 1 : 0);
const effortOrder = (a, b) => (a.effort < b.effort ? -1 : a.effort > b.effort ? 1 : 0);
const secondsOrder = (a, b) => {
  const aHas = a.seconds != null;
  const bHas = b.seconds != null;
  if (aHas && bHas) return a.seconds - b.seconds;
  if (aHas !== bHas) return aHas ? -1 : 1;
  return 0;
};
const tie = (a, b) => secondsOrder(a, b) || idOrder(a, b) || effortOrder(a, b);
const qualityOrder = (a, b) =>
  b.quality - a.quality || a.costPerTask - b.costPerTask || tie(a, b);

export function previewModels(snapshot) {
  if (!isObject(snapshot)) {
    throw new Error("Expected a snapshot object");
  }
  const { benchmark, pools } = snapshot;
  if (!validString(benchmark) || !Array.isArray(pools) || !pools.length) {
    throw new Error("Expected one benchmark and a nonempty pools array");
  }
  const benchmarkName = benchmark.trim();
  const result = Object.create(null);

  for (const pool of pools) {
    if (!isObject(pool)) {
      throw new Error("Invalid or duplicate quota pool");
    }
    const {
      name,
      costUnit,
      minQuality,
      minUpgrade = 3,
      maxCost,
      defaultEffort,
      models,
    } = pool;
    const poolName = validString(name) ? name.trim() : "";
    if (!poolName || Object.hasOwn(result, poolName) ||
        !COST_UNITS.has(costUnit) ||
        !nonnegative(minQuality) || minQuality > 100 ||
        !Number.isFinite(minUpgrade) || minUpgrade <= 0 ||
        !nonnegative(maxCost) ||
        (defaultEffort != null && !validString(defaultEffort)) ||
        !Array.isArray(models)) {
      throw new Error("Invalid or duplicate quota pool");
    }
    const poolDefaultEffort = defaultEffort != null ? defaultEffort.trim() : null;

    const reviewed = [];
    const reviewedIds = new Set();
    const unreviewed = new Set();
    const manual = new Set();
    const seen = new Set();

    for (const m of models) {
      if (!isObject(m) || !validString(m.id)) {
        throw new Error("Invalid or duplicate model ID");
      }
      const id = m.id.trim();
      const effort = validString(m.effort) ? m.effort.trim() : "";
      const key = `${id}\0${effort}`;
      if (seen.has(key)) {
        throw new Error(`Invalid or duplicate model entry: ${id}`);
      }
      seen.add(key);

      if (m.manual === true) manual.add(id);
      // A manual favorite does not waive the evidence requirements for a recommendation.
      if (m.router === true || ROUTER_IDS.has(id)) continue;
      if (m.available === false) continue;
      if (m.available !== true || m.reviewed !== true) {
        unreviewed.add(id);
        continue;
      }

      if (!validString(m.benchmark) || m.benchmark.trim() !== benchmarkName ||
          !effort || !validString(m.source) ||
          !nonnegative(m.quality) || m.quality > 100 ||
          !nonnegative(m.costPerTask) ||
          (m.seconds != null && !nonnegative(m.seconds)) ||
          (m.defaultEffort != null && !validString(m.defaultEffort))) {
        throw new Error(`Invalid reviewed model entry: ${id}`);
      }

      const effectiveDefaultEffort =
        m.defaultEffort != null ? m.defaultEffort.trim() : poolDefaultEffort;

      reviewedIds.add(id);
      reviewed.push({
        id,
        effort,
        quality: m.quality,
        costPerTask: m.costPerTask,
        seconds: m.seconds ?? null,
        source: m.source.trim(),
        defaultEffort: effectiveDefaultEffort,
        nonDefaultEffort:
          effectiveDefaultEffort !== null && effort !== effectiveDefaultEffort,
      });
    }

    const eligible = reviewed.filter(
      (m) => m.quality >= minQuality && m.costPerTask <= maxCost,
    );
    const sorted = eligible.sort(
      (a, b) => a.costPerTask - b.costPerTask || qualityOrder(a, b),
    );
    // At a given cost only the best row can be on the frontier.
    let best = -Infinity;
    const frontier = sorted.filter((m) => {
      if (m.quality <= best) return false;
      best = m.quality;
      return true;
    });

    // T3 favorites are keyed by model ID, so deduplicate picks by ID.
    const cheap = frontier[0];
    const strongest = cheap
      ? frontier.filter((m) => m.id !== cheap.id).at(-1)
      : undefined;
    const picks = cheap ? [cheap] : [];
    if (strongest && strongest.quality - cheap.quality >= minUpgrade - EPSILON) {
      picks.push(strongest);
    }

    const kept = new Set([...manual, ...unreviewed, ...picks.map((m) => m.id)]);
    result[poolName] = {
      costUnit,
      proposedFavorites: picks.map(
        ({ id, effort, quality, costPerTask, source, defaultEffort, nonDefaultEffort }) => ({
          id,
          effort,
          quality,
          costPerTask,
          source,
          ...(nonDefaultEffort ? { defaultEffort, nonDefaultEffort: true } : {}),
        }),
      ),
      // An empty result is not permission to replace a last-good selection.
      proposedHides: picks.length
        ? [...reviewedIds].filter((id) => !kept.has(id)).sort()
        : [],
      unreviewed: [...unreviewed].sort(),
      manual: [...manual].sort(),
      retainLastGood: picks.length === 0,
    };
  }

  return { benchmark: benchmarkName, pools: result };
}

if (process.argv[1] && import.meta.url === pathToFileURL(process.argv[1]).href) {
  const [file] = process.argv.slice(2);
  if (!file || process.argv.length !== 3) {
    console.error("Usage: node .github/scripts/t3-model-preview.mjs snapshot.json");
    process.exit(2);
  }
  const snapshot = JSON.parse(readFileSync(file, "utf8"));
  console.log(JSON.stringify(previewModels(snapshot), null, 2));
}
