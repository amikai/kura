#!/usr/bin/env bash
# check-round-completion.sh <state-data-file> <round>

set -uo pipefail

error() {
  echo "ROUND_CHECK_ERROR code=$1"
  exit 2
}

[ "$#" -eq 2 ] || error usage
state_file="$1"
round_arg="$2"
[[ "${round_arg}" =~ ^[1-9][0-9]*$ ]] || error round

script_dir=$(cd -P -- "$(dirname -- "${BASH_SOURCE[0]}")" 2>/dev/null && pwd -P) || error operation
# shellcheck source=lib.sh
. "${script_dir}/lib.sh" >/dev/null 2>&1 || error operation
[ -f "${state_file}" ] && [ -r "${state_file}" ] || error state
state_shape_ok "${state_file}" || error state
nested_shape=$(jq -r '
  ((has("processed_reviews")|not) or ((.processed_reviews|type)=="array" and all(.processed_reviews[]; type=="object")))
  and ((has("ledger")|not) or ((.ledger|type)=="array" and all(.ledger[]; type=="object")))' \
  "${state_file}" 2>/dev/null) || error operation
[ "${nested_shape}" = true ] || error state

state_round=$(jq -r 'if (.round|type)=="number" and .round==(.round|floor) and .round>0
  then (.round|tostring) else "" end' "${state_file}" 2>/dev/null) || error operation
[ -n "${state_round}" ] || error state
[ "${state_round}" = "${round_arg}" ] || error round

processed=$(jq -er --argjson r "${round_arg}" '
  if (.processed_reviews?|type)!="array" then -1 else
    [.processed_reviews[] | select(.round==$r and (.review_ids|type)=="array" and (.review_ids|length)>0)] | length
  end' "${state_file}" 2>/dev/null) || error operation
[ "${processed}" -eq 1 ] || error processed-reviews

matrix_bad=$(jq -er '
  def real_id: ((type=="number") and (.==floor) and (.>0))
    or ((type=="string") and test("^[1-9][0-9]*\\z"));
  def ci_id: (type=="string") and test("^ci-check-[1-9][0-9]*\\z");
  def analyst: IN("accept","refine","push-back","defer","followup","external-fix");
  if (.ledger?|type)!="array" then 0 else
    [.ledger[] | select(if (.source=="copilot" or .source=="ghas") then ((.comment_id|real_id) and (.verdict|analyst))
      elif .source=="ci" then ((.comment_id|ci_id) and .verdict=="ci-fix")
      else false end | not)] | length
  end' "${state_file}" 2>/dev/null) || error operation
[ "${matrix_bad}" -eq 0 ] || error matrix

validator="${script_dir}/validate-state.sh"
[ -x "${validator}" ] || error operation
validation=$(bash "${validator}" "${state_file}" 2>/dev/null)
validation_status=$?
case "${validation_status}:${validation}" in
  0:"STATE_VALID schema=4") ;;
  1:STATE_INVALID\ detail=*) error state ;;
  2:VALIDATE_ERROR=*) error operation ;;
  *) error operation ;;
esac

incomplete=$(jq -cer --argjson r "${round_arg}" '
  def canonical_url($owner;$repo):
    # The `as` binding is parenthesized on purpose: jq 1.8 parses `A and . as $u | B` as
    # `(A and .) as $u | B`, so unparenthesized `$u` is a boolean and startswith() fails with
    # "requires string inputs" for every followup row, giving ROUND_CHECK_ERROR code=operation
    # instead of a verdict for every followup-carrying round.
    ("https://github.com/"+$owner+"/"+$repo+"/issues/") as $prefix
    | (type=="string") and (. as $u
    | ($u|startswith($prefix)) and (($u|ltrimstr($prefix))|test("^[1-9][0-9]*\\z")));
  def short($s): ($s|tostring)[0:120];
  . as $state
  | [.ledger[] | select(.round==$r) | . as $row
     | ($row.comment_id|tostring) as $id
     | (if (($row.source=="copilot" or $row.source=="ghas") and
            ((.reply_posted==true)|not))
        then "comment="+short($id)+" missing=reply" else empty end),
       (if (($row.source=="copilot" or $row.source=="ghas") and (.resolved!=true))
        then "comment="+short($id)+" missing=resolve" else empty end),
       (if ($row.verdict=="followup" and (($row.issue_url|canonical_url($state.owner;$state.repo))|not))
        then "comment="+short($id)+" missing=issue_url" else empty end),
       (if ($row.verdict=="external-fix" and
            ((($row.external_ref|type)=="string" and ($row.external_ref|length)>0)|not))
        then "comment="+short($id)+" missing=external_ref" else empty end),
       (if $row.verdict=="defer" then "comment="+short($id)+" unresolved=defer" else empty end)
    ] | map(.[0:160]) | unique' "${state_file}" 2>/dev/null) || error operation

if [ "${incomplete}" = "[]" ]; then
  echo "ROUND_COMPLETE round=${round_arg}"
  exit 0
fi

echo "ROUND_INCOMPLETE=${incomplete}"
exit 1
