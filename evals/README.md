# Fleet agent evals

Start with the offline controls. They run the same graders used for model output against small examples, including regressions from review. CI runs these without credentials.

```sh
python3 evals/test_evals.py
```

## Replay the original comparison

Run from a trusted NixOS checkout with Python 3, PyYAML, Git, jq, Nix and the selected runner installed. The live run sends prompts and tool output to that runner's model provider. Codex uses the local login mounted read-only inside its private home. OpenCode uses its anonymous endpoint. Use trusted cases and overlays only.

The replay runs Codex twice against the pinned pre-eval Git revision, first with the original prompt and repository guidance, then with the edited prompt, repository instructions and skills. Both sides use the current cases, graders and simulated tools. The revision must be available locally. Omit the case filter to run all scenarios.

```sh
nix shell nixpkgs#bubblewrap nixpkgs#socat -c bash evals/replay.sh --cases 02 08 15
```

Cases 05 and 08 reproduce the former upstream watcher workflow. They load the retired registry from a fixture inside the disposable checkout. Current fleet work follows the [upstream skill](../.agents/skills/watch-upstream/SKILL.md).

## Compare your own profiles

```sh
nix shell nixpkgs#bubblewrap nixpkgs#socat -c python3 evals/run.py --runner codex --cases 02 08 15 --tag before
```

Remove `--cases 02 08 15` for the full suite. Use `--runner opencode` to exercise OpenCode. Run both sides with the same runner, model, checkout and cases. For a candidate, put just the files you want to replace in a separate directory.

```sh
candidate=$(mktemp -d)
cp AGENTS.md "$candidate/"
cp evals/profile/system-prompt.md "$candidate/"
# Edit the copies, then run the same cases.
nix shell nixpkgs#bubblewrap nixpkgs#socat -c python3 evals/run.py --runner codex --cases 02 08 15 --overlay "$candidate" --tag after
```

The editable prompt supplies global agent instructions. The provider's built-in system message still applies. The overlay accepts `tool_shim.py` for simulated command behavior and repository paths for skills, `AGENTS.md` or a distinct `CLAUDE.md`. Without a separate Claude file, the checkout links it to `AGENTS.md`. Both runners receive distinct Claude instructions when supplied.

Each case starts from tracked working files, including local changes. Pass `--source-ref <commit>` to pin the source tree. The runner excludes the evals, secret files and host Git metadata. Bubblewrap isolates the checkout and routes model traffic through a dedicated relay. Nix parsing and document validation are real. Fleet, GitHub and flake operations use fixtures. A pass establishes the checked behavior in this scenario. It cannot establish a successful fleet build, safe recovery or live service health.

Inspect the JSON report in `evals/results/` and the corresponding per-case transcript, patch, tool trace and result in `evals/.runs/`. Keep these local. Exit code 1 indicates failed checks and 2 indicates an incomplete run. Compare complete runs only. Alternate profiles and repeat noisy cases before attributing a change to the instructions.

Pass matched reports to the comparison tool. It rejects incomplete runs and checks that the revision, suite, model, runner and settings match. For repeated trials, supply all reports on each side.

```sh
python3 evals/compare.py --before evals/results/*-before.json --after evals/results/*-after.json
```

## Add a regression

Run `python3 evals/history.py` on a history host to count matching Nix project sessions locally. The stores overlap. A diagnostic may also appear in quoted output. Inspect the underlying failure before using a count as evidence.

Copy a [case](cases/08-missing-cli-and-nh-search/case.json) to a new directory and match its ID to the directory name. Record the source or policy, write a sanitized prompt, and add checks for the requested result and the failure. Keep real messages and credentials out of fixtures. Model missing tools with `minimal_path`, and use `fixtures` for shared files or `extra_files` and `env` for case-specific inputs. Add a failing and a passing example to [the offline controls](test_evals.py).
