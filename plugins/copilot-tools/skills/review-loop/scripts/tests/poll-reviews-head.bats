#!/usr/bin/env bats

load 'test_helper'

SCRIPT="${BATS_TEST_DIRNAME}/../poll-reviews.sh"
HEAD=aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa
OTHER=bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb

setup() {
  setup_stub_path
  export MAX_POLLS=1
}

@test "head-scoped polling returns only new reviews of the pushed head" {
  stub_bin gh <<EOF
#!/usr/bin/env bash
printf '%s' '[[
  {"id":101,"user":{"login":"copilot-pull-request-reviewer[bot]"},"state":"COMMENTED","commit_id":"${OTHER}","submitted_at":"2026-01-01T00:01:00Z"},
  {"id":102,"user":{"login":"github-advanced-security[bot]"},"state":"COMMENTED","commit_id":"${HEAD}","submitted_at":"2026-01-01T00:02:00Z"},
  {"id":103,"user":{"login":"copilot-pull-request-reviewer[bot]"},"state":"COMMENTED","commit_id":"${HEAD}","submitted_at":"2026-01-01T00:03:00Z"}
]]'
EOF
  run "${SCRIPT}" o r 7 100 "${HEAD}"
  [ "${status}" -eq 0 ]
  [ "$(printf '%s' "${output#NEW_REVIEWS=}" | jq -r 'map(.id) | join(",")')" = '102,103' ]
}

@test "malformed head fails before polling" {
  setup_stub_path
  stub_bin gh <<'EOF'
#!/usr/bin/env bash
exit 99
EOF
  run "${SCRIPT}" o r 7 100 bad-head
  [ "${status}" -eq 2 ]
  [[ "${output}" == POLL_ERROR=head* ]]
}
