import { execFileSync } from "node:child_process";
import { mkdirSync, readFileSync, renameSync, unlinkSync, writeFileSync } from "node:fs";
import { homedir } from "node:os";
import { join } from "node:path";
import { isDeepStrictEqual } from "node:util";

const base = join(homedir(), ".t3");
const byQuality = (a, b) => b.quality - a.quality || a.cost - b.cost ||
  b.date.localeCompare(a.date) || a.id.localeCompare(b.id);

// For a flat rate keep the two best scores. Otherwise maximize the area
// covered by two points on the quality vs log cost frontier.
function selectPicks(eligible, minQ, maxCost) {
  if (eligible.length < 2) return eligible;
  const sorted = eligible.sort((a, b) => a.cost - b.cost || byQuality(a, b));
  if (sorted[0].cost === sorted.at(-1).cost) return sorted.slice(0, 2);
  const frontier = [];
  for (const m of sorted) {
    if (!frontier.length || m.quality > frontier.at(-1).quality) frontier.push(m);
  }
  if (frontier.length === 1) return frontier;
  // The route ceiling is in token units. Only frontier points should set the task reference.
  const reference = maxCost ?? frontier.at(-1).cost;
  const width = m => Math.log(reference / m.cost) + 0.25;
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

async function get(url, headers) {
  const response = await fetch(url, { headers, redirect: "error", signal: AbortSignal.timeout(8000) });
  if (!response.ok) throw new Error(url + " HTTP " + response.status);
  return response.json();
}

const validQuality = q => Number.isFinite(q) && q >= 0 && q <= 100;

async function taskCosts(keyFile) {
  const key = readFileSync(keyFile, "utf8").trim();
  if (!key) throw new Error("Empty API key");
  const rows = Object.create(null);
  let version, pages;
  for (let page = 1; ; page++) {
    const url = "https://artificialanalysis.ai/api/v2/language/models/free?page=" + page;
    const { intelligence_index_version: v, pagination, data } = await get(url, { "x-api-key": key });
    version ??= v;
    pages ??= pagination?.total_pages;
    if (!Number.isFinite(v) || v <= 0 || v !== version || !Number.isSafeInteger(pages) ||
        pages < page || pagination?.page !== page || pagination.total_pages !== pages ||
        pagination.has_more !== (page < pages) || !Array.isArray(data) || !data.length) {
      throw new Error("Inconsistent Intelligence Index response");
    }
    for (const row of data) {
      if (typeof row?.model_creator?.name !== "string" || typeof row.name !== "string") continue;
      const quality = row.evaluations?.artificial_analysis_intelligence_index;
      const cost = row.artificial_analysis_intelligence_index_cost?.cost_per_task?.total_cost;
      const creator = row.model_creator.name.toLowerCase();
      const publisher = {
        spacex: "x-ai", spacexai: "x-ai", xai: "x-ai", kimi: "moonshotai", mistral: "mistralai", "z.ai": "z-ai",
      }[creator] ?? creator;
      const name = publisher + "/" + row.name.toLowerCase();
      // Ambiguous identities stay unranked even when only one row has a price.
      rows[name] = !(name in rows) && validQuality(quality) && Number.isFinite(cost) && cost > 0
        ? { quality, cost, pricing: row.pricing } : null;
    }
    if (page === pages) break;
  }
  if (!Object.values(rows).some(Boolean)) throw new Error("Missing task costs");
  return { version, rows };
}

// AA reports a reference cost, not route usage. Without per-component token
// counts we can only reprice it when the listed rates share one multiplier.
function estimateTask(row, route) {
  const ref = row?.pricing;
  if (!ref || !route) return null;
  const input = ref.price_1m_input_tokens, output = ref.price_1m_output_tokens;
  if (![input, output, route.input, route.output].every(x => Number.isFinite(x) && x > 0)) return null;
  const scale = route.input / input;
  const matches = (rate, base) => Number.isFinite(rate) && Number.isFinite(base) &&
    rate >= 0 && Math.abs(rate - base * scale) <= 1e-9 * rate;
  if (!matches(route.output, output)) return null;
  for (const [rate, base] of [
    [route.cache_read, ref.price_1m_cache_hit_tokens],
    [route.cache_write, ref.price_1m_cache_write_tokens],
  ]) {
    if (rate != null && base != null && !matches(rate, base)) return null;
  }
  const estimatedCost = row.cost * scale;
  return Number.isFinite(estimatedCost) && estimatedCost > 0 ? { quality: row.quality, estimatedCost } : null;
}

// The free API identifies effort in the full model name. Match the advertised
// default exactly, including release suffixes. Never infer effort from a score.
function benchmarkName({ id, name, reasoning }) {
  if (!name) return null;
  const publisher = id.split("/")[0];
  const effort = reasoning?.default_enabled === false || reasoning?.default_effort === "none"
    ? "non-reasoning" : reasoning?.default_effort;
  if (reasoning && effort !== "non-reasoning" &&
      (!effort || (!reasoning.mandatory && reasoning.default_enabled !== true))) return null;
  // AA uses MiniMax-M4 and GLM-5.3-Flash where OpenRouter displays spaces.
  const title = name.replace(/^[^:]+: /, "");
  const release = publisher === "minimax" || publisher === "z-ai" ? title.replaceAll(" ", "-") : title;
  return (publisher + "/" + release + (effort ? " (" + effort + ")" : "")).toLowerCase();
}

export async function metadata(keyFile, previous) {
  const [{ data }, providers] = await Promise.all([
    get("https://openrouter.ai/api/v1/models"),
    get("https://models.dev/api.json"),
  ]);
  let benchmark;
  if (keyFile) {
    try {
      benchmark = await taskCosts(keyFile);
    } catch {
      // Fetch and JSON errors can include request headers or response text.
      console.warn("Could not refresh Artificial Analysis task costs. Using cached data if available.");
      benchmark = previous;
    }
  }
  const scores = Object.create(null), metered = Object.create(null);
  const models = data.filter(m => !m.id.includes(":"));
  const identities = benchmark && Map.groupBy(models, benchmarkName);
  for (const model of models) {
    const { id, canonical_slug: slug, benchmarks } = model;
    const quality = benchmarks?.artificial_analysis?.intelligence_index;
    const name = slug.replace(/-\d{8}$/, "");
    const date = slug.slice(name.length + 1);
    // A shortened canonical slug can also be the ID of a different release.
    // Metered routes must resolve to one specific model, even on fallback.
    const short = id.split("/").at(-1);
    const identity = benchmark && benchmarkName(model);
    const task = identity && identities.get(identity).length === 1
      ? estimateTask(benchmark.rows[identity], providers.openrouter?.models?.[id]?.cost) : null;
    for (const key of new Set([slug, id, short, short.replaceAll(".", "-")])) {
      metered[key] = key in metered ? null : { quality, date, task: key === id ? task : null };
    }
    // Preserve the existing latest-release aliases for free and subscription picks.
    if (!validQuality(quality)) continue;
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
  return { scores, costs, metered, benchmark };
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

export function plan(policy, catalogs, { scores, costs, metered = scores }) {
  const candidates = [], decisions = {};
  for (const [instance, ids] of Object.entries(catalogs)) {
    const { subscription } = policy.instances[instance];
    for (const id of ids) {
      const route = subscription ? "" : id.split("/", 1)[0];
      const price = subscription ? 0 : costs[id];
      if (!Number.isFinite(price)) continue;
      const kind = subscription ? "subscription" : price === 0 ? "free" : "metered";
      const name = subscription ? id : id.slice(route.length + 1);
      const score = kind === "metered" ? metered[name]
        : scores[kind === "free" ? name.replace(/[:-]free$/, "") : name];
      // Apply the route limit independently of matches, quality and pool size.
      if (price > policy.maxCost) (decisions[instance] ??= {})[id] = false;
      // The default effort and scaled prices belong only to this OpenRouter route.
      const task = policy.artificialAnalysisKeyFile && route === "openrouter" && score?.task?.estimatedCost
        ? score.task : null;
      if (!task && !validQuality(score?.quality)) continue;
      const pool = [instance, route, kind].filter(Boolean).join("/");
      candidates.push({ id, instance, kind, pool, price, ...score, task });
    }
  }

  const picks = {}, roles = {}, selected = [];
  // OpenRouter's scores are unversioned. Compute each floor from its own index.
  const floor = Math.max(0, ...candidates.map(m => m.quality).filter(validQuality)) * policy.minQualityRatio;
  const taskFloor = Math.max(0, ...candidates.map(m => m.task?.quality ?? 0)) * policy.minQualityRatio;
  for (const [pool, models] of Map.groupBy(candidates, m => m.pool)) {
    // Fall back as a pool. Never compare dollars per task with dollars per million tokens.
    const affordable = models.filter(m => m.price <= policy.maxCost);
    // Preserve the catalog-wide quality guard even if AA covers only low-end
    // models. Never substitute a catalog score for the paired AA score.
    const eligible = affordable.filter(m => !validQuality(m.quality) || m.quality >= floor);
    const estimates = eligible.filter(m => m.task?.quality >= taskFloor)
      .map(m => ({ ...m, quality: m.task.quality, cost: m.task.estimatedCost }));
    const keep = estimates.length
      ? selectPicks(estimates, taskFloor)
      : selectPicks(eligible.filter(m => validQuality(m.quality))
        .map(m => ({ ...m, cost: m.price })), floor, policy.maxCost);
    if (!keep.length) continue;
    picks[pool] = keep.map(m => m.id);
    if (keep[0].kind !== "metered") selected.push(...keep);
    for (const m of affordable) {
      // Without an estimate preserve visibility if the legacy quality floor is met.
      if (estimates.length && !m.task && m.quality >= floor) continue;
      (decisions[m.instance] ??= {})[m.id] = picks[pool].includes(m.id);
    }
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
      snapshot = await metadata(policy.artificialAnalysisKeyFile, last.snapshot?.benchmark);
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

if (import.meta.main) await main(process.argv.slice(2));
