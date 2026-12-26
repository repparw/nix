"""Synthetic upgrade receipts through the native T3 hook. No research or delivery."""

from functools import partial
import json
from pathlib import Path
import runpy
from tempfile import TemporaryDirectory
import time
from unittest.mock import patch

from t3_workflow import isolated

MODULES = Path(__file__).parents[1]
helper = runpy.run_path(str(MODULES / "scripts/package-notes-snapshot.py"))
receipt = helper["receipt"]
env = {
    "INVOCATION_ID": "1" * 32,
    "MONITOR_INVOCATION_ID": "1" * 32,
    "MONITOR_UNIT": "nixos-upgrade.service",
    "MONITOR_SERVICE_RESULT": "success",
    "MONITOR_EXIT_CODE": "exited",
    "MONITOR_EXIT_STATUS": "0",
}


def deploy(host="alpha", old="a", new="b", **versions):
    def snapshot(rev, side):
        return dict(
            host=host,
            revision=rev * 40,
            profileRevision=rev * 40,
            profilePath=f"/nix/store/{rev * 32}-nixos-system-{host}",
            profileActive=True,
            bootRevision=old * 40,
            bootActive=rev == old,
            kernel="6.12.1",
            packages={k: v[side] for k, v in versions.items()},
        )

    before = receipt("before", env, snapshot(old, 0), None)
    return receipt("success", env, snapshot(new, 1), before)


def evidence():
    parse = helper["package_version"]
    store = "/nix/store/" + "a" * 32 + "-"
    assert parse("niri", [store + "niri-26.04/bin/niri"]) == "26.04"
    assert parse("systemd", [store + "systemd-263"]) == "263"
    assert (
        parse(
            "heroic",
            [store + "heroic-2.22.4-bwrap", store + "heroic-2.22.4/bin/heroic"],
        )
        == "2.22.4"
    )
    assert parse("nix", [store + "nix-2.35.6", store + "nix-2.36.0"]) is None
    assert parse("mesa", [store + "mesa-26.3.2-rc1"]) is None
    assert parse("nix", [store + "nix-2"]) is None
    with patch(
        "subprocess.check_output", return_value=b'{"configurationRevision":"dirty"}'
    ):
        try:
            helper["version"](Path("/unused"))
        except ValueError:
            pass
        else:
            raise AssertionError("accepted a non-commit revision")


def boot_identity():
    # Both builds report the same revision. Only the resolved profile path differs.
    with (
        TemporaryDirectory() as directory,
        patch(
            "subprocess.check_output",
            return_value=json.dumps(
                {"configurationRevision": "b" * 40, "kernelVersion": "6.13.0"}
            ).encode(),
        ),
    ):
        root = Path(directory)
        staged, rebuilt = root / "staged", root / "rebuilt"
        staged.mkdir()
        rebuilt.mkdir()
        links = [
            root / path
            for path in (
                "run/current-system",
                "run/booted-system",
                "nix/var/nix/profiles/system",
            )
        ]
        for link in links:
            link.parent.mkdir(parents=True, exist_ok=True)
            link.symlink_to(rebuilt)
        other = helper["snapshot"](root)
        profile = links[-1]
        profile.unlink()
        profile.symlink_to(staged)
        before = receipt("before", env, other, None)
        prior = json.loads(
            json.dumps(receipt("success", env, helper["snapshot"](root), before))
        )
        for link in links[:2]:
            link.unlink()
            link.symlink_to(staged)
        correct = helper["snapshot"](root)
        assert receipt("confirm-boot", env, correct, prior)["after"] == correct
        try:
            receipt("confirm-boot", env, other, prior)
        except ValueError:
            pass
        else:
            raise AssertionError("confirmed a different build of the same revision")


def exercise(name, post, cli):
    evidence()
    boot_identity()
    assert name == "fleet-package-notes"
    change = dict(mesa=("25.0.1", "25.1.0"))
    one = deploy(**change)
    for field in [k for k in env if k.startswith("MONITOR_")]:
        try:
            receipt("success", {**env, field: "failed"}, one["after"], one)
        except ValueError:
            continue
        raise AssertionError(field)
    post({"ref": "refs/heads/deploy"}, reject=True)
    post(dict(one, target="abcd"), reject=True)
    post(dict(one, unit="ci.service"), reject=True)
    post(deploy(mesa=("25", "26")), reject=True)
    staged = dict(
        one,
        after=dict(
            one["before"],
            profileActive=False,
            profileRevision=one["target"],
            profilePath=one["after"]["profilePath"],
        ),
    )
    skipped = {
        post(dict(one, result="failed")),
        post(dict(one, result="rollback")),
        post(staged),
        post(
            dict(
                deploy(),
                after=dict(one["after"], bootRevision=one["target"], kernel="6.13.0"),
            )
        ),
        post(dict(one, target="c" * 40)),
        post(dict(one, after=dict(one["after"], host="pi"))),
        post(deploy(old="b", **change)),
        post(deploy()),
        post(deploy(nix=("2.26.1", "2.26.1"))),
        post(deploy(nix=("2.26.1", "2.26.2"), firefox=("137.0", "137.1"))),
        post(deploy(systemd=("259.1", "258.1"))),
    }
    assert len(skipped) == 11
    cli("store", "set", "package-notes/watch/nix/2.27.1/2.27.2", "true", as_json=False)
    first = post(one)
    assert post(one) == first
    other = deploy(
        "pi",
        "c",
        "d",
        **change,
        firefox=("137.1", "138.0"),
        systemd=("257.8", "258"),
        nix=("2.27.1", "2.27.2"),
    )
    second = post(other)
    current = dict(
        one["after"], bootActive=True, bootRevision=one["target"], kernel="6.13.0"
    )
    legacy = dict(staged["after"])
    del legacy["profilePath"]
    for bad, prior in (
        (current, dict(staged, after=legacy)),
        (dict(current, bootActive=False), staged),
        (dict(current, profileRevision="c" * 40), staged),
        (current, dict(staged, after=one["before"])),
    ):
        try:
            receipt("confirm-boot", env, bad, prior)
        except ValueError:
            continue
        raise AssertionError("unconfirmed boot")
    boot = receipt("confirm-boot", env, current, staged)
    third = post(boot)
    for _ in range(20):
        rows = cli("list")
        if len(rows) == 1 and rows[0]["status"] == "paused":
            break
        time.sleep(0.5)
    else:
        raise TimeoutError("expected an offline review")
    run = rows[0]["runId"]
    assert run in {first, second, third}
    assert len(cli("store", "list", "package-notes/pending/")) == 5
    assert not cli("store", "list", "package-notes/reviewed/")
    return partial(replay, run, other, second, skipped | {first, second, third}, change)


