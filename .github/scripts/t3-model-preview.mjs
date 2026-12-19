import { readFileSync } from "node:fs";
import { pathToFileURL } from "node:url";

const COST_UNITS = new Set(["usd/task", "requests/task", "allowance/task"]);
const ROUTER_IDS = new Set(["openrouter/free", "openrouter/openrouter/free"]);
const COST_REF_LOG_PAD = 0.25;
const QUALITY_REF_PAD = 1;
const EPSILON = 1e-12;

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

function selectTopDistinct(rows, limit = 2) {
  const picks = [];
  const pickedIds = new Set();
  for (const row of [...rows].sort(qualityOrder)) {
    if (pickedIds.has(row.id)) continue;
    pickedIds.add(row.id);
    picks.push(row);
    if (picks.length === limit) break;
  }
  return picks;
}

function selectHsspPair(frontier, minQuality, maxCost) {
  if (!frontier.length) return [];

  const positiveCosts = frontier.map((m) => m.costPerTask).filter((c) => c > 0);
  const costFloor = positiveCosts.length ? Math.min(...positiveCosts) / 2 : 1;
  const logC = (m) => Math.log(m.costPerTask > 0 ? m.costPerTask : costFloor);
  const logRefC =
    Math.log(Math.max(maxCost, frontier.at(-1).costPerTask, costFloor)) +
    COST_REF_LOG_PAD;
  const refQ = Math.min(minQuality, frontier[0].quality) - QUALITY_REF_PAD;

  let bestPair = null;
  let bestPairArea = -Infinity;
  for (let i = 0; i < frontier.length; i++) {
    const a = frontier[i];
    const areaA = (logRefC - logC(a)) * (a.quality - refQ);
    for (let j = i + 1; j < frontier.length; j++) {
      const b = frontier[j];
      if (b.id === a.id) continue;
      const area = areaA + (logRefC - logC(b)) * (b.quality - a.quality);
      if (area > bestPairArea + EPSILON) {
        bestPairArea = area;
        bestPair = [a, b];
      }
    }
  }
  if (bestPair) return bestPair;

  let bestSingle = frontier[0];
  let bestSingleArea = -Infinity;
  for (const m of frontier) {
    const area = (logRefC - logC(m)) * (m.quality - refQ);
    if (area > bestSingleArea + EPSILON) {
      bestSingleArea = area;
      bestSingle = m;
    }
  }
  return [bestSingle];
}

export function previewModels(snapshot) {
  if (!isObject(snapshot)) {
    throw new Error("Expected a snapshot object");
  }
  const { benchmark, pools } = snapshot;
  if (!validString(benchmark) || !Array.isArray(pools) || !pools.length) {
    throw new Error("Expected one benchmark and a nonempty pools array");
  }
  const benchmarkName = benchmark.trim();
  const parsedPools = [];
  const poolNames = new Set();
  let globalMaxQuality = -Infinity;

  for (const pool of pools) {
    if (!isObject(pool)) {
      throw new Error("Invalid or duplicate quota pool");
    }
    const {
      name,
      costUnit,
      minQuality,
      minQualityRatio,
      maxCost,
      defaultEffort,
      models,
    } = pool;
    const poolName = validString(name) ? name.trim() : "";
    const hasMinQ = minQuality != null;
    const hasMinRatio = minQualityRatio != null;
    if (!poolName || poolNames.has(poolName) ||
        !COST_UNITS.has(costUnit) ||
        (!hasMinQ && !hasMinRatio) ||
        (hasMinQ && (!nonnegative(minQuality) || minQuality > 100)) ||
        (hasMinRatio && (!nonnegative(minQualityRatio) || minQualityRatio > 1)) ||
        !nonnegative(maxCost) ||
        (defaultEffort != null && !validString(defaultEffort)) ||
        !Array.isArray(models)) {
      throw new Error("Invalid or duplicate quota pool");
    }
    poolNames.add(poolName);
    const poolDefaultEffort = defaultEffort != null ? defaultEffort.trim() : null;

    const reviewed = [];
    const reviewedIds = new Set();
    const unreviewed = new Set();
    const manual = new Set();
    const manualHides = new Set();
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
      if (m.manualHide === true) {
        manualHides.add(id);
        continue;
      }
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

      if (m.quality > globalMaxQuality) globalMaxQuality = m.quality;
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

    parsedPools.push({
      poolName,
      costUnit,
      minQuality: hasMinQ ? minQuality : null,
      minQualityRatio: hasMinRatio ? minQualityRatio : null,
      maxCost,
      reviewed,
      reviewedIds,
      unreviewed,
      manual,
      manualHides,
    });
  }

  const result = Object.create(null);
  for (const p of parsedPools) {
    const effectiveMinQuality = Math.max(
      p.minQuality ?? 0,
      p.minQualityRatio != null && Number.isFinite(globalMaxQuality)
        ? p.minQualityRatio * globalMaxQuality
        : 0,
    );

    // Prefer a model's default-effort row when present; otherwise fall back to available rows.
    const defaultMatchingIds = new Set(
      p.reviewed
        .filter((m) => m.defaultEffort !== null && !m.nonDefaultEffort)
        .map((m) => m.id),
    );
    const candidates = p.reviewed.filter(
      (m) => !defaultMatchingIds.has(m.id) || !m.nonDefaultEffort,
    );

    const eligible = candidates.filter(
      (m) => m.quality >= effectiveMinQuality && m.costPerTask <= p.maxCost,
    );

    let picks = [];
    if (eligible.length) {
      const costs = eligible.map((m) => m.costPerTask);
      const flatCost = Math.min(...costs) === Math.max(...costs);
      if (flatCost) {
        picks = selectTopDistinct(eligible, 2);
      } else {
        const sorted = [...eligible].sort(
          (a, b) => a.costPerTask - b.costPerTask || qualityOrder(a, b),
        );
        // At a given cost only the best row can be on the frontier.
        let best = -Infinity;
        const frontier = sorted.filter((m) => {
          if (m.quality <= best) return false;
          best = m.quality;
          return true;
        });
        picks = selectHsspPair(frontier, effectiveMinQuality, p.maxCost);
      }
    }

    const kept = new Set([...p.manual, ...p.unreviewed, ...picks.map((m) => m.id)]);
    const hideIds = new Set([
      ...p.manualHides,
      ...(picks.length ? [...p.reviewedIds].filter((id) => !kept.has(id)) : []),
    ]);
    for (const id of p.manual) hideIds.delete(id);

    result[p.poolName] = {
      costUnit: p.costUnit,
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
      proposedHides: [...hideIds].sort(),
      unreviewed: [...p.unreviewed].sort(),
      manual: [...p.manual].sort(),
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
