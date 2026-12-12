#!/usr/bin/env bats
# Tests for terminate-gate.sh -- SKILL.md Step 6's whole "next round, or terminate" decision.
#
# `gh` is stubbed; the sibling scripts this one calls for real (poll-reviews.sh, ci-gate.sh,
# sweep-threads.sh --read-only, review-head.sh) run against that stub, so their own contracts are
# exercised too, the same convention init-round.bats already uses for its own siblings.
#
# HEAD is fixed at a single 40-hex sha (`H`) across every test unless a test is specifically about
# a head that moved, so one stub can answer every check-runs/actions-runs/status/
# graphql call keyed on it.
#
# Two modes, tested separately (see terminate-gate.sh's own header for why they must not be one
# call): PLAIN (no flag) tests use `run "${SCRIPT}" o r 7 "${state_file}"` and cover the round-cap
# and no-progress stop rules plus the weak single-shot poll (`new_review` / `await_monitor`).
# `--deep` tests cover CI/sweep/reviewed-head and are the only ones that need the fuller `make_gh`
# stub below.

load 'test_helper'

SCRIPT="${BATS_TEST_DIRNAME}/../terminate-gate.sh"
H="aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
H2="bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"

setup() {
  setup_stub_path
  state_file="${BATS_TEST_TMPDIR}/state.json"
  export GRACE_ITERATIONS=0 POLL_MAX=1
}

# base_state <round>
# Default processed_reviews entries are `round: 1` -> review 100 and `round: 2` -> review 105, with
# a clean ledger and baseline 100 -- the shared starting shape most tests then tweak with jq.
base_state() {
  jq -n --argjson r "$1" --arg head "${H}" '
    {schema:4, owner:"o", repo:"r", pr:7, round:$r, baseline:100,
     head_sha:$head, run_id:null, ledger:[], processed_reviews:[
      {round:1, review_ids:[100], new_comment_count:6, contract_line_delta:10, comments_per_review:6},
      {round:2, review_ids:[105], new_comment_count:1, contract_line_delta:5, comments_per_review:1}
    ]}'
}

# make_gh <head-sha> [reviews-json] [thread-nodes-json (section1)] [final-nodes-json (section3)]
# Answers: pulls/<pr>.head.sha, the reviews poll, the reviews/105 commit_id lookup (fixed at $H
# regardless of the live head, since most tests aren't about a moved head), a green CI at
# <head-sha> with zero checks, and a sweep with the given thread shapes (default: none).
make_gh() {
  local head="$1" reviews="${2:-[[]]}" section1="${3:-[]}" section3="${4:-[]}" run_pages="${5:-}"
  [ -n "${run_pages}" ] || run_pages='[{"workflow_runs":[]}]'
  run_pages=$(printf '%s' "${run_pages}" | jq -c --arg head "${head}" \
    'map(.workflow_runs |= map(. + {head_sha: (.head_sha // $head)}))')
  stub_bin gh <<EOF
#!/usr/bin/env bash
case "\$*" in
  *"pulls/7/reviews?per_page"*) printf '%s' '${reviews}' ;;
  *"pulls/7 --jq .head.sha"*) printf '%s' '${head}' ;;
  *"pulls/7 --jq .head.ref"*) printf '%s' 'feature/test' ;;
  *"actor=Copilot"*) printf '%s' '${run_pages}' ;;
  *"commits/${head}/check-runs"*) printf '%s' '[{"check_runs":[]}]' ;;
  *"actions/runs?head_sha=${head}"*) printf '%s' '[{"workflow_runs":[]}]' ;;
  *"commits/${head}/status"*) printf 'success\t0' ;;
  *"api --hostname github.com user"*) printf '%s' 'myself' ;;
  *"lastComment"*) : ;;
  *"isOutdated path line"*)
    jq -cn --argjson nodes '${section1}' '[{data:{repository:{pullRequest:{reviewThreads:{
      pageInfo:{hasNextPage:false,endCursor:null}, nodes:\$nodes}}}}}]'
    ;;
  *"nodes { isResolved firstComment"*)
    jq -cn --argjson nodes '${section3}' '[{data:{repository:{pullRequest:{reviewThreads:{
      pageInfo:{hasNextPage:false,endCursor:null}, nodes:\$nodes}}}}}]'
    ;;
  *"pulls/7/reviews/"*"--jq .commit_id"*) printf '%s' '${H}' ;;
  *) echo "unexpected gh call: \$*" >&2; exit 9 ;;
esac
EOF
}

@test "NOT_CONVERGED head_moved_during_gate: a push between the live-head read and the decision" {
  # The case construction cannot reach. `reviewed_head` is the review's own
  # `commit_id`, which no later push moves, and the live head is read at the top of --deep mode --
  # minutes before the decision, since `ci-gate.sh`'s poll budget, the sweep and `review-head.sh` all
  # run in between. A push landing in that window leaves BOTH sides of the reviewed-vs-live comparison
  # at their pre-push values, so they match. Only a second read of the head can see it.
  #
  # This stub answers the FIRST `head.sha` read with ${H} (so every keyed-off read below still lines
  # up, and the reviewed-vs-live comparison passes) and the second with a different sha, which is
  # exactly what a mid-gate push looks like from inside this script.
  moved=cafe1234cafe1234cafe1234cafe1234cafe1234
  make_gh "${H}"
  counter="${BATS_TEST_TMPDIR}/headreads"
  : > "${counter}"
  cat >> "${BATS_TEST_TMPDIR}/bin/gh" <<EOF
EOF
  python3 - "${BATS_TEST_TMPDIR}/bin/gh" "${H}" "${moved}" "${counter}" <<'PYEOF'
import sys
path, first, second, counter = sys.argv[1:5]
src = open(path).read()
old = '  *"pulls/7 --jq .head.sha"*) printf \'%s\' \'' + first + '\' ;;'
new = ('  *"pulls/7 --jq .head.sha"*)\n'
       '    printf x >> "' + counter + '"\n'
       '    if [ "$(wc -c < "' + counter + '")" -le 1 ]; then printf %s "' + first + '"; '
       'else printf %s "' + second + '"; fi ;;')
assert old in src, "head.sha arm not found verbatim in the stub"
open(path, "w").write(src.replace(old, new))
PYEOF
  base_state 2 > "${state_file}"
  run "${SCRIPT}" --deep o r 7 "${state_file}"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"NOT_CONVERGED reason=head_moved_during_gate"* ]]
  [[ "${output}" == *"live_head=${H}"* ]]
  [[ "${output}" == *"live_head_now=${moved}"* ]]
  # And it must NOT have declared convergence.
  [[ "${output}" != *"TERMINATE_CONVERGED"* ]]
}

