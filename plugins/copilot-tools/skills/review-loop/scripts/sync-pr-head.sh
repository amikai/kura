#!/usr/bin/env bash
#
# sync-pr-head.sh <repo-path> <owner> <repo> <pr> <state-file>
#
# Moves the checkout and the state file to the live PR head on Step 6's head-moved routes, which
# run it right after advance-round.sh: a push this loop did not make leaves head_sha and the local
# HEAD on the previous head, and watch-review.sh refuses to watch a head neither of them names.
#
# It refuses a state file whose owner/repo/pr differ from the arguments. It fetches the PR head ref
# from the checkout branch's upstream remote, requires the fetched commit to be the head the API
# reports, and fast-forwards the checkout to it. It refuses a dirty tree, a branch that is not the
# PR head ref, a round that already holds local commits (session_head is not HEAD), and a local HEAD
# that is not an ancestor of the PR head: rewriting that history is the user's call. Then one
# validated write sets head_sha and session_head to the PR head, run_id to null, phase to watching
# and error_detail to null, which is the state watch-review.sh expects.
#
# Output (one of, on stdout):
#   PR_HEAD_SYNCED head_sha=<sha> from=<sha>
#   SYNC_PR_HEAD_ERROR=<detail>
#
# Exit: 0 on success, 2 on any failure. The state file is unchanged on failure; only a failed final
# state write leaves the checkout already fast-forwarded, and its error names both heads.
# Honors GH_BIN / GIT_BIN env overrides (default gh / git) so tests can stub both.

set -uo pipefail

usage="usage: sync-pr-head.sh <repo-path> <owner> <repo> <pr> <state-file>"

fail() {
  echo "SYNC_PR_HEAD_ERROR=$1"
  exit 2
}

[ "$#" -eq 5 ] || fail "${usage}"
repo_path="$1" owner="$2" repo="$3" pr="$4" state_file="$5"
GH="${GH_BIN:-gh}"
GIT="${GIT_BIN:-git}"

script_dir=$(cd "$(dirname "${BASH_SOURCE[0]}")" >/dev/null 2>&1 && pwd) \
  || fail "could not resolve this script's own directory to locate lib.sh"
# shellcheck source=lib.sh
. "${script_dir}/lib.sh" || fail "could not source lib.sh from ${script_dir}"

github_owner_ok "${owner}" && github_repo_ok "${repo}" || fail "owner or repo is not a canonical GitHub path segment"
[[ "${pr}" =~ ^[1-9][0-9]*$ ]] || fail "pr must be a positive integer"
[ -f "${state_file}" ] || fail "state file not found: ${state_file}"
out=$(bash "${script_dir}/validate-state.sh" "${state_file}" 2>&1) && [ "${out}" = "STATE_VALID schema=4" ] \
  || fail "input state is invalid: ${out//$'\n'/; }"
jq -e --arg o "${owner}" --arg r "${repo}" --arg p "${pr}" \
    '.owner == $o and .repo == $r and (.pr | tostring) == $p' "${state_file}" >/dev/null \
  || fail "state names another owner/repo/PR than ${owner}/${repo}#${pr}"

head_facts=$("${GH}" api --hostname github.com "repos/${owner}/${repo}/pulls/${pr}" \
  --jq '[.head.ref, .head.sha, .head.repo.full_name] | @tsv') \
  || fail "failed to fetch PR head facts"
IFS=$'\t' read -r head_ref pr_head head_repo <<<"${head_facts}"
[[ "${pr_head}" =~ ^[0-9a-f]{40}$ ]] && [ -n "${head_ref}" ] \
  || fail "PR head facts incomplete: ref='${head_ref}' sha='${pr_head}'"
[ "${head_repo}" = "${owner}/${repo}" ] \
  || fail "PR head lives in ${head_repo}, not ${owner}/${repo} (fork head is out of scope by design)"

branch=$("${GIT}" -C "${repo_path}" branch --show-current 2>/dev/null) \
  || fail "could not read the current branch of ${repo_path}"
[ "${branch}" = "${head_ref}" ] || fail "checkout branch '${branch}' is not the PR head ref '${head_ref}'"
dirty=$("${GIT}" -C "${repo_path}" status --porcelain 2>&1) || fail "git status failed: ${dirty}"
[ -z "${dirty}" ] || fail "the working tree is not clean"

local_head=$("${GIT}" -C "${repo_path}" rev-parse HEAD 2>/dev/null) || fail "could not read HEAD"
session_head=$(jq -r '.session_head // empty' "${state_file}")
[ "${session_head}" = "${local_head}" ] \
  || fail "session_head ${session_head:-<none>} is not HEAD ${local_head}: this round already holds local commits"

remote=$("${GIT}" -C "${repo_path}" config --get "branch.${branch}.remote") \
  || fail "branch '${branch}' has no upstream remote to fetch the PR head from"
"${GIT}" -C "${repo_path}" fetch -q "${remote}" "${head_ref}" \
  || fail "git fetch ${remote} ${head_ref} failed"
fetched=$("${GIT}" -C "${repo_path}" rev-parse FETCH_HEAD 2>/dev/null) || fail "could not read FETCH_HEAD"
[ "${fetched}" = "${pr_head}" ] \
  || fail "the API reports PR head ${pr_head}, but fetching ${head_ref} from ${remote} found ${fetched}"

now=$(canonical_utc_now) || fail "could not read the current UTC time"

if [ "${local_head}" != "${pr_head}" ]; then
  "${GIT}" -C "${repo_path}" merge-base --is-ancestor "${local_head}" "${pr_head}" \
    || fail "local HEAD ${local_head} is not an ancestor of the PR head ${pr_head}; reconciling diverged history is the user's call"
  "${GIT}" -C "${repo_path}" merge -q --ff-only "${pr_head}" >/dev/null \
    || fail "fast-forward to ${pr_head} failed"
fi

state_write_validated "${state_file}" --arg h "${pr_head}" --arg now "${now}" \
  '.head_sha = $h | .session_head = $h | .run_id = null | .phase = "watching" | .error_detail = null | .updated_at = $now' \
  "${state_file}" \
  || fail "state write failed (${STATE_WRITE_ERROR}); the checkout is at ${pr_head} but session_head in the state is still ${local_head}: reset the checkout to ${local_head} and rerun"

echo "PR_HEAD_SYNCED head_sha=${pr_head} from=${local_head}"
