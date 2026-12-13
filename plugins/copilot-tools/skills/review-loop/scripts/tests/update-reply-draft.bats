#!/usr/bin/env bats
# Contract for update-reply-draft.sh: replace one stale threaded current-round draft atomically.

load 'test_helper'

SCRIPT="${BATS_TEST_DIRNAME}/../update-reply-draft.sh"

setup() {
  state_file="${BATS_TEST_TMPDIR}/state.json"
  payload_file="${BATS_TEST_TMPDIR}/payload.json"
  jq -n '{
    schema: 4,
    round: 3,
    phase: "fixed",
    owner: "charliie-dev",
    repo: "meta",
    pr: 211,
    ledger: [
      {
        comment_id: 101,
        review_id: 1001,
        round: 3,
        source: "copilot",
        verdict: "refine",
        reply_draft: "stale copilot draft",
        evidence: ["keep me"],
        commits: ["aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"]
      },
      {
        comment_id: 102,
        review_id: 1002,
        round: 3,
        source: "ghas",
        verdict: "accept",
        reply_draft: "stale ghas draft"
      },
      {
        comment_id: 103,
        review_id: 1003,
        round: 3,
        source: "ci",
        verdict: "ci-fix",
        reply_draft: "must not change"
      },
      {
        comment_id: 105,
        review_id: 1005,
        round: 2,
        source: "copilot",
        verdict: "refine",
        reply_draft: "previous round"
      }
    ],
    unrelated: {nested: [1, {two: true}]},
    updated_at: "2020-01-01T00:00:00Z"
  }' > "${state_file}"
}

write_payload() {
  local round="$1" comment_json="$2" draft="$3"
  jq -n --argjson round "${round}" --argjson comment_id "${comment_json}" --arg draft "${draft}" \
    '{round: $round, comment_id: $comment_id, reply_draft: $draft}' > "${payload_file}"
}

run_update() {
  run bash -c "'${SCRIPT}' '${state_file}' < '${payload_file}'"
}

without_target_write() {
  jq -S '
    del(.updated_at)
    | .ledger |= map(
        if .round == 3 and .comment_id == 101 then del(.reply_draft) else . end
      )
  ' "$1"
}

@test "updates exactly one current-round Copilot draft and preserves every unrelated value" {
  before="${BATS_TEST_TMPDIR}/before.json"
  cp "${state_file}" "${before}"
  write_payload 3 101 $'corrected\nwith trailing newline\n'

  run_update

  [ "${status}" -eq 0 ]
  [ "${output}" = "REPLY_DRAFT_UPDATED round=3 comment_id=101 changed=1" ]
  [ "$(jq -c '.ledger[] | select(.comment_id == 101) | .reply_draft' "${state_file}")" = '"corrected\nwith trailing newline\n"' ]
  [ "$(without_target_write "${before}")" = "$(without_target_write "${state_file}")" ]
  updated_at="$(jq -r '.updated_at' "${state_file}")"
  [[ "${updated_at}" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z$ ]]
  [ "${updated_at}" != "2020-01-01T00:00:00Z" ]
}

@test "accepts a GHAS threaded row" {
  write_payload 3 102 "corrected ghas draft"

  run_update

  [ "${status}" -eq 0 ]
  [ "${output}" = "REPLY_DRAFT_UPDATED round=3 comment_id=102 changed=1" ]
  [ "$(jq -r '.ledger[] | select(.comment_id == 102) | .reply_draft' "${state_file}")" = "corrected ghas draft" ]
}

@test "repeating the same replacement is a byte-preserving no-op" {
  write_payload 3 101 "corrected draft"
  run_update
  [ "${status}" -eq 0 ]
  before="${BATS_TEST_TMPDIR}/before-idempotent.json"
  cp "${state_file}" "${before}"

  run_update

  [ "${status}" -eq 0 ]
  [ "${output}" = "REPLY_DRAFT_UPDATED round=3 comment_id=101 changed=0" ]
  cmp "${before}" "${state_file}"
}

@test "rejects a payload round that differs from the state current round" {
  write_payload 2 101 "wrong round"
  before="${BATS_TEST_TMPDIR}/before.json"
  cp "${state_file}" "${before}"

  run_update

  [ "${status}" -eq 2 ]
  [[ "${output}" == REPLY_DRAFT_ERROR=* ]]
  [[ "${output}" == *"payload round 2 does not match state round 3"* ]]
  cmp "${before}" "${state_file}"
}

@test "rejects a missing current-round row" {
  write_payload 3 999 "missing"
  before="${BATS_TEST_TMPDIR}/before.json"
  cp "${state_file}" "${before}"

  run_update

  [ "${status}" -eq 2 ]
  [[ "${output}" == *"expected exactly one current-round row"* ]]
  [[ "${output}" == *"found 0"* ]]
  cmp "${before}" "${state_file}"
}

@test "rejects duplicate matching rows" {
  jq '.ledger += [.ledger[0]]' "${state_file}" > "${state_file}.tmp" && mv "${state_file}.tmp" "${state_file}"
  write_payload 3 101 "ambiguous"
  before="${BATS_TEST_TMPDIR}/before.json"
  cp "${state_file}" "${before}"

  run_update

  [ "${status}" -eq 2 ]
  [[ "${output}" == *"expected exactly one current-round row"* ]]
  [[ "${output}" == *"found 2"* ]]
  cmp "${before}" "${state_file}"
}

