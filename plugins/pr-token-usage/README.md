# pr-token-usage

把某個 PR 的 head branch 在本機的 Claude Code token 用量,預覽後由你決定要不要貼成 PR 留言。

## 安裝

    claude plugin marketplace add charliie-dev/kura
    claude plugin install pr-token-usage@kura

## 需求

- `gh` 已登入(`gh auth status`),且對該 PR 有留言權限
- `python3`、`git`

## 用法

對 Claude 說「把 token 用量貼到 PR」或「PR token usage」,或執行 `/pr-token-usage:pr-token-usage [PR URL]`;可附 PR URL,沒附就用目前 branch 的 PR。

1. 預覽:skill 執行統計腳本,把 markdown 原樣顯示給你
2. 確認:你明確同意才繼續,否則結束,不會留言
3. 貼出:用同一份預覽檔留言,不重跑統計,貼出內容與預覽完全相同

## 情境

| 情境 | 怎麼用 | 統計範圍 |
|---|---|---|
| 開完 PR,在同一個 session 想貼用量 | 不附 URL,自動取目前 branch 的 PR | 該 branch 的所有 session |
| 在 `dev` 上討論/審查設計後才開 branch | 同上,不需額外操作 | 自動含同 session 開 branch 前在 base 上的前置工作(含 subagent) |
| 要貼的 PR 不是目前 branch(例如在別的目錄或 repo) | 附上 PR URL | 依 URL 的 repo 與 head branch |
| 只想看用量、不想留言 | 照常叫用,在確認時回答「不要」 | 預覽即結果,不寫入 GitHub |
| 用 worktree 開發,worktree 已刪除 | 照常叫用 | 由現存祖先 repo 或並排 repo 名稱推回,一律以 origin 確認 |
| Reviewer 想貼自己 review 該 PR 的用量 | 在 checkout 該 branch 工作過的機器上,附 PR URL 叫用 | 只含留言者本機紀錄,與作者的留言分開 |
| 從 workspace 根目錄啟動 session(紀錄的 branch 是 `HEAD`),找不到 branch 紀錄 | 照常叫用 | 退回計算本次整個 session,範圍文字會註明「可能含其他工作」,看過再決定貼不貼 |
| 不透過 Claude,直接看數字 | `python3 -I skills/pr-token-usage/scripts/pr-token-usage.py <PR URL>` | 只印 markdown,不貼 |

限制:只讀留言者本機的 `~/.claude`(或 `$CLAUDE_CONFIG_DIR`)紀錄,多人協作的 PR 各自貼各自的;不同機器上的用量不會合併;origin 指向 fork 的 checkout 不會計入 upstream PR。

統計規則(去重、branch 歸屬、前置工作、找不到紀錄時的 session 範圍)見 `skills/pr-token-usage/scripts/pr-token-usage.py` 開頭的 docstring。

## 測試

    python3 -IS plugins/pr-token-usage/tests/test_pr_token_usage.py -v

測試使用假 `gh` 與臨時目錄,不讀真實 `~/.claude`。
