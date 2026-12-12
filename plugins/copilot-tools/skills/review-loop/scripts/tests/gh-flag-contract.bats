#!/usr/bin/env bats
# Static contract checks on how the scripts invoke `gh` itself.
#
# Why static rather than behavioural: every other test in this suite stubs `gh`, and a stub answers
# whatever call shape it is handed -- it never enforces gh's OWN argument rules. So an invocation
# that real gh rejects outright can pass the entire stubbed suite and still fail on the first live
# run: `gh api graphql --paginate --slurp --jq '[...]'` is refused by real gh with "the --slurp
# option is not supported with --jq or --template", while every stubbed test stays green.
#
# Reading the scripts as text covers every gh call site, including ones no test happens to drive.

DETECT="${BATS_TEST_DIRNAME}/lib/no_slurp_with_jq.py"
SCRIPTS_DIR="${BATS_TEST_DIRNAME}/.."

@test "no gh invocation combines --slurp with --jq or --template" {
  run python3 "${DETECT}" "${SCRIPTS_DIR}"
  [ "${status}" -eq 0 ] || { echo "${output}"; false; }
}

@test "the detector actually catches the shape it exists for" {
  # Negative control, so a broken paren-walk can't leave the test above vacuously green.
  tmp="${BATS_TEST_TMPDIR}/offenders"
  mkdir -p "${tmp}"
  cat > "${tmp}/offender.sh" <<'EOF'
#!/usr/bin/env bash
if ! raw=$("${GH}" api graphql -f query='
query($n: Int!) { thing(first: $n) { nodes { id } } }' -F n="${pr}" --paginate --slurp \
    --jq '[.[] | .data]'); then
  fail "nope"
fi
EOF
  run python3 "${DETECT}" "${tmp}"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"offender.sh"* ]]
}

@test "the detector does not flag a --slurp call whose jq runs as a separate pass" {
  # The shape init-round.sh was fixed to, and the one sweep-threads.sh/thread-map.sh already use:
  # gh returns the slurped pages, jq filters them afterwards. Must stay clean.
  tmp="${BATS_TEST_TMPDIR}/clean"
  mkdir -p "${tmp}"
  cat > "${tmp}/fine.sh" <<'EOF'
#!/usr/bin/env bash
if ! raw=$("${GH}" api graphql -f query='
query($n: Int!) { thing(first: $n) { nodes { id } } }' -F n="${pr}" --paginate --slurp); then
  fail "fetch"
fi
if ! ids=$(printf '%s' "${raw}" | jq -c '[.[] | .data.thing.nodes[].id]'); then
  fail "parse"
fi
EOF
  run python3 "${DETECT}" "${tmp}"
  [ "${status}" -eq 0 ]
}

@test "a comment naming both flags is not itself an offence" {
  # The detector's first live run flagged init-round.sh's own header comment, which explains this
  # very rule and so necessarily names both flags -- twice, because `--slurp` appears twice in it.
  # A comment cannot invoke anything, so it must never count.
  tmp="${BATS_TEST_TMPDIR}/commented"
  mkdir -p "${tmp}"
  cat > "${tmp}/documented.sh" <<'EOF'
#!/usr/bin/env bash
# `--slurp` and `--jq` are mutually exclusive in gh ("the --slurp option is not supported with
# --jq or --template"), so the filter runs as a separate jq pass over the slurped pages.
raw=$("${GH}" api graphql -f query='query { x }' --paginate --slurp)
ids=$(printf '%s' "${raw}" | jq -c '[.[] | .data]')
EOF
  run python3 "${DETECT}" "${tmp}"
  [ "${status}" -eq 0 ] || { echo "${output}"; false; }
}

@test "a # inside a quoted argument does not disarm the check for the rest of the line" {
  # A comment-skip that treats ANY whitespace-preceded `#` as a comment opener lets an issue
  # reference in a quoted argument silently hide a genuinely fatal invocation on the same line.
  # For a detector that direction is the fatal one,
  # which is why the comment test is whole-line-only.
  tmp="${BATS_TEST_TMPDIR}/quoted-hash"
  mkdir -p "${tmp}"
  cat > "${tmp}/hash.sh" <<'EOF'
#!/usr/bin/env bash
x=$(gh api repos/o/r/issues -f body="fixes #123" --paginate --slurp --jq ".[]")
EOF
  run python3 "${DETECT}" "${tmp}"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"hash.sh:2"* ]]
}

