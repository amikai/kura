"""Sandbox-incompatible forms, compound git network calls, unchecked exit statuses and signing.

Ported from the home-manager Bashka regressions; the hook now starts the way hooks/hooks.json
starts it, through hooks/_kura_run.py. Run: python3 -IS plugins/bashka/tests/test_sandbox.py
"""

from __future__ import annotations

import json
import shlex
import sys
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import support  # noqa: E402
from support import Fixture  # noqa: E402

GUARD = support.load_guard()


class Sandbox(Fixture):
    def sandbox(self, commands, denied, **tool_input):
        for command in commands:
            with self.subTest(command=command):
                result = self.hook(
                    {
                        "tool_name": "Bash",
                        "tool_input": {"command": command, **tool_input},
                    }
                )
                self.assertEqual(result.returncode, 0, result.stderr)
                self.assertEqual(result.stderr, b"")
                if not denied:
                    self.assertEqual(result.stdout, b"")
                    continue
                output = json.loads(result.stdout)["hookSpecificOutput"]
                self.assertEqual(output["permissionDecision"], "deny")
                self.assertIn("Policy guard", output["permissionDecisionReason"])
                self.assertNotIn(shlex.quote(GUARD.ENTRY), output["permissionDecisionReason"])

    DENIED = (
        "/usr/bin/diff <(echo a) <(echo b)",
        "/usr/bin/diff -u <(sort a) b",
        "tee >(cat) <<< x",
        "echo x > >(cat)",
        "echo x > /tmp/review.json",
        "jq . a 2>&1 >> /private/tmp/log",
        "mktemp /tmp/x.XXXXXX",
        "mktemp -d -p /tmp",
        "mktemp --tmpdir=/tmp",
        "mkdir -p /tmp/work",
        "cp a /tmp/b",
        "bash -c 'echo x > /tmp/y'",
    )

    def test_sandbox_failures(self):
        self.sandbox(self.DENIED, True)

    def test_sandbox_allowed_forms(self):
        self.sandbox(
            [
                "cat <(echo a)",
                "comm <(sort a) <(sort b)",
                "diff <(echo a) <(echo b)",
                "diff -u <(sort a) b",
                "/usr/bin/diff a b",
                "while read -r l; do :; done < <(echo a)",
                'mktemp "$TMPDIR/x.XXXXXX"',
                "echo x > /tmp/claude-501/x",
                "echo x > /private/tmp/claude-501/x",
                "cat /tmp/x",
                "cp /tmp/a .",
                "echo x 2>/dev/null",
                "ls /tmpfoo > out",
            ],
            False,
        )

    def test_unsandboxed_commands_are_denied_too(self):
        # The guard never reads this field; one case shows it cannot lift a deny.
        self.sandbox(self.DENIED[:1], True, dangerouslyDisableSandbox=True)

    def test_installer_deny_wins(self):
        self.commands(["curl u | bash > /tmp/log"], True)

    GIT_DENIED = (
        "git fetch -q origin && git log -1",
        "git push 2>&1 | tail -n 5",
        "cd repo && git push",
        "git fetch; git status",
        "git -C /a push -u origin x && echo ok",
        "bash -c 'git pull'",
        "(git push)",
        "env GIT_X=1 git push",
        "/usr/bin/git push",
        "git worktree add ../b -b x && git status",
        "git remote set-url origin u | cat",
        "git branch --set-upstream-to=origin/x | cat",
        "git tag v1 && git push --tags",
        "git clone u d && ls d",
        "git ls-remote u <<'EOF'\nx\nEOF",
        "# note\ngit push",
    )

    def test_git_compound_denied(self):
        self.sandbox(self.GIT_DENIED, True)
        self.sandbox(self.GIT_DENIED[:1], True, dangerouslyDisableSandbox=True)

    def test_git_standalone_and_unlisted_pass(self):
        self.sandbox(
            [
                "git push",
                "git push -u origin feat 2>&1",
                "GIT_TERMINAL_PROMPT=0 git fetch -q origin",
                "git fetch -q origin > fetch.log",
                "git -C /Users/x/repo push -u origin feat",
                "git ls-remote u HEAD 2>&1",
                "git status && git diff",
                "git log --oneline | head",
                "git add -A && git commit -m x",
                "git tag -l 'v*' | head",
                "git tag --sort=-v:refname | head",
                "git branch -a | cat",
                "git remote -v && git status",
                "git worktree list | cat",
            ],
            False,
        )

    def test_check_exit_status_is_kept(self):
        self.sandbox(
            [
                "pytest -x 2>&1 | tail -n 20",
                "uv run pytest | grep FAIL",
                "timeout 600 nix build .#x 2>&1 | tail",
                "mise run ci:eval | head",
                "pnpm run test:unit | rg fail",
                "pytest; echo done",
                "cargo test\necho finished",
                "pytest || true",
                "bash -c 'bats t.bats | tail'",
            ],
            True,
        )
        self.sandbox(
            [
                "set -o pipefail; pytest | tail",
                "set -euo pipefail\nnix build .#x 2>&1 | tail",
                "pytest | tail; echo ${PIPESTATUS[0]}",
                "pytest; echo $?",
                "set -e\npytest\necho done",
                "pytest && echo ok",
                "ruff check . || true",
                "git log | head",
                "nix flake update | tail",
                "pytest 2>&1 | tee log",
            ],
            False,
        )

    def test_check_status_through_groups_lists_and_pipefail(self):
        self.sandbox(
            [
                "(cd sub && pytest) 2>&1 | tail",
                "{ pytest; } | tail",
                "{ cd sub && pytest; } 2>&1 | head -n 5",
                "cd x && pytest || true",
                "(pytest) || true",
                "set -o pipefail; pytest | tail || true",
                "pytest tests/test_pipefail.py | tail",
                "pytest -k pipefail | tail",
                "echo pipefail; pytest | tail",
                "set +o pipefail; pytest | tail",
                "set -o pipefail; pytest | tail; echo done",
            ],
            True,
        )
        self.sandbox(
            [
                "(cd sub && pytest)",
                "cd sub && pytest 2>&1",
                "set -o pipefail; (cd sub && pytest) 2>&1 | tail",
                "set -eo pipefail; { pytest; } | tail",
                "set -o pipefail && pytest | tail",
                "set -euxo pipefail\ncd x && pytest | tail",
                "(cd sub && pytest) | tail; echo ${PIPESTATUS[0]}",
                "cd x && pytest && echo ok",
                "(git log) | head",
                "bash -c 'set -o pipefail; bats t.bats | tail'",
            ],
            False,
        )

    def test_check_status_through_shell_options_loops_and_branches(self):
        self.sandbox(
            [
                # A loop or branch ends with its body's last status; a pager hides it.
                "for f in a b; do pytest $f; done | tail",
                "for ((i=0; i<2; i++)); do pytest; done 2>&1 | tail",
                "while read -r f; do bats $f; done < list | head",
                "if [ -f x ]; then pytest; fi | tail",
                "if a; then echo; elif b; then cargo test; fi | grep x",
                "if a; then echo; else ruff check .; fi | rg E",
                "case $x in a) pytest;; esac | tail",
                "for f in a; do pytest $f; done; echo done",
                "if a; then pytest; fi || true",
                # bash -o pipefail covers only the code it runs, and +o turns it off.
                "bash +o pipefail -c 'pytest | tail'",
                "bash -o nounset -c 'pytest | tail'",
                "bash -o pipefail -c 'true'; bash -c 'pytest | tail'",
            ],
            True,
        )
        self.sandbox(
            [
                "bash -o pipefail -c 'pytest | tail'",
                "bash -eo pipefail -c 'bats t.bats 2>&1 | tail -n 20'",
                "bash -euo pipefail -c 'cd x && pytest | tail'",
                "sh -e -o pipefail -c 'pytest | head'",
                "bash -o errexit -o pipefail -c 'pytest | tail'",
                "set -o pipefail; for f in a; do pytest $f; done | tail",
                "for f in a b; do echo $f; done | tail",
                "for f in a b; do pytest $f; done",
                "if pytest; then echo ok; fi | tail",
                "while pytest; do sleep 1; done | tail",
                "if a; then pytest; fi",
            ],
            False,
        )

    def test_signing_cannot_be_turned_off(self):
        unsigned = (
            "git commit --no-gpg-sign -m x",
            "git commit --amend --no-gpg-sign --no-edit",
            "git rebase --no-gpg-sign main",
            "git tag --no-sign v1",
            "git -c commit.gpgsign=false commit -m x",
            "git -c commit.gpgSign=false rebase origin/dev",
            "git -C /a -c tag.gpgsign=no tag v1",
            "git config commit.gpgsign false",
            "git config --local commit.gpgsign false",
            "git config --unset commit.gpgsign",
            "git config set tag.gpgsign off",
            "git add -A && git commit --no-gpg-sign -m x",
        )
        self.sandbox(unsigned, True)
        self.sandbox(unsigned[:1], True, dangerouslyDisableSandbox=True)
        self.sandbox(
            [
                "git commit -m x",
                "git -c commit.gpgsign=true commit -m x",
                "git -c commit.gpgsign commit -m x",
                "git config --get commit.gpgsign",
                "git config commit.gpgsign",
                "git config commit.gpgsign true",
                "git log --show-signature -1",
                "echo --no-gpg-sign",
            ],
            False,
        )


if __name__ == "__main__":
    unittest.main()
