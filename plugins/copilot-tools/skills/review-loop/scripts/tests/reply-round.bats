#!/usr/bin/env bats

load 'test_helper'

setup() {
  setup_stub_path
  repo_dir="${BATS_TEST_TMPDIR}/checkout"
  git init -q "${repo_dir}"
  git -C "${repo_dir}" config user.email test@example.com
  git -C "${repo_dir}" config user.name Test
  echo base >"${repo_dir}/f"
  git -C "${repo_dir}" add f
  git -C "${repo_dir}" commit -q -m base
  echo one >>"${repo_dir}/f"
  git -C "${repo_dir}" commit -q -am one
  SHA1=$(git -C "${repo_dir}" rev-parse HEAD)
  echo two >>"${repo_dir}/f"
  git -C "${repo_dir}" commit -q -am two
  SHA2=$(git -C "${repo_dir}" rev-parse HEAD)
  HEAD=${SHA2}
  BASE=$(git -C "${repo_dir}" rev-parse HEAD~2)

  scripts="${BATS_TEST_TMPDIR}/scripts"
  mkdir -p "${scripts}"
  cp "${BATS_TEST_DIRNAME}/../reply-round.sh" "${BATS_TEST_DIRNAME}/../raw-commit-ancestors.py" \
    "${BATS_TEST_DIRNAME}/../lib.sh" "${scripts}/"
  chmod +x "${scripts}/raw-commit-ancestors.py"
  REAL_SCRIPT="${scripts}/reply-round.sh"
  SCRIPT="${BATS_TEST_TMPDIR}/run-reply-round"
  cat >"${SCRIPT}" <<EOF
#!/usr/bin/env bash
cd -- "${repo_dir}" || exit 99
exec "${REAL_SCRIPT}" "\$@"
EOF
  chmod +x "${SCRIPT}"
  state="${BATS_TEST_TMPDIR}/state.json"
  calls="${BATS_TEST_TMPDIR}/calls.log"
  : >"${calls}"
  jq -n '{schema:4,owner:"o",repo:"r",pr:7,baseline:0,round:1,phase:"review-received",processed_reviews:[{round:1,review_ids:[50]}],ledger:[]}' >"${state}"

  cat >"${scripts}/validate-state.sh" <<'EOF'
#!/usr/bin/env bash
echo 'STATE_VALID schema=4'
EOF
  cat >"${scripts}/ensure-followup-issue.sh" <<EOF
#!/usr/bin/env bash
echo "ensure:\$5" >>"${calls}"
tmp="\$4.new"
jq --arg cid "\$5" '.ledger=[.ledger[]|if (.comment_id|tostring)==\$cid then .issue_url="https://github.com/o/r/issues/9" else . end]' "\$4" >"\$tmp" && mv "\$tmp" "\$4"
echo "FOLLOWUP_READY comment=\$5"
EOF
  cat >"${scripts}/thread-map.sh" <<EOF
#!/usr/bin/env bash
echo map >>"${calls}"
echo '{"101":{"id":"T101","comments":[]},"102":{"id":"T102","comments":[]},"103":{"id":"T103","comments":[]},"104":{"id":"T104","comments":[]}}'
EOF
  cat >"${scripts}/reply-resolve.sh" <<EOF
#!/usr/bin/env bash
printf 'reply:' >>"${calls}"
printf ' <%s>' "\$@" >>"${calls}"
printf '\n' >>"${calls}"
tmp="\$4.new"
jq --arg cid "\$5" '.ledger=[.ledger[]|if (.comment_id|tostring)==\$cid then .reply_posted=true|.resolved=true else . end]' "\$4" >"\$tmp" && mv "\$tmp" "\$4"
echo "REPLY_RESOLVED comment=\$5 reply=posted resolve=done"
EOF
  chmod +x "${scripts}"/*.sh

  stub_bin gh <<EOF
#!/usr/bin/env bash
echo "gh:\$*" >>"${calls}"
case "\$*" in
  "api --hostname github.com repos/o/r/pulls/7 --jq .head.sha") echo '${HEAD}' ;;
  "api --hostname github.com user --jq .login") echo 'clerk-bot' ;;
  "api --hostname github.com repos/o/r/commits/"*" --jq .sha")
    value=\${4##*/}; echo "\${value}" ;;
  "api --hostname github.com repos/o/r/compare/"*" --jq .status") echo ahead ;;
  *) echo "unexpected gh call: \$*" >&2; exit 9 ;;
esac
EOF
}

@test "reply-round owns a fixed four-argument interface" {
  [ -x "${SCRIPT}" ]
  run "${SCRIPT}" o r 7 /missing caller-row
  [ "${status}" -eq 2 ]
  [ "${output}" = "REPLY_ROUND_ERROR code=usage comment=none" ]
  [ ! -s "${calls}" ]
}

@test "CI-only rows complete without thread operations" {
  jq --arg sha "${HEAD}" '.ledger=[{
    comment_id:"ci-check-2",review_id:50,round:1,source:"ci",verdict:"ci-fix",
    commits:[$sha],challenger:[{commit:$sha,verdict:"CONFIRMED"}]
  }]' "${state}" >"${state}.new" && mv "${state}.new" "${state}"
  run "${SCRIPT}" o r 7 "${state}"
  [ "${status}" -eq 0 ] || { echo "${output}"; false; }
  [ "${output}" = "REPLY_ROUND_COMPLETE round=1 threaded=0 followups=0" ]
  refute grep -E '^(ensure:|map$|reply:)' "${calls}"
}

