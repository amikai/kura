"""Tests for lib/run.py, the runner every plugin hook goes through.

Known-good / known-bad pairs per agent payload shape, the Codex `ask` rewrite, the fail-closed
branches of a security gate (crash, truncated input) and the advisory pass-through.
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

ROOT = Path(__file__).resolve().parents[1]
RUNNER = ROOT / "lib" / "run.py"
DOTENV = ROOT / "plugins" / "dotenv-read-gate" / "hooks" / "dotenv_read_gate.py"
AGENT_ENV = ("KURA_AGENT", "GROK_PLUGIN_ROOT", "PLUGIN_ROOT")


def run(core: Path, payload, agent_env: dict[str, str], gate: str = "security"):
    env = os.environ.copy()
    for key in AGENT_ENV:
        env.pop(key, None)
    env.pop("DOTENV_READ_GATE_OFF", None)
    with tempfile.TemporaryDirectory() as temp:
        env["DOTENV_READ_GATE_SENTINEL"] = str(Path(temp) / "sentinel")
        env["DOTENV_READ_GATE_AUDIT"] = str(Path(temp) / "audit.jsonl")
        env.update(agent_env)
        raw = payload if isinstance(payload, str) else json.dumps(payload)
        return subprocess.run(
            [sys.executable, "-IS", str(RUNNER), "--gate", gate, str(core)],
            input=raw,
            text=True,
            capture_output=True,
            env=env,
            timeout=10,
            check=False,
        )


def decision(proc) -> str:
    if proc.returncode == 2:
        return "deny"
    out = proc.stdout.strip()
    if not out:
        return "allow"
    return json.loads(out).get("hookSpecificOutput", {}).get("permissionDecision", "allow")


CLAUDE = {}
CODEX = {"PLUGIN_ROOT": "/x", "CLAUDE_PLUGIN_ROOT": "/x"}
GROK = {"GROK_PLUGIN_ROOT": "/x", "CLAUDE_PLUGIN_ROOT": "/x"}
PI = {"KURA_AGENT": "pi"}


def claude_bash(cmd: str) -> dict:
    return {"session_id": "s", "hook_event_name": "PreToolUse", "cwd": "/tmp", "tool_name": "Bash", "tool_input": {"command": cmd}}


def grok_tool(tool: str, tool_input: dict, truncated: bool = False) -> dict:
    return {
        "hookEventName": "pre_tool_use",
        "hook_event_name": "PreToolUse",
        "sessionId": "s",
        "cwd": "/tmp",
        "toolName": tool,
        "toolInput": tool_input,
        "toolUseId": "t",
        "toolInputTruncated": truncated,
    }


class AgentShapes(unittest.TestCase):
    def test_claude_bash(self):
        self.assertEqual(decision(run(DOTENV, claude_bash("cat .env"), CLAUDE)), "deny")
        self.assertEqual(decision(run(DOTENV, claude_bash("ls -la"), CLAUDE)), "allow")

    def test_codex_bash(self):
        self.assertEqual(decision(run(DOTENV, claude_bash("cat .env"), CODEX)), "deny")
        self.assertEqual(decision(run(DOTENV, claude_bash("ls -la"), CODEX)), "allow")

    def test_grok_camel_case(self):
        self.assertEqual(decision(run(DOTENV, grok_tool("run_terminal_command", {"command": "cat .env"}), GROK)), "deny")
        self.assertEqual(decision(run(DOTENV, grok_tool("run_terminal_command", {"command": "ls"}), GROK)), "allow")

    def test_grok_read_file_keys(self):
        for key in ("file_path", "path", "target_file"):
            with self.subTest(key=key):
                p = grok_tool("read_file", {key: "/repo/.env"})
                self.assertEqual(decision(run(DOTENV, p, GROK)), "deny")
        self.assertEqual(decision(run(DOTENV, grok_tool("read_file", {"path": "/repo/.env.example"}), GROK)), "allow")

    def test_grok_truncated_input_fails_closed(self):
        p = grok_tool("run_terminal_command", {"command": "ls"}, truncated=True)
        self.assertEqual(decision(run(DOTENV, p, GROK)), "deny")
        self.assertEqual(decision(run(DOTENV, p, GROK, gate="advisory")), "allow")

    def test_pi_lowercase_tools(self):
        p = {"hook_event_name": "PreToolUse", "session_id": "s", "cwd": "/tmp", "tool_name": "read", "tool_input": {"path": "/r/.env"}}
        self.assertEqual(decision(run(DOTENV, p, PI)), "deny")
        p["tool_input"] = {"path": "/r/README.md"}
        self.assertEqual(decision(run(DOTENV, p, PI)), "allow")


class FakeCores(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.dir = Path(self.tmp.name)

    def tearDown(self):
        self.tmp.cleanup()

    def core(self, body: str) -> Path:
        f = self.dir / "core.py"
        f.write_text("import json, sys\n" + body, encoding="utf-8")
        return f

    def test_codex_ask_becomes_deny_for_security(self):
        ask = self.core(
            'print(json.dumps({"hookSpecificOutput": {"hookEventName": "PreToolUse",'
            ' "permissionDecision": "ask", "permissionDecisionReason": "confirm"}}))\n'
        )
        proc = run(ask, claude_bash("rm -rf x"), CODEX)
        self.assertEqual(decision(proc), "deny")
        self.assertIn("confirm", proc.stdout)
        self.assertEqual(decision(run(ask, claude_bash("rm -rf x"), CODEX, gate="advisory")), "allow")
        # Agents that support ask keep it.
        self.assertEqual(decision(run(ask, claude_bash("rm -rf x"), GROK)), "ask")
        self.assertEqual(decision(run(ask, claude_bash("rm -rf x"), CLAUDE)), "ask")

    def test_crash_fails_closed_only_for_security(self):
        boom = self.core("raise RuntimeError('boom')\n")
        for env in (CLAUDE, CODEX, GROK, PI):
            with self.subTest(env=env):
                self.assertEqual(decision(run(boom, claude_bash("ls"), env)), "deny")
                self.assertEqual(decision(run(boom, claude_bash("ls"), env, gate="advisory")), "allow")

    def test_core_sees_claude_shape(self):
        echo = self.core("p = json.load(sys.stdin); sys.stderr.write(json.dumps([p['tool_name'], p['tool_input']]))\n")
        proc = run(echo, grok_tool("search_replace", {"path": "/a.py", "old_string": "a", "new_string": "b"}), GROK)
        name, tool_input = json.loads(proc.stderr)
        self.assertEqual(name, "Edit")
        self.assertEqual(tool_input["file_path"], "/a.py")

    def test_codex_apply_patch_runs_per_file(self):
        deny_secret = self.core(
            "p = json.load(sys.stdin)\n"
            "if p['tool_input']['file_path'].endswith('secret.txt'):\n"
            "    print('no', file=sys.stderr); sys.exit(2)\n"
        )
        patch = "*** Begin Patch\n*** Update File: a.py\n@@\n-x\n+y\n*** Add File: secret.txt\n+z\n*** End Patch\n"
        p = {"hook_event_name": "PreToolUse", "session_id": "s", "cwd": "/tmp", "tool_name": "apply_patch", "tool_input": {"command": patch}}
        self.assertEqual(decision(run(deny_secret, p, CODEX)), "deny")
        p["tool_input"] = {"command": patch.replace("secret.txt", "b.py")}
        self.assertEqual(decision(run(deny_secret, p, CODEX)), "allow")


if __name__ == "__main__":
    unittest.main()
