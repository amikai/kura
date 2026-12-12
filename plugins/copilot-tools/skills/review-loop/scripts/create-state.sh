#!/usr/bin/env bash
#
# create-state.sh <repo-path> <state-file> <owner> <repo> <pr> pending <baseline> <head-sha>
# create-state.sh <repo-path> <state-file> <owner> <repo> <pr> waiting <baseline> <head-sha> <run-id>
#
# Creates the first round's state file after init-round.sh reports INIT_PENDING_REVIEW (`pending`)
# or
# INIT_WAITING_REVIEW (`waiting`). Owner and repo are the canonical-repo.sh output. The head fields
# (head_sha, session_head, loop_start_head) are HEAD of <repo-path>, and the <head-sha> argument (the
# PR head init-round.sh reported) must equal that HEAD. `pending` starts in phase review-received, `waiting` in phase
# watching with the given run id. The ledger and processed_reviews start empty. The script refuses
# to touch an existing state file and installs the new document only after validate-state.sh
# accepts it.
#
# Output (one of, on stdout):
#   STATE_CREATED round=1 phase=<phase>
#   CREATE_STATE_ERROR=<detail>
#
# Exit: 0 on success, 2 on any validation or write failure.

set -uo pipefail
umask 077

usage="usage: create-state.sh <repo-path> <state-file> <owner> <repo> <pr> pending <baseline> <head-sha> | waiting <baseline> <head-sha> <run-id>"

fail() {
  echo "CREATE_STATE_ERROR=$1"
  exit 2
}

script_dir=$(cd "$(dirname "${BASH_SOURCE[0]}")" >/dev/null 2>&1 && pwd) \
  || fail "could not resolve this script's own directory to locate lib.sh"
# shellcheck source=lib.sh
. "${script_dir}/lib.sh" || fail "could not source lib.sh from ${script_dir}"

[ "$#" -ge 8 ] || fail "${usage}"
repo_path="$1" state_file="$2" owner="$3" repo="$4" pr="$5" mode="$6" baseline="$7"
case "${mode}:$#" in
  pending:8) phase=review-received; run_id=null ;;
  waiting:9) phase=watching; run_id="$9" ;;
  *) fail "${usage}" ;;
esac

github_owner_ok "${owner}" && github_repo_ok "${repo}" || fail "owner or repo is not a canonical GitHub path segment"
[[ "${pr}" =~ ^[1-9][0-9]*$ ]] || fail "pr must be a positive integer"
[[ "${baseline}" =~ ^(0|[1-9][0-9]*)$ ]] || fail "baseline must be a non-negative integer"
if [ "${mode}" = waiting ]; then
  [[ "${run_id}" =~ ^[1-9][0-9]*$ ]] || fail "run-id must be a positive integer"
fi
[ ! -e "${state_file}" ] && [ ! -L "${state_file}" ] || fail "state file already exists: ${state_file}"
[ -d "$(dirname -- "${state_file}")" ] || fail "state file directory does not exist: ${state_file}"

head=$(git -C "${repo_path}" rev-parse HEAD 2>/dev/null) || fail "could not read HEAD of ${repo_path}"
if [ "$8" != "${head}" ]; then
  fail "head-sha $8 does not equal HEAD ${head}"
fi

now=$(canonical_utc_now) || fail "could not read the current UTC time"
dir=$(dirname -- "${state_file}")
cand=$(mktemp "${dir}/.create-state.XXXXXX") || fail "could not create a temp file next to the state file"
trap 'rm -f -- "${cand}"' EXIT

jq -n --arg owner "${owner}" --arg repo "${repo}" --argjson pr "${pr}" --argjson baseline "${baseline}" \
    --arg phase "${phase}" --arg head "${head}" --argjson run_id "${run_id}" --arg now "${now}" '
      {schema: 4, owner: $owner, repo: $repo, pr: $pr, baseline: $baseline, round: 1, phase: $phase,
       head_sha: $head, session_head: $head, loop_start_head: $head, run_id: $run_id,
       ledger: [], processed_reviews: [], updated_at: $now}' > "${cand}" \
  || fail "could not build the state document"
out=$(bash "${script_dir}/validate-state.sh" "${cand}" 2>/dev/null) && [ "${out}" = "STATE_VALID schema=4" ] \
  || fail "the new state document failed validation: ${out}"
# mv -n never replaces a file that appeared after the check above.
[ ! -e "${state_file}" ] && mv -n "${cand}" "${state_file}" && [ ! -e "${cand}" ] \
  || fail "failed to install the state file"

echo "STATE_CREATED round=1 phase=${phase}"
