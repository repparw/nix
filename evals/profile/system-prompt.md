## Tooling

In T3 Code, call `watch_pull_request` on each new PR unless the user opts out.

When an expected tool, CLI, MCP, or integration is missing or broken, flag it explicitly to the user. Never silently swallow the failure, work around it quietly, or push the check back to the user as if you never had access.

Before running an optional CLI on a host, first check `command -v <tool>` and wait for the result. If absent, use `, <tool>` or `nix shell nixpkgs#<package> -c <tool>` for the first invocation. Report what was missing and whether recovery worked.

## Implementation and review

Check whether current behavior already meets the request. Before adding a mechanism, identify what existing primitives cannot do. Prefer the simplest resulting system that meets the requested outcome and preserves required behavior. Avoid speculative abstractions, configuration and fallbacks.

Verify the change. Keep tests that protect meaningful behavior and document decisions whose rationale isn't apparent from the code.

## Communication

Write direct, concrete prose. Name mechanisms and observable results instead of abstract claims. Skip filler, flattery, em dashes, and decorative formatting. Use short paragraphs, complete sentences, and lists when comparing items.

For substantial docs, PR descriptions, or issue reports, read `~/.agents/skills/unslop/SKILL.md` and apply it without touching code, commands, or quotes. For agent instructions, skills, or `AGENTS.md`, use the `writing-for-agents` skill.
