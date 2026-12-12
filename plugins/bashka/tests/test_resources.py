"""Parser resource boundaries, cancellation and deadlines.

Ported from the home-manager Bashka regressions; the hook now starts the way hooks/hooks.json
starts it, through hooks/_kura_run.py. Run: python3 -IS plugins/bashka/tests/test_resources.py
"""

from __future__ import annotations

import io
import json
import subprocess
import sys
import time
import unittest
from contextlib import redirect_stdout
from pathlib import Path
from unittest import mock

sys.path.insert(0, str(Path(__file__).resolve().parent))
import support  # noqa: E402
from support import Fixture, payload  # noqa: E402

GUARD = support.load_guard()


class Resources(Fixture):
    @staticmethod
    def classifier(budget=None, parser=None):
        import tree_sitter_bash
        from tree_sitter import Language, Parser

        return GUARD.Classifier(
            parser or Parser(Language(tree_sitter_bash.language())),
            budget or GUARD.Budget(time.monotonic()),
        )

    def test_json_exact_byte_boundary(self):
        raw = json.dumps(payload("true")).encode()
        self.decision(self.hook(raw + b" " * (GUARD.MAX_BYTES - len(raw))), False)
        self.decision(self.hook(raw + b" " * (GUARD.MAX_BYTES + 1 - len(raw))), True)

    def test_source_and_nested_boundaries(self):
        budget = GUARD.Budget(time.monotonic())
        budget.source(b"x" * GUARD.MAX_BYTES, False)
        with self.assertRaises(GUARD.Deny):
            budget.source(b"x", True)
        self.classifier().parse(b"bash -c true;" * 8)
        with self.assertRaises(GUARD.Deny):
            self.classifier().parse(b"bash -c true;" * 9)
        self.decision(self.hook(payload("bash -c '" + "#" * 530_000 + "'")), True)

    def test_node_and_depth_boundaries(self):
        budget = GUARD.Budget(time.monotonic())
        budget.nodes = GUARD.MAX_NODES - 1
        budget.node(GUARD.MAX_DEPTH)
        with self.assertRaises(GUARD.Deny):
            budget.node(0)
        with self.assertRaises(GUARD.Deny):
            GUARD.Budget(time.monotonic()).node(GUARD.MAX_DEPTH + 1)
        self.decision(self.hook(payload("true;" * 13_000)), True)
        self.decision(self.hook(payload("(" * 40 + "true" + ")" * 40)), True)

    def test_parser_uses_read_and_progress_callbacks(self):
        parser = mock.Mock()
        parser.parse.return_value = None
        with self.assertRaises(GUARD.Deny):
            self.classifier(parser=parser).parse("中文".encode())
        args, kwargs = parser.parse.call_args
        self.assertTrue(callable(args[0]))
        self.assertEqual(args[0](0, None), "中文".encode())
        self.assertTrue(callable(kwargs["progress_callback"]))

    def test_native_parser_cancellation(self):
        classifier = self.classifier()
        classifier.budget.progress = lambda _offset, _has_error: True
        with self.assertRaises((GUARD.Deny, ValueError)):
            classifier.parse(b"true;" * 20_000)


class Deadlines(Fixture):
    def test_slow_stdin(self):
        started = time.monotonic()
        with subprocess.Popen(
            support.hook_command("PreToolUse"),
            stdin=subprocess.PIPE,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            cwd=self.root,
            env=self.environment(),
        ) as child:
            child.stdin.write(b"{")
            child.stdin.flush()
            child.wait(timeout=6)
            output, error = child.communicate()
            result = subprocess.CompletedProcess(
                child.args, child.returncode, output, error
            )
        self.decision(result, True)
        self.assertGreater(time.monotonic() - started, 2.5)
        self.assertLess(time.monotonic() - started, 5.5)

    def test_shared_parser_deadline(self):
        # Budget reads PARSER_SECONDS at call time; a short budget keeps the wait small.
        with mock.patch.object(GUARD, "PARSER_SECONDS", 0.2):
            budget = GUARD.Budget(time.monotonic())
            classifier = Resources.classifier(budget)
            classifier.parse(b"true")
            due = budget.work_due
            time.sleep(0.25)
            started = time.monotonic()
            with self.assertRaises(GUARD.Deny):
                classifier.parse(b"true", nested=True)
        self.assertEqual(budget.work_due, due)
        self.assertLess(time.monotonic() - started, 0.5)

    def test_delayed_parser_returns_valid_deny(self):
        import tree_sitter

        real = tree_sitter.Parser

        class SlowParser:
            def __init__(self, language):
                self.parser = real(language)

            def parse(self, source, *, progress_callback):
                time.sleep(0.25)
                return self.parser.parse(source, progress_callback=progress_callback)

        stdin = mock.Mock(buffer=io.BytesIO(json.dumps(payload("true")).encode()))
        output = io.StringIO()
        started = time.monotonic()
        with (
            mock.patch.object(GUARD, "STARTED", started),
            mock.patch.object(GUARD, "PARSER_SECONDS", 0.2),
            mock.patch.object(GUARD.Budget.__init__, "__defaults__", (started,)),
            mock.patch.object(GUARD.sys, "stdin", stdin),
            mock.patch.object(tree_sitter, "Parser", SlowParser),
            redirect_stdout(output),
        ):
            self.assertEqual(GUARD.main(), 0)
        self.assertEqual(
            json.loads(output.getvalue())["hookSpecificOutput"]["permissionDecision"],
            "deny",
        )
        self.assertLess(time.monotonic() - started, 1.5)


if __name__ == "__main__":
    unittest.main()
