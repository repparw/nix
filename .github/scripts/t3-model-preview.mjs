import { readFileSync } from "node:fs";
import { pathToFileURL } from "node:url";

const UNITS = new Set(["usd/task", "requests/task", "allowance/task"]);
const ROUTERS = new Set(["openrouter/free", "openrouter/openrouter/free"]);
const isObj = (x) => x !== null && typeof x === "object" && !Array.isArray(x);
const str = (x) => (typeof x === "string" ? x.trim() : "");
const nonneg = (x) => Number.isFinite(x) && x >= 0;

const cmpStr = (a, b) => (a < b ? -1 : a > b ? 1 : 0);
const tie = (a, b) =>
  (a.seconds != null && b.seconds != null
    ? a.seconds - b.seconds
    : (b.seconds != null) - (a.seconds != null)) ||
  cmpStr(a.id, b.id) ||
  cmpStr(a.effort, b.effort);
const byQuality = (a, b) =>
  b.quality - a.quality || a.costPerTask - b.costPerTask || tie(a, b);

function pickHssp(frontier, minQ, maxCost) {
  if (!frontier.length) return [];
  const pos = frontier.map((m) => m.costPerTask).filter((c) => c > 0);
  const floor = pos.length ? Math.min(...pos) / 2 : 1;
  const logC = (m) => Math.log(m.costPerTask > 0 ? m.costPerTask : floor);
  const refC = Math.log(Math.max(maxCost, frontier.at(-1).costPerTask, floor)) + 0.25;
  const refQ = Math.min(minQ, frontier[0].quality) - 1;
  const area1 = (m) => (refC - logC(m)) * (m.quality - refQ);

  let best = null, bestArea = -Infinity;
  for (let i = 0; i < frontier.length; i++) {
    const a = frontier[i], aArea = area1(a);
    for (let j = i + 1; j < frontier.length; j++) {
      const b = frontier[j];
      if (b.id === a.id) continue;
      const area = aArea + (refC - logC(b)) * (b.quality - a.quality);
      if (area > bestArea + 1e-12) [bestArea, best] = [area, [a, b]];
    }
  }
  return best ?? [frontier.reduce((a, b) => (area1(b) > area1(a) + 1e-12 ? b : a))];
}

