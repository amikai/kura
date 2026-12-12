#!/usr/bin/env bats

load 'test_helper'

SCRIPT="${BATS_TEST_DIRNAME}/../record-issue-url.sh"
VALIDATOR="${BATS_TEST_DIRNAME}/../validate-state.sh"

setup() {
  setup_stub_path
  state_file="${BATS_TEST_TMPDIR}/state.json"
  stub_open_issue
}

stub_open_issue() {
  stub_bin gh <<'EOF'
#!/usr/bin/env bash
case "$*" in
  "api --hostname github.com repos/o/r/issues/42") printf '%s\n' '{"number":42,"state":"open","html_url":"https://github.com/o/r/issues/42"}' ;;
  *) exit 9 ;;
esac
EOF
}

make_state() {
  local id="${1:-1001}" source="${2:-copilot}" extra="${3:-}"
  [ -n "${extra}" ] || extra='{}'
  jq -n --arg id "${id}" --arg source "${source}" --argjson extra "${extra}" '
    {schema:4,owner:"o",repo:"r",pr:7,baseline:0,round:1,phase:"review-received",
     processed_reviews:[{round:1,review_ids:[555],new_comment_count:1,contract_line_delta:null}],
     ledger:[({comment_id:(if ($id|test("^[0-9]+$")) then ($id|tonumber) else $id end),review_id:555,
              round:1,source:$source,verdict:"followup",reply_draft:"track",
              issue_draft:{title:"title",body:"body"}} + $extra)]}' > "${state_file}"
}

mode_of() {
  if stat -f '%Lp' "$1" >/dev/null 2>&1; then stat -f '%Lp' "$1"; else stat -c '%a' "$1"; fi
}

