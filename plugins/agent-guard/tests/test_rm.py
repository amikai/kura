"""bin/rm: recursive removals go to the Trash, scratch paths are deleted, a failed move deletes nothing.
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

class Rm(Fixture):
    def rm(self, *args):
        return subprocess.run(
            [fx.RM, *map(str, args)],
            capture_output=True,
            text=True,
            env=self.env,
            cwd=self.root,
            timeout=15,
            check=False,
        )

    def trash(self):
        return sorted((self.home / ".Trash").glob("agent-trash-*"))

    def test_recursive_removal_moves_to_trash_with_original_path(self):
        build = self.home / "work/proj/build"
        build.mkdir(parents=True)
        (build / "out.txt").write_text("x")
        result = self.rm("-rf", build)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertFalse(build.exists())
        [batch] = self.trash()
        self.assertEqual((batch / str(build).lstrip("/") / "out.txt").read_text(), "x")

    def test_scratch_and_regenerable_paths_are_deleted(self):
        scratch = self.tmp / "scratch"
        modules = self.home / "work/proj/node_modules"
        venv = self.home / "work/proj/.venv"
        for path in (scratch, modules, venv):
            path.mkdir(parents=True)
        result = self.rm("-rf", scratch, modules, venv)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertFalse(any(p.exists() for p in (scratch, modules, venv)))
        self.assertEqual(self.trash(), [])

    def test_non_recursive_removal_is_real(self):
        target = self.home / "file.txt"
        target.write_text("x")
        self.assertEqual(self.rm(target).returncode, 0)
        self.assertFalse(target.exists())
        self.assertEqual(self.trash(), [])

    def test_refuses_home_and_missing_operands(self):
        result = self.rm("-rf", self.home)
        self.assertNotEqual(result.returncode, 0)
        self.assertTrue(self.home.is_dir())
        self.assertNotEqual(self.rm("-r", self.home / "missing").returncode, 0)
        self.assertEqual(self.rm("-rf", self.home / "missing").returncode, 0)

    def test_failed_move_deletes_nothing(self):
        (self.home / ".Trash").write_text("not a directory")
        build = self.home / "work/build"
        build.mkdir(parents=True)
        result = self.rm("-rf", build)
        self.assertNotEqual(result.returncode, 0)
        self.assertTrue(build.is_dir())
        self.assertIn("Nothing was deleted", result.stderr)


if __name__ == "__main__":
    unittest.main()
