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

    def test_shell_core_for_every_agent(self):
        sh = self.dir / "core.sh"
        sh.write_text('in=$(cat)\ncase "$in" in *secret*) echo "no" >&2; exit 2;; esac\nexit 0\n', encoding="utf-8")
        for env in (CLAUDE, CODEX, GROK, PI):
            with self.subTest(env=env):
                self.assertEqual(decision(run(sh, claude_bash("cat secret"), env)), "deny")
                self.assertEqual(decision(run(sh, claude_bash("ls"), env)), "allow")

    def test_core_sees_claude_shape(self):
        echo = self.core("p = json.load(sys.stdin); sys.stderr.write(json.dumps([p['tool_name'], p['tool_input']]))\n")
        proc = run(echo, grok_tool("search_replace", {"path": "/a.py", "old_string": "a", "new_string": "b"}), GROK)
        name, tool_input = json.loads(proc.stderr)
        self.assertEqual(name, "Edit")
        self.assertEqual(tool_input["file_path"], "/a.py")

    def codex_patch(self, patch: str) -> dict:
        return {"hook_event_name": "PreToolUse", "session_id": "s", "cwd": str(self.dir), "tool_name": "apply_patch", "tool_input": {"command": patch}}

    def test_codex_apply_patch_runs_per_file(self):
        (self.dir / "a.py").write_text("x\n")
        deny_secret = self.core(
            "p = json.load(sys.stdin)\n"
            "if p['tool_input']['file_path'].endswith('secret.txt'):\n"
            "    print('no', file=sys.stderr); sys.exit(2)\n"
        )
        patch = "*** Begin Patch\n*** Update File: a.py\n@@\n-x\n+y\n*** Add File: secret.txt\n+z\n*** End Patch\n"
        self.assertEqual(decision(run(deny_secret, self.codex_patch(patch), CODEX)), "deny")
        self.assertEqual(decision(run(deny_secret, self.codex_patch(patch.replace("secret.txt", "b.py")), CODEX)), "allow")

    def test_codex_apply_patch_sends_rebuilt_content(self):
        contract = self.dir / "c1.md"
        contract.write_text("---\nid: c1\ntests: [a, b]\n---\n\n# C holds\n")
        echo = self.core(
            "p = json.load(sys.stdin)\n"
            "sys.stderr.write(json.dumps([p['tool_name'], p['tool_input']['file_path'], p['tool_input']['content']]))\n"
        )
        patch = (
            "*** Begin Patch\n*** Update File: c1.md\n@@ id: c1\n-tests: [a, b]\n+tests: [a]\n"
            " ---\n*** End Patch\n"
        )
        proc = run(echo, self.codex_patch(patch), CODEX)
        name, path, content = json.loads(proc.stderr)
        self.assertEqual((name, path), ("Write", str(contract)))
        self.assertEqual(content, "---\nid: c1\ntests: [a]\n---\n\n# C holds\n")

    def test_codex_unapplied_patch_fails_closed_only_for_security(self):
        (self.dir / "a.py").write_text("x\n")
        allow = self.core("pass\n")
        patch = "*** Begin Patch\n*** Update File: a.py\n@@\n-not in file\n+y\n*** End Patch\n"
        proc = run(allow, self.codex_patch(patch), CODEX)
        self.assertEqual(decision(proc), "deny")
        self.assertIn("Cannot rebuild", proc.stdout)
        self.assertEqual(decision(run(allow, self.codex_patch(patch), CODEX, gate="advisory")), "allow")
        missing = "*** Begin Patch\n*** Update File: nope.py\n@@\n-x\n+y\n*** End Patch\n"
        self.assertEqual(decision(run(allow, self.codex_patch(missing), CODEX)), "deny")

    def test_codex_move_judges_both_paths(self):
        (self.dir / "c1.md").write_text("keep\n")
        deny_empty = self.core(
            "p = json.load(sys.stdin)\n"
            "if p['tool_input']['content'] == '':\n"
            "    print('emptied ' + p['tool_input']['file_path'], file=sys.stderr); sys.exit(2)\n"
        )
        patch = "*** Begin Patch\n*** Update File: c1.md\n*** Move to: c2.md\n@@\n keep\n*** End Patch\n"
        proc = run(deny_empty, self.codex_patch(patch), CODEX)
        self.assertEqual(decision(proc), "deny")
        self.assertIn("c1.md", proc.stderr)


class NonUtf8Stdin(unittest.TestCase):
    def test_bytes_reach_the_core_for_every_agent(self):
        with tempfile.TemporaryDirectory() as temp:
            core = Path(temp) / "core.py"
            core.write_text("import sys\nsys.stdout.write(repr(sys.stdin.buffer.read()))\n")
            for agent_env in (CLAUDE, CODEX, GROK):
                env = {k: v for k, v in os.environ.items() if k not in AGENT_ENV}
                env.update(agent_env)
                proc = subprocess.run(
                    [sys.executable, "-IS", str(RUNNER), "--gate", "security", str(core)],
                    input=b"\xff{",
                    capture_output=True,
                    env=env,
                    timeout=10,
                    check=False,
                )
                self.assertEqual((proc.returncode, proc.stdout), (0, b"b'\\xff{'"), (agent_env, proc.stderr))


