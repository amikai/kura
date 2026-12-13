#!/usr/bin/env bash
# record-issue-url.sh <state-file> <comment-id> <issue-url>

set -uo pipefail
umask 077

snapshot=""
candidate=""
comment="invalid"
interrupted=0

cleanup() {
  [ -z "${snapshot}" ] || rm -f -- "${snapshot}" >/dev/null 2>&1
  [ -z "${candidate}" ] || rm -f -- "${candidate}" >/dev/null 2>&1
}

fail() {
  local code="$1"
  [ "${interrupted}" -eq 0 ] || code=install
  echo "ISSUE_URL_ERROR code=${code} comment=${comment}"
  exit 2
}

on_signal() {
  interrupted=1
}

trap cleanup EXIT
trap on_signal HUP INT TERM

[ "$#" -eq 3 ] || fail usage
state_arg="$1"
comment_arg="$2"
issue_url="$3"

canonical_comment() {
  local value="$1"
  [[ "${value}" =~ ^[1-9][0-9]*$ ]]
}

canonical_comment "${comment_arg}" || fail usage
comment="${comment_arg}"

case "${state_arg}" in
  */*) raw_parent=${state_arg%/*}; base=${state_arg##*/}; [ -n "${raw_parent}" ] || raw_parent=/ ;;
  *) raw_parent=.; base=${state_arg} ;;
esac
[ -n "${base}" ] || fail state
[ ! -L "${state_arg}" ] || fail state
parent=$(cd -P -- "${raw_parent}" 2>/dev/null && pwd -P) || fail state
state_file="${parent}/${base}"
[ ! -L "${state_file}" ] || fail state
[ -f "${state_file}" ] && [ -r "${state_file}" ] || fail state

script_dir=$(cd -P -- "$(dirname -- "${BASH_SOURCE[0]}")" 2>/dev/null && pwd -P) || fail state
# shellcheck source=lib.sh
. "${script_dir}/lib.sh" >/dev/null 2>&1 || fail state
validator="${script_dir}/validate-state.sh"
[ -f "${validator}" ] && [ -r "${validator}" ] || fail validate

validate_state_file() {
  local path="$1" invalid_code="$2" output
  if output=$(bash "${validator}" "${path}" 2>/dev/null) \
      && [ "${output}" = "STATE_VALID schema=4" ]; then
    return 0
  fi
  case "${output}" in
    STATE_INVALID\ detail=*|VALIDATE_ERROR=*) fail "${invalid_code}" ;;
    *) fail validate ;;
  esac
}

snapshot=$(mktemp "${parent}/.record-issue-url.snapshot.XXXXXX" 2>/dev/null) || fail state
if ! cat < "${state_file}" > "${snapshot}" 2>/dev/null; then
  fail state
fi
chmod 600 "${snapshot}" >/dev/null 2>&1 || fail state
[ -f "${snapshot}" ] && [ -r "${snapshot}" ] || fail state
state_shape_ok "${snapshot}" || fail state

validate_state_file "${snapshot}" state

round=$(jq -er '.round | select(type=="number" and .==floor and .>0) | tostring' "${snapshot}" 2>/dev/null) || fail round
owner=$(jq -er '.owner | select(type=="string" and length>0)' "${snapshot}" 2>/dev/null) || fail state
repo=$(jq -er '.repo | select(type=="string" and length>0)' "${snapshot}" 2>/dev/null) || fail state
if ! github_owner_ok "${owner}" || ! github_repo_ok "${repo}"; then
  fail state
fi

all_count=$(jq -er --arg cid "${comment}" '[((.ledger // [])[]) | select((.comment_id|tostring)==$cid)] | length' "${snapshot}" 2>/dev/null) || fail row
[ "${all_count}" -gt 0 ] || fail row
current_count=$(jq -er --arg cid "${comment}" --argjson r "${round}" \
  '[((.ledger // [])[]) | select((.comment_id|tostring)==$cid and .round==$r)] | length' \
  "${snapshot}" 2>/dev/null) || fail row
[ "${current_count}" -gt 0 ] || fail round
[ "${current_count}" -eq 1 ] || fail row

row=$(jq -ec --arg cid "${comment}" --argjson r "${round}" \
  '((.ledger // [])[]) | select((.comment_id|tostring)==$cid and .round==$r)' \
  "${snapshot}" 2>/dev/null) || fail row
[ "$(printf '%s' "${row}" | jq -r '.verdict // ""' 2>/dev/null)" = followup ] || fail row
source=$(printf '%s' "${row}" | jq -r '.source // ""' 2>/dev/null) || fail row
case "${source}" in copilot|ghas) ;; *) fail row ;; esac

prefix="https://github.com/${owner}/${repo}/issues/"
case "${issue_url}" in
  "${prefix}"*) issue_number=${issue_url#"${prefix}"} ;;
  *) fail url ;;
esac
[[ "${issue_number}" =~ ^[1-9][0-9]*$ ]] || fail url
[ "${issue_url}" = "${prefix}${issue_number}" ] || fail url

reuse=$(printf '%s' "${row}" | jq -r 'if (.issue_reuse_url|type)=="string" then .issue_reuse_url else "" end' 2>/dev/null) || fail row
if [ -n "${reuse}" ] && [ "${issue_url}" != "${reuse}" ]; then
  fail url
fi
existing=$(printf '%s' "${row}" | jq -r 'if (.issue_url|type)=="string" then .issue_url else "" end' 2>/dev/null) || fail row
if [ -n "${existing}" ] && [ "${existing}" != "${issue_url}" ]; then
  fail conflict
fi

issue_response=$(gh api --hostname github.com "repos/${owner}/${repo}/issues/${issue_number}" 2>/dev/null) || fail issue
printf '%s' "${issue_response}" | jq -e -s --argjson number "${issue_number}" --arg url "${issue_url}" '
  length==1 and (.[0]|type=="object") and .[0].number==$number and .[0].state=="open"
  and .[0].html_url==$url and (.[0]|has("pull_request")|not)' >/dev/null 2>&1 || fail issue

changed=1
[ -z "${existing}" ] || changed=0
success="ISSUE_URL_RECORDED comment=${comment} changed=${changed}"
now=$(canonical_utc_now 2>/dev/null) || fail produce
candidate=$(mktemp "${parent}/.record-issue-url.candidate.XXXXXX" 2>/dev/null) || fail produce
if ! jq --arg cid "${comment}" --argjson r "${round}" --arg url "${issue_url}" \
    --arg now "${now}" '
      .ledger=[.ledger[] | if ((.comment_id|tostring)==$cid and .round==$r) then .issue_url=$url else . end]
      | .updated_at=$now' "${snapshot}" > "${candidate}" 2>/dev/null; then
  fail produce
fi
chmod 600 "${candidate}" >/dev/null 2>&1 || fail produce
[ -f "${candidate}" ] && [ -r "${candidate}" ] || fail produce
state_shape_ok "${candidate}" || fail produce

validate_state_file "${candidate}" validate

cmp -s "${state_file}" "${snapshot}" 2>/dev/null || fail concurrent-write
[ "${interrupted}" -eq 0 ] && [ "${ATOMIC_WRITE_INTERRUPTED:-0}" -eq 0 ] || fail install
# Installed candidate identity is authoritative even if mv dies after renaming.
atomic_install "${candidate}" "${state_file}" >/dev/null 2>&1 || fail install
candidate=""

echo "${success}"
exit 0
