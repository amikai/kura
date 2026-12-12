"""Fixtures for hooks/cd_cwd_nudge.py, run by `mise run test`.

The hook is advisory: a relative `cd` gets one reminder, everything else passes silently. Cases run
through hooks/_kura_run.py as hooks.json starts them, as Claude Code and as Grok (camelCase payload).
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
CORE = "cd_cwd_nudge.py"
AGENT_ENV = ("KURA_AGENT", "GROK_PLUGIN_ROOT", "PLUGIN_ROOT")


class CdNudgeTest(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.tmp = Path(tmp.name)
        self.env = {k: v for k, v in os.environ.items() if k not in AGENT_ENV}
        self.env.update({"HOME": str(self.tmp / "home"), "TMPDIR": str(self.tmp)})

    def run_raw(self, stdin: str, agent_env: dict | None = None):
        r = subprocess.run(
            [sys.executable, "-IS", str(RUNNER), "--gate", "advisory", CORE],
            input=stdin,
            capture_output=True,
            text=True,
            env={**self.env, **(agent_env or {})},
            timeout=10,
            check=False,
        )
        self.assertEqual(r.returncode, 0, r.stderr)
        return json.loads(r.stdout)["hookSpecificOutput"] if r.stdout.strip() else None

    def run_cmd(self, command: str, agent_env: dict | None = None):
        payload = {"hook_event_name": "PreToolUse", "tool_name": "Bash", "tool_input": {"command": command}}
        return self.run_raw(json.dumps(payload), agent_env)

    def assertNudged(self, command: str):
        out = self.run_cmd(command)
        self.assertIsNotNone(out, command)
        self.assertEqual(out["hookEventName"], "PreToolUse")
        self.assertIn("[cd-cwd-nudge]", out["additionalContext"])
        self.assertIn("$REPO_ROOT", out["additionalContext"])

    def assertSilent(self, command: str):
        self.assertIsNone(self.run_cmd(command), command)

    def test_known_good_commands_are_silent(self):
        for command in ("ls -la", "git status", "(cd sub && make)", "cd /tmp", "cd /tmp && ls", "cd", "echo cd sub"):
            self.assertSilent(command)

    def test_known_bad_relative_cd_nudges(self):
        for command in ("cd subdir", "cd sub && make", "cd ../x", "cd 'sub dir'", "cd ~root/x"):
            self.assertNudged(command)

    def test_boundary_absolute_shapes(self):
        for command in (
            "cd ~",
            "cd ~/work",
            "cd $HOME",
            "cd ${HOME}/x",
            'cd "$HOME/x"',
            'cd "/abs dir"',
            "cd ; ls",
            "cd   ",
            "cd /",
        ):
            self.assertSilent(command)
        # Quoted tilde is literal, single-quoted HOME is literal, unterminated quote is undecidable.
        for command in ('cd "~/x"', "cd '$HOME/x'", "cd '/unterminated", 'cd ""', "cd -"):
            self.assertNudged(command)

    def test_boundary_unreadable_payloads_pass(self):
        for raw in ("", "not json", "[]", "{}", '{"tool_input": []}', '{"tool_input": {"command": 3}}'):
            self.assertIsNone(self.run_raw(raw), raw)

    def test_unicode_escaped_command_is_decoded(self):
        self.assertIsNotNone(self.run_raw('{"tool_input":{"command":"\\u0063d sub"}}'))

    def test_grok_payload_through_runner(self):
        payload = {
            "hook_event_name": "PreToolUse",
            "sessionId": "g1",
            "toolName": "run_terminal_command",
            "toolInput": {"command": "cd subdir && ls"},
        }
        out = self.run_raw(json.dumps(payload), {"GROK_PLUGIN_ROOT": "/x"})
        self.assertIn("[cd-cwd-nudge]", out["additionalContext"])
        payload["toolInput"] = {"command": "cd /tmp"}
        self.assertIsNone(self.run_raw(json.dumps(payload), {"GROK_PLUGIN_ROOT": "/x"}))

    def test_lifecycle_sentinel_disables(self):
        self.assertNudged("cd sub")
        state = self.tmp / "home/.local/state/agent-hooks"
        state.mkdir(parents=True)
        (state / "cd-cwd-nudge.disabled").write_text("")
        self.assertSilent("cd sub")
        (state / "cd-cwd-nudge.disabled").unlink()
        self.assertNudged("cd sub")


if __name__ == "__main__":
    unittest.main()
