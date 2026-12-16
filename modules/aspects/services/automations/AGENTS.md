# HTTP page watchers

Keep the visible URL stable when changing the fetch target. urlwatch uses it
as the cache key and silently establishes a baseline for a new location.

Add a loopback fixture in [test_urlwatch.py](test_urlwatch.py) for each job.
Test incomplete pages too. An extractor must exit unsuccessfully without
printing a partial result. Run the packaged checks from the repository root.

```sh
nix build --no-link --no-update-lock-file -L .#checks.x86_64-linux.automations
```

For a live filter test, follow the [delivery runbook](../../../../docs/runbooks/fleet-operations.md#page-watcher-delivery).
