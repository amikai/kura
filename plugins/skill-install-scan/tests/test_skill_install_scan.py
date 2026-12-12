"""Fixtures for hooks/skill_install_scan.py, run by `mise run test`.

The hook is advisory: after a third-party skill or plugin arrives it adds a scan request. The user's own
skills and kura's own plugins are skipped. Cases run through hooks/_kura_run.py as hooks.json starts
them, as Claude Code and as Grok (camelCase payload).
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
CORE = "skill_install_scan.py"
AGENT_ENV = ("KURA_AGENT", "GROK_PLUGIN_ROOT", "PLUGIN_ROOT")


class SkillInstallScanTest(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.tmp = Path(tmp.name)
        self.home = self.tmp / "home"
        self.home.mkdir()
        self.config = self.tmp / "cc"
        self.env = {k: v for k, v in os.environ.items() if k not in AGENT_ENV}
        self.env.update({"HOME": str(self.home), "TMPDIR": str(self.tmp), "CLAUDE_CONFIG_DIR": str(self.config)})

    def run_raw(self, payload: dict, agent_env: dict | None = None):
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

    def bash(self, command: str, cwd: str = ""):
        payload = {"hook_event_name": "PostToolUse", "tool_name": "Bash", "tool_input": {"command": command}}
        if cwd:
            payload["cwd"] = cwd
        return self.run_raw(payload)

    def write(self, path: str, tool: str = "Write"):
        return self.run_raw({"hook_event_name": "PostToolUse", "tool_name": tool, "tool_input": {"file_path": path}})

    def assertScan(self, ctx, what: str | None = None):
        self.assertIsNotNone(ctx)
        self.assertIn("[skill-install-scan]", ctx)
        self.assertIn("掃描完成前不要載入或執行它", ctx)
        if what:
            self.assertIn(what, ctx)

    def test_known_good_unrelated_commands_are_silent(self):
        for command in ("ls", "git status", "npx prettier --write .", "claude plugin list", "echo skills add x"):
            self.assertIsNone(self.bash(command), command)

    def test_known_bad_third_party_installs_trigger(self):
        self.assertScan(self.bash("npx skills add owner/repo"), "skills add owner/repo")
        self.assertScan(self.bash("claude plugin install foo@other"), "claude plugin install")
        self.assertScan(self.bash("claude plugin marketplace add owner/repo"))
        self.assertScan(self.write(str(self.home / ".agents/skills/x/SKILL.md")), "直接寫入已安裝")
        self.assertScan(self.write(str(self.config / "agents/a.md"), "Edit"))

    def test_own_user_skills_are_skipped(self):
        own = self.home / ".config/home-manager/skills/mine"
        own.mkdir(parents=True)
        self.assertIsNone(self.bash(f"npx skills add {own}"))
        self.assertIsNone(self.bash("npx skills add ~/.config/home-manager/skills/mine"))
        self.assertIsNone(self.bash("npx skills add ./mine", cwd=str(own.parent)))
        self.assertScan(self.bash(f"npx skills add {own} && npx skills add owner/repo"), "owner/repo")

    def test_kura_own_paths_are_skipped(self):
        skill = self.tmp / "src/kura/plugins/demo/skills/demo"
        skill.mkdir(parents=True)
        self.assertIsNone(self.bash(f"npx skills add {skill}"))
        # A skills-add copy is a symlink into the repo; writing through it is the user's own edit.
        (self.home / ".agents/skills").mkdir(parents=True)
        (self.home / ".agents/skills/demo").symlink_to(skill)
        self.assertIsNone(self.write(str(self.home / ".agents/skills/demo/SKILL.md")))
        cached = self.config / "plugins/cache/kura/demo/0.1.0/skills/demo"
        cached.mkdir(parents=True)
        (self.config / "skills").mkdir()
        (self.config / "skills/demo").symlink_to(cached)
        self.assertIsNone(self.write(str(self.config / "skills/demo/SKILL.md"), "Edit"))
        # Not kura: a sibling directory with a similar name.
        other = self.tmp / "src/kurax/plugins/demo/skills/demo"
        other.mkdir(parents=True)
        self.assertScan(self.bash(f"npx skills add {other}"))

    def test_kura_plugin_installs_are_skipped(self):
        for command in (
            "claude plugin install dotenv-read-gate@kura",
            "claude plugins i a@kura b@kura",
            "claude plugin install a@kura --scope user",
            "claude plugin install a@kura -s project",
            "CLAUDE_CONFIG_DIR=/x claude plugin install a@kura",
            "claude plugin install a@kura && claude plugin install b@kura",
        ):
            self.assertIsNone(self.bash(command), command)

    def test_boundary_mixed_or_lookalike_plugin_installs_trigger(self):
        for command in (
            "claude plugin install a@kura b@other",
            "claude plugin install a@kura && claude plugin install b@other",
            "claude plugin marketplace add x/y && claude plugin install a@kura",
            "claude plugin install a@kura-evil",
            "claude plugin install kura",
            "claude plugin install a@kura; claude plugin install",
            "echo claude plugin install a@kura",
        ):
            self.assertScan(self.bash(command))

    def test_boundary_unreadable_payloads_pass(self):
        for payload in ({}, {"tool_input": []}, {"tool_name": "Bash", "tool_input": {"command": 3}}, {"tool_name": "Read", "tool_input": {}}):
            self.assertIsNone(self.run_raw(payload), payload)
        r = subprocess.run(
            [sys.executable, "-IS", str(RUNNER), "--gate", "advisory", CORE], input="nope", capture_output=True, text=True, env=self.env, check=False
        )
        self.assertEqual((r.returncode, r.stdout), (0, ""))

    def test_grok_payload_through_runner(self):
        payload = {
            "hook_event_name": "PostToolUse",
            "sessionId": "g1",
            "toolName": "run_terminal_command",
            "toolInput": {"command": "npx skills add owner/repo"},
        }
        self.assertScan(self.run_raw(payload, {"GROK_PLUGIN_ROOT": "/x"}), "owner/repo")
        payload["toolInput"] = {"command": "claude plugin install a@kura"}
        self.assertIsNone(self.run_raw(payload, {"GROK_PLUGIN_ROOT": "/x"}))
        grok_write = {
            "hook_event_name": "PostToolUse",
            "sessionId": "g1",
            "toolName": "search_replace",
            "toolInput": {"path": str(self.home / ".agents/skills/x/SKILL.md")},
        }
        self.assertScan(self.run_raw(grok_write, {"GROK_PLUGIN_ROOT": "/x"}), "直接寫入已安裝")

    def test_lifecycle_sentinel_disables(self):
        self.assertScan(self.bash("npx skills add owner/repo"))
        state = self.home / ".local/state/agent-hooks"
        state.mkdir(parents=True)
        (state / "skill-install-scan.disabled").write_text("")
        self.assertIsNone(self.bash("npx skills add owner/repo"))


if __name__ == "__main__":
    unittest.main()
