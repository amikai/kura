#!/usr/bin/env bash
# ensure-followup-issue.sh <owner> <repo> <pr> <state-file> <comment-id>

set -uo pipefail
umask 077

comment="invalid"
body_file=""
title=""
body=""
cleanup() {
  [ -z "${body_file}" ] || rm -f -- "${body_file}" >/dev/null 2>&1
}

fail() {
  echo "FOLLOWUP_ERROR code=$1 comment=${comment}"
  exit 2
}

on_signal() {
  trap - HUP INT TERM
  fail create
}

trap cleanup EXIT
trap on_signal HUP INT TERM

[ "$#" -eq 5 ] || fail usage
owner="$1"
repo="$2"
pr="$3"
state_file="$4"
comment_arg="$5"

canonical_comment() {
  local value="$1"
  [[ "${value}" =~ ^[1-9][0-9]*$ ]]
}

canonical_comment "${comment_arg}" || fail row
comment="${comment_arg}"
[[ "${pr}" =~ ^[1-9][0-9]*$ ]] || fail usage

script_dir=$(cd -P -- "$(dirname -- "${BASH_SOURCE[0]}")" 2>/dev/null && pwd -P) || fail state
# shellcheck source=lib.sh
. "${script_dir}/lib.sh" >/dev/null 2>&1 || fail state
if ! github_owner_ok "${owner}" || ! github_repo_ok "${repo}"; then
  fail usage
fi
validator="${script_dir}/validate-state.sh"
recorder="${script_dir}/record-issue-url.sh"
[ -x "${recorder}" ] || fail record
[ -f "${state_file}" ] && [ -r "${state_file}" ] && [ ! -L "${state_file}" ] || fail state
state_shape_ok "${state_file}" || fail state
validation=$(bash "${validator}" "${state_file}" 2>/dev/null) || fail state
[ "${validation}" = "STATE_VALID schema=4" ] || fail state

binding=$(jq -er '[.owner,.repo,(.pr|tostring)] | @tsv' "${state_file}" 2>/dev/null) || fail state
IFS=$'\t' read -r state_owner state_repo state_pr <<<"${binding}"
[ "${state_owner}" = "${owner}" ] && [ "${state_repo}" = "${repo}" ] && [ "${state_pr}" = "${pr}" ] || fail state
round=$(jq -er '.round' "${state_file}" 2>/dev/null) || fail state
row=$(jq -ec --arg cid "${comment}" --argjson r "${round}" '
  [.ledger[] | select((.comment_id|tostring)==$cid and .round==$r and .verdict=="followup")]
  | select(length==1)[0]' "${state_file}" 2>/dev/null) || fail row
source=$(printf '%s' "${row}" | jq -r '.source // ""' 2>/dev/null) || fail row
case "${source}" in copilot|ghas) ;; *) fail row ;; esac

issue_url=$(printf '%s' "${row}" | jq -r 'if (.issue_url|type)=="string" then .issue_url else "" end' 2>/dev/null) || fail row
reuse=$(printf '%s' "${row}" | jq -r 'if (.issue_reuse_url|type)=="string" then .issue_reuse_url else "" end' 2>/dev/null) || fail row

if [ -z "${issue_url}" ] && [ -n "${reuse}" ]; then
  issue_url="${reuse}"
fi

if [ -z "${issue_url}" ]; then
  marker="review-loop-followup pr#${pr} comment#${comment}"
  issues=$(gh api --hostname github.com --paginate "repos/${owner}/${repo}/issues?state=all&per_page=100" 2>/dev/null) \
    || fail search
  issue_url=$(printf '%s' "${issues}" | jq -ers --arg marker "${marker}" \
      --arg prefix "https://github.com/${owner}/${repo}/issues/" '
    if length==0 or any(.[]; type!="array") then error("invalid pages") else
      [.[][] | select(has("pull_request")|not)
        | select((.body|type)=="string" and
          ((.body|split("\n")) as $lines
           | (($lines[-1]==$marker) or (($lines[-1]=="") and ($lines[-2]==$marker)))))]
      | if length==0 then ""
        elif all(.[]; (.number | type=="number" and .>0 and .==floor)
          and .html_url==($prefix+(.number|tostring))) then .[0].html_url
        else error("invalid matching issue") end
    end' 2>/dev/null) || fail search
  if [ -z "${issue_url}" ]; then
    # Published text is English (references/writing-style.md); only the create path publishes it.
    printf '%s' "${row}" | jq -e "${JQ_ENGLISH}"' english(.issue_draft.title) and english(.issue_draft.body)' \
      >/dev/null 2>&1 || fail row
    title_json=$(printf '%s' "${row}" | jq -ce '.issue_draft.title' 2>/dev/null) || fail row
    body_json=$(printf '%s' "${row}" | jq -ce '.issue_draft.body' 2>/dev/null) || fail row
    decode_json_string "${title_json}" title || fail row
    decode_json_string "${body_json}" body || fail row
    body_file=$(mktemp "${TMPDIR:-/tmp}/review-loop-followup-body.XXXXXX" 2>/dev/null) || fail create
    chmod 600 "${body_file}" >/dev/null 2>&1 || fail create
    {
      printf '%s' "${body}"
      printf '\n\n%s\n' "${marker}"
    } > "${body_file}" || fail create
    issue_url=$(gh issue create --repo "github.com/${owner}/${repo}" --title "${title}" --body-file "${body_file}" 2>/dev/null) \
      || fail create
    [ -n "${issue_url}" ] || fail create
  fi
fi

record_output=$("${recorder}" "${state_file}" "${comment}" "${issue_url}" 2>/dev/null)
record_status=$?
case "${record_status}:${record_output}" in
  0:"ISSUE_URL_RECORDED comment=${comment} changed=0"|0:"ISSUE_URL_RECORDED comment=${comment} changed=1") ;;
  *) fail record ;;
esac

durable=$(jq -er --arg cid "${comment}" --argjson r "${round}" \
  '.ledger[] | select((.comment_id|tostring)==$cid and .round==$r) | .issue_url | select(type=="string" and length>0)' \
  "${state_file}" 2>/dev/null) || fail record
[ "${durable}" = "${issue_url}" ] || fail record

echo "FOLLOWUP_READY comment=${comment}"
exit 0
