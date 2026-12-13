#!/usr/bin/env bats
# Tests for ci-gate.sh -- review-clerk's CI gate (Step 5), mechanical half.

load 'test_helper'

SCRIPT="${BATS_TEST_DIRNAME}/../ci-gate.sh"
HEAD_SHA=aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa

setup() {
  setup_stub_path
  export POLL_MAX=1
  export POLL_INTERVAL=0
  export GRACE_ITERATIONS=1
  export SETTLE_ITERATIONS=1
}

# Independent endpoint counters distinguish cadence polls, history, and the final latest read.
setup_ci_sequence() {
  export CI_SEQUENCE="$1"
  export CI_SEQUENCE_FILE="${FIXTURES}/ci_completeness_sequences.json"
  export CI_SEQUENCE_DIR="${BATS_TEST_TMPDIR}/sequence"
  mkdir -p "${CI_SEQUENCE_DIR}"
  unset SETTLE_ITERATIONS
  export POLL_MAX=6
  stub_bin sequence-gh <<'EOF'
#!/usr/bin/env bash
set -eu
printf '%s\n' "$*" >> "${CI_SEQUENCE_DIR}/calls"
case "$*" in
  "api --hostname github.com --paginate --slurp repos/o/r/commits/aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa/check-runs?per_page=100&filter=all")
    touch "${CI_SEQUENCE_DIR}/history-seen"
    case "${CI_HISTORY_ERROR:-}" in
      transport) exit 1 ;;
      pages) echo '[]'; exit 0 ;;
      shape) echo '[{"check_runs":null}]'; exit 0 ;;
    esac
    jq --arg s "${CI_SEQUENCE}" '. as $f | .scenarios[$s] | .history // .polls[0] |
      $f.snapshots[.] | [.check_runs[] | {check_runs:[.]}] |
      if length == 0 then [{check_runs:[]}] else . end' "${CI_SEQUENCE_FILE}"
    exit 0 ;;
  "api --hostname github.com --paginate --slurp repos/o/r/commits/aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa/check-runs?per_page=100")
    key=check_runs ;;
  "api --hostname github.com --paginate --slurp repos/o/r/actions/runs?head_sha=aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa&per_page=100")
    key=workflow_runs ;;
  *"/status --jq [.state, .total_count]"*) printf '%s\t%s\n' "${CI_LEGACY_STATE:-success}" "${CI_LEGACY_TOTAL:-0}"; exit 0 ;;
  *"/status"*) echo '{"context":"legacy","description":"failed","target_url":"https://example.com"}'; exit 0 ;;
  "run view 111 --log-failed --repo github.com/o/r") echo 'build failed'; exit 0 ;;
  *) echo "unexpected gh call: $*" >&2; exit 9 ;;
esac
counter="${CI_SEQUENCE_DIR}/${key}"
n=0
[ ! -f "${counter}" ] || n=$(cat "${counter}")
n=$((n + 1))
printf '%s\n' "${n}" > "${counter}"
if [ "${CI_SEQUENCE}" = association_gap ]; then
  if [ "${key}" = workflow_runs ]; then snapshot=unassociated_failure
  elif [ -f "${CI_SEQUENCE_DIR}/history-seen" ]; then snapshot=failed_check
  else snapshot=empty; fi
  jq --arg k "${key}" --arg p "${snapshot}" '[{($k): .snapshots[$p][$k]}]' "${CI_SEQUENCE_FILE}"
else
  jq --arg s "${CI_SEQUENCE}" --arg k "${key}" --argjson n "${n}" '. as $f |
    .scenarios[$s].polls | .[([$n, length] | min) - 1] |
    [{($k): $f.snapshots[.][$k]}]' "${CI_SEQUENCE_FILE}"
fi
EOF
  export GH_BIN="${STUB_BIN}/sequence-gh"
  stub_bin sleep <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "${CI_SEQUENCE_DIR}/sleeps"
EOF
}

assert_ci_sequence() {
  local expected_status="$1" expected_reads="$2"
  [ "${status}" -eq "${expected_status}" ] || { echo "status=${status}: ${output}"; return 1; }
  [ "$(cat "${CI_SEQUENCE_DIR}/check_runs")" -eq "${expected_reads}" ] || {
    echo "latest reads=$(cat "${CI_SEQUENCE_DIR}/check_runs"): ${output}"; return 1;
  }
}

@test "completeness: association history includes older distinct failed runs without judging historical failures" {
  setup_ci_sequence association
  export SETTLE_ITERATIONS=1
  run "${SCRIPT}" o r "${HEAD_SHA}"
  assert_ci_sequence 0 2
  [ "${output}" = "CI_GREEN head=${HEAD_SHA}" ]
  [ -f "${CI_SEQUENCE_DIR}/history-seen" ]
}

@test "completeness: history precedes latest classification so a between-fetch failure is not suppressed" {
  setup_ci_sequence association_gap
  export SETTLE_ITERATIONS=1
  run "${SCRIPT}" o r "${HEAD_SHA}"
  assert_ci_sequence 3 2
  [[ "${output}" == *'"check_run_id":1'* ]]
  [[ "${output}" == *'bad_workflow_runs=[]'* ]]
}

@test "completeness: associations union the classified current snapshot with older history" {
  setup_ci_sequence association_union
  export SETTLE_ITERATIONS=1
  run "${SCRIPT}" o r "${HEAD_SHA}"
  assert_ci_sequence 3 2
  [[ "${output}" == *'"check_run_id":1'* ]]
  [[ "${output}" == *'bad_workflow_runs=[]'* ]]
}

@test "completeness: default stable complete set needs two cadence observations before final confirmation" {
  setup_ci_sequence stable
  export POLL_INTERVAL=15
  run "${SCRIPT}" o r "${HEAD_SHA}"
  assert_ci_sequence 0 3
  [ "$(cat "${CI_SEQUENCE_DIR}/workflow_runs")" -eq 3 ]
  [ "$(cat "${CI_SEQUENCE_DIR}/sleeps")" = 15 ]
  [ "${output}" = "CI_GREEN head=${HEAD_SHA}" ]
}

@test "completeness: default settling observes check growth pending then stable completion" {
  setup_ci_sequence check_growth
  run "${SCRIPT}" o r "${HEAD_SHA}"
  assert_ci_sequence 0 5
  [ "${output}" = "CI_GREEN head=${HEAD_SHA}" ]
}

@test "completeness: default settling observes workflow growth pending then stable completion" {
  setup_ci_sequence workflow_growth
  run "${SCRIPT}" o r "${HEAD_SHA}"
  assert_ci_sequence 0 5
  [ "${output}" = "CI_GREEN head=${HEAD_SHA}" ]
}

@test "completeness: a workflow arriving after two complete reads cannot false-green" {
  setup_ci_sequence late_pending
  run "${SCRIPT}" o r "${HEAD_SHA}"
  assert_ci_sequence 1 3
  [ "${output}" = "CI_PENDING checks=[\"lint\"] head=${HEAD_SHA}" ]
}

@test "completeness: same count and names with replaced check IDs reset stability" {
  setup_ci_sequence check_replacement
  run "${SCRIPT}" o r "${HEAD_SHA}"
  assert_ci_sequence 0 4
}

@test "completeness: same count and names with replaced workflow IDs reset stability" {
  setup_ci_sequence workflow_replacement
  run "${SCRIPT}" o r "${HEAD_SHA}"
  assert_ci_sequence 0 4
}

@test "completeness: pending resets stability even when identities do not change" {
  setup_ci_sequence pending_reset
  run "${SCRIPT}" o r "${HEAD_SHA}"
  assert_ci_sequence 0 5
}

@test "completeness: completed check growth at FINAL still needs settling" {
  setup_ci_sequence final_check_growth
  run "${SCRIPT}" o r "${HEAD_SHA}"
  assert_ci_sequence 1 3
  [ "${output}" = "CI_PENDING checks=[\"signal-set-settling\"] head=${HEAD_SHA}" ]
}

@test "completeness: completed workflow growth at FINAL still needs settling" {
  setup_ci_sequence final_workflow_growth
  run "${SCRIPT}" o r "${HEAD_SHA}"
  assert_ci_sequence 1 3
  [ "${output}" = "CI_PENDING checks=[\"signal-set-settling\"] head=${HEAD_SHA}" ]
}

@test "completeness: no-signal registration grace remains sufficient without a second settling window" {
  setup_ci_sequence empty_grace
  run "${SCRIPT}" o r "${HEAD_SHA}"
  assert_ci_sequence 0 3
  [ "${output}" = "CI_GREEN head=${HEAD_SHA}" ]
}

@test "completeness: completed signals first seen after grace at FINAL cannot false-green" {
  setup_ci_sequence final_after_grace
  run "${SCRIPT}" o r "${HEAD_SHA}"
  assert_ci_sequence 1 3
  [ "${output}" = "CI_PENDING checks=[\"signal-set-settling\"] head=${HEAD_SHA}" ]
}

@test "completeness: settling timeout never promotes a single complete observation to green" {
  setup_ci_sequence stable
  export POLL_MAX=1
  run "${SCRIPT}" o r "${HEAD_SHA}"
  assert_ci_sequence 1 2
  [ "${output}" = "CI_PENDING checks=[\"signal-set-settling\"] head=${HEAD_SHA}" ]
}

