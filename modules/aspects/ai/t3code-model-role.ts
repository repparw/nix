import { execFile } from "node:child_process";
import { promisify } from "node:util";

const exec = promisify(execFile);
const Role = Schema.Literals(["frontier", "free"]);
const Model = Schema.Struct({
  instanceId: Schema.String,
  model: Schema.String,
  options: Schema.optional(Schema.Array(Schema.Struct({
    id: Schema.String, value: Schema.Union([Schema.String, Schema.Boolean]),
  }))),
});

function allZero(value: unknown): boolean {
  if (value === 0) return true;
  if (!value || typeof value !== "object" || Array.isArray(value)) return false;
  const parts = Object.values(value);
  return parts.length > 0 && parts.every(allZero);
}

async function selectFree(preferred: readonly string[]) {
  const [local, response] = await Promise.all([
    exec("opencode", ["models", "--standalone"], { timeout: 60_000, maxBuffer: 4_000_000 }),
    fetch("https://opencode.ai/zen/v1/models", { cache: "no-store", signal: AbortSignal.timeout(15_000) }),
  ]);
  if (!response.ok) throw new Error("Zen catalog HTTP " + response.status);
  const available = new Set(local.stdout.trim().split(/\s+/));
  const free: string[] = [];
  for (const m of (await response.json()).data) {
    if (typeof m?.id !== "string" || !/^[a-z0-9._-]+-free$/.test(m.id)) continue;
    const id = "opencode/" + m.id;
    if (available.has(id) && m.type === "chat" && m.status !== "deprecated" &&
        m.capabilities?.tools?.supported === true && m.cost?.text?.input?.price === 0 &&
        m.cost?.text?.output?.price === 0 && allZero(m.cost)) free.push(id);
  }
  const model = preferred.find(id => free.includes(id)) ?? free.sort()[0];
  if (!model) throw new Error("No installed tool-capable Zen model with verified zero pricing");
  return { instanceId: "opencode", model };
}

T3.workflow("model-role", {
  version: 1, payload: Schema.Struct({ role: Role }), returns: Model,
}, Effect.fn(function* ({ role }: { role: typeof Role.Type }) {
  return yield* T3.step("resolve", { returns: Model }, Effect.gen(function* () {
    if (role === "frontier") {
      const choice = yield* T3.store.entry("roles/frontier", Model).get;
      if (Option.isSome(choice) && choice.value.instanceId.trim() && choice.value.model.trim()) {
        return choice.value;
      }
      return yield* Effect.fail(new Error("Configure roles/frontier in the T3 workflow store"));
    }
    const order = yield* T3.store.entry("roles/free-preference", Schema.Array(Schema.String)).get;
    return yield* Effect.tryPromise(() => selectFree(Option.getOrElse(order, () => [])));
  }));
}));
