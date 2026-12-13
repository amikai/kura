#!/usr/bin/env bash
# close-round.sh <repo-path> <owner> <repo> <pr> <state-file> <mode> <push-required|no-push>
#
# Closes one review-loop round with no model in the loop. <mode> is full-close, verification-only
# or empty-verdict. The script takes a per-PR lock, runs the stage scripts in order (push,
# reply-round, sweep and its clean-sweep backfill, CI gate), composes the return from their stdout,
# checks the result and runs close-phase.sh with <mode> as the closing mode.
#
# Crash recovery: every stage is idempotent and `phase` changes only when close-phase.sh installs
# it as the last state write. A close that stops before that install leaves `phase` as it was; a
# close that stops after it leaves the terminal phase. In both cases the same command reruns safely.
#
# Lock: `mkdir <state-dir>/.review-loop-close.<pr>.lock` before preflight. A second close for the
# same PR stops with `CLOSE_ROUND_ERROR code=locked detail=<lock path>` before any write and leaves
# the lock alone. The EXIT trap removes the lock only after this process created it. On HUP, INT or
# TERM the close lets the running stage finish, then exits, so no second close overlaps that stage.
# A lock left by SIGKILL or a machine crash is removed by hand with `rmdir <lock path>`.
#
# The expected head is the local HEAD: a push must land it, and every other mode measures it. A
# push-required close takes its stack from pushable-stack.sh and refuses to start while an
# unconfirmed extra commit is pending, because push-round.sh would refuse that range anyway.
#
# Whether a failing check is a mechanical fix is a judgement, so it stays with the orchestrator.
# A failing gate returns `CI_FAILING head=<sha>`; the orchestrator runs `ci-gate.sh <owner> <repo>
# <sha>` for the per-check detail and log excerpts. A ci-gate.sh result whose stdout does not match
# the contract for its exit code (ci-gate.sh header) becomes CI_CHECK_ERROR, never the state the
# exit code names. A sweep-threads.sh exit 0 with a SWEEP_INCOMPLETE line, or whose last line is not
# its SWEEP_RESULT line (sweep-threads.sh header), becomes SWEEP_INCOMPLETE and runs no backfill or
# CI gate. A push-round.sh result whose stdout is not the one line its header pairs with the exit
# code, with head_sha the expected head on a success, is a `push-round` error: the push outcome is
# then unknown.
#
# stdout: the return -- one leading token line, then the push:/replies:/sweep:/ci:/summary:
# blocks -- followed by the PHASE_WRITTEN|PHASE_UNCHANGED line. On a failure the last line is
# `CLOSE_ROUND_ERROR code=<code> [detail=<...>]`.
# Exit: 0 ROUND_CLOSED; 1 any other closed token; 2 CLOSE_ROUND_ERROR.
#
# The close checks run after the return prints and before close-phase.sh: the state file validates
# as schema 4 against <repo-path>, ledger commit order included; a ROUND_CLOSED or CI_* token passes
# check-round-completion.sh; the local and PR heads are the heads the token asserts (PUSH_FAILED
# asserts the durable .head_sha); the top-level phase still equals the preflight phase; and the
# state file is byte-identical to its snapshot. Codes: locked, operation, state, incomplete,
# head-moved, state-moved, close-phase. After any error the orchestrator reruns this command.

set -uo pipefail
umask 077

GH="${GH_BIN:-gh}"
GIT="${GIT_BIN:-git}"

error() {
  if [ -n "${2:-}" ]; then
    printf 'CLOSE_ROUND_ERROR code=%s detail=%s\n' "$1" "$(printf '%s' "$2" | tr '\n' ' ')"
  else
    echo "CLOSE_ROUND_ERROR code=$1"
  fi
  exit 2
}

[ "$#" -eq 7 ] || error usage
repo_path="$1" owner="$2" repo="$3" pr="$4" state="$5" mode="$6" push_flag="$7"
# <pr> names the lock path below, so only a canonical PR number may reach it.
[[ "${pr}" =~ ^[1-9][0-9]*$ ]] || error usage
case "${mode}:${push_flag}" in
  full-close:push-required|full-close:no-push|verification-only:no-push|empty-verdict:no-push) ;;
  *) error mode ;;