@test "completeness: settling timeout preserves known failures and unknown conclusion errors" {
  for scenario in failure workflow_failure unknown workflow_unknown; do
    setup_ci_sequence "${scenario}"
    rm -f "${CI_SEQUENCE_DIR}/check_runs" "${CI_SEQUENCE_DIR}/workflow_runs"
    export POLL_MAX=1
    run "${SCRIPT}" o r "${HEAD_SHA}"
    case "${scenario}" in
      *unknown) assert_ci_sequence 2 2; [[ "${output}" == CI_CHECK_ERROR* ]] ;;
      *) assert_ci_sequence 3 2; [[ "${output}" == CI_FAILING* ]] ;;
    esac
  done
}

@test "completeness: settling timeout preserves legacy failures" {
  setup_ci_sequence stable
  export POLL_MAX=1 CI_LEGACY_STATE=failure CI_LEGACY_TOTAL=1
  run "${SCRIPT}" o r "${HEAD_SHA}"
  assert_ci_sequence 3 2
  [[ "${output}" == CI_FAILING* ]]
}

@test "completeness: association transport and malformed page errors stay fail-loud" {
  for error in transport pages shape; do
    setup_ci_sequence stable
    rm -f "${CI_SEQUENCE_DIR}/check_runs" "${CI_SEQUENCE_DIR}/workflow_runs"
    export CI_HISTORY_ERROR="${error}" SETTLE_ITERATIONS=1
    run "${SCRIPT}" o r "${HEAD_SHA}"
    [ "${status}" -eq 2 ] || { echo "${error}: ${output}"; false; }
    [[ "${output}" == CI_CHECK_ERROR* ]]
  done
}

@test "completeness: an explicit longer settling window uses the same cadence" {
  setup_ci_sequence stable
  export SETTLE_ITERATIONS=3
  run "${SCRIPT}" o r "${HEAD_SHA}"
  assert_ci_sequence 0 4
  [ "${output}" = "CI_GREEN head=${HEAD_SHA}" ]
}

@test "completeness: own Copilot IDs may grow or change without resetting ordinary CI stability" {
  setup_ci_sequence copilot_growth
  run "${SCRIPT}" o r "${HEAD_SHA}"
  assert_ci_sequence 0 3
  [ "${output}" = "CI_GREEN head=${HEAD_SHA}" ]
}

@test "completeness: API ordering does not change the stable identity set" {
  setup_ci_sequence reordered
  run "${SCRIPT}" o r "${HEAD_SHA}"
  assert_ci_sequence 0 3
  [ "${output}" = "CI_GREEN head=${HEAD_SHA}" ]
}

@test "completeness: final changed signals preserve failure and error classification" {
  for scenario in final_failure final_unknown; do
    setup_ci_sequence "${scenario}"
    rm -f "${CI_SEQUENCE_DIR}/check_runs" "${CI_SEQUENCE_DIR}/workflow_runs"
    run "${SCRIPT}" o r "${HEAD_SHA}"
    case "${scenario}" in
      final_failure) assert_ci_sequence 3 3; [[ "${output}" == CI_FAILING* ]] ;;
      final_unknown) assert_ci_sequence 2 3; [[ "${output}" == CI_CHECK_ERROR* ]] ;;
    esac
  done
}

@test "completeness: settling pending stops at CI_PENDING" {
  setup_ci_sequence stable
  export POLL_MAX=1
  run "${SCRIPT}" o r "${HEAD_SHA}"
  assert_ci_sequence 1 2
}

@test "CI failure JSON preserves complete identities while bounding logs with explicit provenance" {
  setup_ci_sequence failure
  export SETTLE_ITERATIONS=1
  sequence_gh="${GH_BIN}"
  stub_bin long-gh <<EOF
#!/usr/bin/env bash
case "\$*" in
  "run view 111 --log-failed --repo github.com/o/r") python3 -c 'print("é"*50000,end="")' ;;
  "api --hostname github.com --paginate repos/o/r/commits/${HEAD_SHA}/status"*) python3 -c 'import json; print(json.dumps({"context":"legacy","description":"x"*50000,"target_url":"https://example.com"}))' ;;
  *) exec "${sequence_gh}" "\$@" ;;
esac
EOF
  export GH_BIN="${STUB_BIN}/long-gh"
  run "${SCRIPT}" o r "${HEAD_SHA}"
  [ "${status}" -eq 3 ] || { echo "${output}"; false; }
  printf '%s' "${output}" | python3 -c '
import json, sys
line=sys.stdin.read()
a,end=json.JSONDecoder().raw_decode(line[len("CI_FAILING failing_checks="):])
assert len(a)==1 and a[0]["check_run_id"]==1 and a[0]["run_id"]=="111", a
log=a[0]["log_excerpt"]
assert log.startswith("[truncated bytes=100000 digest=sha256:"), log[:100]
assert len(log.encode()) < 16600
assert " legacy_failing=[] bad_workflow_runs=[] head=" in line
'

  export CI_LEGACY_STATE=failure CI_LEGACY_TOTAL=1
  run "${SCRIPT}" o r "${HEAD_SHA}"
  [ "${status}" -eq 3 ]
  printf '%s' "${output}" | python3 -c '
import json, sys
line=sys.stdin.read()
a,_=json.JSONDecoder().raw_decode(line[len("CI_FAILING failing_checks="):])
b,_=json.JSONDecoder().raw_decode(line.split(" legacy_failing=",1)[1])
assert b[0]["context"]=="legacy" and b[0]["target_url"]=="https://example.com"
assert "[truncated bytes=50000 digest=sha256:" in b[0]["description"]
assert len(a[0]["log_excerpt"].encode()) + len(b[0]["description"].encode()) < 16700
'
}

@test "completeness: invalid settling settings fail before GitHub" {
  setup_ci_sequence stable
  for value in 0 -1 1.5 abc 02 999999999999999999999999; do
    export SETTLE_ITERATIONS="${value}"
    run "${SCRIPT}" o r "${HEAD_SHA}"
    [ "${status}" -eq 2 ] || { echo "${value}: ${output}"; false; }
    [ "${output}" = 'CI_CHECK_ERROR detail=invalid SETTLE_ITERATIONS' ]
  done
  [ ! -f "${CI_SEQUENCE_DIR}/calls" ]
}

@test "CI_GREEN: all checks completed+success, legacy total_count==0 treated as N/A not pending" {
  stub_bin gh <<EOF
#!/usr/bin/env bash
case "\$*" in
  *"check-runs?per_page=100"*) cat "${FIXTURES}/check_runs_green.json" ;;
  *"/status --jq"*) printf 'pending\t0\n' ;;
  *"/status "*"--paginate"*) echo '[]' ;;
  *"actions/runs?head_sha="*) cat "${FIXTURES}/actions_runs_empty.json" ;;
  *) echo "unexpected gh call: \$*" >&2; exit 9 ;;
esac
EOF

  run "${SCRIPT}" o r "${HEAD_SHA}"
  [ "${status}" -eq 0 ]
  [ "${output}" = "CI_GREEN head=${HEAD_SHA}" ]
}

@test "CI_PENDING: a check-run with conclusion=null (still running) is never read as green" {
  stub_bin gh <<EOF
#!/usr/bin/env bash
case "\$*" in
  *"check-runs?per_page=100"*) cat "${FIXTURES}/check_runs_pending.json" ;;
  *"/status --jq"*) printf 'success\t0\n' ;;
  *"actions/runs?head_sha="*) cat "${FIXTURES}/actions_runs_empty.json" ;;
  *) echo "unexpected gh call: \$*" >&2; exit 9 ;;
esac
EOF

  run "${SCRIPT}" o r "${HEAD_SHA}"
  [ "${status}" -eq 1 ]
  [[ "${output}" == "CI_PENDING checks=[\"build\"] head=${HEAD_SHA}" ]]
}

@test "CI_PENDING preserves a check name containing a comma as one JSON element" {
  stub_bin gh <<EOF
#!/usr/bin/env bash
case "\$*" in
  *"check-runs?per_page=100"*) printf '%s\n' '[{"check_runs":[{"name":"lint,unit","status":"in_progress","conclusion":null,"id":1,"details_url":"https://github.com/o/r/actions/runs/111/jobs/222"}]}]' ;;
  *"/status --jq"*) printf 'success\t0\n' ;;
  *"actions/runs?head_sha="*) cat "${FIXTURES}/actions_runs_empty.json" ;;
  *) echo "unexpected gh call: \$*" >&2; exit 9 ;;
esac
EOF
  run "${SCRIPT}" o r "${HEAD_SHA}"
  [ "${status}" -eq 1 ]
  [ "${output}" = "CI_PENDING checks=[\"lint,unit\"] head=${HEAD_SHA}" ]
}

@test "own 'Running Copilot Code Review' run in_progress never gates CI liveness" {
  stub_bin gh <<EOF
#!/usr/bin/env bash
case "\$*" in
  *"check-runs?per_page=100"*) cat "${FIXTURES}/check_runs_green.json" ;;
  *"/status --jq"*) printf 'success\t0\n' ;;
  *"actions/runs?head_sha="*) cat "${FIXTURES}/actions_runs_copilot_excluded.json" ;;
  *) echo "unexpected gh call: \$*" >&2; exit 9 ;;
esac
EOF

  run "${SCRIPT}" o r "${HEAD_SHA}"
  [ "${status}" -eq 0 ]
  [ "${output}" = "CI_GREEN head=${HEAD_SHA}" ]
}