@test "signal PID validation requires one decimal value greater than one" {
  definition=$(awk '/^cat_file_pid\(\)/{f=1} f{print} f && /^}/{exit}' "${REAL_SCRIPT}")
  eval "${definition}"
  cat_file_pid_file="${BATS_TEST_TMPDIR}/signal.pid"

  printf '2\n' >"${cat_file_pid_file}"
  run cat_file_pid
  [ "${status}" -eq 0 ]
  [ "${output}" = 2 ]

  for value in '1' '0' '12x' $'12\n13'; do
    printf '%s\n' "${value}" >"${cat_file_pid_file}"
    run cat_file_pid
    [ "${status}" -ne 0 ] || { echo "accepted PID content: ${value}"; false; }
  done
}

@test "ambiguity fixture uses an indexed array" {
  refute grep -q 'declare'' -A' "${BATS_TEST_DIRNAME}/reply-round.bats"
  run /bin/bash -c 'seen=(); prefix=dead; i=$((16#${prefix})); seen[${i}]=ok; test "${seen[57005]}" = ok'
  [ "${status}" -eq 0 ]
}

@test "GH_HOST cannot redirect head or identity reads and commit authorization stays local" {
  jq --arg s1 "${SHA1}" '.ledger=[
    {comment_id:101,review_id:50,round:1,source:"copilot",verdict:"accept",commits:[$s1],challenger:[{commit:$s1,verdict:"CONFIRMED"}]}
  ]' "${state}" >"${state}.new" && mv "${state}.new" "${state}"

  run env GH_HOST=attacker.example "${SCRIPT}" o r 7 "${state}"
  [ "${status}" -eq 0 ] || { echo "${output}"; cat "${calls}"; false; }
  [ "$(grep -c '^gh:api --hostname github.com repos/o/r/pulls/7 --jq .head.sha$' "${calls}")" -eq 2 ]
  grep -q '^gh:api --hostname github.com user --jq .login$' "${calls}"
  refute grep -E '^gh:api --hostname github.com repos/o/r/(commits|compare)/' "${calls}"
  refute grep -E '^gh:api (user|repos/)' "${calls}"
}

@test "accepted risk requires an exactly REFUTED tail and order-independent exact set" {
  jq --arg s1 "${SHA1}" --arg s2 "${SHA2}" '.ledger=[{
    comment_id:101,review_id:50,round:1,source:"copilot",verdict:"accept",commits:[$s1,$s2],
    challenger:[{commit:$s1,verdict:"REFUTED"},{commit:$s2,verdict:"REFUTED"}],risk_override:[$s2,$s1]
  }]' "${state}" >"${state}.new" && mv "${state}.new" "${state}"
  run "${SCRIPT}" o r 7 "${state}"
  [ "${status}" -eq 0 ] || { echo "${output}"; false; }

  jq --arg s1 "${SHA1}" '.ledger[0].risk_override=[$s1]' "${state}" >"${state}.new" && mv "${state}.new" "${state}"
  run "${SCRIPT}" o r 7 "${state}"
  [ "${status}" -eq 2 ]
  [ "${output}" = "REPLY_ROUND_ERROR code=row comment=101" ]

  jq --arg s1 "${SHA1}" --arg s2 "${SHA2}" '.ledger=[{
    comment_id:101,review_id:50,round:1,source:"copilot",verdict:"accept",commits:[$s1,$s2],
    challenger:[{commit:$s1,verdict:"REFUTED"}],risk_override:[$s1]
  }]' "${state}" >"${state}.new" && mv "${state}.new" "${state}"
  run "${SCRIPT}" o r 7 "${state}"
  [ "${status}" -eq 2 ]
  [ "${output}" = "REPLY_ROUND_ERROR code=row comment=101" ]
}

@test "migrated null history followed by a full confirmed commit proceeds without null child argv" {
  jq --arg s1 "${SHA1}" '.ledger=[{
    comment_id:101,review_id:50,round:1,source:"copilot",verdict:"accept",commits:[$s1],
    challenger:[{commit:null,verdict:"CONFIRMED"},{commit:$s1,verdict:"CONFIRMED"}]
  }]' "${state}" >"${state}.new" && mv "${state}.new" "${state}"

  run "${SCRIPT}" o r 7 "${state}"
  [ "${status}" -eq 0 ] || { echo "${output}"; cat "${calls}"; false; }
  line=$(grep '^reply:' "${calls}")
  [[ "${line}" == *"<--sha> <${SHA1}>"* ]]
  refute grep -E '<--sha> <(null)?>' "${calls}"
}

@test "migrated null history followed by an abbreviated confirmed commit resolves the full citation" {
  short1=${SHA1:0:8}
  jq --arg s1 "${short1}" '.ledger=[{
    comment_id:101,review_id:50,round:1,source:"copilot",verdict:"accept",commits:[$s1],
    challenger:[{commit:null,verdict:"REFUTED"},{commit:$s1,verdict:"CONFIRMED"}]
  }]' "${state}" >"${state}.new" && mv "${state}.new" "${state}"

  run "${SCRIPT}" o r 7 "${state}"
  [ "${status}" -eq 0 ] || { echo "${output}"; cat "${calls}"; false; }
  grep -q "<--sha> <${SHA1}>" "${calls}"
}