esac
# The settle loop evaluates these as Bash arithmetic, which reads a leading zero as octal, so
# accept only plain decimal integers and reject anything else before the lock is taken.
[[ "${HEAD_SETTLE_POLLS:-12}" =~ ^(0|[1-9][0-9]*)$ ]] \
  && [[ "${HEAD_SETTLE_INTERVAL:-5}" =~ ^(0|[1-9][0-9]*)$ ]] \
  || error settle "HEAD_SETTLE_POLLS/HEAD_SETTLE_INTERVAL: decimal integer, no leading zero"
script_dir=$(cd -P -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P) || error operation
# shellcheck source=lib.sh
. "${script_dir}/lib.sh" || error operation
[ -f "${state}" ] && [ ! -L "${state}" ] || error state
# The state must name this owner/repo/PR: a state for another target is not authority to push here.
round=$(jq -er --arg owner "${owner}" --arg repo "${repo}" --arg pr "${pr}" '
    select(.owner == $owner and .repo == $repo and (.pr | tostring) == $pr)
    | .round | select(type=="number" and .==floor and .>0) | tostring' "${state}" 2>/dev/null) \
  || error state
expected_head=$("${GIT}" -C "${repo_path}" rev-parse HEAD 2>/dev/null) || error head
[[ "${expected_head}" =~ ^[0-9a-f]{40}$ ]] || error head

stack=()
if [ "${push_flag}" = push-required ]; then
  stack_out=$(bash "${script_dir}/pushable-stack.sh" "${repo_path}" "${state}") \
    || error pushable-stack "${stack_out}"
  excluded=$(printf '%s\n' "${stack_out}" | sed -n 's/^EXCLUDED_EXTRA_COMMITS count=\([0-9]*\)$/\1/p')
  [ "${excluded}" = 0 ] || error excluded-extra-commits "${stack_out}"
  # Shas from the PUSHABLE_STACK and OVERRIDE_MARKER blocks; push-round.sh dedupes.
  while IFS= read -r sha; do stack+=("${sha}"); done < <(printf '%s\n' "${stack_out}" | awk '
    /^PUSHABLE_STACK / || /^OVERRIDE_MARKER / { take=1; next }
    /^EXCLUDED_EXTRA_COMMITS / { take=0; next }
    take && /^[0-9a-f]{40}$/ { print }')
fi

lock="$(dirname -- "${state}")/.review-loop-close.${pr}.lock"
# Only an existing lock directory means another close holds the lock.
lock_err=$(mkdir -- "${lock}" 2>&1) || { [ -d "${lock}" ] && error locked "${lock}"; error operation "${lock_err}"; }
trap 'rm -f -- "${snapshot:-}"; rmdir -- "${lock}"' EXIT
# Bash runs these only after the running stage ends, so the lock outlives that stage.
trap 'exit 129' HUP
trap 'exit 130' INT
trap 'exit 143' TERM

preflight=$(bash "${script_dir}/clerk-dispatch-preflight.sh" "${state}" "${round}" "${mode}" "${push_flag}")
[[ "${preflight}" =~ ^CLERK_PREFLIGHT_OK\ round=[0-9]+\ phase=([a-z-]+)$ ]] || error preflight "${preflight}"
expected_phase="${BASH_REMATCH[1]}"

push_block=none reply_block=none sweep_block=none ci_block=none summary=none token=""

if [ "${push_flag}" = push-required ]; then
  push_block=$(bash "${script_dir}/push-round.sh" "${repo_path}" "${owner}" "${repo}" "${pr}" \
    "${state}" ${stack[@]+"${stack[@]}"})
  push_rc=$?
  # Only the one stdout line push-round.sh's header pairs with each exit code, naming the expected
  # head on a success, counts as that result. Any other shape leaves the push outcome unknown, so
  # the close stops.
  push_ok=false
  case "${push_rc}:${push_block}" in
    *$'\n'*) ;;
    "0:PUSHED head_sha=${expected_head} remote="*" stack="*) push_ok=true ;;
    "0:ALREADY_PUSHED head_sha=${expected_head}") push_ok=true ;;
    2:PUSH_FAILED\ detail=*) push_ok=true token="${push_block}" ;;
  esac
  [ "${push_ok}" = true ] || error push-round \
    "push-round.sh exit ${push_rc} broke its output contract: ${push_block:0:128}"
  # GitHub's PR head can lag a push, and reply-round.sh cites only commits that reach the PR head.
  # Wait a bounded time for it; a head that never settles fails reply-round.sh or the head check.
  for (( settle = 1; settle <= ${HEAD_SETTLE_POLLS:-12}; settle++ )); do
    [ -z "${token}" ] || break
    [ "$("${GH}" api --hostname github.com "repos/${owner}/${repo}/pulls/${pr}" --jq '.head.sha' \
      2>/dev/null)" != "${expected_head}" ] || break
    sleep "${HEAD_SETTLE_INTERVAL:-5}"
  done