@test "TERMINATE_CONVERGED: no-push round does not wait for a same-head run" {
  base_state 2 > "${state_file}"
  make_gh "${H}"
  run "${SCRIPT}" --deep o r 7 "${state_file}"
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"TERMINATE_CONVERGED head=${H} round=2"* ]]
  [[ "${output}" != *"RUN_CHECK"* ]]
}

@test "stop rule: TERMINATE_ROUND_CAP fires at the persisted cap without any network read" {
  jq --argjson r 41 '.round = $r | .round_cap = 40
    | .processed_reviews += [{round:41, review_ids:[999], new_comment_count:1, contract_line_delta:1}]' \
    <(base_state 2) > "${state_file}"
  stub_bin gh <<'EOF'
#!/usr/bin/env bash
echo "unexpected gh call: $*" >&2
exit 9
EOF
  run "${SCRIPT}" o r 7 "${state_file}"
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"TERMINATE_ROUND_CAP round=41 cap=40"* ]]
}

@test "stop rule: TERMINATE_ROUND_CAP seeds the default cap (40) into a state file that has none" {
  jq --argjson r 40 '.round = $r
    | .processed_reviews += [{round:40, review_ids:[999], new_comment_count:1, contract_line_delta:1}]' \
    <(base_state 2) > "${state_file}"
  stub_bin gh <<'EOF'
#!/usr/bin/env bash
echo "unexpected gh call: $*" >&2
exit 9
EOF
  run "${SCRIPT}" o r 7 "${state_file}"
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"TERMINATE_ROUND_CAP round=40 cap=40"* ]]
  [ "$(jq -r '.round_cap' "${state_file}")" = "40" ]
  [ "$(jq -r '.no_progress_limit' "${state_file}")" = "3" ]
}

@test "stop rule: TERMINATE_NO_PROGRESS fires once the persisted streak reaches the limit" {
  # The review-105 entry, compared against the review-100 one, pushes streak 2 -> 3 this call
  # (cur ncc=6 len=1 vs prev ncc=6 len=1 -> flat; both deltas positive) -- fired=true.
  jq '.no_progress_streak = 2 | .no_progress_limit = 3
      | .processed_reviews[0].contract_line_delta = 5
      | .processed_reviews[1].contract_line_delta = 5
      | .processed_reviews[1].new_comment_count = 6' \
    <(base_state 2) > "${state_file}"
  stub_bin gh <<'EOF'
#!/usr/bin/env bash
echo "unexpected gh call: $*" >&2
exit 9
EOF
  run "${SCRIPT}" o r 7 "${state_file}"
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"TERMINATE_NO_PROGRESS round=2 streak=3 limit=3"* ]]
  [ "$(jq -r '.no_progress_streak' "${state_file}")" = "3" ]
}

@test "no-progress streak resets to 0 on a round that made real progress" {
  # Plain mode only -- streak scoring never happens in --deep. A weak NO_NEW_REVIEW here still
  # hands off to await_monitor rather than claiming convergence (see the dedicated test for that).
  jq '.no_progress_streak = 2
      | .processed_reviews[1].new_comment_count = 1' \
    <(base_state 2) > "${state_file}"
  stub_bin gh <<'EOF'
#!/usr/bin/env bash
case "$*" in
  *"pulls/7/reviews?per_page"*) printf '%s' '[[]]' ;;
  *) echo "unexpected gh call: $*" >&2; exit 9 ;;
esac
EOF
  run "${SCRIPT}" o r 7 "${state_file}"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"PROGRESS fired=false streak=0"* ]]
  [[ "${output}" == *"NOT_CONVERGED reason=await_monitor"* ]]
  [ "$(jq -r '.no_progress_streak' "${state_file}")" = "0" ]
}

@test "issue #76: an exact-comparison decrease that rounds flat does not extend the streak" {
  # ncc=1/len=13 (0.076923...) vs ncc=1/len=12 (0.08333...) both round to the stored 0.08, so a
  # comparison over the ROUNDED comments_per_review would misread this as non-decreasing and fire.
  # The exact cross-multiplication (1*12 >= 1*13 -> 12 >= 13 -> false) must not fire.
  jq '.processed_reviews[0] = {round:1, review_ids:[1,2,3,4,5,6,7,8,9,10,11,12], new_comment_count:1, contract_line_delta:5, comments_per_review:0.08}
      | .processed_reviews[1] = {round:2, review_ids:[100,101,102,103,104,105,106,107,108,109,110,111,112], new_comment_count:1, contract_line_delta:5}' \
    <(base_state 2) > "${state_file}"
  # sanity: both really do round to 0.08
  [ "$(jq -n '((1*100/12|round)/100)')" = "0.08" ]
  [ "$(jq -n '((1*100/13|round)/100)')" = "0.08" ]
  stub_bin gh <<'EOF'
#!/usr/bin/env bash
case "$*" in
  *"pulls/7/reviews?per_page"*) printf '%s' '[[]]' ;;
  *) echo "unexpected gh call: $*" >&2; exit 9 ;;
esac
EOF
  run "${SCRIPT}" o r 7 "${state_file}"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"PROGRESS fired=false streak=0"* ]]
  [ "$(jq -r '.no_progress_streak' "${state_file}")" = "0" ]
}

@test "no previous-round comments_per_review: the rule does not fire and the streak resets" {
  jq '.no_progress_streak = 5 | del(.processed_reviews[0].comments_per_review)' \
    <(base_state 2) > "${state_file}"
  stub_bin gh <<'EOF'
#!/usr/bin/env bash
case "$*" in
  *"pulls/7/reviews?per_page"*) printf '%s' '[[]]' ;;
  *) echo "unexpected gh call: $*" >&2; exit 9 ;;
esac
EOF
  run "${SCRIPT}" o r 7 "${state_file}"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"PROGRESS fired=false streak=0"* ]]
}

