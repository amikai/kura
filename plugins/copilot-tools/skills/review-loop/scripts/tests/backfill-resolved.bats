#!/usr/bin/env bats
# Tests for backfill-resolved.sh -- review-clerk.md's Sweep step 4 clean-sweep `resolved` backfill,
# held in a script rather than in hand-written jq. A filter such as
# `.updated_at = now | floor | .ledger |= map(...)` pipes the WHOLE DOCUMENT through `floor`
# (`|` binds looser than intended; a type error on an object, exit 5, zero bytes of output), and
# `jq empty <file>` exits 0 on a 0-byte file, so that guard passes an empty temp file. This script
# closes both holes: it validates the state file before touching it, and
# validates its OWN produced output before installing, so an errored/empty producer can never reach
# the destination.
#
# No stubs except where a test needs to simulate the write step itself failing/going empty (the one
# case that can't be driven by state-file shape alone) -- see that test's own comment.

load 'test_helper'

SCRIPT="${BATS_TEST_DIRNAME}/../backfill-resolved.sh"

setup() {
  state_file="${BATS_TEST_TMPDIR}/state.json"
  jq -n '{
    schema: 4, round: 3, baseline: 100, phase: "fixed",
    ledger: [
      {comment_id: 1, review_id: 10, round: 3, source: "copilot", verdict: "accept", reply_posted: true,  resolved: false},
      {comment_id: 2, review_id: 11, round: 3, source: "ghas",    verdict: "accept", reply_posted: true,  resolved: false},
      {comment_id: 3, review_id: 12, round: 3, source: "ci",      verdict: "accept", reply_posted: true,   resolved: false},
      {comment_id: 5, review_id: 14, round: 2, source: "copilot", verdict: "accept", reply_posted: true,   resolved: false},
      {comment_id: 6, review_id: 15, round: 3, source: "copilot", verdict: "refine", reply_posted: false,  resolved: false},
      {comment_id: 7, review_id: 16, round: 3, source: "copilot", verdict: "accept", reply_posted: true,   resolved: true}
    ],
    updated_at: "2020-01-01T00:00:00Z"
  }' > "${state_file}"
}

resolved_of() { jq -r --argjson id "$1" '.ledger[] | select(.comment_id == $id) | .resolved' "${state_file}"; }

@test "backfills resolved on current-round rows with reply_posted true and resolved not yet true" {
  run "${SCRIPT}" "${state_file}" 3
  [ "${status}" -eq 0 ]
  [ "${output}" = "BACKFILL_RESOLVED round=3 updated=2" ]
  [ "$(resolved_of 1)" = "true" ]
}

@test "skips source ci rows even when reply_posted is true" {
  run "${SCRIPT}" "${state_file}" 3
  [ "${status}" -eq 0 ]
  [ "$(resolved_of 3)" = "false" ]
}

@test "leaves rows from other rounds untouched" {
  run "${SCRIPT}" "${state_file}" 3
  [ "${status}" -eq 0 ]
  [ "$(resolved_of 5)" = "false" ]
}

@test "leaves a row alone when reply_posted is not yet true" {
  run "${SCRIPT}" "${state_file}" 3
  [ "${status}" -eq 0 ]
  [ "$(resolved_of 6)" = "false" ]
}

@test "leaves an already-resolved row alone (and does not count it)" {
  run "${SCRIPT}" "${state_file}" 3
  [ "${status}" -eq 0 ]
  [ "${output}" = "BACKFILL_RESOLVED round=3 updated=2" ]
  [ "$(resolved_of 7)" = "true" ]
}

@test "refreshes the top-level updated_at as an ISO string and never adds a row-level one" {
  run "${SCRIPT}" "${state_file}" 3
  [ "${status}" -eq 0 ]
  updated_at="$(jq -r '.updated_at' "${state_file}")"
  [ "${updated_at}" != "2020-01-01T00:00:00Z" ]
  [[ "${updated_at}" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z$ ]]
  [ "$(jq '[.ledger[] | select(has("updated_at"))] | length' "${state_file}")" -eq 0 ]
}