@test "CI_GREEN: an abandoned own-Copilot check-run (queued, parent run completed/failure) never gates CI" {
  # Reproduces the observed shape from this loop's own run: two genuinely completed/success
  # non-Copilot check-runs plus a queued copilot-pull-request-reviewer check-run whose parent
  # "Running Copilot Code Review" workflow run already completed with conclusion failure (a
  # re-triggered review abandoned/superseded it). The check-run object itself never
  # transitions past queued -- without the symmetric exclusion this pins CI_PENDING forever.
  stub_bin gh <<EOF
#!/usr/bin/env bash
case "\$*" in
  *"check-runs?per_page=100"*) cat "${FIXTURES}/check_runs_own_copilot_queued.json" ;;
  *"/status --jq"*) printf 'success\t0\n' ;;
  *"actions/runs?head_sha="*) cat "${FIXTURES}/actions_runs_copilot_failed.json" ;;
  *) echo "unexpected gh call: \$*" >&2; exit 9 ;;
esac
EOF

  run "${SCRIPT}" o r "${HEAD_SHA}"
  [ "${status}" -eq 0 ]
  [ "${output}" = "CI_GREEN head=${HEAD_SHA}" ]
}

@test "CI_PENDING: a queued copilot-pull-request-reviewer with an unparsable/missing details_url is never silently dropped" {
  # capture() on a non-matching (or absent) details_url produces NO output at all, so binding it
  # directly with `as $rstr` instead of wrapping it in `[...]` first makes the whole conjunct
  # produce zero outputs -- not `false` -- and `select(is_own_copilot_check($ids) | not)` silently
  # drops the check-run from every array it's applied to, instead of keeping it as pending. This
  # fixture carries two such check-runs named copilot-pull-request-reviewer: one with a details_url
  # that doesn't contain a /runs/<id>/ segment (third-party-shaped/malformed), one with no
  # details_url key at all. Neither is this loop's own check-run (their names match but they don't
  # resolve to a run id in $ids), so both must still surface as pending, by name, not vanish.
  stub_bin gh <<EOF
#!/usr/bin/env bash
case "\$*" in
  *"check-runs?per_page=100"*) cat "${FIXTURES}/check_runs_own_copilot_impostor_url.json" ;;
  *"/status --jq"*) printf 'success\t0\n' ;;
  *"actions/runs?head_sha="*) cat "${FIXTURES}/actions_runs_copilot_failed.json" ;;
  *) echo "unexpected gh call: \$*" >&2; exit 9 ;;
esac
EOF

  run "${SCRIPT}" o r "${HEAD_SHA}"
  [ "${status}" -eq 1 ]
  [[ "${output}" == "CI_PENDING checks=[\"copilot-pull-request-reviewer\",\"copilot-pull-request-reviewer\"] head=${HEAD_SHA}" ]]
}

@test "CI_PENDING: own-Copilot-only check-runs/workflow-runs still enter the registration grace window" {
  # Regression: total_checks must not count check-runs before the is_own_copilot_check exclusion,
  # or an own-Copilot-only check-runs snapshot made total_checks=1 and skipped the grace window
  # entirely -- even though wf_total is 0 and no APPLICABLE check has registered yet. With the
  # grace window still open (i < GRACE_ITERATIONS) this must stay CI_PENDING, not false-green.
  export GRACE_ITERATIONS=1
  stub_bin gh <<EOF
#!/usr/bin/env bash
case "\$*" in
  *"check-runs?per_page=100"*) cat "${FIXTURES}/check_runs_only_own_copilot.json" ;;
  *"/status --jq"*) printf 'pending\t0\n' ;;
  *"actions/runs?head_sha="*) cat "${FIXTURES}/actions_runs_only_copilot.json" ;;
  *) echo "unexpected gh call: \$*" >&2; exit 9 ;;
esac
EOF

  run "${SCRIPT}" o r "${HEAD_SHA}"
  [ "${status}" -eq 1 ]
  [[ "${output}" == "CI_PENDING checks=[\"workflow-runs\"] head=${HEAD_SHA}" ]]
}

@test "CI_GREEN: own-Copilot-only check-runs/workflow-runs settle green once the grace window is exhausted" {
  # Same fixtures as above, but with the grace window already exhausted (GRACE_ITERATIONS=0):
  # a truly not-applicable sha (only this loop's own Copilot run/check ever registered) must
  # still settle CI_GREEN, not hang forever.
  export GRACE_ITERATIONS=0
  stub_bin gh <<EOF
#!/usr/bin/env bash
case "\$*" in
  *"check-runs?per_page=100"*) cat "${FIXTURES}/check_runs_only_own_copilot.json" ;;
  *"/status --jq"*) printf 'pending\t0\n' ;;
  *"actions/runs?head_sha="*) cat "${FIXTURES}/actions_runs_only_copilot.json" ;;
  *) echo "unexpected gh call: \$*" >&2; exit 9 ;;
esac
EOF

  run "${SCRIPT}" o r "${HEAD_SHA}"
  [ "${status}" -eq 0 ]
  [ "${output}" = "CI_GREEN head=${HEAD_SHA}" ]
}

@test "CI_PENDING: a check-run that registers only on the final re-fetch is never read as green" {
  # Rejects the fail-open of the final classification: the bounded poll's
  # confirming fetch sees everything completed and breaks, but a check-run that then registers as
  # queued (conclusion=null) before the final re-fetch must still force CI_PENDING, not CI_GREEN.
  check_runs_calls="${BATS_TEST_TMPDIR}/check_runs_calls"
  echo 0 > "${check_runs_calls}"
  stub_bin gh <<EOF
#!/usr/bin/env bash
case "\$*" in
  *"check-runs?per_page=100&filter=all"*) cat "${FIXTURES}/check_runs_green.json" ;;
  *"check-runs?per_page=100"*)
    n=\$(( \$(cat "${check_runs_calls}") + 1 ))
    echo "\$n" > "${check_runs_calls}"
    if [ "\$n" -eq 1 ]; then
      cat "${FIXTURES}/check_runs_green.json"
    else
      cat "${FIXTURES}/check_runs_pending_after_registers.json"
    fi
    ;;
  *"/status --jq"*) printf 'success\t0\n' ;;
  *"actions/runs?head_sha="*) cat "${FIXTURES}/actions_runs_empty.json" ;;
  *) echo "unexpected gh call: \$*" >&2; exit 9 ;;
esac
EOF

  run "${SCRIPT}" o r "${HEAD_SHA}"
  [ "${status}" -eq 1 ]
  [[ "${output}" == "CI_PENDING checks=[\"lint\"] head=${HEAD_SHA}" ]]
}

@test "CI_PENDING: a workflow run that registers only on the final re-fetch is never read as green" {
  # Symmetry case: same fail-open, but for the workflow-runs re-fetch catches
  # startup_failure runs with no check-run behind them.
  wf_calls="${BATS_TEST_TMPDIR}/wf_calls"
  echo 0 > "${wf_calls}"
  stub_bin gh <<EOF
#!/usr/bin/env bash
case "\$*" in
  *"check-runs?per_page=100"*) cat "${FIXTURES}/check_runs_green.json" ;;
  *"/status --jq"*) printf 'success\t0\n' ;;
  *"actions/runs?head_sha="*)
    n=\$(( \$(cat "${wf_calls}") + 1 ))
    echo "\$n" > "${wf_calls}"
    if [ "\$n" -eq 1 ]; then
      cat "${FIXTURES}/actions_runs_empty.json"
    else
      cat "${FIXTURES}/actions_runs_pending_after_registers.json"
    fi
    ;;
  *) echo "unexpected gh call: \$*" >&2; exit 9 ;;
esac
EOF

  run "${SCRIPT}" o r "${HEAD_SHA}"
  [ "${status}" -eq 1 ]
  [[ "${output}" == "CI_PENDING checks=[\"other-workflow\"] head=${HEAD_SHA}" ]]
}

@test "CI_PENDING: a legacy status that registers pending only on the final re-fetch is never misfiled as failing" {
  # Third leg of the same re-assertion symmetry as the two cases above.
  # The bounded poll's confirming fetch sees the legacy aggregate as success, then a legacy context
  # registers as pending before the final re-fetch. The final classification gates on non-success,
  # not failing-only, so without a pending re-assert that context is emitted as a failing one ->
  # CI_FAILING -> the clerk's "any legacy failure is complex" rule -> a false CI_COMPLEX_FAIL pause.
  # The failing-contexts detail fetch must not even be reached, hence the sentinel below.
  status_calls="${BATS_TEST_TMPDIR}/status_calls"
  echo 0 > "${status_calls}"
  stub_bin gh <<EOF
#!/usr/bin/env bash
case "\$*" in
  *"statuses"*) echo "SHOULD_NOT_FETCH_LEGACY_DETAIL" >&2; exit 1 ;;
  *"check-runs?per_page=100"*) cat "${FIXTURES}/check_runs_green.json" ;;
  *"/status --jq"*)
    n=\$(( \$(cat "${status_calls}") + 1 ))
    echo "\$n" > "${status_calls}"
    if [ "\$n" -eq 1 ]; then printf 'success\t2\n'; else printf 'pending\t2\n'; fi
    ;;
  *"actions/runs?head_sha="*) cat "${FIXTURES}/actions_runs_empty.json" ;;
  *) echo "unexpected gh call: \$*" >&2; exit 9 ;;
