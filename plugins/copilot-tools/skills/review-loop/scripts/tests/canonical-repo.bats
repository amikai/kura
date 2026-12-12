#!/usr/bin/env bats

load 'test_helper'

SCRIPT="${BATS_TEST_DIRNAME}/../canonical-repo.sh"

setup() {
  setup_stub_path
  log="${BATS_TEST_TMPDIR}/gh.log"
}

stub_repo() {
  local response="${1:-}"
  [ -n "${response}" ] || response='{"owner":{"login":"charliie-dev"},"name":"meta","full_name":"charliie-dev/meta","html_url":"https://github.com/charliie-dev/meta"}'
  stub_bin gh <<EOF
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "${log}"
printf '%s\n' '${response}'
EOF
}

@test "mixed-case lookup returns server canonical owner and repo on github.com" {
  export GH_HOST=example.ghe.test
  stub_repo
  run "${SCRIPT}" Charliie-Dev META
  [ "${status}" -eq 0 ]
  [ "${output}" = "CANONICAL_REPO owner=charliie-dev repo=meta" ]
  [ "$(cat "${log}")" = "api --hostname github.com repos/Charliie-Dev/META" ]
}

@test "malformed and inconsistent repository responses fail closed" {
  for response in \
    'not json' \
    '{"owner":{"login":"charliie-dev"},"name":"meta","full_name":"other/repo","html_url":"https://github.com/charliie-dev/meta"}' \
    '{"owner":{"login":"bad/name"},"name":"repo","full_name":"bad/name/repo","html_url":"https://github.com/bad/name/repo"}'; do
    stub_repo "${response}"
    run "${SCRIPT}" o r
    [ "${status}" -eq 2 ]
    [ "${output}" = "CANONICAL_REPO_ERROR code=response" ]
  done
}

@test "usage and API errors are exact" {
  run "${SCRIPT}"
  [ "${status}" -eq 2 ]
  [ "${output}" = "CANONICAL_REPO_ERROR code=usage" ]

  stub_bin gh <<'EOF'
#!/usr/bin/env bash
exit 1
EOF
  run "${SCRIPT}" o r
  [ "${status}" -eq 2 ]
  [ "${output}" = "CANONICAL_REPO_ERROR code=api" ]
}

@test "script is executable and works from an arbitrary CWD" {
  stub_repo
  [ -x "${SCRIPT}" ]
  run bash -c 'cd / && exec "$1" Charliie-Dev META' _ "${SCRIPT}"
  [ "${status}" -eq 0 ]
  [ "${output}" = "CANONICAL_REPO owner=charliie-dev repo=meta" ]
}
