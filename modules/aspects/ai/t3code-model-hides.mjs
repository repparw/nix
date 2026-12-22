import { readFileSync, renameSync, unlinkSync, writeFileSync } from "node:fs";
import { homedir } from "node:os";
import { join } from "node:path";

const base = join(homedir(), ".t3");
const helium = /^gemini-(?:\d+(?:[.-]\d+)*-)?helium$/;
const hydrogen = /^gemini-(?:\d+(?:[.-]\d+)*-)?hydrogen$/;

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

function candidates(id) {
  const cache = read(join(base, "caches", id + ".json"));
  if (cache?.instanceId !== id || cache.driver !== "antigravity" || cache.status !== "ready" ||
      cache.enabled === false || cache.installed === false || cache.auth?.status === "unauthenticated" ||
      cache.availability === "unavailable" || cache.modelsRetained || cache.modelsIncomplete ||
      !Array.isArray(cache.models)) return [];

  // A provider can advertise a family as an alias of its runtime slug.
  const models = cache.models.filter(m => typeof m?.slug === "string" && m.slug && !m.isCustom);
  const family = pattern => models
    .filter(m => pattern.test(m.slug) || (Array.isArray(m.aliases) && m.aliases.some(a => pattern.test(a))))
    .map(m => m.slug)
    .sort((a, b) => b.localeCompare(a, "en", { numeric: true }));
  return [...new Set([...family(helium), ...family(hydrogen)])];
}

const args = process.argv.slice(2);
const stamp = process.env.XDG_RUNTIME_DIR &&
  join(process.env.XDG_RUNTIME_DIR, "t3code-antigravity-catalog.json");
const last = stamp ? read(stamp, {}) : {};
const changed = {};
for (const id of args.filter(arg => arg !== "--watch")) {
  try {
    const choices = candidates(id);
    // A quota update rewrites the cache too. Leave manual edits alone.
    if (!choices.length || (args.includes("--watch") && JSON.stringify(last[id]) === JSON.stringify(choices))) continue;
    changed[id] = choices;
  } catch (error) {
    console.warn("Skipping T3 cache:", error.message);
  }
}

if (Object.keys(changed).length) {
  const file = join(base, "userdata/settings.json");
  const settings = read(file);
  if (!settings) process.exit(0);
  const preferences = settings.providerModelPreferences ??= {};
  let dirty = false;
  for (const [id, [keep, ...others]] of Object.entries(changed)) {
    const previous = preferences[id]?.hiddenModels ?? [];
    // Clear stale Helium hides before a rollout reaches this account.
    const hidden = new Set(previous.filter(slug => slug !== keep && !helium.test(slug)));
    for (const slug of others) hidden.add(slug);
    if (hidden.size === previous.length && previous.every(slug => hidden.has(slug))) continue;
    (preferences[id] ??= {}).hiddenModels = [...hidden];
    dirty = true;
  }
  if (dirty) write(file, settings);
  if (stamp) write(stamp, { ...last, ...changed });
}
