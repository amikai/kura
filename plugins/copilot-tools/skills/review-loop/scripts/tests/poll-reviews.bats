#!/usr/bin/env bats
# Tests for poll-reviews.sh -- the loop's only sanctioned review-detection read. Without coverage,
# the MAX_POLLS=1 failure below would go
# unnoticed while the orchestrator used exactly that mode for every Step 6 guard poll.

load 'test_helper'

SCRIPT="${BATS_TEST_DIRNAME}/../poll-reviews.sh"

setup() {
  setup_stub_path
  gh_log="${BATS_TEST_TMPDIR}/gh.log"
  : > "${gh_log}"
}

# `gh api --paginate --slurp` with no --jq emits the slurped array-of-pages, so one page is [[...]].
stub_reviews() {
  cat > "${STUB_BIN}/gh" <<EOF
#!/usr/bin/env bash
echo "\$*" >> "${gh_log}"
printf '%s' '$1' | jq -c '[.]'
EOF
  chmod +x "${STUB_BIN}/gh"
}

stub_failing_gh() {
  cat > "${STUB_BIN}/gh" <<EOF
#!/usr/bin/env bash
echo "\$*" >> "${gh_log}"
echo "boom: rate limited" >&2
exit 1
EOF
  chmod +x "${STUB_BIN}/gh"
}

@test "POLL_ERROR: a failed fetch under MAX_POLLS=1 is never reported as quiet" {
  # The bug this file exists for. The failure counter only tripped at three consecutive failures, so
  # a single-attempt poll could never reach it and fell through to NO_NEW_REVIEW -- a broken read
  # reported as a quiet round, which SKILL.md rule 3 explicitly forbids and which would send the
  # orchestrator's guard poll into the termination gate as a false convergence.
  stub_failing_gh
  MAX_POLLS=1 run "${SCRIPT}" o r 7 0
  [ "${status}" -eq 2 ]
  [[ "${output}" == *POLL_ERROR=* ]]
  [[ "${output}" != *NO_NEW_REVIEW* ]]
  [ "$(grep -c . "${gh_log}")" -eq 1 ]
}

@test "POLL_ERROR: every attempt failing trips it at MAX_POLLS=2 as well" {
  stub_failing_gh
  MAX_POLLS=2 POLL_INTERVAL=0 run "${SCRIPT}" o r 7 0
  [ "${status}" -eq 2 ]
  [[ "${output}" == *POLL_ERROR=* ]]
  [[ "${output}" == *"2x of 2 attempt(s)"* ]]
}

@test "POLL_ERROR: three consecutive failures still trip it on a long poll" {
  stub_failing_gh
  MAX_POLLS=10 POLL_INTERVAL=0 run "${SCRIPT}" o r 7 0
  [ "${status}" -eq 2 ]
  [[ "${output}" == *"3x of 10 attempt(s)"* ]]
  # It stopped at three rather than burning all ten attempts.
  [ "$(grep -c . "${gh_log}")" -eq 3 ]
}

@test "NEW_REVIEWS: a bot review above the baseline is reported with its fields" {
  stub_reviews '[{"id":5000,"user":{"login":"copilot-pull-request-reviewer[bot]"},"state":"COMMENTED","commit_id":"c1","submitted_at":"2026-01-01T00:01:00Z"}]'
  MAX_POLLS=1 run "${SCRIPT}" o r 7 4999
  [ "${status}" -eq 0 ]
  [[ "${output}" == *NEW_REVIEWS=* ]]
  payload=$(printf '%s\n' "${output}" | sed -n 's/^NEW_REVIEWS=//p')
  [ "$(printf '%s' "${payload}" | jq -r '.[0].id')" = "5000" ]
  [ "$(printf '%s' "${payload}" | jq -r '.[0].user')" = "copilot-pull-request-reviewer[bot]" ]
  [ "$(printf '%s' "${payload}" | jq -r '.[0].commit_id')" = "c1" ]
}

@test "NO_NEW_REVIEW: a bot review at or below the baseline is not new" {
  stub_reviews '[{"id":5000,"user":{"login":"copilot-pull-request-reviewer[bot]"},"state":"COMMENTED","commit_id":"c1","submitted_at":"2026-01-01T00:01:00Z"}]'
  MAX_POLLS=1 run "${SCRIPT}" o r 7 5000
  [ "${status}" -eq 0 ]
  [ "${output}" = "NO_NEW_REVIEW" ]
}

@test "a human review is filtered out; both bot logins are matched, case-insensitively" {
  stub_reviews '[{"id":5001,"user":{"login":"alice"},"state":"COMMENTED","commit_id":"c","submitted_at":"2026-01-01T00:01:00Z"},
                 {"id":5002,"user":{"login":"Copilot"},"state":"COMMENTED","commit_id":"c","submitted_at":"2026-01-01T00:02:00Z"},
                 {"id":5003,"user":{"login":"github-advanced-security[bot]"},"state":"COMMENTED","commit_id":"c","submitted_at":"2026-01-01T00:03:00Z"}]'
  MAX_POLLS=1 run "${SCRIPT}" o r 7 0
  [ "${status}" -eq 0 ]
  payload=$(printf '%s\n' "${output}" | sed -n 's/^NEW_REVIEWS=//p')
  [ "$(printf '%s' "${payload}" | jq 'length')" -eq 2 ]
  [ "$(printf '%s' "${payload}" | jq -r '[.[].id] | sort | join(",")')" = "5002,5003" ]
}

