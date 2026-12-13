#!/usr/bin/env bats

load 'test_helper'

SCRIPT="${BATS_TEST_DIRNAME}/../record-decision.sh"

setup() {
  state_file="${BATS_TEST_TMPDIR}/state.json"
  A=$(printf 'a%.0s' {1..40}); B=$(printf 'b%.0s' {1..40}); C=$(printf 'c%.0s' {1..40})
  jq -n --arg A "${A}" --arg B "${B}" --arg C "${C}" '
    {schema:4,owner:"o",repo:"r",pr:7,baseline:0,round:2,phase:"review-received",
     processed_reviews:[{round:2,review_ids:[5]}],
     ledger:[
       {comment_id:11,review_id:5,round:2,source:"copilot",verdict:"defer"},
       {comment_id:12,review_id:5,round:2,source:"copilot",verdict:"accept",commits:[$A,$B,$C],
        challenger:[{commit:$A,verdict:"REFUTED"},{commit:$B,verdict:"REFUTED"},{commit:$C,verdict:"CONFIRMED"}]},
       {comment_id:13,review_id:5,round:2,source:"copilot",verdict:"accept",commits:[$A,$B,$C],
        challenger:[{commit:$A,verdict:"REFUTED"},{commit:$B,verdict:"REFUTED"}]},
       {comment_id:14,review_id:5,round:2,source:"copilot",verdict:"external-fix",external_action:"x"}]}' > "${state_file}"
}

row() { jq -c --argjson id "$1" '.ledger[] | select(.comment_id==$id)' "${state_file}"; }

@test "defer writes user_decision, verdict and reply_draft together" {
  run bash -c 'printf "%s" "Reason." | "$0" "$1" 11 defer push-back "pick two"' "${SCRIPT}" "${state_file}"
  [ "${status}" -eq 0 ]
  [ "${output}" = "DECISION_RECORDED comment_id=11 kind=defer" ]
  [ "$(row 11 | jq -c '[.verdict,.user_decision,.reply_draft]')" = '["push-back","pick two","Reason."]' ]
}

@test "defer refuses a row whose verdict is not defer" {
  before=$(cat "${state_file}")
  run "${SCRIPT}" "${state_file}" 12 defer accept x < /dev/null
  [ "${status}" -eq 2 ]
  [[ "${output}" == RECORD_DECISION_ERROR=* ]]
  [ "$(cat "${state_file}")" = "${before}" ]
}

@test "risk refuses one outstanding REFUTED commit and records two" {
  jq --arg A "${A}" --arg B "${B}" --arg C "${C}" \
    '(.ledger[] | select(.comment_id==12)).commits = [$A,$C,$B]
     | (.ledger[] | select(.comment_id==13)).commits = [$A,$B]' "${state_file}" > "${BATS_TEST_TMPDIR}/t.json"
  mv "${BATS_TEST_TMPDIR}/t.json" "${state_file}"
  before=$(cat "${state_file}")
  run "${SCRIPT}" "${state_file}" 12 risk
  [ "${status}" -eq 2 ]
  [ "$(cat "${state_file}")" = "${before}" ]
  run "${SCRIPT}" "${state_file}" 13 risk
  [ "${status}" -eq 0 ]
  [ "$(row 13 | jq -c '.risk_override')" = "[\"${A}\",\"${B}\"]" ]
  [ "$(row 12 | jq -r '.verdict')" = accept ]
  [ "$(row 13 | jq -r '.verdict')" = accept ]
}

@test "external records external_ref only on an external-fix row" {
  before=$(cat "${state_file}")
  run "${SCRIPT}" "${state_file}" 12 external "pr edit https://example.test/1"
  [ "${status}" -eq 2 ]
  [ "$(cat "${state_file}")" = "${before}" ]
  run "${SCRIPT}" "${state_file}" 14 external "pr edit https://example.test/1"
  [ "${status}" -eq 0 ]
  [ "$(row 14 | jq -r '.external_ref')" = "pr edit https://example.test/1" ]
}

@test "a validator refusal names its STATE_INVALID detail" {
  jq '(.ledger[] | select(.comment_id==11)).bogus = 1' "${state_file}" > "${BATS_TEST_TMPDIR}/t.json"
  mv "${BATS_TEST_TMPDIR}/t.json" "${state_file}"
  run "${SCRIPT}" "${state_file}" 14 external "ref"
  [ "${status}" -eq 2 ]
  [[ "${output}" == *"STATE_INVALID detail="*bogus* ]]
}