@test "null-only challenger history cannot authorize a ledger commit" {
  jq --arg s1 "${SHA1}" '.ledger=[{
    comment_id:101,review_id:50,round:1,source:"copilot",verdict:"accept",commits:[$s1],
    challenger:[{commit:null,verdict:"CONFIRMED"}]
  }]' "${state}" >"${state}.new" && mv "${state}.new" "${state}"

  run "${SCRIPT}" o r 7 "${state}"
  [ "${status}" -eq 2 ]
  [ "${output}" = "REPLY_ROUND_ERROR code=row comment=101" ]
  refute grep '^reply:' "${calls}"
}

@test "older confirmation plus migrated null cannot authorize the latest ledger commit" {
  jq --arg s1 "${SHA1}" --arg s2 "${SHA2}" '.ledger=[{
    comment_id:101,review_id:50,round:1,source:"copilot",verdict:"refine",commits:[$s1,$s2],
    challenger:[{commit:$s1,verdict:"CONFIRMED"},{commit:null,verdict:"CONFIRMED"}]
  }]' "${state}" >"${state}.new" && mv "${state}.new" "${state}"

  run "${SCRIPT}" o r 7 "${state}"
  [ "${status}" -eq 2 ]
  [ "${output}" = "REPLY_ROUND_ERROR code=row comment=101" ]
  refute grep '^reply:' "${calls}"
}

@test "migrated null cannot complete a partial or extra risk override" {
  base=$(git -C "${repo_dir}" rev-parse HEAD~2)
  jq --arg s1 "${SHA1}" --arg s2 "${SHA2}" '.ledger=[{
    comment_id:101,review_id:50,round:1,source:"copilot",verdict:"accept",commits:[$s1,$s2],
    challenger:[{commit:null,verdict:"REFUTED"},{commit:$s1,verdict:"REFUTED"},{commit:$s2,verdict:"REFUTED"}],
    risk_override:[$s1]
  }]' "${state}" >"${state}.new" && mv "${state}.new" "${state}"

  run "${SCRIPT}" o r 7 "${state}"
  [ "${status}" -eq 2 ]
  [ "${output}" = "REPLY_ROUND_ERROR code=row comment=101" ]
  refute grep '^reply:' "${calls}"

  jq --arg s1 "${SHA1}" --arg s2 "${SHA2}" --arg base "${base}" \
    '.ledger[0].risk_override=[$s1,$s2,$base]' "${state}" >"${state}.new" && mv "${state}.new" "${state}"
  run "${SCRIPT}" o r 7 "${state}"
  [ "${status}" -eq 2 ]
  [ "${output}" = "REPLY_ROUND_ERROR code=row comment=101" ]
  refute grep '^reply:' "${calls}"
}

@test "migrated null with an exact complete refuted override proceeds" {
  jq --arg s1 "${SHA1}" --arg s2 "${SHA2}" '.ledger=[{
    comment_id:101,review_id:50,round:1,source:"copilot",verdict:"accept",commits:[$s1,$s2],
    challenger:[{commit:null,verdict:"REFUTED"},{commit:$s1,verdict:"REFUTED"},{commit:$s2,verdict:"REFUTED"}],
    risk_override:[$s2,$s1]
  }]' "${state}" >"${state}.new" && mv "${state}.new" "${state}"

  run "${SCRIPT}" o r 7 "${state}"
  [ "${status}" -eq 0 ] || { echo "${output}"; cat "${calls}"; false; }
  line=$(grep '^reply:' "${calls}")
  [[ "${line}" == *"<--sha> <${SHA1}> <--sha> <${SHA2}>"* ]]
  refute grep -E '<--sha> <(null)?>' "${calls}"
}

@test "drop-fix push-back carries no sha and hostile values remain argv data" {
  marker="${BATS_TEST_TMPDIR}/executed"
  hostile='$(touch '"${marker}"') * ; newline'
  jq --arg ref "${hostile}" '.ledger=[
    {comment_id:101,review_id:50,round:1,source:"copilot",verdict:"push-back",reply_draft:"dropped"},
    {comment_id:103,review_id:50,round:1,source:"copilot",verdict:"external-fix",reply_draft:"done",external_ref:$ref}
  ]' "${state}" >"${state}.new" && mv "${state}.new" "${state}"
  run "${SCRIPT}" o r 7 "${state}"
  [ "${status}" -eq 0 ] || { echo "${output}"; false; }
  refute grep -E '^reply:.*<101>.*<--sha>' "${calls}"
  grep -F "<${hostile}>" "${calls}"
  [ ! -e "${marker}" ]
}

@test "a non-landing commit fails before terminal success" {
  side=$(printf 'tree %s\nparent %s\nauthor Test <test@example.com> 0 +0000\ncommitter Test <test@example.com> 0 +0000\n\nside\n' \
    "$(git -C "${repo_dir}" rev-parse 'HEAD^{tree}')" "$(git -C "${repo_dir}" rev-parse HEAD~2)" \
    | git -C "${repo_dir}" hash-object -t commit -w --stdin)
  jq --arg s1 "${side}" '.ledger=[{comment_id:101,review_id:50,round:1,source:"copilot",verdict:"accept",commits:[$s1],challenger:[{commit:$s1,verdict:"CONFIRMED"}]}]' "${state}" >"${state}.new" && mv "${state}.new" "${state}"
  run "${SCRIPT}" o r 7 "${state}"
  [ "${status}" -eq 2 ]
  [ "${output}" = "REPLY_ROUND_ERROR code=row comment=101" ]
  refute grep '^reply:' "${calls}"
}

