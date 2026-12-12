#!/usr/bin/env bats
# Tests for close-phase.sh -- the orchestrator's terminal `phase` write, derived from
# (closing-path mode, close-round.sh terminal token). The mode names which path is concluding.
# The mapping lives in a script so every close path makes the terminal write, and a missed or
# wrong `phase` fails a test here instead of depending on a prose rule.
#
# The illegal combinations get as much coverage as the legal ones, deliberately. `verification-only`
# and `empty-verdict` both run sweep + CI with no push but conclude ROUND_CLOSED at different
# phases, so the mode must be exact. A mapping that silently accepted every (mode, token) pair would
# write a confident wrong value for a close that was built wrong -- which is a worse failure than
# the missed write it replaces, because close-round-metrics.sh's gate would then see a legal-looking
# phase and let the round through.
#
# No stubs except the install-time guard case, which stubs `jq` to simulate a producer that
# exits 0 having written nothing -- see that test's own comment. Otherwise the script touches
# only the state file, jq, and date.
#
# The state file is the loop's only durable record and lives untracked in `.git/`, so a write that
# rebuilds it from an unreadable root (empty file, JSON null) is unrecoverable -- which is why the
# root-shape-guard cases below assert the file is byte-identical afterwards via `cmp`, not merely
# that the exit code is 2.

load 'test_helper'

SCRIPT="${BATS_TEST_DIRNAME}/../close-phase.sh"
METRICS="${BATS_TEST_DIRNAME}/../close-round-metrics.sh"

setup() {
  state_file="${BATS_TEST_TMPDIR}/state.json"
  jq -n '{schema: 4, round: 3, baseline: 100, phase: "fixed",
          session_head: "aaa", head_sha: "bbb",
          processed_reviews: [{round: 3, review_ids: [110], new_comment_count: 1}],
          ledger: [{comment_id: 1, round: 3, verdict: "accept", reply_posted: true, resolved: true}],
          updated_at: "2020-01-01T00:00:00Z"}' > "${state_file}"
}

phase_of() { jq -r '.phase' "${state_file}"; }

@test "full-close + ROUND_CLOSED writes round-closed" {
  run "${SCRIPT}" "${state_file}" full-close ROUND_CLOSED
  [ "${status}" -eq 0 ]
  [ "${output}" = "PHASE_WRITTEN phase=round-closed mode=full-close token=ROUND_CLOSED" ]
  [ "$(phase_of)" = "round-closed" ]
}

@test "verification-only + ROUND_CLOSED writes round-closed" {
  run "${SCRIPT}" "${state_file}" verification-only ROUND_CLOSED
  [ "${status}" -eq 0 ]
  [ "$(phase_of)" = "round-closed" ]
}

@test "empty-verdict + ROUND_CLOSED writes review-received, not round-closed" {
  # The distinction the fourth mode exists for. Step 3's empty-verdict path uses its own evidence
  # mode and is not closing a round of its own, so its phase must stay "review-received". The caller
  # carries that same closing mode into this script.
  jq '.phase = "review-received" | .ledger = []' "${state_file}" > "${state_file}.t" && mv "${state_file}.t" "${state_file}"
  run "${SCRIPT}" "${state_file}" empty-verdict ROUND_CLOSED
  [ "${status}" -eq 0 ]
  [ "${output}" = "PHASE_WRITTEN phase=review-received mode=empty-verdict token=ROUND_CLOSED" ]
  [ "$(phase_of)" = "review-received" ]
}

@test "empty-verdict -> CI_PENDING -> recheck's own ROUND_CLOSED still writes review-received" {
  # Step 3's empty-verdict close returns CI_PENDING (ci-failed); close-round.sh reruns the recheck
  # with mode empty-verdict, so the recheck's own ROUND_CLOSED must still write review-received.
  # (verification-only, ROUND_CLOSED) on this path would write
  # "round-closed", which close-round-metrics.sh's gate accepts unconditionally.
  jq '.phase = "review-received" | .ledger = []' "${state_file}" > "${state_file}.t" && mv "${state_file}.t" "${state_file}"
  run "${SCRIPT}" "${state_file}" empty-verdict CI_PENDING
  [ "${status}" -eq 0 ]
  [ "$(phase_of)" = "ci-failed" ]

  run "${SCRIPT}" "${state_file}" empty-verdict ROUND_CLOSED
  [ "${status}" -eq 0 ]
  [ "$(phase_of)" = "review-received" ]
  [ "$(phase_of)" != "round-closed" ]
}