@test "a retry within the same round does not re-increment the no-progress streak" {
  # Simulates Step 6 re-invoking this script after a verification-only clerk recheck for a
  # mechanical NOT_CONVERGED reason, with no new round in between: the fired-this-round streak
  # bump must happen once, not once per invocation.
  jq '.no_progress_streak = 2
      | .processed_reviews[0].contract_line_delta = 5
      | .processed_reviews[1].contract_line_delta = 5
      | .processed_reviews[1].new_comment_count = 6' \
    <(base_state 2) > "${state_file}"
  make_gh "${H}"
  run "${SCRIPT}" o r 7 "${state_file}"
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"TERMINATE_NO_PROGRESS round=2 streak=3 limit=3"* ]]
  [ "$(jq -r '.no_progress_streak' "${state_file}")" = "3" ]
  [ "$(jq -r '.no_progress_scored_round' "${state_file}")" = "2" ]

  # Second call, same round, same file: must not bump 3 -> 4.
  run "${SCRIPT}" o r 7 "${state_file}"
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"TERMINATE_NO_PROGRESS round=2 streak=3 limit=3"* ]]
  [ "$(jq -r '.no_progress_streak' "${state_file}")" = "3" ]
}

@test "plain mode: NOT_CONVERGED reason=await_monitor on a weak NO_NEW_REVIEW -- never treated as convergence" {
  # The failure this two-mode split exists to prevent: a single-shot poll finding
  # nothing THIS INSTANT must hand off to Step 1's real quiet-window watch, not fall through to a
  # convergence claim.
  base_state 2 > "${state_file}"
  stub_bin gh <<'EOF'
#!/usr/bin/env bash
case "$*" in
  *"pulls/7/reviews?per_page"*) printf '%s' '[[]]' ;;
  *) echo "unexpected gh call: $*" >&2; exit 9 ;;
esac
EOF
  run "${SCRIPT}" o r 7 "${state_file}"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"NOT_CONVERGED reason=await_monitor"* ]]
  [[ "${output}" != *"TERMINATE_CONVERGED"* ]]
}

@test "--deep mode: TERMINATE_ROUND_CAP fires the same way as plain mode" {
  jq --argjson r 41 '.round = $r | .round_cap = 40' <(base_state 2) > "${state_file}"
  stub_bin gh <<'EOF'
#!/usr/bin/env bash
echo "unexpected gh call: $*" >&2
exit 9
EOF
  run "${SCRIPT}" --deep o r 7 "${state_file}"
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"TERMINATE_ROUND_CAP round=41 cap=40"* ]]
}

@test "--deep mode needs no processed_reviews entry for the CURRENT round (a quiet round has none)" {
  # Mirrors the real shape: plain mode's own await_monitor hand-off increments round past the last
  # one with real content, and Step 2 never seeds an entry for the empty round in between.
  jq '.round = 3' <(base_state 2) > "${state_file}"
  make_gh "${H}"
  run "${SCRIPT}" --deep o r 7 "${state_file}"
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"TERMINATE_CONVERGED head=${H} round=3"* ]]
  [[ "${output}" != *"RUN_CHECK"* ]]
}

@test "NOT_CONVERGED reason=new_review: the grace poll finds a new review, never silently swallowed" {
  base_state 2 > "${state_file}"
  make_gh "${H}" '[[{"id":9999,"user":{"login":"copilot-pull-request-reviewer[bot]"},"state":"COMMENTED","commit_id":"'"${H}"'","submitted_at":"2026-01-01T00:00:00Z"}]]'
  run "${SCRIPT}" o r 7 "${state_file}"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"NOT_CONVERGED reason=new_review payload="*"9999"* ]]
}

@test "NOT_CONVERGED reason=ci_pending: CI not settled at the live head" {
  base_state 2 > "${state_file}"
  stub_bin gh <<EOF
#!/usr/bin/env bash
case "\$*" in
  *"pulls/7/reviews?per_page"*) printf '%s' '[[]]' ;;
  *"pulls/7 --jq .head.ref"*) printf '%s' 'feature/test' ;;
  *"actor=Copilot"*) printf '%s' '[{"workflow_runs":[]}]' ;;
  *"pulls/7 --jq .head.sha"*) printf '%s' '${H}' ;;
  *"commits/${H}/check-runs"*) printf '%s' '[{"check_runs":[{"name":"build","status":"in_progress","conclusion":null}]}]' ;;
  *"actions/runs?head_sha=${H}"*) printf '%s' '[{"workflow_runs":[]}]' ;;
  *"commits/${H}/status"*) printf 'success\t0' ;;
  *) echo "unexpected gh call: \$*" >&2; exit 9 ;;
esac
EOF
  POLL_MAX=1 GRACE_ITERATIONS=0 run "${SCRIPT}" --deep o r 7 "${state_file}"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"NOT_CONVERGED reason=ci_pending detail="*"CI_PENDING"* ]]
}

@test "NOT_CONVERGED reason=ci_failing: a failing check at the live head" {
  base_state 2 > "${state_file}"
  stub_bin gh <<EOF
#!/usr/bin/env bash
case "\$*" in
  *"pulls/7/reviews?per_page"*) printf '%s' '[[]]' ;;
  *"pulls/7 --jq .head.ref"*) printf '%s' 'feature/test' ;;
  *"actor=Copilot"*) printf '%s' '[{"workflow_runs":[]}]' ;;
  *"pulls/7 --jq .head.sha"*) printf '%s' '${H}' ;;
  *"commits/${H}/check-runs"*) printf '%s' '[{"check_runs":[{"name":"build","status":"completed","conclusion":"failure","id":1,"details_url":""}]}]' ;;
  *"actions/runs?head_sha=${H}"*) printf '%s' '[{"workflow_runs":[]}]' ;;
  *"commits/${H}/status"*) printf 'success\t0' ;;
  *"check-runs/1"*) printf '%s' '{"output":{"summary":"boom"}}' ;;
  *) echo "unexpected gh call: \$*" >&2; exit 9 ;;
esac
EOF
  POLL_MAX=1 GRACE_ITERATIONS=0 run "${SCRIPT}" --deep o r 7 "${state_file}"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"NOT_CONVERGED reason=ci_failing"* ]]
}

