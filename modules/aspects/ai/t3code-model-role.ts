import { execFile } from "node:child_process";
import { promisify } from "node:util";

const { workflow, step, store } = T3;
const exec = promisify(execFile);
const Model = Schema.Struct({
  instanceId: Schema.String,
  model: Schema.String,
  options: Schema.optional(Schema.Array(Schema.Struct({
    id: Schema.String, value: Schema.Union([Schema.String, Schema.Boolean]),
  }))),
});
const Selection = Schema.NullOr(Model);
const Role = Schema.Literals(["standard", "frontier", "free"]);
const Zen = Schema.Struct({ data: Schema.Array(Schema.Unknown) });
const parseZen = Schema.decodeUnknownSync(Zen);

function record(x: unknown): x is Record<string, unknown> {
  return x !== null && typeof x === "object" && !Array.isArray(x);
}
function zero(x: unknown): boolean {
  return x === 0 || (record(x) && Object.keys(x).length > 0 && Object.values(x).every(zero));
}

function eligible(m: unknown, available: Set<string>): string[] {
  if (!record(m) || typeof m.id !== "string" || !/^[a-z0-9._-]+-free$/.test(m.id) ||
      !available.has("opencode/" + m.id) || m.type !== "chat" || m.status === "deprecated" ||
      !record(m.capabilities) || !record(m.capabilities.tools) || m.capabilities.tools.supported !== true ||
      !record(m.cost) || !record(m.cost.text) || !record(m.cost.text.input) || !record(m.cost.text.output) ||
      m.cost.text.input.price !== 0 || m.cost.text.output.price !== 0 || !zero(m.cost)) return [];
  return ["opencode/" + m.id];
}

// Respect local availability and current published pricing. No cached or paid fallback.
async function selectFree(preferred: readonly string[]) {
  const [local, response] = await Promise.all([
    exec("opencode", ["models"], { timeout: 60_000, maxBuffer: 4_000_000 }),
    fetch("https://opencode.ai/zen/v1/models", { cache: "no-store", signal: AbortSignal.timeout(15_000) }),
  ]);
  if (!response.ok) throw new Error("Zen catalog HTTP " + response.status);
  const available = new Set(local.stdout.trim().split(/\s+/));
  const free = parseZen(await response.json()).data.flatMap(m => eligible(m, available)).sort();
  const model = preferred.find(id => free.includes(id)) ?? free[0];
  if (!model) throw new Error("No installed tool-capable Zen model with verified zero pricing");
  return { instanceId: "opencode", model };
}

// A null selection tells the caller to omit model and inherit the project default.
const resolveRole = Effect.fn(function* ({ role }: { role: typeof Role.Type }) {
  return yield* step("resolve", { returns: Selection }, Effect.gen(function* () {
    if (role !== "free") {
      const choice = yield* store.entry("roles/" + role, Model).get;
      if (Option.isSome(choice) && choice.value.instanceId.trim() && choice.value.model.trim()) {
        return choice.value;
      }
      if (role === "standard") return null;
      return yield* Effect.fail(new Error("Configure roles/frontier in the T3 workflow store"));
    }
    const order = yield* store.entry("roles/free-preference", Schema.Array(Schema.String)).get;
    return yield* Effect.tryPromise({
      try: () => selectFree(Option.getOrElse(order, () => [])),
      catch: cause => cause,
    });
  }));
});

const contract = { payload: Schema.Struct({ role: Role }), returns: Selection };
workflow("model-role", { version: 2, ...contract }, resolveRole);
// Keep bump-pr@3 and fork-sync working until both callers migrate.
workflow("model-role", { version: 1, ...contract }, resolveRole);
