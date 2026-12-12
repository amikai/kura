#!/usr/bin/env bash
# reply-round.sh <owner> <repo> <pr> <state-file>
# CWD must be the physical Git top-level; commit citations are resolved locally to full SHAs.

set -uo pipefail
umask 077

GH="${GH_BIN:-gh}"
GIT="${GIT_BIN:-git}"
snapshot=""
thread_map=""
ancestor_cache=""
ancestor_candidate=""
cat_file_pid_file=""
ancestry_helper_pid=""
ancestry_launch_pending=0
pending_signal_status=""
ancestry_started=0
# shellcheck disable=SC2329  # invoked by trap
cleanup() {
  [ -z "${snapshot}" ] || rm -f -- "${snapshot}"
  [ -z "${thread_map}" ] || rm -f -- "${thread_map}"
  [ -z "${ancestor_cache}" ] || rm -f -- "${ancestor_cache}"
  [ -z "${ancestor_candidate}" ] || rm -f -- "${ancestor_candidate}"
  [ -z "${cat_file_pid_file}" ] || rm -f -- "${cat_file_pid_file}"
}
trap cleanup EXIT

cat_file_pid() {
  local value
  [ -n "${cat_file_pid_file}" ] && [ -f "${cat_file_pid_file}" ] \
    && [ ! -L "${cat_file_pid_file}" ] || return 1
  value=$(cat -- "${cat_file_pid_file}" 2>/dev/null) || return 1
  case "${value}" in
    ''|*[!0-9]*) return 1 ;;
  esac
  [ "${value}" -gt 1 ] 2>/dev/null || return 1
  printf '%s' "${value}"
}

# shellcheck disable=SC2329  # invoked by trap
handle_signal() {
  local exit_status="$1" helper="${ancestry_helper_pid}" cat_pid="" i=0 alive
  trap - HUP INT TERM
  cat_pid=$(cat_file_pid 2>/dev/null) || cat_pid=""
  [ -z "${helper}" ] || kill -TERM -- "${helper}" 2>/dev/null || true
  [ -z "${cat_pid}" ] || kill -TERM -- "-${cat_pid}" 2>/dev/null || true
  while [ "${i}" -lt 20 ]; do
    alive=0
    [ -z "${helper}" ] || { kill -0 -- "${helper}" 2>/dev/null && alive=1; }
    [ -z "${cat_pid}" ] || { kill -0 -- "-${cat_pid}" 2>/dev/null && alive=1; }
    [ "${alive}" -eq 1 ] || break
    sleep 0.1
    i=$((i + 1))
  done
  [ -z "${helper}" ] || kill -KILL -- "${helper}" 2>/dev/null || true
  [ -z "${cat_pid}" ] || kill -KILL -- "-${cat_pid}" 2>/dev/null || true
  [ -z "${helper}" ] || wait "${helper}" 2>/dev/null || true
  cleanup
  trap - EXIT
  exit "${exit_status}"
}

# shellcheck disable=SC2329  # invoked by trap
signal_dispatch() {
  local exit_status="$1"
  if [ "${ancestry_launch_pending}" -eq 1 ] && [ -z "${ancestry_helper_pid}" ]; then
    [ -n "${pending_signal_status}" ] || pending_signal_status="${exit_status}"
    return 0
  fi
  handle_signal "${exit_status}"
}
trap 'signal_dispatch 129' HUP
trap 'signal_dispatch 130' INT
trap 'signal_dispatch 143' TERM

plain_error() {
  echo "REPLY_ROUND_ERROR code=$1 comment=none"
  exit 2
}

error() {
  local code="$1" comment="${2:-none}"
  echo "REPLY_ROUND_ERROR code=${code} comment=${comment}"
  exit 2
}

child_error() {
  echo "$1"
  exit 2
}

[ "$#" -eq 4 ] || plain_error usage
owner="$1"
repo="$2"
pr="$3"
state_file="$4"
[[ "${pr}" =~ ^[1-9][0-9]*$ ]] || plain_error usage

script_dir=$(cd -P -- "$(dirname -- "${BASH_SOURCE[0]}")" 2>/dev/null && pwd -P) || plain_error operation
# shellcheck source=lib.sh
. "${script_dir}/lib.sh" >/dev/null 2>&1 || plain_error operation
if ! github_owner_ok "${owner}" || ! github_repo_ok "${repo}"; then
  error usage
