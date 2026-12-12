# Adapted from GGGODLIN/gggodlin-cc-harness hooks/skill-description-gate.sh (MIT, see LICENSE-gggodlin-cc-harness).
"""PostToolUse Write|Edit|MultiEdit hook：SKILL.md description 品質閘（exit 2 把回饋送回 agent）。

硬性閘：description 缺失或 <40 字元，永不豁免。
軟性建議：缺觸發場景（Use when…）、缺反向排除（Do not use for…）、>600 字元；
  body 前 15 行的 `<!-- desc-audit-suppress: <field>[,<field>] — <理由> -->` 可豁免（理由 ≥10 字元）。
提示型：只看路徑為 */skills/*/SKILL.md 且檔案存在的寫入；讀不到 payload 就放行。
原本是 bash + awk + jq；改寫成 Python，由 _kura_run.py 在同一個 process 執行（mise shim 的 jq 每次啟動約 100 ms）。
Disable: touch ~/.local/state/agent-hooks/skill-description-gate.disabled
"""

from __future__ import annotations

import json
import os
import re
import sys

FENCE = re.compile(r"^---\s*$")
KEY_LINE = re.compile(r"[A-Za-z_][A-Za-z0-9_]*:\s*")
DESC_LINE = re.compile(r"description:\s*")
BLOCK_SCALAR = re.compile(r"[|>][-+]?\s*")
MARKER = re.compile(r"<!--\s*desc-audit-suppress:[^>]*-->")
MARKER_FIELDS = re.compile(r"desc-audit-suppress:\s*[a-z_,]+")
WHEN_TO_USE = re.compile(r"use (this|when)|use this skill|when (the )?user|用於|當[^，。]*時|觸發|trigger", re.I)
WHEN_NOT_TO_USE = re.compile(
    r"do not use|don'?t use|not for|skip (when|if)|use .* instead|不要用|不適用|避免|除非|except when|rather than", re.I
)


def raw_description(lines: list[str]) -> str:
    """Frontmatter `description:` value, block scalars folded onto one line (awk port)."""
    fm = 0
    cap = 0
    acc = ""
    for line in lines:
        if FENCE.match(line):
            fm += 1
            if fm == 2:
                break
            continue
        if fm != 1:
            continue
        if cap == 1:
            if KEY_LINE.match(line):
                cap = 0
            else:
                acc += " " + line.lstrip()
                continue
        m = DESC_LINE.match(line)
        if cap == 0 and m:
            v = line[m.end() :]
            if v == "" or BLOCK_SCALAR.fullmatch(v):
                cap = 1
                acc = ""
            else:
                acc = v
    return acc


def clean(desc: str) -> str:
    desc = desc.strip()
    if len(desc) >= 2 and desc[0] == '"' and desc[-1] == '"':
        desc = desc[1:-1]
    if len(desc) >= 2 and desc[0] == "'" and desc[-1] == "'":
        desc = desc[1:-1]
    return desc


def body_head(lines: list[str]) -> list[str]:
    """First 15 body lines (after the closing `---`); further `---` lines are skipped, not counted."""
    fm = 0
    body = False
    out: list[str] = []
    for line in lines:
        if FENCE.match(line):
            fm += 1
            if fm == 2:
                body = True
            continue
        if body:
            if len(out) >= 15:
                break
            out.append(line)
    return out


def main() -> int:
    home = os.environ.get("HOME", "")
    if home and os.path.exists(os.path.join(home, ".local/state/agent-hooks/skill-description-gate.disabled")):
        return 0
    try:
        payload = json.load(sys.stdin)
    except ValueError:
        return 0
    tool_input = payload.get("tool_input") if isinstance(payload, dict) else None
    fp = tool_input.get("file_path") if isinstance(tool_input, dict) else None
    if not isinstance(fp, str) or not fp:
        return 0
    if not fp.endswith("/SKILL.md") or "/skills/" not in fp or not os.path.isfile(fp):
        return 0
    try:
        with open(fp, encoding="utf-8", errors="replace") as f:
            lines = f.read().split("\n")
    except OSError:
        return 0

    desc = clean(raw_description(lines))
    length = len(desc)

    if not desc or length < 40:
        sys.stderr.write(
            f"SKILL.md description 未過硬性閘 ({fp})：description 缺失或過短 ({length} chars)。"
            "skill 靠 description 語意比對觸發，這長度保證觸發不了。"
            "寫法：Use when <具體場景> + 使用者真會打的關鍵詞 + 反向排除 (Do not use for…)。請補後重存。\n"
        )
        return 2

    # 只豁免軟性建議，硬性閘（缺失 / <40 chars）永不豁免。
    # 理由段 <10 字元視為格式合規但意圖不合規 → 不豁免、另行提示。
    sup_fields = ""
    bad_marker = False
    marker = None
    for line in body_head(lines):
        m = MARKER.search(line)
        if m:
            marker = m.group(0)
            break
    if marker:
        fm_ = MARKER_FIELDS.search(marker)
        if fm_:
            sup_fields = re.sub(r".*:\s*", "", fm_.group(0), count=1)
        reason = re.sub(r".*desc-audit-suppress:\s*[a-z_,]+\s*", "", marker, count=1)
        reason = re.sub(r"\s*-->\s*$", "", reason)
        reason = re.sub(r"^[—-]\s*", "", reason)
        if len(reason) < 10:
            sup_fields = ""
            bad_marker = True

    def suppressed(field: str) -> bool:
        wrapped = f",{sup_fields},"
        return ",all," in wrapped or f",{field}," in wrapped

    warn = ""
    if not suppressed("when_to_use") and not WHEN_TO_USE.search(desc):
        warn += "\n- 缺具體觸發場景語式 (Use when… / 用於…)：抽象能力名詞堆疊語意比對不到"
    if not suppressed("when_not_to_use") and not WHEN_NOT_TO_USE.search(desc):
        warn += "\n- 缺反向排除 (Do not use for… / 不要用在…)：最高槓桿，補了顯著降誤觸發、提升該觸發時命中"
    if length > 600 and not suppressed("length"):
        warn += f"\n- description >600 chars ({length})：疑灌水或多意圖，精簡或拆 skill"
    if bad_marker:
        warn += "\n- desc-audit-suppress marker 缺理由（理由需 ≥10 字元說明為何刻意留白）：本次不豁免"

    if warn:
        sys.stderr.write(f"SKILL.md description 軟性建議 ({fp})，請改進或明說此 case 為何不需要、勿靜默略過：{warn}\n")
        return 2
    return 0


if __name__ == "__main__":
    sys.exit(main())