esac
EOF

  run "${SCRIPT}" o r "${HEAD_SHA}"
  [ "${status}" -eq 1 ]
  [ "${output}" = "CI_PENDING checks=[\"legacy-status\"] head=${HEAD_SHA}" ]
  [ "$(cat "${status_calls}")" -eq 2 ]
}

@test "CI_FAILING: a legacy aggregate of failure still classifies -- the pending re-assert never swallows it" {
  # Guard on the re-assert above not over-reaching: a mixed pending+failure legacy state resolves
  # to aggregate "failure" at GitHub, which must still fall through to the failing classification
  # (both non-success contexts included, matching the poll's own behavior), not be re-asserted as
  # pending.
  status_calls="${BATS_TEST_TMPDIR}/status_calls"
  echo 0 > "${status_calls}"
  stub_bin gh <<EOF
#!/usr/bin/env bash
case "\$*" in
  *"statuses"*)
    echo '{"context":"legacy/build","description":"boom","target_url":"https://x/1"}'
    echo '{"context":"legacy/slow","description":"queued","target_url":"https://x/2"}'
    ;;
  *"check-runs?per_page=100"*) cat "${FIXTURES}/check_runs_green.json" ;;
  *"/status --jq"*)
    n=\$(( \$(cat "${status_calls}") + 1 ))
    echo "\$n" > "${status_calls}"
    if [ "\$n" -eq 1 ]; then printf 'success\t2\n'; else printf 'failure\t2\n'; fi
    ;;
  *"actions/runs?head_sha="*) cat "${FIXTURES}/actions_runs_empty.json" ;;
  *) echo "unexpected gh call: \$*" >&2; exit 9 ;;
esac
EOF

  run "${SCRIPT}" o r "${HEAD_SHA}"
  [ "${status}" -eq 3 ]
  [[ "${output}" == CI_FAILING* ]]

  legacy_failing=$(echo "${output}" | sed -n 's/.*legacy_failing=\(.*\) bad_workflow_runs=.*/\1/p')
  [ "$(echo "${legacy_failing}" | jq 'length')" -eq 2 ]
  [ "$(echo "${legacy_failing}" | jq -r '.[0].context')" = "legacy/build" ]
}

@test "CI_CHECK_ERROR: a slurped list response with no pages never settles green" {
  # `--slurp` wraps each page in the outer array, so an answered request always carries at least one
  # page with the named array. `[]` is zero pages, which every scan here reads as zero results.
  # With both reads empty after the grace window, a zero-result reading would return green without
  # reading a check, so each empty shape must exit 2 with CI_CHECK_ERROR.
  export GRACE_ITERATIONS=0
  for shape in 'check-runs' 'workflow-runs' 'both'; do
    case "${shape}" in
      check-runs)    cr='[]' ;              wf="[{\"workflow_runs\":[]}]" ;;
      workflow-runs) cr='[{"check_runs":[]}]' ; wf='[]' ;;
      both)          cr='[]' ;              wf='[]' ;;
    esac
    cat > "${STUB_BIN}/gh" <<EOF
#!/usr/bin/env bash
case "\$*" in
  *"check-runs?per_page=100"*) printf '%s' '${cr}' ;;
  *"/status --jq"*) printf 'success\t0\n' ;;
  *"actions/runs?head_sha="*) printf '%s' '${wf}' ;;
  *) echo "unexpected gh call: \$*" >&2; exit 9 ;;
esac
EOF
    chmod +x "${STUB_BIN}/gh"

    run "${SCRIPT}" o r "${HEAD_SHA}"
    [ "${status}" -eq 2 ] || { echo "${shape}: ${output}"; false; }
    [[ "${output}" == CI_CHECK_ERROR* ]] || { echo "${shape}: ${output}"; false; }
    [[ "${output}" != *CI_GREEN* ]]
  done

  # A page that legitimately holds no runs is a different statement, and still settles green.
  cat > "${STUB_BIN}/gh" <<'EOF'
#!/usr/bin/env bash
case "$*" in
  *"check-runs?per_page=100"*) printf '%s' '[{"check_runs":[]}]' ;;
  *"/status --jq"*) printf 'success\t0\n' ;;
  *"actions/runs?head_sha="*) printf '%s' '[{"workflow_runs":[]}]' ;;
  *) echo "unexpected gh call: $*" >&2; exit 9 ;;
esac
EOF
  chmod +x "${STUB_BIN}/gh"

  run "${SCRIPT}" o r "${HEAD_SHA}"
  [ "${status}" -eq 0 ] || { echo "${output}"; false; }
  # Prefix match: this branch's token is a bare `CI_GREEN`, and the `head=` field arrives upstack.
  [[ "${output}" == CI_GREEN* ]] || { echo "${output}"; false; }

  # Both reads are checked in BOTH places -- the poll loop and the final re-fetch -- and the four
  # call sites are pinned here because they are redundant by design: with any one removed the other
  # still refuses every shape above, so no behavioural case can tell them apart. The poll-loop pair
  # is what stops the gate burning its whole poll window on a response it already knows is unusable;
  # the final pair is what stops the answer. Redundant is the intent; silently down to one is not.
  code=$(grep -v -E '^[[:space:]]*#' "${SCRIPT}")
  [ "$(printf '%s\n' "${code}" | grep -c 'list_pages_ok "${raw}" check_runs')" -eq 2 ]
  [ "$(printf '%s\n' "${code}" | grep -c 'list_pages_ok "${wf_raw}" workflow_runs')" -eq 2 ]
}

@test "CI_CHECK_ERROR: a broken check-runs fetch is never silently read as pending or green" {
  stub_bin gh <<EOF
#!/usr/bin/env bash
case "\$*" in
  *"check-runs?per_page=100"*) echo "boom: API rate limited" >&2; exit 1 ;;
  *"/status --jq"*) printf 'success\t0\n' ;;
  *"actions/runs?head_sha="*) cat "${FIXTURES}/actions_runs_empty.json" ;;
  *) echo "unexpected gh call: \$*" >&2; exit 9 ;;
esac
EOF

  run "${SCRIPT}" o r "${HEAD_SHA}"
  [ "${status}" -eq 2 ]
  [[ "${output}" == *CI_CHECK_ERROR* ]]
}

@test "CI_FAILING: classifies failing/stale/third-party entries with log excerpts, never touching stale's log" {
  stub_bin gh <<EOF
#!/usr/bin/env bash
case "\$*" in
  *"check-runs?per_page=100"*) cat "${FIXTURES}/check_runs_failing.json" ;;
  *"/status --jq"*) printf 'success\t0\n' ;;
  *"actions/runs?head_sha="*) cat "${FIXTURES}/actions_runs_empty.json" ;;
  "run view 555 --log-failed --repo github.com/o/r") echo "unit test assertion mismatch at line 42" ;;
  "run view 777 --log-failed --repo github.com/o/r") echo "SHOULD_NOT_BE_CALLED_FOR_STALE" >&2; exit 1 ;;
  *"check-runs/3 --jq .output"*) echo 'third-party check output' ;;
  *) echo "unexpected gh call: \$*" >&2; exit 9 ;;
esac
EOF

  run "${SCRIPT}" o r "${HEAD_SHA}"
  [ "${status}" -eq 3 ]
  [[ "${output}" == CI_FAILING* ]]
  [[ "${output}" != *SHOULD_NOT_BE_CALLED* ]]

  failing_checks=$(echo "${output}" | sed -n 's/^CI_FAILING failing_checks=\(.*\) legacy_failing=.*/\1/p')
  [ "$(echo "${failing_checks}" | jq 'length')" -eq 3 ]
  [ "$(echo "${failing_checks}" | jq -r '.[] | select(.check_run_id==555) | .log_excerpt')" = "unit test assertion mismatch at line 42" ]
  [ "$(echo "${failing_checks}" | jq -r '.[] | select(.check_run_id==777) | .log_excerpt')" = "" ]
  [ "$(echo "${failing_checks}" | jq -r '.[] | select(.check_run_id==777) | .run_id')" = "777" ]
  [ "$(echo "${failing_checks}" | jq -r '.[] | select(.check_run_id==3) | .run_id')" = "null" ]
  [ "$(echo "${failing_checks}" | jq -r '.[] | select(.check_run_id==3) | .log_excerpt')" = "third-party check output" ]
}

@test "CI_FAILING: every conclusion the script calls failing is classified by BOTH scans, not one list plus two copies" {
  # The failing vocabulary lives in `FAILING_CONCLUSIONS`, and the unknown-conclusion scan reads it
  # to decide what this script has "never seen". If either failing scan repeated the values in its
  # own `or` chain, adding an enum value to the list alone would teach the unknown scan to accept it
  # while that failing scan did not classify it -- `CI_GREEN` on a head that is broken.
  #
  # So the cases come OUT of the script: every value in the list must classify as failing, on a
  # check-run and on a workflow-run alike. Adding one to the list without teaching both scans about
  # it fails here rather than shipping a silent green.
  conclusions=$(sed -n 's/^FAILING_CONCLUSIONS=.\(.*\).$/\1/p' "${SCRIPT}" | jq -r '.[]')
  [ -n "${conclusions}" ]
  [ "$(printf '%s\n' "${conclusions}" | wc -l | tr -d ' ')" -ge 6 ]

  for c in ${conclusions}; do
    checks_file="${BATS_TEST_TMPDIR}/checks_${c}.json"
    runs_file="${BATS_TEST_TMPDIR}/runs_${c}.json"
    jq -n --arg c "${c}" '[{check_runs: [{name: "unit-tests", status: "completed", conclusion: $c,
        id: 555, details_url: "https://github.com/o/r/actions/runs/555/jobs/1",
        html_url: "https://github.com/o/r/runs/555"}]}]' > "${checks_file}"
    jq -n '[{workflow_runs: []}]' > "${runs_file}"

    stub_bin gh <<EOF
