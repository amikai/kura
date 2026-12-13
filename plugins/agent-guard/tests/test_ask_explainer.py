"""hooks/ask_explainer.py: the Haiku reading appended to agent-guard asks.

claude is a stub (ASK_EXPLAINER_CLAUDE) that records its argv and answers with a fixed reading. Fake
gates are cores run through the kura runner exactly as the wrapper starts pre_tool_use.py; the last
class runs the real hooks.json command end to end. Ported from home-manager
tests/lib/ask_explainer_test.py; its "pass-through loads no parsing modules" case is dropped because
the kura runner itself imports json and re before any core runs.
"""

from __future__ import annotations

import json
import os
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import agent_guard_fixture as fx  # noqa: E402
from agent_guard_fixture import Fixture, setUpModule, tearDownModule  # noqa: E402,F401

RUNNER = fx.PLUGIN / "hooks" / "_kura_run.py"
READING = {
    "does": "列出檔案",
    "touches": "目前目錄",
    "reversible": "唯讀，無需復原",
    "mismatch": "無",
    "risk": "低",
}
FAKE_CLAUDE = r"""#!/usr/bin/env python3
import json, os, sys
with open(os.environ["FAKE_SEEN"], "w") as f:
    json.dump({"argv": sys.argv[1:], "stdin": sys.stdin.read()}, f)
print(json.dumps({"is_error": False, "result": os.environ["FAKE_TEXT"]}))
"""
ASK = {
    "hookSpecificOutput": {
        "hookEventName": "PreToolUse",
        "permissionDecision": "ask",
        "permissionDecisionReason": "[fixture-gate] check this",
    }
}


def stub_env(tmp: Path) -> dict[str, str]:
    fake = tmp / "claude"
    fake.write_text(FAKE_CLAUDE)
    fake.chmod(0o755)
    return {
        "PATH": os.environ.get("PATH", "/usr/bin:/bin"),
        "HOME": str(tmp),
        # The reader runs claude in a temporary directory.
        "TMPDIR": str(tmp),
        "ASK_EXPLAINER_CLAUDE": str(fake),
        "ASK_EXPLAINER_STATE_DIR": str(tmp / "state"),
        "FAKE_SEEN": str(tmp / "seen.json"),
        "FAKE_TEXT": json.dumps(READING, ensure_ascii=False),
        "KURA_PYDEPS_HOME": fx.PYDEPS_HOME,
    }


