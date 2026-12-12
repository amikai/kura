"""git discards are snapshotted, forced worktree removal is denied (hooks/pre_tool_use.py).
"""

from __future__ import annotations

import json
import os
import subprocess
import sys
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import agent_guard_fixture as fx  # noqa: E402
from agent_guard_fixture import Fixture, hook_argv, setUpModule, tearDownModule  # noqa: E402,F401

class Git(Fixture):
    def git(self, repo, *args, check=True):
        return subprocess.run(
            [fx.GIT, "-C", str(repo), *args],
            capture_output=True,
            text=True,
            env={
                **self.env,
                "GIT_CONFIG_GLOBAL": "/dev/null",
                "GIT_CONFIG_NOSYSTEM": "1",
            },
            check=check,
        )

    def repo(self):
        repo = self.root / "repo"
        repo.mkdir()
        self.git(repo, "init", "-q")
        self.git(repo, "config", "user.email", "t@example.invalid")
        self.git(repo, "config", "user.name", "t")
        self.git(repo, "config", "commit.gpgsign", "false")
        (repo / "a.txt").write_text("one\n")
        (repo / "sub").mkdir()
        (repo / "sub/b.txt").write_text("b\n")
        self.git(repo, "add", ".")
        self.git(repo, "commit", "-q", "-m", "init")
        return repo

    def snapshots(self, repo):
        listed = self.git(
            repo,
            "for-each-ref",
            "--format=%(refname) %(objectname)",
            "refs/agent-safety",
        )
        return [line.split() for line in listed.stdout.splitlines()]

    def test_forced_worktree_removal_is_denied(self):
        self.check(
            [
                ("git worktree remove --force .worktree/x", "deny"),
                ("git -C repo worktree remove -f .worktree/x", "deny"),
                ("git worktree remove .worktree/x", None),
                ("git worktree remove --force x && npx y", "deny"),
            ]
        )

    def test_untracked_cleanup_and_unknown_repository_ask(self):
        self.check(
            [
                ("git clean -fd", "ask"),
                ("git clean -n", None),
                ('git -C "$w" checkout -- package.json', "ask"),
                ('cd "$w" && git reset --hard', "ask"),
            ]
        )

    def test_dirty_discard_is_snapshotted_then_allowed(self):
        repo = self.repo()
        (repo / "a.txt").write_text("two\n")
        self.assertIsNone(self.decision("git checkout -- a.txt", cwd=repo))
        snapshots = self.snapshots(repo)
        self.assertEqual(len(snapshots), 1)
        saved = self.git(repo, "show", f"{snapshots[0][1]}:a.txt").stdout
        self.assertEqual(saved, "two\n")
        log = (self.root / "state/agent-guard/snapshots.log").read_text()
        self.assertIn("before git checkout", log)

    def test_racily_clean_edit_is_still_snapshotted(self):
        # A same-size edit whose stat matches the index entry is caught only through git's
        # racy-entry check (entry mtime not older than the index file). The private index copy
        # must keep the index's mtime, or git trusts the stale stat and stash create sees no
        # change. Seen on a Linux runner: commit and edit in one second, copy in the next.
        repo = self.repo()
        self.git(repo, "config", "core.trustctime", "false")
        tracked, past = repo / "a.txt", 1_600_000_000_000_000_000
        os.utime(tracked, ns=(past, past))
        self.git(repo, "add", "a.txt")
        tracked.write_text("two\n")
        os.utime(tracked, ns=(past, past))
        os.utime(repo / ".git/index", ns=(past, past))
        self.assertIsNone(self.decision("git checkout -- a.txt", cwd=repo))
        snapshots = self.snapshots(repo)
        self.assertEqual(len(snapshots), 1)
        saved = self.git(repo, "show", f"{snapshots[0][1]}:a.txt").stdout
        self.assertEqual(saved, "two\n")

    def test_clean_tree_needs_no_snapshot(self):
        repo = self.repo()
        self.assertIsNone(self.decision("git reset --hard", cwd=repo))
        self.assertEqual(self.snapshots(repo), [])

    def test_directory_changes_and_dash_c_locate_the_repository(self):
        repo = self.repo()
        (repo / "sub/b.txt").write_text("changed\n")
        self.assertIsNone(self.decision(f"cd {repo}/sub && git restore b.txt"))
        (repo / "a.txt").write_text("three\n")
        self.assertIsNone(self.decision(f"git -C {repo} reset --hard"))
        self.assertEqual(len(self.snapshots(repo)), 2)
        self.assertIsNone(self.decision("git restore --staged a.txt", cwd=repo))
        self.assertEqual(len(self.snapshots(repo)), 2)

    def test_dropped_stashes_are_kept(self):
        repo = self.repo()
        for text in ("x\n", "y\n"):
            (repo / "a.txt").write_text(text)
            self.git(repo, "stash", "-q")
        self.assertIsNone(self.decision("git stash clear", cwd=repo))
        self.assertEqual(len(self.snapshots(repo)), 2)

    def test_outside_a_repository_asks(self):
        self.assertEqual(self.decision("git reset --hard", cwd=self.root), "ask")


if __name__ == "__main__":
    unittest.main()