@test "NOT_CONVERGED reason=sweep_incomplete: --read-only's omitted resolve is drift, not fabrication (issue #125)" {
  # A thread this loop owns (review 105, already processed), bot-authored throughout, outdated --
  # a live clerk sweep would auto-resolve it; --read-only reports it incomplete instead.
  base_state 2 > "${state_file}"
  section1='[{"id":"TB","isResolved":false,"isOutdated":true,"path":"a.go","line":1,
    "firstComment":{"nodes":[{"databaseId":1,"pullRequestReview":{"databaseId":105,"author":{"login":"copilot-pull-request-reviewer"}}}]},
    "comments":{"totalCount":1,"nodes":[{"databaseId":1,"author":{"login":"copilot-pull-request-reviewer"}}]}}]'
  section3='[{"isResolved":false,"firstComment":{"nodes":[{"pullRequestReview":{"databaseId":105,"author":{"login":"copilot-pull-request-reviewer"}}}]}}]'
  make_gh "${H}" '[[]]' "${section1}" "${section3}"
  run "${SCRIPT}" --deep o r 7 "${state_file}"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"NOT_CONVERGED reason=sweep_incomplete"* ]]
}

@test "NOT_CONVERGED reason=unresolved_threads: a genuinely open, non-foreign, non-incomplete thread blocks" {
  # Not reachable through the real sweep-threads.sh (every locally-owned unresolved thread it
  # classifies already emits its own SWEEP_INCOMPLETE line -- see terminate-gate.sh's header), so
  # this exercises the classification directly against a stand-in sweep-threads.sh rather than
  # asserting an end-to-end path the real sibling script cannot actually produce.
  base_state 2 > "${state_file}"
  stub_bin gh <<EOF
#!/usr/bin/env bash
case "\$*" in
  *"pulls/7/reviews?per_page"*) printf '%s' '[[]]' ;;
  *"pulls/7 --jq .head.ref"*) printf '%s' 'feature/test' ;;
  *"actor=Copilot"*) printf '%s' '[{"workflow_runs":[]}]' ;;
  *"pulls/7 --jq .head.sha"*) printf '%s' '${H}' ;;
  *"commits/${H}/check-runs"*) printf '%s' '[{"check_runs":[]}]' ;;
  *"actions/runs?head_sha=${H}"*) printf '%s' '[{"workflow_runs":[]}]' ;;
  *"commits/${H}/status"*) printf 'success\t0' ;;
  *) echo "unexpected gh call: \$*" >&2; exit 9 ;;
esac
EOF
  script_dir="${BATS_TEST_TMPDIR}/scripts"
  mkdir -p "${script_dir}"
  ln -s "${BATS_TEST_DIRNAME}/../lib.sh" "${script_dir}/lib.sh"
  ln -s "${BATS_TEST_DIRNAME}/../poll-reviews.sh" "${script_dir}/poll-reviews.sh"
  ln -s "${BATS_TEST_DIRNAME}/../check-copilot-run.sh" "${script_dir}/check-copilot-run.sh"
  ln -s "${BATS_TEST_DIRNAME}/../ci-gate.sh" "${script_dir}/ci-gate.sh"
  ln -s "${BATS_TEST_DIRNAME}/../review-head.sh" "${script_dir}/review-head.sh"
  cat > "${script_dir}/sweep-threads.sh" <<'EOF'
#!/usr/bin/env bash
echo "SWEEP_RESULT unresolved=1 total=1 foreign=0 foreign_human=0"
exit 1
EOF
  chmod +x "${script_dir}/sweep-threads.sh"
  cp "${BATS_TEST_DIRNAME}/../terminate-gate.sh" "${script_dir}/terminate-gate.sh"
  run bash "${script_dir}/terminate-gate.sh" --deep o r 7 "${state_file}"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"NOT_CONVERGED reason=unresolved_threads count=1"* ]]
}

@test "NOT_CONVERGED reason=foreign_bot_thread: an unprocessed bot review's thread is an inconsistency, not a pause" {
  base_state 2 > "${state_file}"
  section1='[{"id":"TF","isResolved":false,"isOutdated":false,"path":"a.go","line":1,
    "firstComment":{"nodes":[{"databaseId":1,"pullRequestReview":{"databaseId":999,"author":{"login":"copilot-pull-request-reviewer"}}}]},
    "comments":{"totalCount":1,"nodes":[{"databaseId":1,"author":{"login":"copilot-pull-request-reviewer"}}]}}]'
  section3="${section1}"
  make_gh "${H}" '[[]]' "${section1}" "${section3}"
  run "${SCRIPT}" --deep o r 7 "${state_file}"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"NOT_CONVERGED reason=foreign_bot_thread count=1"* ]]
}

@test "PAUSE_HUMAN_THREAD: a human-owned unresolved thread pauses rather than blocking forever (pause point 7)" {
  base_state 2 > "${state_file}"
  section1='[{"id":"TH","isResolved":false,"isOutdated":false,"path":"a.go","line":1,
    "firstComment":{"nodes":[{"databaseId":1,"pullRequestReview":{"databaseId":999,"author":{"login":"alice"}}}]},
    "comments":{"totalCount":1,"nodes":[{"databaseId":1,"author":{"login":"alice"}}]}}]'
  section3="${section1}"
  make_gh "${H}" '[[]]' "${section1}" "${section3}"
  run "${SCRIPT}" --deep o r 7 "${state_file}"
  [ "${status}" -eq 3 ]
  [[ "${output}" == *"PAUSE_HUMAN_THREAD threads=1"* ]]
}

@test "issue #118: NOT_CONVERGED reason=head_unreviewed when no processed review saw the live head" {
  # Every processed review (105 and 100) was made against H; the live head is H2 -- something
  # pushed since, and nothing has reviewed it yet. reviewed_head reports the newest review's sha.
  base_state 2 > "${state_file}"
  make_gh "${H2}"
  run "${SCRIPT}" --deep o r 7 "${state_file}"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"NOT_CONVERGED reason=head_unreviewed live_head=${H2} reviewed_head=${H}"* ]]
}

