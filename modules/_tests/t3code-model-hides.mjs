import assert from "node:assert/strict";
import { mkdtempSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join, resolve } from "node:path";
import test from "node:test";

const { metadata, plan } = await import(resolve(process.argv[2]));
const policy = {
  instances: { opencode: { subscription: false }, codex: { subscription: true } },
  minQualityRatio: 0.55, maxCost: 2, artificialAnalysisKeyFile: "fixture",
};
const deep = "deepseek/deepseek-v4.1-flash-1214", grok = "x-ai/grok-4.7", kimi = "moonshotai/kimi-k3.2-flash";
const pool = "opencode/openrouter/metered";
const route = id => "openrouter/" + id;
const model = (id, name, quality, effort) => ({
  id, name, canonical_slug: id + "-20261201",
  benchmarks: { artificial_analysis: { intelligence_index: quality } },
  reasoning: { default_effort: effort, default_enabled: true },
});
const row = (creator, name, quality, cost, input = 0.3, output = 1.2, cache = 0.006) => ({
  pricing: { price_1m_input_tokens: input, price_1m_output_tokens: output, price_1m_cache_hit_tokens: cache },
  model_creator: { name: creator }, name,
  evaluations: { artificial_analysis_intelligence_index: quality },
  artificial_analysis_intelligence_index_cost: { total_cost: 999, cost_per_task: { total_cost: cost } },
});
const price = (input, output = input, cache_read) => ({ cost: { input, output, cache_read } });

function fixture(t) {
  const dir = mkdtempSync(join(tmpdir(), "t3-ranking-"));
  t.after(() => rmSync(dir, { recursive: true, force: true }));
  const file = join(dir, "key");
  writeFileSync(file, "fixture-key\n");
  const data = [
    { ...model(deep, "DeepSeek: DeepSeek V4.1 Flash 1214", 40, "high"),
      canonical_slug: "deepseek/deepseek-v4.1-flash-20261214" },
    model(grok, "SpaceXSI: Grok 4.7", 34, "high"),
    model(kimi, "MoonshotAI: Kimi K3.2 Flash", 44, "max"),
    model("openai/gpt-test", "OpenAI: GPT Test", 65, "medium"),
  ];
  const models = { [deep]: price(0.15, 0.6, 0.003), [grok]: price(2, 6, 0.5), [kimi]: price(0.3, 1.2, 0.006),
    [deep + ":free"]: price(0) };
  const catalogs = { opencode: Object.keys(models).map(route), codex: ["gpt-test"] };
  const pages = [
    [row("DeepSeek", "DeepSeek V4.1 Flash 1214 (Max)", 40, 1.17),
      row("SpaceX", "Grok 4.7 (Xhigh)", 34, 14.48, 2, 6, 0.5)],
    [row("DeepSeek", "DeepSeek V4.1 Flash 1214 (High)", 37, 1.14),
      row("SpaceX", "Grok 4.7 (High)", 34, 11.60, 2, 6, 0.5),
      row("Kimi", "Kimi K3.2 Flash (Max)", 44, 1.13)],
  ].map((data, i) => ({
    data, intelligence_index_version: 5.1,
    pagination: { page: i + 1, total_pages: 2, has_more: i === 0 },
  }));
  const requests = [];
  t.mock.method(globalThis, "fetch", async (url, options) => {
    requests.push([url, options.headers, options.redirect]);
    if (url === "https://openrouter.ai/api/v1/models") return Response.json({ data });
    if (url === "https://models.dev/api.json") return Response.json({ openrouter: { models } });
    const page = pages[Number(new URL(url).searchParams.get("page")) - 1];
    return page ? Response.json(page) : new Response("fixture-key", { status: 429 });
  });
  return { file, catalogs, data, models, pages, requests };
}

