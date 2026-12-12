"""Fixtures for hooks/session_limit_nudge.py, run by `mise run test`. Moved from charliie-dev/dot.nix
tests/lib/usage_nudges_test.py (the session-limit half); the hook runs through hooks/_kura_run.py.
"""

from __future__ import annotations

import json
import os
import subprocess
import sys
import tempfile
import time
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
        self.cache = self.tmp / "rate-limits.json"
        self.env = {
            "PATH": os.environ.get("PATH", "/usr/bin:/bin"),
            "HOME": os.environ.get("HOME", ""),
            "SESSION_LIMIT_NUDGE_STATE_DIR": str(self.state),
            "SESSION_LIMIT_NUDGE_CACHE": str(self.cache),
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


class SessionLimit(Base):
    script = "session_limit_nudge.py"

    def write_cache(self, used, resets="1796200000", age=0):
        self.cache.write_text(
            json.dumps(
                {
                    "five_hour": {"used_percentage": used, "resets_at": resets},
                    "seven_day": {"used_percentage": 10},
                    "updated_at": int(time.time()) - age,
                }
            )
        )

    def hook(self, session="s1", **kw):
        return self.run_hook(
            {"session_id": session, "tool_name": "Bash", **kw.pop("extra", {})}, **kw
        )

    def test_quiet_without_fresh_data_or_below_threshold(self):
        self.assertIsNone(self.hook())
        self.write_cache(95, age=901)
        self.assertIsNone(self.hook())
        self.write_cache(89.9)
        self.assertIsNone(self.hook())
        self.cache.write_text("not json")
        self.assertIsNone(self.hook())

    def test_nudges_once_per_window_and_session(self):
        self.write_cache(90)
        out = self.hook()
        self.assertIn("90%", out["systemMessage"])
        self.assertEqual(out["hookSpecificOutput"]["hookEventName"], "PostToolUse")
        self.assertNotIn("90", out["hookSpecificOutput"]["additionalContext"])
        self.assertIsNone(self.hook())
        self.assertIsNotNone(self.hook(session="s2"))
        self.write_cache(97, resets="1796218000")
        self.assertIsNotNone(self.hook())

    def test_subagents_threshold_override_and_sentinel(self):
        self.write_cache(50)
        self.assertIsNone(self.hook())
        self.assertIsNotNone(self.hook(env={"SESSION_LIMIT_NUDGE_THRESHOLD": "40"}))
        self.write_cache(99, resets="1")
        self.assertIsNone(self.hook(session="sub", extra={"agent_id": "a1"}))
        self.state.mkdir(exist_ok=True)
        (self.state / "session-limit-nudge.disabled").write_text("")
        self.assertIsNone(self.hook(session="s9"))

    def test_linked_cache_is_ignored(self):
        real = self.tmp / "real.json"
        real.write_text(
            json.dumps(
                {
                    "five_hour": {"used_percentage": 99, "resets_at": "1"},
                    "updated_at": int(time.time()),
                }
            )
        )
        self.cache.symlink_to(real)
        self.assertIsNone(self.hook())


if __name__ == "__main__":
    unittest.main(argv=[sys.argv[0], "-v", *sys.argv[1:]])
