"""Shared fixtures for the bashka plugin tests (imported by test_*.py; not a test itself).

Synthetic only: every test works in a temporary directory with its own HOME and XDG_* and never
reads or writes the live agent settings. Hooks are started exactly as hooks/hooks.json starts them
(`python3 -IS "${CLAUDE_PLUGIN_ROOT}/hooks/_kura_run.py" ...`, with this interpreter for python3),
by default as Claude Code does; `agent=` switches the environment to the Grok or Codex marker the
runner detects.

Run a test file with `python3 -IS plugins/bashka/tests/test_<name>.py`; -I drops the script
directory from sys.path, so every test file inserts it before `import support`.
"""

from __future__ import annotations

import hashlib
import importlib.machinery
import importlib.util
import json
import os
import platform
import shlex
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

sys.dont_write_bytecode = True

PLUGIN = Path(__file__).resolve().parents[1]
HOOKS = PLUGIN / "hooks"
RUNNER = HOOKS / "_kura_run.py"
AGENT_RUN = PLUGIN / "bin" / "agent-run"
POLICY = PLUGIN / "bin" / "agent-policy.toml"
MISE_DIR = "mise/installs/github-dmtr-kovalenko-bashka"

# Bashka 0.12.0 assets (mise.toml pins the version and, per platform, the asset): SHA256 of each.
NATIVE_SHA256 = {
    ("darwin", "arm64"): "b4a23d4361212ae582a5b1502b4d7a5d785658a9bf3142b02a8481f638fb2c9f",
    ("darwin", "x86_64"): "dbc8435e6d3daeae15bb9e1b3ed94fed33f73f86aa210ff7dac024d89a7bcbd4",
    ("linux", "aarch64"): "8fed05ae0158464ca3f3ea4a1ae386bde4e1347247f59c68d0c79032a269ead7",
    ("linux", "x86_64"): "64263abb2ebfc88c2b56b2fea4744ac1e7553681cf320c2efa593f2c1b62a1e6",
}


def real_data_home() -> Path:
    """XDG_DATA_HOME as the developer's own shell has it, before any fixture overrides it."""
    return Path(os.environ.get("XDG_DATA_HOME") or Path.home() / ".local" / "share")


# The hash-locked tree-sitter packages live outside the plugin; fixtures override HOME and
# XDG_DATA_HOME, so the runner is told the real location through KURA_PYDEPS_HOME.
PYDEPS_HOME = os.environ.get("KURA_PYDEPS_HOME") or str(real_data_home() / "kura" / "pydeps")
NATIVE = real_data_home() / MISE_DIR / "0.12.0" / "bashka"


def load_module(name: str, path: Path):
    loader = importlib.machinery.SourceFileLoader(name, str(path))
    spec = importlib.util.spec_from_loader(name, loader)
    module = importlib.util.module_from_spec(spec)
    sys.modules[name] = module
    loader.exec_module(module)
    return module


def pydeps_dir() -> str:
    """Where kura's runner looks for the packages (same function, same lock file)."""
    runner = load_module("kura_run_for_bashka_tests", RUNNER)
    return runner.pydeps_dir(str(HOOKS / "pydeps.txt"), {"KURA_PYDEPS_HOME": PYDEPS_HOME})


def load_guard():
    """hooks/pre_tool_use.py as a module, for tests that reach into its internals."""
    path = pydeps_dir()
    if not os.path.isdir(path):
        raise RuntimeError(f"tree-sitter packages missing: run python3 -IS {RUNNER} --setup-pydeps")
    if path not in sys.path:
        sys.path.append(path)
    return load_module("bashka_pre_tool_use", HOOKS / "pre_tool_use.py")


_INSTALLER_REASONS: frozenset[str] | None = None


def installer_reasons() -> frozenset[str]:
    """pre_tool_use.INSTALLER_REASONS, loaded once: the deny causes that name the agent-run entry."""
    global _INSTALLER_REASONS
    if _INSTALLER_REASONS is None:
        _INSTALLER_REASONS = load_guard().INSTALLER_REASONS
    return _INSTALLER_REASONS


def hook_command(event: str, matcher: str = "Bash", script: str = "pre_tool_use.py", agents: str | None = None) -> list[str]:
    """argv of the hooks.json command for (event, matcher, script), `python3` -> this interpreter."""
    spec = json.loads((HOOKS / "hooks.json").read_text(encoding="utf-8"))
    for group in spec["hooks"][event]:
        for handler in group["hooks"]:
            command = handler["command"]
            if group.get("matcher") != matcher or not command.rstrip().endswith(script):
                continue
            if (agents is None) == ("--agents" not in command):
                argv = shlex.split(command.replace("${CLAUDE_PLUGIN_ROOT}", str(PLUGIN)))
                assert argv[0] == "python3", argv
                return [sys.executable, *argv[1:]]
    raise LookupError(f"no {event}/{matcher}/{script} hook in hooks.json")


def guard_bash_dir() -> str:
    """The bash directory agent-run picks for the developer's PATH."""
    return load_module("bashka_agent_run_probe", AGENT_RUN).bash_bin()


BASH_DIR = guard_bash_dir()
RUNNER_MODULE = load_module("bashka_agent_run", AGENT_RUN)


def payload(command, **extra) -> dict:
    return {"tool_name": "Bash", "tool_input": {"command": command}, **extra}


def grok_payload(command, **extra) -> dict:
    """Grok Build's PreToolUse shape: camelCase keys, its own tool name, no tool_name."""
    return {
        "hook_event_name": "PreToolUse",
        "hookEventName": "pre_tool_use",
        "sessionId": "synthetic",
        "toolName": "run_terminal_command",
        "toolInput": {"command": command},
        "toolInputTruncated": False,
        **extra,
    }


