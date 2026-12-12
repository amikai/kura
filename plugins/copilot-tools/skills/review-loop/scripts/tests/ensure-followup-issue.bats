#!/usr/bin/env bats

load 'test_helper'

SCRIPT="${BATS_TEST_DIRNAME}/../ensure-followup-issue.sh"

setup() {
  setup_stub_path
  state_file="${BATS_TEST_TMPDIR}/state.json"
  log="${BATS_TEST_TMPDIR}/gh.log"
  export GH_LOG="${log}"
}

make_state() {
  local shape="${1:-draft}" source="${2:-copilot}"
  if [ "${shape}" = reuse ]; then
    followup='{"issue_draft":null,"issue_reuse_url":"https://github.com/o/r/issues/42"}'
  else
    followup='{"issue_draft":{"title":"title $(never execute)","body":"body `never execute`"},"issue_reuse_url":null}'
  fi
  jq -n --arg source "${source}" --argjson followup "${followup}" '
    {schema:4,owner:"o",repo:"r",pr:7,baseline:0,round:1,phase:"review-received",
     processed_reviews:[{round:1,review_ids:[555],new_comment_count:1,contract_line_delta:null}],
     ledger:[({comment_id:1001,review_id:555,round:1,source:$source,verdict:"followup",
               reply_draft:"track"}+$followup)]}' > "${state_file}"
}

stub_gh() {
  local list="${1:-[]}" create="${2:-https://github.com/o/r/issues/42}"
  stub_bin gh <<EOF
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "${GH_LOG}"
case "\$*" in
  "api --hostname github.com --paginate repos/o/r/issues?state=all&per_page=100") printf '%s\n' '${list}' | jq 'map(.html_url=.url | del(.url))' ;;
  issue\ create*) printf '%s\n' '${create}' ;;
  "api --hostname github.com repos/o/r/issues/42") printf '%s\n' '{"number":42,"state":"open","html_url":"https://github.com/o/r/issues/42"}' ;;
  *) exit 9 ;;
esac
EOF
}

@test "new issue creation uses a body file, records through the recorder, and returns no URL" {
  make_state draft
  stub_gh '[]'
  run "${SCRIPT}" o r 7 "${state_file}" 1001
  [ "${status}" -eq 0 ]
  [ "${output}" = "FOLLOWUP_READY comment=1001" ]
  [ "$(jq -r '.ledger[0].issue_url' "${state_file}")" = https://github.com/o/r/issues/42 ]
  grep -q '^issue create --repo github.com/o/r --title title ' "${log}"
  grep -q -- '--body-file ' "${log}"
  refute grep -q 'body `never execute`' "${log}"
}

@test "GH_HOST cannot redirect followup search or creation away from github.com" {
  export GH_HOST=example.ghe.test
  make_state draft
  stub_gh '[]'
  run "${SCRIPT}" o r 7 "${state_file}" 1001
  [ "${status}" -eq 0 ]
  grep -q '^api --hostname github.com --paginate repos/o/r/issues?' "${log}"
  grep -q '^issue create --repo github.com/o/r ' "${log}"
}

@test "marker recovery is boundary-aware and does not create a duplicate" {
  make_state draft
  stub_gh '[{"number":42,"url":"https://github.com/o/r/issues/42","body":"x\nreview-loop-followup pr#7 comment#1001\n"},{"number":41,"url":"https://github.com/o/r/issues/41","body":"review-loop-followup pr#7 comment#10010\n"}]'
  run "${SCRIPT}" o r 7 "${state_file}" 1001
  [ "${status}" -eq 0 ]
  [ "${output}" = "FOLLOWUP_READY comment=1001" ]
  refute grep -q '^issue create ' "${log}"
  [ "$(jq -r '.ledger[0].issue_url' "${state_file}")" = https://github.com/o/r/issues/42 ]
}

@test "marker beyond the first page is recovered without creating a duplicate" {
  make_state draft
  export PAGE_ONE="${BATS_TEST_TMPDIR}/page-one.json" PAGE_TWO="${BATS_TEST_TMPDIR}/page-two.json"
  jq -n '[range(100;200) | {number:.,html_url:("https://github.com/o/r/issues/"+tostring),body:"unrelated"}]' > "${PAGE_ONE}"
  jq -n '[{number:42,html_url:"https://github.com/o/r/issues/42",body:"review-loop-followup pr#7 comment#1001\n"}]' > "${PAGE_TWO}"
  stub_bin gh <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "${GH_LOG}"
case "$*" in
  "issue list --repo github.com/o/r --state all --limit 100 --json number,url,body")
    jq 'map(.url=.html_url)' "${PAGE_ONE}" ;;
  "api --hostname github.com --paginate repos/o/r/issues?state=all&per_page=100")
    cat "${PAGE_ONE}" "${PAGE_TWO}" ;;
  issue\ create*) printf '%s\n' 'https://github.com/o/r/issues/42' ;;
  "api --hostname github.com repos/o/r/issues/42")
    printf '%s\n' '{"number":42,"state":"open","html_url":"https://github.com/o/r/issues/42"}' ;;
  *) exit 9 ;;