#!/usr/bin/env bash
case "\$*" in
  *"check-runs?per_page=100"*) cat "${checks_file}" ;;
  *"/status --jq"*) printf 'success\t0\n' ;;
  *"actions/runs?head_sha="*) cat "${runs_file}" ;;
  "run view 555 --log-failed --repo github.com/o/r") echo "log" ;;
  *"check-runs/555 --jq .output"*) echo "output" ;;
  *) echo "unexpected gh call: \$*" >&2; exit 9 ;;
esac
EOF
    run "${SCRIPT}" o r "${HEAD_SHA}"
    [ "${status}" -eq 3 ] || { echo "check-run ${c}: ${output}"; false; }
    [[ "${output}" == CI_FAILING* ]] || { echo "check-run ${c}: ${output}"; false; }

    # Same value, this time as a workflow run with no check-run behind it -- the second scan, and
    # the one that carried the second copy of the list.
    jq -n '[{check_runs: []}]' > "${checks_file}"
    jq -n --arg c "${c}" '[{workflow_runs: [{name: "build", id: 900, status: "completed",
        conclusion: $c, actor: {login: "someone"},
        html_url: "https://github.com/o/r/actions/runs/900"}]}]' > "${runs_file}"

    stub_bin gh <<EOF
#!/usr/bin/env bash
case "\$*" in
  *"check-runs?per_page=100"*) cat "${checks_file}" ;;
  *"/status --jq"*) printf 'success\t0\n' ;;
  *"actions/runs?head_sha="*) cat "${runs_file}" ;;
  "run view 900 --log-failed --repo github.com/o/r") echo "log" ;;
  *) echo "unexpected gh call: \$*" >&2; exit 9 ;;
esac
EOF
    run "${SCRIPT}" o r "${HEAD_SHA}"
    [ "${status}" -eq 3 ] || { echo "workflow-run ${c}: ${output}"; false; }
    [[ "${output}" == CI_FAILING* ]] || { echo "workflow-run ${c}: ${output}"; false; }
  done
}

@test "CI_FAILING: an oversized log excerpt is truncated before jq, never producing invalid output" {
  big_log_file="${BATS_TEST_TMPDIR}/big_log.txt"
  # 2MB of 'x' -- comfortably past both LOG_EXCERPT_MAX_BYTES (64KB) and a typical ARG_MAX (~1MB),
  # reproducing the "Argument list too long" failure a real build-failure log can trigger.
  head -c 2097152 /dev/zero | tr '\0' 'x' > "${big_log_file}"

  stub_bin gh <<EOF
#!/usr/bin/env bash
case "\$*" in
  *"check-runs?per_page=100"*) cat "${FIXTURES}/check_runs_failing.json" ;;
  *"/status --jq"*) printf 'success\t0\n' ;;
  *"actions/runs?head_sha="*) cat "${FIXTURES}/actions_runs_empty.json" ;;
  "run view 555 --log-failed --repo github.com/o/r") cat "${big_log_file}" ;;
  "run view 777 --log-failed --repo github.com/o/r") echo "SHOULD_NOT_BE_CALLED_FOR_STALE" >&2; exit 1 ;;
  *"check-runs/3 --jq .output"*) echo 'third-party check output' ;;
  *) echo "unexpected gh call: \$*" >&2; exit 9 ;;
esac
EOF

  run "${SCRIPT}" o r "${HEAD_SHA}"
  [ "${status}" -eq 3 ]
  [[ "${output}" == CI_FAILING* ]]

  failing_checks=$(echo "${output}" | sed -n 's/^CI_FAILING failing_checks=\(.*\) legacy_failing=.*/\1/p')
  # The whole failing_checks blob must still be valid, parseable JSON with all three entries --
  # a jq --arg failure on the oversized log must not leave `enriched` empty/invalid.
  [ "$(echo "${failing_checks}" | jq 'length')" -eq 3 ]

  excerpt=$(echo "${failing_checks}" | jq -r '.[] | select(.check_run_id==555) | .log_excerpt')
  excerpt_bytes=$(printf '%s' "${excerpt}" | wc -c)
  [ "${excerpt_bytes}" -lt 2097152 ]
  [[ "${excerpt}" == *"truncated"* ]]
  [[ "${excerpt}" == *xxx ]]
}

@test "CI_FAILING: checked_run_ids includes the classified latest snapshot even when history has no checks" {
  # Current failures stay associated even when the earlier history fetch has not seen them yet.
  check_runs_calls="${BATS_TEST_TMPDIR}/check_runs_calls"
  echo 0 > "${check_runs_calls}"
  stub_bin gh <<EOF
#!/usr/bin/env bash
case "\$*" in
  *"check-runs?per_page=100&filter=all"*) echo '[{"check_runs":[]}]' ;;
  *"check-runs?per_page=100"*)
    n=\$(( \$(cat "${check_runs_calls}") + 1 ))
    echo "\$n" > "${check_runs_calls}"
    cat "${FIXTURES}/check_runs_failing.json"
    ;;
  *"/status --jq"*) printf 'success\t0\n' ;;
  *"actions/runs?head_sha="*) cat "${FIXTURES}/actions_runs_bad_wf_mixed.json" ;;
  "run view 555 --log-failed --repo github.com/o/r") echo "unit test assertion mismatch at line 42" ;;
  "run view 777 --log-failed --repo github.com/o/r") echo "SHOULD_NOT_BE_CALLED_FOR_STALE" >&2; exit 1 ;;
  *"check-runs/3 --jq .output"*) echo 'third-party check output' ;;
  *) echo "unexpected gh call: \$*" >&2; exit 9 ;;
esac
EOF

  run "${SCRIPT}" o r "${HEAD_SHA}"
  [ "${status}" -eq 3 ]
  [[ "${output}" == CI_FAILING* ]]

  # Latest reads only: the cadence poll and authoritative final classification.
  [ "$(cat "${check_runs_calls}")" -eq 2 ]

  # Bounded by ` head=`, not by end of line: the token carries the measured sha after the last JSON
  # array, so an unbounded capture takes `[…] head=<sha>` and jq parses the array, prints its
  # answer, and THEN errors on the trailing text -- stdout is right, the exit status is not, and
  # `$( )` hides the difference, so an unbounded capture would pass either way.
  bad_wf_runs=$(echo "${output}" | sed -n 's/.* bad_workflow_runs=\(.*\) head=.*/\1/p')
  [ "$(echo "${bad_wf_runs}" | jq 'length')" -eq 1 ]
  [ "$(echo "${bad_wf_runs}" | jq -r '.[0].id')" = "999" ]
  [[ "${output}" == *" head=${HEAD_SHA}" ]]
}

@test "CI_FAILING: a failed check-run output fetch falls back to html_url, not to gh's error text" {
  # The third-party-app path has no workflow run behind it, so it reads the check-run's own `output`
  # and falls back to html_url when that is empty or null. Capturing stderr into that value would
  # defeat the fallback: an error string is neither empty nor "null", so gh's message would be
  # reported as the check's own output instead of the url.
  stub_bin gh <<STUB
#!/usr/bin/env bash
case "\$*" in
  *"check-runs?per_page=100"*) cat "${FIXTURES}/check_runs_failing.json" ;;
  *"/status --jq"*) printf 'success\t0\n' ;;
  *"actions/runs?head_sha="*) cat "${FIXTURES}/actions_runs_empty.json" ;;
  "run view 555 --log-failed --repo github.com/o/r") echo "unit test assertion mismatch at line 42" ;;
  "run view 777 --log-failed --repo github.com/o/r") echo "SHOULD_NOT_BE_CALLED_FOR_STALE" >&2; exit 1 ;;
  *"check-runs/3 --jq .output"*) echo "gh: Not Found (HTTP 404)" >&2; exit 1 ;;
  *) echo "unexpected gh call: \$*" >&2; exit 9 ;;
esac
STUB

  run "${SCRIPT}" o r "${HEAD_SHA}"
  [ "${status}" -eq 3 ]
  failing_checks=$(echo "${output}" | sed -n 's/^CI_FAILING failing_checks=\(.*\) legacy_failing=.*/\1/p')
  third_party=$(echo "${failing_checks}" | jq -r '.[] | select(.check_run_id==3) | .log_excerpt')
  [[ "${third_party}" != *"Not Found"* ]]
  [[ "${third_party}" == http* ]]
}

@test "CI_FAILING: a failed workflow-log fetch leaves the excerpt empty, not gh's error text" {
  # Same class, presentation rather than correctness: the excerpt travels to the clerk, which
  # classifies simple-vs-complex against it, so gh's error text must not masquerade as a build log.
  stub_bin gh <<STUB
#!/usr/bin/env bash
case "\$*" in
  *"check-runs?per_page=100"*) cat "${FIXTURES}/check_runs_failing.json" ;;
  *"/status --jq"*) printf 'success\t0\n' ;;
  *"actions/runs?head_sha="*) cat "${FIXTURES}/actions_runs_empty.json" ;;
  "run view 555 --log-failed --repo github.com/o/r") echo "gh: could not find run 555" >&2; exit 1 ;;
  "run view 777 --log-failed --repo github.com/o/r") echo "SHOULD_NOT_BE_CALLED_FOR_STALE" >&2; exit 1 ;;
  *"check-runs/3 --jq .output"*) echo 'third-party check output' ;;
  *) echo "unexpected gh call: \$*" >&2; exit 9 ;;