def codex_payload(command, **extra) -> dict:
    """Codex's PreToolUse shape: Claude's snake_case with the same Bash tool."""
    return {
        "hook_event_name": "PreToolUse",
        "session_id": "synthetic",
        "tool_name": "Bash",
        "tool_input": {"command": command},
        **extra,
    }


AGENT_ENV = {
    "claude": {},
    "grok": {"GROK_PLUGIN_ROOT": str(PLUGIN)},
    "codex": {"PLUGIN_ROOT": str(PLUGIN)},
}


class Fixture(unittest.TestCase):
    def setUp(self):
        self.directory = tempfile.TemporaryDirectory(prefix="bashka-fixture-")
        self.addCleanup(self.directory.cleanup)
        self.root = Path(os.path.realpath(self.directory.name))
        self.home = self.root / "home"
        self.home.mkdir()
        self.env = {
            "HOME": str(self.home),
            "XDG_CONFIG_HOME": str(self.home / "config"),
            "XDG_DATA_HOME": str(self.home / "data"),
            "XDG_STATE_HOME": str(self.home / "state"),
            "XDG_CACHE_HOME": str(self.home / "cache"),
            "KURA_PYDEPS_HOME": PYDEPS_HOME,
            "TMPDIR": str(self.root),
            "PATH": f"{BASH_DIR}:/usr/bin:/bin",
            "NO_COLOR": "1",
        }

    def environment(self, agent="claude"):
        # Claude Code sets none of the markers; the runner falls back to it.
        env = {k: v for k, v in self.env.items() if k not in {"KURA_AGENT", "GROK_PLUGIN_ROOT", "PLUGIN_ROOT"}}
        env.update(AGENT_ENV[agent])
        return env

    @property
    def binary(self) -> Path:
        """Where agent-run looks for Bashka, under this fixture's XDG_DATA_HOME."""
        return Path(self.env["XDG_DATA_HOME"]) / MISE_DIR / "latest" / "bashka"

    def run_hook(self, argv, value, agent="claude", timeout=8):
        raw = value if isinstance(value, bytes) else json.dumps(value).encode()
        return subprocess.run(
            argv, input=raw, capture_output=True, cwd=self.root, env=self.environment(agent), timeout=timeout, check=False
        )

    def hook(self, value, agent="claude"):
        return self.run_hook(hook_command("PreToolUse"), value, agent)

    def decision(self, result, denied):
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(result.stderr, b"")
        if not denied:
            self.assertEqual(result.stdout, b"")
            return
        response = json.loads(result.stdout)
        self.assertEqual(set(response), {"hookSpecificOutput"})
        output = response["hookSpecificOutput"]
        self.assertEqual(set(output), {"hookEventName", "permissionDecision", "permissionDecisionReason"})
        self.assertEqual(output["hookEventName"], "PreToolUse")
        self.assertEqual(output["permissionDecision"], "deny")
        reason = output["permissionDecisionReason"]
        if not reason.startswith("Bashka guard: "):
            return  # Policy guard denies carry their own fixes, never the installer entry.
        cause = reason[len("Bashka guard: ") :].split(". ", 1)[0]
        if cause in installer_reasons():
            self.assertIn(shlex.quote(str(AGENT_RUN)), reason)
            self.assertIn("EXECUTES allowed scripts", reason)
            self.assertIn("read-only analysis", reason)
        else:
            # Only installer denies name the entry; anything else must not read as "go download".
            self.assertNotIn(str(AGENT_RUN), reason)
            self.assertNotIn("EXECUTES allowed scripts", reason)
            self.assertIn("could not confirm this command is safe", reason)

    def commands(self, commands, denied):
        for command in commands:
            with self.subTest(command=command):
                self.decision(self.hook(payload(command)), denied)


def native_key() -> tuple[str, str]:
    system = "darwin" if sys.platform == "darwin" else "linux"
    machine = {"amd64": "x86_64", "arm64": "arm64" if system == "darwin" else "aarch64"}.get(
        platform.machine().lower(), platform.machine().lower()
    )
    return system, machine


class NativeFixture(Fixture):
    """Runs the pinned native Bashka through agent-run; fails (never skips) without a verified binary."""

    def setUp(self):
        super().setUp()
        key = native_key()
        self.assertTrue(
            NATIVE.is_file(),
            f"Bashka 0.12.0 is required at {NATIVE}: run `mise install` in the kura repository",
        )
        self.assertIn(key, NATIVE_SHA256, f"no pinned Bashka hash for {key}")
        digest = hashlib.sha256(NATIVE.read_bytes()).hexdigest()
        self.assertEqual(digest, NATIVE_SHA256[key], f"{NATIVE} is not the verified Bashka 0.12.0 release asset")
        self.binary.parent.mkdir(parents=True, exist_ok=True)
        self.binary.symlink_to(NATIVE)
        self.marker = self.root / "executed"
        self.env["MARKER"] = str(self.marker)

    def verdict(self, script, expected):
        # Check codes assert fixture categories only; execution never depends on them.
        result = subprocess.run(
            [NATIVE, "--check", "--non-interactive", "--config", str(POLICY)],
            input=script.encode(),
            capture_output=True,
            cwd=self.root,
            env=self.environment(),
            timeout=10,
            check=False,
        )
        self.assertEqual(result.returncode, expected, result.stderr)
        self.assertFalse(self.marker.exists())

    def native(self, script, args=(), runner=AGENT_RUN):
        return subprocess.run(
            [sys.executable, "-IS", str(runner), *args],
            input=script.encode(),
            capture_output=True,
            cwd=self.root,
            env=self.environment(),
            timeout=15,
            check=False,
        )


def main():
    unittest.main()


__all__ = [n for n in dir() if not n.startswith("_")]