esac
EOF
  run "${SCRIPT}" o r 7 "${state_file}" 1001
  [ "${status}" -eq 0 ]
  [ "${output}" = 'FOLLOWUP_READY comment=1001' ]
  refute grep -q '^issue create ' "${log}"
  [ "$(jq -r '.ledger[0].issue_url' "${state_file}")" = https://github.com/o/r/issues/42 ]
  run "${SCRIPT}" o r 7 "${state_file}" 1001
  [ "${status}" -eq 0 ]
  refute grep -q '^issue create ' "${log}"
}

malformed_marker_case() {
  local mutation="$1" earlier_match="${2:-false}"
  make_state draft
  cp "${state_file}" "${BATS_TEST_TMPDIR}/before"
  export RECOVERY_PAGES="${BATS_TEST_TMPDIR}/recovery-pages.json"
  jq -n --argjson earlier "${earlier_match}" '
    [range(100;200) | {number:.,html_url:("https://github.com/o/r/issues/"+tostring),body:"unrelated"}]
    + if $earlier then [{number:42,html_url:"https://github.com/o/r/issues/42",body:"review-loop-followup pr#7 comment#1001"}] else [] end' > "${RECOVERY_PAGES}"
  jq -n '[{number:42,html_url:"https://github.com/o/r/issues/42",body:"review-loop-followup pr#7 comment#1001\n"}]
    | .[0] |= ('"${mutation}"')' >> "${RECOVERY_PAGES}"
  : > "${log}"
  stub_bin gh <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "${GH_LOG}"
case "$*" in
  "api --hostname github.com --paginate repos/o/r/issues?state=all&per_page=100") cat "${RECOVERY_PAGES}" ;;
  issue\ create*) printf '%s\n' 'https://github.com/o/r/issues/43' ;;
  "api --hostname github.com repos/o/r/issues/42")
    printf '%s\n' '{"number":42,"state":"open","html_url":"https://github.com/o/r/issues/42"}' ;;
  "api --hostname github.com repos/o/r/issues/43")
    printf '%s\n' '{"number":43,"state":"open","html_url":"https://github.com/o/r/issues/43"}' ;;
  *) exit 9 ;;
esac
EOF
  run "${SCRIPT}" o r 7 "${state_file}" 1001
  refute grep -q '^issue create ' "${log}"
  [ "${status}" -eq 2 ]
  [ "${output}" = 'FOLLOWUP_ERROR code=search comment=1001' ]
  cmp "${BATS_TEST_TMPDIR}/before" "${state_file}"
}

@test "matching later-page issue with missing URL refuses duplicate creation" {
  malformed_marker_case 'del(.html_url)'
}

@test "matching later-page issue with null URL refuses duplicate creation" {
  malformed_marker_case '.html_url=null'
}

@test "every matching recovery record must have a valid issue identity even after a valid match" {
  for mutation in 'del(.html_url)' '.html_url=null' '.html_url=""' '.html_url=false' \
    '.html_url=42' '.html_url=[]' '.html_url={}' \
    '.html_url="https://github.com/o/r/issues/43"' \
    '.html_url="https://github.com/other/r/issues/42"' \
    '.html_url="https://github.com/o/r/issues/42\n"' \
    'del(.number)' '.number="42"' '.number=0' '.number=42.5'; do
    malformed_marker_case "${mutation}" true
  done
}

