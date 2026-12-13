# copilot-tools

GitHub Copilot 周邊工具的 Claude Code plugin。目前內含：

- 一個 skill：`review-loop`（PR Copilot review 循環工作流程）
- 背景 script：`watch-review.sh`（自動 review 監看）與 `close-round.sh`（push/reply/resolve/sweep/CI gate 收輪）；subagent 角色（`review-analyst` / `review-challenger` / `loop-summarizer`）分工執行驗證留言、對抗驗證、收尾總結；修正本身由 main session 在 Step 4 自己做
- 一個 slash command：`/copilot-tools:review-loop` 用來觸發 / 續跑該 skill

未來其他 Copilot 相關工具（例如 inline-suggestion triage、commit-message audit）也會放在這個 plugin 下，沿用 `/copilot-tools:<name>` 命名。

## 安裝

```bash
claude plugin marketplace add charliie-dev/kura
claude plugin install copilot-tools@kura
```

## 使用

```text
/copilot-tools:review-loop                          # 用當前 branch 上的開啟 PR
/copilot-tools:review-loop #123                     # 指定 PR 編號
/copilot-tools:review-loop owner/repo#123           # 指定 repo + PR
/copilot-tools:review-loop https://github.com/.../pull/123
```

也可以直接用自然語言觸發（skill description 已涵蓋常見講法）：

- 「跑一輪 copilot review」
- 「繼續觀察下一輪 copilot review」
- 「幫我盯著 PR #123 的 copilot review」

## Loop 概要

```
watch-review.sh (observe automatic review)
   │ new reviews
   ▼
review-analyst (verify every comment)
   │
   ├─ any defer ──► PAUSE: user decides
   │
   ├─ accept / refine
   │      │
   │      ▼
   │  main session: fix + commit（依語意分批，不 push）
   │      │
   │      ▼
   │  review-challenger (hunt regressions in the fix)
   │      │
   │      ├─ REFUTED (1st)            ──► main session 自己重做
   │      ├─ REFUTED (2nd, same item) ──► PAUSE: user decides
   │      │
   │      └─ all rows proceed┐
   │                         │
   └─ push-back ─────────────┤ (no commit, no challenge)
                              │
                              ▼
                    close-round.sh (push → reply → resolve → sweep → CI gate)
                              │
                              ├─ CI_FAILING simple  ──► main session 自己修（再走 challenger / close）
                              ├─ CI_FAILING complex ──► PAUSE: user decides
                              │
                              └─ ROUND_CLOSED
                                     │
                                     ▼
                            termination gate met?
                                     │
                            ┌────────┴────────┐
                            │                 │
                           no                yes
                            │                 │
                            ▼                 ▼
                      observe next      loop-summarizer → user
                         round
```

完整步驟、verification 規範、thread resolve 清掃 SOP 見 `skills/review-loop/SKILL.md`。

## subagent 角色

| 角色                | model  | 一句話工作                                                                                                   |
| ------------------- | ------ | ------------------------------------------------------------------------------------------------------------ |
| `review-analyst`    | sonnet | 對每則 Copilot / GHAS 留言做驗證後才放行                                                                     |
| `review-challenger` | opus   | 對抗驗證尚未 push 的 commit，找回歸與過時文件；每輪都派，沒有例外                                            |
| `loop-summarizer`   | sonnet | loop 結束時整理給使用者看的報告                                                                              |

## 執行模式