class RunnerFlags(unittest.TestCase):
    """--agents and --pydeps, run from a scratch plugin hooks/ directory."""

    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.hooks = Path(self.temp.name) / "hooks"
        self.hooks.mkdir()
        (self.hooks / "_kura_run.py").write_bytes(RUNNER.read_bytes())
        (self.hooks / "pydeps.txt").write_text("demo-pkg==1.0 --hash=sha256:00\n")
        # The core imports a package that only the pydeps directory provides.
        (self.hooks / "core.py").write_text(
            "import json, sys\nimport kura_demo_pkg\nprint(json.dumps({'systemMessage': kura_demo_pkg.VALUE}))\n"
        )
        self.home = Path(self.temp.name) / "pydeps"

    def invoke(self, *flags, agent_env=None):
        env = os.environ.copy()
        for key in AGENT_ENV:
            env.pop(key, None)
        env["KURA_PYDEPS_HOME"] = str(self.home)
        env.update(agent_env or {})
        return subprocess.run(
            [sys.executable, "-IS", str(self.hooks / "_kura_run.py"), *flags, "core.py"],
            input=json.dumps(claude_bash("ls")),
            text=True,
            capture_output=True,
            env=env,
            timeout=10,
            check=False,
        )

    def install_fake_pydeps(self):
        sys.path.insert(0, str(ROOT / "lib"))
        import run as runner  # noqa: PLC0415

        target = Path(runner.pydeps_dir(str(self.hooks / "pydeps.txt"), {"KURA_PYDEPS_HOME": str(self.home)}))
        target.mkdir(parents=True)
        (target / "kura_demo_pkg.py").write_text("VALUE = 'from pydeps'\n")

    def test_missing_pydeps_blocks_security_and_names_the_setup_command(self):
        proc = self.invoke("--gate", "security", "--pydeps")
        self.assertEqual(proc.returncode, 2)
        self.assertIn("--setup-pydeps", proc.stderr)
        self.assertIn(str(self.hooks / "_kura_run.py"), proc.stderr)

    def test_missing_pydeps_passes_advisory_silently(self):
        proc = self.invoke("--gate", "advisory", "--pydeps")
        self.assertEqual((proc.returncode, proc.stdout, proc.stderr), (0, "", ""))

    def test_installed_pydeps_are_importable_for_every_agent(self):
        self.install_fake_pydeps()
        for agent_env in (CLAUDE, CODEX, GROK):
            proc = self.invoke("--gate", "security", "--pydeps", agent_env=agent_env)
            self.assertEqual(proc.returncode, 0, proc.stderr)
            self.assertIn("from pydeps", proc.stdout)

    def test_pydeps_dir_changes_with_the_lock(self):
        sys.path.insert(0, str(ROOT / "lib"))
        import run as runner  # noqa: PLC0415

        env = {"KURA_PYDEPS_HOME": str(self.home)}
        lock = self.hooks / "pydeps.txt"
        before = runner.pydeps_dir(str(lock), env)
        lock.write_text("demo-pkg==2.0 --hash=sha256:01\n")
        self.assertNotEqual(before, runner.pydeps_dir(str(lock), env))
        self.assertTrue(before.endswith(f"-cp{sys.version_info[0]}{sys.version_info[1]}"))

    def test_agents_filter_skips_other_agents(self):
        self.install_fake_pydeps()
        skipped = self.invoke("--agents", "grok", "--pydeps", agent_env=CLAUDE)
        self.assertEqual((skipped.returncode, skipped.stdout), (0, ""))
        ran = self.invoke("--agents", "grok", "--pydeps", agent_env=GROK)
        self.assertIn("from pydeps", ran.stdout)

    def test_setup_without_a_lock_fails(self):
        (self.hooks / "pydeps.txt").unlink()
        proc = subprocess.run(
            [sys.executable, "-IS", str(self.hooks / "_kura_run.py"), "--setup-pydeps"],
            text=True,
            capture_output=True,
            timeout=10,
            check=False,
        )
        self.assertEqual(proc.returncode, 1)
        self.assertIn("needs no Python packages", proc.stderr)


class PatchParsing(unittest.TestCase):
    def setUp(self):
        sys.path.insert(0, str(ROOT / "lib"))
        import run as runner  # noqa: PLC0415

        self.r = runner

    def test_multiple_hunks_and_anchor(self):
        old = "def a():\n    return 1\n\ndef b():\n    return 1\n"
        body = ["@@ def b():", "-    return 1", "+    return 2"]
        self.assertEqual(self.r.apply_update(old, body), "def a():\n    return 1\n\ndef b():\n    return 2\n")

    def test_trailing_whitespace_fuzz(self):
        self.assertEqual(self.r.apply_update("x  \ny\n", ["-x", "+z"]), "z\ny\n")

    def test_mismatch_raises(self):
        with self.assertRaises(self.r.PatchError):
            self.r.apply_update("x\n", ["-q", "+z"])


if __name__ == "__main__":
    unittest.main()
