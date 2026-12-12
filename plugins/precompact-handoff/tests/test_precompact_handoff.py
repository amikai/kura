"""Fixtures for hooks/precompact_handoff.py, run by `mise run test`.

The hook only prints fixed instructions that Claude Code appends to the compaction prompt, so
the test runs it through hooks/_kura_run.py the way hooks/hooks.json starts it and checks that it
exits 0 and prints the Handoff Context section.
"""

from __future__ import annotations

import json
import os
import subprocess
import sys
import unittest
from pathlib import Path

sys.dont_write_bytecode = True

HOOKS = Path(__file__).resolve().parents[1] / "hooks"
HOOK = HOOKS / "precompact_handoff.py"
RUNNER = HOOKS / "_kura_run.py"


class PrecompactHandoff(unittest.TestCase):
    def run_hook(self, trigger):
        env = {
            k: v
            for k, v in os.environ.items()
            if k not in ("KURA_AGENT", "GROK_PLUGIN_ROOT", "PLUGIN_ROOT")
        }
        return subprocess.run(
            [sys.executable, "-IS", str(RUNNER), "--gate", "advisory", str(HOOK)],
            input=json.dumps({"hook_event_name": "PreCompact", "trigger": trigger}),
            capture_output=True,
            text=True,
            env=env,
            timeout=20,
            check=False,
        )

    def test_prints_handoff_instructions_for_manual_and_auto(self):
        for trigger in ("manual", "auto"):
            with self.subTest(trigger=trigger):
                r = self.run_hook(trigger)
                self.assertEqual(r.returncode, 0, r.stderr)
                self.assertIn("Handoff Context", r.stdout)


if __name__ == "__main__":
    unittest.main(argv=[sys.argv[0], "-v", *sys.argv[1:]])
