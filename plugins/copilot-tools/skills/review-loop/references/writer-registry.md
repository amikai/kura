# Writer registry

For every field in `references/state.schema.json`, this table names the owning script, its write
path, and any other writer. `SKILL.md` points here instead of restating those facts.

`scripts/tests/writer-registry-contract.bats` checks direct `.field = ...` mutations in both
directions, including the canonical reply flag write in `reply-resolve.sh`. Construction-only
object-literal writes and cross-container `round`/`review_id` fields
stay hand-verified. Rows in that set are marked *hand-verified* below. Arbitrary dynamic-key
inference is outside the check; distinguishing general shell and jq data flow would require parsers this plugin
does not need.

Round-zero file creation: `create-state.sh` writes the first state file once, from the
  `init-round.sh` `INIT_PENDING_REVIEW` or `INIT_WAITING_REVIEW` output and the `canonical-repo.sh`
  owner/repo. `init-round.sh` only tells the caller which round-zero state applies and never
  touches the state file, so it is not a writer of any field below despite naming several of them
  in its own output.

The orchestrator writes no state field by hand. `advance-round.sh` starts round N+1,
`record-decision.sh` records a pause-point decision, and `update-reply-draft.sh` replaces a stale
threaded reply draft other than the drop-the-fix one, which `record-decision.sh drop` writes.

`ledger[].issue_url` is written only by `record-issue-url.sh`. The recorder validates owner-only
sibling snapshot and candidate files, then installs the field with one
same-directory rename; every pre-rename failure preserves the source bytes. `reply-round.sh` reaches it only
through `ensure-followup-issue.sh`. This is ordinary old-or-new replacement, not fsync durability or
a concurrent-writer claim; one orchestrator owns a state file.

