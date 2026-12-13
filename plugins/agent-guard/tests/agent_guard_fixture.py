"""Shared fixture for the agent-guard tests (not a test file: no test_ prefix).

Hooks run exactly as hooks/hooks.json starts them: the generated command with
${CLAUDE_PLUGIN_ROOT} replaced by the plugin path and `python3` by this interpreter. Everything
is synthetic: temp directories, a copy of prod-targets.example.toml as the user's target list and
git repositories made on the spot; the live Claude settings are never read.
"""

from __future__ import annotations

import json
import os
import shlex
import shutil
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

sys.dont_write_bytecode = True

PLUGIN = Path(__file__).resolve().parents[1]
EXAMPLE_TARGETS = PLUGIN / "prod-targets.example.toml"
RM = PLUGIN / "bin" / "rm"
GIT = shutil.which("git") or "/usr/bin/git"
AGENT_VARS = ("KURA_AGENT", "GROK_PLUGIN_ROOT", "PLUGIN_ROOT")


def real_pydeps_home() -> str:
    """The pydeps base the runner would pick, computed before HOME/XDG are overridden."""
    env = os.environ
    if env.get("KURA_PYDEPS_HOME"):
        return env["KURA_PYDEPS_HOME"]
    data = env.get("XDG_DATA_HOME") or os.path.join(os.path.expanduser("~"), ".local", "share")
    return os.path.join(data, "kura", "pydeps")


PYDEPS_HOME = real_pydeps_home()
# The agent rm deletes /tmp/claude* and $TMPDIR for real, so the test root lives under ~/.cache.
CACHE = Path(os.environ.get("XDG_CACHE_HOME") or Path.home() / ".cache")
ROOT: Path | None = None


def hook_argv(event: str) -> list[str]:
    spec = json.loads((PLUGIN / "hooks" / "hooks.json").read_text())
    command = spec["hooks"][event][0]["hooks"][0]["command"]
    argv = shlex.split(command.replace("${CLAUDE_PLUGIN_ROOT}", str(PLUGIN)))
    assert argv[0] == "python3", argv
    return [sys.executable, *argv[1:]]


def setUpModule() -> None:  # noqa: N802 (unittest hook name)
    global ROOT
    CACHE.mkdir(parents=True, exist_ok=True)
    ROOT = Path(tempfile.mkdtemp(prefix="agent-guard-tests.", dir=CACHE)).resolve()
    target = ROOT / "config" / "agent-guard" / "prod-targets.toml"
    target.parent.mkdir(parents=True)
    shutil.copyfile(EXAMPLE_TARGETS, target)


def tearDownModule() -> None:  # noqa: N802
    if ROOT is not None and ROOT.name.startswith("agent-guard-tests."):
        shutil.rmtree(ROOT, ignore_errors=True)


class Fixture(unittest.TestCase):
    def setUp(self) -> None:
        assert ROOT is not None
        self.directory = tempfile.TemporaryDirectory(prefix="fixture-", dir=ROOT)
        self.addCleanup(self.directory.cleanup)
        self.root = Path(self.directory.name)
        self.home = self.root / "home"
        self.home.mkdir()
        self.tmp = self.root / "tmp"
        self.tmp.mkdir()
        self.targets = ROOT / "config" / "agent-guard" / "prod-targets.toml"
        # The PreToolUse command is ask_explainer wrapping pre_tool_use.py; its documented off
        # switch keeps these decision tests from calling `claude -p` (test_ask_explainer covers it).
        explainer_state = self.root / "explainer-state"
        explainer_state.mkdir()
        (explainer_state / "ask-explainer.disabled").touch()
        self.env = {
            "ASK_EXPLAINER_STATE_DIR": str(explainer_state),
            "HOME": str(self.home),
            "TMPDIR": str(self.tmp),
            "XDG_STATE_HOME": str(self.root / "state"),
            "XDG_CONFIG_HOME": str(ROOT / "config"),
            "KURA_PYDEPS_HOME": PYDEPS_HOME,
            "PATH": os.pathsep.join([str(Path(GIT).parent), "/usr/bin", "/bin"]),
        }

    def run_hook(self, event, payload, extra_env=None, raw=None):
        env = {**self.env, **(extra_env or {})}
        for name in AGENT_VARS:
            if not (extra_env and name in extra_env):
                env.pop(name, None)
        data = raw if raw is not None else json.dumps(payload).encode()
        return subprocess.run(
            hook_argv(event),
            input=data,
            capture_output=True,
            env=env,
            cwd=self.root,
            timeout=30,
            check=False,
        )

    def hook(self, payload, extra_env=None, raw=None):
        result = self.run_hook("PreToolUse", payload, extra_env, raw)
        self.assertEqual(result.returncode, 0, result.stderr.decode())
        return result.stdout.decode()

    def decision(self, command, cwd=None, tool="Bash", extra_env=None, payload=None):
        if payload is None:
            payload = {"tool_name": tool, "cwd": str(cwd or self.root)}
            payload["tool_input"] = {"command": command} if tool == "Bash" else {}
        output = self.hook(payload, extra_env)
        if not output.strip():
            return None
        data = json.loads(output)["hookSpecificOutput"]
        self.assertEqual(data["hookEventName"], "PreToolUse")
        return data["permissionDecision"]

    def reason(self, command, cwd=None):
        output = self.hook({"tool_name": "Bash", "cwd": str(cwd or self.root), "tool_input": {"command": command}})
        return json.loads(output)["hookSpecificOutput"]["permissionDecisionReason"] if output.strip() else None

    def check(self, cases):
        for command, expected in cases:
            with self.subTest(command=command):
                self.assertEqual(self.decision(command), expected)

    def edit(self, tool, path, cwd=None):
        output = self.hook({"tool_name": tool, "cwd": str(cwd or self.root), "tool_input": {"file_path": str(path)}})
        return json.loads(output)["hookSpecificOutput"]["permissionDecision"] if output.strip() else None

    def check_edits(self, cases, cwd=None):
        for path, expected in cases:
            for tool in ("Write", "Edit"):
                with self.subTest(tool=tool, path=str(path), cwd=str(cwd)):
                    self.assertEqual(self.edit(tool, path, cwd), expected)
