"""Fixtures for hooks/skill_description_gate.py, run by `mise run test`.

The hook is advisory: after a SKILL.md write it exits 2 with feedback on a bad description (hard gate:
missing or <40 chars; soft advice: no trigger wording, no exclusion, >600 chars, suppressible by a marker).
Cases run through hooks/_kura_run.py as hooks.json starts them, as Claude Code and as Grok.
"""

from __future__ import annotations

import json
import os
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

sys.dont_write_bytecode = True

HOOKS = Path(__file__).resolve().parents[1] / "hooks"
RUNNER = HOOKS / "_kura_run.py"
CORE = "skill_description_gate.py"
AGENT_ENV = ("KURA_AGENT", "GROK_PLUGIN_ROOT", "PLUGIN_ROOT")

GOOD = "Lint Dockerfiles for security. Use when the user asks to review a Dockerfile. Do not use for compose files."


class SkillDescriptionGateTest(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.tmp = Path(tmp.name)
        self.env = {k: v for k, v in os.environ.items() if k not in AGENT_ENV}
        self.env.update({"HOME": str(self.tmp / "home"), "TMPDIR": str(self.tmp)})

    def skill(self, text: str, rel: str = "skills/demo/SKILL.md") -> str:
        path = self.tmp / rel
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(text, encoding="utf-8")
        return str(path)

    def run_payload(self, payload: dict, agent_env: dict | None = None):
        return subprocess.run(
            [sys.executable, "-IS", str(RUNNER), "--gate", "advisory", CORE],
            input=json.dumps(payload),
            capture_output=True,
            text=True,
            env={**self.env, **(agent_env or {})},
            timeout=10,
            check=False,
        )

    def run_hook(self, path: str):
        return self.run_payload({"hook_event_name": "PostToolUse", "tool_name": "Write", "tool_input": {"file_path": path}})

    def frontmatter(self, desc_lines: str, body: str = "# demo\n") -> str:
        return f"---\nname: demo\n{desc_lines}\n---\n{body}"

    def test_known_good_passes_silently(self):
        r = self.run_hook(self.skill(self.frontmatter(f"description: {GOOD}")))
        self.assertEqual((r.returncode, r.stdout, r.stderr), (0, "", ""))

    def test_known_good_block_scalar_and_quotes(self):
        folded = self.frontmatter("description: >-\n  Lint Dockerfiles for security. Use when the user asks\n  to review one. Do not use for compose.")
        self.assertEqual(self.run_hook(self.skill(folded)).returncode, 0)
        quoted = self.frontmatter(f'description: "{GOOD}"')
        self.assertEqual(self.run_hook(self.skill(quoted)).returncode, 0)

    def test_known_bad_short_or_missing_description_is_hard_gate(self):
        short = self.skill(self.frontmatter("description: too short"))
        r = self.run_hook(short)
        self.assertEqual(r.returncode, 2)
        self.assertIn("未過硬性閘", r.stderr)
        self.assertIn("(9 chars)", r.stderr)
        self.assertIn(short, r.stderr)
        missing = self.run_hook(self.skill("---\nname: demo\n---\n# demo\n", "skills/other/SKILL.md"))
        self.assertEqual(missing.returncode, 2)
        self.assertIn("(0 chars)", missing.stderr)

    def test_known_bad_soft_advice(self):
        r = self.run_hook(self.skill(self.frontmatter("description: Lints Dockerfiles for security problems and hardening issues.")))
        self.assertEqual(r.returncode, 2)
        self.assertIn("軟性建議", r.stderr)
        self.assertIn("缺具體觸發場景語式", r.stderr)
        self.assertIn("缺反向排除", r.stderr)

    def test_boundary_length_40_and_600(self):
        at_39 = self.skill(self.frontmatter("description: " + "x" * 39))
        self.assertIn("未過硬性閘", self.run_hook(at_39).stderr)
        at_40 = self.skill(self.frontmatter("description: " + "x" * 40), "skills/b/SKILL.md")
        r = self.run_hook(at_40)
        self.assertEqual(r.returncode, 2)
        self.assertNotIn("未過硬性閘", r.stderr)
        base = "Use when the user asks. Do not use for others. "
        ok = self.skill(self.frontmatter("description: " + base + "y" * (600 - len(base))), "skills/c/SKILL.md")
        self.assertEqual(self.run_hook(ok).returncode, 0)
        long = self.skill(self.frontmatter("description: " + base + "y" * (601 - len(base))), "skills/d/SKILL.md")
        r = self.run_hook(long)
        self.assertEqual(r.returncode, 2)
        self.assertIn("description >600 chars (601)", r.stderr)

    def test_boundary_suppress_marker(self):
        desc = "description: Lints Dockerfiles for security problems and hardening issues."
        reason = "<!-- desc-audit-suppress: when_to_use,when_not_to_use — internal tool, invoked by name only -->"
        ok = self.skill(self.frontmatter(desc, reason + "\n# demo\n"))
        self.assertEqual(self.run_hook(ok).returncode, 0)
        only_one = self.skill(
            self.frontmatter(desc, "<!-- desc-audit-suppress: when_to_use — invoked by name only, never by intent -->\n"), "skills/e/SKILL.md"
        )
        r = self.run_hook(only_one)
        self.assertEqual(r.returncode, 2)
        self.assertIn("缺反向排除", r.stderr)
        self.assertNotIn("缺具體觸發場景語式", r.stderr)
        no_reason = self.skill(self.frontmatter(desc, "<!-- desc-audit-suppress: all — short -->\n"), "skills/f/SKILL.md")
        r = self.run_hook(no_reason)
        self.assertEqual(r.returncode, 2)
        self.assertIn("marker 缺理由", r.stderr)
        self.assertIn("缺反向排除", r.stderr)
        # The hard gate is never suppressed.
        hard = self.skill(self.frontmatter("description: short", reason + "\n"), "skills/g/SKILL.md")
        self.assertIn("未過硬性閘", self.run_hook(hard).stderr)

    def test_boundary_paths_and_payloads_pass(self):
        bad = self.frontmatter("description: x")
        self.assertEqual(self.run_hook(self.skill(bad, "docs/SKILL.md")).returncode, 0)  # not under skills/
        self.assertEqual(self.run_hook(self.skill(bad, "skills/demo/README.md")).returncode, 0)
        self.assertEqual(self.run_hook(str(self.tmp / "skills/none/SKILL.md")).returncode, 0)  # file absent
        for payload in ({}, {"tool_input": []}, {"tool_input": {"file_path": 3}}):
            self.assertEqual(self.run_payload(payload).returncode, 0)
        r = subprocess.run(
            [sys.executable, "-IS", str(RUNNER), "--gate", "advisory", CORE], input="nope", capture_output=True, text=True, env=self.env, check=False
        )
        self.assertEqual(r.returncode, 0)

    def test_grok_payload_through_runner(self):
        path = self.skill(self.frontmatter("description: short"))
        payload = {"hook_event_name": "PostToolUse", "sessionId": "g1", "toolName": "search_replace", "toolInput": {"path": path}}
        r = self.run_payload(payload, {"GROK_PLUGIN_ROOT": "/x"})
        self.assertEqual(r.returncode, 2)
        self.assertIn("未過硬性閘", r.stderr)

    def test_lifecycle_sentinel_disables(self):
        path = self.skill(self.frontmatter("description: short"))
        self.assertEqual(self.run_hook(path).returncode, 2)
        state = self.tmp / "home/.local/state/agent-hooks"
        state.mkdir(parents=True)
        (state / "skill-description-gate.disabled").write_text("")
        self.assertEqual(self.run_hook(path).returncode, 0)


if __name__ == "__main__":
    unittest.main()