`extra_commits[].supersedes` (issue #92) is no longer such a gap: `record-extra-commit.sh` now
accepts and resolves an optional `supersedes` field on its stdin payload (see that script's own
header), and `pushable-stack.sh`'s proceeds derivation follows the resulting chain transitively —
see that script's own header too.

## Top-level fields

| Field | Owning script | Code path | Other writes |
|---|---|---|---|
| `schema` | `create-state.sh` — *hand-verified* | Object literal at round-zero creation. | none. Never rewritten afterward. |
| `owner` | `create-state.sh` — *hand-verified* | Object literal at round-zero creation. | none. Never rewritten afterward. |
| `repo` | `create-state.sh` — *hand-verified* | Object literal at round-zero creation. | none. Never rewritten afterward. |
| `pr` | `create-state.sh` — *hand-verified* | Object literal at round-zero creation. | none. Never rewritten afterward. |
| `round` | `advance-round.sh` — *hand-verified* | `.round += 1` when round N+1 starts. | Round-zero creation by `create-state.sh` (initial `1`). Excluded from the automated field-writer contract test below: this exact bare token is also written, in a completely different container, by `seed-round.sh` (a ledger row's own `round`) and `record-extra-commit.sh` (an `extra_commits` entry's own `round`) — see writer-registry-contract.bats' header for why a flat-text scan cannot tell those apart from a top-level write. |
| `baseline` | `close-round-metrics.sh` | Advances it at round close. | Round-zero creation by `create-state.sh` initializes it from the `init-round.sh` output. |
| `processed_reviews` | `seed-round.sh`, `close-round-metrics.sh` | `seed-round.sh`: the `{round: $r, review_ids: ..., new_comment_count: 0, contract_line_delta: null}` object literal appended (or unioned into an existing round's entry) at Step 2 seeding. `close-round-metrics.sh`: the `\| if .round == $r then .contract_line_delta = $d \| .comments_per_review = $cpr else . end \|` rewrite at round close. | Round-zero creation by `create-state.sh` (`[]`). |
| `head_sha` | `push-round.sh`, `sync-pr-head.sh` | `push-round.sh`: written with automatic-review watching state after a push lands or an `ALREADY_PUSHED` path verifies it. `sync-pr-head.sh`: written on every successful run, whether or not it had to fast-forward the checkout first. | Round-zero creation by `create-state.sh` initializes the current reviewed head. |
| `phase` | `advance-round.sh`, `close-phase.sh`, `record-commits.sh`, `record-monitor-conclusion.sh`, `sync-pr-head.sh` | The monitor conclusion writer owns watching and terminal outcomes; `sync-pr-head.sh` sets watching on a head-moved route; the other writers retain their close/fix mappings. | Round-zero creation by `create-state.sh`. |
| `error_detail` | `record-monitor-conclusion.sh`, `sync-pr-head.sh` | `record-monitor-conclusion.sh` records and clears monitor terminal errors; `sync-pr-head.sh` clears it with the watching write. | none |
| `loop_start_head` | `create-state.sh` — *hand-verified* | Object literal at round-zero creation. | none. Immutable afterward. |
| `session_head` | `advance-round.sh`, `sync-pr-head.sh` | `advance-round.sh` sets it to the repo HEAD when round N+1 starts; `sync-pr-head.sh` moves it to the fast-forwarded HEAD. | Round-zero creation by `create-state.sh`. |
| `run_id` | `push-round.sh`, `record-monitor-conclusion.sh`, `sync-pr-head.sh` | `push-round.sh` and `sync-pr-head.sh` clear it when a new head enters watching; `record-monitor-conclusion.sh` binds a discovered current-head run ID. | Round-zero creation by `create-state.sh` (`null`, or the run id in `waiting` mode). |
| `push_base` | `push-round.sh` | `.push_base = $base \| .push_stack = $stack`, written together right before `git push` runs | none |
| `push_stack` | `push-round.sh` | same write as `push_base`, above | none |
| `ledger` | `seed-round.sh`, `record-commits.sh`, `record-challenger.sh`, `reply-resolve.sh`, `backfill-resolved.sh`, `update-reply-draft.sh`, `record-issue-url.sh`, `record-decision.sh` | `seed-round.sh` creates each row; later transforms are named in the per-field rows below. | Round-zero creation by `create-state.sh` (`[]`). |
| `extra_commits` | `record-extra-commit.sh`, `record-challenger.sh` | `record-extra-commit.sh` creates each entry (`.extra_commits = ((.extra_commits // []) + [{sha: $s, round: $r, reason: $reason}])`); `record-challenger.sh` appends to an existing entry's own `challenger` array (`.extra_commits = [ .extra_commits[] \| ... \| .challenger = (...) ... ]`) | none |
| `updated_at` | `advance-round.sh`, `backfill-resolved.sh`, `close-phase.sh`, `close-round-metrics.sh`, `record-challenger.sh`, `record-commits.sh`, `record-extra-commit.sh`, `record-issue-url.sh`, `record-decision.sh`, `record-monitor-conclusion.sh`, `reply-resolve.sh`, `seed-round.sh`, `sync-pr-head.sh`, `terminate-gate.sh`, `update-reply-draft.sh` | set beside each substantive write | Round-zero creation by `create-state.sh` sets it. `push-round.sh` deliberately leaves it unchanged. |
| `round_cap` | `terminate-gate.sh` | plain mode's stop-rule persist write, `.round_cap = $cap \| .no_progress_limit = $lim \| .no_progress_streak = $streak \| .no_progress_scored_round = $r \| .updated_at = $now` | none. `--deep` mode reads this field back (to re-check the cap) but never writes it. |
| `no_progress_limit` | `terminate-gate.sh` | same plain-mode stop-rule persist write as `round_cap`, above | none. `--deep` mode never reads or writes this field. |
| `no_progress_streak` | `terminate-gate.sh` | same plain-mode stop-rule persist write as `round_cap`, above | none. `--deep` mode never reads or writes this field. |
| `no_progress_scored_round` | `terminate-gate.sh` | same plain-mode stop-rule persist write as `round_cap`, above | none. `--deep` mode never reads or writes this field. |

## Ledger row fields (`ledger[]`)

| Field | Owning script | Code path | Other writes |
|---|---|---|---|
| `comment_id` | `seed-round.sh` — *hand-verified* | `comment_id: .comment_id` in the row's initial object literal | none — immutable identity, never rewritten after seeding |
| `review_id` | `seed-round.sh` — *hand-verified* | `review_id: (.review_id \| if type == "string" then tonumber else . end)` | none |
| `round` | `seed-round.sh` — *hand-verified* | `round: $r` | Excluded from the automated contract test — see the top-level `round` row above for why. |
| `source` | `seed-round.sh` — *hand-verified* | `source: ( if ... then "ci" elif ... "ghas" else "copilot" end )` | none |
| `verdict` | `seed-round.sh` — *hand-verified*, `record-decision.sh` | `seed-round.sh`: `verdict: .verdict`, taken verbatim from the analyst's (or CI-fix packet's) own return. `record-decision.sh`: `.verdict = $verdict` through the `defer` kind (the picked executable value, in the same install as `user_decision`) and `.verdict = "push-back"` through the `drop` kind, which refuses a `source: "ci"` row. | none |
| `rationale` | `seed-round.sh` — *hand-verified* | `rationale: (.rationale // null)` | none |
| `evidence` | `seed-round.sh` — *hand-verified* | `evidence: (.evidence // null)` | none |
| `reply_draft` | `seed-round.sh` — *hand-verified*, `update-reply-draft.sh`, `record-decision.sh` | `seed-round.sh`: `reply_draft: (.reply_draft // null)` at row creation. `update-reply-draft.sh`: `.reply_draft = $draft` on the unique matching current-round row. `record-decision.sh`: `.reply_draft = $draft` through the `defer` and `drop` kinds, in the install that sets a threaded row to `push-back`. | Every other stale-draft replacement goes through `update-reply-draft.sh`: when a threaded current-round row whose seeded draft is invalidated by this round's Step 4 fix or challenger result is found, the script replaces only that affected row before Step 5 and refuses another round or a threadless `ci` row. |
| `fix_hint` | `seed-round.sh` — *hand-verified* | `fix_hint: (.fix_hint // null)` | none |
| `issue_draft` | `seed-round.sh` — *hand-verified* | `issue_draft: (.issue_draft // null)` | none |
| `issue_reuse_url` | `seed-round.sh` — *hand-verified* | `issue_reuse_url: (.issue_reuse_url // null)` | none |
| `issue_url` | `record-issue-url.sh` | `.issue_url = $url` on the unique current-round followup row, followed by one candidate install | none. `ensure-followup-issue.sh` is the clerk-facing router; it never writes this field itself. |
| `external_action` | `seed-round.sh` — *hand-verified* | `external_action: (.external_action // null)` | none |
| `external_ref` | `record-decision.sh` | `.external_ref = $ref` through the `external` kind, once the named `external_action` has been performed. | none |
| `commits` | `record-commits.sh` | `.commits = $result.out` inside the row-matching `.ledger = [ .ledger[]? as $orig \| ... \| $row \| ... ]` transform, followed by stable ancestor-before-descendant ordering on each touched row. | none |
| `challenger` | `record-challenger.sh` | `.challenger = ( $have + [ $add[] \| select(...) ] )` inside its row-matching `.ledger = [ .ledger[] \| ... ]` transform | none |
| `reply_posted` | `reply-resolve.sh` | `.reply_posted = true` as soon as posting is confirmed and again in the final resolved write | none |
| `resolved` | `reply-resolve.sh`, `backfill-resolved.sh` | `reply-resolve.sh`: `.reply_posted = true \| .resolved = true`, in the same final write as the resolve mutation succeeding. `backfill-resolved.sh`: `.resolved = true` on a clean-sweep backfill of already-replied rows. | none |
| `user_decision` | `record-decision.sh` | `.user_decision = $decision` through the `defer` kind, in the same install that overwrites `verdict`. | none. An accept-the-risk override must NOT be written here — it goes to `risk_override`. `loop-summarizer.md` reads `user_decision != null` as its sole marker of a resolved defer, so an override recorded here is reported as a defer that never happened. |
| `risk_override` | `record-decision.sh` | `.risk_override = $shas` through the `risk` kind: the de-duplicated shas of every row commit whose latest challenger entry is `REFUTED`, superseded ones included. | none |

## `extra_commits[]` entry fields

| Field | Owning script | Code path | Other writes |
|---|---|---|---|
| `sha` | `record-extra-commit.sh` — *hand-verified* | `sha: $s` in the entry's object literal, `$s` already normalized to full 40-char form | none |
| `reason` | `record-extra-commit.sh` — *hand-verified* | `reason: $reason` | none |
| `supersedes` | `record-extra-commit.sh` | an optional `supersedes` field on stdin (JSON, not a flag — every other input this script takes arrives that way), resolved and validated, then written in a second pipeline stage, `.extra_commits[-1].supersedes = $supersedes`, right after the entry's own object-literal creation | none |

(`extra_commits[].round` and `extra_commits[].challenger` are documented in the top-level table
above — `round` is excluded from the automated contract test for the same cross-container reason
as everywhere else it appears, and `challenger`'s own writer is `record-challenger.sh`, the same as
a ledger row's.)

## `processed_reviews[]` entry fields

| Field | Owning script | Code path | Other writes |
|---|---|---|---|
| `review_ids` | `seed-round.sh` | `review_ids: ($review_ids \| unique)` on creation; `.review_ids = ((.review_ids // []) + $review_ids \| unique)` when unioning into an existing round's entry | none |
| `new_comment_count` | `seed-round.sh` | `.new_comment_count = $ncc`, recomputed from all of this round's non-`"ci"`-sourced ledger rows | none |
| `contract_line_delta` | `close-round-metrics.sh` | `.contract_line_delta = $d` at round close | none |
| `comments_per_review` | `close-round-metrics.sh` | `.comments_per_review = $cpr` at round close | none |
| `reemit_count` | none | No script writes it; the field stays in the schema and validates when present. | none |

(`processed_reviews[].round` is documented in the top-level table's `round` row for the same
cross-container reason as everywhere else it appears.)
