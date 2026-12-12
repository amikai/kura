"""Fixtures for hooks/read_image_shrink.py, run by `mise run test`.

The hook is advisory: a large image read through the Read tool is swapped for a 1568px JPEG copy (macOS
`sips`); everything else, and every failure, passes with no output. The shrinking cases are skipped
when sips is absent; the pass-through cases always run. Cases go through hooks/_kura_run.py as
hooks.json starts them, as Claude Code and as Grok (camelCase payload).
"""

from __future__ import annotations

import json
import os
import shutil
import struct
import subprocess
import sys
import tempfile
import unittest
import zlib
from pathlib import Path

sys.dont_write_bytecode = True

HOOKS = Path(__file__).resolve().parents[1] / "hooks"
RUNNER = HOOKS / "_kura_run.py"
CORE = "read_image_shrink.py"
AGENT_ENV = ("KURA_AGENT", "GROK_PLUGIN_ROOT", "PLUGIN_ROOT", "READ_IMAGE_SHRINK_SIPS")
SIPS = shutil.which("/usr/bin/sips") or shutil.which("sips")


def png(path: Path, width: int, height: int) -> None:
    """Grayscale PNG of random bytes (incompressible), so the file size is about width * height."""
    raw = b"".join(b"\x00" + os.urandom(width) for _ in range(height))

    def chunk(kind: bytes, data: bytes) -> bytes:
        body = kind + data
        return struct.pack(">I", len(data)) + body + struct.pack(">I", zlib.crc32(body))

    path.write_bytes(
        b"\x89PNG\r\n\x1a\n"
        + chunk(b"IHDR", struct.pack(">IIBBBBB", width, height, 8, 0, 0, 0, 0))
        + chunk(b"IDAT", zlib.compress(raw, 1))
        + chunk(b"IEND", b"")
    )


class ReadImageShrinkTest(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.tmp = Path(tmp.name)
        self.state = self.tmp / "state"
        self.cache = self.tmp / "cache"
        self.env = {k: v for k, v in os.environ.items() if k not in AGENT_ENV}
        self.env.update(
            {
                "HOME": str(self.tmp / "home"),
                "TMPDIR": str(self.tmp),
                "READ_IMAGE_SHRINK_STATE": str(self.state),
                "READ_IMAGE_SHRINK_CACHE": str(self.cache),
            }
        )
        self.big = self.tmp / "big.png"
        png(self.big, 2000, 300)  # about 600 KB, long edge 2000

    def run_payload(self, payload: dict, agent_env: dict | None = None):
        r = subprocess.run(
            [sys.executable, "-IS", str(RUNNER), "--gate", "advisory", CORE],
            input=json.dumps(payload),
            capture_output=True,
            text=True,
            env={**self.env, **(agent_env or {})},
            timeout=60,
            check=False,
        )
        self.assertEqual(r.returncode, 0, r.stderr)
        return json.loads(r.stdout)["hookSpecificOutput"] if r.stdout.strip() else None

    def read(self, path, agent_env: dict | None = None):
        payload = {"hook_event_name": "PreToolUse", "tool_name": "Read", "tool_input": {"file_path": str(path)}}
        return self.run_payload(payload, agent_env)

    def long_edge(self, path: str) -> int:
        out = subprocess.run([SIPS, "-g", "pixelWidth", "-g", "pixelHeight", path], capture_output=True, text=True, check=True).stdout
        return max(int(v) for v in __import__("re").findall(r": (\d+)", out))

    @unittest.skipUnless(SIPS, "sips not available")
    def test_known_bad_large_image_is_shrunk(self):
        out = self.read(self.big)
        self.assertEqual(out["hookEventName"], "PreToolUse")
        target = out["updatedInput"]["file_path"]
        self.assertTrue(target.startswith(str(self.cache.resolve())) or target.startswith(str(self.cache)), target)
        self.assertTrue(target.endswith(".jpg"))
        self.assertEqual(self.long_edge(target), 1568)
        self.assertIn("2000x300", out["additionalContext"])
        self.assertTrue(self.big.exists())
        again = self.read(self.big)  # cache hit: same copy
        self.assertEqual(again["updatedInput"]["file_path"], target)

    @unittest.skipUnless(SIPS, "sips not available")
    def test_grok_payload_through_runner_shrinks(self):
        payload = {"hook_event_name": "PreToolUse", "sessionId": "g1", "toolName": "read_file", "toolInput": {"path": str(self.big)}}
        out = self.run_payload(payload, {"GROK_PLUGIN_ROOT": "/x"})
        self.assertTrue(out["updatedInput"]["file_path"].endswith(".jpg"))

    @unittest.skipUnless(SIPS, "sips not available")
    def test_boundary_long_edge_at_limit_passes(self):
        exact = self.tmp / "exact.png"
        png(exact, 1568, 200)  # about 300 KB, long edge exactly 1568
        self.assertIsNone(self.read(exact))

    def test_known_good_pass_through_cases(self):
        small = self.tmp / "small.png"
        png(small, 100, 100)
        text = self.tmp / "notes.txt"
        text.write_text("x" * 400_000)
        for path in (small, text, self.tmp / "missing.png", self.tmp):
            self.assertIsNone(self.read(path), path)
        for payload in (
            {"tool_name": "Bash", "tool_input": {"command": "ls"}},
            {"tool_name": "Read", "tool_input": {}},
            {"tool_name": "Read", "tool_input": {"file_path": 3}},
            {"tool_name": "Read"},
            {},
        ):
            self.assertIsNone(self.run_payload(payload), payload)

    def test_boundary_unreadable_stdin_passes(self):
        r = subprocess.run(
            [sys.executable, "-IS", str(RUNNER), "--gate", "advisory", CORE], input="nope", capture_output=True, text=True, env=self.env, check=False
        )
        self.assertEqual((r.returncode, r.stdout), (0, ""))

    def test_boundary_image_inside_cache_passes(self):
        self.cache.mkdir()
        inside = self.cache / "big.png"
        shutil.copy(self.big, inside)
        self.assertIsNone(self.read(inside))

    def test_no_sips_passes_without_output(self):
        self.assertIsNone(self.read(self.big, {"READ_IMAGE_SHRINK_SIPS": str(self.tmp / "no-such-sips")}))
        self.assertFalse(self.cache.exists())

    def test_grok_payload_without_sips_passes(self):
        payload = {"hook_event_name": "PreToolUse", "sessionId": "g1", "toolName": "read_file", "toolInput": {"path": str(self.big)}}
        self.assertIsNone(self.run_payload(payload, {"GROK_PLUGIN_ROOT": "/x", "READ_IMAGE_SHRINK_SIPS": str(self.tmp / "no-such-sips")}))

    @unittest.skipUnless(SIPS, "sips not available")
    def test_lifecycle_sentinel_disables(self):
        self.assertIsNotNone(self.read(self.big))
        self.state.mkdir()
        (self.state / "disabled").write_text("")
        self.assertIsNone(self.read(self.big))
        (self.state / "disabled").unlink()
        self.assertIsNotNone(self.read(self.big))

    def test_lifecycle_sentinel_disables_without_sips_too(self):
        self.state.mkdir()
        (self.state / "disabled").write_text("")
        self.assertIsNone(self.read(self.big))


if __name__ == "__main__":
    unittest.main()
