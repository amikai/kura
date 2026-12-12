#!/usr/bin/env python3
"""把 PR head branch 的 Claude Code token 用量輸出成 PR 留言用的 markdown。

用法：pr-token-usage.py <PR URL>。markdown 印到 stdout；找不到任何紀錄時 stderr 印訊息、
exit 非 0、stdout 為空。只讀本機紀錄與 `gh pr view`，不寫入任何東西。

統計規則：
- 紀錄在 $CLAUDE_CONFIG_DIR（未設則 ~/.claude）下的 projects/。只計 gitBranch 等於 PR head branch、
  且 cwd 的 origin remote 指向該 PR 所屬 repo 的紀錄。
- 上述紀錄所屬的 session，在第一次進入 PR branch 之前停在 PR base branch 或 HEAD 上的紀錄（含 subagent）
  視為前置工作一併計入；進入其他 branch 的紀錄與之後回到 base 的紀錄不計。
- cwd 已不存在（worktree 已刪）時，沿路徑往上找第一個存在的祖先：祖先有 origin 就用它；
  否則依並排 worktree 的目錄名（`<repo 目錄名>-<後綴>`）找對應 repo 的 origin；都沒有就不計。
- branch 找不到任何紀錄且設了 $CLAUDE_CODE_SESSION_ID 時，改計該 session 的全部紀錄（含 subagent）。
- 同一則回應（message.id + requestId）只計一次；依 model 加總 input / output / cache 寫入 / cache 讀取。
"""
import collections, glob, json, os, re, subprocess, sys

PR_RE = re.compile(r"https://github\.com/([\w.-]+)/([\w.-]+)/pull/\d+")
PROJECTS = os.path.join(os.environ.get("CLAUDE_CONFIG_DIR") or os.path.expanduser("~/.claude"), "projects")
FIELDS = ("input_tokens", "output_tokens", "cache_creation_input_tokens", "cache_read_input_tokens")


def origin_url(path):
    r = subprocess.run(["git", "-C", path, "remote", "get-url", "origin"],
                       capture_output=True, text=True, timeout=5)
    return r.stdout


def origin_for(cwd):
    """cwd 所屬 repo 的 origin URL；cwd 已刪除時由祖先目錄或並排 worktree 目錄名推得，推不出回空字串。"""
    a, n = cwd, ""  # a：第一個存在的祖先，n：cwd 在 a 底下的第一層路徑元件
    while a and not os.path.isdir(a):
        a, n = os.path.dirname(a), os.path.basename(a)
    if not a:
        return ""
    url = origin_url(a)
    if url or not n:
        return url
    # shortcut: worktree 目錄名恰好以另一個並排 repo 名加 `-` 開頭、且兩 repo 有同名 branch 時會歸錯, 實際遇到歸錯時再改用更精確的歸屬依據
    d = max((s for s in os.listdir(a) if n.startswith(s + "-") and origin_url(os.path.join(a, s))),
            key=len, default=None)
    return origin_url(os.path.join(a, d)) if d else ""


def remote_matches(cwd, owner, repo, cache={}):
    if cwd not in cache:
        cache[cwd] = re.search(rf"[:/]{re.escape(owner)}/{re.escape(repo)}(\.git)?\s*$", origin_for(cwd)) is not None
    return cache[cwd]


def records(files, needle):
    """files 中含 needle 字串、可解析成 JSON 的紀錄。"""
    for f in files:
        try:
            fh = open(f, errors="ignore")
        except OSError:
            continue
        with fh:
            for line in fh:
                if needle in line:
                    try:
                        yield json.loads(line)
                    except ValueError:
                        pass


def collect(files, keep):
    seen, by_model, sessions = set(), collections.defaultdict(lambda: [0] * 4), set()
    for r in records(files, '"usage"'):
        m = r.get("message")
        if not isinstance(m, dict) or not m.get("usage") or not keep(r):
            continue
        key = (m.get("id"), r.get("requestId"))  # 串流會重複寫同一則回應
        if key in seen:
            continue
        seen.add(key)
        sessions.add(r.get("sessionId"))
        t = by_model[m.get("model", "?")]
        for i, k in enumerate(FIELDS):
            t[i] += m["usage"].get(k) or 0
    return by_model, sessions


