# T3 model shortlist preview

This is a follow-up to #893, not a live setting change. Aim for one routine model and, when the score gain justifies keeping it, one stronger model per actual usage pool. Group by shared billing or rate limit, not host, provider instance, or model lab. Keep paid OpenRouter, named OpenRouter free models, and NVIDIA free separate. Do not rely on another model in the same pool for quota fallback.

```sh
node .github/scripts/t3-model-preview.mjs docs/architecture/t3-model-preview.example.json
```

The fixture is synthetic. The command reads one file and emits JSON; it does not access accounts, run inference, update a picker, or schedule anything.

## Snapshot and selection

1. Map an exact model and effort to one comparable benchmark version and harness. Use [Artificial Analysis](https://artificialanalysis.ai/data-api/docs/reference) score and measured cost per task, not raw dollars per million tokens. For paid OpenRouter, reprice the benchmark run from its token breakdown and the [endpoint's rates](https://openrouter.ai/docs/api/api-reference/models/get-models) when available; otherwise use AA's reported task cost as an explicitly labeled proxy. Do not mix benchmark versions or unmarked cost bases in a pool.
2. For free request-limited pools use requests per comparable successful task once measured. For subscriptions use measured allowance per task, not pay-as-you-go token prices. Missing figures are unknown, not zero. Keep source and effort on each record. The snapshot producer, not this script, verifies route availability, tool support, explicit review, and exact endpoint matching.
3. Drop points no better in quality and no cheaper in cost. Use a minimum quality and maximum per-task cost for each pool. Pick the cheapest qualifying point and add the highest-quality point only when its gain clears the configured threshold (default three points). Time only breaks equal quality/cost. Keep one benchmarked effort per exact picker ID in a snapshot; the favorite itself is a model, not an effort setting.
4. New/unreviewed IDs remain visible and do not become automatic fallbacks or favorites. Preserve manual stars. An empty eligible pool never proposes hides. Keep the multi-model `openrouter/free` router excluded from the shortlist independently of benchmark results.

Before wiring the preview into Nix, inspect a real snapshot side by side with the current picker. Automate read-only refresh first with a last-good snapshot on upstream errors; add no live writer until intended visibility and manual-star preservation have been verified. Published AA coding-agent per-task figures are useful for a manual pilot, but the API for that leaderboard requires Pro; this pilot buys nothing.

The same preview can take any provider or quota pool as input. Compare quality across pools only on the same benchmark, and compare cost directly only when units and pricing bases match. A $0 endpoint and a subscription with unknown allowance burn are not equivalent.