esac
STUB

  run "${SCRIPT}" o r "${HEAD_SHA}"
  [ "${status}" -eq 3 ]
  failing_checks=$(echo "${output}" | sed -n 's/^CI_FAILING failing_checks=\(.*\) legacy_failing=.*/\1/p')
  excerpt=$(echo "${failing_checks}" | jq -r '.[] | select(.check_run_id==555) | .log_excerpt')
  [ -z "${excerpt}" ]
  [[ "${excerpt}" != *"could not find run"* ]]
}

@test "CI_PENDING: a same-named third-party check-run whose /runs/<id> collides with an own-Copilot run id is never excluded" {
  # Regression: is_own_copilot_check must not match the parent run id out of ANY "/runs/<id>/"
  # segment, only "/actions/runs/<id>/". A third-party app can post a check-run
  # literally named copilot-pull-request-reviewer with a details_url like
  # https://example.com/runs/999/jobs/1 -- if 999 happens to collide with this loop's own
  # "Running Copilot Code Review" workflow run id (present in actions_runs_copilot_failed.json),
  # the unanchored pattern wrongly treated it as this loop's own check-run and excluded it from
  # pending/failing/checked_run_ids entirely, producing a false CI_GREEN while a genuinely
  # still-queued third-party check sat unaccounted for.
  stub_bin gh <<EOF
#!/usr/bin/env bash
case "\$*" in
  *"check-runs?per_page=100"*) cat "${FIXTURES}/check_runs_copilot_named_collision_url.json" ;;
  *"/status --jq"*) printf 'success\t0\n' ;;
  *"actions/runs?head_sha="*) cat "${FIXTURES}/actions_runs_copilot_failed.json" ;;
  *) echo "unexpected gh call: \$*" >&2; exit 9 ;;
esac
EOF

  run "${SCRIPT}" o r "${HEAD_SHA}"
  [ "${status}" -eq 1 ]
  [[ "${output}" == "CI_PENDING checks=[\"copilot-pull-request-reviewer\"] head=${HEAD_SHA}" ]]
}

@test "CI_PENDING: a same-named third-party check-run whose /actions/runs/<id> (another repo) collides with an own-Copilot run id is never excluded" {
  # A bare "/actions/runs/<id>/" anchor is not enough -- that path shape is GitHub's Actions URL
  # for ANY repo's runs, not uniquely this one. A third-party check-run named
  # copilot-pull-request-reviewer hosted at https://thirdparty.example.com/actions/runs/999/jobs/1
  # (note: it DOES contain "/actions/runs/999/", just not under this repo's owner/name) must not
  # match this loop's own check.
  stub_bin gh <<EOF
#!/usr/bin/env bash
case "\$*" in
  *"check-runs?per_page=100"*) cat "${FIXTURES}/check_runs_copilot_named_other_repo_actions_url.json" ;;
  *"/status --jq"*) printf 'success\t0\n' ;;
  *"actions/runs?head_sha="*) cat "${FIXTURES}/actions_runs_copilot_failed.json" ;;
  *) echo "unexpected gh call: \$*" >&2; exit 9 ;;
esac
EOF

  run "${SCRIPT}" o r "${HEAD_SHA}"
  [ "${status}" -eq 1 ]
  [[ "${output}" == "CI_PENDING checks=[\"copilot-pull-request-reviewer\"] head=${HEAD_SHA}" ]]
}

@test "CI_PENDING: a foreign-host check-run serving the correct /o/r/actions/runs/<id> path is never excluded" {
  # Binding owner/repo alone (with no host anchor) matches a foreign host that serves the
  # IDENTICAL /o/r/actions/runs/<id>/ path this repo would use. A third-party check-run named
  # copilot-pull-request-reviewer hosted at
  # https://thirdparty.example.com/o/r/actions/runs/999/jobs/1 (note: the path segment after the
  # foreign host is this repo's own "/o/r/", not some other repo's) must not match, because the
  # anchor also binds https://github.com/ as a literal host prefix.
  stub_bin gh <<EOF
#!/usr/bin/env bash
case "\$*" in
  *"check-runs?per_page=100"*) cat "${FIXTURES}/check_runs_copilot_named_foreign_host_repo_path.json" ;;
  *"/status --jq"*) printf 'success\t0\n' ;;
  *"actions/runs?head_sha="*) cat "${FIXTURES}/actions_runs_copilot_failed.json" ;;
  *) echo "unexpected gh call: \$*" >&2; exit 9 ;;
esac
EOF

  run "${SCRIPT}" o r "${HEAD_SHA}"
  [ "${status}" -eq 1 ]
  [[ "${output}" == "CI_PENDING checks=[\"copilot-pull-request-reviewer\"] head=${HEAD_SHA}" ]]
}

@test "CI_PENDING: a github.com URL embedded in another host's query string is never excluded" {
  # The string-start anchor: without \A, a bare owner/repo + host match still matches a genuine
  # https://github.com/o/r/actions/runs/<id>/ substring embedded inside
  # another host's own details_url (e.g. a query parameter echoing a github.com URL back), because
  # the match only needs to occur SOMEWHERE in the string, not at its start. This is what makes
  # \A load-bearing rather than decorative on top of the host anchor.
  stub_bin gh <<EOF
#!/usr/bin/env bash
case "\$*" in
  *"check-runs?per_page=100"*) cat "${FIXTURES}/check_runs_copilot_named_embedded_github_url.json" ;;
  *"/status --jq"*) printf 'success\t0\n' ;;
  *"actions/runs?head_sha="*) cat "${FIXTURES}/actions_runs_copilot_failed.json" ;;
  *) echo "unexpected gh call: \$*" >&2; exit 9 ;;
esac
EOF

  run "${SCRIPT}" o r "${HEAD_SHA}"
  [ "${status}" -eq 1 ]
  [[ "${output}" == "CI_PENDING checks=[\"copilot-pull-request-reviewer\"] head=${HEAD_SHA}" ]]
}

@test "CI_FAILING: a differently-named third-party check-run's colliding /runs/<id> never excludes a genuinely failing workflow run" {
  # checked_run_ids associates failing workflow-runs with a failing check-run so they aren't
  # double-reported. Without a name filter, ANY app's "/runs/<id>/" would feed it. A third-party
  # check-run named "third-party-ci" whose details_url is
  # https://thirdparty.example.com/runs/999/jobs/1 collides with an unrelated, genuinely failing
  # workflow run id 999 -- an unanchored pattern associates them, excludes the failing workflow
  # run from bad_workflow_runs, and produces a false CI_GREEN.
  stub_bin gh <<EOF
#!/usr/bin/env bash
case "\$*" in
  *"check-runs?per_page=100"*) cat "${FIXTURES}/check_runs_third_party_collision.json" ;;
  *"/status --jq"*) printf 'success\t0\n' ;;
  *"actions/runs?head_sha="*) cat "${FIXTURES}/actions_runs_bad_wf_collision.json" ;;
  *) echo "unexpected gh call: \$*" >&2; exit 9 ;;
esac
EOF

  run "${SCRIPT}" o r "${HEAD_SHA}"
  [ "${status}" -eq 3 ]
  [[ "${output}" == CI_FAILING* ]]
  # Bounded by ` head=`, not by end of line: the token carries the measured sha after the last JSON
  # array, so an unbounded capture takes `[…] head=<sha>` and jq parses the array, prints its
  # answer, and THEN errors on the trailing text -- stdout is right, the exit status is not, and
  # `$( )` hides the difference, so an unbounded capture would pass either way.
  bad_wf_runs=$(echo "${output}" | sed -n 's/.* bad_workflow_runs=\(.*\) head=.*/\1/p')
  [ "$(echo "${bad_wf_runs}" | jq 'length')" -eq 1 ]
  [ "$(echo "${bad_wf_runs}" | jq -r '.[0].id')" -eq 999 ]
  [[ "${output}" == *" head=${HEAD_SHA}" ]]
}

@test "CI_CHECK_ERROR: a completed conclusion this script does not know is never green" {
  # An allow-list of what counts as bad leaves every other completed conclusion green by omission
  # -- one new GitHub enum value would turn this gate fail-open, silently, on every repository at
  # once. Green is something a conclusion has to be named to earn.
  cat > "${BATS_TEST_TMPDIR}/checks.json" <<'JSON'
[{"check_runs":[
  {"id":1,"name":"build","status":"completed","conclusion":"success","details_url":""},
  {"id":2,"name":"scan","status":"completed","conclusion":"quarantined","details_url":""}
]}]
JSON
  stub_bin gh <<EOF
#!/usr/bin/env bash
case "\$*" in
  *"check-runs?per_page=100"*) cat "${BATS_TEST_TMPDIR}/checks.json" ;;
  *"/status --jq"*) printf 'pending\t0\n' ;;
  *"/status "*"--paginate"*) echo '[]' ;;
  *"actions/runs?head_sha="*) cat "${FIXTURES}/actions_runs_empty.json" ;;
  *) echo "unexpected gh call: \$*" >&2; exit 9 ;;
