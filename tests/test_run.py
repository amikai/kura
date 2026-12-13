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
AGENT_ENV = ("KURA_AGENT", "GROK_PLUGIN_ROOT", "PLUGIN_ROOT", "PLUGIN_DATA", "CLAUDE_PLUGIN_ROOT")


def run(core: Path, payload, agent_env: dict[str, str], gate: str = "security", extra_flags: tuple[str, ...] = ()):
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
            [sys.executable, "-IS", str(RUNNER), *extra_flags, "--gate", gate, str(core)],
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
AGY = {"PLUGIN_ROOT": "/x", "PLUGIN_DATA": "/y"}


def agy_tool(name: str, args: dict, event: str = "PreToolUse", **extra) -> dict:
    return {
        "hookEventName": event,
        "conversationId": "conv-1",
        "workspacePaths": ["/tmp"],
        "toolCall": {"id": "tc-1", "name": name, "args": args},
        **extra,
    }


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


class AntigravityAdapter(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.dir = Path(self.tmp.name)

    def core(self, body: str, name: str = "core.py") -> Path:
        f = self.dir / name
        f.write_text("import json, os, sys\n" + body, encoding="utf-8")
        return f

    def test_detect_agent_precedence(self):
        sys.path.insert(0, str(ROOT / "lib"))
        import run as runner  # noqa: PLC0415

        self.assertEqual(runner.detect_agent({}, explicit="agy"), "agy")
        self.assertEqual(runner.detect_agent({"PLUGIN_ROOT": "/p", "PLUGIN_DATA": "/d"}), "agy")
        self.assertEqual(runner.detect_agent({"PLUGIN_ROOT": "/p"}), "codex")
        self.assertEqual(runner.detect_agent({"PLUGIN_ROOT": "/p", "PLUGIN_DATA": "/d", "CLAUDE_PLUGIN_ROOT": "/p"}), "codex")
        self.assertEqual(runner.detect_agent({"GROK_PLUGIN_ROOT": "/g", "PLUGIN_ROOT": "/p", "PLUGIN_DATA": "/d"}), "grok")

    def test_dotenv_run_command_and_read_file(self):
        deny_cmd = run(DOTENV, agy_tool("run_command", {"CommandLine": "cat .env"}), AGY)
        self.assertEqual((deny_cmd.returncode, deny_cmd.stderr), (0, ""))
        self.assertEqual(json.loads(deny_cmd.stdout)["decision"], "deny")

        allow_cmd = run(DOTENV, agy_tool("run_command", {"CommandLine": "ls -la"}), AGY)
        self.assertEqual((allow_cmd.returncode, allow_cmd.stderr), (0, ""))
        self.assertEqual(json.loads(allow_cmd.stdout)["decision"], "allow")

        deny_read = run(DOTENV, agy_tool("read_file", {"Path": "/repo/.env"}), AGY)
        self.assertEqual((deny_read.returncode, deny_read.stderr), (0, ""))
        self.assertEqual(json.loads(deny_read.stdout)["decision"], "deny")

        allow_read = run(DOTENV, agy_tool("read_file", {"Path": "/repo/.env.example"}), AGY)
        self.assertEqual((allow_read.returncode, allow_read.stderr), (0, ""))
        self.assertEqual(json.loads(allow_read.stdout)["decision"], "allow")

    def test_edit_file_single_and_batch(self):
        capture = self.dir / "seen.json"
        echo = self.core(f"open({str(capture)!r}, 'w').write(sys.stdin.read())\n")

        single = agy_tool("edit_file", {"Path": "/a.py", "Target": "x", "Replacement": "y"})
        proc = run(echo, single, AGY)
        self.assertEqual(proc.returncode, 0)
        seen = json.loads(capture.read_text())
        self.assertEqual(seen["tool_name"], "Edit")
        self.assertEqual(seen["tool_input"], {"file_path": "/a.py", "old_string": "x", "new_string": "y", "replace_all": True})
        self.assertEqual(seen["session_id"], "conv-1")
        self.assertEqual(seen["cwd"], "/tmp")
        self.assertEqual(seen["tool_use_id"], "tc-1")

        batch = agy_tool(
            "edit_file",
            {"Path": "/a.py", "Edits": [{"Target": "a", "Replacement": "b"}, {"Target": "c", "Replacement": "d"}]},
        )
        proc = run(echo, batch, AGY)
        self.assertEqual(proc.returncode, 0)
        seen = json.loads(capture.read_text())
        self.assertEqual(seen["tool_name"], "MultiEdit")
        self.assertEqual(
            seen["tool_input"],
            {
                "file_path": "/a.py",
                "edits": [
                    {"old_string": "a", "new_string": "b", "replace_all": True},
                    {"old_string": "c", "new_string": "d", "replace_all": True},
                ],
            },
        )

    def test_write_file_overwrite_and_append(self):
        capture = self.dir / "seen.json"
        echo = self.core(f"open({str(capture)!r}, 'w').write(sys.stdin.read())\n")

        # Overwrite
        proc = run(echo, agy_tool("write_file", {"Path": "f.txt", "Content": "new\n"}, workspacePaths=[str(self.dir)]), AGY)
        self.assertEqual(proc.returncode, 0)
        seen = json.loads(capture.read_text())
        self.assertEqual((seen["tool_name"], seen["tool_input"]["content"]), ("Write", "new\n"))

        # Append to existing UTF-8 file combines existing + new (including leading `~/` paths)
        existing = self.dir / "f.txt"
        existing.write_text("old\n", encoding="utf-8")
        proc = run(
            echo,
            agy_tool("write_file", {"Path": "f.txt", "Content": "more\n", "Append": True}, workspacePaths=[str(self.dir)]),
            AGY,
        )
        self.assertEqual(proc.returncode, 0)
        seen = json.loads(capture.read_text())
        self.assertEqual(seen["tool_input"]["content"], "old\nmore\n")

        proc = run(
            echo,
            agy_tool("write_file", {"Path": "~/f.txt", "Content": "tilde\n", "Append": True}, workspacePaths=["/nonexistent"]),
            {**AGY, "HOME": str(self.dir)},
        )
        self.assertEqual(proc.returncode, 0)
        seen = json.loads(capture.read_text())
        self.assertEqual(seen["tool_input"]["content"], "old\ntilde\n")

        # Append to unreadable / non-UTF-8 file fails closed under security gate
        bad = self.dir / "bin.dat"
        bad.write_bytes(b"\xff\xfe\x00")
        deny_proc = run(
            echo,
            agy_tool("write_file", {"Path": str(bad), "Content": "more", "Append": True}, workspacePaths=[str(self.dir)]),
            AGY,
            gate="security",
        )
        self.assertEqual((deny_proc.returncode, deny_proc.stderr), (0, ""))
        body = json.loads(deny_proc.stdout)
        self.assertEqual(body["decision"], "deny")
        self.assertIn("Cannot rebuild", body["reason"])

        allow_proc = run(
            echo,
            agy_tool("write_file", {"Path": str(bad), "Content": "more", "Append": True}, workspacePaths=[str(self.dir)]),
            AGY,
            gate="advisory",
        )
        self.assertEqual(json.loads(allow_proc.stdout)["decision"], "allow")

    def test_mcp_and_subagent_mapping(self):
        capture = self.dir / "seen.jsonl"
        echo = self.core(f"open({str(capture)!r}, 'a').write(sys.stdin.read() + '\\n')\n")

        mcp = agy_tool("call_mcp_tool", {"ServerName": "github", "ToolName": "create_issue", "Arguments": {"title": "hi"}})
        proc = run(echo, mcp, AGY)
        self.assertEqual(proc.returncode, 0)
        seen = json.loads(capture.read_text().splitlines()[-1])
        self.assertEqual(seen["tool_name"], "mcp__github__create_issue")
        self.assertEqual(seen["tool_input"], {"title": "hi"})

        # Single invoke_subagent
        single = agy_tool("invoke_subagent", {"Prompt": "check", "Role": "Reviewer", "TypeName": "research", "Model": "flash"})
        run(echo, single, AGY)
        seen = json.loads(capture.read_text().splitlines()[-1])
        self.assertEqual(seen["tool_name"], "Agent")
        self.assertEqual(
            seen["tool_input"],
            {"prompt": "check", "description": "Reviewer", "subagent_type": "research", "model": "flash"},
        )

        # Multi-subagent array fans out and denies if any item denies
        gate = self.core(
            "p = json.load(sys.stdin)\n"
            "if p['tool_input'].get('model') == 'fable':\n"
            "    print(json.dumps({'hookSpecificOutput': {'hookEventName': 'PreToolUse', 'permissionDecision': 'deny', 'permissionDecisionReason': 'no fable'}}))\n"
        )
        multi = agy_tool(
            "invoke_subagent",
            {
                "Subagents": [
                    {"Prompt": "a", "Role": "One", "TypeName": "self", "Model": "flash"},
                    {"Prompt": "b", "Role": "Two", "TypeName": "self", "Model": "fable"},
                ]
            },
        )
        proc = run(gate, multi, AGY)
        self.assertEqual((proc.returncode, proc.stderr), (0, ""))
        self.assertEqual(json.loads(proc.stdout), {"decision": "deny", "reason": "no fable"})

    def test_pre_tool_use_ask_and_overwrite(self):
        ask = self.core(
            'print(json.dumps({"hookSpecificOutput": {"hookEventName": "PreToolUse",'
            ' "permissionDecision": "ask", "permissionDecisionReason": "confirm?"}}))\n'
        )
        proc = run(ask, agy_tool("run_command", {"CommandLine": "rm -rf x"}), AGY)
        self.assertEqual((proc.returncode, proc.stderr), (0, ""))
        self.assertEqual(json.loads(proc.stdout), {"decision": "ask", "reason": "confirm?"})

        rewrite = self.core(
            'print(json.dumps({"hookSpecificOutput": {"hookEventName": "PreToolUse",'
            ' "updatedInput": {"file_path": "/cache/small.jpg"}, "additionalContext": "shrunk"}}))\n'
        )
        proc = run(rewrite, agy_tool("read_file", {"Path": "/orig/big.png"}), AGY)
        self.assertEqual((proc.returncode, proc.stderr), (0, ""))
        self.assertEqual(
            json.loads(proc.stdout),
            {"decision": "allow", "overwrite": {"Path": "/cache/small.jpg"}, "reason": "shrunk"},
        )

    def test_security_fail_closed_always_exits_zero(self):
        exit2 = self.core("sys.stderr.write('blocked by exit2\\n'); sys.exit(2)\n")
        proc = run(exit2, agy_tool("run_command", {"CommandLine": "ls"}), AGY)
        self.assertEqual((proc.returncode, proc.stderr), (0, ""))
        self.assertEqual(json.loads(proc.stdout), {"decision": "deny", "reason": "blocked by exit2"})

        boom = self.core("raise RuntimeError('boom')\n")
        proc = run(boom, agy_tool("run_command", {"CommandLine": "ls"}), AGY)
        self.assertEqual((proc.returncode, proc.stderr), (0, ""))
        body = json.loads(proc.stdout)
        self.assertEqual(body["decision"], "deny")
        self.assertIn("boom", body["reason"])

        # Advisory crash passes open with exit 0
        proc = run(boom, agy_tool("run_command", {"CommandLine": "ls"}), AGY, gate="advisory")
        self.assertEqual((proc.returncode, proc.stderr), (0, ""))
        self.assertEqual(json.loads(proc.stdout), {"decision": "allow"})

        # Missing pydeps under agy security gate exits 0 with deny JSON
        hooks = self.dir / "hooks"
        hooks.mkdir()
        (hooks / "_kura_run.py").write_bytes(RUNNER.read_bytes())
        (hooks / "pydeps.txt").write_text("demo==1.0 --hash=sha256:00\n")
        (hooks / "core.py").write_text("pass\n")
        env = {k: v for k, v in os.environ.items() if k not in AGENT_ENV}
        env["KURA_PYDEPS_HOME"] = str(self.dir / "empty-pydeps")
        missing = subprocess.run(
            [sys.executable, "-IS", str(hooks / "_kura_run.py"), "--agent", "agy", "--gate", "security", "--pydeps", "core.py"],
            input=json.dumps(agy_tool("run_command", {"CommandLine": "ls"})),
            text=True,
            capture_output=True,
            env=env,
            timeout=10,
            check=False,
        )
        self.assertEqual((missing.returncode, missing.stderr), (0, ""))
        body = json.loads(missing.stdout)
        self.assertEqual(body["decision"], "deny")
        self.assertIn("--setup-pydeps", body["reason"])

    def test_post_tool_use_overwrite_and_bashka_exit_code(self):
        note_core = self.core(
            'print(json.dumps({"hookSpecificOutput": {"hookEventName": "PostToolUse", "additionalContext": "check lint"}}))\n'
        )
        with_result = agy_tool("write_file", {"Path": "/a.py", "Content": "x"}, event="PostToolUse", result="wrote /a.py")
        proc = run(note_core, with_result, AGY, gate="advisory")
        self.assertEqual((proc.returncode, proc.stderr), (0, ""))
        self.assertEqual(json.loads(proc.stdout), {"overwriteResult": "wrote /a.py\n\ncheck lint"})

        # Exit-2 stderr feedback also appends via overwriteResult
        exit2_core = self.core("sys.stderr.write('fix description\\n'); sys.exit(2)\n")
        proc = run(exit2_core, with_result, AGY, gate="advisory")
        self.assertEqual((proc.returncode, proc.stderr), (0, ""))
        self.assertEqual(json.loads(proc.stdout), {"overwriteResult": "wrote /a.py\n\nfix description"})

        # Without result field, returns {}
        no_result = agy_tool("write_file", {"Path": "/a.py", "Content": "x"}, event="PostToolUse")
        proc = run(note_core, no_result, AGY, gate="advisory")
        self.assertEqual((proc.returncode, proc.stderr), (0, ""))
        self.assertEqual(json.loads(proc.stdout), {})

        # Bashka PostToolUse sees exit_code and stderr/output in tool_response
        bashka_post = ROOT / "plugins" / "bashka" / "hooks" / "post_tool_use_failure.py"
        failed_sign = agy_tool(
            "run_command",
            {"CommandLine": "git commit -m hi"},
            event="PostToolUse",
            result="Command exited with code 128\nerror: gpg failed to sign the data",
        )
        proc = run(bashka_post, failed_sign, AGY, gate="advisory")
        self.assertEqual((proc.returncode, proc.stderr), (0, ""))
        out = json.loads(proc.stdout)
        self.assertIn("Signing failed:", out["overwriteResult"])

        # Also works when failure comes through error field
        failed_err = agy_tool(
            "run_command",
            {"CommandLine": "git commit -m hi"},
            event="PostToolUse",
            result="",
            error="Error connecting to agent",
        )
        proc = run(bashka_post, failed_err, AGY, gate="advisory")
        self.assertEqual((proc.returncode, proc.stderr), (0, ""))
        self.assertIn("Signing failed:", json.loads(proc.stdout)["overwriteResult"])

    def test_session_start_pre_invocation_and_stop(self):
        # SessionStart -> injectSteps
        ss_core = self.core('print(json.dumps({"systemMessage": "hello session"}))\n')
        proc = run(ss_core, {"hookEventName": "SessionStart", "conversationId": "c1"}, AGY, gate="advisory")
        self.assertEqual((proc.returncode, proc.stderr), (0, ""))
        self.assertEqual(
            json.loads(proc.stdout),
            {"injectSteps": [{"systemMessage": {"systemMessage": "hello session"}}]},
        )

        # PreInvocation invocationNum == 0 -> runs UserPromptSubmit core (inject & terminate)
        prompt_core = self.core(
            "p = json.load(sys.stdin)\n"
            "assert p['hook_event_name'] == 'UserPromptSubmit'\n"
            "if p.get('prompt') == 'bad':\n"
            "    print(json.dumps({'decision': 'block', 'reason': 'nope'}))\n"
            "else:\n"
            "    print(json.dumps({'systemMessage': 'noted: ' + p.get('prompt', '')}))\n"
        )
        ok_proc = run(
            prompt_core,
            {"hookEventName": "PreInvocation", "conversationId": "c1", "invocationNum": 0, "lastUserInput": "hi"},
            AGY,
            gate="advisory",
        )
        self.assertEqual((ok_proc.returncode, ok_proc.stderr), (0, ""))
        self.assertEqual(
            json.loads(ok_proc.stdout),
            {"injectSteps": [{"systemMessage": {"systemMessage": "noted: hi"}}]},
        )

        block_proc = run(
            prompt_core,
            {"hookEventName": "PreInvocation", "conversationId": "c1", "invocationNum": 0, "lastUserInput": "bad"},
            AGY,
            gate="advisory",
        )
        self.assertEqual((block_proc.returncode, block_proc.stderr), (0, ""))
        self.assertEqual(
            json.loads(block_proc.stdout),
            {"injectSteps": [{"errorMessage": {"userMessage": "nope"}}], "terminationBehavior": "terminate"},
        )

        # PreInvocation invocationNum > 0 -> skipped, returns {}
        skip_core = self.core("raise AssertionError('must not run')\n")
        skip_proc = run(
            skip_core,
            {"hookEventName": "PreInvocation", "conversationId": "c1", "invocationNum": 2, "lastUserInput": "hi"},
            AGY,
            gate="advisory",
        )
        self.assertEqual((skip_proc.returncode, skip_proc.stderr), (0, ""))
        self.assertEqual(json.loads(skip_proc.stdout), {})

        # Stop decision: block -> decision: continue
        stop_core = self.core('print(json.dumps({"decision": "block", "reason": "finish contracts"}))\n')
        stop_proc = run(
            stop_core,
            {"hookEventName": "Stop", "conversationId": "c1", "continuationActive": False},
            AGY,
            gate="advisory",
        )
        self.assertEqual((stop_proc.returncode, stop_proc.stderr), (0, ""))
        self.assertEqual(json.loads(stop_proc.stdout), {"decision": "continue", "reason": "finish contracts"})

    def test_explicit_agent_flag_sets_kura_agent_for_ask_explainer(self):
        # Copy ask_explainer + _kura_run.py + fake ask core into temp hooks dir so ask_explainer
        # loads our updated runner and we verify it never invokes claude -p under --agent agy.
        hooks = self.dir / "ag_hooks"
        hooks.mkdir()
        (hooks / "_kura_run.py").write_bytes(RUNNER.read_bytes())
        (hooks / "ask_explainer.py").write_bytes(
            (ROOT / "plugins" / "agent-guard" / "hooks" / "ask_explainer.py").read_bytes()
        )
        (hooks / "ask_core.py").write_text(
            'import json, os\n'
            'print(json.dumps({"hookSpecificOutput": {"hookEventName": "PreToolUse",'
            ' "permissionDecision": "ask", "permissionDecisionReason": "agent=" + os.environ.get("KURA_AGENT", "")}}))\n'
        )
        fake_claude = self.dir / "claude"
        marker = self.dir / "claude-was-called"
        fake_claude.write_text(f"#!/bin/sh\ntouch {marker}\nexit 1\n")
        fake_claude.chmod(0o755)

        env = {k: v for k, v in os.environ.items() if k not in AGENT_ENV}
        env["ASK_EXPLAINER_CLAUDE"] = str(fake_claude)
        env["ASK_EXPLAINER_STATE_DIR"] = str(self.dir / "state")
        proc = subprocess.run(
            [
                sys.executable, "-IS", str(hooks / "_kura_run.py"),
                "--agent", "agy", "--gate", "security",
                "ask_explainer.py", "--gate", "security", "ask_core.py",
            ],
            input=json.dumps(agy_tool("run_command", {"CommandLine": "rm -rf /tmp/x"})),
            text=True,
            capture_output=True,
            env=env,
            timeout=10,
            check=False,
        )
        self.assertEqual((proc.returncode, proc.stderr), (0, ""))
        self.assertEqual(json.loads(proc.stdout), {"decision": "ask", "reason": "agent=agy"})
        self.assertFalse(marker.exists(), "ask_explainer must not invoke claude -p under --agent agy")


if __name__ == "__main__":
    unittest.main()
