# Adapted from GGGODLIN/gggodlin-cc-harness hooks/cd-cwd-persistence-nudge.sh (MIT, see LICENSE-gggodlin-cc-harness).
"""PreToolUse Bash hook：Bash tool cwd 跨 call 持久化提示。

偵測：相對 cd（`cd subdir`、不含絕對路徑 / subshell）→ 注入提醒。
設計：取代 CLAUDE.md cwd 規矩（事件級觸發、不增 always-on context tax）。
提示型：字串比對只認常見入口，認不出來就放行（不提醒）。不評估、不執行 command，也不展開 ~user。
原本是 bash + jq；改寫成 Python，由 _kura_run.py 在同一個 process 執行（mise shim 的 jq 每次啟動約 100 ms）。
Disable: touch ~/.local/state/agent-hooks/cd-cwd-nudge.disabled
"""

from __future__ import annotations

import json
import os
import re
import sys

MSG = (
    "[cd-cwd-nudge] 偵測到相對 cd：Bash cwd 會跨呼叫持久化，後續 git/相對路徑指令易出錯；"
    "請改用 (cd subdir && cmd)、顯式 cd $REPO_ROOT 或 --project 旗標。"
)
SPACE = " \t\n\r\f\v"


def is_home_root_cd(rest: str) -> bool:
    """只認完整根目錄形狀。~unresolved user 不推論，仍走相對 cd 提醒。"""
    if rest == "" or rest[0] in ";&|":
        return True
    return rest[0] in " \t"


def cd_target_is_absolute(target: str) -> bool:
    quote = ""
    if target.startswith('"'):
        quote = '"'
    elif target.startswith("'"):
        quote = "'"
    if quote:
        inner = target[1:]
        if quote not in inner:
            return False
        target = inner.split(quote, 1)[0]
    else:
        target = re.split(r"[\s;&|]", target, maxsplit=1)[0]

    if target.startswith("/"):
        return True
    # 引號內的 tilde 不展開；single quote 也讓 HOME 成為字面相對路徑。
    if not quote and (target == "~" or target.startswith("~/")):
        return True
    if quote != "'" and (
        target in ("$HOME", "${HOME}") or target.startswith(("$HOME/", "${HOME}/"))
    ):
        return True
    return False


def main() -> int:
    home = os.environ.get("HOME", "")
    if home and os.path.isfile(os.path.join(home, ".local/state/agent-hooks/cd-cwd-nudge.disabled")):
        return 0
    try:
        payload = json.load(sys.stdin)
    except ValueError:
        return 0
    tool_input = payload.get("tool_input") if isinstance(payload, dict) else None
    cmd = tool_input.get("command") if isinstance(tool_input, dict) else None
    if not isinstance(cmd, str):
        return 0

    # Fast path: 沒命中的全部放行、不延遲一般 Bash call
    if cmd.startswith("("):  # subshell 已用 `(cd ... && ...)`、不提示
        return 0
    if cmd.startswith("cd /"):  # 絕對路徑 cd
        return 0
    if not cmd.startswith("cd "):  # 其他命令、不提示
        return 0

    rest = cmd[3:].lstrip(SPACE)
    if is_home_root_cd(rest) or cd_target_is_absolute(rest):
        return 0

    print(json.dumps({"hookSpecificOutput": {"hookEventName": "PreToolUse", "additionalContext": MSG}}, ensure_ascii=False))
    return 0


if __name__ == "__main__":
    sys.exit(main())
