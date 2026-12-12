#!/usr/bin/env bats

load 'test_helper'

setup() {
  setup_stub_path
  query_root="${BATS_TEST_TMPDIR}/query root"
  mkdir "${query_root}"
}

@test "file matching detects planted ancestry and range files and their removal" {
  for name in .ancestors.control copilot-range-control; do
    pattern="${name%control}*"
    sentinel="${query_root}/${name}"
    assert_matching_files "${query_root}" "${pattern}" ""
    : >"${sentinel}"
    assert_matching_files "${query_root}" "${pattern}" "${sentinel}"
    run assert_matching_files "${query_root}" "${pattern}" ""
    [ "${status}" -eq 1 ]
    rm "${sentinel}"
    assert_matching_files "${query_root}" "${pattern}" ""
    run assert_matching_files "${query_root}" "${pattern}" "${sentinel}"
    [ "${status}" -eq 1 ]
  done
}

@test "file matching rejects a missing search root instead of accepting no matches" {
  run assert_matching_files "${query_root}/missing" '.ancestors.*' ""
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"file query failed"* ]]
}

@test "a silent query failure fools command substitution but fails file matching" {
  stub_bin find <<'EOF'
#!/usr/bin/env bash
exit 42
EOF
  for pattern in '.ancestors.*' 'copilot-range-*'; do
    run bash -c '[ -z "$(find "$1" -type f -name "$2" -print)" ]' _ "${query_root}" "${pattern}"
    [ "${status}" -eq 0 ]
    run assert_matching_files "${query_root}" "${pattern}" ""
    [ "${status}" -eq 1 ]
    [[ "${output}" == *"file query failed (42)"* ]]
  done
}

@test "file matching rejects partial query output even when it matches the expected sentinel" {
  stub_bin find <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "${QUERY_SENTINEL}"
exit 42
EOF
  for name in .ancestors.control copilot-range-control; do
    export QUERY_SENTINEL="${query_root}/${name}"
    : >"${QUERY_SENTINEL}"
    run assert_matching_files "${query_root}" "${name%control}*" "${QUERY_SENTINEL}"
    [ "${status}" -eq 1 ]
    [[ "${output}" == *"file query failed (42)"* ]]
  done
}