@test "every CI failure token writes ci-failed, in every mode that can produce one" {
  for mode in full-close verification-only empty-verdict; do
    for token in CI_PENDING CI_CHECK_ERROR CI_SIMPLE_FAIL CI_COMPLEX_FAIL; do
      jq '.phase = "fixed"' "${state_file}" > "${state_file}.t" && mv "${state_file}.t" "${state_file}"
      run "${SCRIPT}" "${state_file}" "${mode}" "${token}"
      [ "${status}" -eq 0 ] || { echo "${mode}/${token}: ${output}"; false; }
      [ "$(phase_of)" = "ci-failed" ] || { echo "${mode}/${token} wrote $(phase_of)"; false; }
    done
  done
}

@test "an aborted full-close leaves the phase alone and does not touch the file at all" {
  # PUSH_FAILED / SWEEP_INCOMPLETE / REPLY_RESOLVE_ERROR stop the close before it concludes
  # anything, so the round's real state is still the earlier phase and SKILL.md's per-row resume
  # checks own the recovery. Writing "error" here would be actively wrong -- that phase's
  # promise-boundary row routes recovery to a watch-review.sh re-run.
  for token in PUSH_FAILED SWEEP_INCOMPLETE REPLY_RESOLVE_ERROR; do
    before=$(cat "${state_file}")
    run "${SCRIPT}" "${state_file}" full-close "${token}"
    [ "${status}" -eq 0 ] || { echo "${token}: ${output}"; false; }
    [ "${output}" = "PHASE_UNCHANGED phase=fixed mode=full-close token=${token}" ]
    # Byte-identical: not even updated_at moves, so "unchanged" is literally true.
    [ "$(cat "${state_file}")" = "${before}" ]
  done
}

@test "verification-only and empty-verdict accept SWEEP_INCOMPLETE, since both run the sweep" {
  for mode in verification-only empty-verdict; do
    run "${SCRIPT}" "${state_file}" "${mode}" SWEEP_INCOMPLETE
    [ "${status}" -eq 0 ] || { echo "${mode}: ${output}"; false; }
    [[ "${output}" == "PHASE_UNCHANGED phase=fixed mode=${mode} "* ]]
  done
}

@test "PHASE_ERROR: only a full round-close carries a push go-ahead" {
  for mode in verification-only empty-verdict; do
    run "${SCRIPT}" "${state_file}" "${mode}" PUSH_FAILED
    [ "${status}" -eq 2 ] || { echo "${mode}: ${output}"; false; }
    [[ "${output}" == *"push go-ahead"* ]]
    [ "$(phase_of)" = "fixed" ]
  done
}

@test "PHASE_ERROR: only a full round-close runs the state-derived reply-round stage" {
  for mode in verification-only empty-verdict; do
    run "${SCRIPT}" "${state_file}" "${mode}" REPLY_RESOLVE_ERROR
    [ "${status}" -eq 2 ] || { echo "${mode}: ${output}"; false; }
    [[ "${output}" == *"state-derived reply-round stage"* ]]
    [ "$(phase_of)" = "fixed" ]
  done
}

@test "PHASE_ERROR: an unknown mode is refused rather than defaulted to full-close" {
  run "${SCRIPT}" "${state_file}" full_close ROUND_CLOSED
  [ "${status}" -eq 2 ]
  [[ "${output}" == *"unknown closing mode 'full_close'"* ]]
  [ "$(phase_of)" = "fixed" ]

  # "resume with an already-landed push" is a full round-close, not another narrow mode --
  # SKILL.md's mode list says so explicitly. Passing it as a mode is a caller error.
  run "${SCRIPT}" "${state_file}" resume ROUND_CLOSED
  [ "${status}" -eq 2 ]
  [[ "${output}" == *"unknown closing mode 'resume'"* ]]
}

@test "PHASE_ERROR: a token outside review-clerk.md's closed vocabulary is refused" {
  run "${SCRIPT}" "${state_file}" full-close CI_GREEN
  [ "${status}" -eq 2 ]
  [[ "${output}" == *"unknown terminal token 'CI_GREEN'"* ]]
  # CI_GREEN is real, but it is the CI gate's internal result, not a final-message token -- a caller
  # reading the wrong line of the clerk's output is exactly the mistake worth catching.
  [ "$(phase_of)" = "fixed" ]

  run "${SCRIPT}" "${state_file}" full-close ROUND_CLOSE
  [ "${status}" -eq 2 ]
  [[ "${output}" == *"unknown terminal token 'ROUND_CLOSE'"* ]]
}

@test "PHASE_ERROR: the whole final-message line is refused, not silently trimmed to its first word" {
  # Accepting a trimmed leading word would also accept a line whose leading word is not a token.
  run "${SCRIPT}" "${state_file}" full-close "ROUND_CLOSED unresolved=0 foreign=0 ci=green head=abc123"
  [ "${status}" -eq 2 ]
  [[ "${output}" == *"contains whitespace"* ]]
  [[ "${output}" == *"bare leading token word"* ]]
  [ "$(phase_of)" = "fixed" ]
}