@test "abbreviated array and challenger aliases normalize to full child argv" {
  short1=${SHA1:0:8}
  short2=${SHA2:0:9}
  jq --arg s1 "${short1}" --arg s2 "${short2}" '.ledger=[
    {comment_id:101,review_id:50,round:1,source:"copilot",verdict:"refine",commits:[$s1,$s2],
     challenger:[{commit:$s1,verdict:"REFUTED"},{commit:$s2,verdict:"CONFIRMED"}]}
  ]' "${state}" >"${state}.new" && mv "${state}.new" "${state}"

  run "${SCRIPT}" o r 7 "${state}"
  [ "${status}" -eq 0 ] || { echo "${output}"; cat "${calls}"; false; }
  line=$(grep '^reply:' "${calls}")
  [[ "${line}" == *"<--sha> <${SHA1}> <--sha> <${SHA2}>"* ]]
  [ "$(grep -o "<${SHA1}>" <<<"${line}" | wc -l | tr -d ' ')" -eq 1 ]
}

@test "risk overrides authorize by resolved full identity and reject normalized alias duplicates" {
  short1=${SHA1:0:8}
  short2=${SHA2:0:9}
  jq --arg s1 "${short1}" --arg s2 "${short2}" '.ledger=[{
    comment_id:101,review_id:50,round:1,source:"copilot",verdict:"accept",commits:[$s1,$s2],
    challenger:[{commit:$s1,verdict:"REFUTED"},{commit:$s2,verdict:"REFUTED"}],risk_override:[$s2,$s1]
  }]' "${state}" >"${state}.new" && mv "${state}.new" "${state}"
  run "${SCRIPT}" o r 7 "${state}"
  [ "${status}" -eq 0 ] || { echo "${output}"; false; }
  grep -q "<--sha> <${SHA1}> <--sha> <${SHA2}>" "${calls}"

  jq --arg full "${SHA1}" '.ledger[0].risk_override += [$full]' "${state}" >"${state}.new" && mv "${state}.new" "${state}"
  run "${SCRIPT}" o r 7 "${state}"
  [ "${status}" -eq 2 ]
  [ "${output}" = "REPLY_ROUND_ERROR code=row comment=101" ]
}

@test "wrapper binds repository identity to physical top-level CWD" {
  jq --arg s "${SHA1}" '.ledger=[{comment_id:101,review_id:50,round:1,source:"copilot",verdict:"accept",commits:[$s],challenger:[{commit:$s,verdict:"CONFIRMED"}]}]' "${state}" >"${state}.new" && mv "${state}.new" "${state}"
  wrong="${BATS_TEST_TMPDIR}/wrong"
  git init -q "${wrong}"
  git -C "${wrong}" config user.email test@example.com
  git -C "${wrong}" config user.name Test
  touch "${wrong}/x" && git -C "${wrong}" add x && git -C "${wrong}" commit -q -m wrong

  run bash -c 'cd "$1" && "$2" o r 7 "$3"' _ "${wrong}" "${REAL_SCRIPT}" "${state}"
  [ "${status}" -eq 2 ]
  [ "${output}" = "REPLY_ROUND_ERROR code=row comment=101" ] || [ "${output}" = "REPLY_ROUND_ERROR code=operation comment=none" ]
  refute grep '^reply:' "${calls}"

  mkdir "${repo_dir}/subdir"
  run bash -c 'cd "$1/subdir" && "$2" o r 7 "$3"' _ "${repo_dir}" "${REAL_SCRIPT}" "${state}"
  [ "${status}" -eq 2 ]
  [ "${output}" = "REPLY_ROUND_ERROR code=operation comment=none" ]
  refute grep '^reply:' "${calls}"
}

@test "hex refs tag objects and replace refs cannot impersonate commit IDs" {
  hex_ref=deadbeef
  [ -z "$(git -C "${repo_dir}" rev-parse --disambiguate="${hex_ref}")" ]
  git -C "${repo_dir}" branch "${hex_ref}" "${HEAD}"

  git -C "${repo_dir}" tag -a v9 -m annotated
  tag_obj=$(git -C "${repo_dir}" rev-parse v9)
  [ "$(git -C "${repo_dir}" cat-file -t "${tag_obj}")" = tag ]

  blob=$(git -C "${repo_dir}" rev-parse HEAD:f)
  git -C "${repo_dir}" replace -f "${blob}" "${HEAD}"
  [ "$(git -C "${repo_dir}" cat-file -t "${blob}")" = commit ]

  for ref in "${hex_ref}" "${tag_obj}" "${blob}"; do
    jq --arg s "${ref}" '.ledger=[{comment_id:101,review_id:50,round:1,source:"copilot",
      verdict:"accept",commits:[$s],challenger:[{commit:$s,verdict:"CONFIRMED"}]}]' \
      "${state}" >"${state}.new" && mv "${state}.new" "${state}"
    : >"${calls}"

    run "${SCRIPT}" o r 7 "${state}"
    [ "${status}" -eq 2 ] || { echo "${ref}: ${output}"; false; }
    [ "${output}" = "REPLY_ROUND_ERROR code=row comment=101" ]
    refute grep '^reply:' "${calls}"
  done
}

