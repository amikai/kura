#!/usr/bin/env bats
# Tests for review-head.sh -- the sha a review was made against, for Step 6's termination gate.

load 'test_helper'

SCRIPT="${BATS_TEST_DIRNAME}/../review-head.sh"

setup() {
  setup_stub_path
}

@test "returns the review's commit_id" {
  stub_bin gh <<'EOF'
#!/usr/bin/env bash
case "$*" in
  *"pulls/7/reviews/4835805538"*) echo "0123456789abcdef0123456789abcdef01234567" ;;
  *) echo "unexpected gh call: $*" >&2; exit 9 ;;
esac
EOF

  run "${SCRIPT}" o r 7 4835805538
  [ "${status}" -eq 0 ]
  [ "${output}" = "REVIEW_HEAD review=4835805538 sha=0123456789abcdef0123456789abcdef01234567" ]
}

@test "GH_HOST cannot redirect the review-head authority read" {
  export GH_HOST=example.ghe.test
  log="${BATS_TEST_TMPDIR}/gh.log"
  stub_bin gh <<EOF
#!/usr/bin/env bash
printf '%s\n' "\$*" > "${log}"
printf '%s\n' '0123456789abcdef0123456789abcdef01234567'
EOF
  run "${SCRIPT}" o r 7 4835805538
  [ "${status}" -eq 0 ]
  [ "$(cat "${log}")" = "api --hostname github.com repos/o/r/pulls/7/reviews/4835805538 --jq .commit_id" ]
}

@test "REVIEW_HEAD_ERROR: a JSON null commit_id is a failed read, not a value to compare" {
  # `gh api --jq .commit_id` exits 0 and prints the four characters `null`. Handed on, it differs
  # from every real head and routes a healthy round into "the head moved" -- a new round on the
  # evidence that a read failed.
  stub_bin gh <<'EOF'
#!/usr/bin/env bash
echo "null"
EOF

  run "${SCRIPT}" o r 7 999
  [ "${status}" -eq 2 ]
  [[ "${output}" == *"REVIEW_HEAD_ERROR=review 999 returned no 40-hex commit_id"* ]]
}

@test "REVIEW_HEAD_ERROR: an abbreviated sha is refused rather than compared" {
  stub_bin gh <<'EOF'
#!/usr/bin/env bash
echo "0123456"
EOF

  run "${SCRIPT}" o r 7 999
  [ "${status}" -eq 2 ]
  [[ "${output}" == *"REVIEW_HEAD_ERROR=review 999 returned no 40-hex commit_id"* ]]
}

@test "REVIEW_HEAD_ERROR: a 40-character non-hex string is refused" {
  # Length alone is not the check: a 40-character token that is not a sha would pass a `-eq 40`
  # test on its own and be compared against a real head.
  stub_bin gh <<'EOF'
#!/usr/bin/env bash
echo "zzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzz"
EOF

  run "${SCRIPT}" o r 7 999
  [ "${status}" -eq 2 ]
  [[ "${output}" == *"REVIEW_HEAD_ERROR=review 999 returned no 40-hex commit_id"* ]]
}

@test "REVIEW_HEAD_ERROR: an empty commit_id is refused" {
  stub_bin gh <<'EOF'
#!/usr/bin/env bash
echo ""
EOF

  run "${SCRIPT}" o r 7 999
  [ "${status}" -eq 2 ]
  [[ "${output}" == *"REVIEW_HEAD_ERROR=review 999 returned no 40-hex commit_id"* ]]
}

@test "REVIEW_HEAD_ERROR: a failed fetch carries gh's own diagnosis" {
  stub_bin gh <<'EOF'
#!/usr/bin/env bash
echo "gh: Not Found (HTTP 404)" >&2
exit 1
EOF

  run "${SCRIPT}" o r 7 999
  [ "${status}" -eq 2 ]
  [[ "${output}" == *"REVIEW_HEAD_ERROR=gh api reviews/999 fetch failed"* ]]
  [[ "${output}" == *"Not Found (HTTP 404)"* ]]
}

@test "REVIEW_HEAD_ERROR: a non-numeric review id never reaches the API" {
  stub_bin gh <<'EOF'
#!/usr/bin/env bash
echo "gh must not be called" >&2
exit 9
EOF

  run "${SCRIPT}" o r 7 "not-a-number"
  [ "${status}" -eq 2 ]
  [[ "${output}" == *"review id must be a positive integer"* ]]
  [[ "${output}" != *"gh must not be called"* ]]
}

@test "REVIEW_HEAD_ERROR: a zero review id is refused, leading zeros and all" {
  stub_bin gh <<'EOF'
#!/usr/bin/env bash
echo "gh must not be called" >&2
exit 9
EOF

  run "${SCRIPT}" o r 7 "000"
  [ "${status}" -eq 2 ]
  [[ "${output}" == *"review id must be a positive integer"* ]]
}

@test "honors GH_BIN like its network-touching siblings" {
  # Without this, a caller pointing GH_BIN at a wrapper gets the wrapper for the reads that honor it
  # and the real gh here -- two API clients in one gate.
  stub_bin gh <<'EOF'
#!/usr/bin/env bash
echo "ffffffffffffffffffffffffffffffffffffffff"
EOF
  stub_bin my-gh <<'EOF'
#!/usr/bin/env bash
echo "0123456789abcdef0123456789abcdef01234567"
EOF

  GH_BIN=my-gh run "${SCRIPT}" o r 7 999
  [ "${status}" -eq 0 ]
  [ "${output}" = "REVIEW_HEAD review=999 sha=0123456789abcdef0123456789abcdef01234567" ]
}
