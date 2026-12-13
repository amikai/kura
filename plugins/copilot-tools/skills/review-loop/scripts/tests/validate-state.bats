#!/usr/bin/env bats
# Tests for validate-state.sh: schema-shape checks against references/state.schema.json plus the
# cross-field invariants a JSON Schema alone cannot express (ledger/extra_commits sha disjointness
# in both directions, per-round row consistency, and the documented `phase` values).

SCRIPT="${BATS_TEST_DIRNAME}/../validate-state.sh"
FIXTURES="${BATS_TEST_DIRNAME}/fixtures"

A40="aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
B40="bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"

minimal_valid() {
  jq -n '{schema: 4, owner: "o", repo: "r", pr: 1, baseline: 0, round: 1, phase: "watching"}'
}

@test "STATE_VALID: a minimal schema 4 state file with only the required fields" {
  minimal_valid > "${BATS_TEST_TMPDIR}/s.json"
  run bash "${SCRIPT}" "${BATS_TEST_TMPDIR}/s.json"
  [ "${status}" -eq 0 ]
  [ "${output}" = "STATE_VALID schema=4" ]
}

@test "STATE_INCOMPATIBLE: schema 3 and schema 1 give stable delete-and-re-enter guidance" {
  local n
  for n in 3 1; do
    jq -n --argjson n "${n}" '{schema:$n, owner:"o", repo:"r", pr:1, baseline:0, round:1, phase:"watching"}' \
      > "${BATS_TEST_TMPDIR}/s${n}.json"
    run bash "${SCRIPT}" "${BATS_TEST_TMPDIR}/s${n}.json"
    [ "${status}" -eq 3 ]
    [ "${output}" = "STATE_INCOMPATIBLE schema=${n} expected=4 action=delete-state-and-re-enter" ]
  done
}

@test "STATE_INCOMPATIBLE: schema 2 gives stable delete-and-re-enter guidance" {
  jq -n '{schema:2, owner:"o", repo:"r", pr:1, baseline:0, round:1, phase:"watching"}' \
    > "${BATS_TEST_TMPDIR}/s.json"
  run bash "${SCRIPT}" "${BATS_TEST_TMPDIR}/s.json"
  [ "${status}" -eq 3 ]
  [ "${output}" = "STATE_INCOMPATIBLE schema=2 expected=4 action=delete-state-and-re-enter" ]
}

@test "STATE_INVALID: retired triggering phase is rejected" {
  jq -n '{schema:4,owner:"o",repo:"r",pr:1,baseline:0,round:1,phase:"triggering"}' \
    > "${BATS_TEST_TMPDIR}/s.json"
  run bash "${SCRIPT}" "${BATS_TEST_TMPDIR}/s.json"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *'top-level `phase` must be one of'* ]]
}

@test "STATE_VALID: the two realistic reconstructed fixtures (mid-round, round-closed)" {
  run bash "${SCRIPT}" "${FIXTURES}/state_mid_round.json"
  [ "${status}" -eq 0 ] || { echo "${output}"; false; }
  [ "${output}" = "STATE_VALID schema=4" ]

  run bash "${SCRIPT}" "${FIXTURES}/state_round_closed.json"
  [ "${status}" -eq 0 ] || { echo "${output}"; false; }
  [ "${output}" = "STATE_VALID schema=4" ]
}

# --- VALIDATE_ERROR: this script's own operational failures --------------------------------------

@test "VALIDATE_ERROR: missing state file" {
  run bash "${SCRIPT}" "${BATS_TEST_TMPDIR}/does-not-exist.json"
  [ "${status}" -eq 2 ]
  [[ "${output}" == VALIDATE_ERROR=* ]]
  [[ "${output}" == *"not found"* ]]
}

@test "VALIDATE_ERROR: no argument at all" {
  # Asserted as exit 2 with the token, not merely non-zero: `${1:?usage}` ahead of `fail()` exits 1
  # with a raw bash diagnostic -- and 1 is this script's own STATE_INVALID code, so a caller reading
  # the documented retry split would go off to fix a file it was never handed.
  run bash "${SCRIPT}"
  [ "${status}" -eq 2 ]
  [[ "${output}" == VALIDATE_ERROR=* ]]
}

@test "VALIDATE_ERROR: an empty state-file argument" {
  # The realistic trigger for the same path: a caller expanding an unset state-file variable.
  run bash "${SCRIPT}" ""
  [ "${status}" -eq 2 ]
  [[ "${output}" == VALIDATE_ERROR=* ]]
  [[ "${output}" == *"empty"* ]]
}

@test "VALIDATE_ERROR: an empty file never reports STATE_VALID (the 0-byte-install incident)" {
  : > "${BATS_TEST_TMPDIR}/empty.json"
  run bash "${SCRIPT}" "${BATS_TEST_TMPDIR}/empty.json"
  [ "${status}" -eq 2 ]
  [[ "${output}" == VALIDATE_ERROR=* ]]
  [[ "${output}" != STATE_VALID* ]]
}

@test "VALIDATE_ERROR: a JSON null root" {
  printf 'null' > "${BATS_TEST_TMPDIR}/null.json"
  run bash "${SCRIPT}" "${BATS_TEST_TMPDIR}/null.json"
  [ "${status}" -eq 2 ]
  [[ "${output}" == VALIDATE_ERROR=* ]]
}

@test "VALIDATE_ERROR: an array root" {
  printf '[1,2,3]' > "${BATS_TEST_TMPDIR}/arr.json"
  run bash "${SCRIPT}" "${BATS_TEST_TMPDIR}/arr.json"
  [ "${status}" -eq 2 ]
  [[ "${output}" == VALIDATE_ERROR=* ]]
}

@test "VALIDATE_ERROR: two concatenated JSON documents" {
  printf '{} {}' > "${BATS_TEST_TMPDIR}/two.json"
  run bash "${SCRIPT}" "${BATS_TEST_TMPDIR}/two.json"
  [ "${status}" -eq 2 ]
  [[ "${output}" == VALIDATE_ERROR=* ]]
}

@test "VALIDATE_ERROR: unparseable content" {
  printf '{not json' > "${BATS_TEST_TMPDIR}/bad.json"
  run bash "${SCRIPT}" "${BATS_TEST_TMPDIR}/bad.json"
  [ "${status}" -eq 2 ]
  [[ "${output}" == VALIDATE_ERROR=* ]]
}

# --- STATE_INVALID: data problems in an otherwise-readable single JSON object ---------------------

@test "STATE_INVALID: a non-array ledger" {
  jq -n '{schema:4, owner:"o", repo:"r", pr:1, baseline:0, round:1, phase:"watching", ledger:"oops"}' \
    > "${BATS_TEST_TMPDIR}/s.json"
  run bash "${SCRIPT}" "${BATS_TEST_TMPDIR}/s.json"
  [ "${status}" -eq 1 ]
  [[ "${output}" == "STATE_INVALID detail="*"\`ledger\`, when present, must be an array"* ]]
}

@test "STATE_INVALID: a non-array extra_commits" {
  jq -n '{schema:4, owner:"o", repo:"r", pr:1, baseline:0, round:1, phase:"watching", extra_commits:{}}' \
    > "${BATS_TEST_TMPDIR}/s.json"
  run bash "${SCRIPT}" "${BATS_TEST_TMPDIR}/s.json"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"\`extra_commits\`, when present, must be an array"* ]]
}

@test "STATE_INVALID: an unknown phase value" {
  jq -n '{schema:4, owner:"o", repo:"r", pr:1, baseline:0, round:1, phase:"in-progress"}' \
    > "${BATS_TEST_TMPDIR}/s.json"
  run bash "${SCRIPT}" "${BATS_TEST_TMPDIR}/s.json"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"top-level \`phase\` must be one of"* ]]
  [[ "${output}" == *"got: in-progress"* ]]
}

@test "STATE_INVALID: the retired challenger verdict SKIPPED is not a legal phase or challenger verdict" {
  jq -n '{schema:4, owner:"o", repo:"r", pr:1, baseline:0, round:1, phase:"SKIPPED"}' > "${BATS_TEST_TMPDIR}/s1.json"
  run bash "${SCRIPT}" "${BATS_TEST_TMPDIR}/s1.json"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"top-level \`phase\` must be one of"* ]]

  jq -n --arg a "${A40}" '{schema:4, owner:"o", repo:"r", pr:1, baseline:0, round:1, phase:"watching",
    ledger:[{comment_id:1, round:1, source:"copilot", verdict:"accept", commits:[$a],
             challenger:[{commit:$a, verdict:"SKIPPED"}]}]}' > "${BATS_TEST_TMPDIR}/s2.json"
  run bash "${SCRIPT}" "${BATS_TEST_TMPDIR}/s2.json"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"challenger[0].verdict must be CONFIRMED or REFUTED"* ]]
}