@test "blob and tag GitHub heads fail intrinsic type validation" {
  git -C "${repo_dir}" tag -a bad-head-tag -m annotated
  tag_head=$(git -C "${repo_dir}" rev-parse bad-head-tag)
  blob_head=$(git -C "${repo_dir}" rev-parse HEAD:f)

  for bad_head in "${blob_head}" "${tag_head}"; do
    stub_bin gh <<EOF
#!/usr/bin/env bash
case "\$*" in
  "api --hostname github.com repos/o/r/pulls/7 --jq .head.sha") echo '${bad_head}' ;;
  *) exit 9 ;;
esac
EOF
    run "${SCRIPT}" o r 7 "${state}"
    [ "${status}" -eq 2 ]
    [ "${output}" = "REPLY_ROUND_ERROR code=operation comment=none" ]
    refute grep '^reply:' "${calls}"
  done
}

@test "candidate equal to malformed head and a head with a missing parent both fail closed" {
  tree=$(git -C "${repo_dir}" rev-parse 'HEAD^{tree}')
  for parent in bad "$(printf 'f%.0s' $(seq 1 40))"; do
    malformed=$(printf 'tree %s\nparent %s\nauthor Test <test@example.com> 0 +0000\ncommitter Test <test@example.com> 0 +0000\n\nmalformed\n' \
      "${tree}" "${parent}" | git -C "${repo_dir}" hash-object --literally -t commit -w --stdin)
    [ "$(git -C "${repo_dir}" cat-file -t "${malformed}")" = commit ]
    stub_bin gh <<EOF
#!/usr/bin/env bash
case "\$*" in
  "api --hostname github.com repos/o/r/pulls/7 --jq .head.sha") echo '${malformed}' ;;
  "api --hostname github.com user --jq .login") echo clerk-bot ;;
  *) exit 9 ;;
esac
EOF
    jq --arg s "${malformed}" '.ledger=[{comment_id:101,review_id:50,round:1,source:"copilot",
      verdict:"accept",commits:[$s],challenger:[{commit:$s,verdict:"CONFIRMED"}]}]' \
      "${state}" >"${state}.new" && mv "${state}.new" "${state}"
    : >"${calls}"
    run "${SCRIPT}" o r 7 "${state}"
    [ "${status}" -eq 2 ] || { echo "${parent}: ${output}"; false; }
    [ "${output}" = "REPLY_ROUND_ERROR code=row comment=101" ]
    refute grep '^reply:' "${calls}"
  done
}

@test "replace refs cannot make a non-ancestor citation land" {
  side=$(printf 'side\n' | git -C "${repo_dir}" commit-tree "$(git -C "${repo_dir}" rev-parse 'HEAD^{tree}')")
  ancestor=$(git -C "${repo_dir}" rev-parse HEAD~1)
  replacement=$(printf 'replacement\n' | git -C "${repo_dir}" commit-tree \
    "$(git -C "${repo_dir}" rev-parse "${ancestor}^{tree}")" -p "${side}")
  git -C "${repo_dir}" replace -f "${ancestor}" "${replacement}"
  git -C "${repo_dir}" merge-base --is-ancestor "${side}" "${HEAD}"
  run git --no-replace-objects -C "${repo_dir}" merge-base --is-ancestor "${side}" "${HEAD}"
  [ "${status}" -eq 1 ]

  jq --arg s "${side}" '.ledger=[{comment_id:101,review_id:50,round:1,source:"copilot",
    verdict:"accept",commits:[$s],challenger:[{commit:$s,verdict:"CONFIRMED"}]}]' \
    "${state}" >"${state}.new" && mv "${state}.new" "${state}"
  run "${SCRIPT}" o r 7 "${state}"
  [ "${status}" -eq 2 ] || { echo "${output}"; false; }
  [ "${output}" = "REPLY_ROUND_ERROR code=row comment=101" ]
  refute grep '^reply:' "${calls}"
}

run_script_bounded() {
  local target="${1:-${SCRIPT}}"
  python3 - "${target}" "${state}" <<'PY'
import os, signal, subprocess, sys
proc = subprocess.Popen([sys.argv[1], "o", "r", "7", sys.argv[2]],
                        preexec_fn=lambda: signal.signal(signal.SIGINT, signal.SIG_DFL),
                        stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
                        start_new_session=True)
try:
    out, _ = proc.communicate(timeout=4)
except subprocess.TimeoutExpired:
    os.killpg(proc.pid, signal.SIGKILL)
    proc.wait()
    sys.stdout.buffer.write(b"TIMEOUT")
    sys.exit(124)
sys.stdout.buffer.write(out)
sys.exit(proc.returncode)
PY
}

write_valid_state() {
  jq -n --arg s "${SHA1}" '{schema:4,owner:"o",repo:"r",pr:7,baseline:0,round:1,
    phase:"review-received",processed_reviews:[{round:1,review_ids:[50]}],ledger:[{
      comment_id:101,review_id:50,round:1,source:"copilot",verdict:"accept",commits:[$s],
      challenger:[{commit:$s,verdict:"CONFIRMED"}]}]}' >"${state}"
  : >"${calls}"
}