@test "marker recovery ignores a marker embedded in a longer line" {
  make_state draft
  stub_gh '[{"number":41,"url":"https://github.com/o/r/issues/41","body":"quoted-review-loop-followup pr#7 comment#1001\n"}]'
  run "${SCRIPT}" o r 7 "${state_file}" 1001
  [ "${status}" -eq 0 ]
  [ "${output}" = "FOLLOWUP_READY comment=1001" ]
  grep -q '^issue create ' "${log}"
  [ "$(jq -r '.ledger[0].issue_url' "${state_file}")" = https://github.com/o/r/issues/42 ]
}

@test "marker recovery requires the target marker to own the final body line" {
  make_state draft
  stub_gh '[{"number":41,"url":"https://github.com/o/r/issues/41","body":"review-loop-followup pr#7 comment#1001\n\nreview-loop-followup pr#7 comment#2002\n"}]'
  run "${SCRIPT}" o r 7 "${state_file}" 1001
  [ "${status}" -eq 0 ]
  [ "${output}" = "FOLLOWUP_READY comment=1001" ]
  grep -q '^issue create ' "${log}"
  [ "$(jq -r '.ledger[0].issue_url' "${state_file}")" = https://github.com/o/r/issues/42 ]
}

@test "marker recovery excludes pull requests even when they carry the exact final marker" {
  make_state draft
  stub_gh '[{"number":"bad","url":null,"pull_request":{},"body":"review-loop-followup pr#7 comment#1001\n"},{"number":41,"url":"https://github.com/o/r/pull/41","pull_request":{},"body":"review-loop-followup pr#7 comment#1001\n"},{"number":42,"url":"https://github.com/o/r/issues/42","body":"review-loop-followup pr#7 comment#1001"}]'
  run "${SCRIPT}" o r 7 "${state_file}" 1001
  [ "${status}" -eq 0 ]
  [ "${output}" = 'FOLLOWUP_READY comment=1001' ]
  refute grep -q '^issue create ' "${log}"
}

@test "only an exact final marker with an optional final newline owns recovery" {
  for body in 'review-loop-followup pr#7 comment#1001 ' \
    $'review-loop-followup pr#7 comment#1001\n\n' \
    $'review-loop-followup pr#7 comment#1001\nquoted later' \
    'review-loop-followup pr#7 comment#10010'; do
    make_state draft
    : > "${log}"
    stub_gh "$(jq -nc --arg body "${body}" '[{number:41,url:"https://github.com/o/r/issues/41",body:$body}]')"
    run "${SCRIPT}" o r 7 "${state_file}" 1001
    [ "${status}" -eq 0 ]
    grep -q '^issue create ' "${log}"
  done
}

@test "empty malformed or failed later pages never authorize issue creation" {
  make_state draft
  cp "${state_file}" "${BATS_TEST_TMPDIR}/before"
  for payload in '' '{}' $'[]\n{}' $'[]\n[' late-failure; do
    export PAGE_PAYLOAD="${payload}"
    : > "${log}"
    stub_bin gh <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "${GH_LOG}"
case "$*" in
  "api --hostname github.com --paginate repos/o/r/issues?state=all&per_page=100")
    if [ "${PAGE_PAYLOAD}" = late-failure ]; then
      printf '%s\n' '[{"number":42,"html_url":"https://github.com/o/r/issues/42","body":"review-loop-followup pr#7 comment#1001"}]'
      exit 1
    fi
    printf '%s' "${PAGE_PAYLOAD}" ;;
  *) exit 9 ;;
esac
EOF
    run "${SCRIPT}" o r 7 "${state_file}" 1001
    [ "${status}" -eq 2 ]
    [ "${output}" = 'FOLLOWUP_ERROR code=search comment=1001' ]
    cmp "${BATS_TEST_TMPDIR}/before" "${state_file}"
    refute grep -q '^issue create ' "${log}"
  done
}

@test "reuse invokes the recorder, skips search and create, and idempotent resumes add provenance" {
  make_state reuse
  stub_gh
  run "${SCRIPT}" o r 7 "${state_file}" 1001
  [ "${status}" -eq 0 ]
  run "${SCRIPT}" o r 7 "${state_file}" 1001
  [ "${status}" -eq 0 ]
  [ "${output}" = "FOLLOWUP_READY comment=1001" ]
  refute grep -q '^api .*--paginate ' "${log}"
  refute grep -q '^issue create ' "${log}"
}

@test "followup failure after new create, recovery, or reuse is an exact hard stop with byte preservation" {
  for route in create recovery reuse; do
    expected_code=record
    case "${route}" in
      create) make_state draft; stub_gh '[]' 'https://github.com/o/other/issues/42' ;;
      recovery)
        expected_code=search
        make_state draft
        stub_gh '[{"number":42,"url":"https://github.com/o/other/issues/42","body":"review-loop-followup pr#7 comment#1001\n"}]'
        ;;
      reuse)
        make_state reuse
        stub_bin gh <<'EOF'
#!/usr/bin/env bash
case "$*" in
  "api --hostname github.com repos/o/r/issues/42") exit 1 ;;
  *) exit 9 ;;
esac
EOF
        ;;
    esac
    before="${BATS_TEST_TMPDIR}/${route}.before"
    cp "${state_file}" "${before}"
    run "${SCRIPT}" o r 7 "${state_file}" 1001
    [ "${status}" -eq 2 ] || { echo "${route}: ${output}"; false; }
    [ "${output}" = "FOLLOWUP_ERROR code=${expected_code} comment=1001" ] || { echo "${route}: ${output}"; false; }
    cmp "${before}" "${state_file}"
  done
}

