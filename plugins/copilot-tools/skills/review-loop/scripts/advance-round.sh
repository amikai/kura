#!/usr/bin/env bash
#
# advance-round.sh <repo-path> <state-file> [review-received]
#
# Starts round N+1 in the state file: round becomes round + 1 and session_head becomes HEAD of
# <repo-path>. The optional `review-received` argument also sets phase to review-received; no other
# phase value is accepted, and without the argument phase stays as it is. baseline is never touched
# (close-round-metrics.sh owns it). Refuses while a current-round row is open, by the row rules
# check-round-completion.sh applies before a close writes its phase: a defer row, a copilot or ghas
# row without both reply_posted and resolved, a followup row without a canonical issue_url, or an
# external-fix row without external_ref. It skips that script's processed_reviews requirement, which
# a quiet round with no review does not meet.
#
# Output (one of, on stdout):
#   ROUND_ADVANCED round=<n> phase=<phase>
#   ADVANCE_ROUND_ERROR=<detail>
#
# Exit: 0 on success, 2 on any validation or write failure; the state file is unchanged on failure.

set -uo pipefail
umask 077

usage="usage: advance-round.sh <repo-path> <state-file> [review-received]"

fail() {
  echo "ADVANCE_ROUND_ERROR=$1"
  exit 2
}

script_dir=$(cd "$(dirname "${BASH_SOURCE[0]}")" >/dev/null 2>&1 && pwd) \
  || fail "could not resolve this script's own directory to locate lib.sh"
# shellcheck source=lib.sh
. "${script_dir}/lib.sh" || fail "could not source lib.sh from ${script_dir}"

[ "$#" -ge 2 ] && [ "$#" -le 3 ] || fail "${usage}"
repo_path="$1" state_file="$2" phase="${3:-}"
case "${phase}" in "" | review-received) ;; *) fail "phase argument must be review-received" ;; esac

[ -f "${state_file}" ] && [ ! -L "${state_file}" ] || fail "state file not found: ${state_file}"
state_shape_ok "${state_file}" required || fail "state file is not a single JSON object with a ledger array"
jq -e '.round | type == "number" and . == floor and . > 0' "${state_file}" >/dev/null 2>&1 \
  || fail "state round must be a positive integer"
open=$(jq -r '. as $s | ("https://github.com/" + $s.owner + "/" + $s.repo + "/issues/") as $p
  | def issue_ok: type == "string" and startswith($p) and (ltrimstr($p) | test("^[1-9][0-9]*\\z"));
  [.ledger[] | select(.round == $s.round and (.verdict == "defer"
      or ((.source == "copilot" or .source == "ghas")
          and (.reply_posted != true or .resolved != true))
      or (.verdict == "followup" and ((.issue_url | issue_ok) | not))
      or (.verdict == "external-fix"
          and ((.external_ref | type == "string" and length > 0) | not))))
    | .comment_id | tostring] | join(",")' "${state_file}" 2>/dev/null) \
  || fail "could not read the current-round ledger rows"
[ -z "${open}" ] || fail "the current round still has open rows: ${open}"
head=$(git -C "${repo_path}" rev-parse HEAD 2>/dev/null) || fail "could not read HEAD of ${repo_path}"
now=$(canonical_utc_now) || fail "could not read the current UTC time"

state_write_validated "${state_file}" --arg head "${head}" --arg phase "${phase}" --arg now "${now}" '
    .round += 1 | .session_head = $head
    | if $phase != "" then .phase = $phase else . end
    | .updated_at = $now' "${state_file}" \
  || fail "failed to write the advanced state: ${STATE_WRITE_ERROR}"

echo "ROUND_ADVANCED round=$(jq -r .round "${state_file}") phase=$(jq -r .phase "${state_file}")"