@test "an offending call outside a command substitution is caught across continuations" {
  # No enclosing \$( ), so the paren walk cannot bound the invocation and falls back to the logical
  # line -- which must follow backslash continuations in BOTH directions, or a --jq/--slurp on an
  # adjacent physical line is missed depending on which flag comes first.
  tmp="${BATS_TEST_TMPDIR}/bare"
  mkdir -p "${tmp}"
  cat > "${tmp}/bare.sh" <<'EOF'
#!/usr/bin/env bash
case "$1" in
  a) echo a ;;
  *) echo b ;;
esac
gh api --paginate --slurp "repos/o/r/pulls/1/reviews" \
  --jq '[.[] | .id]' > out.json
gh api --paginate --jq '[.[] | .id]' "repos/o/r/pulls/1/reviews" \
  --slurp > out2.json
EOF
  run python3 "${DETECT}" "${tmp}"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"bare.sh"* ]]
  # Both the --slurp-then---jq order (line 6) and the --jq-then---slurp order (line 9) are caught --
  # the reverse order is exactly what the backward continuation walk exists to see.
  [[ "${output}" == *"bare.sh:6"* ]]
  [[ "${output}" == *"bare.sh:9"* ]]
}

@test "the detector ignores jq's own --slurpfile" {
  # seed-round.sh and record-challenger.sh both pass --slurpfile to jq, alongside jq filters.
  tmp="${BATS_TEST_TMPDIR}/slurpfile"
  mkdir -p "${tmp}"
  cat > "${tmp}/uses_slurpfile.sh" <<'EOF'
#!/usr/bin/env bash
out=$(jq -r -n --slurpfile p "${packet_file}" '$p[0] | length')
EOF
  run python3 "${DETECT}" "${tmp}"
  [ "${status}" -eq 0 ]
}

@test "the host detector catches executable shell and Python calls but ignores inert text" {
  host_check="${BATS_TEST_DIRNAME}/lib/no_hostless_gh_api.py"
  tmp="${BATS_TEST_TMPDIR}/hostless"
  mkdir -p "${tmp}"
  cat > "${tmp}/direct.sh" <<'EOF'
#!/usr/bin/env bash
gh api repos/o/r/pulls/1
"${GH}" api repos/o/r/pulls/1
"${GH}" run view 42 --repo o/r
EOF
  cat > "${tmp}/substitution.sh" <<'EOF'
#!/usr/bin/env bash
raw=$(gh api repos/o/r/pulls/1)
printf '%s\n' "$(\"${GH}\" api repos/o/r/pulls/1)"
legacy=`gh api repos/o/r/pulls/1`
cat < <(gh api repos/o/r/pulls/1)
EOF
  cat > "${tmp}/inert.sh" <<'EOF'
#!/usr/bin/env bash
# gh api repos/o/r/pulls/1
# $(gh api repos/o/r/pulls/1)
printf '%s\n' 'gh api repos/o/r/pulls/1'
printf '%s\n' "gh api repos/o/r/pulls/1"
payload='subprocess.Popen(["gh","api","repos/o/r/pulls/1"])'
printf '%s\n' "${payload}"
printf '%s\n' gh api repos/o/r/pulls/1
echo prefix gh api suffix
cat <<'EOF_BODY'
gh api repos/o/r/pulls/1
EOF_BODY
EOF
  cat > "${tmp}/evil.sh" <<'EOF'
#!/usr/bin/env bash
gh api --hostname github.com.evil repos/o/r/pulls/1
EOF
  cat > "${tmp}/client.py" <<'EOF'
import subprocess
subprocess.Popen(["gh", "api", "repos/o/r/pulls/1"])
EOF
  run python3 "${host_check}" "${tmp}"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"direct.sh"* ]]
  [[ "${output}" == *"substitution.sh"* ]]
  [[ "${output}" == *"client.py"* ]]
  [[ "${output}" == *"evil.sh"* ]]
  [[ "${output}" != *"inert.sh"* ]]
}

@test "the host detector catches a host regression in every closeout authority script" {
  host_check="${BATS_TEST_DIRNAME}/lib/no_hostless_gh_api.py"
  for name in reply-resolve thread-map sweep-threads push-round ci-gate terminate-gate fix-preflight reply-round; do
    source="${SCRIPTS_DIR}/${name}.sh"
    target="${BATS_TEST_TMPDIR}/${name}.sh"
    python3 - "${source}" "${target}" <<'PY'
import sys
source, target = sys.argv[1:]
text = open(source).read()
old = '"${GH}" api --hostname github.com'
assert old in text
open(target, 'w').write(text.replace(old, '"${GH}" api', 1))
PY
    run python3 "${host_check}" "${target}"
    [ "${status}" -eq 1 ] || { echo "${name}: ${output}"; false; }
  done
}

