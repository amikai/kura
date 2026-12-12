"""pr-token-usage.py 的 hermetic 測試：假 gh、臨時 CLAUDE_CONFIG_DIR 與臨時 git repo，不讀真實 ~/.claude。"""
import json
import os
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

SCRIPT = Path(__file__).resolve().parents[1] / "skills" / "pr-token-usage" / "scripts" / "pr-token-usage.py"
SID = "11111111-2222-3333-4444-555555555555"

# 依參數回傳 PR 資訊：url 取自第三個參數，head 固定為 feature/x、base 固定為 dev
FAKE_GH = """#!/bin/sh
[ "$1 $2 $4 $5" = "pr view --json url,headRefName,baseRefName" ] || { echo "unexpected: $*" >&2; exit 2; }
printf '{"url": "%s", "headRefName": "feature/x", "baseRefName": "dev"}\\n' "$3"
"""


def pr_url(repo):
    return f"https://github.com/charliie-dev/{repo}/pull/1"


def record(model, mid, rid, usage, cwd, branch="feature/x", sid="s1", ts="2026-01-01T00:00:05.000Z"):
    keys = ("input_tokens", "output_tokens", "cache_creation_input_tokens", "cache_read_input_tokens")
    rec = {"sessionId": sid, "requestId": rid, "cwd": str(cwd), "gitBranch": branch, "timestamp": ts,
           "message": {"id": mid, "model": model, "usage": dict(zip(keys, usage))}}
    return json.dumps(rec, separators=(",", ":"))