@test "PHASE_ERROR: a missing state file, and missing arguments" {
  run "${SCRIPT}" "${BATS_TEST_TMPDIR}/nope.json" full-close ROUND_CLOSED
  [ "${status}" -eq 2 ]
  [[ "${output}" == *"state file not found"* ]]

  run "${SCRIPT}"
  [ "${status}" -ne 0 ]
  run "${SCRIPT}" "${state_file}"
  [ "${status}" -ne 0 ]
  run "${SCRIPT}" "${state_file}" full-close
  [ "${status}" -ne 0 ]
}

@test "PHASE_ERROR: an empty state file is refused, not silently rebuilt" {
  # jq exits 0 with no output on empty input, so without the root-shape guard the write branch's
  # own `if jq ...` would succeed and rebuild the whole file from nothing -- a real data-loss bug,
  # not a hypothetical.
  : > "${state_file}"
  before="${BATS_TEST_TMPDIR}/before.json"
  cp "${state_file}" "${before}"
  run "${SCRIPT}" "${state_file}" full-close ROUND_CLOSED
  [ "${status}" -eq 2 ]
  [[ "${output}" == PHASE_ERROR=* ]]
  [[ "${output}" == *"JSON object"* ]]
  cmp "${before}" "${state_file}"
  [ ! -s "${state_file}" ]
}

@test "PHASE_ERROR: a JSON null root is refused, not silently rebuilt" {
  # jq turns a null root into a brand-new object via `.field = value`, so without the guard this
  # discards round/baseline/ledger/processed_reviews and reports success.
  printf 'null' > "${state_file}"
  before="${BATS_TEST_TMPDIR}/before.json"
  cp "${state_file}" "${before}"
  run "${SCRIPT}" "${state_file}" full-close ROUND_CLOSED
  [ "${status}" -eq 2 ]
  [[ "${output}" == PHASE_ERROR=* ]]
  [[ "${output}" == *"JSON object"* ]]
  cmp "${before}" "${state_file}"
}

@test "PHASE_ERROR: an array root already failed before the guard, now with a real diagnostic" {
  # This shape already exited 2 via the write branch's own failure path -- the guard doesn't newly
  # close a hole here, it upgrades a misleading "failed to write phase" into a message that names
  # the actual cause.
  printf '[1,2]' > "${state_file}"
  before="${BATS_TEST_TMPDIR}/before.json"
  cp "${state_file}" "${before}"
  run "${SCRIPT}" "${state_file}" full-close ROUND_CLOSED
  [ "${status}" -eq 2 ]
  [[ "${output}" == PHASE_ERROR=* ]]
  [[ "${output}" == *"JSON object"* ]]
  cmp "${before}" "${state_file}"
}

@test "PHASE_ERROR: truncated JSON already failed before the guard, now with a real diagnostic" {
  # Same as the array-root case: already exit 2 via the write branch, the guard just names why.
  printf '{"phase": ' > "${state_file}"
  before="${BATS_TEST_TMPDIR}/before.json"
  cp "${state_file}" "${before}"
  run "${SCRIPT}" "${state_file}" full-close ROUND_CLOSED
  [ "${status}" -eq 2 ]
  [[ "${output}" == PHASE_ERROR=* ]]
  [[ "${output}" == *"JSON object"* ]]
  cmp "${before}" "${state_file}"
}

@test "PHASE_ERROR: two concatenated JSON objects are refused, not silently doubled" {
  # jq -e's exit status reflects only the LAST document's truthiness, so `{} {}` passes a bare
  # `type == "object"` check -- and the write below would then emit one rewritten copy per input
  # document, silently doubling the state file while still reporting PHASE_WRITTEN.
  printf '{} {}' > "${state_file}"
  before="${BATS_TEST_TMPDIR}/before.json"
  cp "${state_file}" "${before}"
  run "${SCRIPT}" "${state_file}" full-close ROUND_CLOSED
  [ "${status}" -eq 2 ]
  [[ "${output}" == PHASE_ERROR=* ]]
  [[ "${output}" == *"single JSON object"* ]]
  cmp "${before}" "${state_file}"
}

@test "re-running the same call is idempotent, so a resumed orchestrator may simply repeat it" {
  run "${SCRIPT}" "${state_file}" full-close ROUND_CLOSED
  [ "${status}" -eq 0 ]
  run "${SCRIPT}" "${state_file}" full-close ROUND_CLOSED
  [ "${status}" -eq 0 ]
  [ "$(phase_of)" = "round-closed" ]
}

