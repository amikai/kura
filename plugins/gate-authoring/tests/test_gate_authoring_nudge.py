"""Fixtures for hooks/gate_authoring_nudge.py, run by `mise run test`.

The hook is advisory: it adds one reminder per session when a hook source is edited. Cases run
through hooks/_kura_run.py as hooks.json starts them, as Claude Code and as Grok (camelCase
payload).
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
CORE = "gate_authoring_nudge.py"
AGENT_ENV = ("KURA_AGENT", "GROK_PLUGIN_ROOT", "PLUGIN_ROOT")


class NudgeTest(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.tmp = Path(tmp.name)
        self.env = {k: v for k, v in os.environ.items() if k not in AGENT_ENV}
        self.env.update({"HOME": str(self.tmp / "home"), "TMPDIR": str(self.tmp), "CLAUDE_CONFIG_DIR": str(self.tmp / "cc")})

    def run_hook(self, payload: dict, agent_env: dict | None = None):
        r = subprocess.run(
            [sys.executable, "-IS", str(RUNNER), "--gate", "advisory", CORE],
            input=json.dumps(payload),
            capture_output=True,
            text=True,
            env={**self.env, **(agent_env or {})},
            timeout=10,
            check=False,
        )
        self.assertEqual(r.returncode, 0, r.stderr)
        return json.loads(r.stdout)["hookSpecificOutput"]["additionalContext"] if r.stdout.strip() else None

    def claude(self, path: str, session: str = "s1") -> dict:
        return {"session_id": session, "hook_event_name": "PostToolUse", "tool_name": "Edit", "tool_input": {"file_path": path}}

    def test_known_good_ordinary_file_is_silent(self):
        self.assertIsNone(self.run_hook(self.claude("/repo/src/app.py")))

    def test_known_bad_hook_source_nudges_once_per_session(self):
        path = "/w/kura/plugins/imp/hooks/imp_permit_gate.py"
        self.assertIn("gate-authoring", self.run_hook(self.claude(path)))
        self.assertIsNone(self.run_hook(self.claude(path)))
        self.assertIn("gate-authoring", self.run_hook(self.claude(path, session="s2")))

    def test_boundary_runner_and_project_hooks(self):
        self.assertIsNotNone(self.run_hook(self.claude("/w/kura/lib/run.py", "a")))
        self.assertIsNotNone(self.run_hook(self.claude("/p/.claude/hooks/x.sh", "b")))
        self.assertIsNone(self.run_hook(self.claude("/w/kura/plugins/imp/skills/imp/SKILL.md", "c")))

    def test_grok_payload_through_runner(self):
        payload = {
            "hook_event_name": "PostToolUse",
            "sessionId": "g1",
            "toolName": "search_replace",
            "toolInput": {"path": "/w/kura/plugins/imp/hooks/imp_contract.py"},
        }
        self.assertIn("gate-authoring", self.run_hook(payload, {"GROK_PLUGIN_ROOT": "/x"}))

    def test_lifecycle_sentinel_disables(self):
        (self.tmp / "home/.local/state/agent-hooks").mkdir(parents=True)
        (self.tmp / "home/.local/state/agent-hooks/gate-authoring-nudge.disabled").write_text("")
        self.assertIsNone(self.run_hook(self.claude("/w/kura/lib/run.py")))


if __name__ == "__main__":
    unittest.main()
