"""Offline shape check of every plugin's eval suite (plugins/*/evals), for `claude plugin eval`.

`claude plugin eval` has no load-only mode, so a typo in a case costs a paid run before it shows.
This checks what the docs (code.claude.com/docs/en/plugin-evals, "Eval suite reference") define:
prompt.md frontmatter keys, one grader at least, grader types and their options, and that every
regex compiles. Python's re stands in for the JavaScript engine; the patterns used here are in
their common subset.
"""

from __future__ import annotations

import re
import sys
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "tools"))
import build  # noqa: E402

PROMPT_KEYS = {
    "schema_version", "name", "description", "tags", "plugins", "runs", "expected_outcome", "model",
    "max_turns", "timeout_seconds", "allowed_tools", "disallowed_tools", "append_system_prompt", "env",
}
COMMON = {"type", "weight", "arm"}
GRADER_OPTIONS = {
    "regex": {"pattern", "flags", "match", "target"},
    "tool_used": {"tool", "input_match", "min", "max"},
    "tool_order": {"before", "after"},
    "file_exists": {"path", "exists"},
    "llm": {"criteria", "focus"},
    "baseline": {"baseline_file", "criteria"},
}
FREE = {"regex", "tool_used", "tool_order", "file_exists"}


def cases() -> list[Path]:
    return sorted(p.parent for p in ROOT.glob("plugins/*/evals/**/prompt.md") if "results" not in p.parts)


def frontmatter(path: Path) -> tuple[dict, str]:
    """Flat `key: value` frontmatter, as the cases here use; lists stay as their text."""
    text = path.read_text(encoding="utf-8")
    if not text.startswith("---\n") or "\n---" not in text[4:]:
        raise AssertionError(f"{path.relative_to(ROOT)}: no frontmatter")
    head, body = text[4:].split("\n---", 1)
    fields = {}
    for line in head.splitlines():
        if not line.strip():
            continue
        key, sep, value = line.partition(":")
        if not sep or not re.fullmatch(r"[A-Za-z_][\w-]*", key):
            raise AssertionError(f"{path.relative_to(ROOT)}: unreadable frontmatter line {line!r}")
        fields[key] = value.strip().strip("'").strip('"') if not value.strip().startswith("'") else value.strip()[1:-1]
    return fields, body


class EvalSuites(unittest.TestCase):
    def test_there_are_cases(self):
        self.assertGreaterEqual(len(cases()), 12)

    def test_prompt_frontmatter_uses_documented_keys_only(self):
        for case in cases():
            with self.subTest(case=str(case.relative_to(ROOT))):
                fields, body = frontmatter(case / "prompt.md")
                self.assertLessEqual(set(fields), PROMPT_KEYS, "an unknown key fails the case")
                self.assertTrue(body.strip(), "the body is the prompt")
                if "max_turns" in fields:
                    self.assertTrue(1 <= int(fields["max_turns"]) <= 200)

    def test_graders_are_well_formed_and_free(self):
        for case in cases():
            graders = sorted((case / "graders").glob("*.md"))
            with self.subTest(case=str(case.relative_to(ROOT))):
                self.assertTrue(graders, "a case without a grader fails to load")
            for grader in graders:
                with self.subTest(grader=str(grader.relative_to(ROOT))):
                    fields, _ = frontmatter(grader)
                    kind = fields.get("type")
                    self.assertIn(kind, GRADER_OPTIONS)
                    self.assertLessEqual(set(fields), COMMON | GRADER_OPTIONS[kind])
                    # Local runs are paid per agent run; keep judges out until a case needs one.
                    self.assertIn(kind, FREE, "llm/baseline graders call a judge model")
                    if fields.get("arm"):
                        self.assertIn(fields["arm"], {"with-only", "both"})
                    for key in ("pattern", "input_match"):
                        if key in fields:
                            re.compile(fields[key], re.I if "i" in fields.get("flags", "") else 0)
                    if kind == "tool_used" and fields.get("max") == "0":
                        self.assertEqual(fields.get("min"), "0")
                        self.assertEqual(fields.get("arm"), "both", "a must-not-fire check has to score in both arms")

    def test_skill_graders_name_a_skill_of_their_own_plugin(self):
        for case in cases():
            plugin = case.relative_to(ROOT).parts[1]
            skills = set(build.load_plugin(ROOT / "plugins" / plugin)["_skills"])
            for grader in (case / "graders").glob("*.md"):
                fields, _ = frontmatter(grader)
                if fields.get("type") == "tool_used" and fields.get("tool") == "Skill":
                    with self.subTest(grader=str(grader.relative_to(ROOT))):
                        named = re.search(r"\)\?([\w-]+)\"", fields["input_match"])
                        self.assertIsNotNone(named)
                        self.assertIn(named.group(1), skills)

    def test_skill_matcher_accepts_bare_and_namespaced_names(self):
        for case in cases():
            for grader in (case / "graders").glob("*.md"):
                fields, _ = frontmatter(grader)
                if fields.get("tool") != "Skill":
                    continue
                name = re.search(r"\)\?([\w-]+)\"", fields["input_match"]).group(1)
                pattern = re.compile(fields["input_match"])
                with self.subTest(grader=str(grader.relative_to(ROOT))):
                    self.assertTrue(pattern.search(f'{{"skill": "{name}"}}'))
                    self.assertTrue(pattern.search(f'{{"skill":"plugin-x:{name}"}}'))
                    self.assertFalse(pattern.search(f'{{"skill": "{name}-other"}}'))


if __name__ == "__main__":
    unittest.main()