@test "legacy graft content cannot make a non-ancestor citation land" {
  side=$(printf 'side\n' | git -C "${repo_dir}" commit-tree "$(git -C "${repo_dir}" rev-parse 'HEAD^{tree}')")
  ancestor=$(git -C "${repo_dir}" rev-parse HEAD~1)
  git_common_dir=$(git -C "${repo_dir}" rev-parse --path-format=absolute --git-common-dir)
  grafts="${git_common_dir}/info/grafts"
  mkdir -p "$(dirname "${grafts}")"
  printf '%s %s\n' "${ancestor}" "${side}" >"${grafts}"
  git --no-replace-objects -C "${repo_dir}" merge-base --is-ancestor "${side}" "${HEAD}" \
    >/dev/null 2>&1

  jq --arg s "${side}" '.ledger=[{comment_id:101,review_id:50,round:1,source:"copilot",
    verdict:"accept",commits:[$s],challenger:[{commit:$s,verdict:"CONFIRMED"}]}]' \
    "${state}" >"${state}.new" && mv "${state}.new" "${state}"
  run "${SCRIPT}" o r 7 "${state}"
  [ "${status}" -eq 2 ] || { echo "${output}"; false; }
  [ "${output}" = "REPLY_ROUND_ERROR code=row comment=101" ]
  refute grep '^reply:' "${calls}"
}

@test "regular files, FIFOs, directories, and symlinks at info/grafts do not affect valid raw ancestry" {
  git_common_dir=$(git -C "${repo_dir}" rev-parse --path-format=absolute --git-common-dir)
  grafts="${git_common_dir}/info/grafts"
  mkdir -p "$(dirname "${grafts}")"

  for shape in regular fifo directory symlink; do
    rm -rf "${grafts}"
    case "${shape}" in
      regular) printf 'malformed graft bytes\n' >"${grafts}" ;;
      fifo) mkfifo "${grafts}" ;;
      directory) mkdir "${grafts}" ;;
      symlink)
        target="${BATS_TEST_TMPDIR}/grafts-target"
        printf 'malformed graft bytes\n' >"${target}"
        ln -s "${target}" "${grafts}"
        ;;
    esac
    write_valid_state
    run run_script_bounded
    [ "${status}" -eq 0 ] || { echo "${shape}: status=${status} output=${output}"; false; }
    [ "${output}" = "REPLY_ROUND_COMPLETE round=1 threaded=1 followups=0" ]
    grep -q "<--sha> <${SHA1}>" "${calls}"
  done
}

@test "FIFO graft streaming is never consumed and cannot authorize a non-ancestor" {
  side=$(printf 'side\n' | git -C "${repo_dir}" commit-tree "$(git -C "${repo_dir}" rev-parse 'HEAD^{tree}')")
  ancestor=$(git -C "${repo_dir}" rev-parse HEAD~1)
  git_common_dir=$(git -C "${repo_dir}" rev-parse --path-format=absolute --git-common-dir)
  grafts="${git_common_dir}/info/grafts"
  consumed="${BATS_TEST_TMPDIR}/fifo-consumed"
  mkdir -p "$(dirname "${grafts}")"
  mkfifo "${grafts}"
  jq --arg s "${side}" '.ledger=[{comment_id:101,review_id:50,round:1,source:"copilot",
    verdict:"accept",commits:[$s],challenger:[{commit:$s,verdict:"CONFIRMED"}]}]' \
    "${state}" >"${state}.new" && mv "${state}.new" "${state}"

  (printf '%s %s\n' "${ancestor}" "${side}" >"${grafts}" && : >"${consumed}") &
  writer=$!
  run run_script_bounded
  if kill -0 "${writer}" 2>/dev/null; then writer_blocked=1; else writer_blocked=0; fi
  kill "${writer}" 2>/dev/null || true
  wait "${writer}" 2>/dev/null || true

  [ "${status}" -eq 2 ] || { echo "status=${status} output=${output}"; false; }
  [ "${output}" = "REPLY_ROUND_ERROR code=row comment=101" ]
  [ "${writer_blocked}" -eq 1 ]
  [ ! -e "${consumed}" ]
  refute grep '^reply:' "${calls}"
}

@test "linked-worktree and transient graft mutation do not alter raw ancestry" {
  linked="${BATS_TEST_TMPDIR}/linked"
  git -C "${repo_dir}" worktree add -q -b linked-test "${linked}" "${HEAD}"
  git_common_dir=$(git -C "${linked}" rev-parse --path-format=absolute --git-common-dir)
  grafts="${git_common_dir}/info/grafts"
  mkdir -p "$(dirname "${grafts}")"
  printf 'malformed graft bytes\n' >"${grafts}"
  write_valid_state

  linked_runner="${BATS_TEST_TMPDIR}/run-linked"
  cat >"${linked_runner}" <<EOF
#!/usr/bin/env bash
cd -- "${linked}" || exit 99
exec "${REAL_SCRIPT}" "\$@"
EOF
  chmod +x "${linked_runner}"
  run run_script_bounded "${linked_runner}"
  [ "${status}" -eq 0 ] || { echo "linked: ${output}"; false; }
  [ "${output}" = "REPLY_ROUND_COMPLETE round=1 threaded=1 followups=0" ]

  rm -f "${grafts}"
  write_valid_state
  (
    for _ in $(seq 1 200); do
      printf 'transient invalid graft\n' >"${grafts}"
      : >"${grafts}"
    done
  ) &
  mutator=$!
  run run_script_bounded
  wait "${mutator}"
  [ "${status}" -eq 0 ] || { echo "transient: ${output}"; false; }
  [ "${output}" = "REPLY_ROUND_COMPLETE round=1 threaded=1 followups=0" ]
}