@test "re-running is idempotent" {
  run "${SCRIPT}" "${state_file}" 3
  [ "${status}" -eq 0 ]
  run "${SCRIPT}" "${state_file}" 3
  [ "${status}" -eq 0 ]
  [ "${output}" = "BACKFILL_RESOLVED round=3 updated=0" ]
  [ "$(resolved_of 1)" = "true" ]
  [ "$(resolved_of 2)" = "true" ]
}

@test "BACKFILL_ERROR: a missing state file, and missing arguments" {
  run "${SCRIPT}" "${BATS_TEST_TMPDIR}/nope.json" 3
  [ "${status}" -eq 2 ]
  [[ "${output}" == *"state file not found"* ]]

  run "${SCRIPT}"
  [ "${status}" -ne 0 ]
  run "${SCRIPT}" "${state_file}"
  [ "${status}" -ne 0 ]
}

@test "BACKFILL_ERROR: round must be a positive integer" {
  run "${SCRIPT}" "${state_file}" abc
  [ "${status}" -eq 2 ]
  [[ "${output}" == *"round must be a positive integer"* ]]

  run "${SCRIPT}" "${state_file}" -1
  [ "${status}" -eq 2 ]
  [[ "${output}" == *"round must be a positive integer"* ]]

  run "${SCRIPT}" "${state_file}" "3 "
  [ "${status}" -eq 2 ]
  [[ "${output}" == *"round must be a positive integer"* ]]
}

@test "BACKFILL_ERROR: round=0 is rejected -- rounds are 1-based everywhere in the loop" {
  before="${BATS_TEST_TMPDIR}/before.json"
  cp "${state_file}" "${before}"
  run "${SCRIPT}" "${state_file}" 0
  [ "${status}" -eq 2 ]
  [[ "${output}" == *"round must be a positive integer"* ]]
  cmp "${before}" "${state_file}"
}

@test "BACKFILL_ERROR: an empty state file is refused, not silently rebuilt" {
  # jq exits 0 with no output on empty input, so without the root-shape guard this would fall
  # through, and a `jq empty` guard would pass it.
  : > "${state_file}"
  before="${BATS_TEST_TMPDIR}/before.json"
  cp "${state_file}" "${before}"
  run "${SCRIPT}" "${state_file}" 3
  [ "${status}" -eq 2 ]
  [[ "${output}" == BACKFILL_ERROR=* ]]
  [[ "${output}" == *"single JSON object"* ]]
  cmp "${before}" "${state_file}"
  [ ! -s "${state_file}" ]
}

@test "BACKFILL_ERROR: a JSON null root is refused, not silently rebuilt" {
  printf 'null' > "${state_file}"
  before="${BATS_TEST_TMPDIR}/before.json"
  cp "${state_file}" "${before}"
  run "${SCRIPT}" "${state_file}" 3
  [ "${status}" -eq 2 ]
  [[ "${output}" == BACKFILL_ERROR=* ]]
  [[ "${output}" == *"single JSON object"* ]]
  cmp "${before}" "${state_file}"
}

@test "BACKFILL_ERROR: a non-object (array) root is refused" {
  printf '[1,2]' > "${state_file}"
  before="${BATS_TEST_TMPDIR}/before.json"
  cp "${state_file}" "${before}"
  run "${SCRIPT}" "${state_file}" 3
  [ "${status}" -eq 2 ]
  [[ "${output}" == BACKFILL_ERROR=* ]]
  [[ "${output}" == *"single JSON object"* ]]
  cmp "${before}" "${state_file}"
}

@test "BACKFILL_ERROR: two concatenated JSON objects are refused, not silently doubled" {
  # jq -e's exit status reflects only the LAST document's truthiness under a bare `type ==
  # "object"` check -- `-s` (slurp) is what actually rejects this shape (length != 1).
  printf '{} {}' > "${state_file}"
  before="${BATS_TEST_TMPDIR}/before.json"
  cp "${state_file}" "${before}"
  run "${SCRIPT}" "${state_file}" 3
  [ "${status}" -eq 2 ]
  [[ "${output}" == BACKFILL_ERROR=* ]]
  [[ "${output}" == *"single JSON object"* ]]
  cmp "${before}" "${state_file}"
}

