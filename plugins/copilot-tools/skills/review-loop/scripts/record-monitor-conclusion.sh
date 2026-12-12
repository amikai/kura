#!/usr/bin/env bash
#
# record-monitor-conclusion.sh <state-file> watching [run-id]
# record-monitor-conclusion.sh <state-file> <quiet|review-received|error> [error-detail]
#
# Persists watch-review.sh's current-head run id or terminal conclusion with a canonical UTC
# updated_at. A numeric `updated_at` (jq's `now`) violates the state schema and leaves every later
# validate-state.sh caller unable to proceed, so the timestamp is always composed here.
#
# The complete candidate is schema-validated before installation. A failed input read, clock read,
# jq write, or validation leaves the original state file untouched.
#
# Output:
#   MONITOR_STATE_WRITTEN phase=<phase>
#   MONITOR_STATE_ERROR=<detail>
#
# Exit: 0 on success, 2 on failure.

set -uo pipefail

usage="usage: record-monitor-conclusion.sh <state-file> watching [run-id] | record-monitor-conclusion.sh <state-file> <quiet|review-received|error> [error-detail]"

fail() {
  echo "MONITOR_STATE_ERROR=$1"
  exit 2
}

[ "$#" -ge 2 ] || fail "${usage}"
state_file="$1"
phase="$2"
error_detail="${3:-}"

case "${phase}" in
  watching)
    [ "$#" -le 3 ] || fail "watching accepts at most one run id"
    [ -z "${error_detail}" ] || [[ "${error_detail}" =~ ^[1-9][0-9]*$ ]] \
      || fail "watching run id must be a positive integer"
    ;;
  quiet|review-received)
    [ "$#" -eq 2 ] || fail "${phase} does not accept a detail"
    ;;
  error)
    [ "$#" -eq 3 ] && [ -n "${error_detail}" ] \
      || fail "error requires the exact non-empty monitor result as error-detail"
    ;;
  *) fail "unknown monitor conclusion '${phase}'" ;;
esac

script_dir=$(cd "$(dirname "${BASH_SOURCE[0]}")" >/dev/null 2>&1 && pwd) \
  || fail "could not resolve this script's own directory"
# shellcheck source=lib.sh
. "${script_dir}/lib.sh" || fail "could not source lib.sh from ${script_dir}"

[ -f "${state_file}" ] || fail "state file not found: ${state_file}"
if ! validation=$(bash "${script_dir}/validate-state.sh" "${state_file}" 2>&1); then
  fail "input state is invalid: ${validation}"
fi
now=$(canonical_utc_now) || fail "could not produce a canonical UTC timestamp for updated_at"
if [ "${phase}" = "error" ]; then
  detail_json=$(printf '%s' "${error_detail}" | jq -Rs '.') \
    || fail "could not encode error_detail"
else
  detail_json=null
fi

tmp_state=$(mktemp "$(dirname "${state_file}")/.record-monitor-conclusion.XXXXXX") \
  || fail "failed to create a temp file next to the state file"
trap 'rm -f "${tmp_state}"' EXIT

if [ "${phase}" = "watching" ]; then
  filter='.phase = "watching" | .run_id = $run | .error_detail = null | .updated_at = $now'
  run_id="${error_detail:-null}"
else
  filter='.phase = $phase | .error_detail = $detail | .updated_at = $now'
  run_id=null
fi
if ! jq --arg phase "${phase}" --argjson detail "${detail_json}" --argjson run "${run_id}" \
    --arg now "${now}" "${filter}" "${state_file}" > "${tmp_state}"; then
  fail "failed to write the monitor conclusion"
fi

if ! validation=$(bash "${script_dir}/validate-state.sh" "${tmp_state}" 2>&1); then
  fail "monitor conclusion produced invalid state: ${validation}"
fi
mv "${tmp_state}" "${state_file}" || fail "failed to install the monitor conclusion"

echo "MONITOR_STATE_WRITTEN phase=${phase}"