@test "the host detector catches a regressed run-view repository selector" {
  host_check="${BATS_TEST_DIRNAME}/lib/no_hostless_gh_api.py"
  tmp="${BATS_TEST_TMPDIR}/ci-gate.sh"
  python3 - "${SCRIPTS_DIR}/ci-gate.sh" "${tmp}" <<'PY'
import sys
source, target = sys.argv[1:]
text = open(source).read()
old = '--repo "github.com/${owner}/${repo}"'
new = '--repo "${owner}/${repo}"'
assert text.count(old) == 1
open(target, 'w').write(text.replace(old, new, 1))
PY
  run python3 "${host_check}" "${tmp}"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"ci-gate.sh"* ]]
}

@test "the host detector scans Python payloads actually passed to python3 -c" {
  host_check="${BATS_TEST_DIRNAME}/lib/no_hostless_gh_api.py"
  tmp="${BATS_TEST_TMPDIR}/review-comments.sh"
  python3 - "${SCRIPTS_DIR}/review-comments.sh" "${tmp}" <<'PY'
import sys
source, target = sys.argv[1:]
text = open(source).read()
old = '["gh","api","--hostname","github.com","--include",page_url]'
new = '["gh","api","--include",page_url]'
assert text.count(old) == 1
open(target, 'w').write(text.replace(old, new, 1))
PY
  run python3 "${host_check}" "${tmp}"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"review-comments.sh"* ]]

  multiline="${BATS_TEST_TMPDIR}/multiline.sh"
  cat > "${multiline}" <<'EOF'
payload='import subprocess; subprocess.Popen(["gh","api","repos/o/r/pulls/1"])'
python3 -c \
  "$payload"
EOF
  run python3 "${host_check}" "${multiline}"
  [ "${status}" -eq 1 ]

  semicolon="${BATS_TEST_TMPDIR}/semicolon.sh"
  cat > "${semicolon}" <<'EOF'
payload='import subprocess; subprocess.Popen(["gh","api","repos/o/r/pulls/1"])'
printf '#'; python3 -c "$payload"
EOF
  run python3 "${host_check}" "${semicolon}"
  [ "${status}" -eq 1 ]

  inert="${BATS_TEST_TMPDIR}/inert-python.sh"
  cat > "${inert}" <<'EOF'
payload='import subprocess; subprocess.Popen(["gh","api","repos/o/r/pulls/1"])'
printf '%s\n' 'python3 -c "$payload"'
EOF
  run python3 "${host_check}" "${inert}"
  [ "${status}" -eq 0 ]
}

@test "no captured gh call merges its stderr into the captured value" {
  run python3 "${BATS_TEST_DIRNAME}/lib/no_merged_gh_stderr.py" "${SCRIPTS_DIR}"
  [ "${status}" -eq 0 ] || { echo "${output}"; false; }
}

@test "the merged-stderr detector catches captured gh calls and ignores split or inert ones" {
  merged_check="${BATS_TEST_DIRNAME}/lib/no_merged_gh_stderr.py"
  tmp="${BATS_TEST_TMPDIR}/merged-stderr"
  mkdir -p "${tmp}"
  cat > "${tmp}/offender.sh" <<'SH'
#!/usr/bin/env bash
a=$("${GH}" api --hostname github.com repos/o/r/pulls/1 --jq .head.sha 2>&1)
if ! b=$("${GH}" api --hostname github.com repos/o/r/pulls/1 \
           --jq .head.sha 2>&1); then :; fi
c=$(printf x; gh api --hostname github.com repos/o/r/pulls/1 2>&1)
SH
  cat > "${tmp}/split.sh" <<'SH'
#!/usr/bin/env bash
# a=$("${GH}" api repos/o/r/pulls/1 2>&1)
a=$("${GH}" api --hostname github.com repos/o/r/pulls/1 2>/dev/null)
b=$(git status --porcelain 2>&1)
capture_split c c_err "${GH}" api --hostname github.com repos/o/r/pulls/1
printf '%s\n' 'gh api repos/o/r/pulls/1 2>&1'
SH
  run python3 "${merged_check}" "${tmp}/offender.sh"
  [ "${status}" -eq 1 ]
  [ "$(printf '%s\n' "${output}" | grep -c 'gh capture merges stderr')" -eq 3 ]
  run python3 "${merged_check}" "${tmp}/split.sh"
  [ "${status}" -eq 0 ] || { echo "${output}"; false; }
}