@test "BACKFILL_ERROR: truncated JSON is refused" {
  printf '{"phase": ' > "${state_file}"
  before="${BATS_TEST_TMPDIR}/before.json"
  cp "${state_file}" "${before}"
  run "${SCRIPT}" "${state_file}" 3
  [ "${status}" -eq 2 ]
  [[ "${output}" == BACKFILL_ERROR=* ]]
  [[ "${output}" == *"single JSON object"* ]]
  cmp "${before}" "${state_file}"
}

@test "BACKFILL_ERROR: an errored/empty producer cannot install -- the install-time guard" {
  # The empty-producer failure, driven deterministically: stub `jq` (shadowed via
  # PATH, ahead of the real one) so that the SPECIFIC write invocation -- identified by its
  # distinctive `.ledger = [` filter text, never present in the earlier read-only guard/count
  # calls -- succeeds (exit 0) but produces empty output, exactly what a `floor`-on-an-object type
  # error piped through `set -o pipefail`-less shell would look like from the caller's side. Every
  # other jq invocation (the root-shape guards, the count) passes straight through to the real jq,
  # so the state file itself is completely ordinary -- only the write step is faked into failing
  # silently.
  setup_stub_path
  real_jq="$(command -v jq)"
  stub_bin jq <<EOF
#!/usr/bin/env bash
real_jq="${real_jq}"
for a in "\$@"; do
  case "\$a" in
    *'.ledger = ['*) exit 0 ;;
  esac
done
exec "\${real_jq}" "\$@"
EOF
  before="${BATS_TEST_TMPDIR}/before.json"
  cp "${state_file}" "${before}"
  run "${SCRIPT}" "${state_file}" 3
  [ "${status}" -eq 2 ]
  [[ "${output}" == BACKFILL_ERROR=* ]]
  [[ "${output}" == *"invalid or empty state file"* ]]
  # The original state file must be untouched -- the empty producer never got installed.
  cmp "${before}" "${state_file}"
}

@test "BACKFILL_ERROR: a ledger that is a string is refused, not silently replaced with []" {
  # The regression this rework closes: both the count and the write use `.ledger[]?`, and the
  # trailing `?` swallows a container-level type error -- without this guard, a string `ledger`
  # would count as 0 items and the write's `.ledger = [ … ]` would silently REPLACE the string
  # with `[]`, reporting success on the very file this script exists to protect.
  jq '.ledger = "oops"' "${state_file}" > "${state_file}.t" && mv "${state_file}.t" "${state_file}"
  before="${BATS_TEST_TMPDIR}/before.json"
  cp "${state_file}" "${before}"
  run "${SCRIPT}" "${state_file}" 3
  [ "${status}" -eq 2 ]
  [[ "${output}" == BACKFILL_ERROR=* ]]
  [[ "${output}" == *"ledger array"* ]]
  cmp "${before}" "${state_file}"
}

@test "BACKFILL_ERROR: a ledger that is a number is refused, not silently replaced with []" {
  jq '.ledger = 5' "${state_file}" > "${state_file}.t" && mv "${state_file}.t" "${state_file}"
  before="${BATS_TEST_TMPDIR}/before.json"
  cp "${state_file}" "${before}"
  run "${SCRIPT}" "${state_file}" 3
  [ "${status}" -eq 2 ]
  [[ "${output}" == BACKFILL_ERROR=* ]]
  [[ "${output}" == *"ledger array"* ]]
  cmp "${before}" "${state_file}"
}

@test "BACKFILL_ERROR: a ledger keyed by comment id (object, not array) is refused, rows not dropped" {
  jq '.ledger = {"1": {"comment_id": 1, "resolved": false}}' "${state_file}" > "${state_file}.t" && mv "${state_file}.t" "${state_file}"
  before="${BATS_TEST_TMPDIR}/before.json"
  cp "${state_file}" "${before}"
  run "${SCRIPT}" "${state_file}" 3
  [ "${status}" -eq 2 ]
  [[ "${output}" == BACKFILL_ERROR=* ]]
  [[ "${output}" == *"ledger array"* ]]
  cmp "${before}" "${state_file}"
}

