#!/usr/bin/env bats
# stop-state-facts.sh tells an absent extra_commits key apart from a present one, which a jq read of
# `.extra_commits` cannot, counts only the last round's ledger rows, and refuses any state file
# validate-state.sh does not accept.

SCRIPT="${BATS_TEST_DIRNAME}/../stop-state-facts.sh"
FIXTURE="${BATS_TEST_DIRNAME}/fixtures/state_mid_round.json"

@test "only last-round rows count, and extra_commits reads as absent or array" {
  s="${BATS_TEST_TMPDIR}/s.json"
  jq 'del(.extra_commits) | .ledger |= map(select(.round != 3))' "${FIXTURE}" > "${s}"
  run "${SCRIPT}" "${s}"
  [ "${status}" -eq 0 ]
  [ "${output}" = "STOP_STATE phase=fixed last_round=3 last_round_rows=0 extra_commits=absent" ]
  jq '.ledger |= (. + [.[-1] | .round = 3 | .comment_id = 999999])' "${FIXTURE}" > "${s}"
  run "${SCRIPT}" "${s}"
  [ "${status}" -eq 0 ]
  [ "${output}" = "STOP_STATE phase=fixed last_round=3 last_round_rows=1 extra_commits=array" ]
}

@test "a state file validate-state.sh refuses is STOP_STATE_ERROR" {
  s="${BATS_TEST_TMPDIR}/s.json"
  for bad in '' '{"phase":"a","round":1}{"phase":"b","round":2}' \
      "$(jq -c '.ledger = {"a":{"round":3}}' "${FIXTURE}")" \
      "$(jq -c 'del(.phase, .round)' "${FIXTURE}")" \
      "$(jq -c '.extra_commits = null' "${FIXTURE}")"; do
    printf '%s' "${bad}" > "${s}"
    run "${SCRIPT}" "${s}"
    [ "${status}" -eq 2 ] || { echo "accepted: ${bad}"; false; }
    [[ "${output}" == STOP_STATE_ERROR=* ]]
  done
}