@test "risk records a superseded REFUTED commit before a CONFIRMED one" {
  D=$(printf 'd%.0s' {1..40})
  jq --arg A "${A}" --arg B "${B}" --arg C "${C}" --arg D "${D}" '(.ledger[] | select(.comment_id==13))
    |= (.commits = [$A,$C,$B,$D] | .challenger = [{commit:$A,verdict:"REFUTED"},
      {commit:$C,verdict:"CONFIRMED"},{commit:$B,verdict:"REFUTED"},{commit:$D,verdict:"REFUTED"}])' \
    "${state_file}" > "${BATS_TEST_TMPDIR}/t.json"
  mv "${BATS_TEST_TMPDIR}/t.json" "${state_file}"
  run "${SCRIPT}" "${state_file}" 13 risk
  [ "${status}" -eq 0 ]
  [ "$(row 13 | jq -c '.risk_override')" = "[\"${A}\",\"${B}\",\"${D}\"]" ]
}

@test "a ci-check row at the pause accepts risk and refuses drop" {
  jq --arg A "${A}" --arg B "${B}" --arg C "${C}" '.ledger += [{comment_id:"ci-check-9",round:2,
    source:"ci",verdict:"ci-fix",fix_hint:"f",commits:[$A,$B,$C],
    challenger:[{commit:$A,verdict:"REFUTED"},{commit:$B,verdict:"REFUTED"},{commit:$C,verdict:"CONFIRMED"}]}]' \
    "${state_file}" > "${BATS_TEST_TMPDIR}/t.json"
  mv "${BATS_TEST_TMPDIR}/t.json" "${state_file}"
  before=$(cat "${state_file}")
  run "${SCRIPT}" "${state_file}" ci-check-9 drop
  [ "${status}" -eq 2 ]
  [[ "${output}" == *"not offered on a ci row"* ]]
  [ "$(cat "${state_file}")" = "${before}" ]
  jq '(.ledger[] | select(.comment_id=="ci-check-9")).commits |= .[:2]' "${state_file}" > "${BATS_TEST_TMPDIR}/t.json"
  mv "${BATS_TEST_TMPDIR}/t.json" "${state_file}"
  run "${SCRIPT}" "${state_file}" ci-check-9 risk
  [ "${status}" -eq 0 ]
  [ "$(jq -c '.ledger[] | select(.comment_id=="ci-check-9") | .risk_override' "${state_file}")" = "[\"${A}\",\"${B}\"]" ]
}

@test "drop refuses a rework row that never reached the double-REFUTED pause" {
  jq --arg A "${A}" --arg C "${C}" '(.ledger[] | select(.comment_id==12)) |= (.commits = [$A,$C]
    | .challenger = [{commit:$A,verdict:"REFUTED"},{commit:$C,verdict:"CONFIRMED"}])' \
    "${state_file}" > "${BATS_TEST_TMPDIR}/t.json"
  mv "${BATS_TEST_TMPDIR}/t.json" "${state_file}"
  before=$(cat "${state_file}")
  run "${SCRIPT}" "${state_file}" 12 drop
  [ "${status}" -eq 2 ]
  [ "$(cat "${state_file}")" = "${before}" ]
}

@test "drop refuses while a revert is unchallenged and records push-back once all are CONFIRMED" {
  jq --arg B "${B}" --arg C "${C}" '
    (.ledger[] | select(.comment_id==13)) |= (.commits = ["'"${A}"'", $B, "'"$(printf 'd%.0s' {1..40})"'", $C]
      | .challenger += [{commit:$C,verdict:"CONFIRMED"}])' "${state_file}" > "${BATS_TEST_TMPDIR}/t.json"
  mv "${BATS_TEST_TMPDIR}/t.json" "${state_file}"
  before=$(cat "${state_file}")
  run "${SCRIPT}" "${state_file}" 13 drop
  [ "${status}" -eq 2 ]
  [ "$(cat "${state_file}")" = "${before}" ]
  jq --arg D "$(printf 'd%.0s' {1..40})" '(.ledger[] | select(.comment_id==13)).challenger += [{commit:$D,verdict:"CONFIRMED"}]' \
    "${state_file}" > "${BATS_TEST_TMPDIR}/t.json"
  mv "${BATS_TEST_TMPDIR}/t.json" "${state_file}"
  before=$(cat "${state_file}")
  run "${SCRIPT}" "${state_file}" 13 drop < /dev/null
  [ "${status}" -eq 2 ]
  [ "$(cat "${state_file}")" = "${before}" ]
  run bash -c 'printf "%s" "Reverted." | "$0" "$1" 13 drop' "${SCRIPT}" "${state_file}"
  [ "${status}" -eq 0 ]
  [ "$(row 13 | jq -c '[.verdict,.reply_draft]')" = '["push-back","Reverted."]' ]
}
