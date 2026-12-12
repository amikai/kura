"""Fixtures for hooks/model_drift_watch.py, run by `mise run test`. Moved from charliie-dev/dot.nix
tests/lib/usage_nudges_test.py (the model-drift half); the hook runs through hooks/_kura_run.py.
"""

from __future__ import annotations

import json
import os
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

sys.dont_write_bytecode = True

HOOKS = Path(__file__).resolve().parents[1] / "hooks"
RUNNER = HOOKS / "_kura_run.py"


class Base(unittest.TestCase):
    script = ""

    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.tmp = Path(os.path.realpath(tmp.name))
        self.state = self.tmp / "state"
        self.env = {
            "PATH": os.environ.get("PATH", "/usr/bin:/bin"),
            "HOME": os.environ.get("HOME", ""),
            "MODEL_DRIFT_STATE_DIR": str(self.state),
        }

    def run_hook(self, payload, env=None):
        r = subprocess.run(
            [sys.executable, "-IS", str(RUNNER), "--gate", "advisory", str(HOOKS / self.script)],
            input=json.dumps(payload),
            capture_output=True,
            text=True,
            env={**self.env, **(env or {})},
            timeout=20,
            check=False,
        )
        self.assertEqual(r.returncode, 0, r.stderr)
        return json.loads(r.stdout) if r.stdout.strip() else None


class ModelDrift(Base):
    script = "model_drift_watch.py"

    def transcript(self, *entries):
        path = self.tmp / "t.jsonl"
        path.write_text("".join(json.dumps(e) + "\n" for e in entries))
        return str(path)

    @staticmethod
    def assistant(model):
        return {"type": "assistant", "message": {"model": model, "content": []}}

    def hook(self, path, **kw):
        return self.run_hook({"session_id": "s", "transcript_path": path}, **kw)

    def test_first_sighting_only(self):
        path = self.transcript(self.assistant("claude-opus-5-5"))
        self.assertIn("claude-opus-5-5", self.hook(path)["systemMessage"])
        self.assertIsNone(self.hook(path))
        path = self.transcript(
            self.assistant("claude-opus-5-5"), self.assistant("claude-opus-5-6")
        )
        self.assertIn("claude-opus-5-6", self.hook(path)["systemMessage"])
        rows = (self.state / "model-drift-watch.jsonl").read_text().splitlines()
        self.assertEqual(
            [json.loads(r)["model"] for r in rows],
            ["claude-opus-5-5", "claude-opus-5-6"],
        )

    def test_ignores_non_assistant_text_and_synthetic(self):
        user = {
            "type": "user",
            "message": {"content": '"message":{"model":"evil-model"}'},
        }
        tool = {"type": "assistant", "message": {"model": "<synthetic>"}}
        self.assertIsNone(self.hook(self.transcript(user, tool)))
        self.assertIsNone(self.hook(str(self.tmp / "missing.jsonl")))
        self.assertIsNone(self.run_hook({"session_id": "s"}))

    def test_sentinel_and_linked_state(self):
        path = self.transcript(self.assistant("claude-sonnet-5-5"))
        self.state.mkdir()
        (self.state / "model-drift-watch.disabled").write_text("")
        self.assertIsNone(self.hook(path))
        (self.state / "model-drift-watch.disabled").unlink()
        victim = self.tmp / "victim"
        victim.write_text("keep\n")
        (self.state / "seen-models.txt").symlink_to(victim)
        self.assertIsNone(self.hook(path))
        self.assertEqual(victim.read_text(), "keep\n")


if __name__ == "__main__":
    unittest.main(argv=[sys.argv[0], "-v", *sys.argv[1:]])
