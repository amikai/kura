#!/usr/bin/env bats

load 'test_helper'

SCRIPT="${BATS_TEST_DIRNAME}/../check-round-completion.sh"
LIB="${BATS_TEST_DIRNAME}/../lib.sh"

base_state() {
  state_file="${BATS_TEST_TMPDIR}/state.json"
  jq -n '{schema:4,owner:"o",repo:"r",pr:7,baseline:0,round:1,phase:"fixed",
    processed_reviews:[{round:1,review_ids:[555],new_comment_count:0,contract_line_delta:null}],
    ledger:[]}' > "${state_file}"
}

rewrite_state() {
  jq "$@" "${state_file}" > "${state_file}.t" && mv "${state_file}.t" "${state_file}"
}

run_check() {
  run "${SCRIPT}" "${state_file}" 1
}

copy_checker_sandbox() {
  local sandbox="$1"
  mkdir "${sandbox}"
  cp "${SCRIPT}" "${BATS_TEST_DIRNAME}/../lib.sh" "${sandbox}/"
  chmod +x "${sandbox}"/*.sh
}

@test "an empty ledger is complete only with one non-empty current-round processed-review entry" {
  base_state
  run_check
  [ "${status}" -eq 0 ]
  [ "${output}" = "ROUND_COMPLETE round=1" ]

  rewrite_state '.processed_reviews=[]'
  run_check
  [ "${status}" -eq 2 ]
  [ "${output}" = "ROUND_CHECK_ERROR code=processed-reviews" ]

  base_state
  rewrite_state '.processed_reviews[0].review_ids=[]'
  run_check
  [ "${status}" -eq 2 ]
  [ "${output}" = "ROUND_CHECK_ERROR code=processed-reviews" ]
}

@test "threaded rows require both reply and resolve markers" {
  base_state
  rewrite_state '.ledger=[{comment_id:1001,review_id:555,round:1,source:"copilot",verdict:"push-back",reply_draft:"no"}]'
  run_check
  [ "${status}" -eq 1 ]
  [[ "${output}" == 'ROUND_INCOMPLETE='*'reply'* ]]
  [[ "${output}" == *'resolve'* ]]

  rewrite_state '.ledger[0].reply_posted=true|.ledger[0].resolved=true'
  run_check
  [ "${status}" -eq 0 ]
}

@test "a followup is complete with a canonical issue_url and no other evidence" {
  base_state
  rewrite_state '.ledger=[{comment_id:1001,review_id:555,round:1,source:"copilot",verdict:"followup",
    reply_draft:"track",issue_draft:{title:"t",body:"b"},reply_posted:true,resolved:true}]'
  run_check
  [ "${status}" -eq 1 ]
  [[ "${output}" == *issue_url* ]]

  rewrite_state '.ledger[0].issue_url="https://github.com/o/r/issues/42"'
  run_check
  [ "${status}" -eq 0 ]
  [ "${output}" = "ROUND_COMPLETE round=1" ]
  [[ "${output}" != *receipt* ]]
}

@test "an unresolved defer is incomplete, never an error or a close" {
  base_state
  rewrite_state '.ledger=[{comment_id:1001,review_id:555,round:1,source:"copilot",verdict:"defer"}]'
  run_check
  [ "${status}" -eq 1 ]
  [[ "${output}" == *defer* ]]
}

@test "usage state round and processed-review failures have exact error tokens" {
  base_state
  run "${SCRIPT}" "${state_file}" 01
  [ "${status}" -eq 2 ]
  [ "${output}" = "ROUND_CHECK_ERROR code=round" ]
  run "${SCRIPT}" "${state_file}" 2
  [ "${status}" -eq 2 ]
  [ "${output}" = "ROUND_CHECK_ERROR code=round" ]
  run "${SCRIPT}" "${state_file}"
  [ "${status}" -eq 2 ]
  [ "${output}" = "ROUND_CHECK_ERROR code=usage" ]
  printf '{} {}' > "${state_file}"
  run "${SCRIPT}" "${state_file}" 1
  [ "${status}" -eq 2 ]
  [ "${output}" = "ROUND_CHECK_ERROR code=state" ]
}

@test "incomplete details are compact JSON escaped and bounded to one line" {
  base_state
  long=$(printf 'x%.0s' {1..500})
  rewrite_state --arg x "${long}" \
    '.ledger=[{comment_id:1001,review_id:555,round:1,source:"copilot",verdict:"push-back",reply_draft:$x}]'
  run_check
  [ "${status}" -eq 1 ]
  [[ "${output}" == ROUND_INCOMPLETE=\[* ]]
  [ "$(printf '%s\n' "${output}" | wc -l | tr -d ' ')" -eq 1 ]
  payload=${output#ROUND_INCOMPLETE=}
  jq -e 'type=="array" and all(.[]; type=="string" and length<=160)' <<<"${payload}" >/dev/null
}

@test "validator data failures are state errors and operational failures are operation errors" {
  base_state
  sandbox="${BATS_TEST_TMPDIR}/checker-sandbox"
  copy_checker_sandbox "${sandbox}"

  cat > "${sandbox}/validate-state.sh" <<'EOF'
#!/usr/bin/env bash
echo 'STATE_INVALID detail=bad state'
exit 1
EOF
  chmod +x "${sandbox}/validate-state.sh"
  run "${sandbox}/check-round-completion.sh" "${state_file}" 1
  [ "${status}" -eq 2 ]
  [ "${output}" = "ROUND_CHECK_ERROR code=state" ]

  cat > "${sandbox}/validate-state.sh" <<'EOF'
#!/usr/bin/env bash
echo 'VALIDATE_ERROR=jq unavailable'
exit 2
EOF
  run "${sandbox}/check-round-completion.sh" "${state_file}" 1
  [ "${status}" -eq 2 ]
  [ "${output}" = "ROUND_CHECK_ERROR code=operation" ]

  cat > "${sandbox}/validate-state.sh" <<'EOF'
#!/usr/bin/env bash
echo 'WRONG_TOKEN'
exit 0
EOF
  run "${sandbox}/check-round-completion.sh" "${state_file}" 1
  [ "${status}" -eq 2 ]
  [ "${output}" = "ROUND_CHECK_ERROR code=operation" ]

  rm "${sandbox}/validate-state.sh"
  run "${sandbox}/check-round-completion.sh" "${state_file}" 1
  [ "${status}" -eq 2 ]
  [ "${output}" = "ROUND_CHECK_ERROR code=operation" ]

  printf '#!/usr/bin/env bash\necho STATE_VALID schema=4\n' > "${sandbox}/validate-state.sh"
  chmod 600 "${sandbox}/validate-state.sh"
  run "${sandbox}/check-round-completion.sh" "${state_file}" 1
  [ "${status}" -eq 2 ]
  [ "${output}" = "ROUND_CHECK_ERROR code=operation" ]
}

@test "malformed nested state remains a state error before owned checker classifications" {
  for mutation in '.ledger=[1]' '.processed_reviews=[1]'; do
    base_state
    rewrite_state "${mutation}"
    run_check
    [ "${status}" -eq 2 ] || { echo "${mutation}: ${output}"; false; }
    [ "${output}" = "ROUND_CHECK_ERROR code=state" ] || { echo "${mutation}: ${output}"; false; }
  done
}

@test "checker is directly executable from an arbitrary CWD" {
  base_state
  [ -x "${SCRIPT}" ]
  run bash -c 'cd / && exec "$1" "$2" 1' _ "${SCRIPT}" "${state_file}"
  [ "${status}" -eq 0 ]
  [ "${output}" = "ROUND_COMPLETE round=1" ]
}
