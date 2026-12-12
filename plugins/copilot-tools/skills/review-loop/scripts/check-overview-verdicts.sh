#!/usr/bin/env bash
#
# check-overview-verdicts.sh <findings-file> <verdicts-file>
#
# Checks the analyst's verdicts on Step 6's previously_missed route before Step 4 acts on one.
# <findings-file> is the `review-overview.sh --findings` JSON; <verdicts-file> is the analyst's
# return. These verdicts are not seeded, so seed-round.sh never sees them; this is their check.
# It cannot check "one verdict per item": the analyst finds the items in free text.
#
# Output (one of):
#   OVERVIEW_VERDICTS_OK verdicts=<n> fix=<n accept/refine>
#   OVERVIEW_VERDICTS_ERROR=<detail>   # one line per violation
#
# Exit: 0 on OK, 2 on a usage error, any violation or a read failure.

set -uo pipefail

usage="usage: check-overview-verdicts.sh <findings-file> <verdicts-file>"
[ "$#" -eq 2 ] || { echo "OVERVIEW_VERDICTS_ERROR=${usage}"; exit 2; }
findings_file="$1"
verdicts_file="$2"

script_dir=$(cd "$(dirname "${BASH_SOURCE[0]}")" >/dev/null 2>&1 && pwd) || {
  echo "OVERVIEW_VERDICTS_ERROR=could not resolve this script's directory"; exit 2; }
# shellcheck source=lib.sh
. "${script_dir}/lib.sh" || { echo "OVERVIEW_VERDICTS_ERROR=could not source lib.sh"; exit 2; }

fail() { echo "OVERVIEW_VERDICTS_ERROR=$1"; exit 2; }

# The same one-array form seed-round.sh uses for its packet and verdict files.
jq -se 'if length != 1 then false else (.[0] | type == "array"
        and all(.[]; type == "object" and (.id | type) == "string" and (.review_id | type) == "number")) end' \
  "${findings_file}" >/dev/null 2>&1 \
  || fail "findings file must be one review-overview.sh --findings array"
jq -se 'if length != 1 then false else (.[0] | type == "array" and all(.[]; type == "object")) end' \
  "${verdicts_file}" >/dev/null 2>&1 \
  || fail "verdicts file must contain exactly one JSON array of objects"

errors=$(jq -rn --slurpfile f "${findings_file}" --slurpfile v "${verdicts_file}" "${JQ_NONEMPTY}"'
  def evidence_ok(x): (x | type) == "array" and (x | length) > 0 and all(x[]; nonempty(.));
  ($f[0] | map({key: .id, value: .review_id}) | from_entries) as $rid
  | $v[0]
  | ([group_by(.comment_id)[] | select(length > 1) | "\(.[0].comment_id): duplicate comment_id"]),
    ([.[] | (.comment_id // "<no comment_id>" | tostring) as $id
      | ((.comment_id | type) == "string" and (.comment_id | test("^missed-[0-9]+:.+:[0-9]+(-[0-9]+)?$"))) as $shape
      | ($id | split(":")[0]) as $key
      | ( if (.verdict | IN("accept", "refine", "push-back")) | not
          then "\($id): verdict must be accept, refine or push-back" else empty end ),
        ( if $shape | not then "\($id): comment_id must be missed-<review-id>:<path>:<line>"
          elif $rid[$key] == null then "\($id): \($key) is not an id in the findings"
          elif .review_id != $rid[$key] then "\($id): review_id must be \($rid[$key])"
          else empty end ),
        ( if (.reply_draft | IN(null, "")) | not then "\($id): reply_draft must be empty" else empty end ),
        ( if (.verdict | IN("accept", "refine")) and (nonempty(.fix_hint) | not)
          then "\($id): \(.verdict) needs a non-empty fix_hint" else empty end ),
        ( if .verdict == "push-back" and ((nonempty(.rationale) and evidence_ok(.evidence)) | not)
          then "\($id): push-back needs a non-empty rationale and evidence" else empty end )])
  | .[]') || fail "could not evaluate the verdicts"

if [ -n "${errors}" ]; then
  while IFS= read -r line; do echo "OVERVIEW_VERDICTS_ERROR=${line}"; done <<<"${errors}"
  exit 2
fi

jq -r '"OVERVIEW_VERDICTS_OK verdicts=\(length) fix=\([.[] | select(.verdict | IN("accept", "refine"))] | length)"' \
  "${verdicts_file}"