def session_files(sid):
    root = f"{glob.escape(PROJECTS)}/*"
    return glob.glob(f"{root}/{glob.escape(sid)}.jsonl") + glob.glob(f"{root}/{glob.escape(sid)}/subagents/*.jsonl")


def usage_for_branch(owner, repo, branch, base):
    on_branch = lambda r: r.get("gitBranch") == branch and remote_matches(r.get("cwd", ""), owner, repo)
    first = {}  # sessionId → 該 session 第一次出現在 PR branch 的時間
    for r in records(glob.glob(f"{glob.escape(PROJECTS)}/*/**/*.jsonl", recursive=True), f'"gitBranch":"{branch}"'):
        if on_branch(r) and r.get("timestamp"):
            sid = r.get("sessionId")
            first[sid] = min(first.get(sid, r["timestamp"]), r["timestamp"])
    # 同 session 進入 PR branch 前、停在 base 或 HEAD 上的紀錄是這個 branch 的前置工作
    prelude = lambda r: r.get("gitBranch") in (base, "HEAD") and r.get("timestamp", "") < first.get(r.get("sessionId"), "")
    files = [f for sid in first for f in session_files(sid)]
    return collect(files, lambda r: on_branch(r) or prelude(r))


def usage_for_session(sid):
    return collect(session_files(sid), lambda r: True)


def render(by_model, sessions, scope):
    rows = sorted(by_model.items(), key=lambda kv: -sum(kv[1]))
    tot = [sum(v[i] for _, v in rows) for i in range(4)]
    fmt = lambda xs: " | ".join(f"{x:,}" for x in xs)
    lines = ["### 🤖 Claude Code token 用量", "", f"範圍：{scope}（{len(sessions)} 個 session，含 subagent）", "",
             "| 模型 | input | output | cache 寫入 | cache 讀取 |", "|---|---:|---:|---:|---:|"]
    lines += [f"| `{model}` | {fmt(v)} |" for model, v in rows]
    if len(rows) > 1:
        lines.append(f"| **合計** | {fmt(tot)} |")
    lines += ["", "<details><summary>欄位說明</summary>", "",
              "- **input**：沒走 cache、全新送入的 token",
              "- **output**：模型產生的內容（回覆、思考、工具呼叫），單價最高",
              "- **cache 寫入**：首次送入並寫進 cache 的內容（新讀的檔案、工具結果）",
              "- **cache 讀取**：每輪重送、直接從 cache 重用的既有對話；對話越長越大，單價最低",
              "- 模型實際讀入的量 = input + cache 寫入 + cache 讀取", "", "</details>",
              "", "<sub>由留言者本機的 Claude Code 紀錄統計，僅含留言者本人的用量。</sub>"]
    return "\n".join(lines)


def build(url):
    pr = json.loads(subprocess.run(["gh", "pr", "view", url, "--json", "url,headRefName,baseRefName"],
                                   stdout=subprocess.PIPE, text=True, timeout=30, check=True).stdout)
    owner, repo = PR_RE.search(pr["url"]).groups()
    branch = pr["headRefName"]
    by_model, sessions = usage_for_branch(owner, repo, branch, pr["baseRefName"])
    scope = f"branch `{branch}` 的所有 session，含同 session 開 branch 前在 `{pr['baseRefName']}` 上的前置工作"
    sid = os.environ.get("CLAUDE_CODE_SESSION_ID")
    if not by_model and sid:
        # 從 workspace 根目錄啟動的 session，gitBranch 記成 HEAD，無法依分支歸屬
        by_model, sessions = usage_for_session(sid)
        scope = f"本次 session（branch `{branch}` 無法從紀錄歸屬，改計整個 session，可能含其他工作）"
    return render(by_model, sessions, scope) if by_model else None


def main():
    if len(sys.argv) != 2:
        sys.exit("用法：pr-token-usage.py <PR URL>")
    body = build(sys.argv[1])
    if not body:
        sys.exit("找不到此 branch 的用量紀錄")
    print(body)


if __name__ == "__main__":
    main()
