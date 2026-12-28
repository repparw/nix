import json
import os
import subprocess
import unittest

DIFF = os.path.join(os.path.dirname(__file__), "claim-diff.jq")


def run_diff(gog, previous):
    result = subprocess.run(
        [
            "jq",
            "-n",
            "--argjson",
            "gog",
            json.dumps(gog if gog is not None else {}),
            "--argjson",
            "previous",
            json.dumps(previous),
            "-f",
            DIFF,
        ],
        capture_output=True,
        text=True,
        check=True,
    )
    return json.loads(result.stdout)


class ClaimDiffTest(unittest.TestCase):
    def test_new_claim_is_reported_once(self):
        db = {
            "repparw": {
                "game-a": {
                    "title": "Game A",
                    "url": "https://www.gog.com/en/game/game_a",
                    "status": "claimed",
                },
            },
        }
        out = run_diff(db, {})
        self.assertEqual(
            out["lines"],
            ["✅ gog: Game A — https://www.gog.com/en/game/game_a"],
        )
        self.assertEqual(out["state"], {"gog|repparw|game-a": "claimed"})
        self.assertEqual(run_diff(db, out["state"])["lines"], [])

    def test_existed_is_not_reported(self):
        db = {"repparw": {"game-a": {"title": "Game A", "status": "existed"}}}
        out = run_diff(db, {})
        self.assertEqual(out["lines"], [])
        self.assertEqual(out["state"], {})

    def test_error_and_recovery_reported_once(self):
        failed = {
            "user": {
                "game": {
                    "title": "Game",
                    "url": "https://www.gog.com/en/game/game",
                    "status": "Unauthorized",
                }
            }
        }
        claimed = {
            "user": {
                "game": {
                    "title": "Game",
                    "url": "https://www.gog.com/en/game/game",
                    "status": "claimed",
                }
            }
        }
        out = run_diff(failed, {})
        self.assertEqual(
            out["lines"],
            ["⚠️ gog: Game (Unauthorized) — https://www.gog.com/en/game/game"],
        )
        self.assertEqual(run_diff(failed, out["state"])["lines"], [])
        recovered = run_diff(claimed, out["state"])
        self.assertEqual(
            recovered["lines"],
            ["✅ gog: Game — https://www.gog.com/en/game/game"],
        )

    def test_missing_and_malformed_inputs_are_ignored(self):
        self.assertEqual(run_diff(None, {}), {"lines": [], "state": {}})
        self.assertEqual(
            run_diff({"repparw": "not-an-object"}, {}), {"lines": [], "state": {}}
        )
        self.assertEqual(
            run_diff({"user": {"game": {"title": "Game", "status": ["bad"]}}}, {})[
                "lines"
            ],
            [],
        )


if __name__ == "__main__":
    unittest.main()
