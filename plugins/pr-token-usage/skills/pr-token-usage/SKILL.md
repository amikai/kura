---
name: pr-token-usage
description: 把 PR head branch 的 Claude Code token 用量統計成 PR 留言，先預覽、使用者明確同意後才貼出。使用者說「把 token 用量貼到 PR」「PR token usage」「這個 PR 花了多少 token」時使用。
---

# pr-token-usage

Always respond in Traditional Chinese. 統計規則與範圍見 `scripts/pr-token-usage.py` 開頭的 docstring。

1. **取得 PR URL**：使用者有給就用；沒給就執行 `gh pr view --json url -q .url`。失敗（不在 repo 或該 branch 沒有 PR）→ 請使用者提供 PR URL，不要猜。
2. **產生預覽**：

   ```bash
   body=$(mktemp)
   python3 -I "${CLAUDE_PLUGIN_ROOT}/skills/pr-token-usage/scripts/pr-token-usage.py" "<URL>" > "$body" && echo "$body"
   ```

   非 0 → 把 stderr 原文回報給使用者並結束，不貼。成功時記下印出的路徑（shell 變數不跨 Bash 呼叫保留），以下稱 `<預覽檔>`。
3. **確認**：`cat "<預覽檔>"`，把內容原樣顯示給使用者，問一句是否貼到該 PR。只有使用者明確同意才繼續；否則結束。
4. **貼出**：`gh pr comment "<URL>" --body-file "<預覽檔>"`——貼的就是剛顯示的那個檔，不得重跑腳本。回報留言連結。
