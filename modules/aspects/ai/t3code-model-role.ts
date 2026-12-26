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

function zero(value: unknown) {
  return value === 0 || (typeof value === "string" && /^0(?:\.0+)?$/.test(value));
}

function allZero(value: unknown): boolean {
  if (!value || typeof value !== "object" || Array.isArray(value)) return zero(value);
  const parts = Object.values(value);
  return parts.length > 0 && parts.every(allZero);
}

// Only the provider can confirm current charges. A free label alone is insufficient.
async function verified(provider: string, url: string, eligible: (m: any) => boolean) {
  const response = await fetch(url, { cache: "no-store", signal: AbortSignal.timeout(15_000) });
  if (!response.ok) throw new Error(provider + " HTTP " + response.status);
  const ids: string[] = [];
  for (const m of (await response.json()).data) {
    if (typeof m?.id === "string" && m.status !== "deprecated" && eligible(m)) ids.push(provider + "/" + m.id);
  }
  return ids;
}

async function selectFree(preferred: readonly string[]) {
  const [local, catalogs] = await Promise.all([
    exec("@opencode@", ["models", "--standalone"], { timeout: 60_000, maxBuffer: 4_000_000 }),
    Promise.allSettled([
      verified("opencode", "https://opencode.ai/zen/v1/models", m =>
        /^[a-z0-9._-]+-free$/.test(m.id) && m.type === "chat" && m.capabilities?.tools?.supported === true &&
        zero(m.cost?.text?.input?.price) && zero(m.cost?.text?.output?.price) && allZero(m.cost)),
      verified("openrouter", "https://openrouter.ai/api/v1/models", m =>
        /^[a-z0-9._-]+\/[a-z0-9._-]+:free$/.test(m.id) && m.expiration_date == null &&
        Array.isArray(m.architecture?.output_modalities) && m.architecture.output_modalities.includes("text") &&
        Array.isArray(m.supported_parameters) && m.supported_parameters.includes("tools") &&
        zero(m.pricing?.prompt) && zero(m.pricing?.completion) && allZero(m.pricing)),
    ]),
  ]);
  const verifiedIds = new Set(catalogs.flatMap(c => c.status === "fulfilled" ? c.value : []));
  const free = local.stdout.trim().split(/\s+/).filter(id => verifiedIds.has(id));
  const model = preferred.find(id => free.includes(id)) ?? free.sort()[0];
  if (!model) throw new Error("No installed tool-capable model with verified zero pricing");
  return { instanceId: "opencode", model };
}

T3.workflow("model-role", {
  version: 2, payload: Schema.Struct({ role: Role }), returns: Model,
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
