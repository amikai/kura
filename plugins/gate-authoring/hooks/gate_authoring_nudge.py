# Adapted from GGGODLIN/gggodlin-cc-harness hooks/gate-authoring-nudge.sh (MIT, see LICENSE-gggodlin-cc-harness).
"""PostToolUse Write|Edit|MultiEdit hook：編輯 hook／gate 原始碼時注入「先過 gate-authoring checklist」提醒。

路徑：kura 的 plugins/*/hooks/ 與 lib/run.py、home-manager 的
conf.d/{bashka,agent-guard,agent-hooks,git-hooks}/、Claude config dir 的 hooks/ 或任一專案的 .claude/hooks/。
降噪：每個 session 只提醒一次（$TMPDIR marker），session 內已載入 gate-authoring skill 就不提醒。
提示型：讀不到 payload 就放行。原本是 bash + jq；改寫成 Python，由 _kura_run.py 在同一個 process 執行
（mise shim 的 jq 每次啟動約 100 ms）。
Disable: touch ~/.local/state/agent-hooks/gate-authoring-nudge.disabled
"""

from __future__ import annotations

import fnmatch
import json
import os
import re
import sys

NUDGE = (
    "⚠️ [gate-authoring-nudge] 你在改 hook／gate 的原始碼——若本次屬設計或修改 gate、hook 行為，"
    "先載入 gate-authoring skill 過 checklist（threat model、surface 四分表、四件 fixture、繞行場景表）"
    "再繼續；純 typo 或註解修改可忽略本提醒。"
)
PATTERNS = (
    "*/kura/plugins/*/hooks/*",
    "*/kura/lib/run.py",
    "*/home-manager/conf.d/bashka/*",
    "*/home-manager/conf.d/agent-guard/*",
    "*/home-manager/conf.d/agent-hooks/*",
    "*/home-manager/conf.d/git-hooks/*",
    "*/.claude/hooks/*",
)


def watched(path: str) -> bool:
    home = os.environ.get("HOME", "")
    config = os.environ.get("CLAUDE_CONFIG_DIR") or os.path.join(home, ".claude")
    pats = PATTERNS + (os.path.join(config, "hooks", "*"),)
    return any(fnmatch.fnmatchcase(path, p) for p in pats)


def main() -> int:
    home = os.environ.get("HOME", "")
    if home and os.path.exists(os.path.join(home, ".local/state/agent-hooks/gate-authoring-nudge.disabled")):
        return 0
    try:
        payload = json.load(sys.stdin)
    except ValueError:
        return 0
    if not isinstance(payload, dict):
        return 0
    tool_input = payload.get("tool_input")
    path = tool_input.get("file_path") if isinstance(tool_input, dict) else None
    if not isinstance(path, str) or not path or not watched(path):
        return 0

    sid = str(payload.get("session_id") or "nosession")
    if not re.fullmatch(r"[A-Za-z0-9._-]+", sid):
        sid = "nosession"
    mark = os.path.join(os.environ.get("TMPDIR") or "/tmp", f"gate-authoring-nudge-{sid}")
    if os.path.exists(mark):
        return 0
    try:
        with open(mark, "x"):
            pass
    except OSError:
        return 0

    transcript = payload.get("transcript_path")
    if isinstance(transcript, str) and os.path.isfile(transcript):
        try:
            with open(transcript, encoding="utf-8", errors="replace") as f:
                if any('"skill":"gate-authoring"' in line for line in f):
                    return 0
        except OSError:
            pass

    print(json.dumps({"hookSpecificOutput": {"hookEventName": "PostToolUse", "additionalContext": NUDGE}}, ensure_ascii=False))
    return 0


if __name__ == "__main__":
    sys.exit(main())