class PrTokenUsageTest(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        # 假 gh 全 class 共用一份：macOS 對每個新建的可執行檔首次執行都要掃描，逐 test 重建會拖慢整組測試
        tmp = tempfile.TemporaryDirectory()
        cls.addClassCleanup(tmp.cleanup)
        cls.bin_dir = Path(tmp.name).resolve()
        gh = cls.bin_dir / "gh"
        gh.write_text(FAKE_GH)
        gh.chmod(0o755)

    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name).resolve()
        self.projects = self.root / "claude" / "projects"
        self.env = {**os.environ,
                    "PATH": f"{self.bin_dir}{os.pathsep}{os.environ['PATH']}",
                    "CLAUDE_CONFIG_DIR": str(self.root / "claude"),
                    "GIT_CONFIG_GLOBAL": os.devnull, "GIT_CONFIG_NOSYSTEM": "1",
                    "GIT_CEILING_DIRECTORIES": str(self.root)}
        self.env.pop("CLAUDE_CODE_SESSION_ID", None)

    def make_repo(self, rel, repo=None):
        path = self.root / rel
        subprocess.run(["git", "init", "-q", str(path)], check=True, env=self.env)
        subprocess.run(["git", "-C", str(path), "remote", "add", "origin",
                        f"https://github.com/charliie-dev/{repo or path.name}.git"], check=True, env=self.env)
        return path

    def write(self, rel, *lines):
        f = self.projects / rel
        f.parent.mkdir(parents=True, exist_ok=True)
        f.write_text("\n".join(lines) + "\n")

    def run_script(self, repo, **env):
        return subprocess.run([sys.executable, "-I", str(SCRIPT), pr_url(repo)],
                              capture_output=True, text=True, env={**self.env, **env})

    def test_duplicate_response_counted_once_and_per_model_rows(self):
        cwd = self.make_repo("meta")
        a1 = record("model-a", "m1", "r1", (10, 20, 30, 40), cwd)
        self.write("-x-meta/s1.jsonl",
                   a1, a1,
                   record("model-a", "m2", "r2", (1, 2, 3, 4), cwd),
                   record("model-b", "m3", "r3", (100, 200, 300, 400), cwd))
        r = self.run_script("meta")
        self.assertEqual(r.returncode, 0, r.stderr)
        lines = r.stdout.splitlines()
        self.assertIn("| `model-a` | 11 | 22 | 33 | 44 |", lines)
        self.assertIn("| `model-b` | 100 | 200 | 300 | 400 |", lines)
        self.assertIn("| **合計** | 111 | 222 | 333 | 444 |", lines)
        self.assertIn("範圍：branch `feature/x` 的所有 session，含同 session 開 branch 前在 `dev` 上的前置工作（1 個 session，含 subagent）", lines)

    def test_deleted_sibling_worktree_attributed_to_longest_matching_repo(self):
        self.make_repo("meta")
        self.make_repo("meta-web")
        gone = self.root / "meta-web-issue-1"
        self.write("-x-meta-web-issue-1/s1.jsonl", record("model-a", "m1", "r1", (1, 2, 3, 4), gone))

        other = self.run_script("meta")
        self.assertNotEqual(other.returncode, 0)
        self.assertEqual(other.stdout, "")

        web = self.run_script("meta-web")
        self.assertEqual(web.returncode, 0, web.stderr)
        self.assertIn("| `model-a` | 1 | 2 | 3 | 4 |", web.stdout.splitlines())

    def test_deleted_worktree_inside_repo_attributed_to_that_repo(self):
        self.make_repo("meta")
        gone = self.root / "meta" / ".worktree" / "feature-x"
        self.write("-x-meta--worktree-feature-x/s1.jsonl", record("model-a", "m1", "r1", (1, 2, 3, 4), gone))
        r = self.run_script("meta")
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertIn("| `model-a` | 1 | 2 | 3 | 4 |", r.stdout.splitlines())

    def test_checkout_dir_not_named_after_repo_is_counted_by_origin(self):
        cwd = self.make_repo("workspace/backend", repo="meta")
        self.write("-x-workspace-backend/s1.jsonl", record("model-a", "m1", "r1", (1, 2, 3, 4), cwd))
        r = self.run_script("meta")
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertIn("| `model-a` | 1 | 2 | 3 | 4 |", r.stdout.splitlines())

    def test_same_session_prelude_on_base_or_head_before_branch_is_counted(self):
        cwd = self.make_repo("meta")
        t = lambda sec: f"2026-01-01T00:00:{sec:02d}.000Z"
        self.write("-x-meta/s1.jsonl",
                   record("model-a", "m0", "r0", (1000, 0, 0, 0), cwd, "feature/y", ts=t(0)),
                   record("model-a", "m1", "r1", (1, 0, 0, 0), cwd, "dev", ts=t(1)),
                   record("model-a", "m2", "r2", (10, 0, 0, 0), self.root, "HEAD", ts=t(2)),
                   record("model-a", "m3", "r3", (100, 0, 0, 0), cwd, "feature/x", ts=t(3)),
                   record("model-a", "m4", "r4", (2000, 0, 0, 0), cwd, "dev", ts=t(4)))
        self.write("-x-meta/s1/subagents/agent-1.jsonl",
                   record("model-b", "m5", "r5", (0, 7, 0, 0), cwd, "dev", ts=t(1)))
        self.write("-x-meta/s2.jsonl",
                   record("model-a", "m6", "r6", (3000, 0, 0, 0), cwd, "dev", "s2", ts=t(1)))
        r = self.run_script("meta")
        self.assertEqual(r.returncode, 0, r.stderr)
        lines = r.stdout.splitlines()
        self.assertIn("| `model-a` | 111 | 0 | 0 | 0 |", lines)
        self.assertIn("| `model-b` | 0 | 7 | 0 | 0 |", lines)
        self.assertIn("開 branch 前", r.stdout)

    def test_session_fallback_counts_session_file_and_subagents(self):
        cwd = self.root
        self.write(f"-x-meta/{SID}.jsonl", record("model-a", "m1", "r1", (1, 2, 3, 4), cwd, "HEAD", SID))
        self.write(f"-x-meta/{SID}/subagents/agent-1.jsonl",
                   record("model-a", "m2", "r2", (10, 20, 30, 40), cwd, "HEAD", SID))
        self.write("-x-meta/other.jsonl", record("model-a", "m3", "r3", (100, 200, 300, 400), cwd, "HEAD", "other"))
        r = self.run_script("meta", CLAUDE_CODE_SESSION_ID=SID)
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertIn("本次 session", r.stdout)
        self.assertIn("| `model-a` | 11 | 22 | 33 | 44 |", r.stdout.splitlines())

    def test_nothing_found_exits_nonzero_with_empty_stdout(self):
        self.make_repo("meta")
        r = self.run_script("meta")
        self.assertNotEqual(r.returncode, 0)
        self.assertEqual(r.stdout, "")
        self.assertNotEqual(r.stderr, "")


if __name__ == "__main__":
    unittest.main()