copy_recorder_sandbox() {
  local sandbox="$1"
  mkdir "${sandbox}"
  cp "${SCRIPT}" "${VALIDATOR}" "${BATS_TEST_DIRNAME}/../lib.sh" "${sandbox}/"
  chmod +x "${sandbox}"/*.sh
}

@test "records a canonical issue URL in one owner-only install" {
  make_state
  before="${BATS_TEST_TMPDIR}/before.json"
  cp "${state_file}" "${before}"

  run "${SCRIPT}" "${state_file}" 1001 https://github.com/o/r/issues/42
  [ "${status}" -eq 0 ]
  [ "${output}" = "ISSUE_URL_RECORDED comment=1001 changed=1" ]
  [ "$(jq -r '.ledger[0].issue_url' "${state_file}")" = "https://github.com/o/r/issues/42" ]
  [ "$(mode_of "${state_file}")" = 600 ]
  run bash "${VALIDATOR}" "${state_file}"
  [ "${status}" -eq 0 ] || { echo "${output}"; false; }
  diff <(jq -S 'del(.updated_at,.ledger[0].issue_url)' "${before}") \
       <(jq -S 'del(.updated_at,.ledger[0].issue_url)' "${state_file}")
}

@test "GH_HOST cannot redirect issue verification away from github.com" {
  export GH_HOST=example.ghe.test
  make_state
  log="${BATS_TEST_TMPDIR}/gh.log"
  stub_bin gh <<EOF
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "${log}"
case "\$*" in
  "api --hostname github.com repos/o/r/issues/42") printf '%s\n' '{"number":42,"state":"open","html_url":"https://github.com/o/r/issues/42"}' ;;
  *) exit 9 ;;
esac
EOF
  run "${SCRIPT}" "${state_file}" 1001 https://github.com/o/r/issues/42
  [ "${status}" -eq 0 ]
  [ "$(cat "${log}")" = "api --hostname github.com repos/o/r/issues/42" ]
}

@test "reuse is exact and an idempotent rerun reports changed=0" {
  make_state 1001 copilot '{"issue_draft":null,"issue_reuse_url":"https://github.com/o/r/issues/42"}'
  run "${SCRIPT}" "${state_file}" 1001 https://github.com/o/r/issues/42
  [ "${status}" -eq 0 ]
  [ "${output}" = "ISSUE_URL_RECORDED comment=1001 changed=1" ]
  run "${SCRIPT}" "${state_file}" 1001 https://github.com/o/r/issues/42
  [ "${status}" -eq 0 ]
  [ "${output}" = "ISSUE_URL_RECORDED comment=1001 changed=0" ]
}

@test "a conflicting existing URL fails without changing one byte" {
  make_state 1001 copilot '{"issue_url":"https://github.com/o/r/issues/41"}'
  before="${BATS_TEST_TMPDIR}/before"
  cp "${state_file}" "${before}"
  run "${SCRIPT}" "${state_file}" 1001 https://github.com/o/r/issues/42
  [ "${status}" -eq 2 ]
  [ "${output}" = "ISSUE_URL_ERROR code=conflict comment=1001" ]
  cmp "${before}" "${state_file}"
}

@test "closed issues, pull requests, and unreadable API responses are issue failures" {
  make_state
  before="${BATS_TEST_TMPDIR}/before"
  cp "${state_file}" "${before}"
  for response in \
    '{"number":42,"state":"closed","html_url":"https://github.com/o/r/issues/42"}' \
    '{"number":42,"state":"open","pull_request":{},"html_url":"https://github.com/o/r/issues/42"}' \
    '{"number":42,"state":"open","html_url":"https://github.com/o/r/issues/99"}' \
    'not json'; do
    stub_bin gh <<EOF
#!/usr/bin/env bash
printf '%s\n' '${response}'
EOF
    run "${SCRIPT}" "${state_file}" 1001 https://github.com/o/r/issues/42
    [ "${status}" -eq 2 ]
    [ "${output}" = "ISSUE_URL_ERROR code=issue comment=1001" ]
    cmp "${before}" "${state_file}"
  done
}

@test "invalid original states, symlinks, missing rows, non-followups, and extra args fail closed" {
  make_state
  before="${BATS_TEST_TMPDIR}/before"
  cp "${state_file}" "${before}"
  run "${SCRIPT}" "${state_file}" 1001 https://github.com/o/r/issues/42 extra
  [ "${status}" -eq 2 ]
  [ "${output}" = "ISSUE_URL_ERROR code=usage comment=invalid" ]
  cmp "${before}" "${state_file}"

  run "${SCRIPT}" "${state_file}" 9999 https://github.com/o/r/issues/42
  [ "${status}" -eq 2 ]
  [ "${output}" = "ISSUE_URL_ERROR code=row comment=9999" ]
  cmp "${before}" "${state_file}"

  jq '.ledger[0].verdict="accept" | del(.ledger[0].issue_draft)' "${state_file}" > "${state_file}.t" && mv "${state_file}.t" "${state_file}"
  cp "${state_file}" "${before}"
  run "${SCRIPT}" "${state_file}" 1001 https://github.com/o/r/issues/42
  [ "${status}" -eq 2 ]
  [ "${output}" = "ISSUE_URL_ERROR code=row comment=1001" ]
  cmp "${before}" "${state_file}"

  printf '{} {}' > "${state_file}"
  cp "${state_file}" "${before}"
  run "${SCRIPT}" "${state_file}" 1001 https://github.com/o/r/issues/42
  [ "${status}" -eq 2 ]
  [ "${output}" = "ISSUE_URL_ERROR code=state comment=1001" ]
  cmp "${before}" "${state_file}"

  make_state
  ln -s "${state_file}" "${BATS_TEST_TMPDIR}/link.json"
  run "${SCRIPT}" "${BATS_TEST_TMPDIR}/link.json" 1001 https://github.com/o/r/issues/42
  [ "${status}" -eq 2 ]
  [ "${output}" = "ISSUE_URL_ERROR code=state comment=1001" ]
}

@test "spaces, globs, leading dashes, and newlines in the state path are handled literally" {
  for name in 'state space [*].json' '-leading.json' $'state\nline.json'; do
    state_file="${BATS_TEST_TMPDIR}/${name}"
    make_state
    run "${SCRIPT}" "${state_file}" 1001 https://github.com/o/r/issues/42
    [ "${status}" -eq 0 ] || { printf 'path=%q output=%s\n' "${state_file}" "${output}"; false; }
  done
}

@test "validator and install failures preserve bytes and leave no sibling temporary files" {
  make_state
  before="${BATS_TEST_TMPDIR}/before"
  cp "${state_file}" "${before}"

  sandbox="${BATS_TEST_TMPDIR}/scripts"
  copy_recorder_sandbox "${sandbox}"
  cat > "${sandbox}/validate-state.sh" <<'EOF'
#!/usr/bin/env bash
echo WRONG_TOKEN
exit 0
EOF
  run "${sandbox}/record-issue-url.sh" "${state_file}" 1001 https://github.com/o/r/issues/42
  [ "${status}" -eq 2 ]
  [ "${output}" = "ISSUE_URL_ERROR code=validate comment=1001" ]
  cmp "${before}" "${state_file}"
  run bash -c 'compgen -G "$1/.record-issue-url.*"' _ "${BATS_TEST_TMPDIR}"
  [ "${status}" -ne 0 ] || { echo "temporary files remain: ${output}"; false; }

  real_mv=$(command -v mv)
  stub_bin mv <<EOF
#!/usr/bin/env bash
case "\$1" in
  *.record-issue-url.candidate.*) exit 1 ;;
  *) exec "${real_mv}" "\$@" ;;
esac
EOF
  run "${SCRIPT}" "${state_file}" 1001 https://github.com/o/r/issues/42
  [ "${status}" -eq 2 ]
  [ "${output}" = "ISSUE_URL_ERROR code=install comment=1001" ]
  cmp "${before}" "${state_file}"
}

assert_old_or_new_captures() {
  local before="$1" after="$2" capture found=0
  for capture in "$3"/capture.*; do
    [ -f "${capture}" ] || continue
    found=$((found + 1))
    cmp -s "${capture}" "${before}" || cmp -s "${capture}" "${after}" \
      || { echo "torn reader capture: ${capture}" >&2; return 1; }
  done
  [ "${found}" -ge 2 ]
}

@test "readers overlapping repeated replacements see only complete old or new bytes" {
  make_state
  sandbox="${BATS_TEST_TMPDIR}/atomic-scripts"
  copy_recorder_sandbox "${sandbox}"
  sync_dir="${BATS_TEST_TMPDIR}/sync"
  mkdir "${sync_dir}"
  export SYNC_DIR="${sync_dir}"
  real_mv=$(command -v mv)
  stub_bin mv <<EOF
#!/usr/bin/env bash
case "\$1" in
  *.record-issue-url.candidate.*)
    : > "\${SYNC_DIR}/ready"
    while [ ! -e "\${SYNC_DIR}/release" ]; do sleep 0.01; done
    "${real_mv}" "\$@" || exit
    : > "\${SYNC_DIR}/installed"
    while [ ! -e "\${SYNC_DIR}/finish" ]; do sleep 0.01; done
    ;;
  *) exec "${real_mv}" "\$@" ;;
esac
EOF

  for iteration in 1 2 3 4 5; do
    rm -f "${sync_dir}"/*
    captures="${BATS_TEST_TMPDIR}/captures-${iteration}"
    mkdir "${captures}"
    before="${BATS_TEST_TMPDIR}/before-${iteration}"
    after="${BATS_TEST_TMPDIR}/after-${iteration}"
    cp "${state_file}" "${before}"

    "${sandbox}/record-issue-url.sh" "${state_file}" 1001 https://github.com/o/r/issues/42 \
      > "${BATS_TEST_TMPDIR}/writer-${iteration}.out" &
    writer_pid=$!
    for _ in {1..200}; do [ -e "${sync_dir}/ready" ] && break; sleep 0.01; done
    [ -e "${sync_dir}/ready" ] || { kill "${writer_pid}" 2>/dev/null || true; wait "${writer_pid}" || true; false; }

    (
      n=0
      while [ ! -e "${sync_dir}/stop" ]; do
        n=$((n + 1))
        cat "${state_file}" > "${captures}/capture.${n}"
      done
    ) &
    reader_pid=$!
    for _ in {1..200}; do compgen -G "${captures}/capture.*" >/dev/null && break; sleep 0.01; done
    pre_count=$(find "${captures}" -type f | wc -l | tr -d ' ')
    : > "${sync_dir}/release"
    for _ in {1..200}; do [ -e "${sync_dir}/installed" ] && break; sleep 0.01; done
    [ -e "${sync_dir}/installed" ] || { kill "${reader_pid}" "${writer_pid}" 2>/dev/null || true; wait "${reader_pid}" || true; wait "${writer_pid}" || true; false; }
    for _ in {1..200}; do
      post_count=$(find "${captures}" -type f | wc -l | tr -d ' ')
      [ "${post_count}" -gt "${pre_count}" ] && break
      sleep 0.01
    done
    : > "${sync_dir}/stop"
    : > "${sync_dir}/finish"
    wait "${reader_pid}"
    wait "${writer_pid}"
    [ "$(cat "${BATS_TEST_TMPDIR}/writer-${iteration}.out")" = \
      "ISSUE_URL_RECORDED comment=1001 changed=$([ "${iteration}" -eq 1 ] && echo 1 || echo 0)" ]
    cp "${state_file}" "${after}"
    assert_old_or_new_captures "${before}" "${after}" "${captures}"
  done
}

@test "atomic reader assertion rejects a synchronized in-place partial write" {
  before="${BATS_TEST_TMPDIR}/old"
  after="${BATS_TEST_TMPDIR}/new"
  captures="${BATS_TEST_TMPDIR}/torn-captures"
  mkdir "${captures}"
  printf '%010000d' 0 > "${before}"
  printf '%010000d' 1 > "${after}"
  cp "${before}" "${captures}/capture.1"
  head -c 5000 "${after}" > "${captures}/capture.2"
  cp "${after}" "${captures}/capture.3"
  run assert_old_or_new_captures "${before}" "${after}" "${captures}"
  [ "${status}" -ne 0 ]
  [[ "${output}" == *"torn reader capture"* ]]
}

@test "a concurrent source change fails loud without overwriting the other writer" {
  make_state
  export LIVE_STATE="${state_file}"
  stub_bin gh <<'EOF'
#!/usr/bin/env bash
printf '\n' >> "${LIVE_STATE}"
printf '%s\n' '{"number":42,"state":"open","html_url":"https://github.com/o/r/issues/42"}'
EOF
  run "${SCRIPT}" "${state_file}" 1001 https://github.com/o/r/issues/42
  [ "${status}" -eq 2 ]
  [ "${output}" = "ISSUE_URL_ERROR code=concurrent-write comment=1001" ]
  [ "$(jq -r '.ledger[0].issue_url // "absent"' "${state_file}")" = absent ]
}

@test "empty malformed concatenated and schema-invalid candidates never install" {
  make_state
  before="${BATS_TEST_TMPDIR}/before"
  cp "${state_file}" "${before}"
  real_jq=$(command -v jq)
  for mode in empty malformed concatenated schema; do
    export PRODUCER_MODE="${mode}"
    stub_bin jq <<EOF
#!/usr/bin/env bash
for arg in "\$@"; do
  case "\$arg" in
    *'.ledger=['*'.issue_url='*)
      case "\${PRODUCER_MODE}" in
        empty) exit 0 ;;
        malformed) printf '{'; exit 0 ;;
        concatenated) printf '{} {}'; exit 0 ;;
        schema) "${real_jq}" "\$@" | "${real_jq}" '.schema=9'; exit \${PIPESTATUS[0]} ;;
      esac
      ;;
  esac
done
exec "${real_jq}" "\$@"
EOF
    run "${SCRIPT}" "${state_file}" 1001 https://github.com/o/r/issues/42
    [ "${status}" -eq 2 ] || { echo "${mode}: ${output}"; false; }
    case "${mode}" in
      schema) [ "${output}" = "ISSUE_URL_ERROR code=validate comment=1001" ] ;;
      *) [ "${output}" = "ISSUE_URL_ERROR code=produce comment=1001" ] ;;
    esac
    cmp "${before}" "${state_file}"
  done
}

@test "the recorder accepts a calendar-valid pre-1900 clock consistently" {
  make_state
  stub_bin date <<'EOF'
#!/usr/bin/env bash
printf '%s\n' '1899-12-31T23:59:59Z'
EOF
  run "${SCRIPT}" "${state_file}" 1001 https://github.com/o/r/issues/42
  [ "${status}" -eq 0 ]
  [ "${output}" = "ISSUE_URL_RECORDED comment=1001 changed=1" ]
  [ "$(jq -r '.updated_at' "${state_file}")" = '1899-12-31T23:59:59Z' ]
}

@test "the recorder rejects a bad first clock read even when a later read would succeed" {
  for mode in fail malformed calendar; do
    make_state
    before="${BATS_TEST_TMPDIR}/clock-${mode}-before"
    cp "${state_file}" "${before}"
    export DATE_MODE="${mode}" DATE_COUNT="${BATS_TEST_TMPDIR}/date-${mode}.count"
    stub_bin date <<'EOF'
#!/usr/bin/env bash
count=$(cat "${DATE_COUNT}" 2>/dev/null || printf 0)
count=$((count + 1))
printf '%s' "${count}" > "${DATE_COUNT}"
if [ "${count}" -eq 1 ]; then
  case "${DATE_MODE}" in
    fail) exit 1 ;;
    malformed) printf '%s\n' 'not-a-timestamp' ;;
    calendar) printf '%s\n' '2026-02-31T12:00:00Z' ;;
  esac
else
  printf '%s\n' '2026-08-17T01:02:03Z'
fi
EOF
    run "${SCRIPT}" "${state_file}" 1001 https://github.com/o/r/issues/42
    [ "${status}" -eq 2 ]
    [ "${output}" = "ISSUE_URL_ERROR code=produce comment=1001" ]
    cmp "${before}" "${state_file}"
    [ "$(cat "${DATE_COUNT}")" -eq 1 ]
    run bash -c 'compgen -G "$1/.record-issue-url.*"' _ "$(dirname "${state_file}")"
    [ "${status}" -ne 0 ]
  done
}

@test "signal cleanup preserves bytes and removes siblings" {
  make_state
  before="${BATS_TEST_TMPDIR}/before"
  cp "${state_file}" "${before}"
  stub_bin gh <<'EOF'
#!/usr/bin/env bash
target=$(ps -o ppid= -p "$PPID" | tr -d ' ')
kill -TERM "${target}"
sleep 0.1
exit 143
EOF
  run "${SCRIPT}" "${state_file}" 1001 https://github.com/o/r/issues/42
  [ "${status}" -eq 2 ]
  [ "${output}" = "ISSUE_URL_ERROR code=install comment=1001" ] || { echo "signal output: ${output}"; false; }
  cmp "${before}" "${state_file}"
  run bash -c 'compgen -G "$1/.record-issue-url.*"' _ "${BATS_TEST_TMPDIR}"
  [ "${status}" -ne 0 ] || { echo "temporary files remain: ${output}"; false; }
}

@test "an unwritable parent fails without changing the state" {
  dir="${BATS_TEST_TMPDIR}/locked"
  mkdir "${dir}"
  state_file="${dir}/state.json"
  make_state
  before="${BATS_TEST_TMPDIR}/before-locked"
  cp "${state_file}" "${before}"
  chmod 500 "${dir}"
  run "${SCRIPT}" "${state_file}" 1001 https://github.com/o/r/issues/42
  chmod 700 "${dir}"
  [ "${status}" -eq 2 ]
  [ "${output}" = "ISSUE_URL_ERROR code=state comment=1001" ]
  cmp "${before}" "${state_file}"
}

@test "malformed owner and repo segments are state errors before URL or API handling" {
  fields=(owner owner owner owner repo repo repo repo)
  values=('%evil' 'bad\name' '.' 'o/evil' '%evil' 'bad\name' '..' 'r/evil')
  for ((i=0; i<${#fields[@]}; i++)); do
    make_state
    jq --arg field "${fields[i]}" --arg value "${values[i]}" '.[$field]=$value' \
      "${state_file}" > "${state_file}.t" && mv "${state_file}.t" "${state_file}"
    owner=$(jq -r '.owner' "${state_file}")
    repo=$(jq -r '.repo' "${state_file}")
    url="https://github.com/${owner}/${repo}/issues/42"
    before="${BATS_TEST_TMPDIR}/segment-before-${i}"
    cp "${state_file}" "${before}"
    : > "${BATS_TEST_TMPDIR}/segment-gh.log"
    stub_bin gh <<EOF
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "${BATS_TEST_TMPDIR}/segment-gh.log"
printf '%s\n' '{"number":42,"state":"open","html_url":"https://github.com/o/r/issues/42"}'
EOF
    run "${SCRIPT}" "${state_file}" 1001 "${url}"
    [ "${status}" -eq 2 ] || { printf '%s=%q: %s\n' "${fields[i]}" "${values[i]}" "${output}"; false; }
    [ "${output}" = "ISSUE_URL_ERROR code=state comment=1001" ]
    [ ! -s "${BATS_TEST_TMPDIR}/segment-gh.log" ]
    cmp "${before}" "${state_file}"
  done
}

@test "the recorder is directly executable from an arbitrary working directory" {
  make_state
  [ -x "${SCRIPT}" ]
  run bash -c 'cd / && exec "$1" "$2" 1001 https://github.com/o/r/issues/42' _ "${SCRIPT}" "${state_file}"
  [ "${status}" -eq 0 ]
  [ "${output}" = "ISSUE_URL_RECORDED comment=1001 changed=1" ]
}
