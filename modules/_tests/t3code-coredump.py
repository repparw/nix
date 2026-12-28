import time

from t3_workflow import isolated


def alert(host="alpha", status="firing", start="2026-12-22T15:00:00Z"):
    return {
        "labels": {
            "alertname": "fleet_cloud_coredump",
            "service": "systemd-coredump",
            "host": host,
            "agent_triage": "true",
        },
        "fingerprint": ("a" if host == "alpha" else "b") * 16,
        "startsAt": start,
        "status": status,
    }


def exercise(workflow, send, cli):
    assert workflow == "fleet-coredump-review"

    def post(*alerts, reject=False, **extra):
        return send({"alerts": alerts, **extra}, reject)

    def completed(run):
        for _ in range(10):
            row = next(x for x in cli("list") if x["runId"] == run)
            if row["status"] == "completed":
                assert row["version"] == 1
                return row["result"]
            assert row["status"] == "running", row["status"]
            time.sleep(0.1)
        raise TimeoutError("workflow did not complete")

    first = alert()
    run = post(first)
    (result,) = completed(run)
    assert result["host"] == "alpha" and result["status"] == "firing"
    assert result["from"] == "2026-12-22T14:45:00.000Z"
    assert result["to"] == first["startsAt"].replace("Z", ".000Z")
    assert 'host="alpha"' in result["expr"] and "wine64-preloade" in result["expr"]
    assert post(dict(first, annotations={"summary": "ignored"})) == run
    second = alert("pi")
    group = post(first, second)
    assert post(second, first) == group
    assert [r["host"] for r in completed(group)] == ["pi"]
    resolved = alert(status="resolved")
    assert completed(post(resolved))[0]["status"] == "resolved"
    late = post(first, second, second)
    assert late == group
    new = alert(start="2026-12-22T17:00:00Z")
    assert [r["to"] for r in completed(post(first, new))] == [
        "2026-12-22T17:00:00.000Z"
    ]
    post(alert("unknown"), reject=True)
    post(dict(first, status="invalid"), reject=True)
    post(dict(first, startsAt="yesterday"), reject=True)
    post(first, dict(first, labels=second["labels"]), reject=True)
    post(first, truncatedAlerts=1, reject=True)
    post(dict(first, fingerprint="invalid"), reject=True)
    assert len(cli("list")) == 4
    print(
        "fleet-coredump-review v1: 4 completed runs, retries deduplicated, invalid groups rejected"
    )


if __name__ == "__main__":
    isolated(exercise)