@test "PR #260: a late review of an older commit does not livelock head_unreviewed when an older processed review saw the live head" {
  # Review 105 is the newest processed id but was made against H (a late review of an older
  # commit); review 100 was made against H2, the live head. Requiring the NEWEST review to match
  # would report head_unreviewed here on every gate, and a no-push round can never produce a
  # higher-id current-head review to displace 105 -- so the walk must go newest-first and stop at
  # the first processed review whose commit_id is the live head.
  base_state 2 > "${state_file}"
  stub_bin gh <<EOF
#!/usr/bin/env bash
case "\$*" in
  *"pulls/7/reviews?per_page"*) printf '%s' '[[]]' ;;
  *"pulls/7 --jq .head.ref"*) printf '%s' 'feature/test' ;;
  *"actor=Copilot"*) printf '%s' '[{"workflow_runs":[]}]' ;;
  *"pulls/7 --jq .head.sha"*) printf '%s' '${H2}' ;;
  *"commits/${H2}/check-runs"*) printf '%s' '[{"check_runs":[]}]' ;;
  *"actions/runs?head_sha=${H2}"*) printf '%s' '[{"workflow_runs":[]}]' ;;
  *"commits/${H2}/status"*) printf 'success\t0' ;;
  *"api --hostname github.com user"*) printf '%s' 'myself' ;;
  *"lastComment"*) : ;;
  *"isOutdated path line"*) printf '%s' '[{"data":{"repository":{"pullRequest":{"reviewThreads":{"pageInfo":{"hasNextPage":false,"endCursor":null},"nodes":[]}}}}}]' ;;
  *"nodes { isResolved firstComment"*) printf '%s' '[{"data":{"repository":{"pullRequest":{"reviewThreads":{"pageInfo":{"hasNextPage":false,"endCursor":null},"nodes":[]}}}}}]' ;;
  *"pulls/7/reviews/105"*) printf '%s' '${H}' ;;
  *"pulls/7/reviews/100"*) printf '%s' '${H2}' ;;
  *) echo "unexpected gh call: \$*" >&2; exit 9 ;;
esac
EOF
  run "${SCRIPT}" --deep o r 7 "${state_file}"
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"REVIEW_HEAD_CHECK REVIEW_HEAD review=105 sha=${H}"* ]]
  [[ "${output}" == *"REVIEW_HEAD_CHECK REVIEW_HEAD review=100 sha=${H2}"* ]]
  [[ "${output}" == *"TERMINATE_CONVERGED"* ]]
  [[ "${output}" != *"head_unreviewed"* ]]
}

@test "PR #260: the freshness walk is newest-first and stops at the first live-head match" {
  # Both processed reviews were made against the live head; only the newest (105) may be read.
  base_state 2 > "${state_file}"
  make_gh "${H}"
  run "${SCRIPT}" --deep o r 7 "${state_file}"
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"REVIEW_HEAD_CHECK REVIEW_HEAD review=105 sha=${H}"* ]]
  [[ "${output}" != *"review=100 "* ]]
  [ "$(printf '%s\n' "${output}" | grep -c 'REVIEW_HEAD_CHECK')" -eq 1 ]
}

@test "issue #118: this script never trusts a caller-supplied sha -- a 5th argument is refused" {
  # base_state matters: without it the script fails on the missing state file and this test's
  # non-zero status is attributable to that, not to the 5th argument.
  base_state 2 > "${state_file}"
  run "${SCRIPT}" o r 7 "${state_file}" "${H}"
  [ "${status}" -eq 2 ]
  [[ "${output}" == *"GATE_ERROR source=state"*"unexpected argument after <state-file>"* ]]
  # Structural control, a different guarantee from the one above and kept alongside it: even if the
  # tail check were removed, the script must never assign positional 5 to anything.
  refute grep -q '\${5' "${BATS_TEST_DIRNAME}/../terminate-gate.sh"
}

@test "a trailing --deep is refused, not silently dropped into plain mode" {
  # The parser `break`s on the first non-option, so only the tail check refuses a trailing
  # occurrence. Without the check,
  # `terminate-gate.sh o r 7 <state> --deep` runs PLAIN mode and prints a PROGRESS line, which
  # --deep never prints -- so the flag is not merely ignored, it silently selects the weaker of the
  # two modes on a call asking for the stronger one.
  base_state 2 > "${state_file}"
  make_gh "${H}"
  run "${SCRIPT}" o r 7 "${state_file}" --deep
  [ "${status}" -eq 2 ]
  [[ "${output}" == *"options are leading-only, put --deep before <owner>"* ]]
  # The positive proof it did not fall through: plain mode's own audit line is absent.
  [[ "${output}" != *"PROGRESS"* ]]
}

@test "GATE_ERROR source=poll: a broken grace poll is never reported as quiet" {
  base_state 2 > "${state_file}"
  stub_bin gh <<'EOF'
#!/usr/bin/env bash
case "$*" in
  *"pulls/7/reviews?per_page"*) echo "boom: rate limited" >&2; exit 1 ;;
  *) echo "unexpected gh call: $*" >&2; exit 9 ;;
esac
EOF
  run "${SCRIPT}" o r 7 "${state_file}"
  [ "${status}" -eq 2 ]
  [[ "${output}" == *"GATE_ERROR source=poll"* ]]
  [[ "${output}" != *"TERMINATE"* ]]
  [[ "${output}" != *"NOT_CONVERGED"* ]]
}

@test "GATE_ERROR source=live-head: a gh api pulls/<pr> failure never becomes a comparable sha" {
  base_state 2 > "${state_file}"
  stub_bin gh <<'EOF'
#!/usr/bin/env bash
case "$*" in
  *"pulls/7/reviews?per_page"*) printf '%s' '[[]]' ;;
  *"pulls/7 --jq .head.ref"*) printf '%s' 'feature/test' ;;
  *"actor=Copilot"*) printf '%s' '[{"workflow_runs":[]}]' ;;
  *"pulls/7 --jq .head.sha"*) echo "boom: not found" >&2; exit 1 ;;
  *) echo "unexpected gh call: $*" >&2; exit 9 ;;
esac
EOF
  run "${SCRIPT}" --deep o r 7 "${state_file}"
  [ "${status}" -eq 2 ]
  [[ "${output}" == *"GATE_ERROR source=live-head"* ]]
}

@test "GATE_ERROR source=live-head: gh's own 'null' text for a JSON null head is refused, not compared" {
  base_state 2 > "${state_file}"
  stub_bin gh <<'EOF'
#!/usr/bin/env bash
case "$*" in
  *"pulls/7/reviews?per_page"*) printf '%s' '[[]]' ;;
  *"pulls/7 --jq .head.ref"*) printf '%s' 'feature/test' ;;
  *"actor=Copilot"*) printf '%s' '[{"workflow_runs":[]}]' ;;
  *"pulls/7 --jq .head.sha"*) printf '%s' 'null' ;;
  *) echo "unexpected gh call: $*" >&2; exit 9 ;;
esac
EOF
  run "${SCRIPT}" --deep o r 7 "${state_file}"
  [ "${status}" -eq 2 ]
  [[ "${output}" == *"GATE_ERROR source=live-head"* ]]
}