esac
EOF

  run "${SCRIPT}" o r "${HEAD_SHA}"
  [ "${status}" -eq 2 ]
  [[ "${output}" == CI_CHECK_ERROR* ]]
  [[ "${output}" == *"does not know"* ]]
  [[ "${output}" == *"quarantined"* ]]
}

@test "the conclusions this script does know still classify as before" {
  # The other half: neutral and skipped are passing, not unknown, so the new check must not turn a
  # green head amber. Each is asserted rather than assumed, because they are green only
  # by not appearing in the failing list.
  for good in success neutral skipped; do
    printf '[{"check_runs":[{"id":1,"name":"build","status":"completed","conclusion":"%s","details_url":""}]}]\n' \
      "${good}" > "${BATS_TEST_TMPDIR}/checks.json"
    stub_bin gh <<EOF
#!/usr/bin/env bash
case "\$*" in
  *"check-runs?per_page=100"*) cat "${BATS_TEST_TMPDIR}/checks.json" ;;
  *"/status --jq"*) printf 'pending\t0\n' ;;
  *"/status "*"--paginate"*) echo '[]' ;;
  *"actions/runs?head_sha="*) cat "${FIXTURES}/actions_runs_empty.json" ;;
  *) echo "unexpected gh call: \$*" >&2; exit 9 ;;
esac
EOF
    run "${SCRIPT}" o r "${HEAD_SHA}"
    [ "${status}" -eq 0 ] || { echo "${good}: ${output}"; false; }
    [ "${output}" = "CI_GREEN head=${HEAD_SHA}" ]
  done
}

@test "CI_CHECK_ERROR: an unknown workflow conclusion is caught even when the run has a check-run" {
  # bad_wf_runs' `checked_run_ids` filter avoids re-reporting a failure the check-run scan already
  # reports -- a deduplication argument that does not apply to "nobody can interpret this value".
  # Nearly every ordinary workflow appears in checked_run_ids, so with that filter a run whose own
  # conclusion is unknown while its check-run says `success` would pass both scans.
  cat > "${BATS_TEST_TMPDIR}/checks.json" <<'JSON'
[{"check_runs":[
  {"id":1,"name":"build","status":"completed","conclusion":"success",
   "details_url":"https://github.com/o/r/actions/runs/900/job/1"}
]}]
JSON
  cat > "${BATS_TEST_TMPDIR}/runs.json" <<'JSON'
[{"workflow_runs":[
  {"id":900,"name":"build","status":"completed","conclusion":"quarantined",
   "actor":{"login":"someone"},"html_url":"https://github.com/o/r/actions/runs/900"}
]}]
JSON
  stub_bin gh <<EOF
#!/usr/bin/env bash
case "\$*" in
  *"check-runs?per_page=100"*) cat "${BATS_TEST_TMPDIR}/checks.json" ;;
  *"/status --jq"*) printf 'success\t1\n' ;;
  *"/status "*"--paginate"*) echo '[]' ;;
  *"actions/runs?head_sha="*) cat "${BATS_TEST_TMPDIR}/runs.json" ;;
  *) echo "unexpected gh call: \$*" >&2; exit 9 ;;
esac
EOF

  run "${SCRIPT}" o r "${HEAD_SHA}"
  [ "${status}" -eq 2 ]
  [[ "${output}" == CI_CHECK_ERROR* ]]
  [[ "${output}" == *"quarantined"* ]]
}

@test "CI_GREEN: a known workflow conclusion with an associated check-run is still green" {
  # Polarity check on the same shape: removing the filter must not make an ordinary green round
  # error out. Same fixtures, `success` instead of an unknown value.
  cat > "${BATS_TEST_TMPDIR}/checks.json" <<'JSON'
[{"check_runs":[
  {"id":1,"name":"build","status":"completed","conclusion":"success",
   "details_url":"https://github.com/o/r/actions/runs/900/job/1"}
]}]
JSON
  cat > "${BATS_TEST_TMPDIR}/runs.json" <<'JSON'
[{"workflow_runs":[
  {"id":900,"name":"build","status":"completed","conclusion":"success",
   "actor":{"login":"someone"},"html_url":"https://github.com/o/r/actions/runs/900"}
]}]
JSON
  stub_bin gh <<EOF
#!/usr/bin/env bash
case "\$*" in
  *"check-runs?per_page=100"*) cat "${BATS_TEST_TMPDIR}/checks.json" ;;
  *"/status --jq"*) printf 'success\t1\n' ;;
  *"/status "*"--paginate"*) echo '[]' ;;
  *"actions/runs?head_sha="*) cat "${BATS_TEST_TMPDIR}/runs.json" ;;
  *) echo "unexpected gh call: \$*" >&2; exit 9 ;;
esac
EOF

  run "${SCRIPT}" o r "${HEAD_SHA}"
  [ "${status}" -eq 0 ]
  [[ "${output}" == "CI_GREEN head=${HEAD_SHA}" ]]
}

@test "CI_GREEN: a failed check-run superseded by a later run of the same workflow on the head" {
  # Each workflow run is its own check suite, so check-runs returns both; only the newer one decides.
  cat > "${BATS_TEST_TMPDIR}/checks.json" <<'JSON'
[{"check_runs":[
  {"id":1,"name":"pr-issue-check","status":"completed","conclusion":"failure","app":{"id":15368},
   "details_url":"https://github.com/o/r/actions/runs/900/job/1"},
  {"id":2,"name":"pr-issue-check","status":"completed","conclusion":"success","app":{"id":15368},
   "details_url":"https://github.com/o/r/actions/runs/901/job/2"}
]}]
JSON
  cat > "${BATS_TEST_TMPDIR}/runs.json" <<'JSON'
[{"workflow_runs":[
  {"id":900,"workflow_id":7,"name":"pr-issue-check","status":"completed","conclusion":"failure",
   "actor":{"login":"someone"},"html_url":"https://github.com/o/r/actions/runs/900"},
  {"id":901,"workflow_id":7,"name":"pr-issue-check","status":"completed","conclusion":"success",
   "actor":{"login":"someone"},"html_url":"https://github.com/o/r/actions/runs/901"}
]}]
JSON
  stub_bin gh <<EOF
#!/usr/bin/env bash
case "\$*" in
  *"check-runs?per_page=100"*) cat "${BATS_TEST_TMPDIR}/checks.json" ;;
  *"/status --jq"*) printf 'success\t1\n' ;;
  *"/status "*"--paginate"*) echo '[]' ;;
  *"actions/runs?head_sha="*) cat "${BATS_TEST_TMPDIR}/runs.json" ;;
  *) echo "unexpected gh call: \$*" >&2; exit 9 ;;
esac
EOF

  run "${SCRIPT}" o r "${HEAD_SHA}"
  [ "${status}" -eq 0 ]
  [[ "${output}" == "CI_GREEN head=${HEAD_SHA}" ]]
}

@test "CI_FAILING: a newer success of a same-named check in another workflow does not hide a failure" {
  # Two workflows can have jobs with the same name; the workflow id keeps them separate checks.
  cat > "${BATS_TEST_TMPDIR}/checks.json" <<'JSON'
[{"check_runs":[
  {"id":1,"name":"build","status":"completed","conclusion":"failure","app":{"id":15368},
   "details_url":"https://github.com/o/r/actions/runs/900/job/1"},
  {"id":2,"name":"build","status":"completed","conclusion":"success","app":{"id":15368},
   "details_url":"https://github.com/o/r/actions/runs/901/job/2"}
]}]
JSON
  cat > "${BATS_TEST_TMPDIR}/runs.json" <<'JSON'
[{"workflow_runs":[
  {"id":900,"workflow_id":7,"name":"lint","status":"completed","conclusion":"failure",
   "actor":{"login":"someone"},"html_url":"https://github.com/o/r/actions/runs/900"},
  {"id":901,"workflow_id":8,"name":"test","status":"completed","conclusion":"success",
   "actor":{"login":"someone"},"html_url":"https://github.com/o/r/actions/runs/901"}
]}]
JSON
  stub_bin gh <<EOF
#!/usr/bin/env bash
case "\$*" in
  "run view 900 --log-failed --repo github.com/o/r") echo 'build failed' ;;
  *"check-runs?per_page=100"*) cat "${BATS_TEST_TMPDIR}/checks.json" ;;
  *"/status --jq"*) printf 'success\t1\n' ;;
  *"/status "*"--paginate"*) echo '[]' ;;
  *"actions/runs?head_sha="*) cat "${BATS_TEST_TMPDIR}/runs.json" ;;
  *) echo "unexpected gh call: \$*" >&2; exit 9 ;;
esac
EOF

  run "${SCRIPT}" o r "${HEAD_SHA}"
  [ "${status}" -eq 3 ]
  [[ "${output}" == CI_FAILING* ]]
  [[ "${output}" == *'"check_run_id":1'* ]]
}

