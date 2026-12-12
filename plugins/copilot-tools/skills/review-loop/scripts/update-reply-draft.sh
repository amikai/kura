#!/usr/bin/env bash
#
# update-reply-draft.sh <state-file>
#   ({round, comment_id, reply_draft} JSON object on stdin)
#
# Replaces one stale reply draft after Step 4 has established the final landing outcome. Selection
# is bounded to one threaded row in the state file's current round. The caller decides whether the
# draft is stale; this script validates and performs only the mechanical state mutation.
#
# Output (one of, on stdout):
#   REPLY_DRAFT_UPDATED round=<n> comment_id=<id> changed=<0|1>
#   REPLY_DRAFT_ERROR=<detail>
#
# Exit: 0 on success, 2 on any validation or write failure.

set -uo pipefail

usage="usage: update-reply-draft.sh <state-file>  ({round, comment_id, reply_draft} JSON object on stdin)"
state_file="${1:?$usage}"

fail() {
  echo "REPLY_DRAFT_ERROR=$1"
  exit 2
}

script_dir=$(cd "$(dirname "${BASH_SOURCE[0]}")" >/dev/null 2>&1 && pwd) \
  || fail "could not resolve this script's own directory to locate lib.sh"
# shellcheck source=lib.sh
. "${script_dir}/lib.sh" || fail "could not source lib.sh from ${script_dir}"

[ -f "${state_file}" ] || fail "state file not found: ${state_file}"
state_shape_ok "${state_file}" required \
  || fail "state file is not a single JSON object with a ledger array: ${state_file}"

payload=$(cat)
[ -n "${payload}" ] || fail "no JSON on stdin"
printf '%s' "${payload}" | state_shape_ok - \
  || fail "stdin is not a single JSON object"

if ! printf '%s' "${payload}" | jq -e '
    (.round | type) == "number"
    and (.round == (.round | floor))
    and (.round > 0)
  ' >/dev/null 2>&1; then
  fail "payload round must be a positive integer"
fi

if ! printf '%s' "${payload}" | jq -e '
    (.comment_id | type) == "number"
    and (.comment_id == (.comment_id | floor))
    and (.comment_id > 0)
  ' >/dev/null 2>&1; then
  fail "payload comment_id must be a positive integer"
fi

jq_nonempty_field "${payload}" reply_draft \
  || fail "payload reply_draft must be a non-empty string"
printf '%s' "${payload}" | jq -e "${JQ_ENGLISH} english(.reply_draft)" >/dev/null 2>&1 \
  || fail "payload reply_draft must have no CJK characters (references/writing-style.md)"

round_json=$(printf '%s' "${payload}" | jq -c '.round') \
  || fail "could not read payload round"
comment_json=$(printf '%s' "${payload}" | jq -c '.comment_id') \
  || fail "could not read payload comment_id"
draft_json=$(printf '%s' "${payload}" | jq -c '.reply_draft') \
  || fail "could not read payload reply_draft"
comment_display=$(printf '%s' "${payload}" | jq -r '.comment_id | tostring') \
  || fail "could not render payload comment_id"

state_round=$(jq -r '
    if ((.round | type) == "number"
        and (.round == (.round | floor))
        and (.round > 0))
    then (.round | tostring)
    else empty
    end
  ' "${state_file}") || fail "could not read state round"
[ -n "${state_round}" ] || fail "state round must be a positive integer"

if ! jq -e --argjson round "${round_json}" '.round == $round' "${state_file}" \
  >/dev/null 2>&1; then
  fail "payload round $(printf '%s' "${round_json}" | jq -r '.') does not match state round ${state_round}"
fi

match_count=$(jq --argjson round "${round_json}" --argjson comment_id "${comment_json}" '
    [.ledger[] | select(.round == $round and .comment_id == $comment_id)] | length
  ' "${state_file}") || fail "could not count matching ledger rows"
[ "${match_count}" = "1" ] \
  || fail "expected exactly one current-round row for comment ${comment_display}, found ${match_count}"

source=$(jq -r --argjson round "${round_json}" --argjson comment_id "${comment_json}" '
    .ledger[] | select(.round == $round and .comment_id == $comment_id) | .source
  ' "${state_file}") || fail "could not read matching row source"
case "${source}" in
  copilot|ghas) ;;
  *) fail "matching row source must be copilot or ghas, got ${source}" ;;
esac

if jq -e --argjson round "${round_json}" --argjson comment_id "${comment_json}" \
    --argjson draft "${draft_json}" '
      .ledger[]
      | select(.round == $round and .comment_id == $comment_id)
      | .reply_draft == $draft
    ' "${state_file}" >/dev/null 2>&1; then
  echo "REPLY_DRAFT_UPDATED round=${state_round} comment_id=${comment_display} changed=0"
  exit 0
fi

now=$(date -u +%Y-%m-%dT%H:%M:%SZ) \
  || fail "could not read the current UTC time for updated_at"

tmp_state=$(mktemp "$(dirname "${state_file}")/.update-reply-draft.XXXXXX") \
  || fail "failed to create a temp file next to the state file"
trap 'rm -f "${tmp_state}"' EXIT

if ! jq --argjson round "${round_json}" --argjson comment_id "${comment_json}" \
    --argjson draft "${draft_json}" --arg now "${now}" '
      .ledger = [
        .ledger[]
        | if .round == $round and .comment_id == $comment_id
          then .reply_draft = $draft
          else .
          end
      ]
      | .updated_at = $now
    ' "${state_file}" > "${tmp_state}"; then
  fail "failed to write the replacement draft"
fi

state_shape_ok "${tmp_state}" required \
  || fail "the replacement produced an invalid or empty state file -- original left untouched"

mv "${tmp_state}" "${state_file}" || fail "failed to move updated state file into place"

echo "REPLY_DRAFT_UPDATED round=${state_round} comment_id=${comment_display} changed=1"
