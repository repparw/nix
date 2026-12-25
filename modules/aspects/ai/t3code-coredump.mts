import { createHash } from "node:crypto";

// Staged only. The hook URL is a secret. Use a dedicated minimal Grafana
// payload: T3 persists the request, including headers, before running steps.
const Delivery = Schema.Struct({
  truncatedAlerts: Schema.optional(Schema.Number),
  alerts: Schema.Array(Schema.Struct({
    labels: Schema.Struct({
      alertname: Schema.Literal("fleet_cloud_coredump"),
      service: Schema.Literal("systemd-coredump"),
      host: Schema.Literals(["alpha", "pi", "epsilon"]),
    }),
    fingerprint: Schema.String,
    startsAt: Schema.String,
    status: Schema.Literals(["firing", "resolved"]),
  })),
});

function incidents(request: typeof T3.WebhookRequest.Type) {
  try {
    if (request.method !== "POST" || Buffer.byteLength(request.body) > 65536
        || "authorization" in request.headers || "cookie" in request.headers) throw Error();
    const group = Schema.decodeUnknownSync(Delivery)(JSON.parse(request.body));
    if (group.truncatedAlerts || !group.alerts.length || group.alerts.length > 64) throw Error();
    const batch = new Map<string, { host: string; start: number; status: "firing" | "resolved" }>();
    for (const { labels, fingerprint, startsAt, status } of group.alerts) {
      const start = Date.parse(startsAt);
      if (!/^[a-f0-9]{8,64}$/i.test(fingerprint) || !Number.isFinite(start)
          || !/^\d{4}-\d\d-\d\dT\d\d:\d\d:\d\d(?:\.\d+)?(?:Z|[+-]\d\d:\d\d)$/.test(startsAt)) throw Error();
      // Same identity as Epsilon. Resolution wins even within a mixed batch.
      const id = createHash("sha256").update(fingerprint.toLowerCase() + "\0" + startsAt).digest("hex");
      const previous = batch.get(id);
      if (previous && previous.host !== labels.host) throw Error();
      if (previous?.status !== "resolved") batch.set(id, { host: labels.host, start, status });
    }
    return [...batch].sort(([a], [b]) => a.localeCompare(b));
  } catch {
    throw new Error("Expected a complete fleet coredump notification");
  }
}

const Change = Schema.Struct({
  status: Schema.Literals(["firing", "resolved"]),
  run: Schema.String,
});

T3.workflow("fleet-coredump-review", {
  version: 1,
  payload: T3.WebhookRequest,
  triggers: [T3.webhook("fleet-coredump", {
    key: request => createHash("sha256").update(JSON.stringify(incidents(request))).digest("hex"),
  })],
}, Effect.fn(function* (request, run) {
  const batch = incidents(request);
  // A retry can contain a different group. Claim each transition atomically
  // and let the same run replay a step interrupted after its store commit.
  const changes = yield* T3.step("record", { returns: Schema.Array(Schema.String) },
    T3.store.transaction(Effect.gen(function* () {
      const changed: string[] = [];
      for (const [id, { status }] of batch) {
        const row = T3.store.entry("fleet-coredump/" + id, Change);
        const old = Option.getOrUndefined(yield* row.get);
        if (!old || (old.status === "firing" && status === "resolved")) {
          yield* row.set({ status, run: run.id });
        } else if (old.run !== run.id) continue;
        changed.push(id);
      }
      return changed;
    })));
  if (!changes.length) return yield* T3.skip("Already recorded");

  // Only produce a local investigation window. Grafana owns paging.
  const review = batch.filter(([id]) => changes.includes(id)).map(([, incident]) => {
    const { host, start, status } = incident;
    const from = new Date(start - 15 * 60_000).toISOString();
    const to = new Date(start).toISOString();
    const expr = `{source="journald",host="${host}",identifier=~"systemd-coredump|[(]coredump-worker[)]",level="crit"} |~ "^Process [0-9]+ [(]" !~ "^Process [0-9]+ [(]wine64-preloade"`;
    return { host, status, from, to, datasource: "grafanacloud-logs", expr };
  });
  yield* T3.subject("https://repparw.grafana.net/alerting/grafana/fleet_cloud_coredump/view");
  yield* T3.title(review.map(item => item.host + " coredump " + item.status).join(", "));
  return review;
}));