def replay(run, other, second, sent, change, name, post, cli):
    assert name == "fleet-package-notes"
    for side in ("before", "after"):
        other[side]["packages"] = dict(reversed(other[side]["packages"].items()))
    assert post(other) == second
    sent.add(post(deploy("epsilon", "e", "f", **change)))
    assert len(cli("store", "list", "package-notes/pending/")) == 5
    cli("store", "set", "fixture/online", "true", as_json=False)
    cli("resume", run)
    deadline = time.monotonic() + 50
    while time.monotonic() < deadline:
        done = cli("list")
        assert all(row["status"] != "paused" for row in done), [
            r["detail"] for r in done if r["status"] == "paused"
        ]
        if len(done) == 1 and done[0]["status"] == "completed":
            break
        time.sleep(1)
    else:
        raise TimeoutError("digest did not complete")
    (row,) = done
    assert row["runId"] == run
    assert not cli("store", "list", "package-notes/pending/")
    assert row["result"].count("mesa 25.0.1 → 25.1.0") == 1
    assert "https://docs.mesa3d.org/relnotes/" in row["result"]
    assert "firefox" not in row["result"] and "linux" not in row["result"]
    late = post(deploy("epsilon", "d", "e", **change))
    ignored = {r["runId"] for r in cli("list", "--status", "skipped")}
    assert (sent | {late}) - {run} == ignored
    # Routine-only review must stay silent, yet be remembered across hosts.
    quiet = post(deploy(nix=("2.27.2", "2.28.0")))
    for _ in range(24):
        if quiet in {r["runId"] for r in cli("list", "--status", "skipped")}:
            break
        time.sleep(1)
    else:
        raise TimeoutError("quiet review did not skip")
    assert len(cli("list")) == 1
    assert len(cli("store", "list", "package-notes/reviewed/")) == 6
    print(
        "fleet-package-notes v1: restart and reordered replay preserved five claims, one cited highlight, no pending work"
    )


def prepare(source):
    # Shorten the grouping window and replace research in the isolated copy.
    if source.count("T3.agent(") != 1 or '"12 minutes"' not in source:
        raise ValueError("expected the v1 package workflow with one research step")
    source = source.replace("T3.agent(", "fixture(").replace(
        '"12 minutes"', '"3 seconds"'
    )
    source += """
function fixture(name, options) {
  return T3.step(name, {returns: Schema.Struct({value: options.returns})}, Effect.gen(function* () {
    const online = yield* T3.store.entry("fixture/online", Schema.Boolean).get;
    if (Option.isNone(online)) return yield* Effect.fail("synthetic outage");
    return yield* Effect.try(() => {
      const keys = JSON.parse(options.brief.split("\\n").at(-1)).map(c => c.transition).sort();
      if (keys.join() === "nix/2.27.2/2.28.0") return {value:{notes:[]}};
      const expected = ["firefox/137.1/138.0","linux/6.12.1/6.13.0","mesa/25.0.1/25.1.0","nix/2.27.1/2.27.2","systemd/257.8/258"];
      if (JSON.stringify(keys) !== JSON.stringify(expected)) throw Error("wrong batch: " + keys);
      if (options.model.model !== "gpt-6.3-astra" || options.model.instanceId !== "codex" ||
          options.model.options[0].value !== "high" || options.model.options[1].value !== "default") throw Error("model");
      const note = {transition:keys[2], impact:"Synthetic test finding only.",
        url:"https://docs.mesa3d.org/relnotes/25.1.0.html"};
      const accepts = Schema.is(options.returns);
      if (accepts({notes:[note,note]}) || accepts({notes:[{...note,url:"https://example.org/"}]}) ||
          accepts({notes:[{...note,transition:"mesa/1.0/2.0"}]})) throw Error("unsupported evidence");
      return {value:{notes:[note]}};
    });
  }));
}
"""
    return source


if __name__ == "__main__":
    isolated(exercise, prepare)
