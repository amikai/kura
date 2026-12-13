#!/usr/bin/env bash
#
# check-copilot-run.sh <owner> <repo> <branch> <head-sha>
# check-copilot-run.sh [--termination-check] <owner> <repo> --run-id <id> <head-sha>
#
# Observe a "Running Copilot Code Review" Actions run. Discovery is keyed by both branch and exact
# head SHA; there is no time-only or branch-only fallback. Once discovered, callers persist the id
# and use by-id mode.
#
# Dynamic Copilot review runs carry an empty `pull_requests` array, so PR-number correlation is not
# available. The immutable commit id is the correlation key.
#
# By-id mode fetches that exact run directly
#   (`repos/<owner>/<repo>/actions/runs/<id>`), a single direct fetch instead of a filtered list
#   scan. Cheaper and unambiguous once the id is known; also the only mode watch-review.sh uses
#   once the state file holds a persisted `run_id`.
#   Fetch failure, head mismatch, or a response missing `id`/`status` surfaces as RUN_CHECK_ERROR.
#
# The run appears about 10 seconds after a push, so callers poll discovery across a short window
# before concluding NO_RUN. By-id mode has no NO_RUN outcome, since a specific run either exists
# or the fetch fails; see Output
# below). Its `updated_at` is NOT a reliable review-submission timestamp -- it has been observed
# lagging the actual review by as much as 4 minutes -- so callers must still poll the reviews API
# (poll-reviews.sh) as the authority; this script is a liveness/phase signal only, never a
# substitute for the reviews API.
#
# Output (one of):
#   RUN_ACTIVE id=<id> status=<any non-completed value, e.g. queued|in_progress|requested|waiting|pending>
#   RUN_COMPLETED id=<id> conclusion=<conclusion> [updated_at=<iso8601>]
#     updated_at is appended only with --termination-check.
#   NO_RUN                                                # branch+head discovery only
#   RUN_CHECK_ERROR=...                                   # broken check -- NEVER print NO_RUN

set -uo pipefail

usage="usage: check-copilot-run.sh <owner> <repo> <branch> <head-sha> | check-copilot-run.sh [--termination-check] <owner> <repo> --run-id <id> <head-sha>"

termination_check=false
if [ "${1:-}" = "--termination-check" ]; then
  termination_check=true
  shift
fi

owner="${1:?$usage}"
repo="${2:?$usage}"

if [ "${3:-}" = "--run-id" ]; then
  [ "$#" -eq 5 ] || { echo "RUN_CHECK_ERROR=${usage}"; exit 2; }
  run_id="${4:?$usage}"
  expected_head="${5:?$usage}"
  [[ "${expected_head}" =~ ^[0-9a-f]{40}$ ]] \
    || { echo "RUN_CHECK_ERROR=head sha must be 40 lowercase hexadecimal characters"; exit 2; }

  # Direct, checked fetch of the exact run -- no filtering, no list to scan. A 404 (bogus id) or
  # any other fetch failure surfaces here as RUN_CHECK_ERROR, distinct from a legit "found
  # nothing" -- this mode has no such concept at all (see the header note above): a named run id
  # either resolves, the fetch fails loud, or the response parses but lacks id/status -- all three
  # are RUN_CHECK_ERROR.
  if ! raw=$(gh api --hostname github.com "repos/${owner}/${repo}/actions/runs/${run_id}"); then
    echo "RUN_CHECK_ERROR=gh api actions/runs/${run_id} fetch failed"
    exit 2
  fi

  if ! latest=$(printf '%s' "${raw}" | jq -c '{id, status, conclusion, updated_at, head_sha}'); then
    echo "RUN_CHECK_ERROR=jq parse of actions/runs/${run_id} response failed"
    exit 2
  fi
  actual_head=$(printf '%s' "${latest}" | jq -r '.head_sha // empty')
  if [ "${actual_head}" != "${expected_head}" ]; then
    echo "RUN_CHECK_ERROR=actions run ${run_id} head '${actual_head}' does not match expected head '${expected_head}'"
    exit 2
  fi