@test "CI_PENDING: a newer queued run of a check is kept when its workflow run already reads completed" {
  # The workflow-runs read follows the check-runs read, so the queued check-run that
  # latest_checks() keeps is the only pending signal.
  cat > "${BATS_TEST_TMPDIR}/checks.json" <<'JSON'
[{"check_runs":[
  {"id":1,"name":"build","status":"completed","conclusion":"failure","app":{"id":15368},
   "details_url":"https://github.com/o/r/actions/runs/900/job/1"},
  {"id":2,"name":"build","status":"queued","conclusion":null,"app":{"id":15368},
   "details_url":"https://github.com/o/r/actions/runs/901/job/2"}
]}]
JSON
  cat > "${BATS_TEST_TMPDIR}/runs.json" <<'JSON'
[{"workflow_runs":[
  {"id":900,"workflow_id":7,"name":"build","status":"completed","conclusion":"failure",
   "actor":{"login":"someone"},"html_url":"https://github.com/o/r/actions/runs/900"},
  {"id":901,"workflow_id":7,"name":"build","status":"completed","conclusion":"success",
   "actor":{"login":"someone"},"html_url":"https://github.com/o/r/actions/runs/901"}
]}]
JSON
  stub_bin gh <<EOF
#!/usr/bin/env bash
case "\$*" in
  *"check-runs?per_page=100"*) cat "${BATS_TEST_TMPDIR}/checks.json" ;;
  *"/status --jq"*) printf 'success\t1\n' ;;
  *"/status "*"--paginate"*) echo '[]' ;;
  *"actions/runs?head_sha="*) cat "${BATS_TEST_TMPDIR}/runs.json" ;;
  *) echo "unexpected gh call: \$*" >&2; exit 9 ;;
esac
EOF

  run "${SCRIPT}" o r "${HEAD_SHA}"
  [ "${status}" -eq 1 ]
  [[ "${output}" == "CI_PENDING checks=[\"build\"] head=${HEAD_SHA}" ]]
}

# --- the observed-signals-only boundary ----------------------------------------------------------
# CI_GREEN means "every APPLICABLE signal that posted for this head sha is clean", never "this PR
# is mergeable" -- and "applicable" is load-bearing: this loop's own review check-run and workflow
# run are excluded by name, so they can post a failure without holding the gate. The reasoning
# lives in ONE place -- this script's own header, since the boundary
# is a property of the reads this script makes; SKILL.md's termination gate points at it rather than
# restating it. These two tests pin the half of it that is a property of the code rather than of the
# prose, so widening the gate cannot happen quietly whatever any document says.

@test "the gate never reads branch protection, rulesets, or mergeability" {
  # Comment lines are stripped first: the header discusses these surfaces at length, and the claim
  # under test is about what the script CALLS, not what it explains.
  code=$(grep -v -E '^[[:space:]]*#' "${SCRIPT}")
  refute grep -q -E 'branches/[^"]*/protection|/rulesets|required_status_checks|mergeable' <<<"${code}"
}

@test "every API read is keyed on the head sha, or on an id one of those reads produced" {
  # The positive half of the same property. A new endpoint that is keyed on neither would be
  # reading something other than "what posted for this commit".
  #
  # Enumerated by CALL, not by URL literal: matching only quoted `repos/${owner}/${repo}…` strings
  # would never examine `gh run view "${run_id}"`, a real network read with no such literal in it.
  # Any `gh` form added later (a `graphql` call, a URL built in a variable) is caught
  # by the same enumeration rather than by remembering to extend a pattern.
  code=$(grep -v -E '^[[:space:]]*#' "${SCRIPT}")

  # Every API read goes through `${GH}` -- the `GH_BIN` override this script declares -- so the
  # enumeration below is only complete if there is no direct `gh` invocation to miss. A bare
  # `gh api …` would break that contract AND slip past the loop, since the loop matches on `${GH}`.
  #
  # LEXICAL, not positional. Enumerating the punctuation a command may follow -- start of line,
  # `;`, `&`, `|`, `(`, `$(` -- misses every position a KEYWORD introduces: `if gh api …`,
  # `while gh api …`, `! gh api …`, and `{ gh api …; }` all have a plain space in front of the
  # `gh`. Enumerating keywords too leaves the same kind of gap, so the rule is the complement
  # instead: a `gh` that is a WORD --
  # not preceded by an identifier character, a `/`, a `.`, a `$` or a `-`, which is what
  # distinguishes it from `"${GH}"`, `.../gh`, and `some-gh`.
  #
  # Known false positive, and left as one: the word `gh` followed by a space inside a
  # double-quoted message would trip this too, since telling code from string needs a shell lexer.
  # There is no such message in this script today, and rewording one is cheaper than the lexer.
  #
  # Written as an `if`, not `! pipeline`: bash does not exit on a command whose status is inverted
  # with `!`, and bats judges a test by its LAST command -- so a mid-test `! grep -q …` asserts
  # nothing at all.
  if printf '%s\n' "${code}" | grep -qE '(^|[^A-Za-z0-9_./$-])gh[[:space:]]'; then
    echo "a direct \`gh\` invocation bypasses the GH_BIN override and this test's enumeration:" >&2
    printf '%s\n' "${code}" | grep -nE '(^|[^A-Za-z0-9_./$-])gh[[:space:]]' >&2
    false
  fi

  # `${GH}` OR a bare `$GH`: the bare-`gh` guard above deliberately excludes anything preceded by
  # `$`, so an enumeration of the braced spelling alone would let `"$GH" run view 12345` through
  # both. The two spellings are the same call, so both are enumerated; the style pin below keeps
  # the file to one of them, and the enumeration stays correct either way.
  if printf '%s\n' "${code}" | grep -qE '\$GH'; then
    echo "use \${GH}, not \$GH -- this file's enumeration and the bare-gh guard are both written around the braced spelling:" >&2
    printf '%s\n' "${code}" | grep -nE '\$GH' >&2
    false
  fi
  calls=$(printf '%s\n' "${code}" | grep -E '\$\{GH\}|\$GH')
  [ -n "${calls}" ]
  while IFS= read -r call; do
    [ -z "${call}" ] && continue
    case "${call}" in
      *'${head_sha}'*|*'${check_run_id}'*|*'${run_id}'*) ;;
      *) printf 'gh call keyed on neither the head sha nor an id those reads produced: %s\n' "${call}" >&2; return 1 ;;
    esac
  done <<<"${calls}"

  # ...and the two ids that qualify really are products of a head-keyed read: both are read out of
  # one `failing_checks` entry, which is built from the commit-scoped check-runs response. Without
  # this, "an id one of those reads produced" would be an assertion about a name.
  printf '%s\n' "${code}" | grep -qE '^[[:space:]]*run_id=\$\(printf .%s. "\$\{entry\}" \| jq'
  printf '%s\n' "${code}" | grep -qE '^[[:space:]]*check_run_id=\$\(printf .%s. "\$\{entry\}" \| jq'
  # ...and `entry` is that entry. The two lines above pin only the NAME they read from: point the
  # loop at any other JSON and both still match while `run_id`/`check_run_id` stop being products
  # of a head-keyed read at all. The provenance the comment above claims is the loop's INPUT, so
  # that is what is pinned -- shape and all, which does mean a rename here is a test edit too.
  printf '%s\n' "${code}" | grep -qE '^while IFS= read -r entry; do$'
  printf '%s\n' "${code}" | grep -qE '^done < <\(printf .%s. "\$\{failing_checks\}" \| jq -c ..\[\].\)$'

  # The endpoint literals stay pinned too: a `repos/...` path keyed on neither is a different
  # mistake from a `gh` call keyed on neither, and both are worth naming separately.
  urls=$(printf '%s\n' "${code}" | grep -o -E '"repos/\$\{owner\}/\$\{repo\}[^"]*"')
  [ -n "${urls}" ]
  while IFS= read -r url; do
    [ -z "${url}" ] && continue
    case "${url}" in
      *'${head_sha}'*|*'${check_run_id}'*) ;;
      *) printf 'endpoint keyed on neither head_sha nor a discovered id: %s\n' "${url}" >&2; return 1 ;;
    esac
  done <<<"${urls}"
}

@test "a state-file argument is a usage error" {
  run "${SCRIPT}" o r "${HEAD_SHA}" "${BATS_TEST_TMPDIR}/state.json"
  [ "${status}" -eq 2 ]
  [ "${output}" = "CI_CHECK_ERROR detail=usage" ]
}

@test "canonical target and head validation runs before GitHub" {
  calls="${BATS_TEST_TMPDIR}/gh.calls"
  : > "${calls}"
  stub_bin gh <<EOF
#!/usr/bin/env bash
echo "\$*" >> "${calls}"
exit 9
EOF
  for args in "bad/owner r ${HEAD_SHA}" \
              "o bad/repo ${HEAD_SHA}" \
              'o r deadbeef'; do
    read -r owner repo head <<<"${args}"
    run "${SCRIPT}" "${owner}" "${repo}" "${head}"
    [ "${status}" -eq 2 ]
    [ "${output}" = "CI_CHECK_ERROR detail=usage" ]
  done
  [ ! -s "${calls}" ]
}

@test "four arguments are rejected before hostile values can reach GitHub" {
  calls="${BATS_TEST_TMPDIR}/gh.calls"
  : > "${calls}"
  stub_bin gh <<EOF
#!/usr/bin/env bash
echo "\$*" >> "${calls}"
exit 9
EOF

  run "${SCRIPT}" 'bad/owner' 'bad repo' 'not-a-head' '--paginate'
  [ "${status}" -eq 2 ]
  [ "${output}" = "CI_CHECK_ERROR detail=usage" ]
  [ ! -s "${calls}" ]
  [[ "${output}" != *CI_GREEN* ]]
}