@test "STATE_VALID: migrated challenger history may carry a null commit" {
  jq -n --arg a "${A40}" '{schema:4, owner:"o", repo:"r", pr:1, baseline:0, round:1, phase:"watching",
    ledger:[{comment_id:1, round:1, source:"copilot", verdict:"accept", commits:[$a],
             challenger:[{commit:null, verdict:"CONFIRMED"}]}]}' > "${BATS_TEST_TMPDIR}/s.json"
  run bash "${SCRIPT}" "${BATS_TEST_TMPDIR}/s.json"
  [ "${status}" -eq 0 ] || { echo "${output}"; false; }
  [ "${output}" = "STATE_VALID schema=4" ]
}

@test "STATE_INVALID: a resolved descendant before its ancestor in commits" {
  repo="${BATS_TEST_TMPDIR}/order-repo"
  git init -q "${repo}"
  git -C "${repo}" config user.email test@example.com
  git -C "${repo}" config user.name Test
  printf one > "${repo}/f"
  git -C "${repo}" add f
  git -C "${repo}" commit -qm ancestor
  ancestor=$(git -C "${repo}" rev-parse HEAD)
  printf two > "${repo}/f"
  git -C "${repo}" commit -qam descendant
  descendant=$(git -C "${repo}" rev-parse HEAD)

  jq -n --arg a "${ancestor}" --arg d "${descendant}" \
    '{schema:4, owner:"o", repo:"r", pr:1, baseline:0, round:1, phase:"fixed",
      ledger:[{comment_id:1, round:1, source:"copilot", verdict:"accept", commits:[$d,$a]}]}' \
    > "${BATS_TEST_TMPDIR}/inverted.json"
  run bash "${SCRIPT}" "${BATS_TEST_TMPDIR}/inverted.json" "${repo}"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"commits must be ancestor-before-descendant"* ]]

  run bash -c "cd '${repo}' && '${SCRIPT}' '${BATS_TEST_TMPDIR}/inverted.json'"
  [ "${status}" -eq 0 ] || { echo "${output}"; false; }
  [ "${output}" = "STATE_VALID schema=4" ]

  jq --arg a "${ancestor}" --arg d "${descendant}" '.ledger[0].commits=[$a,$d]' \
    "${BATS_TEST_TMPDIR}/inverted.json" > "${BATS_TEST_TMPDIR}/ordered.json"
  run bash "${SCRIPT}" "${BATS_TEST_TMPDIR}/ordered.json" "${repo}"
  [ "${status}" -eq 0 ] || { echo "${output}"; false; }
}

@test "STATE_VALID: a hex-shaped ref cannot fabricate commit ancestry" {
  repo="${BATS_TEST_TMPDIR}/hex-ref-repo"
  git init -q "${repo}"
  git -C "${repo}" config user.email test@example.com
  git -C "${repo}" config user.name Test
  printf one > "${repo}/f"
  git -C "${repo}" add f
  git -C "${repo}" commit -qm ancestor
  ancestor=$(git -C "${repo}" rev-parse HEAD)
  printf two > "${repo}/f"
  git -C "${repo}" commit -qam descendant
  git -C "${repo}" branch deadbeef HEAD

  jq -n --arg a "${ancestor}" \
    '{schema:4, owner:"o", repo:"r", pr:1, baseline:0, round:1, phase:"fixed",
      ledger:[{comment_id:1, round:1, source:"copilot", verdict:"accept", commits:["deadbeef",$a]}]}' \
    > "${BATS_TEST_TMPDIR}/hex-ref.json"
  run bash "${SCRIPT}" "${BATS_TEST_TMPDIR}/hex-ref.json" "${repo}"

  [ "${status}" -eq 0 ] || { echo "${output}"; false; }
  [ "${output}" = "STATE_VALID schema=4" ]
}

@test "STATE_INVALID: a sha in both a ledger row's commits and extra_commits (issue #90, both directions)" {
  jq -n --arg a "${A40}" '{schema:4, owner:"o", repo:"r", pr:1, baseline:0, round:1, phase:"watching",
    ledger:[{comment_id:1, round:1, source:"copilot", verdict:"accept", commits:[$a]}],
    extra_commits:[{sha:$a, round:1, reason:"x"}]}' > "${BATS_TEST_TMPDIR}/s.json"
  run bash "${SCRIPT}" "${BATS_TEST_TMPDIR}/s.json"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"issue #90"* ]]
  [[ "${output}" == *"${A40}"* ]]
}

@test "STATE_INVALID: no false collision when ledger commits and extra_commits shas are disjoint" {
  jq -n --arg a "${A40}" --arg b "${B40}" '{schema:4, owner:"o", repo:"r", pr:1, baseline:0, round:1, phase:"watching",
    ledger:[{comment_id:1, round:1, source:"copilot", verdict:"accept", commits:[$a]}],
    extra_commits:[{sha:$b, round:1, reason:"x"}]}' > "${BATS_TEST_TMPDIR}/s.json"
  run bash "${SCRIPT}" "${BATS_TEST_TMPDIR}/s.json"
  [ "${status}" -eq 0 ]
}

@test "STATE_INVALID: a followup row with neither issue_draft nor issue_reuse_url" {
  jq -n '{schema:4, owner:"o", repo:"r", pr:1, baseline:0, round:1, phase:"watching",
    ledger:[{comment_id:1, round:1, source:"copilot", verdict:"followup"}]}' \
    > "${BATS_TEST_TMPDIR}/s.json"
  run bash "${SCRIPT}" "${BATS_TEST_TMPDIR}/s.json"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"carries neither issue_draft nor issue_reuse_url"* ]]
}

@test "STATE_INVALID: a followup row with both issue_draft and issue_reuse_url" {
  jq -n '{schema:4, owner:"o", repo:"r", pr:1, baseline:0, round:1, phase:"watching",
    ledger:[{comment_id:1, round:1, source:"copilot", verdict:"followup",
             issue_draft:{title:"t", body:"b"}, issue_reuse_url:"https://x"}]}' \
    > "${BATS_TEST_TMPDIR}/s.json"
  run bash "${SCRIPT}" "${BATS_TEST_TMPDIR}/s.json"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"carries both issue_draft and issue_reuse_url"* ]]
}

@test "STATE_INVALID: an external-fix row missing external_action" {
  jq -n '{schema:4, owner:"o", repo:"r", pr:1, baseline:0, round:1, phase:"watching",
    ledger:[{comment_id:1, round:1, source:"copilot", verdict:"external-fix"}]}' \
    > "${BATS_TEST_TMPDIR}/s.json"
  run bash "${SCRIPT}" "${BATS_TEST_TMPDIR}/s.json"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"missing a non-empty external_action"* ]]
}

@test "STATE_INVALID: an unknown ledger source" {
  jq -n '{schema:4, owner:"o", repo:"r", pr:1, baseline:0, round:1, phase:"watching",
    ledger:[{comment_id:1, round:1, source:"bot", verdict:"accept"}]}' > "${BATS_TEST_TMPDIR}/s.json"
  run bash "${SCRIPT}" "${BATS_TEST_TMPDIR}/s.json"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"ledger[0].source must be one of"* ]]
}

@test "STATE_INVALID: an unknown ledger verdict" {
  jq -n '{schema:4, owner:"o", repo:"r", pr:1, baseline:0, round:1, phase:"watching",
    ledger:[{comment_id:1, round:1, source:"copilot", verdict:"maybe"}]}' > "${BATS_TEST_TMPDIR}/s.json"
  run bash "${SCRIPT}" "${BATS_TEST_TMPDIR}/s.json"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"ledger[0].verdict must be one of"* ]]
}

@test "STATE_INVALID: a ledger row round greater than the state file's current round" {
  jq -n '{schema:4, owner:"o", repo:"r", pr:1, baseline:0, round:1, phase:"watching",
    ledger:[{comment_id:1, round:2, source:"copilot", verdict:"accept"}]}' > "${BATS_TEST_TMPDIR}/s.json"
  run bash "${SCRIPT}" "${BATS_TEST_TMPDIR}/s.json"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"greater than the state file's current round"* ]]
}

@test "STATE_INVALID: an extra_commits entry round greater than the state file's current round" {
  jq -n --arg a "${A40}" '{schema:4, owner:"o", repo:"r", pr:1, baseline:0, round:1, phase:"watching",
    extra_commits:[{sha:$a, round:9, reason:"x"}]}' > "${BATS_TEST_TMPDIR}/s.json"
  run bash "${SCRIPT}" "${BATS_TEST_TMPDIR}/s.json"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"extra_commits[0].round (9) is greater than"* ]]
}