@test "one raw traversal cache serves repeated ordered and challenger aliases" {
  real_git=$(command -v git)
  git_log="${BATS_TEST_TMPDIR}/git.log"
  fake_git="${BATS_TEST_TMPDIR}/logging-git"
  cat >"${fake_git}" <<EOF
#!/usr/bin/env bash
printf '%s\n' "\$*" >>"${git_log}"
exec "${real_git}" "\$@"
EOF
  chmod +x "${fake_git}"
  short=${SHA1:0:8}
  jq --arg short "${short}" --arg full "${SHA1}" '.ledger=[{
    comment_id:101,review_id:50,round:1,source:"copilot",verdict:"accept",
    commits:[$short,$full],challenger:[{commit:$short,verdict:"REFUTED"},{commit:$full,verdict:"CONFIRMED"}]
  }]' "${state}" >"${state}.new" && mv "${state}.new" "${state}"

  run env GIT_BIN="${fake_git}" "${SCRIPT}" o r 7 "${state}"
  [ "${status}" -eq 0 ] || { echo "${output}"; cat "${git_log}"; false; }
  [ "$(grep -c 'cat-file --batch$' "${git_log}")" -eq 1 ]
  [ "$(grep -o "<${SHA1}>" "${calls}" | wc -l | tr -d ' ')" -eq 1 ]
}

@test "wrapper HUP INT and TERM perform bounded cleanup and leave no helper or cat-file process-group member" {
  real_git=$(command -v git)
  fake_git="${BATS_TEST_TMPDIR}/blocking-git"
  live="${BATS_TEST_TMPDIR}/blocking.live"
  cat >"${fake_git}" <<EOF
#!/usr/bin/env bash
case "\$*" in
  *'cat-file --batch')
    trap '' TERM
    /bin/bash -c 'trap "" TERM; sleep 30' &
    child=\$!
    printf '%s %s\n' "\$\$" "\${child}" >"${live}"
    wait "\${child}"
    ;;
  *) exec "${real_git}" "\$@" ;;
esac
EOF
  chmod +x "${fake_git}"

  for spec in 'HUP 129' 'INT 130' 'TERM 143'; do
    read -r signal expected <<<"${spec}"
    isolated="${BATS_TEST_TMPDIR}/tmp-${signal}"
    mkdir "${isolated}"
    rm -f "${live}"
    write_valid_state
    run python3 - "${SCRIPT}" "${state}" "${fake_git}" "${live}" "${isolated}" \
      "${signal}" "${expected}" <<'PY'
import os, signal, subprocess, sys, time
script, state, fake, live, tmpdir, signal_name, expected = sys.argv[1:]
env = dict(os.environ, GIT_BIN=fake, TMPDIR=tmpdir)
proc = subprocess.Popen([script, "o", "r", "7", state],
                        preexec_fn=lambda: signal.signal(signal.SIGINT, signal.SIG_DFL),
                        stdout=subprocess.PIPE,
                        stderr=subprocess.STDOUT, env=env)
deadline = time.monotonic() + 3
while time.monotonic() < deadline and not os.path.exists(live):
    time.sleep(0.02)
assert os.path.exists(live), "fake cat-file did not start"
os.kill(proc.pid, getattr(signal, "SIG" + signal_name))
try:
    out, _ = proc.communicate(timeout=5)
except subprocess.TimeoutExpired:
    proc.kill(); proc.wait()
    raise AssertionError("wrapper exceeded five seconds for " + signal_name)
assert proc.returncode == int(expected), (signal_name, proc.returncode, out)
assert b"REPLY_RESOLVED" not in out, out
assert os.listdir(tmpdir) == [], (signal_name, os.listdir(tmpdir))
for value in open(live).read().split():
    pid = int(value)
    try:
        os.kill(pid, 0)
    except ProcessLookupError:
        continue
    raise AssertionError("{} left process {} alive".format(signal_name, pid))
PY
    [ "${status}" -eq 0 ] || { echo "${signal}: ${output}"; false; }
    refute grep '^reply:' "${calls}"
  done
}