@test "NO_NEW_REVIEW: an empty reviews list is a legitimate quiet result" {
  stub_reviews '[]'
  MAX_POLLS=1 run "${SCRIPT}" o r 7 0
  [ "${status}" -eq 0 ]
  [ "${output}" = "NO_NEW_REVIEW" ]
}

@test "POLL_ERROR: a non-integer baseline or MAX_POLLS is rejected before any fetch" {
  stub_reviews '[]'
  run "${SCRIPT}" o r 7 notanumber
  [ "${status}" -eq 2 ]
  [[ "${output}" == *"baseline must be a non-negative integer"* ]]
  [ ! -s "${gh_log}" ]

  MAX_POLLS=zero run "${SCRIPT}" o r 7 0
  [ "${status}" -eq 2 ]
  [[ "${output}" == *"MAX_POLLS must be a positive integer"* ]]

  MAX_POLLS=0 run "${SCRIPT}" o r 7 0
  [ "${status}" -eq 2 ]
  [[ "${output}" == *"MAX_POLLS must be > 0"* ]]
}

@test "a leading-zero baseline is normalized base-10, not read as octal" {
  stub_reviews '[{"id":9,"user":{"login":"copilot-pull-request-reviewer[bot]"},"state":"COMMENTED","commit_id":"c","submitted_at":"2026-01-01T00:01:00Z"}]'
  # "010" must mean ten, so review 9 is NOT new. Octal would make it eight, and it would be.
  MAX_POLLS=1 run "${SCRIPT}" o r 7 010
  [ "${status}" -eq 0 ]
  [ "${output}" = "NO_NEW_REVIEW" ]
}

@test "a transient failure followed by a success still reports the review" {
  cat > "${STUB_BIN}/gh" <<EOF
#!/usr/bin/env bash
n_file="${BATS_TEST_TMPDIR}/n"
n=\$(( \$(cat "\${n_file}" 2>/dev/null || echo 0) + 1 ))
echo "\$n" > "\${n_file}"
if [ "\$n" -eq 1 ]; then echo "transient" >&2; exit 1; fi
printf '%s' '[[{"id":7000,"user":{"login":"copilot-pull-request-reviewer[bot]"},"state":"COMMENTED","commit_id":"c","submitted_at":"2026-01-01T00:01:00Z"}]]'
EOF
  chmod +x "${STUB_BIN}/gh"

  MAX_POLLS=5 POLL_INTERVAL=0 run "${SCRIPT}" o r 7 0
  [ "${status}" -eq 0 ]
  [[ "${output}" == *NEW_REVIEWS=* ]]
  [ "$(printf '%s\n' "${output}" | sed -n 's/^NEW_REVIEWS=//p' | jq -r '.[0].id')" = "7000" ]
}

@test "POLL_ERROR: a broken read on the final attempt is never reported as quiet" {
  # Inverse of the transient-failure-then-success case above: an earlier success resets the
  # consecutive `fails` counter, so a broken LAST attempt could otherwise leave fails=1 -- tripping
  # neither the >= 3 nor the >= max_polls in-loop threshold -- and fall through to NO_NEW_REVIEW.
  # That is a broken read reported as quiet, which SKILL.md rule 3 forbids.
  cat > "${STUB_BIN}/gh" <<EOF
#!/usr/bin/env bash
n_file="${BATS_TEST_TMPDIR}/n"
n=\$(( \$(cat "\${n_file}" 2>/dev/null || echo 0) + 1 ))
echo "\$n" > "\${n_file}"
if [ "\$n" -eq 1 ]; then printf '%s' '[[]]'; exit 0; fi
echo "broken" >&2
exit 1
EOF
  chmod +x "${STUB_BIN}/gh"

  MAX_POLLS=2 POLL_INTERVAL=0 run "${SCRIPT}" o r 7 0
  [ "${status}" -eq 2 ]
  [[ "${output}" == *POLL_ERROR=* ]]
  [[ "${output}" != *NO_NEW_REVIEW* ]]
  [ "$(cat "${BATS_TEST_TMPDIR}/n")" -eq 2 ]
}

@test "POLL_ERROR: a non-integer POLL_INTERVAL is refused before any fetch" {
  stub_bin gh <<'GHSTUB'
#!/usr/bin/env bash
echo "unexpected gh call: $*" >&2; exit 9
GHSTUB
  POLL_INTERVAL=x run "${SCRIPT}" o r 7 0
  [ "${status}" -eq 2 ]
  [ "${output}" = "POLL_ERROR=POLL_INTERVAL must be a non-negative integer, got 'x'" ]
}

@test "the last pass is not followed by a sleep" {
  stub_bin gh <<'GHSTUB'
#!/usr/bin/env bash
echo '[[]]'
GHSTUB
  stub_bin sleep <<'SLEEPSTUB'
#!/usr/bin/env bash
echo "sleep $*" >> "${BATS_TEST_TMPDIR}/sleep.log"
SLEEPSTUB
  MAX_POLLS=3 POLL_INTERVAL=5 run "${SCRIPT}" o r 7 0
  [ "${output}" = "NO_NEW_REVIEW" ]
  [ "$(cat "${BATS_TEST_TMPDIR}/sleep.log")" = "$(printf 'sleep 5\nsleep 5')" ]
}
