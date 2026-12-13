#!/usr/bin/env bash
#
# watch-review.sh <repo-path> <owner> <repo> <pr> <state-file>
#
# Observes the ruleset-triggered Copilot review of the state file's current head and prints its
# packet. The orchestrator runs it as a background Bash task and routes on the output when the task
# exits. It never requests or retries a review: rulesets start reviews on PR creation and push.
#
# The state file already has phase="watching", the review cutoff in `baseline` and the pushed
# commit in `head_sha`; `run_id` is null or the Actions run already observed for that head. The
# live PR head and the local HEAD must both equal `head_sha`; both are checked at the start and
# again before a review-received or quiet write. Discovery runs through
# check-copilot-run.sh (branch + head while `run_id` is null, then by id); reviews come from
# poll-reviews.sh, whose review ids are the authority. A GHAS review rides in the packet but only a
# current-head review from copilot-pull-request-reviewer[bot] or copilot[bot] ends the watch. A
# review that appears before its run is observable is accepted (reviews-authoritative mode).
#
# Windows, in seconds; env overrides are for tests:
#   APPEAR_WINDOW=120  no run and no review within it is POLL_ERROR, never quiet
#   ACTIVE_WINDOW=900  an active run still without a review at this point is WATCH_TIMEOUT
#   REVIEW_GRACE=180   a successful completed run gets this long for its review to appear
#   SETTLE_DELAY=20    wait after the first Copilot review, then poll once more for siblings
#   WATCH_INTERVAL=15  sleep between passes
#   CALL_TIMEOUT=120   each GitHub-reading child call is stopped, with its process group, after this
# GH_BIN overrides gh for the PR head read; the sibling scripts are resolved from this directory.
#
# Output: first line `baseline=<id> head_sha=<sha> run_id=<id-or-null>`, then exactly one of
#   NEW_REVIEWS=<json array of {id, user, state, commit_id, submitted_at, comments}>   exit 0
#   NO_NEW_REVIEW evidence=completed-current-head-run                                  exit 0
#   RUN_FAILED run_id=<id> conclusion=<value>                                          exit 1
#   POLL_ERROR=<detail>[ (stderr: <last stderr line>)]                                exit 2
#   WATCH_TIMEOUT run_id=<id> status=<status>                                          exit 3
# A timed-out call's detail is `<call> timed out after <n>s`. Child stderr goes to a temporary
# log, never to the output. Each bounded call starts the log empty, so a POLL_ERROR carries the
# last stderr line of the latest call when that call wrote one.
# A state with no readable baseline/head prints only the POLL_ERROR line. Before printing, the
# result is written to the state file with record-monitor-conclusion.sh (`review-received`,
# `quiet`, or `error`); a failed write replaces the result with POLL_ERROR=MONITOR_STATE_ERROR=...

set -uo pipefail

usage="usage: watch-review.sh <repo-path> <owner> <repo> <pr> <state-file>"
[ "$#" -eq 5 ] || { echo "POLL_ERROR=${usage}"; exit 2; }
repo_path="$1" owner="$2" repo="$3" pr="$4" state_file="$5"

script_dir=$(cd "$(dirname "${BASH_SOURCE[0]}")" >/dev/null 2>&1 && pwd) \
  || { echo "POLL_ERROR=could not resolve this script's own directory"; exit 2; }
GH="${GH_BIN:-gh}"
appear_window="${APPEAR_WINDOW:-120}"
active_window="${ACTIVE_WINDOW:-900}"
review_grace="${REVIEW_GRACE:-180}"
settle_delay="${SETTLE_DELAY:-20}"
watch_interval="${WATCH_INTERVAL:-15}"
call_timeout="${CALL_TIMEOUT:-120}"
err_log=$(mktemp "${TMPDIR:-/tmp}/watch-review.XXXXXX") \
  || { echo "POLL_ERROR=could not create the stderr log"; exit 2; }
out_file=$(mktemp "${TMPDIR:-/tmp}/watch-review-out.XXXXXX") \
  || { rm -f "${err_log}"; echo "POLL_ERROR=could not create the call output file"; exit 2; }
trap 'rm -f "${err_log}" "${out_file}"' EXIT
# on_signal <number>: stops the GitHub call in flight (bounded kills its process group on TERM),
# then exits. The trap runs at once because bounded waits with the `wait` builtin, which a trapped
# signal interrupts; a shell blocked reading a $(...) instead defers HUP/INT/TERM until the call
# returns (bash 3.2, stock macOS), which left the call running for up to CALL_TIMEOUT.
call_pid=""
on_signal() {
  if [ -n "${call_pid}" ]; then
    kill -TERM "${call_pid}" 2>/dev/null
    wait "${call_pid}" 2>/dev/null
  fi
  exit $((128 + $1))
}
trap 'on_signal 1' HUP
trap 'on_signal 2' INT
trap 'on_signal 15' TERM
exec 2>"${err_log}"
copilot_re='^(copilot-pull-request-reviewer|copilot)\[bot\]$'

