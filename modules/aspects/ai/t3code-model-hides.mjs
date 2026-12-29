import { execFileSync } from "node:child_process";
import { mkdirSync, readFileSync, renameSync, unlinkSync, writeFileSync } from "node:fs";
import { homedir } from "node:os";
import { join } from "node:path";
import { isDeepStrictEqual } from "node:util";

const base = join(homedir(), ".t3");
const byQuality = (a, b) => b.quality - a.quality || a.cost - b.cost ||
  b.date.localeCompare(a.date) || a.id.localeCompare(b.id);

// For a flat rate keep the two best scores. Otherwise maximize the area
// covered by two points on the quality vs log token-price frontier.
function selectPicks(eligible, minQ, maxCost) {
  if (eligible.length < 2) return eligible;
  const sorted = eligible.sort((a, b) => a.cost - b.cost || byQuality(a, b));
  if (sorted[0].cost === sorted.at(-1).cost) return sorted.slice(0, 2);
  const frontier = [];
  for (const m of sorted) {
    if (!frontier.length || m.quality > frontier.at(-1).quality) frontier.push(m);
  }
  if (frontier.length === 1) return frontier;
  const width = m => Math.log(maxCost / m.cost) + 0.25;
  let bestArea = -Infinity, best;
  for (const [i, a] of frontier.entries()) {
    for (const b of frontier.slice(i + 1)) {
      const area = width(a) * (a.quality - minQ + 1) + width(b) * (b.quality - a.quality);
      if (area > bestArea + 1e-12) [bestArea, best] = [area, [a, b]];
    }
  }
  return best.sort(byQuality);
}

function read(path, fallback) {
  try {
    return JSON.parse(readFileSync(path, "utf8"));
  } catch (error) {
    if (error.code === "ENOENT") return fallback;
    if (error instanceof SyntaxError) throw new Error("Invalid JSON in " + path);
    throw error;
  }
}

function write(path, value) {
  const temp = path + "." + process.pid;
  writeFileSync(temp, JSON.stringify(value, null, 2) + "\n", { flag: "wx", mode: 0o600 });
  try {
    renameSync(temp, path);
  } catch (error) {
    unlinkSync(temp);
    throw error;
  }
}

async function metadata() {
  async function get(url) {
    const response = await fetch(url, { signal: AbortSignal.timeout(8000) });
    if (!response.ok) throw new Error(url + " HTTP " + response.status);
    return response.json();
  }
  const [{ data }, providers] = await Promise.all([
    get("https://openrouter.ai/api/v1/models"),
    get("https://models.dev/api.json"),
  ]);
  // Never mix indexes or assign a bare name shared by different publishers.
  const scores = Object.create(null);
  for (const { id, canonical_slug: slug, benchmarks } of data) {
    const quality = benchmarks?.artificial_analysis?.intelligence_index;
    if (!Number.isFinite(quality) || quality < 0 || quality > 100 || id.includes(":")) continue;
    const name = slug.replace(/-\d{8}$/, "");
    const date = slug.slice(name.length + 1);
    const bare = name.split("/").at(-1);
    for (const key of [slug, id, name, bare, bare.replaceAll(".", "-")]) {
      const prior = scores[key];
      if (prior === null || (prior && prior.name !== name)) scores[key] = null;
      else if (!prior || prior.date < date) scores[key] = { name, quality, date };
    }
  }
  // Use the listed route's own USD per million tokens, including free tiers.
  const costs = {};
  for (const [provider, catalog] of Object.entries(providers)) {
    for (const [id, { cost }] of Object.entries(catalog.models ?? {})) {
      if ([cost?.input, cost?.output].every(p => Number.isFinite(p) && p >= 0)) {
        costs[provider + "/" + id] = (3 * cost.input + cost.output) / 4;
      }
    }
  }
  if (!Object.keys(scores).length || !Object.keys(costs).length) throw new Error("Missing scores or prices");
  return { scores, costs };
}

function catalog(id, driver) {
  const cache = read(join(base, "caches", id + ".json"));
  if (cache?.instanceId !== id || cache.driver !== driver || cache.status !== "ready" ||
      cache.enabled === false || cache.installed === false || cache.auth?.status === "unauthenticated" ||
      cache.availability === "unavailable" || cache.modelsRetained || cache.modelsIncomplete ||
      !Array.isArray(cache.models)) return [];
  return [...new Set(cache.models.filter(m => !m?.isCustom && !m?.isLegacy)
    .map(m => m?.slug).filter(slug => typeof slug === "string" && slug))].sort();
}