@test "GATE_ERROR source=ci-gate: a CI_CHECK_ERROR never reads as green or pending" {
  base_state 2 > "${state_file}"
  stub_bin gh <<EOF
#!/usr/bin/env bash
case "\$*" in
  *"pulls/7/reviews?per_page"*) printf '%s' '[[]]' ;;
  *"pulls/7 --jq .head.ref"*) printf '%s' 'feature/test' ;;
  *"actor=Copilot"*) printf '%s' '[{"workflow_runs":[]}]' ;;
  *"pulls/7 --jq .head.sha"*) printf '%s' '${H}' ;;
  *"commits/${H}/check-runs"*) echo "boom" >&2; exit 1 ;;
  *) echo "unexpected gh call: \$*" >&2; exit 9 ;;
esac
EOF
  run "${SCRIPT}" --deep o r 7 "${state_file}"
  [ "${status}" -eq 2 ]
  [[ "${output}" == *"GATE_ERROR source=ci-gate"* ]]
}

@test "GATE_ERROR source=sweep: a sweep fetch failure is never counted as zero unresolved" {
  base_state 2 > "${state_file}"
  stub_bin gh <<EOF
#!/usr/bin/env bash
case "\$*" in
  *"pulls/7/reviews?per_page"*) printf '%s' '[[]]' ;;
  *"pulls/7 --jq .head.ref"*) printf '%s' 'feature/test' ;;
  *"actor=Copilot"*) printf '%s' '[{"workflow_runs":[]}]' ;;
  *"pulls/7 --jq .head.sha"*) printf '%s' '${H}' ;;
  *"commits/${H}/check-runs"*) printf '%s' '[{"check_runs":[]}]' ;;
  *"actions/runs?head_sha=${H}"*) printf '%s' '[{"workflow_runs":[]}]' ;;
  *"commits/${H}/status"*) printf 'success\t0' ;;
  *"api --hostname github.com user"*) echo "boom" >&2; exit 1 ;;
  *"isOutdated path line"*) echo "boom" >&2; exit 1 ;;
  *) echo "unexpected gh call: \$*" >&2; exit 9 ;;
esac
EOF
  run "${SCRIPT}" --deep o r 7 "${state_file}"
  [ "${status}" -eq 2 ]
  [[ "${output}" == *"GATE_ERROR source=sweep"* ]]
}

@test "GATE_ERROR source=review-head: a broken review-commit_id lookup never terminates on the value held before" {
  base_state 2 > "${state_file}"
  stub_bin gh <<EOF
#!/usr/bin/env bash
case "\$*" in
  *"pulls/7/reviews?per_page"*) printf '%s' '[[]]' ;;
  *"pulls/7 --jq .head.ref"*) printf '%s' 'feature/test' ;;
  *"actor=Copilot"*) printf '%s' '[{"workflow_runs":[]}]' ;;
  *"pulls/7 --jq .head.sha"*) printf '%s' '${H}' ;;
  *"commits/${H}/check-runs"*) printf '%s' '[{"check_runs":[]}]' ;;
  *"actions/runs?head_sha=${H}"*) printf '%s' '[{"workflow_runs":[]}]' ;;
  *"commits/${H}/status"*) printf 'success\t0' ;;
  *"api --hostname github.com user"*) printf '%s' 'myself' ;;
  *"lastComment"*) : ;;
  *"isOutdated path line"*) printf '%s' '[{"data":{"repository":{"pullRequest":{"reviewThreads":{"pageInfo":{"hasNextPage":false,"endCursor":null},"nodes":[]}}}}}]' ;;
  *"nodes { isResolved firstComment"*) printf '%s' '[{"data":{"repository":{"pullRequest":{"reviewThreads":{"pageInfo":{"hasNextPage":false,"endCursor":null},"nodes":[]}}}}}]' ;;
  *"pulls/7/reviews/105"*) echo "boom: deleted" >&2; exit 1 ;;
  *) echo "unexpected gh call: \$*" >&2; exit 9 ;;
esac
EOF
  run "${SCRIPT}" --deep o r 7 "${state_file}"
  [ "${status}" -eq 2 ]
  [[ "${output}" == *"GATE_ERROR source=review-head"* ]]
}

@test "GATE_ERROR source=state: refuses a state file whose current round has no processed_reviews entry" {
  jq '.round = 3' <(base_state 2) > "${state_file}"
  stub_bin gh <<'EOF'
#!/usr/bin/env bash
echo "unexpected gh call: $*" >&2
exit 9
EOF
  run "${SCRIPT}" o r 7 "${state_file}"
  [ "${status}" -eq 2 ]
  [[ "${output}" == *"GATE_ERROR source=state"* ]]
}

@test "GATE_ERROR source=state: refuses a state file missing entirely" {
  run "${SCRIPT}" o r 7 "${BATS_TEST_TMPDIR}/does-not-exist.json"
  [ "${status}" -eq 2 ]
  [[ "${output}" == *"GATE_ERROR source=state"* ]]
}

# --- Finding 1: this script's own plain-mode write must satisfy the base's validator -------------

@test "a plain-mode write passes validate-state.sh (the four persisted policy fields it adds)" {
  # validate-state.sh's required top-level fields aren't part of base_state's own shape (it only
  # carries what terminate-gate.sh itself reads) -- filled in here so this test exercises
  # validate-state.sh's real required-field checks, not a fixture gap in this one.
  jq '. + {owner: "o", repo: "r", pr: 7, phase: "round-closed"}' <(base_state 2) > "${state_file}"
  make_gh "${H}"
  run "${SCRIPT}" o r 7 "${state_file}"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"NOT_CONVERGED reason=await_monitor"* ]]

  run bash "${BATS_TEST_DIRNAME}/../validate-state.sh" "${state_file}"
  [ "${status}" -eq 0 ] || { echo "${output}"; false; }
  [ "${output}" = "STATE_VALID schema=4" ]
}

# --- Finding 2: a corrupt persisted policy value fails closed, never silently repaired -----------

@test "GATE_ERROR source=state: a corrupt persisted round_cap is refused, not overwritten" {
  jq '.round_cap = "bad"' <(base_state 2) > "${state_file}"
  stub_bin gh <<'EOF'
#!/usr/bin/env bash
echo "unexpected gh call: $*" >&2
exit 9
EOF
  run "${SCRIPT}" o r 7 "${state_file}"
  [ "${status}" -eq 2 ]
  [[ "${output}" == *"GATE_ERROR source=state"* ]]
  [[ "${output}" == *"round_cap"* ]]
  # The pinning assertion: a corrupt value is refused, never overwritten back to the default.
  [ "$(jq -r '.round_cap' "${state_file}")" = "bad" ]
}