@test "STATE_INVALID: duplicate comment_id across ledger rows" {
  jq -n '{schema:4, owner:"o", repo:"r", pr:1, baseline:0, round:1, phase:"watching",
    ledger:[{comment_id:1, round:1, source:"copilot", verdict:"accept"},
            {comment_id:1, round:1, source:"copilot", verdict:"push-back"}]}' \
    > "${BATS_TEST_TMPDIR}/s.json"
  run bash "${SCRIPT}" "${BATS_TEST_TMPDIR}/s.json"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"duplicate ledger comment_id value(s): 1"* ]]
}

@test "STATE_INVALID: duplicate round across processed_reviews entries" {
  jq -n '{schema:4, owner:"o", repo:"r", pr:1, baseline:0, round:1, phase:"watching",
    processed_reviews:[{round:1, review_ids:[1]}, {round:1, review_ids:[2]}]}' \
    > "${BATS_TEST_TMPDIR}/s.json"
  run bash "${SCRIPT}" "${BATS_TEST_TMPDIR}/s.json"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"duplicate processed_reviews round value(s): 1"* ]]
}

@test "STATE_INVALID: processed review ids must be non-empty unique positive integers" {
  for ids in '[]' '[0]' '[-1]' '[1.5]' '["1"]' '[1,1]'; do
    jq -n --argjson ids "${ids}" '{schema:4, owner:"o", repo:"r", pr:1, baseline:0, round:1,
      phase:"watching", processed_reviews:[{round:1, review_ids:$ids}]}' \
      > "${BATS_TEST_TMPDIR}/s.json"
    run bash "${SCRIPT}" "${BATS_TEST_TMPDIR}/s.json"
    [ "${status}" -eq 1 ]
    [[ "${output}" == *"review_ids must be a non-empty array of unique positive integers"* ]]
  done
}

@test "STATE_INVALID: processed review metrics match the schema" {
  for mutation in \
    '.processed_reviews[0].new_comment_count = "x"' \
    '.processed_reviews[0].new_comment_count = -1' \
    '.processed_reviews[0].contract_line_delta = []' \
    '.processed_reviews[0].comments_per_review = "x"'; do
    minimal_valid | jq '.processed_reviews=[{round:1, review_ids:[1], new_comment_count:0}] | '"${mutation}" \
      > "${BATS_TEST_TMPDIR}/s.json"
    run bash "${SCRIPT}" "${BATS_TEST_TMPDIR}/s.json"
    [ "${status}" -eq 1 ]
    [[ "${output}" == *"processed_reviews[0]"* ]]
  done
}

@test "STATE_INVALID: retired ledger aliases are rejected" {
  for alias in commit replied; do
    minimal_valid | jq --arg alias "${alias}" '.ledger=[{comment_id:1, round:1, source:"copilot", verdict:"accept"} | .[$alias] = (if $alias == "commit" then "aaaa" else true end)]' \
      > "${BATS_TEST_TMPDIR}/s.json"
    run bash "${SCRIPT}" "${BATS_TEST_TMPDIR}/s.json"
    [ "${status}" -eq 1 ]
    [[ "${output}" == *"unknown field(s): ${alias}"* ]]
  done
}

@test "STATE_INVALID: an unknown top-level field" {
  jq -n '{schema:4, owner:"o", repo:"r", pr:1, baseline:0, round:1, phase:"watching", bogus:1}' \
    > "${BATS_TEST_TMPDIR}/s.json"
  run bash "${SCRIPT}" "${BATS_TEST_TMPDIR}/s.json"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"unknown top-level field(s): bogus"* ]]
}

@test "STATE_INVALID: a non-integer schema is invalid, not incompatible" {
  jq -n '{schema:"4", owner:"o", repo:"r", pr:1, baseline:0, round:1, phase:"watching"}' > "${BATS_TEST_TMPDIR}/s.json"
  run bash "${SCRIPT}" "${BATS_TEST_TMPDIR}/s.json"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"top-level \`schema\` must be exactly 4"* ]]
}

@test "STATE_INVALID: every violation is reported, not just the first" {
  jq -n '{schema:4, owner:"o", repo:"r", pr:1, baseline:0, round:1, phase:"bogus-phase", ledger:"not-an-array"}' \
    > "${BATS_TEST_TMPDIR}/s.json"
  run bash "${SCRIPT}" "${BATS_TEST_TMPDIR}/s.json"
  [ "${status}" -eq 1 ]
  phase_lines=$(printf '%s\n' "${output}" | grep -c 'top-level `phase`')
  ledger_lines=$(printf '%s\n' "${output}" | grep -c '`ledger`, when present, must be an array')
  [ "${phase_lines}" -eq 1 ]
  [ "${ledger_lines}" -eq 1 ]
}

# --- ledger-row gaps -----------------------
# Every one of these must not return STATE_VALID exit 0. They are grouped here because
# they share a cause: the row-level checks covered the fields the loop reads most and stopped,
# while the schema's `additionalProperties: false` and the per-field types went unenforced.

@test "STATE_INVALID: an unknown ledger-row field" {
  jq -n '{schema:4, owner:"o", repo:"r", pr:1, baseline:0, round:1, phase:"watching",
    ledger:[{comment_id:1, round:1, source:"copilot", verdict:"accept", reply_postd:true}]}' \
    > "${BATS_TEST_TMPDIR}/s.json"
  run bash "${SCRIPT}" "${BATS_TEST_TMPDIR}/s.json"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"ledger[0] carries unknown field(s): reply_postd"* ]]
}

@test "STATE_INVALID: an unknown extra_commits field" {
  jq -n --arg s "$(printf 'a%.0s' {1..40})" '{schema:4, owner:"o", repo:"r", pr:1, baseline:0, round:1, phase:"watching",
    extra_commits:[{sha:$s, round:1, reason:"x", surprise:1}]}' > "${BATS_TEST_TMPDIR}/s.json"
  run bash "${SCRIPT}" "${BATS_TEST_TMPDIR}/s.json"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"extra_commits[0] carries unknown field(s): surprise"* ]]
}

@test "STATE_INVALID: reply_posted that is not a boolean" {
  jq -n '{schema:4, owner:"o", repo:"r", pr:1, baseline:0, round:1, phase:"watching",
    ledger:[{comment_id:1, round:1, source:"copilot", verdict:"accept", reply_posted:"yes"}]}' \
    > "${BATS_TEST_TMPDIR}/s.json"
  run bash "${SCRIPT}" "${BATS_TEST_TMPDIR}/s.json"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"ledger[0].reply_posted must be a boolean, got: string"* ]]
}

@test "STATE_INVALID: a malformed issue_draft on a followup row" {
  jq -n '{schema:4, owner:"o", repo:"r", pr:1, baseline:0, round:1, phase:"watching",
    ledger:[{comment_id:1, round:1, source:"copilot", verdict:"followup", issue_draft:{bogus:1}}]}' \
    > "${BATS_TEST_TMPDIR}/s.json"
  run bash "${SCRIPT}" "${BATS_TEST_TMPDIR}/s.json"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"ledger[0].issue_draft carries unknown field(s): bogus"* ]]
}

@test "STATE_INVALID: risk_override that is not an array" {
  jq -n '{schema:4, owner:"o", repo:"r", pr:1, baseline:0, round:1, phase:"watching",
    ledger:[{comment_id:1, round:1, source:"copilot", verdict:"accept", risk_override:"oops"}]}' \
    > "${BATS_TEST_TMPDIR}/s.json"
  run bash "${SCRIPT}" "${BATS_TEST_TMPDIR}/s.json"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"ledger[0].risk_override, when present, must be an array (got string)"* ]]
}

@test "STATE_INVALID: an empty risk_override array, which reports the accepted risk nowhere" {
  # An empty array satisfies neither
  # loop-summarizer.md's accepted-risk branch nor either defer branch, so the row vanishes from
  # the end-of-loop report entirely. null/absent is how a row says "no override".
  jq -n '{schema:4, owner:"o", repo:"r", pr:1, baseline:0, round:1, phase:"watching",
    ledger:[{comment_id:1, round:1, source:"copilot", verdict:"accept", risk_override:[]}]}' \
    > "${BATS_TEST_TMPDIR}/s.json"
  run bash "${SCRIPT}" "${BATS_TEST_TMPDIR}/s.json"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"ledger[0].risk_override is an empty array -- use null/absent for no override"* ]]
}

@test "STATE_INVALID: duplicate shas inside one risk_override" {
  jq -n '{schema:4, owner:"o", repo:"r", pr:1, baseline:0, round:1, phase:"watching",
    ledger:[{comment_id:1, round:1, source:"copilot", verdict:"accept", risk_override:["abc123","abc123"]}]}' \
    > "${BATS_TEST_TMPDIR}/s.json"
  run bash "${SCRIPT}" "${BATS_TEST_TMPDIR}/s.json"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"ledger[0].risk_override contains duplicate shas"* ]]
}