test("rank one version and effort by task cost, retain flat groups and route limits", async t => {
  const { file, catalogs, requests } = fixture(t);
  const fallback = plan(policy, catalogs, await metadata());
  assert.equal(requests.length, 2);
  assert.deepEqual(fallback.picks[pool], [route(kimi), route(deep)]);
  const snapshot = await metadata(file);
  assert.deepEqual(requests.filter(([, headers]) => headers), [1, 2].map(page => [
    "https://artificialanalysis.ai/api/v2/language/models/free?page=" + page,
    { "x-api-key": "fixture-key" }, "error",
  ]));
  assert.ok(!JSON.stringify(snapshot).includes("fixture-key"));
  assert.equal(snapshot.benchmark.version, 5.1);
  assert.equal(snapshot.benchmark.rows["deepseek/deepseek v4.1 flash 1214 (high)"].cost, 1.14);
  assert.deepEqual(snapshot.metered[deep].task, { quality: 37, estimatedCost: 0.57 });
  assert.deepEqual(snapshot.metered[kimi].task, { quality: 44, estimatedCost: 1.13 });
  assert.deepEqual(snapshot.metered[grok].task, { quality: 34, estimatedCost: 11.60 });
  const { picks, decisions, roles } = plan(policy, catalogs, JSON.parse(JSON.stringify(snapshot)));
  assert.deepEqual(picks, fallback.picks);
  assert.deepEqual(roles, { frontier: { instanceId: "codex", model: "gpt-test" },
    "free-preference": [route(deep + ":free")] });
  assert.deepEqual(roles, fallback.roles);
  assert.equal(decisions.opencode[route(grok)], false);
  const onlyGrok = { opencode: [route(grok)] };
  assert.deepEqual(plan(policy, onlyGrok, snapshot).picks, {});
  assert.equal(plan(policy, onlyGrok, snapshot).decisions.opencode[route(grok)], false);
  assert.deepEqual(plan({ ...policy, maxCost: 3 }, onlyGrok, snapshot).picks[pool], [route(grok)]);
});

test("reject ambiguous matches and hide unmatched releases below the catalog floor", async t => {
  const { file, data, models, catalogs, pages } = fixture(t);
  const older = "deepseek/deepseek-v4.1-flash";
  data.push(model(older, "DeepSeek: DeepSeek V4.1 Flash", 25, "high"),
    model("other/grok-4.7", "Other: Grok 4.7", 70, "high"));
  pages[0].data.push(row("Other", "DeepSeek V4.1 Flash (High)", 99, 0.01),
    row("DeepSeek", "DeepSeek V4.1 Flash (Low)", 98, 0.02),
    row("DeepSeek", "DeepSeek V4.1 Flash (High)", 97, 0),
    row("Kimi", "Kimi K3.2 Flash (Max)", 95, 0.1));
  for (const id of [older, "grok-4.7", deep + ":tee", "other/grok-4.7"]) {
    models[id] = price(0.01);
    catalogs.opencode.push(route(id));
  }
  const snapshot = await metadata(file);
  assert.equal(snapshot.metered[older].quality, 25);
  assert.equal(snapshot.metered["grok-4.7"], null);
  const result = plan(policy, catalogs, snapshot);
  assert.deepEqual(result.picks[pool], [route(deep)]);
  assert.deepEqual(result.decisions.opencode, {
    [route(deep)]: true, [route(grok)]: false, [route(deep + ":free")]: true, [route(older)]: false,
  });
});

test("discard partial refreshes, reuse complete costs with current route prices, or fall back per pool", async t => {
  const { file, catalogs, models, pages } = fixture(t);
  const { benchmark } = await metadata(file);
  const warnings = t.mock.method(console, "warn", () => {});
  pages[1].intelligence_index_version = 5.2;
  const mixed = await metadata(file);
  assert.equal(mixed.benchmark, undefined);
  assert.deepEqual(plan(policy, catalogs, mixed).picks[pool], [route(kimi), route(deep)]);
  pages.pop();
  models[kimi] = price(3);
  models[deep] = price(0.3, 1.2, 0.006);
  const cached = await metadata(file, benchmark);
  assert.equal(cached.benchmark, benchmark);
  assert.equal(cached.metered[deep].task.estimatedCost, 1.14);
  assert.deepEqual(plan(policy, catalogs, cached).picks[pool], [route(deep)]);
  assert.equal(warnings.mock.callCount(), 2);
  assert.ok(!JSON.stringify(warnings.mock.calls.map(c => c.arguments)).includes("fixture-key"));
});