fi
cwd_real=$(pwd -P 2>/dev/null) || error operation
repo_path=$("${GIT}" rev-parse --show-toplevel 2>/dev/null) || error operation
repo_real=$(cd -P -- "${repo_path}" 2>/dev/null && pwd -P) || error operation
[ "${cwd_real}" = "${repo_real}" ] || error operation
validator="${script_dir}/validate-state.sh"
ensure="${script_dir}/ensure-followup-issue.sh"
map_script="${script_dir}/thread-map.sh"
reply="${script_dir}/reply-resolve.sh"
ancestry_helper="${script_dir}/raw-commit-ancestors.py"
[ -x "${validator}" ] && [ -x "${ensure}" ] && [ -x "${map_script}" ] && [ -x "${reply}" ] \
  && [ -x "${ancestry_helper}" ] || error operation
[ -f "${state_file}" ] && [ -r "${state_file}" ] && [ ! -L "${state_file}" ] || error state
state_shape_ok "${state_file}" required false required || error state

refresh_snapshot() {
  local candidate validation status
  candidate=$(mktemp "$(dirname -- "${state_file}")/.reply-round.XXXXXX") || return 1
  cp -- "${state_file}" "${candidate}" 2>/dev/null || { rm -f -- "${candidate}"; return 1; }
  chmod 600 "${candidate}" 2>/dev/null || { rm -f -- "${candidate}"; return 1; }
  validation=$(bash "${validator}" "${candidate}" "${repo_real}" 2>/dev/null)
  status=$?
  if [ "${status}:${validation}" != "0:STATE_VALID schema=4" ]; then
    rm -f -- "${candidate}"
    return 1
  fi
  [ -z "${snapshot}" ] || rm -f -- "${snapshot}"
  snapshot="${candidate}"
}

refresh_snapshot || error state
binding=$(jq -er '[.owner,.repo,(.pr|tostring),(.round|tostring)] | @tsv' "${snapshot}" 2>/dev/null) || error state
IFS=$'\t' read -r state_owner state_repo state_pr round <<<"${binding}"
[ "${state_owner}" = "${owner}" ] && [ "${state_repo}" = "${repo}" ] && [ "${state_pr}" = "${pr}" ] || error state
[[ "${round}" =~ ^[1-9][0-9]*$ ]] || error round
processed=$(jq -er --argjson r "${round}" '[.processed_reviews[] | select(.round==$r and (.review_ids|type)=="array" and (.review_ids|length)>0)] | length' "${snapshot}" 2>/dev/null) || error state
[ "${processed}" -eq 1 ] || error round

counts=$(jq -er --argjson r "${round}" '[([.ledger[] | select(.round==$r and .verdict=="followup")]|length),([.ledger[] | select(.round==$r and (.source=="copilot" or .source=="ghas"))]|length)] | @tsv' "${snapshot}" 2>/dev/null) || error row
IFS=$'\t' read -r followups threads <<<"${counts}"

head_read() {
  "${GH}" api --hostname github.com "repos/${owner}/${repo}/pulls/${pr}" --jq '.head.sha' 2>/dev/null
}
expected_head=$(head_read) || error operation
[[ "${expected_head}" =~ ^[0-9a-f]{40}$ ]] || error operation
expected_type=$("${GIT}" --no-replace-objects -C "${repo_path}" cat-file -t \
  "${expected_head}" 2>/dev/null) || error operation
[ "${expected_type}" = commit ] || error operation

resolve_commit_ref() {
  local ref="$1" matches match_n obj_type
  [[ "${ref}" =~ ^[0-9a-f]{4,40}$ ]] || return 1
  matches=$("${GIT}" -C "${repo_path}" rev-parse --disambiguate="${ref}" 2>/dev/null) \
    || return 1
  match_n=$(printf '%s' "${matches}" | grep -c . || true)
  [ "${match_n}" -eq 1 ] || return 1
  [[ "${matches}" =~ ^[0-9a-f]{40}$ ]] || return 1
  obj_type=$("${GIT}" --no-replace-objects -C "${repo_path}" cat-file -t "${matches}" 2>/dev/null) \
    || return 1
  [ "${obj_type}" = commit ] || return 1
  printf '%s' "${matches}"
}