@test "GATE_ERROR source=state: a corrupt persisted no_progress_limit is refused, not overwritten" {
  jq '.no_progress_limit = "bad"' <(base_state 2) > "${state_file}"
  stub_bin gh <<'EOF'
#!/usr/bin/env bash
echo "unexpected gh call: $*" >&2
exit 9
EOF
  run "${SCRIPT}" o r 7 "${state_file}"
  [ "${status}" -eq 2 ]
  [[ "${output}" == *"GATE_ERROR source=state"* ]]
  [[ "${output}" == *"no_progress_limit"* ]]
  [ "$(jq -r '.no_progress_limit' "${state_file}")" = "bad" ]
}

@test "GATE_ERROR source=state: a corrupt persisted no_progress_streak is refused, not overwritten" {
  jq '.no_progress_streak = "bad"' <(base_state 2) > "${state_file}"
  stub_bin gh <<'EOF'
#!/usr/bin/env bash
echo "unexpected gh call: $*" >&2
exit 9
EOF
  run "${SCRIPT}" o r 7 "${state_file}"
  [ "${status}" -eq 2 ]
  [[ "${output}" == *"GATE_ERROR source=state"* ]]
  [[ "${output}" == *"no_progress_streak"* ]]
  [ "$(jq -r '.no_progress_streak' "${state_file}")" = "bad" ]
}

@test "GATE_ERROR source=state: a corrupt persisted no_progress_scored_round is refused, not overwritten" {
  jq '.no_progress_scored_round = "bad"' <(base_state 2) > "${state_file}"
  stub_bin gh <<'EOF'
#!/usr/bin/env bash
echo "unexpected gh call: $*" >&2
exit 9
EOF
  run "${SCRIPT}" o r 7 "${state_file}"
  [ "${status}" -eq 2 ]
  [[ "${output}" == *"GATE_ERROR source=state"* ]]
  [[ "${output}" == *"no_progress_scored_round"* ]]
  [ "$(jq -r '.no_progress_scored_round' "${state_file}")" = "bad" ]
}

@test "GATE_ERROR source=state: a persisted round_cap of 0 is refused rather than terminating the loop" {
  # An all-digits check alone accepts round_cap:0, which prints TERMINATE_ROUND_CAP round=2 cap=0
  # and ends the loop on the spot. 0 is not >= 1.
  jq '.round_cap = 0' <(base_state 2) > "${state_file}"
  stub_bin gh <<'EOF'
#!/usr/bin/env bash
echo "unexpected gh call: $*" >&2
exit 9
EOF
  run "${SCRIPT}" o r 7 "${state_file}"
  [ "${status}" -eq 2 ]
  [[ "${output}" == *"GATE_ERROR source=state"* ]]
  [[ "${output}" != *"TERMINATE_ROUND_CAP"* ]]
  [ "$(jq -r '.round_cap' "${state_file}")" = "0" ]
}

@test "GATE_ERROR stays the last line when a gh failure carries multi-line stderr" {
  # This script's contract is that its decision is the LAST line of its output. The live-head read
  # captures gh's stderr with 2>&1, so without the collapse a three-line gh failure leaves
  # `see https://docs.github.com for help` as the last line instead of the GATE_ERROR line. The
  # collapse lives in fail() so every call site is covered at once, and this pins it on a
  # NON-converged path -- the other last-line assertion covers only convergence.
  #
  # The stub answers every other read normally (make_gh) and fails ONLY on the head.sha read: in
  # --deep mode poll-reviews.sh runs first, and its own failure detail is a single POLL_ERROR line,
  # so failing the poll would exercise a one-line detail and prove nothing about the collapse.
  base_state 2 > "${state_file}"
  make_gh "${H}"
  python3 - "${BATS_TEST_TMPDIR}/bin/gh" "${H}" <<'PYEOF'
import sys
path, head = sys.argv[1], sys.argv[2]
src = open(path).read()
old = '  *"pulls/7 --jq .head.sha"*) printf \'%s\' \'' + head + '\' ;;'
assert old in src, "head.sha arm not found verbatim in the generated stub"
new = ('  *"pulls/7 --jq .head.sha"*)\n'
       '    printf \'error: could not resolve to a Repository\\n\' >&2\n'
       '    printf \'HTTP 404: Not Found\\n\' >&2\n'
       '    printf \'see https://docs.github.com for help\\n\' >&2\n'
       '    exit 1 ;;')
open(path, "w").write(src.replace(old, new))
PYEOF
  run "${SCRIPT}" --deep o r 7 "${state_file}"
  [ "${status}" -eq 2 ]
  last="$(printf '%s\n' "${output}" | tail -n 1)"
  [[ "${last}" == "GATE_ERROR source=live-head"* ]] || { echo "last line was: ${last}"; false; }
  # exactly one GATE_ERROR line, with all three stderr lines folded onto it
  [ "$(printf '%s\n' "${output}" | grep -c '^GATE_ERROR ')" -eq 1 ]
  [[ "${last}" == *"HTTP 404: Not Found"* ]]
  [[ "${last}" == *"see https://docs.github.com for help"* ]]
}

@test "PROGRESS re-reports a bare bool on an already-scored round, without re-incrementing" {
  # SKILL.md documents `PROGRESS fired=<bool> …` and Step 6 reads it to decide whether to add the
  # followup directive. This path emitted `fired=unknown (already scored this round)`, which is neither
  # a bool nor whitespace-parseable. Reaching it means no_progress_scored_round == round, and the
  # streak is bumped only on the other arm, so a non-zero persisted streak IS this round's verdict.
  base_state 2 \
    | jq '.no_progress_scored_round = 2 | .no_progress_streak = 1 | .no_progress_limit = 3' \
    > "${state_file}"
  make_gh "${H}"
  run "${SCRIPT}" o r 7 "${state_file}"
  [[ "${output}" == *"PROGRESS fired=true streak=1"* ]]
  [[ "${output}" == *"rescored=true"* ]]
  [[ "${output}" != *"fired=unknown"* ]]
  # Idempotent: the re-report must not bump the streak again -- that is what the field is for.
  [ "$(jq -r '.no_progress_streak' "${state_file}")" = "1" ]
}