Main session 負責路由、在 Step 4 親自做修正與 commit、並在需要使用者判斷時暫停；驗證留言、對抗驗證由上述角色分工完成，push/reply/resolve 由 `close-round.sh` 完成。main session 自行判斷即可執行的例外均明載於 SKILL.md，這裡只畫界線、不重列清單。唯讀的重新驗證與 packet 組裝屬於此類，例如 terminal 決策前重新驗證 subagent 回報的事實（rule 7）、以及 Step 6 close 之後的 guard poll；`external-fix` verdict 的 `external_action` 也屬此類，由 main session 在 Step 3 親自執行（例如以 `gh pr edit` 修 PR 描述）並自行回填 `external_ref`，動到的是 repo 以外的狀態。真正需要記住的是 recorder/challenger 界線與 checkout 復原界線。Recorder/challenger 界線：Step 4 的修正雖然由 main session 自己做，但動手前一定要先跑 `fix-preflight.sh`，事後一定要用對應的 recorder 記錄 —— 有對應 comment 的走 `record-commits.sh`，沒有對應 comment 的（版本 bump、rule 5 Agreed 分支產生的 commit、`extra_commits` 的 rework）走 `record-extra-commit.sh`，後者存在是因為前者對空 `comment_ids` 是 hard fail —— 而且每一個 commit 都要送 challenger，不能自己判斷某個 commit 看起來夠安全就跳過。Checkout 復原界線：`fix-preflight.sh` 失敗時，只有在 loop 尚未產生任何 commit 的情況下才可以自行復原 checkout —— 而「尚未產生」要同時看兩個地方：state file（`ledger[].commits`、`push_stack`、`extra_commits`）**與** `git rev-list <session_head>..HEAD`，因為 commit 先落地、後被記錄，`git commit` 與 recorder 之間 crash 會留下一個 state file 從未聽過的 commit。兩者其一不為空即禁止 rebase/reset，一律 PAUSE 交使用者處理。此外，rule 5 的能力邊界請求（pause point 9）若使用者同意（Agreed），main session 可親自執行該動作或交給已持有該能力的角色，此時也可能修改工作樹，但前提是使用者已在該 pause point 明確同意，而非 main session 自行判斷。Loop 狀態存在 repo-local 的 state file，路徑由 `git rev-parse --git-path copilot-review-loop-<pr>.json` 解析而得（一般 checkout 下即 `<repo>/.git/copilot-review-loop-<pr>.json`；在 linked worktree 下則落在主 repo 的 `.git/worktrees/<name>/` 底下），可跨 session 續跑。

`watch-review.sh` 的等待窗口取自單一 GitHub organization 3,321 次 Copilot 自動 review 的實測 run（median 3m02s、p95 6m23s、p99 8m54s），各窗口秒數見該腳本標頭，並以 current-head Actions run 訊號確認自動 review 已出現。

## 相容性

### 執行期必要的外部指令

`review-loop` 的腳本需要以下四個指令，缺任何一個都會在該輪執行到一半才失敗，不是安裝時就擋下來：

| 指令      | 用途                                                                       | 備註                                                                                                             |
| --------- | -------------------------------------------------------------------------- | ---------------------------------------------------------------------------------------------------------------- |
| `gh`      | 全部 GitHub API 讀寫（ruleset、review、thread、CI、issue）                  | **2.87.0 以上**，且只支援 github.com（GHES 不行）；需已 `gh auth login`；帳號／組織要有 Copilot code review 可用 |
| `git`     | checkout 檢查與 push                                                       |                                                                                                                  |
| `jq`      | state file 與所有 JSON payload                                             |                                                                                                                  |
| `python3` | review 資料處理與 intrinsic history 驗證                | Python 3.6+；stdlib-only；不需要 third-party packages                                                            |

Review loop 只觀察由 GitHub ruleset 自動啟動的 Copilot review。目標分支必須有生效的 `copilot_code_review` 規則且 `review_on_push=true`；skill entry 會讀 effective branch rules，缺少、無權讀取或 push 後看不到 current-head run/review 都會明確暫停，不會改用手動 reviewer request。

這張表列的是「要自己安裝的東西」，不是腳本用到的每一支外部指令。`sed`、`awk`、`grep`、`sort`、`comm`、`tr`、`wc`、`head`、`tail`、`mktemp`、`date` 這些 POSIX 文字工具也都有用到，但任何跑得動這個 plugin 的系統上都已經有了，所以不列進必要條件；腳本刻意只用可攜的用法，不依賴 GNU 專屬旗標（沒有 `sed -i`、`grep -P`、`sort -V`、`date -d`、`readlink -f`），在 macOS 的 BSD 版本上與 Linux 行為一致 —— `init-round.sh` 避開 date 運算、`reply-resolve.sh` 用位置式 mktemp template 而非 `-t`，兩處都在原始碼註解寫明了理由。

`python3` 的相容性契約涵蓋 bounded review-comment processing 與 intrinsic ancestry/range validation。這些路徑都維持 Python 3.6+、stdlib-only，且不需要 third-party packages；缺少 Python 時會在需要它的檢查上明確失敗，不把未完成的讀取或驗證當成乾淨結果。

在 Claude Code sandbox 內，`close-round.sh` 會呼叫 `gh` 並執行 `git push`，必須在 sandbox 外執行：把 `bash <plugin 路徑>/skills/review-loop/scripts/close-round.sh *` 與不含 `bash` 的同一路徑加進 `sandbox.excludedCommands`。`excludedCommands` 只比對最外層指令，所以由 `close-round.sh` 呼叫的 `push-round.sh` 不會另外被比對。

