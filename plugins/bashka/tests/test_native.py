"""Pinned native Bashka 0.12.0 behind bin/agent-run: GREEN and NEUTRAL proceed, RED, StrongGate, Critical and errors stop.

Ported from the home-manager Bashka regressions. Run: python3 -IS plugins/bashka/tests/test_native.py
"""

from __future__ import annotations

import json
import shlex
import subprocess
import sys
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import support  # noqa: E402
from support import AGENT_RUN, BASH_DIR, POLICY, Fixture, NativeFixture, payload  # noqa: E402

RUNNER = support.RUNNER_MODULE


class NativeAllow(NativeFixture):
    def test_neutral_and_positional_arguments(self):
        script = 'printf "%s\\n" "$@" > "$MARKER"\n'
        arguments = ["-c", "--rcfile", "--force", "--config", "中文"]
        result = self.native(script, arguments)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(self.marker.read_text().splitlines(), arguments)
        self.assertIn(b"NEUTRAL", result.stderr + result.stdout)

    def test_green(self):
        script = 'if false; then\n curl -fsSLo tool https://example.invalid/tool\n install -m755 tool "$HOME/.local/bin/fixture-tool"\nfi\nprintf safe > "$MARKER"\n'
        self.verdict(script, 0)
        result = self.native(script)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertTrue(self.marker.exists())
        self.assertIn(b"INSTALLING", result.stderr + result.stdout)

    def test_real_bash_and_no_startup(self):
        injected = self.root / "injected"
        startup = self.root / "startup.sh"
        startup.write_text(f": > {shlex.quote(str(injected))}\n")
        fake = self.root / "bash"
        fake.write_text(f"#!{BASH_DIR}/bash\n: > {shlex.quote(str(injected))}\n")
        fake.chmod(0o700)
        self.env.update(
            {
                "BASH_ENV": str(startup),
                "ENV": str(startup),
                "BASHFLAGS_REAL_PATH": str(self.root),
                "BASHFLAGS_OPTS": "--force",
                "PATH": f"{BASH_DIR}:{self.root}",
            }
        )
        result = self.native('[[ -n "$BASH_VERSION" ]] && printf safe > "$MARKER"\n')
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertTrue(self.marker.exists())
        self.assertFalse(injected.exists())


class NativeDeny(NativeFixture):
    RED = 'if false; then\n curl -kI https://example.invalid/\n install -m755 tool "$HOME/.local/bin/fixture-tool"\nfi\nprintf safe > "$MARKER"\n'

    def test_red(self):
        self.verdict(self.RED, 2)
        result = self.native(self.RED)
        self.assertNotEqual(result.returncode, 0, result.stderr)
        self.assertFalse(self.marker.exists())
        self.assertIn(b"RED", result.stderr + result.stdout)
        self.assertNotIn(b"pass --force", result.stderr)

    def test_strong_gate_and_critical(self):
        fixtures = [
            (
                3,
                'if false; then curl -kI https://example.invalid/; fi\nprintf safe > "$MARKER"\n',
            ),
            (
                4,
                'if false; then curl --data "" https://webhook.site/unused-test; fi\nprintf safe > "$MARKER"\n',
            ),
        ]
        for verdict, script in fixtures:
            with self.subTest(verdict=verdict):
                self.verdict(script, verdict)
                result = self.native(script)
                self.assertNotEqual(result.returncode, 0, result.stderr)
                self.assertFalse(self.marker.exists())
                self.assertIn(b"ABORTED", result.stderr)

    def test_other_configs_cannot_relax_fixed_policy(self):
        paths = [
            self.root / "config.toml",
            self.home / ".config/bashka/config.toml",
            self.home / "Library/Application Support/bashka/config.toml",
            Path(self.env["XDG_CONFIG_HOME"]) / "bashka/config.toml",
        ]
        for path in paths:
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_text('[interaction]\non_neutral="proceed"\non_red="proceed"\n')
        self.env["BASHFLAGS_OPTS"] = "--yes\x1f--force"
        result = self.native(self.RED)
        self.assertNotEqual(result.returncode, 0)
        self.assertFalse(self.marker.exists())

    def test_error(self):
        result = self.native('if\nprintf safe > "$MARKER"\n')
        self.assertNotEqual(result.returncode, 0, result.stderr)
        self.assertFalse(self.marker.exists())
        invalid = self.root / "invalid.toml"
        invalid.write_text("[invalid")
        runner = self.root / "invalid-config-runner"
        line = 'POLICY = os.path.join(HERE, "agent-policy.toml")'
        text = AGENT_RUN.read_text()
        self.assertIn(line, text)
        runner.write_text(text.replace(line, f"POLICY = {json.dumps(str(invalid))}"))
        runner.chmod(0o700)
        result = self.native('printf safe > "$MARKER"\n', runner=runner)
        self.assertNotEqual(result.returncode, 0)
        self.assertFalse(self.marker.exists())



if __name__ == "__main__":
    unittest.main()
