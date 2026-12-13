#!/usr/bin/env bash
#
# init-round.sh <owner> <repo> <pr> <branch>
#
# Require the active effective current-branch Copilot review-on-push rule, then classify current-head
# review evidence. Existing unprocessed reviews hydrate directly; an active or newly completed run
# enters the observe-only watch-review.sh watch; missing evidence after the bounded appearance
# window fails loudly.
#
# Output:
#   INIT_PENDING_REVIEW baseline=<n> head_sha=<sha> reviews=<comma-separated ids>
#   INIT_WAITING_REVIEW baseline=<n> head_sha=<sha> run_id=<id> status=<active|completed>
#   INIT_ERROR=<detail>
#
# Honors GH_BIN for tests.

set -uo pipefail

GH="${GH_BIN:-gh}"
SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)

usage="usage: init-round.sh <owner> <repo> <pr> <branch>"
owner="${1:?$usage}"
repo="${2:?$usage}"
pr="${3:?$usage}"
branch="${4:?$usage}"

fail() {
  echo "INIT_ERROR=$1"
  exit 2
}

canonical_script="${SCRIPT_DIR}/canonical-repo.sh"
[ -x "${canonical_script}" ] || fail "canonical-repo.sh is unavailable"
canonical=$("${canonical_script}" "${owner}" "${repo}") || fail "canonical repository read failed"
case "${canonical}" in
  "CANONICAL_REPO owner="*" repo="*) ;;
  *) fail "canonical-repo.sh returned an unexpected token" ;;
esac
canonical_owner=${canonical#CANONICAL_REPO owner=}
canonical_owner=${canonical_owner%% repo=*}
canonical_repo=${canonical##* repo=}
[ -n "${canonical_owner}" ] && [ -n "${canonical_repo}" ] \
  || fail "canonical-repo.sh returned an incomplete identity"
if [ "${owner}" != "${canonical_owner}" ] || [ "${repo}" != "${canonical_repo}" ]; then
  fail "owner/repo must use canonical GitHub casing: ${canonical_owner}/${canonical_repo}"
fi

head_sha=$("${GH}" api --hostname github.com "repos/${owner}/${repo}/pulls/${pr}" --jq '.head.sha') \
  || fail "failed to read the PR's head sha"
[[ "${head_sha}" =~ ^[0-9a-f]{40}$ ]] || fail "PR head sha is not a 40-character lowercase sha"

encoded_branch=$(jq -rn --arg branch "${branch}" '$branch | @uri') \
  || fail "could not URL-encode the PR head branch"
rules_path="repos/${owner}/${repo}/rules/branches/${encoded_branch}"
if ! effective_rules=$("${GH}" api --hostname github.com "${rules_path}"); then
  fail "AUTOMATIC_REVIEW_REQUIRED: could not read effective rules for ${branch}; grant rules read access and enable an active ruleset with Copilot code review on every push"
fi
if ! printf '%s' "${effective_rules}" | jq -e '
    type == "array" and any(.[];
      .type == "copilot_code_review" and (.parameters.review_on_push == true))
  ' >/dev/null 2>&1; then
  fail "AUTOMATIC_REVIEW_REQUIRED: ${owner}/${repo}:${branch} has no active applicable ruleset with copilot_code_review and review_on_push=true; configure one in https://github.com/${owner}/${repo}/settings/rules"
fi

# --- 1. Are there any bot reviews at all? MAX_POLLS=1 -- this is a point-in-time read, not a watch
# (the default 38 polls would sit here for ~5 minutes before reporting "none").
# stdout only: merging stderr in would prefix gh's own diagnostics onto the token line below and
# break every `case` match here. gh's stderr still reaches the caller's terminal for diagnosis.
reviews_out=$(MAX_POLLS=1 bash "${SCRIPT_DIR}/poll-reviews.sh" "${owner}" "${repo}" "${pr}" 0)
poll_rc=$?
case "${reviews_out}" in
  POLL_ERROR=*) fail "reviews read failed: ${reviews_out#POLL_ERROR=}" ;;
esac
[ "${poll_rc}" -eq 0 ] || fail "poll-reviews.sh exited ${poll_rc}: ${reviews_out}"

reviews_json="[]"
case "${reviews_out}" in
  NEW_REVIEWS=*) reviews_json="${reviews_out#NEW_REVIEWS=}" ;;
  NO_NEW_REVIEW) reviews_json="[]" ;;
  *) fail "unexpected poll-reviews.sh output: ${reviews_out}" ;;
esac

max_review_id=$(printf '%s' "${reviews_json}" | jq '[.[].id] | max // 0') \
  || fail "failed to read the review ids"