class Wrapper(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.tmp = Path(os.path.realpath(tmp.name))
        self.env = stub_env(self.tmp)
        self.seen = self.tmp / "seen.json"

    def gate(self, body):
        path = self.tmp / f"gate{len(list(self.tmp.glob('gate*')))}.py"
        path.write_text(f"import sys\nsys.stdin.read()\n{body}\n")
        return str(path)

    def run_wrapper(self, core, payload=None, raw=None, extra_env=None):
        payload = payload or {"tool_name": "Bash", "tool_input": {"command": "ls"}, "cwd": str(self.tmp)}
        return subprocess.run(
            [sys.executable, "-IS", str(RUNNER), "--gate", "security", "ask_explainer.py", "--gate", "security", core],
            input=raw if raw is not None else json.dumps(payload).encode(),
            capture_output=True,
            env={**self.env, **(extra_env or {})},
            timeout=20,
            check=False,
        )

    def test_ask_gets_a_reading_appended(self):
        done = self.run_wrapper(self.gate(f"print({json.dumps(ASK)!r})"))
        self.assertEqual(done.returncode, 0, done.stderr)
        reason = json.loads(done.stdout)["hookSpecificOutput"]["permissionDecisionReason"]
        self.assertTrue(reason.startswith("[fixture-gate] check this\n\n"))
        self.assertIn("【第三方判讀・haiku】風險：低", reason)
        argv = json.loads(self.seen.read_text())["argv"]
        self.assertIn("--system-prompt", argv)
        self.assertIn("--safe-mode", argv)

    def test_non_json_output_passes_through_unchanged(self):
        for body, expected in (
            ("", b""),
            ("print('plain text')", b"plain text\n"),
            ("print('[1, 2]')", b"[1, 2]\n"),
        ):
            with self.subTest(body=body):
                done = self.run_wrapper(self.gate(body))
                self.assertEqual((done.returncode, done.stdout), (0, expected))
        self.assertFalse(self.seen.exists())

    def test_allow_deny_and_exit_codes_pass_through(self):
        deny = {"hookSpecificOutput": {"hookEventName": "PreToolUse", "permissionDecision": "deny", "permissionDecisionReason": "no"}}
        done = self.run_wrapper(self.gate(f"print({json.dumps(deny)!r})"))
        self.assertEqual(json.loads(done.stdout), deny)
        done = self.run_wrapper(self.gate("sys.stderr.write('blocked\\n'); sys.exit(2)"))
        self.assertEqual((done.returncode, done.stderr), (2, b"blocked\n"))
        self.assertFalse(self.seen.exists())

    def test_disabled_switch_passes_the_ask_through_unread(self):
        (self.tmp / "state").mkdir()
        (self.tmp / "state" / "ask-explainer.disabled").touch()
        done = self.run_wrapper(self.gate(f"print({json.dumps(ASK)!r})"))
        self.assertEqual(json.loads(done.stdout), ASK)
        self.assertFalse(self.seen.exists())

    def test_only_claude_code_gets_a_reading(self):
        gate = self.gate(f"print({json.dumps(ASK)!r})")
        # Grok keeps the ask; the reading is skipped.
        grok = self.run_wrapper(gate, extra_env={"GROK_PLUGIN_ROOT": "/x", "CLAUDE_PLUGIN_ROOT": "/x"})
        self.assertEqual(json.loads(grok.stdout)["hookSpecificOutput"]["permissionDecision"], "ask")
        self.assertNotIn("第三方判讀", grok.stdout.decode())
        # Codex: the inner runner turns the ask into a deny before the wrapper sees it.
        codex = self.run_wrapper(gate, extra_env={"PLUGIN_ROOT": "/x", "CLAUDE_PLUGIN_ROOT": "/x"})
        self.assertEqual(json.loads(codex.stdout)["hookSpecificOutput"]["permissionDecision"], "deny")
        self.assertFalse(self.seen.exists())

    def test_non_utf8_stdin_reaches_the_wrapped_core(self):
        core = self.tmp / "echo_core.py"
        core.write_text("import sys\nsys.stdout.write(repr(sys.stdin.buffer.read()))\n")
        done = self.run_wrapper(str(core), raw=b"\xff{")
        self.assertEqual((done.returncode, done.stdout), (0, b"b'\\xff{'"), done.stderr)

    def test_secrets_stay_out_of_the_prompt_and_the_log(self):
        gate = self.gate(f"print({json.dumps({'hookSpecificOutput': {'permissionDecision': 'ask'}})!r})")
        # Fake values, assembled at runtime so secret scanners do not flag this file.
        pw, key, tok, sec, word = ("hunter-" + "two", "k3y-" + "value", "nested-" + "tok", "s3cr3t-" + "pw", "pa55-" + "word")
        basic = "aHVudGVy" + "LXR3bw=="
        alice, bob = "alice" + ":" + word, "bob" + ":" + word
        payloads = (
            {
                "tool_name": "mcp__db__run_query",
                "tool_input": {
                    "query": "select 1",
                    "password": pw,
                    "connection": {"api_key": key, "opts": [{"token": tok}]},
                    "body": json.dumps({"client_secret": sec}),
                },
            },
            {"tool_name": "Bash", "tool_input": {"command": f"mysql --password {sec} -h db"}},
            {"tool_name": "Bash", "tool_input": {"command": f"curl -u {alice} https://x"}},
            {"tool_name": "Bash", "tool_input": {"command": f"curl --user '{bob}' x"}},
            {"tool_name": "Bash", "tool_input": {"command": f'curl -H "Authorization: Basic {basic}" https://x'}},
            {"tool_name": "Bash", "tool_input": {"command": "echo '" + json.dumps({"password": pw}) + "' | api"}},
        )
        for payload in payloads:
            with self.subTest(payload=payload):
                self.seen.unlink(missing_ok=True)
                done = self.run_wrapper(gate, payload={**payload, "cwd": str(self.tmp)})
                self.assertEqual(done.returncode, 0, done.stderr)
                prompt = json.loads(self.seen.read_text())["stdin"]
                log = (self.tmp / "state" / "ask-explainer.log").read_text().splitlines()[-1]
                for secret in (pw, key, tok, sec, word, basic):
                    self.assertNotIn(secret, prompt)
                    self.assertNotIn(secret, log)
                self.assertIn("***", prompt)

    def test_other_auth_schemes_bare_userinfo_and_argv_pairs_are_masked(self):
        gate = self.gate(f"print({json.dumps({'hookSpecificOutput': {'permissionDecision': 'ask'}})!r})")
        # Fake values, assembled at runtime so secret scanners do not flag this file.
        t1, t2, t3, t4, t5, t6, t7 = (
            "tok3n-" + "one",
            "ap1key-" + "two",
            "cust0m-" + "three",
            "us3rinfo-" + "four",
            "argv-" + "five",
            "argv-" + "six",
            "jsonargv-" + "seven",
        )
        payloads = (
            ("Bash", {"command": f'curl -H "Authorization: Token {t1}" https://x'}),
            ("Bash", {"command": f"curl -H 'authorization: ApiKey {t2}' https://x"}),
            ("Bash", {"command": f'http x "Authorization:X-Custom-Scheme {t3}"'}),
            ("Bash", {"command": "echo '" + json.dumps({"Authorization": f"Token {t1}"})}),
            ("Bash", {"command": f"git clone https://{t4}@github.com/o/r"}),
            ("Bash", {"command": f"tool --api-key {t5} run"}),
            ("Bash", {"command": f'echo \'["--token", "{t7}"]\' | api'}),
            ("mcp__x__run", {"argv": ["cli", "--token", t6, "--verbose"]}),
            ("mcp__x__run", {"args": ["--api-key", t5]}),
        )
        for tool, tool_input in payloads:
            with self.subTest(tool_input=tool_input):
                self.seen.unlink(missing_ok=True)
                done = self.run_wrapper(gate, payload={"tool_name": tool, "tool_input": tool_input, "cwd": str(self.tmp)})
                self.assertEqual(done.returncode, 0, done.stderr)
                prompt = json.loads(self.seen.read_text())["stdin"]
                log = (self.tmp / "state" / "ask-explainer.log").read_text().splitlines()[-1]
                for secret in (t1, t2, t3, t4, t5, t6, t7):
                    self.assertNotIn(secret, prompt)
                    self.assertNotIn(secret, log)
                self.assertIn("***", prompt)
        # Innocent argv neighbours and flags are left alone.
        self.seen.unlink(missing_ok=True)
        done = self.run_wrapper(
            gate, payload={"tool_name": "mcp__x__run", "tool_input": {"argv": ["cli", "--verbose", "keep-me"]}, "cwd": str(self.tmp)}
        )
        self.assertEqual(done.returncode, 0, done.stderr)
        self.assertIn("keep-me", json.loads(self.seen.read_text())["stdin"])


class EndToEnd(Fixture):
    """The generated hooks.json command: agent-guard's own ask gets the reading."""

    def test_agent_guard_ask_is_explained(self):
        stub_dir = self.root / "stub"
        stub_dir.mkdir()
        stub = stub_env(stub_dir)
        extra = {k: stub[k] for k in ("ASK_EXPLAINER_CLAUDE", "ASK_EXPLAINER_STATE_DIR", "FAKE_SEEN", "FAKE_TEXT")}
        output = self.hook({"tool_name": "Bash", "cwd": str(self.root), "tool_input": {"command": "npx cowsay hi"}}, extra)
        data = json.loads(output)["hookSpecificOutput"]
        self.assertEqual(data["permissionDecision"], "ask")
        self.assertIn("【第三方判讀・haiku】風險：低", data["permissionDecisionReason"])
        self.assertIn("npx cowsay hi", json.loads(Path(stub["FAKE_SEEN"]).read_text())["stdin"])

    def test_allowed_call_never_reaches_the_model(self):
        stub_dir = self.root / "stub"
        stub_dir.mkdir()
        stub = stub_env(stub_dir)
        extra = {k: stub[k] for k in ("ASK_EXPLAINER_CLAUDE", "ASK_EXPLAINER_STATE_DIR", "FAKE_SEEN", "FAKE_TEXT")}
        self.assertEqual(self.decision("ls -la", extra_env=extra), None)
        self.assertFalse(Path(stub["FAKE_SEEN"]).exists())


if __name__ == "__main__":
    unittest.main(argv=[sys.argv[0], "-v", *sys.argv[1:]])