@test "STATE_VALID: a well-formed non-empty risk_override" {
  jq -n '{schema:4, owner:"o", repo:"r", pr:1, baseline:0, round:1, phase:"watching",
    ledger:[{comment_id:1, round:1, source:"copilot", verdict:"accept", risk_override:["abc123"]}]}' \
    > "${BATS_TEST_TMPDIR}/s.json"
  run bash "${SCRIPT}" "${BATS_TEST_TMPDIR}/s.json"
  [ "${status}" -eq 0 ]
  [[ "${output}" == "STATE_VALID schema=4" ]]
}

# --- the nested-array abort: a DATA problem must be exit 1, never exit 2 ----------------------
# A nested value of the wrong type must not error jq out with "has no keys", which reports a pure
# data problem under the operational exit code AND discards every other violation in the file.

@test "STATE_INVALID: ledger commits that is a string, not an array" {
  jq -n '{schema:4, owner:"o", repo:"r", pr:1, baseline:0, round:1, phase:"watching",
    ledger:[{comment_id:1, round:1, source:"copilot", verdict:"accept", commits:"oops"}]}' \
    > "${BATS_TEST_TMPDIR}/s.json"
  run bash "${SCRIPT}" "${BATS_TEST_TMPDIR}/s.json"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"ledger[0].commits, when present, must be an array (got string)"* ]]
  # The exit code above already says STATE_INVALID, but name the token too: the failure to reject
  # is this shape reported as an operational VALIDATE_ERROR.
  [[ "${output}" != *"VALIDATE_ERROR"* ]]
}

@test "STATE_INVALID: ledger challenger that is a string, not an array" {
  jq -n '{schema:4, owner:"o", repo:"r", pr:1, baseline:0, round:1, phase:"watching",
    ledger:[{comment_id:1, round:1, source:"copilot", verdict:"accept", challenger:"oops"}]}' \
    > "${BATS_TEST_TMPDIR}/s.json"
  run bash "${SCRIPT}" "${BATS_TEST_TMPDIR}/s.json"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"ledger[0].challenger, when present, must be an array (got string)"* ]]
}

@test "STATE_INVALID: extra_commits challenger that is a string, not an array" {
  jq -n --arg s "$(printf 'a%.0s' {1..40})" '{schema:4, owner:"o", repo:"r", pr:1, baseline:0, round:1, phase:"watching",
    extra_commits:[{sha:$s, round:1, reason:"x", challenger:"oops"}]}' > "${BATS_TEST_TMPDIR}/s.json"
  run bash "${SCRIPT}" "${BATS_TEST_TMPDIR}/s.json"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"extra_commits[0].challenger, when present, must be an array (got string)"* ]]
}

@test "a nested wrong-type value no longer swallows the file's other violations" {
  # A jq abort on one bad value would replace every other violation with none.
  jq -n '{schema:4, owner:"o", repo:"r", pr:1, baseline:0, round:1, phase:"watching",
    ledger:[{comment_id:1, round:1, source:"BAD", verdict:"accept", commits:"oops"}]}' \
    > "${BATS_TEST_TMPDIR}/s.json"
  run bash "${SCRIPT}" "${BATS_TEST_TMPDIR}/s.json"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"ledger[0].source must be one of"* ]]
  [[ "${output}" == *"ledger[0].commits, when present, must be an array"* ]]
}

@test "STATE_INVALID: comment_id 1 and \"1\" are the same comment, not two rows" {
  # jq's group_by orders by type before value, so an integer and a string id never share a group.
  # The schema types comment_id as integer-OR-string and every consumer matches via tostring, so a
  # type-sensitive duplicate check would not implement the invariant its own header states.
  jq -n '{schema:4, owner:"o", repo:"r", pr:1, baseline:0, round:1, phase:"watching",
    ledger:[{comment_id:1, round:1, source:"copilot", verdict:"accept"},
            {comment_id:"1", round:1, source:"copilot", verdict:"accept"}]}' \
    > "${BATS_TEST_TMPDIR}/s.json"
  run bash "${SCRIPT}" "${BATS_TEST_TMPDIR}/s.json"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"duplicate ledger comment_id value(s): 1"* ]]
}

# --- the other four closed containers -----------------------------------------------------------
# The first pass whitelisted four of the schema's eight `additionalProperties: false` shapes and
# claimed in its own header to cover them all. These are the ones it missed; each accepted an
# unknown key silently.

@test "STATE_INVALID: an unknown processed_reviews field" {
  jq -n '{schema:4, owner:"o", repo:"r", pr:1, baseline:0, round:1, phase:"watching",
    processed_reviews:[{round:1, review_ids:[1], new_comment_count:0, contract_line_delta:null, BOGUS:"x"}]}' \
    > "${BATS_TEST_TMPDIR}/s.json"
  run bash "${SCRIPT}" "${BATS_TEST_TMPDIR}/s.json"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"processed_reviews[0] carries unknown field(s): BOGUS"* ]]
}

@test "STATE_INVALID: an unknown challenger-entry field on a ledger row" {
  jq -n '{schema:4, owner:"o", repo:"r", pr:1, baseline:0, round:1, phase:"watching",
    ledger:[{comment_id:1, round:1, source:"copilot", verdict:"accept",
             challenger:[{commit:"abc123", verdict:"CONFIRMED", BOGUS:1}]}]}' \
    > "${BATS_TEST_TMPDIR}/s.json"
  run bash "${SCRIPT}" "${BATS_TEST_TMPDIR}/s.json"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"ledger[0].challenger[0] carries unknown field(s): BOGUS"* ]]
}

@test "STATE_INVALID: an unknown challenger-entry field on an extra_commits entry" {
  jq -n --arg s "$(printf 'a%.0s' {1..40})" '{schema:4, owner:"o", repo:"r", pr:1, baseline:0, round:1, phase:"watching",
    extra_commits:[{sha:$s, round:1, reason:"x",
                    challenger:[{commit:"abc123", verdict:"CONFIRMED", BOGUS:1}]}]}' \
    > "${BATS_TEST_TMPDIR}/s.json"
  run bash "${SCRIPT}" "${BATS_TEST_TMPDIR}/s.json"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"extra_commits[0].challenger[0] carries unknown field(s): BOGUS"* ]]
}

@test "every closed schema container has an exact runtime key whitelist" {
  run python3 - "${BATS_TEST_DIRNAME}/../../references/state.schema.json" "${SCRIPT}" <<'PY'
import json, re, sys
schema = json.load(open(sys.argv[1]))
text = open(sys.argv[2]).read()
whitelists = {frozenset(json.loads(body)) for name, body in
              re.findall(r'def (\w+_KEYS): (\[[^;]+\]);', text)
              if name != "LEGACY_RECEIPT_KEYS"}
closed = set()
def visit(value):
    if isinstance(value, dict):
        if value.get("additionalProperties") is False:
            closed.add(frozenset(value["properties"]))
        for child in value.values():
            visit(child)
    elif isinstance(value, list):
        for child in value:
            visit(child)
visit(schema)
assert closed == whitelists, (closed - whitelists, whitelists - closed)
PY
  [ "${status}" -eq 0 ] || { echo "${output}"; false; }
}

# --- null is not "absent", and an item is not automatically an object ---------------------------

@test "STATE_INVALID: a null commits or challenger on a ledger row, but evidence stays null-legal" {
  jq -n '{schema:4, owner:"o", repo:"r", pr:1, baseline:0, round:1, phase:"watching",
    ledger:[{comment_id:1, round:1, source:"copilot", verdict:"accept", commits:null}]}' > "${BATS_TEST_TMPDIR}/a.json"
  run bash "${SCRIPT}" "${BATS_TEST_TMPDIR}/a.json"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"ledger[0].commits, when present, must be an array (got null)"* ]]

  jq -n '{schema:4, owner:"o", repo:"r", pr:1, baseline:0, round:1, phase:"watching",
    ledger:[{comment_id:1, round:1, source:"copilot", verdict:"accept", challenger:null}]}' > "${BATS_TEST_TMPDIR}/b.json"
  run bash "${SCRIPT}" "${BATS_TEST_TMPDIR}/b.json"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"ledger[0].challenger, when present, must be an array (got null)"* ]]

  # evidence is the deliberate exception: seed-round.sh writes `(.evidence // null)` on every row
  # that has none, so tightening it would make every real state file invalid.
  jq -n '{schema:4, owner:"o", repo:"r", pr:1, baseline:0, round:1, phase:"watching",
    ledger:[{comment_id:1, round:1, source:"copilot", verdict:"accept", evidence:null}]}' > "${BATS_TEST_TMPDIR}/c.json"
  run bash "${SCRIPT}" "${BATS_TEST_TMPDIR}/c.json"
  [ "${status}" -eq 0 ]
}