@test "writes only the top-level phase and updated_at, and never a per-row phase" {
  run "${SCRIPT}" "${state_file}" full-close ROUND_CLOSED
  [ "${status}" -eq 0 ]
  [ "$(jq -r '.updated_at' "${state_file}")" != "2020-01-01T00:00:00Z" ]
  [ "$(jq '[.ledger[] | select(has("phase") or has("updated_at"))] | length' "${state_file}")" -eq 0 ]
  # Everything else is untouched.
  [ "$(jq -r '.baseline' "${state_file}")" = "100" ]
  [ "$(jq -r '.round' "${state_file}")" = "3" ]
  [ "$(jq -c '.processed_reviews' "${state_file}")" = '[{"round":3,"review_ids":[110],"new_comment_count":1}]' ]
  [ "$(jq -r '.ledger[0].resolved' "${state_file}")" = "true" ]
}

@test "the phases it writes are exactly the ones close-round-metrics.sh's gate accepts" {
  # The two scripts are deliberately separate -- one writes the field, the other refuses to compute
  # on a wrong value, and the gate keeps verifying independently of who writes.
  # Separate does not mean free to drift: this drives both in sequence against a real repo, so a
  # future edit to either vocabulary fails here rather than at Step 6 of a live round.
  repo_dir="${BATS_TEST_TMPDIR}/checkout"
  git init -q "${repo_dir}"
  git -C "${repo_dir}" config user.email test@example.com
  git -C "${repo_dir}" config user.name "Test"
  mkdir -p "${repo_dir}/contract"
  printf 'l1\nl2\n' > "${repo_dir}/contract/spec.md"
  git -C "${repo_dir}" add .
  git -C "${repo_dir}" commit -q -m base
  base=$(git -C "${repo_dir}" rev-parse HEAD)
  printf 'l1\nl2\nl3\n' > "${repo_dir}/contract/spec.md"
  git -C "${repo_dir}" commit -q -am round
  tip=$(git -C "${repo_dir}" rev-parse HEAD)

  # A full close: close-phase writes round-closed, the gate accepts it and computes.
  jq --arg sh "${base}" --arg hs "${tip}" '.session_head = $sh | .head_sha = $hs | .ledger[0].commits = [$hs]' \
    "${state_file}" > "${state_file}.t" && mv "${state_file}.t" "${state_file}"
  run "${SCRIPT}" "${state_file}" full-close ROUND_CLOSED
  [ "${status}" -eq 0 ]
  run "${METRICS}" "${repo_dir}" "${state_file}" contract
  [ "${status}" -eq 0 ] || { echo "gate rejected close-phase's value: ${output}"; false; }
  [[ "${output}" == *"baseline=110"* ]]

  # Step 3's empty-verdict path: close-phase writes review-received, which the gate accepts only
  # because that round seeded zero ledger rows -- the property that makes the path legitimate.
  jq --arg sh "${base}" --arg hs "${tip}" \
     '.phase = "fixed" | .baseline = 100 | .ledger = [] | .session_head = $sh | .head_sha = $hs' \
    "${state_file}" > "${state_file}.t" && mv "${state_file}.t" "${state_file}"
  run "${SCRIPT}" "${state_file}" empty-verdict ROUND_CLOSED
  [ "${status}" -eq 0 ]
  run "${METRICS}" "${repo_dir}" "${state_file}" contract
  [ "${status}" -eq 0 ] || { echo "gate rejected close-phase's value: ${output}"; false; }

  # And the gate still refuses ci-failed at Step 6, which is why close-phase writing it is a stop
  # rather than a pass-through.
  jq '.phase = "fixed"' "${state_file}" > "${state_file}.t" && mv "${state_file}.t" "${state_file}"
  run "${SCRIPT}" "${state_file}" full-close CI_PENDING
  [ "${status}" -eq 0 ]
  run "${METRICS}" "${repo_dir}" "${state_file}" contract
  [ "${status}" -eq 2 ]
  [[ "${output}" == *'phase is "ci-failed"'* ]]
}

@test "PHASE_ERROR: an errored/empty producer cannot install -- the install-time guard (issue #100)" {
  # The input guard above runs on the ORIGINAL file; this one runs on what is about to replace it.
  # jq is stubbed so only the phase write (identified by its `.phase = $p` filter, absent from the
  # read-only guard and read calls) exits 0 having written nothing. Without the check, `mv`
  # installs that empty temp and the script still reports PHASE_WRITTEN.
  setup_stub_path
  real_jq="$(command -v jq)"
  stub_bin jq <<EOF
#!/usr/bin/env bash
real_jq="${real_jq}"
for a in "\$@"; do
  case "\$a" in
    *'.phase = \$p'*) exit 0 ;;
  esac
done
exec "\${real_jq}" "\$@"
EOF
  before="${BATS_TEST_TMPDIR}/before.json"
  cp "${state_file}" "${before}"

  run "${SCRIPT}" "${state_file}" full-close ROUND_CLOSED
  [ "${status}" -eq 2 ]
  [[ "${output}" == PHASE_ERROR=* ]]
  [[ "${output}" == *"invalid or empty state file"* ]]
  cmp "${before}" "${state_file}"
  [ -s "${state_file}" ]
}