export function previewModels(snapshot) {
  if (!isObj(snapshot)) throw new Error("Expected a snapshot object");
  const benchmark = str(snapshot.benchmark);
  if (!benchmark || !Array.isArray(snapshot.pools) || !snapshot.pools.length) {
    throw new Error("Expected one benchmark and a nonempty pools array");
  }

  const parsed = [], seenPools = new Set();
  let globalMaxQ = -Infinity;

  for (const pool of snapshot.pools) {
    if (!isObj(pool)) throw new Error("Invalid or duplicate quota pool");
    const name = str(pool.name);
    const hasQ = pool.minQuality != null, hasR = pool.minQualityRatio != null;
    if (!name || seenPools.has(name) || !UNITS.has(pool.costUnit) ||
        (!hasQ && !hasR) ||
        (hasQ && (!nonneg(pool.minQuality) || pool.minQuality > 100)) ||
        (hasR && (!nonneg(pool.minQualityRatio) || pool.minQualityRatio > 1)) ||
        !nonneg(pool.maxCost) ||
        (pool.defaultEffort != null && !str(pool.defaultEffort)) ||
        !Array.isArray(pool.models)) {
      throw new Error("Invalid or duplicate quota pool");
    }
    seenPools.add(name);
    const poolDef = pool.defaultEffort != null ? str(pool.defaultEffort) : null;
    const reviewed = [], reviewedIds = new Set(), unreviewed = new Set();
    const manual = new Set(), manualHides = new Set(), seen = new Set();

    for (const m of pool.models) {
      if (!isObj(m) || !str(m.id)) throw new Error("Invalid or duplicate model ID");
      const id = str(m.id), effort = str(m.effort), key = `${id}\0${effort}`;
      if (seen.has(key)) throw new Error(`Invalid or duplicate model entry: ${id}`);
      seen.add(key);

      if (m.manual === true) manual.add(id);
      if (m.manualHide === true) { manualHides.add(id); continue; }
      if (m.router === true || ROUTERS.has(id) || m.available === false) continue;
      if (m.available !== true || m.reviewed !== true) { unreviewed.add(id); continue; }

      if (str(m.benchmark) !== benchmark || !effort || !str(m.source) ||
          !nonneg(m.quality) || m.quality > 100 || !nonneg(m.costPerTask) ||
          (m.seconds != null && !nonneg(m.seconds)) ||
          (m.defaultEffort != null && !str(m.defaultEffort))) {
        throw new Error(`Invalid reviewed model entry: ${id}`);
      }
      const def = m.defaultEffort != null ? str(m.defaultEffort) : poolDef;
      globalMaxQ = Math.max(globalMaxQ, m.quality);
      reviewedIds.add(id);
      reviewed.push({
        id, effort, quality: m.quality, costPerTask: m.costPerTask,
        seconds: m.seconds ?? null, source: str(m.source),
        defaultEffort: def, nonDefaultEffort: def !== null && effort !== def,
      });
    }
    parsed.push({
      name, costUnit: pool.costUnit, maxCost: pool.maxCost,
      minQ: hasQ ? pool.minQuality : null, minR: hasR ? pool.minQualityRatio : null,
      reviewed, reviewedIds, unreviewed, manual, manualHides,
    });
  }

  const out = Object.create(null);
  for (const p of parsed) {
    const minQ = Math.max(
      p.minQ ?? 0,
      p.minR != null && Number.isFinite(globalMaxQ) ? p.minR * globalMaxQ : 0,
    );
    const hasDef = new Set(
      p.reviewed.filter((m) => m.defaultEffort && !m.nonDefaultEffort).map((m) => m.id),
    );
    const eligible = p.reviewed.filter(
      (m) => (!hasDef.has(m.id) || !m.nonDefaultEffort) &&
        m.quality >= minQ && m.costPerTask <= p.maxCost,
    );

    let picks = [];
    if (eligible.length) {
      const costs = eligible.map((m) => m.costPerTask);
      if (Math.min(...costs) === Math.max(...costs)) {
        const seenIds = new Set();
        for (const m of [...eligible].sort(byQuality)) {
          if (seenIds.has(m.id)) continue;
          seenIds.add(m.id);
          picks.push(m);
          if (picks.length === 2) break;
        }
      } else {
        let best = -Infinity;
        const frontier = [...eligible]
          .sort((a, b) => a.costPerTask - b.costPerTask || byQuality(a, b))
          .filter((m) => (m.quality > best ? ((best = m.quality), true) : false));
        picks = pickHssp(frontier, minQ, p.maxCost);
      }
    }

    const kept = new Set([...p.manual, ...p.unreviewed, ...picks.map((m) => m.id)]);
    const hides = new Set([
      ...p.manualHides,
      ...(picks.length ? [...p.reviewedIds].filter((id) => !kept.has(id)) : []),
    ]);
    for (const id of p.manual) hides.delete(id);

    out[p.name] = {
      costUnit: p.costUnit,
      proposedFavorites: picks.map(
        ({ id, effort, quality, costPerTask, source, defaultEffort, nonDefaultEffort }) => ({
          id, effort, quality, costPerTask, source,
          ...(nonDefaultEffort ? { defaultEffort, nonDefaultEffort: true } : {}),
        }),
      ),
      proposedHides: [...hides].sort(),
      unreviewed: [...p.unreviewed].sort(),
      manual: [...p.manual].sort(),
      retainLastGood: picks.length === 0,
    };
  }
  return { benchmark, pools: out };
}

if (process.argv[1] && import.meta.url === pathToFileURL(process.argv[1]).href) {
  const [file] = process.argv.slice(2);
  if (!file || process.argv.length !== 3) {
    console.error("Usage: node .github/scripts/t3-model-preview.mjs snapshot.json");
    process.exit(2);
  }
  console.log(JSON.stringify(previewModels(JSON.parse(readFileSync(file, "utf8"))), null, 2));
}