@test "STATE_INVALID: commits is non-empty when present" {
  jq -n '{schema:4, owner:"o", repo:"r", pr:1, baseline:0, round:1, phase:"watching",
    ledger:[{comment_id:1, round:1, source:"copilot", verdict:"accept", commits:[]}]}' > "${BATS_TEST_TMPDIR}/s.json"
  run bash "${SCRIPT}" "${BATS_TEST_TMPDIR}/s.json"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"ledger[0].commits must be non-empty when present"* ]]

  run jq -e '."$defs".ledgerRow.properties.commits.minItems == 1' \
    "${BATS_TEST_DIRNAME}/../../references/state.schema.json"
  [ "${status}" -eq 0 ]
}

@test "STATE_INVALID: a non-object challenger item in either container" {
  jq -n '{schema:4, owner:"o", repo:"r", pr:1, baseline:0, round:1, phase:"watching",
    ledger:[{comment_id:1, round:1, source:"copilot", verdict:"accept", challenger:[1]}]}' > "${BATS_TEST_TMPDIR}/s.json"
  run bash "${SCRIPT}" "${BATS_TEST_TMPDIR}/s.json"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"ledger[0].challenger[0] must be an object (got number)"* ]]
}

@test "STATE_INVALID: challenger.commit is required, and must be null or 4-40 hex" {
  # Load-bearing, not decoration: the proceeds derivation matches the latest challenger entry
  # against `commits`' last element, so a garbage commit makes a row silently never proceed.
  jq -n '{schema:4, owner:"o", repo:"r", pr:1, baseline:0, round:1, phase:"watching",
    ledger:[{comment_id:1, round:1, source:"copilot", verdict:"accept", challenger:[{verdict:"CONFIRMED"}]}]}' \
    > "${BATS_TEST_TMPDIR}/a.json"
  run bash "${SCRIPT}" "${BATS_TEST_TMPDIR}/a.json"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"ledger[0].challenger[0] is missing commit"* ]]

  for bad in '"zzzz"' '12345'; do
    jq -n --argjson b "${bad}" '{schema:4, owner:"o", repo:"r", pr:1, baseline:0, round:1, phase:"watching",
      ledger:[{comment_id:1, round:1, source:"copilot", verdict:"accept",
               challenger:[{verdict:"CONFIRMED", commit:$b}]}]}' > "${BATS_TEST_TMPDIR}/s.json"
    run bash "${SCRIPT}" "${BATS_TEST_TMPDIR}/s.json"
    [ "${status}" -eq 1 ] || { echo "${bad}: ${output}"; false; }
    [[ "${output}" == *"commit must be null or 4-40 hex"* ]]
  done

  jq -n --arg s "$(printf 'a%.0s' {1..40})" '{schema:4, owner:"o", repo:"r", pr:1, baseline:0, round:1, phase:"watching",
    extra_commits:[{sha:$s, round:1, reason:"x", challenger:[{verdict:"CONFIRMED"}]}]}' > "${BATS_TEST_TMPDIR}/e.json"
  run bash "${SCRIPT}" "${BATS_TEST_TMPDIR}/e.json"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"extra_commits[0].challenger[0] is missing commit"* ]]
}

@test "STATE_INVALID: extra_commits supersedes must be null or a full 40-char sha" {
  jq -n --arg s "$(printf 'a%.0s' {1..40})" '{schema:4, owner:"o", repo:"r", pr:1, baseline:0, round:1, phase:"watching",
    extra_commits:[{sha:$s, round:1, reason:"x", supersedes:"nope"}]}' > "${BATS_TEST_TMPDIR}/s.json"
  run bash "${SCRIPT}" "${BATS_TEST_TMPDIR}/s.json"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"supersedes must be null or a 40-char hex sha"* ]]
}

@test "STATE_INVALID: an abbreviated ledger sha collides with the full extra_commits sha" {
  # The schema permits a 4-40 ledger sha while extra_commits is always full 40, so exact string
  # equality missed a real collision. Matched by prefix, textually -- no checkout is consulted.
  full="aaaa111111111111111111111111111111111111"
  jq -n --arg f "${full}" '{schema:4, owner:"o", repo:"r", pr:1, baseline:0, round:1, phase:"watching",
    ledger:[{comment_id:1, round:1, source:"copilot", verdict:"accept", commits:["aaaa11"]}],
    extra_commits:[{sha:$f, round:1, reason:"x"}]}' > "${BATS_TEST_TMPDIR}/s.json"
  run bash "${SCRIPT}" "${BATS_TEST_TMPDIR}/s.json"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"issue #90"* ]]
  # Name the sha, not just the issue: a prefix test that fired on everything would satisfy a bare
  # substring check, and an empty-string ledger item is a prefix of every sha.
  [[ "${output}" == *"aaaa11"* ]]

  # Control: a short sha that is NOT a prefix of the full one is still disjoint.
  jq -n --arg f "${full}" '{schema:4, owner:"o", repo:"r", pr:1, baseline:0, round:1, phase:"watching",
    ledger:[{comment_id:1, round:1, source:"copilot", verdict:"accept", commits:["bbbb22"]}],
    extra_commits:[{sha:$f, round:1, reason:"x"}]}' > "${BATS_TEST_TMPDIR}/d.json"
  run bash "${SCRIPT}" "${BATS_TEST_TMPDIR}/d.json"
  [ "${status}" -eq 0 ]
}

# --- the exit-code property, checked statically and by schema-derived enumeration ----------------
# One property, stated once: NO CONTENT of a state file may ever produce exit 2. Exit 2 is reserved
# for "could not attempt validation"; a schema-invalid value is exit 1 with every violation listed.
#
# validate-state.sh guards the property per nesting level (its header names each level and its
# guard), and a point patch at the known sites does not hold it, so the static check
# (no_unguarded_value_join.py) and the behavioural test below enumerate rather than name: the
# static check reads the jq program itself, the behavioural test derives its field paths from the
# schema. Neither carries a hand-written list of sites or fields that can silently fall behind.

@test "no join in validate-state.sh's jq program can throw on a state value" {
  run python3 "${BATS_TEST_DIRNAME}/lib/no_unguarded_value_join.py" "${BATS_TEST_DIRNAME}/../validate-state.sh"
  [ "${status}" -eq 0 ] || { echo "${output}"; false; }
}

