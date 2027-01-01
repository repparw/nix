---
type: Architecture Concept
title: Vercel Board pilot
description: Compare task recovery after a worker stops with and without a shared board.
when: Read when evaluating cross-agent handoff for interrupted work.
resource: .agents/skills/verify-fleet-change/SKILL.md
tags: [agents, handoff, pilot]
---

# Vercel Board pilot

Test one thing: when an agent stops mid-task, can a different agent find the
work, claim it, and finish without a manual handoff?

## What we already have

T3 owns interactive work. GitHub owns issues, PRs, and review. CI promotes a
validated revision; hosts pull it and verify activation separately.
[#801](https://github.com/repparw/nix/pull/801) added runnable fleet verification
recipes. [#815](https://github.com/repparw/nix/pull/815) removed a formatting
retry by re-staging the formatter's changes. Neither gives independent
workers a shared claim on abandoned work. That is the only gap this tests.

## Trial

- Use one private hosted board and one disposable read-only task. Put only
  a test revision, a synthetic checkpoint, and acceptance criteria on Board.
- Have worker A claim the task, record progress, then stop before completion.
  After its lease expires, have worker B discover and reclaim it without any
  operator message. Try a late completion from A and confirm it cannot
  replace B's result.
- Run the same handoff using T3 and GitHub alone. Record time to resume,
  operator interventions, and the number of accepted results.

Keep Board only if B recovers without help and exactly one result is accepted
in three trials, with less operator work than the baseline. Otherwise stop.
Delete the disposable board and revoke its key at the end.

No sync, new service, automatic deployment, repository write access, or
production data. Use existing no-cost capacity; stop if payment is required.
This draft does not provision or authorize the trial.

Reference: [Vercel Board introduction](https://vercel.com/blog/introducing-vercel-board).