fi

if [ -z "${token}" ] && [ "${mode}" = full-close ]; then
  # reply-round.sh derives its repository from the physical CWD.
  reply_block=$(cd -P -- "${repo_path}" && bash "${script_dir}/reply-round.sh" "${owner}" "${repo}" \
    "${pr}" "${state}") || token="REPLY_RESOLVE_ERROR detail=${reply_block}"
fi

if [ -z "${token}" ]; then
  if sweep_block=$(bash "${script_dir}/sweep-threads.sh" "${owner}" "${repo}" "${pr}" "${state}") \
     && ! grep -q '^SWEEP_INCOMPLETE detail=' <<<"${sweep_block}"; then
    # Only a last line that matches the SWEEP_RESULT contract (sweep-threads.sh header) counts.
    sweep_re='^SWEEP_RESULT unresolved=([0-9]+) total=[0-9]+ foreign=([0-9]+) foreign_human=([0-9]+)$'
    if [[ "$(printf '%s\n' "${sweep_block}" | tail -n 1)" =~ ${sweep_re} ]]; then
      counts="unresolved=${BASH_REMATCH[1]} foreign=${BASH_REMATCH[2]} foreign_human=${BASH_REMATCH[3]}"
      summary=$(bash "${script_dir}/backfill-resolved.sh" "${state}" "${round}")
    else
      seen=$(printf '%s' "${sweep_block:0:128}" | tr '\n' ' ')
      token="SWEEP_INCOMPLETE detail=sweep-threads.sh exit 0 broke its output contract: ${seen}"
    fi
  else
    token=$(grep -m 1 '^SWEEP_INCOMPLETE detail=' <<<"${sweep_block}") \
      || token="SWEEP_INCOMPLETE detail=sweep-threads.sh failed with no SWEEP_INCOMPLETE line"
  fi
fi

if [ -z "${token}" ]; then
  live_head=$("${GH}" api --hostname github.com "repos/${owner}/${repo}/pulls/${pr}" --jq '.head.sha' 2>/dev/null)
  if ! [[ "${live_head}" =~ ^[0-9a-f]{40}$ ]]; then
    token="CI_CHECK_ERROR detail=head sha re-fetch returned '${live_head:0:128}', not a 40-character sha"
  elif [ "${live_head}" != "${expected_head}" ]; then
    token="CI_CHECK_ERROR detail=head moved: expected ${expected_head}, PR head is ${live_head}"
  fi
fi