ensure_ancestry_cache() {
  local helper_status
  [ -z "${ancestor_cache}" ] || return 0
  [ "${ancestry_started}" -eq 0 ] || return 1
  ancestry_started=1
  ancestor_candidate=$(mktemp "${TMPDIR:-/tmp}/copilot-ancestors.XXXXXX") || return 1
  cat_file_pid_file=$(mktemp "${TMPDIR:-/tmp}/copilot-cat-file.XXXXXX") || return 1
  chmod 600 "${ancestor_candidate}" "${cat_file_pid_file}" 2>/dev/null || return 1

  ancestry_launch_pending=1
  "${ancestry_helper}" "${repo_path}" "${expected_head}" "${cat_file_pid_file}" \
    "${ancestor_candidate}" >/dev/null 2>&1 &
  ancestry_helper_pid=$!
  ancestry_launch_pending=0
  if [ -n "${pending_signal_status}" ]; then
    helper_status="${pending_signal_status}"
    pending_signal_status=""
    handle_signal "${helper_status}"
  fi
  wait "${ancestry_helper_pid}"
  helper_status=$?
  ancestry_helper_pid=""
  [ "${helper_status}" -eq 0 ] || return 1
  [ ! -s "${cat_file_pid_file}" ] || return 1
  awk -v head="${expected_head}" '
    length($0) != 40 || $0 !~ /^[0-9a-f]+$/ || seen[$0]++ { exit 1 }
    $0 == head { found=1 }
    END { if (NR == 0 || !found) exit 1 }
  ' "${ancestor_candidate}" || return 1
  ancestor_cache="${ancestor_candidate}"
  ancestor_candidate=""
}

commit_lands() {
  local candidate="$1"
  ensure_ancestry_cache || return 1
  grep -Fqx -- "${candidate}" "${ancestor_cache}"
}

followup_ids=$(jq -r --argjson r "${round}" '.ledger[] | select(.round==$r and .verdict=="followup") | .comment_id | tostring' "${snapshot}" 2>/dev/null) || error row
while IFS= read -r cid; do
  [ -z "${cid}" ] && continue
  child=$("${ensure}" "${owner}" "${repo}" "${pr}" "${state_file}" "${cid}" 2>/dev/null)
  status=$?
  if [ "${status}" -ne 0 ]; then
    [[ "${child}" =~ ^FOLLOWUP_ERROR\ code=[a-z-]+\ comment=([1-9][0-9]*|invalid)$ ]] \
      || error operation "${cid}"
    child_error "${child}"
  fi
  [ "${child}" = "FOLLOWUP_READY comment=${cid}" ] || error operation "${cid}"
  refresh_snapshot || error state "${cid}"
done <<<"${followup_ids}"

me=""
if [ "${threads}" -gt 0 ]; then
  thread_map=$(mktemp "${TMPDIR:-/tmp}/copilot-thread-map.XXXXXX") || error operation
  chmod 600 "${thread_map}" 2>/dev/null || error operation
  "${map_script}" "${owner}" "${repo}" "${pr}" >"${thread_map}" 2>/dev/null
  status=$?
  if [ "${status}" -ne 0 ]; then
    child=$(cat -- "${thread_map}" 2>/dev/null)
    [[ "${child}" == THREAD_MAP_ERROR=* ]] || error operation
    child_error "${child}"
  fi
  jq -e 'type=="object"' "${thread_map}" >/dev/null 2>&1 || error operation
  me=$("${GH}" api --hostname github.com user --jq .login 2>/dev/null) || error identity
  [[ "${me}" =~ ^[A-Za-z0-9]([A-Za-z0-9-]{0,37}[A-Za-z0-9])?(\[bot\])?$ ]] || error identity
  refresh_snapshot || error state
fi