if ! validation=$(bash "${script_dir}/validate-state.sh" "${state_file}" 2>&1); then
  echo "POLL_ERROR=input state is invalid: ${validation//$'\n'/; }"
  exit 2
fi
baseline=$(jq -r '.baseline' "${state_file}")
head_sha=$(jq -r '.head_sha' "${state_file}")
run_id=$(jq -r '.run_id // "null"' "${state_file}")
[[ "${head_sha}" =~ ^[0-9a-f]{40}$ ]] \
  || { echo "POLL_ERROR=input state has no 40-hex head_sha (got '${head_sha}')"; exit 2; }

# finish <exit> <conclusion> <result>: record, then print the header and the one result line.
finish() {
  local code="$1" conclusion="$2" result="$3" recorded
  if [ "${conclusion}" = review-received ] || [ "${conclusion}" = quiet ]; then
    check_heads
    recorded=$(bash "${script_dir}/record-monitor-conclusion.sh" "${state_file}" "${conclusion}")
  else
    recorded=$(bash "${script_dir}/record-monitor-conclusion.sh" "${state_file}" error "${result}")
  fi || { result="POLL_ERROR=${recorded}"; code=2; }
  printf 'baseline=%s head_sha=%s run_id=%s\n%s\n' "${baseline}" "${head_sha}" "${run_id}" \
    "${result//$'\n'/; }"
  exit "${code}"
}
fail() {
  local last
  last=$(tail -n 1 "${err_log}")
  finish 2 error "POLL_ERROR=$1${last:+ (stderr: ${last})}"
}

# bounded <cmd...>: runs cmd in its own session, writes its stdout to ${out_file} and returns its
# status. If cmd, or any process that still holds its stdout, runs past CALL_TIMEOUT seconds,
# bounded kills cmd's process group, stops reading and exits 124 at once, so a holder outside that
# group cannot keep the call open. On HUP, INT or TERM, and within a second after its parent shell
# exits, bounded kills the group in the same way. gh api has no timeout flag and stock macOS has no
# timeout(1). Call it as a plain command, never inside $(...), and read ${out_file} afterwards:
# the helper runs in the background and is waited for, so on_signal can stop it immediately.
bounded() {
  local rc
  : >"${err_log}"
  python3 -c 'import os, signal, subprocess, sys, time
def stop(signum, frame):
    sys.exit(128 + signum)
for s in (signal.SIGHUP, signal.SIGINT, signal.SIGTERM):
    signal.signal(s, stop)
parent = os.getppid()
end = time.monotonic() + float(sys.argv[1])
p = subprocess.Popen(sys.argv[2:], start_new_session=True, stdout=subprocess.PIPE)
try:
    while True:
        try:
            out = p.communicate(timeout=min(1, max(0, end - time.monotonic())))[0]
            break
        except subprocess.TimeoutExpired:
            if time.monotonic() >= end:
                sys.exit(124)
            if os.getppid() != parent:
                sys.exit(129)
except BaseException:
    try:
        os.killpg(p.pid, signal.SIGKILL)
    except OSError:
        pass
    p.stdout.close()
    p.wait()
    raise
sys.stdout.buffer.write(out)
sys.exit(p.returncode)' "${call_timeout}" "$@" >"${out_file}" &
  call_pid=$!
  wait "${call_pid}"; rc=$?
  call_pid=""
  return "${rc}"
}

# timed_out <status> <call>: fails with the timeout detail when <status> is bounded's 124.
timed_out() { [ "$1" -ne 124 ] || fail "$2 timed out after ${call_timeout}s"; }

# check_heads: sets `branch`; fails unless the live PR head and the local HEAD equal head_sha.
check_heads() {
  local pr_head live_head local_head rc
  bounded "${GH}" api --hostname github.com "repos/${owner}/${repo}/pulls/${pr}" \
    --jq '[.head.ref, .head.sha] | @tsv'; rc=$?
  pr_head=$(<"${out_file}")
  timed_out "${rc}" "gh api pulls/${pr}"
  [ "${rc}" -eq 0 ] || fail "could not read the PR head"
  IFS=$'\t' read -r branch live_head <<<"${pr_head}"
  local_head=$(git -C "${repo_path}" rev-parse HEAD) || fail "could not read the local HEAD"
  [ -n "${branch}" ] && [ "${live_head}" = "${head_sha}" ] && [ "${local_head}" = "${head_sha}" ] \
    || fail "head moved while waiting for automatic review"
}