if [ -z "${token}" ]; then
  ci_block=$(bash "${script_dir}/ci-gate.sh" "${owner}" "${repo}" "${expected_head}")
  rc=$?
  # Only the stdout ci-gate.sh's header pairs with each exit code counts as that result: its fields
  # in order, a JSON array of strings in the CI_PENDING checks field, a bracketed field for each
  # CI_FAILING array, and one line per measuring result. A CI_FAILING log_excerpt can hold the text
  # of a field separator, so no suffix split isolates those arrays.
  contract_ok=false
  case "${rc}:${ci_block}" in
    "0:CI_GREEN head=${expected_head}") contract_ok=true ;;
    1:CI_PENDING\ checks=\[*\]" head=${expected_head}")
      pending_json=${ci_block#CI_PENDING checks=}
      json_string_array_ok "${pending_json% head=${expected_head}}" && contract_ok=true ;;
    2:CI_CHECK_ERROR\ detail=*) contract_ok=true ;;
    3:CI_FAILING\ failing_checks=\[*\]\ legacy_failing=\[*\]\ bad_workflow_runs=\[*\]" head=${expected_head}")
      contract_ok=true ;;
  esac
  [ "${rc}" = 2 ] || [[ "${ci_block}" != *$'\n'* ]] || contract_ok=false
  if [ "${contract_ok}" = false ]; then
    seen=$(printf '%s' "${ci_block:0:128}" | tr '\n' ' ')
    ci_block="CI_CHECK_ERROR detail=ci-gate.sh exit ${rc} broke its output contract: ${seen}"
    rc=2
  fi
  case "${rc}" in
    0)
      token="ROUND_CLOSED ${counts} ci=green head=${expected_head}"
      ;;
    3)
      # The full line can embed job logs; the orchestrator reads it from ci-gate.sh.
      ci_block="CI_FAILING head=${expected_head}"
      token="${ci_block}"
      ;;
    *) token="${ci_block}" ;;
  esac
fi

return_text=$(
  printf '%s\n' "${token}"
  for label in push replies sweep ci summary; do
    case "${label}" in
      (push) text="${push_block}" ;;
      (replies) text="${reply_block}" ;;
      (sweep) text="${sweep_block}" ;;
      (ci) text="${ci_block}" ;;
      (summary) text="${summary}" ;;
    esac
    printf '%s:\n' "${label}"
    printf '%s\n' "${text}" | sed 's/^/  /'
  done
)
printf '%s\n' "${return_text}"

word=${token%% *}
snapshot=$(mktemp "$(dirname "${state}")/.close-round.XXXXXX") || error operation
cp -- "${state}" "${snapshot}" || error operation
[ "$(bash "${script_dir}/validate-state.sh" "${state}" "${repo_path}" 2>/dev/null)" = "STATE_VALID schema=4" ] \
  || error state
jq -e --arg p "${expected_phase}" '.phase == $p' "${snapshot}" >/dev/null \
  || error state-moved
case "${word}" in
  ROUND_CLOSED|CI_*)
    completion=$(bash "${script_dir}/check-round-completion.sh" "${state}" "${round}" 2>&1) \
      || error incomplete "${completion}" ;;
esac
# PUSH_FAILED asserts that the PR head is still the durable .head_sha. .push_base is not evidence:
# push-round.sh writes it only right before `git push`, so an earlier stop leaves a previous
# round's value there. A push that landed despite the failure, or another writer's push or rewind,
# moves the PR head off .head_sha. Every other token asserts the expected head, unless the
# pre-gate head check reported a move to another sha.
head_ok() {
  [ "$("${GIT}" -C "${repo_path}" rev-parse HEAD 2>/dev/null)" = "${expected_head}" ] || return 1
  local want="${expected_head}" live
  live=$("${GH}" api --hostname github.com "repos/${owner}/${repo}/pulls/${pr}" --jq '.head.sha' 2>/dev/null) || return 1
  [[ "${live}" =~ ^[0-9a-f]{40}$ ]] || return 1
  if [ "${word}" = PUSH_FAILED ]; then
    jq -e --arg live "${live}" '.head_sha == $live' "${snapshot}" >/dev/null
    return
  fi
  [[ "${token}" =~ ^CI_CHECK_ERROR\ detail=head\ moved:\ expected\ [0-9a-f]{40},\ PR\ head\ is\ ([0-9a-f]{40})$ ]] \
    && want="${BASH_REMATCH[1]}"
  [ "${live}" = "${want}" ]
}
head_ok || error head-moved
cmp -s -- "${snapshot}" "${state}" || error state-moved
phase=$(bash "${script_dir}/close-phase.sh" "${state}" "${mode}" "${word}") || error close-phase "${phase}"
printf '%s\n' "${phase}"
[ "${word}" = ROUND_CLOSED ] || exit 1
