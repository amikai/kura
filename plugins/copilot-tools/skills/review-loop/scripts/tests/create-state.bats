#!/usr/bin/env bats

load 'test_helper'

SCRIPT="${BATS_TEST_DIRNAME}/../create-state.sh"

setup() {
  repo="${BATS_TEST_TMPDIR}/repo"
  git init -q "${repo}"
  git -C "${repo}" -c user.email=a@b -c user.name=a commit -q --allow-empty -m init
  head=$(git -C "${repo}" rev-parse HEAD)
  state_file="${BATS_TEST_TMPDIR}/state.json"
}

@test "pending creates a valid round-1 state at HEAD" {
  run "${SCRIPT}" "${repo}" "${state_file}" o r 7 pending 5 "${head}"
  [ "${status}" -eq 0 ]
  [ "${output}" = "STATE_CREATED round=1 phase=review-received" ]
  run bash "${BATS_TEST_DIRNAME}/../validate-state.sh" "${state_file}"
  [ "${output}" = "STATE_VALID schema=4" ]
  [ "$(jq -c '[.baseline,.round,.head_sha,.session_head,.loop_start_head,.run_id]' "${state_file}")" = "[5,1,\"${head}\",\"${head}\",\"${head}\",null]" ]
}

@test "waiting records the run id and the watching phase" {
  run "${SCRIPT}" "${repo}" "${state_file}" o r 7 waiting 5 "${head}" 99
  [ "${status}" -eq 0 ]
  [ "${output}" = "STATE_CREATED round=1 phase=watching" ]
  [ "$(jq -c '[.phase,.run_id]' "${state_file}")" = '["watching",99]' ]
}

@test "an existing state file is refused and left unchanged" {
  echo '{"keep":1}' > "${state_file}"
  run "${SCRIPT}" "${repo}" "${state_file}" o r 7 pending 5 "${head}"
  [ "${status}" -eq 2 ]
  [[ "${output}" == CREATE_STATE_ERROR=* ]]
  [ "$(cat "${state_file}")" = '{"keep":1}' ]
}

@test "pending refuses a PR head that differs from HEAD" {
  run "${SCRIPT}" "${repo}" "${state_file}" o r 7 pending 5 "$(printf 'f%.0s' {1..40})"
  [ "${status}" -eq 2 ]
  [[ "${output}" == *"does not equal HEAD"* ]]
  [ ! -e "${state_file}" ]
}

@test "waiting refuses a head-sha that differs from HEAD" {
  run "${SCRIPT}" "${repo}" "${state_file}" o r 7 waiting 5 "$(printf 'f%.0s' {1..40})" 99
  [ "${status}" -eq 2 ]
  [[ "${output}" == CREATE_STATE_ERROR=* ]]
  [ ! -e "${state_file}" ]
}