需要 Claude Code 支援 plugin agent 的 `model` / `effort` / `tools` / `disallowedTools` frontmatter。這裡兩種工具宣告都要列出，因為兩種都有角色在用：`loop-summarizer` 用 `tools:` allowlist，`review-analyst`、`review-challenger` 用 `disallowedTools:` denylist（為什麼分成兩種，見這一節談 frontmatter 失效模式的那段）。只支援其中一種的 Claude Code 會讓另一半角色的限制靜靜失效。舊版 Claude Code 會退化成同一套流程在 main session 內 inline 執行。

這些 frontmatter 是必要條件，不是充分條件：harness 不一定套用角色宣告的工具限制，宣告 `tools:` allowlist 的角色仍可能呼叫 `Skill` 與 `Agent`；dispatch 若同時傳 `name:`，該 agent 定義完全不會被載入。量測紀錄在 `skills/review-loop/references/incidents.md`。SKILL.md 開頭的 `<SUBAGENT-STOP>` 與每個 `agents/*.md` 內的禁止句，是不依賴 harness 是否套用 frontmatter 的另外兩道防線；彼此互不取代。但 `name:` dispatch 那個失效模式會一併帶走寫在 `agents/*.md` 裡的一切，禁止句本身也包含在內；在那個模式下仍然生效的是 `<SUBAGENT-STOP>`（隨 SKILL.md 一起被讀到）。`loop-summarizer` 用 `tools:` allowlist，不用 `disallowedTools:`：`disallowedTools:` 的語意是「除了列出的工具以外全部允許」，會授予比 allowlist 更多的權限，包含 `ToolSearch`、`SendMessage`，以及使用者 session 裡的任何 MCP 工具；marketplace plugin 無法在 denylist 列出使用者裝了哪些 MCP 工具，所以這個宣告形式對 marketplace plugin 不成立。這個決策以 SKILL.md operating rule 5 為準；角色自己的操作清單則保留在各自的 agents/*.md，README 不重述安全判斷。

**不支援 PR head 落在 contributor fork 的情況，這是刻意設計，不是待補的限制。** 這個 loop 會自動把 Step 4 產生的 commit push 上去；一個維護者的 checkout 本來就不該對別人的 fork 做自動寫入，這是明確的信任邊界。`push-round.sh` 的 push 前檢查會在 PR head 不在 `<owner>/<repo>` 本身時直接回報 `PUSH_FAILED` 並停下，不會嘗試找 fork 的可寫 remote 並推送。要處理 fork PR 的 Copilot review，需要手動介入（例如維護者先把分支拉到自己 repo 下的分支再跑這個 loop），不在本 skill 的自動化範圍內。

## 暫停 / 結束條件

Skill 會在以下情況暫停或結束，不自行下決定：

**暫停**：完整清單見 SKILL.md「Pause points (the only returns to the user)」一節，這裡不重列，
避免清單隨來源增修而過時（先前的版本就曾漏列半數以上）。例如：analyst 判定 defer、CI failure
屬於 complex、使用者要求 pause（pause point 6，決定後從 state file 續跑）、角色回報需要越過
自身能力邊界。

**結束**：

- Copilot 回應 0 個新 thread，且 termination gate 通過（自然結束）
- termination gate 的保險觸發：round 數到達 round cap（`TERMINATE_ROUND_CAP`），或連續數輪
  沒有進展（`TERMINATE_NO_PROGRESS`）；上限值以 `scripts/terminate-gate.sh` 為準
- 使用者要求 stop / merge：屬於直接跳過 termination gate 的 early exit

以上結束路徑都走同一套收尾：派工 `loop-summarizer` 產出報告後刪除 state file

結束時會輸出一份 round-summary，欄位以 `agents/loop-summarizer.md` 的輸出契約為準。

## Testing

`review-loop` skill 底下 `skills/review-loop/scripts/` 收了 loop 各角色實際呼叫的可執行腳本（例如
`push-round.sh`、`ci-gate.sh`、`sweep-threads.sh`、`thread-map.sh`），取代原本寫在 agent `.md` 裡、
無法單元測試的內嵌 bash/jq 區塊。同一層的 `lib.sh` 是例外：它不可執行、也沒有任何角色呼叫它，而是被
其他腳本 `source` 的共用輸入驗證述詞（state file 形狀、payload 欄位型別）——這類規則一旦各支自己寫一份，
就會各自漂移成「一支寫入端會動、另一支卻拒收」的同一個 state file。`scripts/tests/*.bats` 是
[bats-core](https://github.com/bats-core/bats-core) 測試，只在開發這個 plugin 時需要，一般安裝／
使用這個 plugin 的人不需要裝 bats。多數是上述腳本的單元測試；`line-xref-contract.bats` 與
`role-boundary-contract.bats` 則是 contract test，不跑腳本，而是釘住 `SKILL.md` 與 `agents/*.md`
的文字契約——交叉引用的形狀、角色邊界的多重防線。
`dead-negation-contract.bats`（連同 `scripts/tests/lib/no_dead_mid_test_negation.py`）也是同一類：
釘住的是這個測試套件自己的寫法。issue #110 的形狀是「`!`-negate 的斷言若不是該 test 的最後一行就是
死的」——八個 `! grep` 曾經全部通過、什麼也沒斷言。但「是不是最後一行」這個判斷試了五版都沒收斂
（詳見 issue #157 與那支 script 自己的檔頭），所以這道閘不再判斷位置：從檔案第一行 `@test` 起，
**任何**裸的 `!` 都會被報出來（掃描不在區塊的收尾大括號停下，理由見該 script 的 `offenders`），寫法只有三種——`test_helper.bash` 的 `refute` helper、`if …; then …; false; fi`，
或在該行(或上一行)標註 `# dead-negation-ok: <理由>`，標註沒寫理由不算數。

開發時執行：

```bash
brew install bats-core parallel   # 首次安裝，或用發行版對應套件管理員
bats --jobs 8 copilot-tools/skills/review-loop/scripts/tests/
```

`--jobs` 要有 GNU `parallel`；依序執行(拿掉 `--jobs`)結果相同，只是比較慢。測試彼此不共享狀態，
signal 測試會在子程序裡把 SIGINT 還原成預設值，所以平行執行也能送得進去。

測試用 `PATH`/`GH_BIN`/`GIT_BIN` 假造 `gh` / `git`，固定回傳 fixture JSON，不打真實網路。改動任一
`scripts/*.sh`、`SKILL.md` 或 `agents/*.md` 後都應該重跑這組測試（後兩者由 contract test 覆蓋），
並視需要用 `shellcheck` 過一遍。

### Loop 的 routing 決策怎麼測——replay `SKILL.md` 寫下的規則

`scripts/tests/` 下多數 `.bats` 測的是個別腳本，另有一組 `*-contract.bats` 釘散文與程式碼的一致
性，以及 `replay.bats` 本身；數量以目錄為準，這裡不複述。Replay 補上 orchestrator routing 的可執行
模型，例如 Step 1 的 resume 判斷、Step 3 的 verdict 分派、Step 4 雙重 `REFUTED` 是否暫停，以及
Step 6 的 termination gate。已有 production script 的決策以 source pin 對齊；未納入 replay 的
production-owned decisions 則直接由其 script tests 覆蓋。

**`archive-state.sh <repo_path> <state_file>`** 把一份 state file 複製一份到
`$(git -C <repo_path> rev-parse --path-format=absolute --git-path copilot-review-loop-archive)`；
明確指定的 checkout 決定 archive 歸屬，caller 的 cwd 不影響結果。該路徑不會被 commit，檔名為
`pr<PR>-round<N>-<utc-ts>.json`，`<PR>`/`<N>` 讀自 state file 自己的 `pr`/`round` 欄位。
Archive 只保留完成回合的稽核記錄；`init-round.sh` 不讀 archive。
Loop 結束時，orchestrator 只有在 archive 成功後才刪除 live state；archive 失敗時保留 live state，避免
遺失這份冪等性記錄。刪除不是 summarizer 的工作：該角色是唯讀的。`SKILL.md` 的 termination
handoff 以 **Archive the state file, then delete it.** 固定這個順序。

**Replay harness**（`scripts/tests/replay/`）拿一筆 trace 回放過 `replay/router.py`，斷言
`SKILL.md` 目前寫下的規則會產生哪個路由決策。一筆 trace 不是錄下來的 state file，是手寫重建的：
`{id, source, decision, input, expected}`，其中 `input` 是某一個 router 函式自己的參數形狀，直接餵給
它，回傳值再跟 `expected` 逐鍵比對。`scripts/tests/replay/` 底下沒有任何一行程式讀 archive 目錄——
`archive-state.sh` 保存的是「將來要有真實紀錄可比對」的材料，目前的 trace 全部是手寫的。`router.py` 是
replay harness 的中央決策表；有些決策另以 source pin 對齊 production script，未納入 replay 的
production-owned decisions 則由各自的 script tests 覆蓋。`replay/traces/*.json` 多數重建自
`references/incidents.md`、`SKILL.md` 裡記錄的 dogfood 失敗（PR #75
round 5-6 的
`session_head` 過期、PR #97 的角色被 `name:` 參數整個取代）、`scripts/tests/fixtures` 既有的 CI
fixture，以及 `SKILL.md` 自己給的真實 commit chain（`a94305d` `REFUTED` → `54f19f6`
`CONFIRMED`）。雙重 `REFUTED` 暫停那筆 trace 是唯一的例外——它只重建自 `SKILL.md` 寫下的規則本身
（Step 4 pause point 3 的 outstanding-`REFUTED` 計數規則），repo 裡沒有任何一筆記錄證明真的有某一
row 撞過雙重 `REFUTED`；早先版本把 PR #107 反覆出現同一形狀假陳述的四個 commit 當佐證引用過，但
那是誇大了它的出處——PR #107 的紀錄是四個各自獨立的 fix commit，從來不是同一 row 的 challenger
history，所以不能證明這條規則。`scripts/tests/replay.bats`——放在 `scripts/tests/`
最外層而不是 `replay/` 底下——是入口，把每個 trace 各自跑成一個 `@test`，這樣 `bats
copilot-tools/skills/review-loop/scripts/tests/`（預設不遞迴子目錄）就能照樣蒐集到它，不必額外加
`-r`。

錄一筆新 trace：先在 `router.py` 挑一個既有的 `DECISIONS` 項目，或照著同一檔案裡其他函式的頭部註解
新增一個（註明對應 `SKILL.md` 哪一節規則）；再照 `replay/run_trace.py` 檔頭的欄位表寫一個
`replay/traces/<name>.json`（`id`/`source`/`decision`/`input`/`expected`）。順序本身就是重點：
`expected` **先手寫**，依據是這筆 trace 自己 `source` 欄位指到的那條規則或事故，在跑任何東西之前寫
完。寫完才跑 `python3 scripts/tests/replay/run_trace.py scripts/tests/replay/traces/<name>.json`
驗證。不一致時它會把兩邊都印出來，那是一個要回答的問題——router 錯了，還是你對規則的讀法錯了——不是把
`actual` 貼上去蓋掉 `expected` 的指示。舊版寫法要人先用空的 `expected` 跑一次再把結果貼回來，那讓受測
程式當了自己的答案：router 寫錯時，錯的輸出被抄進 `expected`，測試立刻變綠，這筆 trace 從此為那個 bug
背書。最後在 `replay.bats` 加一行對應的 `@test`（那支檔案裡比對 trace 檔名與 `run_trace` 呼叫名單的
那個測試會在漏加時失敗）。單獨跑這組：

```bash
bats copilot-tools/skills/review-loop/scripts/tests/replay.bats
```

`router.py` 是手刻重建 `SKILL.md` 規則的結果，`SKILL.md` 改了文字，router 不會自動知道——issue #96
記錄過同一種漂移（「沒有東西把 `SKILL.md` 對 `record-challenger.sh` 的描述釘住，已經漂過兩次」）。
`router-skill-pin-contract.bats`（連同 `scripts/tests/lib/skill_pin_check.py`）把 `router.py` 每一條
規則對應到 `SKILL.md` 裡讀出它的那段文字，用起訖行的**文字**（不是行號——`no_positional_line_refs.py`
存在的理由就是禁止行號式引用，這個釘子本身也不能違反）當錨點，記一份那段文字當時的 sha256。改動任一
段被釘住的文字、或整段標題被砍掉找不到錨點，這個 contract test 都會紅，訊息會指名哪一條 router 規則
要重新核對；只補一個新 hash 而不重讀規則是錯的修法，訊息本身就這樣講。

## 與其他 plugin 的關係

| Plugin           | 用途                                 | copilot-tools 如何用 |
| ---------------- | ------------------------------------ | -------------------- |
| `pr-token-usage` | 把 PR 的 Claude Code token 用量貼成留言 | 無關                 |

## License

[MIT](../../LICENSE)