@test "does not select a matching comment id from another round" {
  write_payload 3 105 "wrong row"
  before="${BATS_TEST_TMPDIR}/before.json"
  cp "${state_file}" "${before}"

  run_update

  [ "${status}" -eq 2 ]
  [[ "${output}" == *"found 0"* ]]
  cmp "${before}" "${state_file}"
}

@test "requires a positive integer round and a non-empty replacement string" {
  for payload in \
    '{"round":0,"comment_id":101,"reply_draft":"x"}' \
    '{"round":3.5,"comment_id":101,"reply_draft":"x"}' \
    '{"round":"3","comment_id":101,"reply_draft":"x"}' \
    '{"round":3,"comment_id":101,"reply_draft":""}' \
    '{"round":3,"comment_id":101,"reply_draft":{}}'; do
    printf '%s' "${payload}" > "${payload_file}"
    before="${BATS_TEST_TMPDIR}/before-invalid.json"
    cp "${state_file}" "${before}"

    run_update

    [ "${status}" -eq 2 ]
    [[ "${output}" == REPLY_DRAFT_ERROR=* ]]
    cmp "${before}" "${state_file}"
  done
}

@test "rejects empty, non-object, concatenated, and malformed payloads" {
  for payload in '' '[]' '{} {}' '{"round":'; do
    printf '%s' "${payload}" > "${payload_file}"
    before="${BATS_TEST_TMPDIR}/before-payload.json"
    cp "${state_file}" "${before}"

    run_update

    [ "${status}" -eq 2 ]
    [[ "${output}" == REPLY_DRAFT_ERROR=* ]]
    cmp "${before}" "${state_file}"
  done
}

@test "rejects an invalid state root or ledger without replacing it" {
  write_payload 3 101 "x"
  for state in 'null' '[]' '{"round":3,"ledger":"oops"}' '{} {}'; do
    printf '%s' "${state}" > "${state_file}"
    before="${BATS_TEST_TMPDIR}/before-state.json"
    cp "${state_file}" "${before}"

    run_update

    [ "${status}" -eq 2 ]
    [[ "${output}" == *"single JSON object with a ledger array"* ]]
    cmp "${before}" "${state_file}"
  done
}

@test "rejects a missing or invalid state round" {
  write_payload 3 101 "x"
  for round_filter in 'del(.round)' '.round = "3"' '.round = 0' '.round = 3.5'; do
    setup
    write_payload 3 101 "x"
    jq "${round_filter}" "${state_file}" > "${state_file}.tmp" && mv "${state_file}.tmp" "${state_file}"
    before="${BATS_TEST_TMPDIR}/before-round.json"
    cp "${state_file}" "${before}"

    run_update

    [ "${status}" -eq 2 ]
    [[ "${output}" == *"state round must be a positive integer"* ]]
    cmp "${before}" "${state_file}"
  done
}

@test "an empty produced state cannot replace the original" {
  setup_stub_path
  real_jq="$(command -v jq)"
  stub_bin jq <<EOF
#!/usr/bin/env bash
real_jq="${real_jq}"
for arg in "\$@"; do
  case "\$arg" in
    *'.reply_draft = \$draft'*) exit 0 ;;
  esac
done
exec "\${real_jq}" "\$@"
EOF
  write_payload 3 101 "corrected"
  before="${BATS_TEST_TMPDIR}/before-empty.json"
  cp "${state_file}" "${before}"

  run_update

  [ "${status}" -eq 2 ]
  [[ "${output}" == *"produced an invalid or empty state file"* ]]
  cmp "${before}" "${state_file}"
}

@test "a failed UTC timestamp read leaves the original state untouched" {
  setup_stub_path
  stub_bin date <<'SH'
#!/usr/bin/env bash
exit 1
SH
  write_payload 3 101 "corrected"
  before="${BATS_TEST_TMPDIR}/before-date.json"
  cp "${state_file}" "${before}"

  run_update

  [ "${status}" -eq 2 ]
  [[ "${output}" == *"could not read the current UTC time"* ]]
  cmp "${before}" "${state_file}"
}

@test "reports a missing state file" {
  write_payload 3 101 "x"
  rm -f "${state_file}"

  run_update

  [ "${status}" -eq 2 ]
  [[ "${output}" == *"state file not found"* ]]
}

@test "rejects a draft with CJK text anywhere, code spans included" {
  for draft in '已修正。' 'Fixed. The reviewer wrote `已修正`.' 'Fixed. \`已修正\`.'; do
    write_payload 3 101 "${draft}"
    run_update
    [ "${status}" -eq 2 ] || { echo "draft=${draft}: ${output}"; false; }
    [[ "${output}" == *"must have no CJK characters"* ]]
    [ "$(jq -r '.ledger[] | select(.comment_id == 101) | .reply_draft' "${state_file}")" = "stale copilot draft" ]
  done

  write_payload 3 101 'Fixed in `lib.sh`.'
  run_update
  [ "${status}" -eq 0 ] || { echo "${output}"; false; }
}