test("fall back only for the route without a match and reject duplicate release names", async t => {
  const { file, data, catalogs } = fixture(t);
  data.push(model("moonshotai/kimi-k3.2-flash-preview", "MoonshotAI: Kimi K3.2 Flash", 44, "max"));
  const snapshot = await metadata(file);
  assert.equal(snapshot.metered[kimi].task, null);
  const other = "direct/" + kimi;
  snapshot.costs[other] = 1;
  catalogs.opencode.push(other);
  const { picks, decisions } = plan(policy, catalogs, snapshot);
  assert.deepEqual(picks[pool], [route(deep)]);
  assert.deepEqual(picks["opencode/direct/metered"], [other]);
  assert.equal(decisions.opencode[route(kimi)], undefined);
});

test("current shortlist uses Muse without borrowing SubQ Max or dropping the Grok price guard", async t => {
  const { file, data, models, catalogs, pages } = fixture(t);
  const muse = "meta/muse-ember-1.1", subq = "subquadratic/subq-savant-1.5";
  data.push(model(muse, "Meta: Muse Ember 1.1", 37, "max"),
    model(subq, "Subquadratic: SubQ Savant 1.5", 38, "high"));
  models[muse] = price(0.07, 0.35, 0.002);
  models[subq] = price(0.1);
  catalogs.opencode.push(route(muse), route(subq));
  // The public leaderboard omits deprecated Grok 4.7 and labels SubQ's Max run without an effort.
  for (const page of pages) page.data = page.data.filter(m => m.model_creator.name !== "SpaceX");
  pages[0].data.push(row("Meta", "Muse Ember 1.1 (Max)", 37.37, 0.0932, 0.07, 0.35, 0.002),
    row("Subquadratic", "SubQ Savant 1.5", 37.52, 0.919));
  const fallback = plan(policy, catalogs, await metadata());
  assert.deepEqual(fallback.picks[pool], [route(kimi), route(subq)]);
  const snapshot = await metadata(file);
  const measured = plan(policy, catalogs, snapshot);
  assert.deepEqual(plan({ ...policy, artificialAnalysisKeyFile: null }, catalogs, snapshot), fallback);
  assert.deepEqual(measured.picks[pool], [route(kimi), route(muse)]);
  assert.equal(measured.decisions.opencode[route(subq)], undefined);
  assert.equal(measured.decisions.opencode[route(grok)], false);
  assert.deepEqual(measured.roles, fallback.roles);
});

test("match hyphenated MiniMax and GLM releases only at the exact effort", async t => {
  const { file, data, pages, models } = fixture(t);
  const mini = "minimax/minimax-m4", glm = "z-ai/glm-5.3-flash";
  models[mini] = price(0.8, 3.1, 0.05);
  models[glm] = price(0.075, 0.25, 0.015);
  data.push(model(mini, "MiniMax: MiniMax M4", 43, "max"), model(glm, "Z.ai: GLM 5.3 Flash", 26, "max"));
  pages[0].data.push(row("MiniMax", "MiniMax-M4 (Max)", 43.39, 1.80, 0.8, 3.1, 0.05),
    row("MiniMax", "MiniMax-M4 (Low)", 37.8, 1.19), row("Z.ai", "GLM-5.3-Flash (Max)", 25.9, 1.25, 0.15, 0.5, 0.03));
  const { metered } = await metadata(file);
  assert.deepEqual(metered[mini].task, { quality: 43.39, estimatedCost: 1.80 });
  assert.deepEqual(metered[glm].task, { quality: 25.9, estimatedCost: 0.625 });
});

