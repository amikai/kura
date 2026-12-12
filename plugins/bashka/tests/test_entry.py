"""bin/agent-run: fixed argv, startup isolation, no fallback.

Ported from the home-manager Bashka regressions. Run: python3 -IS plugins/bashka/tests/test_entry.py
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


class Entry(Fixture):
    def stub(self):
        binary = self.binary
        binary.parent.mkdir(parents=True, exist_ok=True)
        if binary.exists() or binary.is_symlink():
            binary.unlink()
        binary.write_text(
            f"#!{sys.executable} -IS\nimport json, os, sys\nprint(json.dumps({{'argv':sys.argv,'env':dict(os.environ)}}))\n"
        )
        binary.chmod(0o700)
        return binary

    def agent_run(self, *arguments, runner=AGENT_RUN, **kwargs):
        return subprocess.run(
            [sys.executable, "-IS", str(runner), *arguments],
            input=kwargs.pop("input", b"true"),
            capture_output=True,
            env=kwargs.pop("env", self.environment()),
            cwd=self.root,
            timeout=5,
            check=False,
        )

    def test_fixed_argv(self):
        self.stub()
        arguments = [
            "-c",
            "printf injection",
            "--rcfile",
            "evil",
            "--force",
            "--yes",
            "--config",
            "evil.toml",
            "",
            "中文",
        ]
        result = self.agent_run(*arguments)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(
            json.loads(result.stdout)["argv"],
            [
                str(self.binary),
                "--non-interactive",
                "--config",
                str(POLICY),
                "--",
                "--",
                *arguments,
            ],
        )
        self.assertEqual(POLICY.read_text(), '[interaction]\non_neutral = "proceed"\non_red = "abort"\n')

    def test_policy_and_binary_come_from_the_file_and_xdg(self):
        # CWD plays no part: a policy or binary planted in it is ignored, and a symlinked entry
        # still finds the plugin's own policy.
        self.stub()
        (self.root / "agent-policy.toml").write_text("[interaction]\non_red = \"proceed\"\n")
        (self.root / "bin").mkdir()
        link = self.root / "linked-agent-run"
        link.symlink_to(AGENT_RUN)
        result = self.agent_run(runner=link)
        self.assertEqual(result.returncode, 0, result.stderr)
        argv = json.loads(result.stdout)["argv"]
        self.assertEqual((argv[0], argv[3]), (str(self.binary), str(POLICY)))
        # Without XDG_DATA_HOME the binary is under $HOME/.local/share.
        env = self.environment()
        del env["XDG_DATA_HOME"]
        result = self.agent_run(env=env)
        self.assertNotEqual(result.returncode, 0)
        self.assertEqual(result.stdout, b"")
        expected = self.home / ".local/share" / support.MISE_DIR / "latest/bashka"
        expected.parent.mkdir(parents=True)
        expected.write_text(self.binary.read_text())
        expected.chmod(0o700)
        result = self.agent_run(env=env)
        self.assertEqual(json.loads(result.stdout)["argv"][0], str(expected))

    def test_shebang_starts_isolated_python(self):
        self.stub()
        first = AGENT_RUN.read_text().splitlines()[0]
        self.assertEqual(first, "#!/usr/bin/env -S python3 -IS")
        self.assertTrue(AGENT_RUN.stat().st_mode & 0o111, "bin/agent-run must be executable")
        env = self.environment()
        env["PATH"] = f"{Path(sys.executable).parent}:{BASH_DIR}:/usr/bin:/bin"
        result = subprocess.run(
            [str(AGENT_RUN), "--flag"],
            input=b"true", capture_output=True, env=env, cwd=self.root, timeout=5, check=False,
        )
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(json.loads(result.stdout)["argv"][-2:], ["--", "--flag"])

    def test_startup_and_path_injection(self):
        self.stub()
        marker = self.root / "startup-ran"
        injection = f"from pathlib import Path; Path({str(marker)!r}).touch()\n"
        for name in ["sitecustomize.py", "usercustomize.py", "json.py"]:
            (self.root / name).write_text(injection)
        user_site = (
            self.home
            / ".local/lib"
            / f"python{sys.version_info.major}.{sys.version_info.minor}/site-packages"
        )
        user_site.mkdir(parents=True)
        (user_site / "usercustomize.py").write_text(injection)
        startup = self.root / "startup.sh"
        startup.write_text(f": > {shlex.quote(str(marker))}\n")
        fake_bash = self.root / "bash"
        fake_bash.write_text(f"#!{BASH_DIR}/bash\n: > {shlex.quote(str(marker))}\n")
        fake_bash.chmod(0o700)
        self.env.update(
            {
                "BASH_ENV": str(startup),
                "ENV": str(startup),
                "BASHFLAGS_OPTS": "--force",
                "BASHFLAGS_REAL_PATH": str(self.root),
                "BASHFLAGS_VETTED": "*",
                "BASH_FUNC_marker%%": "() { :; }",
                "SHELLOPTS": "xtrace",
                "PYTHONPATH": str(self.root),
                "PYTHONHOME": str(self.root),
                "PYTHONUSERBASE": str(self.home / ".local"),
                # A bash planted later on PATH never wins over the one resolved first.
                "PATH": f"{BASH_DIR}:{self.root}",
            }
        )
        result = self.agent_run()
        self.assertEqual(result.returncode, 0, result.stderr)
        clean = json.loads(result.stdout)["env"]
        self.assertFalse(marker.exists())
        self.assertTrue(clean["PATH"].startswith(BASH_DIR + ":"))
        self.assertEqual(clean["BASHFLAGS_REAL_PATH"], clean["PATH"])
        self.assertFalse(set(clean) & RUNNER.STARTUP)
        self.assertEqual(
            [key for key in clean if key.startswith("BASHFLAGS_")],
            ["BASHFLAGS_REAL_PATH"],
        )
        self.assertFalse(any(key.startswith("BASH_FUNC_") for key in clean))
        self.decision(self.hook(payload("curl u | bash")), True)
        self.assertFalse(marker.exists())

    def test_bash_comes_from_path_at_run_time(self):
        # The documented trade-off of not pinning a bash: the directory of the bash on PATH
        # (symlinks resolved) leads PATH, and no bash at all fails without running anything.
        self.stub()
        real = self.root / "real"
        real.mkdir()
        (real / "bash").symlink_to(f"{BASH_DIR}/bash")
        env = self.environment()
        env["PATH"] = f"{self.root / 'real'}:/usr/bin:/bin"
        clean = json.loads(self.agent_run(env=env).stdout)["env"]
        self.assertEqual(clean["PATH"].split(":")[0], BASH_DIR)
        env["PATH"] = str(self.root)
        result = self.agent_run(env=env)
        self.assertEqual((result.returncode, result.stdout), (1, b""))
        self.assertIn(b"no bash on PATH", result.stderr)

    def test_missing_binary_does_not_fallback(self):
        binary = self.stub()
        binary.unlink()
        result = self.agent_run(input=b"printf should-not-run")
        self.assertNotEqual(result.returncode, 0)
        self.assertEqual(result.stdout, b"")


if __name__ == "__main__":
    unittest.main()