@test "a jq-falsy or sentinel-colliding round_cap fails closed instead of being repaired" {
  # The absent-vs-invalid split cannot use `jq -r '.round_cap // "absent"'`. `//` is jq's
  # ALTERNATIVE operator: it fires on null and on false as well as on a missing key, and it cannot
  # tell a stored literal "absent" from a missing one -- so those three values would read as absent
  # and be silently repaired to the default, rewriting the persisted value. Presence is read as its
  # own boolean, with no in-band sentinel at all (any sentinel string a state file could itself
  # contain reopens the hole, and a NUL one is impossible because command substitution strips NULs).
  for bad in '"absent"' 'false' 'null' '0' '"bad"'; do
    base_state 2 | jq --argjson rc "${bad}" '.round_cap = $rc' > "${state_file}"
    before="$(cat "${state_file}")"
    make_gh "${H}"
    run "${SCRIPT}" o r 7 "${state_file}"
    [ "${status}" -eq 2 ] || { echo "round_cap=${bad} exited ${status}, expected 2"; false; }
    [[ "${output}" == *"GATE_ERROR source=state"* ]] || { echo "round_cap=${bad}: ${output}"; false; }
    [[ "${output}" == *"round_cap is not a valid integer >= 1"* ]]
    # and the persisted value must be untouched, not rewritten to the default
    [ "$(cat "${state_file}")" = "${before}" ] || { echo "round_cap=${bad}: state file was rewritten"; false; }
  done
}

# section <n> -- a Copilot-shaped Previously missed section with <n> Low-severity findings.
section() {
  python3 -c '
import sys
n = int(sys.argv[1])
item = ("<details>\n<summary><picture><img src=\"y\" alt=\"Low severity\"></picture> Finding {k}"
        "</summary>\n\n`docs/a.md:{k}`\n\nBody {k}.\n</details>")
head = ("<details>\n<summary><strong>Previously missed ({n})</strong></summary>\n\n"
        "In code that has not changed since last review\n\n").format(n=n)
print(head + "\n\n".join(item.format(k=k) for k in range(1, n + 1)) + "\n</details>", end="")
' "$1"
}

@test "NOT_CONVERGED reason=previously_missed: an overview-only finding blocks convergence" {
  # Copilot lists findings in unchanged code under the overview's Previously missed section with no
  # inline thread, so the round's packet is empty while the finding is still open.
  base_state 2 | jq '.baseline = 105' > "${state_file}"
  body="### 🟢 Approval recommended
$(section 2)"
  reviews=$(jq -cn --arg h "${H}" --arg b "${body}" \
    '[[{id:105,user:{login:"copilot-pull-request-reviewer[bot]"},state:"COMMENTED",commit_id:$h,
        submitted_at:"2026-01-01T00:00:00Z",body:$b}]]')
  make_gh "${H}" "${reviews}"
  run "${SCRIPT}" --deep o r 7 "${state_file}"
  [ "${status}" -eq 1 ] || { echo "${output}"; false; }
  [[ "${output}" == *"NOT_CONVERGED reason=previously_missed head=${H} count=1 reviews=105"* ]]
  [[ "${output}" != *"TERMINATE_CONVERGED"* ]]

  # The same review without that section converges.
  reviews=$(printf '%s' "${reviews}" | jq -c '.[0][0].body = "### 🟢 Approval recommended"')
  make_gh "${H}" "${reviews}"
  run "${SCRIPT}" --deep o r 7 "${state_file}"
  [ "${status}" -eq 0 ] || { echo "${output}"; false; }
  [[ "${output}" == *"TERMINATE_CONVERGED head=${H}"* ]]
}

@test "NOT_CONVERGED reason=previously_missed_unprocessed: a Previously missed overview from an unprocessed review" {
  # Review 104 is below the baseline and absent from processed_reviews: its inline comments have
  # no rows.
  base_state 2 | jq '.baseline = 105' > "${state_file}"
  reviews=$(jq -cn --arg h "${H}" --arg b "$(section 1)" \
    '[[{id:104,user:{login:"copilot-pull-request-reviewer[bot]"},state:"COMMENTED",commit_id:$h,
        submitted_at:"2026-01-01T00:00:00Z",body:$b},
       {id:105,user:{login:"copilot-pull-request-reviewer[bot]"},state:"COMMENTED",commit_id:$h,
        submitted_at:"2026-01-01T00:01:00Z",body:"### 🟢 Approval recommended"}]]')
  make_gh "${H}" "${reviews}"
  run "${SCRIPT}" --deep o r 7 "${state_file}"
  [ "${status}" -eq 1 ] || { echo "${output}"; false; }
  [[ "${output}" == *"NOT_CONVERGED reason=previously_missed_unprocessed head=${H} reviews=104"* ]]
}

@test "a push during the gate beats a Previously missed count read for the old head" {
  # The overview count is read for the head the gate started on. A push landing before the final
  # re-read makes that count and its review ids stale, so the gate reports the head move instead.
  moved=cafe1234cafe1234cafe1234cafe1234cafe1234
  base_state 2 | jq '.baseline = 105' > "${state_file}"
  body=$(section 2)
  reviews=$(jq -cn --arg h "${H}" --arg b "${body}" \
    '[[{id:105,user:{login:"copilot-pull-request-reviewer[bot]"},state:"COMMENTED",commit_id:$h,
        submitted_at:"2026-01-01T00:00:00Z",body:$b}]]')
  make_gh "${H}" "${reviews}"
  counter="${BATS_TEST_TMPDIR}/headreads"
  : > "${counter}"
  python3 - "${BATS_TEST_TMPDIR}/bin/gh" "${H}" "${moved}" "${counter}" <<'PYEOF'
import sys
path, first, second, counter = sys.argv[1:5]
src = open(path).read()
old = '  *"pulls/7 --jq .head.sha"*) printf \'%s\' \'' + first + '\' ;;'
new = ('  *"pulls/7 --jq .head.sha"*)\n'
       '    printf x >> "' + counter + '"\n'
       '    if [ "$(wc -c < "' + counter + '")" -le 1 ]; then printf %s "' + first + '"; '
       'else printf %s "' + second + '"; fi ;;')
assert old in src, "head.sha arm not found verbatim in the stub"
open(path, "w").write(src.replace(old, new))
PYEOF
  run "${SCRIPT}" --deep o r 7 "${state_file}"
  [ "${status}" -eq 1 ] || { echo "${output}"; false; }
  [[ "${output}" == *"NOT_CONVERGED reason=head_moved_during_gate"* ]] || {
    echo "${output}"; false
  }
  [[ "${output}" != *"reason=previously_missed"* ]]
}
