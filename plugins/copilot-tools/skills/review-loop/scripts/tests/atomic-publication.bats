#!/usr/bin/env bats

load 'test_helper'

setup() {
  setup_stub_path
  export REAL_JQ REAL_MV
  REAL_JQ=$(command -v jq)
  REAL_MV=$(command -v mv)
  control="${BATS_TEST_DIRNAME}/lib/atomic_signal_control.py"
  for tool in jq mv; do
    stub_bin "${tool}" <<EOF
#!/usr/bin/env bash
exec python3 "${control}" operation "${tool}" "\$@"
EOF
  done
  stub_bin gh <<'EOF'
#!/usr/bin/env bash
printf '%s\n' '{"number":42,"state":"open","html_url":"https://github.com/o/r/issues/42"}'
EOF
}

signal_case() {
  local caller="$1" stage="$2" target="$3" sig="$4" expected result
  local dir="${BATS_TEST_TMPDIR}/${caller}-${stage}-${target}-${sig}"
  mkdir "${dir}"
  export SIGNAL_SYNC="${dir}/sync" SIGNAL_PREFIX SIGNAL_JQ_ARG
  state_file="${dir}/state.json"
  "${REAL_JQ}" -n '{schema:4,owner:"o",repo:"r",pr:7,baseline:0,round:1,phase:"fixed",
    processed_reviews:[{round:1,review_ids:[555]}],
    ledger:[{comment_id:1001,review_id:555,round:1,source:"copilot",verdict:"followup",
      issue_draft:{title:"t",body:"b"}}]}' > "${state_file}"
  cp "${state_file}" "${dir}/before"
  if [ "${caller}" = recorder ]; then
    SIGNAL_PREFIX=.record-issue-url.candidate.
    SIGNAL_JQ_ARG=now
    command=(bash "${BATS_TEST_DIRNAME}/../record-issue-url.sh" "${state_file}" 1001 https://github.com/o/r/issues/42)
    expected=2
  else
    SIGNAL_PREFIX=.helper-write.
    SIGNAL_JQ_ARG=now
    command=(bash -c '
      . "$1"
      trap ": caller hup" HUP
      trap ": caller int" INT
      trap ": caller term" TERM
      trap ": caller exit" EXIT
      saved=$(trap -p HUP INT TERM EXIT)
      atomic_state_update "$2" "$(dirname "$2")/.helper-write.XXXXXX" \
        jq --arg now 2026-01-01T00:00:00Z ".updated_at = \$now" "$2"
      result=$?
      [ "$(trap -p HUP INT TERM EXIT)" = "$saved" ] || exit 99
      exit "$result"
    ' _ "${BATS_TEST_DIRNAME}/../lib.sh" "${state_file}")
    expected=1
  fi
  [ "${stage}" != mv-after ] || expected=0
  run python3 "${control}" control "${stage}" "${target}" "${sig}" "${command[@]}"
  [ "${status}" -eq 0 ] || { echo "${output}"; return 1; }
  result="${output}"
  [ "$("${REAL_JQ}" -r .status <<<"${result}")" -eq "${expected}" ] \
    || { echo "${caller}/${stage}/${target}/${sig}: ${result}"; return 1; }
  if [ "${expected}" -eq 0 ]; then
    if [ "${caller}" = helper ]; then
      [ "$("${REAL_JQ}" -r '.updated_at' "${state_file}")" = 2026-01-01T00:00:00Z ]
    else
      [ "$("${REAL_JQ}" -r .stdout <<<"${result}")" = 'ISSUE_URL_RECORDED comment=1001 changed=1' ]
      [ "$("${REAL_JQ}" -r '.ledger[0].issue_url' "${state_file}")" = https://github.com/o/r/issues/42 ]
    fi
  else
    cmp "${dir}/before" "${state_file}"
  fi
  run bash -c 'compgen -G "$1/.helper-write.*"; compgen -G "$1/.record-issue-url.*"' _ "${dir}"
  [ -z "${output}" ] || { echo "temporary files remain: ${output}"; return 1; }
}

@test "paused jq: parent HUP preserves bytes and cleans owned temporaries" {
  signal_case recorder jq parent HUP
  signal_case helper jq parent HUP
}

@test "paused jq: parent INT preserves bytes and cleans owned temporaries" {
  signal_case recorder jq parent INT
  signal_case helper jq parent INT
}

@test "paused jq: parent TERM preserves bytes and cleans owned temporaries" {
  signal_case recorder jq parent TERM
  signal_case helper jq parent TERM
}

@test "paused jq: direct helper parent signals fail without installing" {
  for sig in HUP INT TERM; do
    signal_case helper jq parent "${sig}"
  done
}

@test "paused jq: subprocess signals preserve bytes and clean owned temporaries" {
  for sig in HUP INT TERM; do
    signal_case recorder jq operation "${sig}"
    signal_case helper jq operation "${sig}"
  done
}

@test "paused failing mv: parent signals preserve original bytes and clean temporaries" {
  for sig in HUP INT TERM; do
    signal_case recorder mv-before parent "${sig}"
    signal_case helper mv-before parent "${sig}"
  done
}

@test "paused failing mv: subprocess signals preserve bytes and clean temporaries" {
  for sig in HUP INT TERM; do
    signal_case recorder mv-before operation "${sig}"
    signal_case helper mv-before operation "${sig}"
  done
}

@test "helper restores default ignored and custom traps after success and producer failure" {
  run env "PATH=${PATH#*:}" bash -c '
    . "$1"
    trap "" HUP
    trap - INT
    trap ": caller term" TERM
    trap ": caller exit" EXIT
    saved=$(trap -p HUP INT TERM EXIT)
    atomic_state_update "$2" "$2.tmp.XXXXXX" printf "{}" || exit 9
    [ "$(trap -p HUP INT TERM EXIT)" = "$saved" ] || exit 10
    if atomic_state_update "$2" "$2.tmp.XXXXXX" false; then exit 11; fi
    [ "$(trap -p HUP INT TERM EXIT)" = "$saved" ] || exit 12
  ' _ "${BATS_TEST_DIRNAME}/../lib.sh" "${BATS_TEST_TMPDIR}/state.json"
  [ "${status}" -eq 0 ]
  [ -z "${output}" ]
}

@test "paused installed mv: recorder subprocess HUP reports durable success" {
  signal_case recorder mv-after operation HUP
}

@test "paused installed mv: recorder subprocess INT reports durable success" {
  signal_case recorder mv-after operation INT
}

@test "paused installed mv: recorder subprocess TERM reports durable success" {
  signal_case recorder mv-after operation TERM
}

@test "paused installed mv: helper subprocess HUP reports durable success" {
  signal_case helper mv-after operation HUP
}

@test "paused installed mv: helper subprocess INT reports durable success" {
  signal_case helper mv-after operation INT
}

@test "paused installed mv: helper subprocess TERM reports durable success" {
  signal_case helper mv-after operation TERM
}

@test "identical bytes cannot turn an uninstalled candidate into success" {
  for mode in fail discard installed; do
    export INSTALL_MODE="${mode}"
    dir="${BATS_TEST_TMPDIR}/${mode}"
    mkdir "${dir}"
    printf '{}' > "${dir}/state.json"
    ln "${dir}/state.json" "${dir}/before"
    printf 'caller-owned\n' > "${dir}/descriptor"
    stub_bin mv <<'EOF'
#!/usr/bin/env bash
case "${INSTALL_MODE}" in
  discard) rm -f -- "$1" ;;
  installed) "${REAL_MV}" "$@" || exit ;;
esac
exit 1
EOF
    stub_bin jq <<'EOF'
#!/usr/bin/env bash
exec "${REAL_JQ}" "$@"
EOF
    run bash -c '
      . "$1"
      exec 3< "$3" 4< "$3"
      atomic_state_update "$2" "$2.tmp.XXXXXX" printf "{}"
      result=$?
      IFS= read -r value <&3
      [ "$value" = caller-owned ] || exit 99
      IFS= read -r value <&4
      [ "$value" = caller-owned ] || exit 98
      exit "$result"
    ' _ "${BATS_TEST_DIRNAME}/../lib.sh" "${dir}/state.json" "${dir}/descriptor"
    if [ "${mode}" = installed ]; then
      [ "${status}" -eq 0 ]
      refute test "${dir}/state.json" -ef "${dir}/before"
    else
      [ "${status}" -eq 1 ]
      [ "${dir}/state.json" -ef "${dir}/before" ]
    fi
    cmp "${dir}/before" "${dir}/state.json"
    run bash -c 'compgen -G "$1/state.json.tmp.*"' _ "${dir}"
    [ -z "${output}" ]
  done
}

@test "paused installed mv: parent HUP reports durable success and cleans temporaries" {
  signal_case recorder mv-after parent HUP
  signal_case helper mv-after parent HUP
}

@test "paused installed mv: parent INT reports durable success and cleans temporaries" {
  signal_case recorder mv-after parent INT
  signal_case helper mv-after parent INT
}

@test "paused installed mv: parent TERM reports durable success and cleans temporaries" {
  signal_case recorder mv-after parent TERM
  signal_case helper mv-after parent TERM
}