@test "a hostile value present TWICE never yields exit 2, at any field path the schema names" {
  # Multiplicity is an axis a (container x value-shape) enumeration alone misses: a join abort can
  # need the same bad value twice, while a single occurrence exits 1 cleanly.
  #
  # DEPTH is another axis. Planting the value as the container ITEM never reaches the duplicate-sha
  # join -- `select(is_object)` and `.sha != null` filter it out first -- so the value also goes at
  # an item FIELD. Both placements are enumerated, and the field list comes from the schema's own
  # `$defs` rather than being named here, so a field added to a def is covered without anyone
  # remembering to add a case.
  schema="${BATS_TEST_DIRNAME}/../../references/state.schema.json"

  # (container, $defs entry) pairs, read off the schema's own $ref wiring -- not a hand-written list.
  pairs=()
  while IFS= read -r _l; do pairs+=("${_l}"); done < <(jq -r '
    .properties | to_entries[]
    | select(.value.items?."$ref"?)
    | "\(.key) \(.value.items["$ref"] | sub("^#/\\$defs/"; ""))"
  ' "${schema}")
  [ "${#pairs[@]}" -ge 3 ] || { echo "expected >=3 \$ref-wired containers from the schema, got ${#pairs[@]}"; false; }

  for pair in "${pairs[@]}"; do
    container="${pair%% *}"; def="${pair##* }"
    fields=()
    while IFS= read -r _l; do fields+=("${_l}"); done < <(jq -r --arg d "${def}" '.["$defs"][$d].properties | keys[]' "${schema}")
    [ "${#fields[@]}" -ge 1 ] || { echo "no fields for \$defs/${def}"; false; }
    for f in "${fields[@]}"; do
      for v in '{}' '[]' '0' '""' 'null'; do
        # Twice, so any group_by/duplicate aggregate over the field is reached.
        jq -n --arg c "${container}" --arg f "${f}" --argjson v "${v}" \
          '{schema:4, owner:"o", repo:"r", pr:1, baseline:0, round:1, phase:"watching"}
           + {($c): [ ({($f): $v}), ({($f): $v}) ]}' > "${BATS_TEST_TMPDIR}/s.json"
        run bash "${SCRIPT}" "${BATS_TEST_TMPDIR}/s.json"
        [ "${status}" -ne 2 ] || { echo "${container}[].${f} = ${v} twice -> exit 2: ${output}"; false; }
        [[ "${output}" != *"VALIDATE_ERROR"* ]] || { echo "${container}[].${f} = ${v} twice -> VALIDATE_ERROR: ${output}"; false; }
      done
    done
  done

  # And the item-level shape too.
  containers=()
  while IFS= read -r _l; do containers+=("${_l}"); done < <(jq -r '
    [ .properties | to_entries[] | select(.value.type == "array" or (.value.type? // [] | index("array"))) | .key ] | .[]
  ' "${schema}")
  for c in "${containers[@]}"; do
    for v in '{}' '[]' '0' '""' 'null' '[1]'; do
      jq -n --arg c "${c}" --argjson v "${v}" \
        '{schema:4, owner:"o", repo:"r", pr:1, baseline:0, round:1, phase:"watching"} + {($c): [$v, $v]}' \
        > "${BATS_TEST_TMPDIR}/s.json"
      run bash "${SCRIPT}" "${BATS_TEST_TMPDIR}/s.json"
      [ "${status}" -ne 2 ] || { echo "${c} item ${v} twice -> exit 2: ${output}"; false; }
      [[ "${output}" != *"VALIDATE_ERROR"* ]] || { echo "${c} item ${v} twice -> VALIDATE_ERROR: ${output}"; false; }
    done
  done
}

@test "a hostile value in a NESTED array never yields exit 2" {
  # The containers the validator iterates that are NOT top-level properties, so they fall
  # outside the schema-derived top-level list.
  for v in '{}' '[]' '0' '""' 'null'; do
    jq -n --argjson v "${v}" '{schema:4, owner:"o", repo:"r", pr:1, baseline:0, round:1, phase:"watching",
      processed_reviews:[{round:1, review_ids:[$v, $v]}],
      ledger:[{comment_id:1, round:1, source:"copilot", verdict:"accept",
               commits:[$v, $v], challenger:[$v, $v]}],
      extra_commits:[{sha:"aaaa111111111111111111111111111111111111", round:1, reason:"x",
                      challenger:[$v, $v]}]}' > "${BATS_TEST_TMPDIR}/s.json"
    run bash "${SCRIPT}" "${BATS_TEST_TMPDIR}/s.json"
    [ "${status}" -ne 2 ] || { echo "nested ${v} twice -> exit 2: ${output}"; false; }
    [[ "${output}" != *"VALIDATE_ERROR"* ]] || { echo "nested ${v} twice -> VALIDATE_ERROR: ${output}"; false; }
  done
}

# --- extra_commits graph integrity -----------------------------------------------

@test "STATE_INVALID: dangling, ambiguous, self, cross-round, and reverse supersedes links are collected" {
  a="aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
  b="aaaabbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"
  c="cccccccccccccccccccccccccccccccccccccccc"
  d="dddddddddddddddddddddddddddddddddddddddd"
  e="eeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeee"
  jq -n --arg a "${a}" --arg b "${b}" --arg c "${c}" --arg d "${d}" --arg e "${e}" \
    '{schema:4, owner:"o", repo:"r", pr:1, baseline:0, round:2, phase:"fixed",
      extra_commits:[
        {sha:$a, round:1, reason:"ambiguous target 1", supersedes:null},
        {sha:$b, round:1, reason:"ambiguous target 2", supersedes:null},
        {sha:$c, round:1, reason:"dangling", supersedes:"9999999999999999999999999999999999999999"},
        {sha:$d, round:1, reason:"ambiguous", supersedes:"aaaa"},
        {sha:$e, round:2, reason:"self", supersedes:$e},
        {sha:"ffffffffffffffffffffffffffffffffffffffff", round:2, reason:"cross", supersedes:$a},
        {sha:"1111111111111111111111111111111111111111", round:2, reason:"reverse target", supersedes:null},
        {sha:"2222222222222222222222222222222222222222", round:2, reason:"reverse source", supersedes:"3333333333333333333333333333333333333333"},
        {sha:"3333333333333333333333333333333333333333", round:2, reason:"later target", supersedes:null}
      ]}' > "${BATS_TEST_TMPDIR}/graph.json"
  run bash "${SCRIPT}" "${BATS_TEST_TMPDIR}/graph.json"
  [ "${status}" -eq 1 ] || { echo "${output}"; false; }
  [[ "${output}" == *"dangling supersedes"* ]]
  [[ "${output}" == *"matches 2 target entries"* ]]
  [[ "${output}" == *"cannot supersede itself"* ]]
  [[ "${output}" == *"across rounds"* ]]
  [[ "${output}" == *"target must appear earlier"* ]]
  [[ "${output}" != *Traceback* ]]
  [[ "${output}" != *VALIDATE_ERROR* ]]
}

@test "STATE_INVALID: a two-node supersedes cycle is rejected structurally in both directions" {
  jq -n --arg a "${A40}" --arg b "${B40}" \
    '{schema:4, owner:"o", repo:"r", pr:1, baseline:0, round:1, phase:"fixed",
      extra_commits:[{sha:$a,round:1,reason:"a",supersedes:$b},
                     {sha:$b,round:1,reason:"b",supersedes:$a}]}' > "${BATS_TEST_TMPDIR}/cycle.json"
  run bash "${SCRIPT}" "${BATS_TEST_TMPDIR}/cycle.json"
  [ "${status}" -eq 1 ]
  [ "$(printf '%s\n' "${output}" | grep -c 'target must appear earlier')" -ge 1 ]
  [[ "${output}" != *VALIDATE_ERROR* ]]
}

@test "STATE_VALID: linear chains and forks are legal graph shapes" {
  jq -n --arg a "${A40}" --arg b "${B40}" \
    '{schema:4, owner:"o", repo:"r", pr:1, baseline:0, round:1, phase:"fixed",
      extra_commits:[{sha:$a,round:1,reason:"root",supersedes:null},
                     {sha:$b,round:1,reason:"branch one",supersedes:$a},
                     {sha:"cccccccccccccccccccccccccccccccccccccccc",round:1,reason:"branch two",supersedes:$a},
                     {sha:"dddddddddddddddddddddddddddddddddddddddd",round:1,reason:"chain",supersedes:$b}]}' > "${BATS_TEST_TMPDIR}/valid-graph.json"
  run bash "${SCRIPT}" "${BATS_TEST_TMPDIR}/valid-graph.json"
  [ "${status}" -eq 0 ] || { echo "${output}"; false; }
}

@test "valid long-chain and wide-fork graph validation completes under an explicit bound" {
  for kind in chain fork; do
    graph="${BATS_TEST_TMPDIR}/${kind}.json"
    python3 - "${kind}" "${graph}" <<'PY'
import json, sys
kind, path = sys.argv[1:]
count = 400
shas = [f"{i:040x}" for i in range(1, count + 1)]
entries = []
for i, sha in enumerate(shas):
    target = None if i == 0 else (shas[i - 1] if kind == "chain" else shas[0])
    entries.append({"sha": sha, "round": 1, "reason": kind, "supersedes": target})
json.dump({"schema":4,"owner":"o","repo":"r","pr":1,"baseline":0,
           "round":1,"phase":"fixed","extra_commits":entries}, open(path,"w"))
PY
    run env SCRIPT="${SCRIPT}" GRAPH="${graph}" python3 - <<'PY'
import os, subprocess
p = subprocess.run(["bash", os.environ["SCRIPT"], os.environ["GRAPH"]], text=True,
                   stdout=subprocess.PIPE, stderr=subprocess.STDOUT, timeout=8)
print(p.stdout, end="")
raise SystemExit(p.returncode)
PY
    [ "${status}" -eq 0 ] || { echo "${kind}: ${output}"; false; }
    [ "${output}" = "STATE_VALID schema=4" ]
  done
}

@test "graph checks skip unusable member shapes without aborting or cascading" {
  jq -n '{schema:4, owner:"o", repo:"r", pr:1, baseline:0, round:1, phase:"fixed",
      extra_commits:[{sha:7,round:1,reason:"bad sha",supersedes:"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"},
                     {sha:"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",round:"one",reason:"bad round",supersedes:null},
                     {sha:"bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb",round:1,reason:"bad link",supersedes:7}]}' \
    > "${BATS_TEST_TMPDIR}/bad-members.json"
  run bash "${SCRIPT}" "${BATS_TEST_TMPDIR}/bad-members.json"
  [ "${status}" -eq 1 ] || { echo "${output}"; false; }
  [[ "${output}" == *".sha must be a 40-char hex sha"* ]]
  [[ "${output}" == *".round must be a positive integer"* ]]
  [[ "${output}" == *".supersedes must be null or a 40-char hex sha"* ]]
  [[ "${output}" != *"dangling supersedes"* ]]
  [[ "${output}" != *VALIDATE_ERROR* ]]
}

@test "a hostile value on both sides of the disjointness pair never yields exit 2" {
  # The other multiplicity shape: once in a ledger row's commits, once as an extra_commits sha, so
  # the set intersection carries a non-string into the message that reports it.
  for v in '{}' '[]' '0' 'null' '""'; do
    jq -n --argjson v "${v}" '{schema:4, owner:"o", repo:"r", pr:1, baseline:0, round:1, phase:"watching",
      ledger:[{comment_id:1, round:1, source:"copilot", verdict:"accept", commits:[$v]}],
      extra_commits:[{sha:$v, round:1, reason:"x"}]}' > "${BATS_TEST_TMPDIR}/s.json"
    run bash "${SCRIPT}" "${BATS_TEST_TMPDIR}/s.json"
    [ "${status}" -ne 2 ] || { echo "commits+sha ${v} -> exit 2: ${output}"; false; }
    [[ "${output}" != *"VALIDATE_ERROR"* ]] || { echo "commits+sha ${v} -> VALIDATE_ERROR: ${output}"; false; }
  done
}