else
  [ "$#" -eq 4 ] || { echo "RUN_CHECK_ERROR=${usage}"; exit 2; }
  branch="${3:?$usage}"
  expected_head="${4:?$usage}"
  if ! [[ "${expected_head}" =~ ^[0-9a-f]{40}$ ]]; then
    echo "RUN_CHECK_ERROR=head sha must be 40 lowercase hexadecimal characters"
    exit 2
  fi

  if ! raw=$(gh api --hostname github.com -X GET "repos/${owner}/${repo}/actions/runs" \
      -f actor=Copilot -f branch="${branch}" -f head_sha="${expected_head}" \
      --paginate --slurp -f per_page=100); then
    echo "RUN_CHECK_ERROR=gh api actions/runs fetch failed for branch '${branch}' and head '${expected_head}'"
    exit 2
  fi

  # The SHAPE of what came back, before anything selects out of it. `--slurp` wraps each page in
  # the outer array, so a successful call always yields at least one page carrying a
  # `workflow_runs` array -- `[]` is zero pages, which no answered request produces. Left
  # unchecked it does not even reach the empty-`latest` guard below: `[.[].workflow_runs[]] | last`
  # turns it into a legitimate-looking `null` and the run comes back NO_RUN at exit 0 (measured),
  # which is this script's one forbidden answer for a read that failed -- a broken check reported
  # as "Copilot hasn't started yet". `{}` was already a parse failure here; `[]` is the same
  # finding and must not be a different outcome.
  if ! printf '%s' "${raw}" | jq -e 'type == "array" and length > 0
        and all(.[]; (.workflow_runs | type) == "array")' >/dev/null 2>&1; then
    echo "RUN_CHECK_ERROR=actions/runs response is not one or more pages each carrying a workflow_runs array, so no run could be identified for branch '${branch}'"
    exit 2
  fi

  if ! latest=$(printf '%s' "${raw}" | jq -c --arg expected_head "${expected_head}" '
      [.[].workflow_runs[]
        | select(.name == "Running Copilot Code Review")
        | select(.head_sha == $expected_head)] as $runs
      | (($runs | map(select(.status != "completed")) | sort_by(.created_at) | last)
         // ($runs | sort_by(.created_at) | last))'); then
    echo "RUN_CHECK_ERROR=jq parse of actions/runs response failed"
    exit 2
  fi

  if [ "${latest}" = "null" ]; then
    echo "NO_RUN"
    exit 0
  fi
fi

# An EMPTY `latest` is not a jq failure, and jq does not report it as one: given empty INPUT it
# exits 0 and prints nothing at all. So a response that never arrived -- a `gh` that exits 0 with no
# body, a truncated pipe -- leaves `latest` as the empty string in BOTH modes, and the empty string
# is neither `null` (the branch mode's legitimate no-run reading, above) nor a run. Unchecked, a
# `gh` stub that prints nothing gives `RUN_ACTIVE id= status=` at exit 0, and watch-review.sh then
# waits on a run id that is the empty string. The field
# check directly below cannot catch it either -- that one compares jq's OUTPUT against the text
# `null`, and jq's output on empty input is, again, nothing.
if [ -z "${latest}" ]; then
  echo "RUN_CHECK_ERROR=the actions/runs response was empty, so no run could be identified"
  exit 2
fi

# A 200 whose body parses but lacks the fields this contract prints is a broken check, not a
# healthy in-flight run: `id=null status=null` would read as RUN_ACTIVE and the caller would keep
# waiting on a run that was never identified. `conclusion` is deliberately NOT checked -- JSON null
# there is the normal reading for every active run (see the status note below).
if [ "$(printf '%s' "${latest}" | jq -r '.id // "null"')" = "null" ] \
   || [ "$(printf '%s' "${latest}" | jq -r '.status // "null"')" = "null" ]; then
  echo "RUN_CHECK_ERROR=actions/runs response parsed but is missing id/status: ${latest}"
  exit 2
fi

id=$(printf '%s' "${latest}" | jq -r '.id')
status=$(printf '%s' "${latest}" | jq -r '.status')
conclusion=$(printf '%s' "${latest}" | jq -r '.conclusion')

# Only GitHub Actions itself can set a workflow run's `status` — so any non-`completed` value
# here (`queued`, `in_progress`, and also the less-common `requested`, `waiting`, `pending`) is a
# legal "still active" reading, never a broken one. Treating an unrecognized-but-legal status as
# RUN_CHECK_ERROR would misreport a perfectly normal in-flight run as a broken check.
if [ "${status}" = "completed" ]; then
  if [ "${termination_check}" = true ]; then
    updated_at=$(printf '%s' "${latest}" | jq -r '.updated_at // "null"')
    if ! [[ "${updated_at}" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9:]{8}Z$ ]]; then
      echo "RUN_CHECK_ERROR=completed actions run ${id} is missing a canonical updated_at: ${latest}"
      exit 2
    fi
    echo "RUN_COMPLETED id=${id} conclusion=${conclusion} updated_at=${updated_at}"
  else
    echo "RUN_COMPLETED id=${id} conclusion=${conclusion}"
  fi
else
  echo "RUN_ACTIVE id=${id} status=${status}"
fi
exit 0