@test "BACKFILL_ERROR: a missing ledger is refused, not fabricated as []" {
  jq 'del(.ledger)' "${state_file}" > "${state_file}.t" && mv "${state_file}.t" "${state_file}"
  before="${BATS_TEST_TMPDIR}/before.json"
  cp "${state_file}" "${before}"
  run "${SCRIPT}" "${state_file}" 3
  [ "${status}" -eq 2 ]
  [[ "${output}" == BACKFILL_ERROR=* ]]
  [[ "${output}" == *"ledger array"* ]]
  cmp "${before}" "${state_file}"
}

@test "does not gate on sweep cleanliness itself -- runs regardless of any unresolved thread state" {
  # This script has no notion of "clean sweep" at all; it only reads round/source/reply-flag/
  # resolved off the ledger rows it's handed. That judgement is the caller's (review-clerk.md's
  # Sweep step), made before invoking this script at all -- there is nothing in the state file
  # schema for it to check. This test simply documents that no such gate exists, by backfilling
  # normally regardless.
  run "${SCRIPT}" "${state_file}" 3
  [ "${status}" -eq 0 ]
  [[ "${output}" == "BACKFILL_RESOLVED "* ]]
}

@test "the round argument must be the round the state file is on" {
  # The header says this acts on the current round's rows, but the argument was trusted, so a
  # mistyped or stale one quietly marked a PREVIOUS round's rows resolved -- rows whose threads
  # nobody re-checked, in a round already closed. record-extra-commit.sh carries the same
  # cross-check.
  before=$(jq -c '[.ledger[] | .resolved]' "${state_file}")
  run "${SCRIPT}" "${state_file}" 1
  [ "${status}" -eq 2 ]
  [[ "${output}" == *"not the round this state file is on"* ]]
  # Nothing written: the resolved flags are exactly as they were.
  [ "$(jq -c '[.ledger[] | .resolved]' "${state_file}")" = "${before}" ]

  # A state file with no round of its own cannot have the argument checked against it, which is
  # its own refusal rather than a silent pass. Same message as a round of the wrong TYPE: both mean
  # the file's own round is unreadable, and the check refuses rather than proceeding either way.
  jq 'del(.round)' "${state_file}" > "${state_file}.tmp" && mv "${state_file}.tmp" "${state_file}"
  run "${SCRIPT}" "${state_file}" 2
  [ "${status}" -eq 2 ]
  [[ "${output}" == *"missing or is not a positive integer"* ]]
}

@test "BACKFILL_ERROR: a state round that is not a JSON number is refused, not fed to bash arithmetic" {
  # `$((10#${state_round}))` on a non-numeral does not merely compare wrongly -- it SKIPS the
  # comparison: bash prints `10#abc: value too great for base` and carries on past it.
  for bad in '"abc"' '{"a":1}' 'true' '3.5' '-1'; do
    jq -n --argjson r "${bad}" '{round: $r, ledger: [
      {comment_id: 1, round: 3, source: "copilot", review_id: 9, reply_posted: true, resolved: false}]}' \
      > "${state_file}"
    run "${SCRIPT}" "${state_file}" 3
    [ "${status}" -eq 2 ] || { echo "round ${bad} was accepted"; false; }
    [[ "${output}" == *"not a positive integer"* ]]
    [ "$(jq -r '.ledger[0].resolved' "${state_file}")" = "false" ]
  done
}

@test "BACKFILL_ERROR: a stringified round is a schema violation, not a legal round" {
  # `"3"` passed before, because the arithmetic saw a numeral. jq compares types.
  jq -n '{round: "3", ledger: [
    {comment_id: 1, round: 3, source: "copilot", review_id: 9, reply_posted: true, resolved: false}]}' \
    > "${state_file}"
  run "${SCRIPT}" "${state_file}" 3
  [ "${status}" -eq 2 ]
  [[ "${output}" == *"not a positive integer"* ]]
  [ "$(jq -r '.ledger[0].resolved' "${state_file}")" = "false" ]
}