# --- the newline class: a value reaching an output LINE, and reaching a $-anchored pattern --------
# Not a value entering an ITERATION or a MESSAGE, but a value carrying a newline. It breaks
# the output contract in one direction and silently PASSES validation in the other.

@test "a newline inside a violation message stays on one line" {
  # `phase: "bad\nSTATE_VALID schema=4"` is ONE violation. A `jq -r` that emits its
  # newline verbatim makes the prefix loop print twice, and a caller counting violations gets 2 for
  # 1. The prefix means the extra line can never begin with STATE_VALID, so an anchored success
  # grep is not fooled -- the count contract is what breaks.
  jq -n '{schema:4, owner:"o", repo:"r", pr:1, baseline:0, round:1, phase:"bad\nSTATE_VALID schema=4"}' \
    > "${BATS_TEST_TMPDIR}/s.json"
  run bash "${SCRIPT}" "${BATS_TEST_TMPDIR}/s.json"
  [ "${status}" -eq 1 ]
  [ "$(printf '%s\n' "${output}" | grep -c '^STATE_INVALID detail=')" -eq 1 ]
  [ "$(printf '%s\n' "${output}" | wc -l | tr -d ' ')" -eq 1 ]
  [[ "${output}" != *$'\n'* ]]
}

@test "a carriage return inside a violation message stays on one line" {
  # Same guarantee, different character: a lone CR would overwrite the line's own prefix on a
  # terminal, which is the one-line-per-violation contract broken in a way that reads as fine.
  jq -n '{schema:4, owner:"o", repo:"r", pr:1, baseline:0, round:1, phase:"bad\rSTATE_VALID schema=4"}' \
    > "${BATS_TEST_TMPDIR}/s.json"
  run bash "${SCRIPT}" "${BATS_TEST_TMPDIR}/s.json"
  [ "${status}" -eq 1 ]
  [ "$(printf '%s\n' "${output}" | grep -c '^STATE_INVALID detail=')" -eq 1 ]
  [[ "${output}" != *$'\r'* ]]
}

@test "a sha carrying a trailing newline is refused, not silently accepted" {
  # jq's Oniguruma `$` matches BEFORE a trailing newline, so every `$`-anchored sha pattern here
  # accepted `<40hex>\n` as valid and never reported it -- the worse half of the same newline class,
  # because it is a silent pass rather than a formatting slip. record-challenger.sh already uses
  # `\z`, because a newline-bearing sha causes a spurious PUSH_FAILED.
  sha="$(printf 'a%.0s' {1..40})"

  for f in head_sha loop_start_head session_head; do
    jq -n --arg s "${sha}" --arg f "${f}" \
      '{schema:4, owner:"o", repo:"r", pr:1, baseline:0, round:1, phase:"watching"} + {($f): ($s + "\n")}' \
      > "${BATS_TEST_TMPDIR}/s.json"
    run bash "${SCRIPT}" "${BATS_TEST_TMPDIR}/s.json"
    [ "${status}" -eq 1 ] || { echo "${f} with a trailing newline was accepted: ${output}"; false; }
  done

  jq -n --arg s "${sha}" '{schema:4, owner:"o", repo:"r", pr:1, baseline:0, round:1, phase:"watching",
    ledger:[{comment_id:1, round:1, source:"copilot", verdict:"accept", commits:[($s + "\n")]}]}' \
    > "${BATS_TEST_TMPDIR}/c.json"
  run bash "${SCRIPT}" "${BATS_TEST_TMPDIR}/c.json"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"is not 4-40 hex characters"* ]]

  jq -n --arg s "${sha}" '{schema:4, owner:"o", repo:"r", pr:1, baseline:0, round:1, phase:"watching",
    ledger:[{comment_id:1, round:1, source:"copilot", verdict:"accept",
             challenger:[{commit:($s + "\n"), verdict:"CONFIRMED"}]}]}' > "${BATS_TEST_TMPDIR}/h.json"
  run bash "${SCRIPT}" "${BATS_TEST_TMPDIR}/h.json"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"commit must be null or 4-40 hex"* ]]

  jq -n --arg s "${sha}" '{schema:4, owner:"o", repo:"r", pr:1, baseline:0, round:1, phase:"watching",
    extra_commits:[{sha:$s, round:1, reason:"x", supersedes:($s + "\n")}]}' > "${BATS_TEST_TMPDIR}/u.json"
  run bash "${SCRIPT}" "${BATS_TEST_TMPDIR}/u.json"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"supersedes must be null or a 40-char hex sha"* ]]
}

@test "no sha predicate in validate-state.sh uses a \$ anchor" {
  # Pins the anchor choice rather than trusting a comment: `$` is the shape a future edit reaches
  # for, and it is silently wrong here. Anything matching a sha or a digest must end in \z.
  run grep -nE 'test\("\^(\[0-9a-f\]|sha256:)[^"]*\$"\)' "${BATS_TEST_DIRNAME}/../validate-state.sh"
  [ "${status}" -ne 0 ] || { echo "a \$-anchored sha/digest pattern is back: ${output}"; false; }
}

# --- top-level scalars ----------------------------------------------------------------------------

@test "STATE_INVALID: a missing baseline, which no round-zero path produces and no round can close" {
  jq -n '{schema:4, owner:"o", repo:"r", pr:1, round:1, phase:"watching"}' > "${BATS_TEST_TMPDIR}/s.json"
  run bash "${SCRIPT}" "${BATS_TEST_TMPDIR}/s.json"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"\`baseline\` must be a non-negative integer"* ]]
}

@test "STATE_INVALID: an explicit null in a non-nullable head field" {
  # `head_sha` and `push_base` ARE nullable in the schema (absent before the first push) and keep
  # their skip. These two are not, so a null skip would let `loop_start_head: null` pass.
  for f in loop_start_head session_head; do
    jq -n --arg f "${f}" '{schema:4, owner:"o", repo:"r", pr:1, baseline:0, round:1, phase:"watching"} + {($f): null}' \
      > "${BATS_TEST_TMPDIR}/s.json"
    run bash "${SCRIPT}" "${BATS_TEST_TMPDIR}/s.json"
    [ "${status}" -eq 1 ] || { echo "${f}: null was accepted: ${output}"; false; }
    [[ "${output}" == *"${f}\`, when present, must be a 40-char hex sha"* ]]
  done

  # Control: the two genuinely nullable ones still pass.
  for f in head_sha push_base; do
    jq -n --arg f "${f}" '{schema:4, owner:"o", repo:"r", pr:1, baseline:0, round:1, phase:"watching"} + {($f): null}' \
      > "${BATS_TEST_TMPDIR}/s.json"
    run bash "${SCRIPT}" "${BATS_TEST_TMPDIR}/s.json"
    [ "${status}" -eq 0 ] || { echo "${f}: null was refused but the schema allows it: ${output}"; false; }
  done
}

@test "STATE_INVALID: a non-string in the four scalars that had no type check" {
  for f in error_detail updated_at; do
    jq -n --arg f "${f}" '{schema:4, owner:"o", repo:"r", pr:1, baseline:0, round:1, phase:"watching"} + {($f): 7}' \
      > "${BATS_TEST_TMPDIR}/s.json"
    run bash "${SCRIPT}" "${BATS_TEST_TMPDIR}/s.json"
    [ "${status}" -eq 1 ] || { echo "${f}: 7 was accepted: ${output}"; false; }
    [[ "${output}" == *"${f}\`, when present"* ]]
  done

  jq -n '{schema:4, owner:"o", repo:"r", pr:1, baseline:0, round:1, phase:"watching", updated_at:[]}' \
    > "${BATS_TEST_TMPDIR}/a.json"
  run bash "${SCRIPT}" "${BATS_TEST_TMPDIR}/a.json"
  [ "${status}" -eq 1 ]

  jq -n '{schema:4, owner:"o", repo:"r", pr:1, baseline:0, round:1, phase:"watching", run_id:[]}' \
    > "${BATS_TEST_TMPDIR}/r.json"
  run bash "${SCRIPT}" "${BATS_TEST_TMPDIR}/r.json"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"run_id\`, when present and non-null, must be a string or a positive integer"* ]]
}

@test "STATE_INVALID: removed trigger fields are rejected" {
  jq -n '{schema:4, owner:"o", repo:"r", pr:1, baseline:0, round:1, phase:"watching",
    trigger_time:"2026-01-01T00:00:00Z"}' > "${BATS_TEST_TMPDIR}/removed.json"
  run bash "${SCRIPT}" "${BATS_TEST_TMPDIR}/removed.json"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"unknown top-level field(s): trigger_time"* ]]
}

