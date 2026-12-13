#!/usr/bin/env bats
# record-monitor-conclusion.sh leaves a schema-valid state for each conclusion; a quiet
# conclusion's updated_at is a canonical ISO string, never jq's numeric `now`.

load 'test_helper'

SCRIPT="${BATS_TEST_DIRNAME}/../record-monitor-conclusion.sh"
VALIDATE="${BATS_TEST_DIRNAME}/../validate-state.sh"

setup() {
  state_file="${BATS_TEST_TMPDIR}/state.json"
  jq -n '{schema:4, owner:"o", repo:"r", pr:1, baseline:0, round:1,
          phase:"watching", error_detail:"old error"}' > "${state_file}"
}

@test "watching clears stale run state before current-head discovery" {
  jq '.run_id = 99 | .phase = "round-closed"' "${state_file}" > "${state_file}.tmp"
  mv "${state_file}.tmp" "${state_file}"
  run bash "${SCRIPT}" "${state_file}" watching
  [ "${status}" -eq 0 ]
  jq -e '.phase == "watching" and .run_id == null and .error_detail == null' \
    "${state_file}" >/dev/null
}

@test "watching records the observed current-head run id" {
  run bash "${SCRIPT}" "${state_file}" watching 42
  [ "${status}" -eq 0 ]
  [ "${output}" = "MONITOR_STATE_WRITTEN phase=watching" ]
  jq -e '.phase == "watching" and .run_id == 42 and .error_detail == null' \
    "${state_file}" >/dev/null
}

@test "quiet conclusion writes schema-valid canonical ISO updated_at" {
  run bash "${SCRIPT}" "${state_file}" quiet
  [ "${status}" -eq 0 ] || { echo "${output}"; false; }
  [ "${output}" = "MONITOR_STATE_WRITTEN phase=quiet" ]
  [ "$(jq -r '.phase' "${state_file}")" = "quiet" ]
  [ "$(jq -r '.error_detail | type' "${state_file}")" = "null" ]

  updated_at=$(jq -r '.updated_at' "${state_file}")
  canonical_utc_value_ok "${updated_at}"

  run bash "${VALIDATE}" "${state_file}"
  [ "${status}" -eq 0 ] || { echo "${output}"; false; }
  [ "${output}" = "STATE_VALID schema=4" ]
}

@test "error conclusion preserves complex detail and remains schema-valid" {
  detail=$'POLL_ERROR=quote " slash \\ newline\nsecond\t$() `ticks` 中文'

  run bash "${SCRIPT}" "${state_file}" error "${detail}"
  [ "${status}" -eq 0 ] || { echo "${output}"; false; }
  [ "${output}" = "MONITOR_STATE_WRITTEN phase=error" ]
  [ "$(jq -r '.phase' "${state_file}")" = "error" ]
  jq -e --arg detail "${detail}" '.error_detail == $detail' "${state_file}" >/dev/null

  run bash "${VALIDATE}" "${state_file}"
  [ "${status}" -eq 0 ] || { echo "${output}"; false; }
  [ "${output}" = "STATE_VALID schema=4" ]
}