rows=$(jq -c --argjson r "${round}" '.ledger[] | select(.round==$r and (.source=="copilot" or .source=="ghas"))' "${snapshot}" 2>/dev/null) || error row
threaded=0
while IFS= read -r row; do
  [ -z "${row}" ] && continue
  cid=$(printf '%s' "${row}" | jq -er '.comment_id | tostring' 2>/dev/null) || error row
  verdict=$(printf '%s' "${row}" | jq -er '.verdict' 2>/dev/null) || error row "${cid}"
  args=("${owner}" "${repo}" "${pr}" "${state_file}" "${cid}" --thread-map "${thread_map}" --me "${me}")
  case "${verdict}" in
    followup)
      issue_url=$(printf '%s' "${row}" | jq -er --arg owner "${owner}" --arg repo "${repo}" '
        .issue_url | select(type=="string" and test("^https://github\\.com/"+$owner+"/"+$repo+"/issues/[1-9][0-9]*$"))' 2>/dev/null) || error row "${cid}"
      args+=(--issue-url "${issue_url}")
      ;;
    external-fix)
      external_ref=$(printf '%s' "${row}" | jq -er '.external_ref | select(type=="string" and length>0)' 2>/dev/null) || error row "${cid}"
      args+=(--external-ref "${external_ref}")
      ;;
    push-back) ;;
    defer) error row "${cid}" ;;
    accept|refine)
      ordered_raw=$(printf '%s' "${row}" | jq -cer '
        (.commits // [])
        | select(length>0 and all(.[]; type=="string" and test("^[0-9a-f]{4,40}$")))' 2>/dev/null) \
        || error row "${cid}"
      challenger_raw=$(printf '%s' "${row}" | jq -cer '
        (.challenger // [])
        | select(type=="array" and all(.[]; type=="object"
          and ((.commit==null) or ((.commit|type)=="string" and (.commit|test("^[0-9a-f]{4,40}$"))))))' 2>/dev/null) \
        || error row "${cid}"
      override_raw=$(printf '%s' "${row}" | jq -cer '
        (.risk_override // null)
        | if .==null then []
          else select(type=="array" and length>0
            and all(.[]; type=="string" and test("^[0-9a-f]{4,40}$"))) end' 2>/dev/null) \
        || error row "${cid}"

      ordered='[]'
      while IFS= read -r raw; do
        [ -n "${raw}" ] || continue
        full=$(resolve_commit_ref "${raw}") || error row "${cid}"
        commit_lands "${full}" || error row "${cid}"
        ordered=$(printf '%s' "${ordered}" | jq -ce --arg sha "${full}" \
          'if index($sha)==null then .+[$sha] else . end') || error operation "${cid}"
      done < <(printf '%s' "${ordered_raw}" | jq -r '.[]')
      [ "$(printf '%s' "${ordered}" | jq 'length')" -gt 0 ] || error row "${cid}"

      challenger='[]'
      while IFS= read -r entry; do
        [ -n "${entry}" ] || continue
        is_null=$(printf '%s' "${entry}" | jq -r '.commit == null') || error operation "${cid}"
        [ "${is_null}" = true ] && continue
        raw=$(printf '%s' "${entry}" | jq -r '.commit') || error operation "${cid}"
        full=$(resolve_commit_ref "${raw}") || error row "${cid}"
        commit_lands "${full}" || error row "${cid}"
        challenger=$(printf '%s' "${challenger}" | jq -ce --argjson entry "${entry}" --arg sha "${full}" \
          '. + [($entry + {"commit":$sha})]') || error operation "${cid}"
      done < <(printf '%s' "${challenger_raw}" | jq -c '.[]')

      override='[]'
      while IFS= read -r raw; do
        [ -n "${raw}" ] || continue
        full=$(resolve_commit_ref "${raw}") || error row "${cid}"
        commit_lands "${full}" || error row "${cid}"
        override=$(printf '%s' "${override}" | jq -ce --arg sha "${full}" '.+[$sha]') \
          || error operation "${cid}"
      done < <(printf '%s' "${override_raw}" | jq -r '.[]')
      override_n=$(printf '%s' "${override}" | jq 'length') || error operation "${cid}"
      override_unique_n=$(printf '%s' "${override}" | jq 'unique|length') || error operation "${cid}"
      [ "${override_n}" -eq "${override_unique_n}" ] || error row "${cid}"

      proceeds=$(jq -ner --argjson ordered "${ordered}" --argjson challenger "${challenger}" \
        --argjson override "${override}" '
        ($ordered[-1]) as $last
        | ([$challenger[] | select(.commit==$last)] | last | .verdict // "") as $latest
        | ([ $ordered[] as $s
             | select(([$challenger[] | select(.commit==$s)] | last | .verdict // "") == "REFUTED")
             | $s ] | unique) as $refuted
        | if $latest=="CONFIRMED" then true
          elif $latest=="REFUTED" then
            (($override|length)>0
             and all($override[]; . as $s | $ordered|index($s)!=null)
             and (($override|sort)==($refuted|sort)))
          else false end') || error row "${cid}"
      [ "${proceeds}" = true ] || error row "${cid}"
      while IFS= read -r sha; do
        [ -z "${sha}" ] || args+=(--sha "${sha}")
      done < <(printf '%s' "${ordered}" | jq -r '.[]')
      ;;
    *) error row "${cid}" ;;
  esac

  child=$("${reply}" "${args[@]}" 2>/dev/null)
  status=$?
  if [ "${status}" -ne 0 ]; then
    [[ "${child}" == REPLY_RESOLVE_ERROR=* ]] || error operation "${cid}"
    child_error "${child}"
  fi
  [[ "${child}" == "REPLY_RESOLVED comment=${cid} "* ]] || error operation "${cid}"
  threaded=$((threaded + 1))
  refresh_snapshot || error state "${cid}"
done <<<"${rows}"

cmp -s -- "${snapshot}" "${state_file}" || error operation
final_head=$(head_read) || error operation
[[ "${final_head}" =~ ^[0-9a-f]{40}$ ]] || error operation
[ "${final_head}" = "${expected_head}" ] || error operation
line="REPLY_ROUND_COMPLETE round=${round} threaded=${threaded} followups=${followups}"
echo "${line}"
exit 0