function plan(policy, catalogs, { scores, costs }) {
  const candidates = [];
  for (const [instance, ids] of Object.entries(catalogs)) {
    const { subscription } = policy.instances[instance];
    for (const id of ids) {
      const route = subscription ? "" : id.split("/", 1)[0];
      const name = subscription ? id : id.slice(route.length + 1).replace(/[:-]free$/, "");
      const score = scores[name];
      const cost = subscription ? 0 : costs[id];
      if (!Number.isFinite(score?.quality) || !Number.isFinite(cost)) continue;
      const kind = subscription ? "subscription" : cost === 0 ? "free" : "metered";
      const pool = [instance, route, kind].filter(Boolean).join("/");
      candidates.push({ id, instance, kind, pool, cost, ...score });
    }
  }

  const picks = {}, decisions = {}, roles = {}, selected = [];
  const floor = Math.max(0, ...candidates.map(m => m.quality)) * policy.minQualityRatio;
  for (const [pool, models] of Map.groupBy(candidates, m => m.pool)) {
    const eligible = models.filter(m => m.quality >= floor && m.cost <= policy.maxCost);
    const keep = selectPicks(eligible, floor, policy.maxCost);
    if (!keep.length) continue;
    picks[pool] = keep.map(m => m.id);
    selected.push(...keep);
    for (const m of models) (decisions[m.instance] ??= {})[m.id] = keep.includes(m);
  }
  selected.sort(byQuality);
  const best = selected.find(m => m.kind === "subscription");
  if (best) roles.frontier = { instanceId: best.instance, model: best.id };
  // Preferences only. The v1 workflow independently verifies current zero pricing.
  const free = selected.filter(m => m.kind === "free").map(m => m.id);
  if (free.length) roles["free-preference"] = free;
  return { picks, decisions, roles };
}

async function main(args) {
  const dry = args.includes("--dry-run"), watch = args.includes("--watch");
  const [file = join(homedir(), ".config/t3code/model-policy.json"), t3 = "t3"] =
    args.filter(arg => !arg.startsWith("--"));
  const policy = read(file);
  if (!policy) throw new Error("Pass the generated T3 model policy file or activate Home Manager first");
  const dir = join(process.env.XDG_CACHE_HOME || join(homedir(), ".cache"), "t3code");
  const state = join(dir, "model-ranking.json");
  const last = read(state, {});
  const catalogs = {};
  for (const [id, { driver }] of Object.entries(policy.instances)) {
    try {
      const ids = catalog(id, driver);
      if (ids.length) catalogs[id] = ids;
    } catch (error) {
      console.warn("Skipping T3 cache:", error.message);
    }
  }
  // Health and usage probes also rewrite provider caches. Only react to model changes.
  const changed = Object.keys(catalogs).filter(id =>
    !watch || !isDeepStrictEqual(last.catalogs?.[id], catalogs[id]));
  let snapshot = last.snapshot;
  if (!watch) {
    try {
      snapshot = await metadata();
    } catch (error) {
      console.warn("Could not refresh model scores and prices:", error.message);
    }
  }
  if (!snapshot) return console.warn("No benchmark snapshot. Keeping previous settings and roles.");

  const { picks, decisions, roles } = plan(policy, catalogs, snapshot);
  if (dry) return console.log(JSON.stringify({ picks, roles }, null, 2));
  if (watch && !changed.length && isDeepStrictEqual(last.roles, roles)) return;
  const pending = Object.entries(roles).filter(([key, value]) =>
    !watch || !isDeepStrictEqual(last.roles?.[key], value));

  const path = join(base, "userdata/settings.json");
  const settings = read(path, {});
  const prefs = settings.providerModelPreferences ??= {};
  let dirty = false;
  for (const id of changed) {
    const previous = prefs[id]?.hiddenModels ?? [];
    const hidden = new Set(previous);
    const favorites = new Set((settings.favorites ?? []).filter(f => f.provider === id).map(f => f.model));
    for (const [model, keep] of Object.entries(decisions[id] ?? {})) {
      if (keep || favorites.has(model)) hidden.delete(model);
      else hidden.add(model);
    }
    if (hidden.size === previous.length && previous.every(slug => hidden.has(slug))) continue;
    (prefs[id] ??= {}).hiddenModels = [...hidden];
    dirty = true;
  }
  if (dirty) write(path, settings);
  mkdirSync(dir, { recursive: true });
  // A killed publisher may have already changed T3. Never skip a retry on stale acknowledgments.
  if (pending.length) write(state, { snapshot });
  for (const [key, value] of pending) {
    try {
      execFileSync(t3, ["workflow", "store", "set", "roles/" + key, JSON.stringify(value)],
        { timeout: 10000, stdio: "pipe" });
    } catch {
      console.warn("Could not publish roles/" + key + ". Retry after T3 starts.");
      delete roles[key];
    }
  }
  write(state, { snapshot, catalogs, roles });
}

await main(process.argv.slice(2));