# --- 2. Published review evidence ---------------------------------------------------------------
pending='[]'
if [ "${max_review_id}" != "0" ]; then
  if ! threads_raw=$("${GH}" api --hostname github.com graphql -f query='
query($owner: String!, $repo: String!, $number: Int!, $endCursor: String) {
  repository(owner: $owner, name: $repo) {
    pullRequest(number: $number) {
      reviewThreads(first: 100, after: $endCursor) {
        pageInfo { hasNextPage endCursor }
        nodes { isResolved comments(first: 1) { nodes { databaseId } } }
      }
    }
  }
}' -F owner="${owner}" -F repo="${repo}" -F number="${pr}" --paginate --slurp); then
    fail "graphql reviewThreads read failed"
  fi
  unresolved_ids=$(printf '%s' "${threads_raw}" | jq -c     '[.[] | .data.repository.pullRequest.reviewThreads.nodes[]
      | select(.isResolved == false) | .comments.nodes[0].databaseId
      | select(. != null) | tostring]')     || fail "graphql reviewThreads response could not be parsed"

  # A current-head review with no inline comment owns no thread, yet it is the review of this head:
  # it enters as pending so Step 3's empty-verdict route closes it, instead of waiting for an
  # Actions run that GitHub may already have expired.
  commentless='[]'
  for rid in $(printf '%s' "${reviews_json}" | jq -r 'sort_by(.id)[] | .id'); do
    if ! rc_out=$(bash "${SCRIPT_DIR}/review-comments.sh" "${owner}" "${repo}" "${pr}" "${rid}"); then
      fail "review-comments.sh failed for review ${rid}"
    fi
    owns=$(printf '%s' "${rc_out}" | jq -s --argjson unres "${unresolved_ids}"       '[.[] | (.id | tostring) | select(. as $i | $unres | index($i))] | length')       || fail "failed to match review ${rid}'s comments against unresolved threads"
    if [ "${owns}" != "0" ]; then
      pending=$(printf '%s' "${pending}" | jq -c --argjson id "${rid}" '. + [$id]')         || fail "failed to record unresolved review ${rid}"
    fi
    total=$(printf '%s' "${rc_out}" | jq -s 'length')       || fail "failed to count review ${rid}'s comments"
    if [ "${total}" = "0" ]; then
      commentless=$(printf '%s' "${commentless}" | jq -c --argjson id "${rid}" '. + [$id]')         || fail "failed to record commentless review ${rid}"
    fi
  done

  current_head=$(printf '%s' "${reviews_json}" | jq -c --arg head "${head_sha}" --argjson bare "${commentless}"     '[.[] | select(.commit_id == $head and (.state == "APPROVED" or (.id as $i | any($bare[]; . == $i)))) | .id]')     || fail "failed to identify current-head approving or commentless reviews"
  pending=$(jq -nc --argjson threaded "${pending}" --argjson current "${current_head}"     '$threaded + $current | unique | sort') || fail "failed to merge pending review ids"
fi

if [ "$(printf '%s' "${pending}" | jq 'length')" != "0" ]; then
  pending_ids=$(printf '%s' "${pending}" | jq -r 'map(tostring) | join(",")')
  echo "INIT_PENDING_REVIEW baseline=${max_review_id} head_sha=${head_sha} reviews=${pending_ids}"
  exit 0
fi

# --- 3. State B/C: observe the current-head automatic run, with a bounded appearance window.
appear_polls="${INIT_APPEAR_MAX_POLLS:-6}"
appear_sleep="${INIT_APPEAR_SLEEP:-5}"
case "${appear_polls}" in ''|*[!0-9]*) fail "INIT_APPEAR_MAX_POLLS must be a positive integer" ;; esac
[ "${appear_polls}" -gt 0 ] || fail "INIT_APPEAR_MAX_POLLS must be a positive integer"

for (( attempt=1; attempt<=appear_polls; attempt++ )); do
  run_out=$(bash "${SCRIPT_DIR}/check-copilot-run.sh" "${owner}" "${repo}" "${branch}" "${head_sha}")
  case "${run_out}" in
    RUN_CHECK_ERROR=*) fail "run check failed: ${run_out#RUN_CHECK_ERROR=}" ;;
    RUN_ACTIVE*|RUN_COMPLETED*)
      run_id=$(printf '%s' "${run_out}" | sed -n 's/^RUN_[A-Z_]* id=\([0-9][0-9]*\).*/\1/p')
      [ -n "${run_id}" ] || fail "could not parse a run id out of: ${run_out}"
      case "${run_out}" in RUN_ACTIVE*) run_status=active ;; *) run_status=completed ;; esac
      echo "INIT_WAITING_REVIEW baseline=${max_review_id} head_sha=${head_sha} run_id=${run_id} status=${run_status}"
      exit 0
      ;;
    NO_RUN) ;;
    *) fail "unexpected check-copilot-run.sh output: ${run_out}" ;;
  esac

  if [ "${attempt}" -lt "${appear_polls}" ]; then
    sleep "${appear_sleep}"
  fi
done

fail "AUTOMATIC_REVIEW_REQUIRED: no current-head Copilot review or Actions run appeared after $((appear_polls * appear_sleep))s; verify the active ruleset at https://github.com/${owner}/${repo}/settings/rules and push a new commit if this PR predates it"