@test "a signal between helper launch and PID assignment is deferred until the wrapper owns the helper PID" {
  live="${BATS_TEST_TMPDIR}/startup-helper.live"
  bash_env="${BATS_TEST_TMPDIR}/startup-debug.bash"
  isolated="${BATS_TEST_TMPDIR}/startup-tmp"
  mkdir "${isolated}"
  write_valid_state
  cat >"${scripts}/raw-commit-ancestors.py" <<EOF
#!/usr/bin/env bash
trap 'exit 143' TERM
trap '' HUP INT
printf '%s\n' "\$\$" >"${live}"
while :; do sleep 1; done
EOF
  chmod +x "${scripts}/raw-commit-ancestors.py"
  cat >"${bash_env}" <<'EOF'
startup_target='ancestry_helper_pid=$!'
set -T
trap 'if [ "${BASH_COMMAND}" = "${startup_target}" ]; then trap - DEBUG; kill -TERM "$$"; fi' DEBUG
EOF

  run python3 - "${SCRIPT}" "${state}" "${live}" "${isolated}" "${bash_env}" <<'PY'
import os, signal, subprocess, sys, time
script, state, live, tmpdir, bash_env = sys.argv[1:]
env = dict(os.environ, BASH_ENV=bash_env, TMPDIR=tmpdir)
proc = subprocess.Popen([script, "o", "r", "7", state],
                        preexec_fn=lambda: signal.signal(signal.SIGINT, signal.SIG_DFL),
                        stdout=subprocess.PIPE,
                        stderr=subprocess.STDOUT, env=env)
try:
    out, _ = proc.communicate(timeout=5)
except subprocess.TimeoutExpired:
    proc.kill(); proc.wait()
    raise AssertionError("wrapper exceeded five seconds during startup signal")
assert proc.returncode == 143, (proc.returncode, out)
assert b"REPLY_RESOLVED" not in out and b"REPLY_ROUND_COMPLETE" not in out, out
assert os.listdir(tmpdir) == [], os.listdir(tmpdir)
deadline = time.monotonic() + 1
while time.monotonic() < deadline and not os.path.exists(live):
    time.sleep(0.02)
alive = []
if os.path.exists(live):
    for value in open(live).read().split():
        pid = int(value)
        try:
            os.kill(pid, 0)
        except ProcessLookupError:
            continue
        alive.append(pid)
    for pid in alive:
        try:
            os.kill(pid, signal.SIGKILL)
        except ProcessLookupError:
            pass
assert not alive, "startup signal left helper alive: {}".format(alive)
PY
  [ "${status}" -eq 0 ] || { echo "${output}"; false; }
  refute grep '^reply:' "${calls}"
}

@test "missing ambiguous and non-landing commit references fail before child invocation" {
  jq '.ledger=[{comment_id:101,review_id:50,round:1,source:"copilot",verdict:"accept",commits:["deadbeef"],challenger:[{commit:"deadbeef",verdict:"CONFIRMED"}]}]' "${state}" >"${state}.new" && mv "${state}.new" "${state}"
  run "${SCRIPT}" o r 7 "${state}"
  [ "${status}" -eq 2 ]
  [ "${output}" = "REPLY_ROUND_ERROR code=row comment=101" ]
  refute grep '^reply:' "${calls}"

  side=$(printf 'tree %s\nparent %s\nauthor Test <test@example.com> 0 +0000\ncommitter Test <test@example.com> 0 +0000\n\nside\n' \
    "$(git -C "${repo_dir}" rev-parse 'HEAD^{tree}')" "$(git -C "${repo_dir}" rev-parse HEAD~2)" \
    | git -C "${repo_dir}" hash-object -t commit -w --stdin)
  jq --arg s "${side}" '.ledger=[{comment_id:101,review_id:50,round:1,source:"copilot",verdict:"accept",commits:[$s],challenger:[{commit:$s,verdict:"CONFIRMED"}]}]' "${state}" >"${state}.new" && mv "${state}.new" "${state}"
  run "${SCRIPT}" o r 7 "${state}"
  [ "${status}" -eq 2 ]
  [ "${output}" = "REPLY_ROUND_ERROR code=row comment=101" ]
  refute grep '^reply:' "${calls}"

  # Four hex digits fit an indexed-array key, preserving macOS Bash 3.2 compatibility.
  seen=()
  tree=$(git -C "${repo_dir}" rev-parse 'HEAD^{tree}')
  base=$(git -C "${repo_dir}" rev-parse HEAD~2)
  ambiguous=""
  for i in $(seq 1 2000); do
    sha=$(printf 'tree %s\nparent %s\nauthor Test <test@example.com> %s +0000\ncommitter Test <test@example.com> %s +0000\n\ncollision-%s\n' \
      "${tree}" "${base}" "${i}" "${i}" "${i}" | git -C "${repo_dir}" hash-object -t commit -w --stdin)
    prefix=${sha:0:4}
    prefix_index=$((16#${prefix}))
    if [ -n "${seen[${prefix_index}]:-}" ] && [ "${seen[${prefix_index}]}" != "${sha}" ]; then
      ambiguous=${prefix}
      break
    fi
    seen[${prefix_index}]=${sha}
  done
  [ -n "${ambiguous}" ]
  jq --arg s "${ambiguous}" '.ledger=[{comment_id:101,review_id:50,round:1,source:"copilot",verdict:"accept",commits:[$s],challenger:[{commit:$s,verdict:"CONFIRMED"}]}]' "${state}" >"${state}.new" && mv "${state}.new" "${state}"
  run "${SCRIPT}" o r 7 "${state}"
  [ "${status}" -eq 2 ]
  [ "${output}" = "REPLY_ROUND_ERROR code=row comment=101" ]
  refute grep '^reply:' "${calls}"
}

@test "the reply wrapper exposes a closed error vocabulary and no dynamic evaluation" {
  grep -q 'REPLY_ROUND_ERROR code=' "${BATS_TEST_DIRNAME}/../reply-round.sh"
  refute grep -q 'eval\|bash -c\|xargs' "${BATS_TEST_DIRNAME}/../reply-round.sh"
}
