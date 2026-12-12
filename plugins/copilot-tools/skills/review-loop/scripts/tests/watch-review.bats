#!/usr/bin/env bats
# One control per outcome class of watch-review.sh. gh and review-comments.sh are stubbed; the
# other sibling scripts run for real from a private copy of the scripts directory.

bats_require_minimum_version 1.5.0
load 'test_helper'

setup() {
  setup_stub_path
  scripts="${BATS_TEST_TMPDIR}/scripts"
  mkdir -p "${scripts}"
  cp "${BATS_TEST_DIRNAME}"/../*.sh "${BATS_TEST_DIRNAME}"/../*.py "${scripts}/"
  cat > "${scripts}/review-comments.sh" <<'STUB'
#!/usr/bin/env bash
printf '{"id":%s,"pull_request_review_id":%s,"path":"a.sh"}\n' "$((100 + $4))" "$4"
STUB

  repo="${BATS_TEST_TMPDIR}/repo"
  git init -q "${repo}"
  git -C "${repo}" -c user.name=t -c user.email=t@t commit -q --allow-empty -m init
  HEAD_SHA=$(git -C "${repo}" rev-parse HEAD)
  state="${BATS_TEST_TMPDIR}/state.json"
  jq -n --arg h "${HEAD_SHA}" '{schema:4, owner:"o", repo:"r", pr:1, baseline:5, round:1,
    phase:"watching", head_sha:$h, loop_start_head:$h, session_head:$h, run_id:null,
    push_base:$h, push_stack:[$h], ledger:[], processed_reviews:[], extra_commits:[],
    updated_at:"2026-01-01T00:00:00Z"}' > "${state}"

  export APPEAR_WINDOW=0 ACTIVE_WINDOW=0 REVIEW_GRACE=0 SETTLE_DELAY=0 WATCH_INTERVAL=1
  export POLL_INTERVAL=0 PR_HEAD="${HEAD_SHA}" RUN_JSON='{"workflow_runs":[]}' REVIEWS_JSON='[]'
  stub_bin gh <<'STUB'
#!/usr/bin/env bash
case "$*" in
  *pulls/1/reviews*) printf '[%s]' "${REVIEWS_JSON}" ;;
  *pulls/1*) printf 'feature/x\t%s\n' "${PR_HEAD}" ;;
  *actions/runs/*) printf '%s' "${RUN_BY_ID}" ;;
  *actions/runs*) printf '[%s]' "${RUN_JSON}" ;;
esac
STUB
}

watch() { run bash "${scripts}/watch-review.sh" "${repo}" o r 1 "${state}"; }

@test "a Copilot review and its settle-poll sibling yield one packet, each with its own comments" {
  export REVIEW_READS="${BATS_TEST_TMPDIR}/review_reads"
  export FIRST_JSON="[{\"id\":7,\"user\":{\"login\":\"copilot-pull-request-reviewer[bot]\"},\"state\":\"COMMENTED\",\"commit_id\":\"${HEAD_SHA}\",\"submitted_at\":\"2026-01-01T00:00:00Z\"}]"
  SETTLED_JSON=$(jq -c '. + [.[0] | .id = 8 | .user.login = "github-advanced-security[bot]"]' <<<"${FIRST_JSON}")
  export SETTLED_JSON
  stub_bin gh <<'STUB'
#!/usr/bin/env bash
case "$*" in
  *pulls/1/reviews*)
    if [ -e "${REVIEW_READS}" ]; then printf '[%s]' "${SETTLED_JSON}"; else printf '[%s]' "${FIRST_JSON}"; : > "${REVIEW_READS}"; fi ;;
  *pulls/1*) printf 'feature/x\t%s\n' "${PR_HEAD}" ;;
  *actions/runs*) printf '[%s]' "${RUN_JSON}" ;;
esac
STUB
  watch
  [ "${status}" -eq 0 ] || { echo "${output}"; false; }
  [ "${lines[0]}" = "baseline=5 head_sha=${HEAD_SHA} run_id=null" ]
  jq -e 'map(.id) == [7, 8] and all(.[]; .id as $r | .comments | map(.pull_request_review_id) == [$r])' \
    <<<"${lines[1]#NEW_REVIEWS=}" >/dev/null || { echo "${output}"; false; }
  [ "$(jq -r .phase "${state}")" = review-received ]
}

@test "a failed current-head run is RUN_FAILED" {
  export RUN_JSON="{\"workflow_runs\":[{\"id\":42,\"name\":\"Running Copilot Code Review\",\"status\":\"completed\",\"conclusion\":\"failure\",\"created_at\":\"2026-01-01T00:00:00Z\",\"head_sha\":\"${HEAD_SHA}\"}]}"
  watch
  [ "${status}" -eq 1 ]
  [ "${lines[1]}" = "RUN_FAILED run_id=42 conclusion=failure" ]
  [ "$(jq -r .phase "${state}")" = error ]
}

@test "an active run past the window is WATCH_TIMEOUT" {
  export RUN_JSON="{\"workflow_runs\":[{\"id\":42,\"name\":\"Running Copilot Code Review\",\"status\":\"in_progress\",\"conclusion\":null,\"created_at\":\"2026-01-01T00:00:00Z\",\"head_sha\":\"${HEAD_SHA}\"}]}"
  watch
  [ "${status}" -eq 3 ]
  [ "${lines[1]}" = "WATCH_TIMEOUT run_id=42 status=in_progress" ]
}

@test "a moved PR head is POLL_ERROR and never reaches discovery" {
  export PR_HEAD=bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb
  watch
  [ "${status}" -eq 2 ]
  [ "${lines[1]}" = "POLL_ERROR=head moved while waiting for automatic review" ]
}

@test "a persisted run_id resumes by id without branch discovery" {
  jq '.run_id = 42' "${state}" > "${state}.tmp" && mv "${state}.tmp" "${state}"
  export RUN_BY_ID="{\"id\":42,\"name\":\"Running Copilot Code Review\",\"status\":\"completed\",\"conclusion\":\"failure\",\"created_at\":\"2026-01-01T00:00:00Z\",\"head_sha\":\"${HEAD_SHA}\"}"
  export RUN_JSON="{\"workflow_runs\":[{\"id\":99,\"name\":\"Running Copilot Code Review\",\"status\":\"completed\",\"conclusion\":\"success\",\"created_at\":\"2026-01-01T00:00:00Z\",\"head_sha\":\"${HEAD_SHA}\"}]}"
  watch
  [ "${status}" -eq 1 ] || { echo "${output}"; false; }
  [ "${lines[0]}" = "baseline=5 head_sha=${HEAD_SHA} run_id=42" ]
  [ "${lines[1]}" = "RUN_FAILED run_id=42 conclusion=failure" ]
}

@test "a hung GitHub read is stopped and reported as a timed-out POLL_ERROR" {
  stub_bin gh <<'STUB'
#!/usr/bin/env bash
sleep 30
STUB
  export CALL_TIMEOUT=1
  start=${SECONDS}
  watch
  [ "${status}" -eq 2 ]
  [ "${lines[1]}" = "POLL_ERROR=gh api pulls/1 timed out after 1s" ]
  [ $((SECONDS - start)) -lt 10 ]
  [ "$(jq -r .phase "${state}")" = error ]
}

@test "a descendant that holds the read's stdout is stopped at the call timeout" {
  stub_bin gh <<'STUB'
#!/usr/bin/env bash
printf 'feature/x\t%s\n' "${PR_HEAD}"
sleep 30 &
exit 0
STUB
  export CALL_TIMEOUT=1
  start=${SECONDS}
  watch
  [ "${status}" -eq 2 ]
  [ "${lines[1]}" = "POLL_ERROR=gh api pulls/1 timed out after 1s" ]
  [ $((SECONDS - start)) -lt 10 ]
}

@test "child stderr stays out of the output and folds into the one POLL_ERROR line" {
  stub_bin gh <<'STUB'
#!/usr/bin/env bash
case "$*" in
  *pulls/1*) printf 'feature/x\t%s\n' "${PR_HEAD}" ;;
  *actions/runs*) echo 'HTTP 401: Bad credentials' >&2; exit 1 ;;
esac
STUB
  watch
  [ "${status}" -eq 2 ]
  [ "${#lines[@]}" -eq 2 ] || { echo "${output}"; false; }
  [ "${lines[1]}" = "POLL_ERROR=gh api actions/runs fetch failed for branch 'feature/x' and head '${HEAD_SHA}' (stderr: HTTP 401: Bad credentials)" ]
}

@test "a POLL_ERROR carries no stderr from an earlier call that succeeded" {
  stub_bin gh <<'STUB'
#!/usr/bin/env bash
case "$*" in
  *pulls/1/reviews*) printf '[[]]' ;;
  *pulls/1*) echo 'warning: slow response' >&2; printf 'feature/x\t%s\n' "${PR_HEAD}" ;;
  *actions/runs*) printf '[{"workflow_runs":[]}]' ;;
esac
STUB
  watch
  [ "${status}" -eq 2 ]
  [[ "${lines[1]}" == "POLL_ERROR=automatic review did not appear"* ]] || { echo "${output}"; false; }
  [[ "${lines[1]}" != *"slow response"* ]]
}

@test "an invalid state prints its violations on one POLL_ERROR line" {
  jq '.pr = "x" | .baseline = "bad"' "${state}" > "${state}.tmp" && mv "${state}.tmp" "${state}"
  watch
  [ "${status}" -eq 2 ]
  [ "${#lines[@]}" -eq 1 ] || { echo "${output}"; false; }
  [[ "${lines[0]}" == "POLL_ERROR=input state is invalid: "*"; "* ]]
}

@test "a state with no 40-hex head_sha is POLL_ERROR before any read, with no header" {
  jq '.head_sha = null' "${state}" > "${state}.tmp" && mv "${state}.tmp" "${state}"
  watch
  [ "${status}" -eq 2 ]
  [ "${#lines[@]}" -eq 1 ]
  [[ "${lines[0]}" == "POLL_ERROR=input state has no 40-hex head_sha"* ]]
  [ "$(jq -r .phase "${state}")" = watching ]
}

@test "a head that moves after the first read is POLL_ERROR before a quiet write" {
  export RUN_JSON="{\"workflow_runs\":[{\"id\":42,\"name\":\"Running Copilot Code Review\",\"status\":\"completed\",\"conclusion\":\"success\",\"created_at\":\"2026-01-01T00:00:00Z\",\"head_sha\":\"${HEAD_SHA}\"}]}"
  export PR_READS="${BATS_TEST_TMPDIR}/pr_reads"
  stub_bin gh <<'STUB'
#!/usr/bin/env bash
case "$*" in
  *pulls/1/reviews*) printf '[%s]' "${REVIEWS_JSON}" ;;
  *pulls/1*)
    if [ -e "${PR_READS}" ]; then sha=bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb; else sha="${PR_HEAD}"; : > "${PR_READS}"; fi
    printf 'feature/x\t%s\n' "${sha}" ;;
  *actions/runs/*) printf '%s' "${RUN_BY_ID}" ;;
  *actions/runs*) printf '[%s]' "${RUN_JSON}" ;;
esac
STUB
  watch
  [ "${status}" -eq 2 ]
  [ "${lines[1]}" = "POLL_ERROR=head moved while waiting for automatic review" ]
  [ "$(jq -r .phase "${state}")" = error ]
}

@test "a completed successful run with no review is NO_NEW_REVIEW" {
  export RUN_JSON="{\"workflow_runs\":[{\"id\":42,\"name\":\"Running Copilot Code Review\",\"status\":\"completed\",\"conclusion\":\"success\",\"created_at\":\"2026-01-01T00:00:00Z\",\"head_sha\":\"${HEAD_SHA}\"}]}"
  watch
  [ "${status}" -eq 0 ] || { echo "${output}"; false; }
  [ "${lines[0]}" = "baseline=5 head_sha=${HEAD_SHA} run_id=42" ]
  [ "${lines[1]}" = "NO_NEW_REVIEW evidence=completed-current-head-run" ]
  [ "$(jq -r .phase "${state}")" = quiet ]
}

@test "a cancelled watcher stops the process group of its open GitHub read" {
  export GH_PID_FILE="${BATS_TEST_TMPDIR}/gh.pid"
  stub_bin gh <<'STUB'
#!/usr/bin/env bash
echo "$$" > "${GH_PID_FILE}"
exec sleep 30
STUB
  bash "${scripts}/watch-review.sh" "${repo}" o r 1 "${state}" >/dev/null 3>&- &
  watcher=$!
  for _ in $(seq 50); do [ -s "${GH_PID_FILE}" ] && break; sleep 0.1; done
  gh_pid=$(cat "${GH_PID_FILE}")
  kill -TERM "${watcher}"
  for _ in $(seq 50); do kill -0 "${gh_pid}" 2>/dev/null || break; sleep 0.1; done
  refute kill -0 "${gh_pid}"
}
