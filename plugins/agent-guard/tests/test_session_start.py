"""hooks/session_start.py: PATH through CLAUDE_ENV_FILE, git leftovers report, bin/rm shipped executable."""

from __future__ import annotations

import json
import os
import subprocess
import sys
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import agent_guard_fixture as fx  # noqa: E402
from agent_guard_fixture import Fixture, setUpModule, tearDownModule  # noqa: E402,F401


class SessionStart(Fixture):
    def start(self, extra=None, cwd=None):
        payload = {"hook_event_name": "SessionStart", "cwd": str(cwd or self.root)}
        return self.run_hook("SessionStart", payload, extra)

    def test_prepends_the_plugin_bin_directory(self):
        env_file = self.root / "env.sh"
        self.assertEqual(self.start({"CLAUDE_ENV_FILE": str(env_file)}).returncode, 0)
        line = env_file.read_text()
        self.assertTrue(line.startswith("export PATH="))
        self.assertTrue(line.rstrip().endswith(':"$PATH"'))
        self.assertIn(str(fx.PLUGIN.resolve() / "bin"), line)
        self.assertTrue(os.access(fx.RM, os.X_OK))
        self.assertEqual(fx.RM.read_text().splitlines()[0], "#!/usr/bin/env -S python3 -IS")

    def test_without_env_file_does_nothing(self):
        self.assertEqual(self.start().returncode, 0)

    def test_reports_agent_safety_snapshots(self):
        repo = self.root / "repo"
        repo.mkdir()
        git = lambda *a: subprocess.run(  # noqa: E731
            [fx.GIT, "-C", str(repo), *a], check=True, capture_output=True,
            env={**self.env, "GIT_CONFIG_GLOBAL": "/dev/null", "GIT_CONFIG_NOSYSTEM": "1"},
        )
        git("init", "-q")
        git("-c", "user.email=t@example.invalid", "-c", "user.name=t", "-c", "commit.gpgsign=false",
            "commit", "-q", "--allow-empty", "-m", "init")
        git("update-ref", "refs/agent-safety/20260101T000000-0", "HEAD")
        result = self.start(cwd=repo)
        self.assertEqual(result.returncode, 0, result.stderr.decode())
        text = result.stdout.decode()
        self.assertIn("agent-guard snapshot ref", json.loads(text)["hookSpecificOutput"]["additionalContext"])

    def test_outside_a_repository_is_silent(self):
        result = self.start()
        self.assertEqual(result.returncode, 0)
        self.assertEqual(result.stdout.decode().strip(), "")


if __name__ == "__main__":
    unittest.main()