check_heads

# poll_set -> sets REVIEWS to the poll's current-head review array; fails on a poll error.
poll_set() {
  local out rc
  bounded env MAX_POLLS=4 bash "${script_dir}/poll-reviews.sh" "${owner}" "${repo}" \
    "${pr}" "${baseline}" "${head_sha}"; rc=$?
  out=$(<"${out_file}")
  timed_out "${rc}" poll-reviews.sh
  [ "${rc}" -eq 0 ] || fail "${out#POLL_ERROR=}"
  case "${out}" in
    NEW_REVIEWS=*) REVIEWS="${out#NEW_REVIEWS=}" ;;
    NO_NEW_REVIEW) REVIEWS='[]' ;;
    *) fail "${out#POLL_ERROR=}" ;;
  esac
}

has_copilot() {
  jq -e --arg re "${copilot_re}" 'any(.[]; .user | test($re; "i"))' <<<"$1" >/dev/null
}

run_state=none run_conclusion="" run_done_at=0
while :; do
  if [ "${run_id}" = null ]; then
    bounded bash "${script_dir}/check-copilot-run.sh" "${owner}" "${repo}" "${branch}" \
      "${head_sha}"; rc=$?
  else
    bounded bash "${script_dir}/check-copilot-run.sh" "${owner}" "${repo}" --run-id \
      "${run_id}" "${head_sha}"; rc=$?
  fi
  out=$(<"${out_file}")
  timed_out "${rc}" check-copilot-run.sh
  case "${out}" in
    NO_RUN) ;;
    RUN_ACTIVE\ *|RUN_COMPLETED\ *)
      found=${out#* id=}; found=${found%% *}
      if [ "${run_id}" = null ]; then
        recorded=$(bash "${script_dir}/record-monitor-conclusion.sh" "${state_file}" watching \
          "${found}") || fail "${recorded}"
        run_id="${found}"
      fi
      if [ "${out%% *}" = RUN_ACTIVE ]; then
        run_state=active run_status=${out##*status=}
      else
        [ "${run_state}" = finished ] || run_done_at=${SECONDS}
        run_state=finished run_conclusion=${out##*conclusion=}; run_conclusion=${run_conclusion%% *}
      fi ;;
    *) fail "${out#RUN_CHECK_ERROR=}" ;;
  esac

  poll_set
  if has_copilot "${REVIEWS}"; then
    sleep "${settle_delay}"
    first="${REVIEWS}"
    poll_set
    packet=$(jq -c --argjson a "${first}" '($a + .) | unique_by(.id)' \
      <<<"${REVIEWS}") || fail "could not union review ids"
    out='[]'
    for id in $(jq -r '.[].id' <<<"${packet}"); do
      bounded bash "${script_dir}/review-comments.sh" "${owner}" "${repo}" "${pr}" "${id}"
      rc=$?
      raw=$(<"${out_file}")
      timed_out "${rc}" review-comments.sh
      [ "${rc}" -eq 0 ] || fail "review-comments.sh failed for review ${id}"
      comments=$(jq -sc '.' <<<"${raw}") || fail "unparseable comments for review ${id}"
      out=$(jq -c --argjson id "${id}" --argjson c "${comments}" \
        '(.[] | select(.id == $id)) += {comments: $c}' <<<"${packet}" 2>/dev/null) \
        || fail "could not attach comments for review ${id}"
      packet="${out}"
    done
    finish 0 review-received "NEW_REVIEWS=${packet}"
  fi

  case "${run_state}" in
    finished)
      if [ "${run_conclusion}" != success ]; then
        finish 1 error "RUN_FAILED run_id=${run_id} conclusion=${run_conclusion}"
      elif [ $((SECONDS - run_done_at)) -ge "${review_grace}" ]; then
        finish 0 quiet "NO_NEW_REVIEW evidence=completed-current-head-run"
      fi ;;
    active)
      [ "${SECONDS}" -lt "${active_window}" ] \
        || finish 3 error "WATCH_TIMEOUT run_id=${run_id} status=${run_status}" ;;
    none)
      [ "${SECONDS}" -lt "${appear_window}" ] \
        || fail "automatic review did not appear for current head ${head_sha}; check that the repository ruleset requests Copilot review on push" ;;
  esac
  sleep "${watch_interval}"
done
