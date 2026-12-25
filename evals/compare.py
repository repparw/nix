"""Compare complete reports with the same cases, model and runner."""

import argparse
import json
from pathlib import Path
from statistics import median


def compare(before, after):
    if not before or len(before) != len(after):
        raise ValueError("Supply the same number of before and after reports")
    runs = before + after
    for field in ("revision", "suite", "runner", "model", "timeout", "parallel"):
        if len({run[field] for run in runs}) != 1:
            raise ValueError(f"Reports disagree on {field}")
    if len({run["run_id"] for run in runs}) != len(runs):
        raise ValueError("Duplicate run")
    if any(run["errors"] for run in runs):
        raise ValueError("Incomplete run. Inspect runner errors before comparing")
    rows = [{entry["id"]: entry for entry in run["results"]} for run in runs]
    if not rows[0] or any(row.keys() != rows[0].keys() for row in rows):
        raise ValueError("Case lists differ")
    n = len(before)
    groups = rows[:n], rows[n:]
    for group in groups:
        for key in rows[0]:
            if len({(r[key]["tree"], r[key]["profile"]) for r in group}) != 1:
                raise ValueError(f"Inputs changed between repeats of {key}")
    return {
        key: tuple(sum(r[key]["passed"] for r in group) for group in groups)
        for key in rows[0]
    }


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--before", nargs="+", type=Path, required=True)
    parser.add_argument("--after", nargs="+", type=Path, required=True)
    args = parser.parse_args()
    before = [json.loads(p.read_text()) for p in args.before]
    after = [json.loads(p.read_text()) for p in args.after]
    try:
        rows = compare(before, after)
    except (ValueError, KeyError) as exc:
        parser.error(str(exc))
    for side, group in [("Before", before), ("After", after)]:
        scores = [r["cases_passed"] for r in group]
        print(
            f"{side}  median {median(scores):g}/{len(rows)}  range {min(scores)}–{max(scores)}  runs {len(group)}"
        )
    for key, (a, b) in rows.items():
        print(f"{a}/{len(before)} -> {b}/{len(after)}  {key}")


if __name__ == "__main__":
    main()
