"""PostToolUseFailure / Grok PostToolUse signing-failure steering.

Ported from the home-manager Bashka regressions; the hook now starts the way hooks/hooks.json
starts it, through hooks/_kura_run.py. Run: python3 -IS plugins/bashka/tests/test_signing_failure.py
"""

from __future__ import annotations

import json
import sys
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import support  # noqa: E402
from support import Fixture  # noqa: E402


class SigningFailure(Fixture):
    def failure(self, value, agent="claude", event="PostToolUseFailure"):
        """The hooks.json command for `event` (PostToolUse is the Grok-only one, --agents grok)."""
        agents = "grok" if event == "PostToolUse" else None
        argv = support.hook_command(event, script="post_tool_use_failure.py", agents=agents)
        return self.run_hook(argv, value, agent)

    def test_signing_errors_add_context(self):
        for error in (
            "Exit code 128\nError connecting to agent: Operation not permitted",
            'error: No private key found for "/x/id_ed25519"?\nfatal: failed to write commit object',
            "Couldn't sign message: agent refused operation",
        ):
            with self.subTest(error=error):
                result = self.failure(
                    {
                        "hook_event_name": "PostToolUseFailure",
                        "tool_name": "Bash",
                        "error": error,
                    }
                )
                self.assertEqual(result.returncode, 0, result.stderr)
                output = json.loads(result.stdout)["hookSpecificOutput"]
                self.assertEqual(output["hookEventName"], "PostToolUseFailure")
                self.assertIn("launchctl kickstart -k", output["additionalContext"])

    def grok_result(self, event, exit_code, text):
        return {
            "hook_event_name": event,
            "hookEventName": "post_tool_use",
            "toolName": "run_terminal_command",
            "toolResult": {
                "type": "Bash",
                "command": "git commit -m x",
                "exit_code": exit_code,
                "output_for_prompt": text,
            },
        }

    def test_grok_shapes_add_context(self):
        for event, value in (
            ("PostToolUse", self.grok_result("PostToolUse", 128, "error: No private key found")),
            (
                "PostToolUseFailure",
                {
                    "hook_event_name": "PostToolUseFailure",
                    "toolName": "run_terminal_command",
                    "error": "Error connecting to agent",
                },
            ),
        ):
            with self.subTest(value=value):
                result = self.failure(value, agent="grok", event=event)
                self.assertEqual(result.returncode, 0, result.stderr)
                output = json.loads(result.stdout)["hookSpecificOutput"]
                self.assertEqual(output["hookEventName"], value["hook_event_name"])
                self.assertIn("ssh-signing-agent", output["additionalContext"])

    def test_codex_shape_adds_context(self):
        result = self.failure(
            {
                "hook_event_name": "PostToolUseFailure",
                "tool_name": "Bash",
                "error": "Couldn't sign message: agent refused operation",
            },
            agent="codex",
        )
        self.assertEqual(result.returncode, 0, result.stderr)
        output = json.loads(result.stdout)["hookSpecificOutput"]
        self.assertEqual(output["hookEventName"], "PostToolUseFailure")
        self.assertIn("ssh-signing-agent", output["additionalContext"])

    def test_post_tool_use_runs_for_grok_only(self):
        # Claude sends PostToolUse after every successful call; the hooks.json entry is Grok only,
        # so even a payload that would match stays silent there. Codex is not Grok either.
        failing = self.grok_result("PostToolUse", 128, "error: No private key found")
        for agent in ("claude", "codex"):
            with self.subTest(agent=agent):
                result = self.failure(failing, agent=agent, event="PostToolUse")
                self.assertEqual((result.returncode, result.stdout, result.stderr), (0, b"", b""))
        result = self.failure(failing, agent="grok", event="PostToolUse")
        self.assertIn(b"ssh-signing-agent", result.stdout)

    def test_hooks_json_registers_the_three_hooks(self):
        spec = json.loads((support.HOOKS / "hooks.json").read_text(encoding="utf-8"))["hooks"]
        pre = spec["PreToolUse"][0]
        self.assertEqual(pre["matcher"], "Bash")
        self.assertEqual((pre["hooks"][0]["timeout"], pre["hooks"][0]["onFailure"]), (10, "block"))
        self.assertIn("--gate security --pydeps pre_tool_use.py", pre["hooks"][0]["command"])
        for event, agents in (("PostToolUseFailure", False), ("PostToolUse", True)):
            group = spec[event][0]
            self.assertEqual(group["matcher"], "Bash")
            self.assertEqual(group["hooks"][0]["timeout"], 5)
            self.assertNotIn("onFailure", group["hooks"][0])
            self.assertEqual("--agents grok" in group["hooks"][0]["command"], agents)

    def test_other_failures_stay_silent(self):
        for value in (
            {"tool_name": "Bash", "error": "Exit code 1\nfatal: not a git repository"},
            {"tool_name": "Read", "error": "Error connecting to agent"},
            {"tool_name": "Bash"},
            # Grok success, and Claude's success-only PostToolUse without an exit code.
            self.grok_result("PostToolUse", 0, "Error connecting to agent"),
            {
                "hook_event_name": "PostToolUse",
                "tool_name": "Bash",
                "tool_response": {"stdout": "No private key found", "stderr": ""},
            },
            b"not json",
        ):
            with self.subTest(value=value):
                result = self.failure(value)
                self.assertEqual(result.returncode, 0, result.stderr)
                self.assertEqual(result.stdout, b"")


if __name__ == "__main__":
    unittest.main()