test("nullable AA fields do not invalidate other rows or pages", async t => {
  const { file, pages } = fixture(t);
  pages[0].data.push({ model_creator: null, name: "Unknown" },
    { ...row("Other", "No cost", 40, 1), artificial_analysis_intelligence_index_cost: null },
    { ...row("Other", "No tasks", 40, 1), artificial_analysis_intelligence_index_cost: { cost_per_task: null } },
    row("Other", "No score", null, 1));
  const { metered } = await metadata(file);
  assert.equal(metered[kimi].task.estimatedCost, 1.13);
  assert.equal(metered[deep].task.estimatedCost, 0.57);
});

test("do not estimate from missing reference prices, unequal ratios or unknown default effort", async t => {
  const { file, data, models, pages } = fixture(t);
  models[deep] = price(0.15, 0.6, 0.006);
  models[kimi] = price(0.3, 0.96, 0.006);
  pages[1].data[1].pricing = null;
  const { metered } = await metadata(file);
  for (const id of [deep, kimi, grok]) assert.ok(!metered[id].task);
  models[deep] = price(0.15, 0.6, 0.003);
  data[0].reasoning = { mandatory: false, default_effort: "high" };
  assert.ok(!(await metadata(file)).metered[deep].task);
});

test("a below-floor match cannot suppress route fallback or the token limit", async t => {
  const { file, pages, catalogs, models, data } = fixture(t);
  data[0].benchmarks.artificial_analysis.intelligence_index = 12;
  pages[1].data[0].evaluations.artificial_analysis_intelligence_index = 12;
  models[kimi] = price(0.3, 0.96, 0.006);
  const { picks, decisions } = plan(policy, catalogs, await metadata(file));
  assert.deepEqual(picks[pool], [route(kimi)]);
  assert.equal(decisions.opencode[route(grok)], false);
  assert.equal(decisions.opencode[route(deep)], false);
  // Even when the catalog score passes, a low AA score must not block fallback.
  data[0].benchmarks.artificial_analysis.intelligence_index = 40;
  assert.deepEqual(plan(policy, catalogs, await metadata(file)).picks[pool], [route(kimi), route(deep)]);
});

test("a route without any eligible pick still hides overpriced entries without scores", async t => {
  const { file } = fixture(t);
  const snapshot = await metadata(file);
  snapshot.costs["direct/unknown"] = 3;
  snapshot.costs["direct/other"] = 1;
  const { picks, decisions } = plan(policy, { opencode: ["direct/unknown", "direct/other"] }, snapshot);
  assert.deepEqual(picks, {});
  assert.deepEqual(decisions.opencode, { "direct/unknown": false });
});

test("non-OpenRouter routes use their own token prices and never borrow an effort", async t => {
  const { file } = fixture(t);
  const snapshot = await metadata(file);
  snapshot.costs["direct/" + deep] = 1.5;
  snapshot.costs["direct/" + kimi] = 1;
  const { picks } = plan(policy, { opencode: ["direct/" + deep, "direct/" + kimi] }, snapshot);
  assert.deepEqual(picks["opencode/direct/metered"], ["direct/" + kimi]);
});

test("an expensive dominated estimate cannot change the selected frontier pair", () => {
  const metered = {}, costs = {};
  const pick = () => plan(policy, { opencode: Object.keys(costs) }, { scores: {}, costs, metered }).picks[pool];
  function add(name, quality, estimatedCost) {
    metered[name] = { quality, task: { quality, estimatedCost } };
    costs[route(name)] = 1;
  }
  add("cheap", 37, 0.10);
  add("mid", 42, 0.50);
  add("best", 44, 1.20);
  const original = pick();
  add("dominated", 36, 20);
  assert.deepEqual(pick(), original);
});
