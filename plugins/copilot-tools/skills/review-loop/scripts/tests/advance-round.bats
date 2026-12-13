#!/usr/bin/env bats

load 'test_helper'

SCRIPT="${BATS_TEST_DIRNAME}/../advance-round.sh"

setup() {
  repo="${BATS_TEST_TMPDIR}/repo"
  git init -q "${repo}"
  git -C "${repo}" -c user.email=a@b -c user.name=a commit -q --allow-empty -m init
  head=$(git -C "${repo}" rev-parse HEAD)
  old=$(printf '1%.0s' {1..40})
  state_file="${BATS_TEST_TMPDIR}/state.json"
  jq -n --arg old "${old}" '{schema:4,owner:"o",repo:"r",pr:7,baseline:9,round:1,phase:"quiet",
    session_head:$old,ledger:[],processed_reviews:[]}' > "${state_file}"
}

@test "advance increments round, moves session_head and keeps phase and baseline" {
  run "${SCRIPT}" "${repo}" "${state_file}"
  [ "${status}" -eq 0 ]
  [ "${output}" = "ROUND_ADVANCED round=2 phase=quiet" ]
  [ "$(jq -c '[.round,.session_head,.baseline,.phase]' "${state_file}")" \
    = "[2,\"${head}\",9,\"quiet\"]" ]
}

@test "advance refuses a round with an open current-round row" {
  jq '.phase = "fixed"
    | .processed_reviews = [{round:1,review_ids:[5],new_comment_count:1,contract_line_delta:null}]
    | .ledger = [{comment_id:11,review_id:5,round:1,source:"copilot",verdict:"push-back",
        reply_draft:"x"}]' "${state_file}" > "${BATS_TEST_TMPDIR}/t.json"
  mv "${BATS_TEST_TMPDIR}/t.json" "${state_file}"
  before=$(cat "${state_file}")
  run "${SCRIPT}" "${repo}" "${state_file}"
  [ "${status}" -eq 2 ]
  [[ "${output}" == ADVANCE_ROUND_ERROR=*11* ]]
  [ "$(cat "${state_file}")" = "${before}" ]
  jq '.ledger = [{comment_id:12,review_id:5,round:1,source:"copilot",verdict:"followup",
      reply_draft:"x",issue_draft:{title:"t",body:"b"},reply_posted:true,resolved:true}]' \
    "${state_file}" > "${BATS_TEST_TMPDIR}/t.json"
  mv "${BATS_TEST_TMPDIR}/t.json" "${state_file}"
  before=$(cat "${state_file}")
  run "${SCRIPT}" "${repo}" "${state_file}"
  [ "${status}" -eq 2 ]
  [[ "${output}" == ADVANCE_ROUND_ERROR=*12* ]]
  [ "$(cat "${state_file}")" = "${before}" ]
}

@test "review-received sets the phase and any other phase value is refused" {
  run "${SCRIPT}" "${repo}" "${state_file}" review-received
  [ "${output}" = "ROUND_ADVANCED round=2 phase=review-received" ]
  before=$(cat "${state_file}")
  run "${SCRIPT}" "${repo}" "${state_file}" watching
  [ "${status}" -eq 2 ]
  [ "$(cat "${state_file}")" = "${before}" ]
}
