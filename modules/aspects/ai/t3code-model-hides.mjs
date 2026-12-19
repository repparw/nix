import { execFileSync } from "node:child_process";
import { readFileSync, renameSync, unlinkSync, writeFileSync } from "node:fs";
import { homedir, hostname, userInfo } from "node:os";
import { join } from "node:path";
import { pathToFileURL } from "node:url";

const byQuality = (a, b) =>
  b.quality - a.quality || a.cost - b.cost || (a.id < b.id ? -1 : a.id > b.id ? 1 : 0);

function pickHssp(frontier, minQ, maxCost) {
  const pos = frontier.map((m) => m.cost).filter((c) => c > 0);
  const floor = pos.length ? Math.min(...pos) / 2 : 1;
  const logC = (m) => Math.log(m.cost > 0 ? m.cost : floor);
  const refC = Math.log(Math.max(maxCost, frontier.at(-1).cost, floor)) + 0.25;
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

function selectPicks(eligible, minQ, maxCost) {
  if (!eligible.length) return [];
  const costs = eligible.map((m) => m.cost);
  if (Math.min(...costs) === Math.max(...costs)) {
    const seen = new Set();
    return [...eligible]
      .sort(byQuality)
      .filter((m) => !seen.has(m.id) && (seen.add(m.id), true))
      .slice(0, 2);
  }
  let best = -Infinity;
  const frontier = [...eligible]
    .sort((a, b) => a.cost - b.cost || byQuality(a, b))
    .filter((m) => m.quality > best && ((best = m.quality), true));
  return pickHssp(frontier, minQ, maxCost);
}

// OpenRouter publishes USD/token, not measured cost per task.
function blendedPrice(pricing) {
  const prices = [pricing?.prompt, pricing?.completion];
  if (!prices.every(p => (typeof p === "number" || typeof p === "string" && p.trim()) &&
      Number.isFinite(Number(p)) && Number(p) >= 0)) return null;
  return (3 * Number(prices[0]) + Number(prices[1])) * 250_000;
}

// Prefer exact publisher/model matches. Native clients also use bare names
// and spell Claude versions with hyphens. Keep the newest dated revision.
function indexBenchmarks(rows, catalog) {
  const prices = new Map(catalog.map(m => [m.canonical_slug, blendedPrice(m.pricing)]));
  const index = new Map();
  for (const row of rows) {
    const slug = row.model_permaslug;
    const quality = row.intelligence_index ?? row.coding_agent_index;
    if (!slug || !Number.isFinite(quality) || quality < 0 || quality > 100) continue;
    const name = slug.replace(/-\d{8}$/, "");
    const date = slug.slice(name.length + 1);
    const bare = name.split("/").at(-1);
    const price = blendedPrice(row.pricing) ?? prices.get(slug);
    const aliases = [slug, name, bare, bare.replaceAll(".", "-")];
    if (date) aliases.push(name + "-" + date.slice(4));
    for (const key of aliases) {
      if (!index.has(key) || index.get(key).date < date) index.set(key, { date, quality, price });
    }
  }
  if (!index.size) throw new Error("No scored benchmarks");
  return index;
}

function planModels(policy, caches, index, previous = {}) {
  if (policy.k !== 2) throw new Error("HSSP requires k = 2");
  const pools = new Map();
  const hiddenModels = {};
  const native = [];
  let maxQuality = 0;

  for (const [instanceId, slugs] of Object.entries(caches)) {
    const openCode = policy.drivers[instanceId] === "opencode";
    const hidden = hiddenModels[instanceId] = [];
    for (const id of slugs) {
      const provider = id.split("/")[0];
      const name = openCode ? id.slice(provider.length + 1) : id;
      const matches = list => list.includes(id) || list.includes(name);
      const priority = policy.instancePriority[id];
      const preferred = priority?.find(key => caches[key]?.includes(id));
      if (matches(policy.blocklist) || (preferred && preferred !== instanceId)) {
        hidden.push(id);
        continue;
      }
      if (matches(policy.allowlist) || matches(policy.promo)) continue;

      const free = /[:-]free$/.test(name);
      const pool = openCode ? provider + (free ? "-free" : "-paid") : instanceId;
      if (!pools.has(pool)) pools.set(pool, []);
      const score = index.get(name.replace(/[:-]free$/, ""));
      if (!score) continue;
      // A missing price cannot prove compliance with a paid cap. Keep
      // the model visible, but never guess that it costs zero.
      const cost = !openCode || free ? 0 : score.price;
      if (cost == null && policy.maxCost[pool] != null) continue;
      maxQuality = Math.max(maxQuality, score.quality);
      pools.get(pool).push({ id, instanceId, cost, quality: score.quality });
    }
  }

  const minQ = maxQuality * policy.minQualityRatio;
  const picks = {};
  const roles = {};
  for (const [pool, models] of pools) {
    // Without comparable prices, rank the whole uncapped pool by quality.
    if (models.some(m => m.cost == null)) {
      for (const m of models) m.cost = 0;
    }
    const cap = policy.maxCost[pool] ?? Math.max(0, ...models.map(m => m.cost));
    const eligible = models.filter(m => m.quality >= minQ && m.cost <= cap);
    const selected = selectPicks(eligible, minQ, cap).sort(byQuality);
    picks[pool] = selected.map(m => m.id);
    const retain = !selected.length && policy.retainLastGood;
    for (const m of models) {
      const hide = retain ? previous[m.instanceId]?.hiddenModels?.includes(m.id) : !selected.includes(m);
      if (hide) hiddenModels[m.instanceId].push(m.id);
    }
    if (retain) continue;
    if (pool === "opencode-free") roles["free-preference"] = picks[pool];
    if (policy.drivers[pool] && policy.drivers[pool] !== "opencode") native.push(...selected);
  }

  // Automatic agent roles use native subscriptions, never metered routers.
  const frontier = native.sort(byQuality)[0];
  if (frontier) {
    roles.frontier = { instanceId: frontier.instanceId, model: frontier.id };
    const standard = native.find(m => m.id !== frontier.id);
    if (standard) roles.standard = { instanceId: standard.instanceId, model: standard.id };
  }
  return { picks, hiddenModels, roles };
}

function readJson(path, fallback) {
  try {
    return JSON.parse(readFileSync(path, "utf8"));
  } catch (error) {
    if (error.code === "ENOENT") return fallback;
    if (error instanceof SyntaxError) throw new Error("Invalid JSON in " + path);
    throw error;
  }
}

async function benchmarks() {
  const auth = readJson(join(homedir(), ".local/share/opencode/auth.json"), {});
  const key = auth.openrouter?.key;
  const signal = AbortSignal.timeout(5000);
  async function get(path) {
    const response = await fetch("https://openrouter.ai/api/v1/" + path, {
      headers: key ? { Authorization: "Bearer " + key } : {},
      signal,
    });
    if (!response.ok) throw new Error("OpenRouter HTTP " + response.status);
    return (await response.json()).data;
  }
  const rows = await get("benchmarks?source=artificial-analysis");
  let catalog = [];
  if (rows.some(row => !row.pricing && (row.intelligence_index ?? row.coding_agent_index) != null)) {
    try {
      catalog = await get("models");
    } catch (error) {
      console.warn("Supplementary prices unavailable:", error.message);
    }
  }
  return indexBenchmarks(rows, catalog);
}

function saveSettings(path, settings, caches, hiddenModels) {
  const preferences = settings.providerModelPreferences ??= {};
  for (const [instance, hidden] of Object.entries(hiddenModels)) {
    const pref = preferences[instance] ??= {};
    const live = new Set(caches[instance]);
    const absent = (pref.hiddenModels ?? []).filter(id => !live.has(id));
    pref.hiddenModels = [...new Set([...absent, ...hidden])].sort();
  }
  const temp = path + "." + process.pid;
  writeFileSync(temp, JSON.stringify(settings, null, 2) + "\n", { flag: "wx", mode: 0o600 });
  try {
    renameSync(temp, path);
  } catch (error) {
    unlinkSync(temp);
    throw error;
  }
}

async function main(args) {
  const dry = args.includes("--dry-run");
  const [file, t3 = "t3"] = args.filter(arg => arg !== "--dry-run");
  if (!file && !dry) throw new Error("Expected policy.json [t3] or --dry-run");
  // Evaluate the checkout's policy even before the first activation.
  const policy = file ? readJson(file) : JSON.parse(execFileSync("nix", [
    "eval", "--no-update-lock-file", "--raw",
    ".#nixosConfigurations." + hostname() + ".config.home-manager.users." +
      userInfo().username + '.xdg.configFile."t3code/model-policy.json".source.text',
  ], { encoding: "utf8" }));

  const base = join(homedir(), ".t3");
  const caches = {};
  for (const instance of Object.keys(policy.drivers)) {
    try {
      const cache = readJson(join(base, "caches", instance + ".json"));
      if (!Array.isArray(cache?.models) || cache.enabled === false) continue;
      if (cache.status && cache.status !== "ready") continue;
      const slugs = cache.models.map(m => m?.slug).filter(id => typeof id === "string" && id);
      if (slugs.length) caches[instance] = [...new Set(slugs)];
    } catch (error) {
      console.warn("Skipping T3 cache:", error.message);
    }
  }
  if (!Object.keys(caches).length) return console.warn("No live T3 model caches");

  let index;
  try {
    index = await benchmarks();
  } catch (error) {
    if (!policy.retainLastGood) throw error;
    return console.warn("Keeping previous T3 model settings and roles:", error.message);
  }
  const path = join(base, "userdata/settings.json");
  const settings = readJson(path, {});
  const { picks, hiddenModels, roles } = planModels(
    policy, caches, index, settings.providerModelPreferences,
  );
  if (dry) {
    const counts = Object.fromEntries(Object.entries(hiddenModels).map(([k, v]) => [k, v.length]));
    return console.log(JSON.stringify({ picks, hiddenModels: counts, roles }, null, 2));
  }
  saveSettings(path, settings, caches, hiddenModels);
  for (const [key, value] of Object.entries(roles)) {
    try {
      execFileSync(t3, ["workflow", "store", "set", "roles/" + key, JSON.stringify(value)],
        { timeout: 10_000, stdio: "pipe" });
    } catch (error) {
      console.warn("T3 workflow store unavailable at roles/" + key + ":", error.message);
      break;
    }
  }
}

if (process.argv[1] && import.meta.url === pathToFileURL(process.argv[1]).href) {
  await main(process.argv.slice(2));
}