@test "search and create failures use closed tokens and preserve state" {
  make_state draft
  before="${BATS_TEST_TMPDIR}/before"
  cp "${state_file}" "${before}"
  stub_bin gh <<'EOF'
#!/usr/bin/env bash
exit 1
EOF
  run "${SCRIPT}" o r 7 "${state_file}" 1001
  [ "${status}" -eq 2 ]
  [ "${output}" = "FOLLOWUP_ERROR code=search comment=1001" ]
  cmp "${before}" "${state_file}"

  stub_bin gh <<'EOF'
#!/usr/bin/env bash
case "$*" in
  "api --hostname github.com --paginate repos/o/r/issues?state=all&per_page=100") echo '[]' ;;
  issue\ create*) exit 1 ;;
  *) exit 9 ;;
esac
EOF
  run "${SCRIPT}" o r 7 "${state_file}" 1001
  [ "${status}" -eq 2 ]
  [ "${output}" = "FOLLOWUP_ERROR code=create comment=1001" ]
  cmp "${before}" "${state_file}"
}

@test "usage, state, and row failures are exact and never leak state or URLs" {
  make_state draft
  run "${SCRIPT}" o r 7 "${state_file}"
  [ "${status}" -eq 2 ]
  [ "${output}" = "FOLLOWUP_ERROR code=usage comment=invalid" ]

  run "${SCRIPT}" o r 7 "${state_file}" ci-check-1
  [ "${status}" -eq 2 ]
  [ "${output}" = "FOLLOWUP_ERROR code=row comment=invalid" ]

  run "${SCRIPT}" o r 7 "${state_file}" 9999
  [ "${status}" -eq 2 ]
  [ "${output}" = "FOLLOWUP_ERROR code=row comment=9999" ]

  printf '{} {}' > "${state_file}"
  run "${SCRIPT}" o r 7 "${state_file}" 1001
  [ "${status}" -eq 2 ]
  [ "${output}" = "FOLLOWUP_ERROR code=state comment=1001" ]
}

@test "malformed invocation owner and repo segments are usage errors before state or GitHub" {
  make_state reuse
  fields=(owner owner owner repo repo repo)
  values=('%evil' 'bad\name' 'o/evil' '%evil' '..' 'r/evil')
  for ((i=0; i<${#fields[@]}; i++)); do
    owner=o
    repo=r
    if [ "${fields[i]}" = owner ]; then owner="${values[i]}"; else repo="${values[i]}"; fi
    : > "${log}"
    run "${SCRIPT}" "${owner}" "${repo}" 7 "${state_file}" 1001
    [ "${status}" -eq 2 ]
    [ "${output}" = "FOLLOWUP_ERROR code=usage comment=1001" ]
    [ ! -s "${log}" ]
  done
}

@test "malformed state owner and repo segments are state errors before GitHub" {
  fields=(owner owner repo repo)
  values=('%evil' 'o/evil' 'bad\name' '..')
  for ((i=0; i<${#fields[@]}; i++)); do
    make_state reuse
    jq --arg field "${fields[i]}" --arg value "${values[i]}" '.[$field]=$value' \
      "${state_file}" > "${state_file}.t" && mv "${state_file}.t" "${state_file}"
    : > "${log}"
    run "${SCRIPT}" o r 7 "${state_file}" 1001
    [ "${status}" -eq 2 ]
    [ "${output}" = "FOLLOWUP_ERROR code=state comment=1001" ]
    [ ! -s "${log}" ]
  done
}

@test "the wrapper is executable and resolves siblings from an arbitrary CWD" {
  make_state reuse
  stub_gh
  [ -x "${SCRIPT}" ]
  run bash -c 'cd / && exec "$1" o r 7 "$2" 1001' _ "${SCRIPT}" "${state_file}"
  [ "${status}" -eq 0 ]
  [ "${output}" = "FOLLOWUP_READY comment=1001" ]
}

@test "a CJK issue_draft is refused before gh issue create" {
  for field in title body; do
    make_state draft
    jq --arg f "${field}" '.ledger[0].issue_draft[$f] = "請修正"' "${state_file}" > "${state_file}.new" \
      && mv "${state_file}.new" "${state_file}"
    : > "${log}"
    stub_gh '[]'
    run "${SCRIPT}" o r 7 "${state_file}" 1001
    [ "${status}" -eq 2 ] || { echo "${field}: ${output}"; false; }
    [ "${output}" = "FOLLOWUP_ERROR code=row comment=1001" ]
    refute grep -q 'issue create' "${log}"
    [ "$(jq -r '.ledger[0].issue_url // "none"' "${state_file}")" = none ]
  done
}
