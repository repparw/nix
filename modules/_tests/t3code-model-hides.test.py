import json
from pathlib import Path
import shutil
import subprocess
import sys
import unittest

FILTER = Path(sys.argv.pop(1))
JQ = shutil.which("jq")


def run_filter(catalog, caches, drivers):
    result = subprocess.run(
        [
            JQ,
            "-c",
            "--argjson",
            "caches",
            json.dumps(caches),
            "--argjson",
            "drivers",
            json.dumps(drivers),
            "-f",
            str(FILTER),
        ],
        input=json.dumps(catalog),
        capture_output=True,
        text=True,
    )
    if result.returncode != 0:
        raise AssertionError(result.stderr)
    return json.loads(result.stdout)


def entry(cost=None, tool=True, family=None, status=None):
    model = {"tool_call": tool}
    if cost is not None:
        model["cost"] = cost
    if family is not None:
        model["family"] = family
    if status is not None:
        model["status"] = status
    return model


FREE = {"input": 0, "output": 0}
PAID = {"input": 1, "output": 2}


class T3codeModelHides(unittest.TestCase):
    def opencode_result(self, catalog, live_slugs):
        return run_filter(
            catalog,
            {"opencode": live_slugs},
            {"opencode": "opencode"},
        )["opencode"]

    def test_nvidia_free_hides_non_tool_and_blacklisted_families(self):
        catalog = {
            "nvidia": {
                "models": {
                    "moonshotai/kimi-k3.1-pro": entry(FREE, family="kimi-pro"),
                    "qwen/qwen4-35b-a3b": entry(FREE, family="qwen"),
                    "minimaxai/minimax-m3.1-flash": entry(
                        FREE, family="minimax-m-flash"
                    ),
                    "z-ai/glm-5.3-flash": entry(FREE, family="glm-flash"),
                    "stepfun-ai/step-5-preview": entry(
                        FREE, family="step", status="beta"
                    ),
                    "nvidia/nemotron-3.5-super-vl-120b-a12b": entry(
                        FREE, family="nemotron-super", status="beta"
                    ),
                    "nvidia/nemotron-3-ultra-550b-a55b": entry(
                        FREE, family="nemotron-ultra"
                    ),
                    "nvidia/nemotron-3.5-bolt-e4b": entry(FREE, family="nemotron-bolt"),
                    "nvidia/nemotron-3-nano-omni-30b-a3b-reasoning": entry(
                        FREE, family="nemotron-nano"
                    ),
                    "nvidia/nemotron-3.5-lightning-30b-a3b": entry(
                        FREE, family="nemotron-lightning"
                    ),
                    "poolside/laguna-xs-2.1": entry(FREE, family="laguna-xs"),
                    "thinkingmachines/inkling-2-mini": entry(
                        FREE, family="inkling-mini"
                    ),
                    "thinkingmachines/inkling-2-small": entry(
                        FREE, family="inkling-small"
                    ),
                    "black-forest-labs/flux.1-dev": entry(
                        FREE, tool=False, family="flux-dev"
                    ),
                    "openai/whisper-large-v3": entry(
                        FREE, tool=False, family="whisper"
                    ),
                    "nvidia/magpie-tts-zeroshot": entry(FREE, tool=False),
                    "nvidia/bevformer": entry(FREE, tool=False),
                    "nvidia/nemotron-3.5-content-safety": entry(
                        FREE, tool=False, family="nemotron-safety"
                    ),
                    "deepseek-ai/deepseek-v4-flash": entry(
                        FREE, family="deepseek-flash", status="deprecated"
                    ),
                    "openai/gpt-5": entry(PAID, family="gpt"),
                }
            }
        }
        live = [f"nvidia/{slug}" for slug in catalog["nvidia"]["models"]]
        result = self.opencode_result(catalog, live)
        self.assertEqual(
            {keep for keep in result["keeps"] if keep.startswith("nvidia/")},
            {
                "nvidia/moonshotai/kimi-k3.1-pro",
                "nvidia/qwen/qwen4-35b-a3b",
                "nvidia/minimaxai/minimax-m3.1-flash",
                "nvidia/z-ai/glm-5.3-flash",
                "nvidia/stepfun-ai/step-5-preview",
                "nvidia/nvidia/nemotron-3.5-super-vl-120b-a12b",
                "nvidia/nvidia/nemotron-3-ultra-550b-a55b",
            },
        )
        for hidden in (
            "nvidia/black-forest-labs/flux.1-dev",
            "nvidia/openai/whisper-large-v3",
            "nvidia/nvidia/magpie-tts-zeroshot",
            "nvidia/nvidia/bevformer",
            "nvidia/nvidia/nemotron-3.5-content-safety",
            "nvidia/nvidia/nemotron-3.5-bolt-e4b",
            "nvidia/nvidia/nemotron-3-nano-omni-30b-a3b-reasoning",
            "nvidia/nvidia/nemotron-3.5-lightning-30b-a3b",
            "nvidia/poolside/laguna-xs-2.1",
            "nvidia/thinkingmachines/inkling-2-mini",
            "nvidia/thinkingmachines/inkling-2-small",
            "nvidia/deepseek-ai/deepseek-v4-flash",
            "nvidia/openai/gpt-5",
        ):
            self.assertIn(hidden, result["hides"])

    def test_tool_filter_is_global_and_guards_absent_slugs(self):
        catalog = {
            "google": {
                "models": {
                    "gemini-4-neon": entry(PAID, tool=False),
                    "gemini-3-neon": entry(PAID),
                }
            },
            "mistral": {"models": {"mistral-large-latest": entry(PAID, tool=False)}},
            "openrouter": {
                "models": {
                    "meta/muse-ember": entry(PAID),
                    "vendor/image-model:free": entry(FREE, tool=False),
                    "vendor/paid-model:free": entry(PAID),
                }
            },
        }
        live = [
            "google/gemini-4-neon",
            "google/gemini-3-neon",
            "mistral/mistral-large-latest",
            "openrouter/meta/muse-ember",
            "openrouter/vendor/new-model:free",
            "openrouter/vendor/image-model:free",
            "openrouter/vendor/paid-model:free",
        ]
        result = self.opencode_result(catalog, live)
        self.assertIn("google/gemini-3-neon", result["keeps"])
        self.assertIn("google/gemini-4-neon", result["hides"])
        self.assertIn("mistral/mistral-large-latest", result["hides"])
        self.assertIn("openrouter/meta/muse-ember", result["keeps"])
        self.assertIn("openrouter/vendor/new-model:free", result["keeps"])
        self.assertIn("openrouter/vendor/image-model:free", result["hides"])
        self.assertIn("openrouter/vendor/paid-model:free", result["hides"])

    def test_free_uses_slug_latest_with_live_primary(self):
        catalog = {
            "opencode": {
                "models": {
                    "deepseek-v4-flash-free": entry(FREE),
                    "deepseek-v4.1-flash-free": entry(FREE),
                    "big-pickle": entry(FREE),
                }
            }
        }
        result = self.opencode_result(catalog, ["opencode/deepseek-v4-flash-free"])
        self.assertEqual(
            {keep for keep in result["keeps"] if keep.startswith("opencode/")},
            {"opencode/deepseek-v4-flash-free", "opencode/big-pickle"},
        )
        self.assertIn("opencode/deepseek-v4.1-flash-free", result["hides"])

    def test_offline_catalog_never_hides_live_slugs_by_metadata(self):
        result = self.opencode_result(
            {},
            [
                "nvidia/nvidia/bevformer",
                "nvidia/nvidia/nemotron-3.5-bolt-e4b",
                "nvidia/moonshotai/kimi-k3.1-pro",
                "opencode/deepseek-v4.1-flash-free",
                "opencode/deepseek-v4-flash-free",
            ],
        )
        self.assertIn("nvidia/nvidia/bevformer", result["keeps"])
        self.assertIn("nvidia/nvidia/nemotron-3.5-bolt-e4b", result["keeps"])
        self.assertIn("nvidia/moonshotai/kimi-k3.1-pro", result["keeps"])
        self.assertIn("opencode/deepseek-v4.1-flash-free", result["keeps"])
        self.assertIn("opencode/deepseek-v4-flash-free", result["hides"])

    def test_codex_and_antigravity_latest_per_family(self):
        result = run_filter(
            {},
            {
                "codex": [
                    "gpt-6.3-astra",
                    "gpt-6.2-astra",
                    "gpt-6.2-sol",
                    "gpt-6.1-sol",
                    "gpt-6-luna",
                    "gpt-5.6-luna",
                    "gpt-reserve",
                ],
                "antigravity": [
                    "gemini-4-neon",
                    "gemini-3-neon",
                    "gemini-4-hydrogen",
                    "claude-opus-5-5",
                    "claude-opus-4-5",
                    "gemini-pro-orchestrator-neon",
                    "gemini-pro-orchestrator",
                ],
            },
            {"codex": "codex", "antigravity": "antigravity"},
        )
        self.assertEqual(
            set(result["codex"]["keeps"]),
            {"gpt-6.3-astra", "gpt-6.2-sol", "gpt-6-luna"},
        )
        self.assertEqual(
            set(result["antigravity"]["keeps"]),
            {
                "gemini-4-neon",
                "gemini-4-hydrogen",
                "claude-opus-5-5",
                "gemini-pro-orchestrator-neon",
                "gemini-pro-orchestrator",
            },
        )


if __name__ == "__main__":
    unittest.main()
