---
type: Runbook
title: Main package prebuilds
description: Build missing fleet packages on native CI runners without realizing cached system closures.
when: Inspecting or manually running fleet package prebuilds and Cachix publication.
resource: .github/workflows/main-packages.yml
tags: [ci, nix, cachix, builds]
---

# Main package prebuilds

A green [prebuild](../../.github/workflows/main-packages.yml) does not prove
that a host can activate. A failed run can still publish successful outputs.
Check the affected architecture before retrying.

## Run a reviewed revision

Dispatch only a trusted branch. Use the full commit ID recorded during review.
If the branch moved, review the new revision before updating the expected SHA.

```sh
gh workflow run main-packages.yml --ref main -f expected_sha=PASTE_REVIEWED_COMMIT_SHA
```

## Diagnose a missing package

In the `main-packages-<system>` artifact, check `packages.json` for evaluation
errors, cache hits and failed builds. An empty build list is normal when
everything was cached. Check the publish log for outputs listed in
`package-outputs`. A listed path can still be [excluded from publication](../../.github/scripts/publish-main-packages.sh)
if its closure contains a SOPS file. Keep that exclusion in place.