@test "STATE_VALID: run_id as an integer, which is what record-monitor-conclusion.sh writes" {
  # A live state file carries `run_id: 30754319423` as a JSON number while the fixtures use the
  # string form. The schema declares both to match the writer -- a string-only declaration would
  # make this validator reject the state of the loop running it. This test guards against
  # re-tightening it.
  jq -n '{schema:4, owner:"o", repo:"r", pr:1, baseline:0, round:1, phase:"watching", run_id:30754319423}' \
    > "${BATS_TEST_TMPDIR}/i.json"
  run bash "${SCRIPT}" "${BATS_TEST_TMPDIR}/i.json"
  [ "${status}" -eq 0 ] || { echo "an integer run_id was refused: ${output}"; false; }

  jq -n '{schema:4, owner:"o", repo:"r", pr:1, baseline:0, round:1, phase:"watching", run_id:"17012345678"}' \
    > "${BATS_TEST_TMPDIR}/s2.json"
  run bash "${SCRIPT}" "${BATS_TEST_TMPDIR}/s2.json"
  [ "${status}" -eq 0 ]
}

@test "STATE_INVALID: issue URLs are exact canonical same-repository issue URLs" {
  for field in issue_reuse_url issue_url; do
    for url in https://github.com/O/r/issues/42 https://github.com/o/r/issues/042 \
               https://github.com/o/r/issues/42/ 'https://github.com/o/r/issues/42?x=1' \
               https://github.com/o/other/issues/42; do
      jq -n --arg f "${field}" --arg u "${url}" '
        {schema:4,owner:"o",repo:"r",pr:1,baseline:0,round:1,phase:"watching",
         ledger:[{comment_id:1001,round:1,source:"copilot",verdict:"followup",
                  issue_draft:{title:"t",body:"b"}}]}
        | .ledger[0][$f]=$u
        | if $f=="issue_reuse_url" then .ledger[0].issue_draft=null else . end' \
        > "${BATS_TEST_TMPDIR}/s.json"
      run bash "${SCRIPT}" "${BATS_TEST_TMPDIR}/s.json"
      [ "${status}" -eq 1 ] || { echo "${field} ${url}: ${output}"; false; }
      [[ "${output}" == *"canonical same-repository issue URL"* ]]
    done
  done
}

@test "STATE_INVALID: owner and repo are canonical GitHub path segments" {
  fields=(owner owner owner owner owner owner owner owner owner repo repo repo repo repo repo repo repo)
  values=('%evil' 'bad\name' '.' '..' 'o/evil' $'o\ncontrol' '-leading' 'double--hyphen' 'evil@github.com' \
          '%evil' 'bad\name' '.' '..' 'r/evil' $'r\tcontrol' 'extra?path' 'evil#fragment')
  for ((i=0; i<${#fields[@]}; i++)); do
    jq -n --arg field "${fields[i]}" --arg value "${values[i]}" '
      {schema:4,owner:"charliie-dev",repo:".github",pr:1,baseline:0,round:1,phase:"watching"}
      | .[$field]=$value' > "${BATS_TEST_TMPDIR}/segment.json"
    run bash "${SCRIPT}" "${BATS_TEST_TMPDIR}/segment.json"
    [ "${status}" -eq 1 ] || { printf '%s=%q: %s\n' "${fields[i]}" "${values[i]}" "${output}"; false; }
    [[ "${output}" == *"top-level \`${fields[i]}\` must be a canonical GitHub path segment"* ]]
  done
}

@test "STATE_VALID: hyphenated owner and dot-prefixed repository remain canonical" {
  jq -n '{schema:4,owner:"charliie-dev",repo:".github",pr:1,baseline:0,round:1,phase:"watching"}' \
    > "${BATS_TEST_TMPDIR}/segments.json"
  run bash "${SCRIPT}" "${BATS_TEST_TMPDIR}/segments.json"
  [ "${status}" -eq 0 ] || { echo "${output}"; false; }
}

@test "schema constrains owner repo and issue URL path segments" {
  schema="${BATS_TEST_DIRNAME}/../../references/state.schema.json"
  run python3 - "${schema}" <<'PY'
import json, re, sys
s=json.load(open(sys.argv[1]))
owner=s["properties"]["owner"]
repo=s["properties"]["repo"]
assert owner["maxLength"] == 39
assert repo["maxLength"] == 100
for bad in ("%evil", "bad\\name", ".", "..", "o/evil", "o\ncontrol", "-leading", "trailing-", "double--hyphen"):
    assert re.fullmatch(owner["pattern"], bad) is None, bad
for good in ("o", "charliie-dev"):
    assert re.fullmatch(owner["pattern"], good), good
for bad in ("%evil", "bad\\name", ".", "..", "...", "r/evil", "r\tcontrol", "extra?path"):
    assert re.fullmatch(repo["pattern"], bad) is None or re.fullmatch(repo["not"]["pattern"], bad), bad
for good in ("r", ".github", "repo_name"):
    assert re.fullmatch(repo["pattern"], good), good
for field in ("issue_reuse_url", "issue_url"):
    pattern=s["$defs"]["ledgerRow"]["properties"][field]["pattern"]
    assert re.fullmatch(pattern, "https://github.com/charliie-dev/.github/issues/42")
    for bad in ("https://github.com/o%2Fevil/r/issues/42", "https://github.com/o/../issues/42", "https://github.com/o/r/extra/issues/42"):
        assert re.fullmatch(pattern, bad) is None, (field, bad)
PY
  [ "${status}" -eq 0 ] || { echo "${output}"; false; }
}

@test "runtime owner repo and issue URLs reject trailing line terminators and controls" {
  suffixes=('"\\n"' '"\\r"' '"\\u2028"' '"\\u2029"' '"\\u0000"')
  for field in owner repo issue_url; do
    for suffix in "${suffixes[@]}"; do
      jq -n --arg field "${field}" --argjson suffix "${suffix}" '
        {schema:4,owner:"o",repo:"r",pr:1,baseline:0,round:1,phase:"watching",
         ledger:[{comment_id:1001,round:1,source:"copilot",verdict:"followup",
                  issue_draft:{title:"t",body:"b"},issue_url:"https://github.com/o/r/issues/42"}]}
        | if $field=="issue_url" then .ledger[0].issue_url += $suffix else .[$field] += $suffix end' \
        > "${BATS_TEST_TMPDIR}/trailing-control.json"
      run bash "${SCRIPT}" "${BATS_TEST_TMPDIR}/trailing-control.json"
      [ "${status}" -eq 1 ] || { echo "${field} ${suffix}: ${output}"; false; }
      [[ "${output}" == *"canonical"* ]]
    done
  done
}

@test "Task 1 schema patterns use true end-of-input and reject trailing controls" {
  schema="${BATS_TEST_DIRNAME}/../../references/state.schema.json"
  run python3 - "${schema}" <<'PY'
import json, re, sys
s=json.load(open(sys.argv[1]))
patterns = {
    "owner": (s["properties"]["owner"]["pattern"], "charliie-dev"),
    "repo": (s["properties"]["repo"]["pattern"], ".github"),
    "repo_dot_only": (s["properties"]["repo"]["not"]["pattern"], "."),
    "issue_reuse_url": (s["$defs"]["ledgerRow"]["properties"]["issue_reuse_url"]["pattern"], "https://github.com/charliie-dev/.github/issues/42"),
    "issue_url": (s["$defs"]["ledgerRow"]["properties"]["issue_url"]["pattern"], "https://github.com/charliie-dev/.github/issues/42"),
}
for name, (pattern, valid) in patterns.items():
    assert "$" not in pattern, (name, pattern)
    assert pattern.endswith(r"(?![\s\S])"), (name, pattern)
    assert re.search(pattern, valid), (name, valid)
    for suffix in ("\n", "\r", "\u2028", "\u2029", "\x00"):
        assert re.search(pattern, valid + suffix) is None, (name, repr(suffix), pattern)
PY
  [ "${status}" -eq 0 ] || { echo "${output}"; false; }
}

# --- reemit_count on a processed_reviews entry ----------------------

@test "STATE_INVALID: a negative or non-integer reemit_count is rejected in processed_reviews" {
  jq -n '{schema:4, owner:"o", repo:"r", pr:1, baseline:0, round:1, phase:"watching",
    processed_reviews:[{round:1, review_ids:[1], new_comment_count:0, contract_line_delta:null, reemit_count:"one"}]}' \
    > "${BATS_TEST_TMPDIR}/s.json"
  run bash "${SCRIPT}" "${BATS_TEST_TMPDIR}/s.json"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"processed_reviews[0].reemit_count must be a non-negative integer"* ]]
}
