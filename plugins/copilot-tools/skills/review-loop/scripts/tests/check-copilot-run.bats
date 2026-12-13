#!/usr/bin/env bats

load 'test_helper'

SCRIPT="${BATS_TEST_DIRNAME}/../check-copilot-run.sh"
HEAD=aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa
OTHER=bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb

setup() {
  setup_stub_path
  gh_log="${BATS_TEST_TMPDIR}/gh.log"
  : > "${gh_log}"
}

stub_gh() {
  cat > "${STUB_BIN}/gh" <<EOF
#!/usr/bin/env bash
echo "\$*" >> "${gh_log}"
case "\$*" in
  *--slurp*) printf '[%s]' '$1' ;;
  *) printf '%s' '$1' ;;
esac
EOF
  chmod +x "${STUB_BIN}/gh"
}

stub_gh_raw() {
  cat > "${STUB_BIN}/gh" <<EOF
#!/usr/bin/env bash
echo "\$*" >> "${gh_log}"
printf '%s' '$1'
EOF
  chmod +x "${STUB_BIN}/gh"
}

@test "NO_RUN is returned only for a valid current-head list with no Copilot run" {
  stub_gh '{"workflow_runs":[{"id":1,"name":"CI","status":"completed","head_sha":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"}]}'
  run "${SCRIPT}" o r feature/x "${HEAD}"
  [ "${status}" -eq 0 ]
  [ "${output}" = NO_RUN ]
  args=$(cat "${gh_log}")
  [[ "${args}" == *'-f actor=Copilot'*'-f branch=feature/x'*"-f head_sha=${HEAD}"* ]]
  [[ "${args}" != *'created='* ]]
}

@test "current-head discovery ignores stale runs and prefers an active run" {
  stub_gh "{\"workflow_runs\":[
    {\"id\":90,\"name\":\"Running Copilot Code Review\",\"status\":\"in_progress\",\"conclusion\":null,\"created_at\":\"2026-01-01T00:01:00Z\",\"head_sha\":\"${HEAD}\"},
    {\"id\":91,\"name\":\"Running Copilot Code Review\",\"status\":\"completed\",\"conclusion\":\"success\",\"created_at\":\"2026-01-01T00:02:00Z\",\"head_sha\":\"${HEAD}\"},
    {\"id\":99,\"name\":\"Running Copilot Code Review\",\"status\":\"in_progress\",\"conclusion\":null,\"created_at\":\"2026-01-01T00:03:00Z\",\"head_sha\":\"${OTHER}\"}]}"
  run "${SCRIPT}" o r feature/x "${HEAD}"
  [ "${status}" -eq 0 ]
  [ "${output}" = 'RUN_ACTIVE id=90 status=in_progress' ]
}

@test "completed discovery reports its conclusion and termination timestamp" {
  stub_gh "{\"workflow_runs\":[{\"id\":42,\"name\":\"Running Copilot Code Review\",\"status\":\"completed\",\"conclusion\":\"success\",\"created_at\":\"2026-01-01T00:05:00Z\",\"updated_at\":\"2026-01-01T00:06:00Z\",\"head_sha\":\"${HEAD}\"}]}"
  run "${SCRIPT}" --termination-check o r feature/x "${HEAD}"
  [ "${status}" -eq 0 ]
  [ "${output}" = 'RUN_COMPLETED id=42 conclusion=success updated_at=2026-01-01T00:06:00Z' ]
}

@test "by-id observation requires and verifies the expected head" {
  stub_gh "{\"id\":42,\"status\":\"queued\",\"conclusion\":null,\"head_sha\":\"${HEAD}\"}"
  run "${SCRIPT}" o r --run-id 42 "${HEAD}"
  [ "${status}" -eq 0 ]
  [ "${output}" = 'RUN_ACTIVE id=42 status=queued' ]

  stub_gh "{\"id\":42,\"status\":\"queued\",\"conclusion\":null,\"head_sha\":\"${OTHER}\"}"
  run "${SCRIPT}" o r --run-id 42 "${HEAD}"
  [ "${status}" -eq 2 ]
  [[ "${output}" == *"does not match expected head"* ]]
}

@test "failed, malformed, empty, and structurally invalid reads fail loudly" {
  cat > "${STUB_BIN}/gh" <<'EOF'
#!/usr/bin/env bash
exit 1
EOF
  chmod +x "${STUB_BIN}/gh"
  run "${SCRIPT}" o r feature/x "${HEAD}"
  [ "${status}" -eq 2 ]
  [[ "${output}" == RUN_CHECK_ERROR=* ]]
  [[ "${output}" != *NO_RUN* ]]

  for body in '' '<html>' '[]' '[{"workflow_runs":"bad"}]'; do
    stub_gh_raw "${body}"
    run "${SCRIPT}" o r feature/x "${HEAD}"
    [ "${status}" -eq 2 ]
    [[ "${output}" == RUN_CHECK_ERROR=* ]]
  done
}

@test "missing and malformed heads are rejected before a fetch" {
  stub_gh '{"workflow_runs":[]}'
  run "${SCRIPT}" o r feature/x
  [ "${status}" -ne 0 ]
  run "${SCRIPT}" o r feature/x not-a-sha
  [ "${status}" -eq 2 ]
  run "${SCRIPT}" o r --run-id 42
  [ "${status}" -eq 2 ]
  [ ! -s "${gh_log}" ]
}

@test "pagination finds a current-head run after the first page" {
  stub_gh_raw "[{\"workflow_runs\":[]},{\"workflow_runs\":[{\"id\":2,\"name\":\"Running Copilot Code Review\",\"status\":\"completed\",\"conclusion\":\"success\",\"created_at\":\"2026-01-01T00:06:00Z\",\"head_sha\":\"${HEAD}\"}]}]"
  run "${SCRIPT}" o r feature/x "${HEAD}"
  [ "${status}" -eq 0 ]
  [ "${output}" = 'RUN_COMPLETED id=2 conclusion=success' ]
  grep -q -- '--paginate' "${gh_log}"
}
