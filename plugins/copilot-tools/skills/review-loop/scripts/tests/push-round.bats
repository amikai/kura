#!/usr/bin/env bats
# Tests for push-round.sh -- close-round.sh's push stage. Uses real git repos (a bare "remote"
# and a working checkout) so the ancestry/fetch/push machinery is exercised for real; only `gh`
# (the PR head-facts lookup) is stubbed. push-round.sh's own remote-matching logic requires a
# github.com host, so the checkout's "origin" is pointed at a fake https://github.com/o/r.git URL
# and a GIT_BIN wrapper (setup_git_redirect, see test_helper.bash) silently redirects fetch/push
# of "origin" to the real local bare repo -- "realorigin" is a second remote used by this file's
# own scaffolding to touch the real bare repo directly (e.g. to simulate an already-landed push).

bats_require_minimum_version 1.5.0

load 'test_helper'

SCRIPT="${BATS_TEST_DIRNAME}/../push-round.sh"

setup() {
  setup_stub_path

  remote_dir="${BATS_TEST_TMPDIR}/remote.git"
  repo_dir="${BATS_TEST_TMPDIR}/checkout"
  state_file="${BATS_TEST_TMPDIR}/state.json"

  git init --bare -q "${remote_dir}"
  git clone -q "${remote_dir}" "${repo_dir}"
  git -C "${repo_dir}" config user.email test@example.com
  git -C "${repo_dir}" config user.name "Test"
  git -C "${repo_dir}" checkout -q -b feature/x

  echo one > "${repo_dir}/f.txt"
  git -C "${repo_dir}" add f.txt
  git -C "${repo_dir}" commit -q -m "base commit"
  git -C "${repo_dir}" push -q origin feature/x

  head_sha=$(git -C "${repo_dir}" rev-parse HEAD)

  # Now that the real bare repo is reachable as "origin", repoint origin at a fake github.com URL
  # (what push-round.sh's own matching logic requires) and keep a second remote, "realorigin",
  # aimed at the real bare repo for this file's own scaffolding pushes/fetches.
  git -C "${repo_dir}" remote add realorigin "${remote_dir}"
  git -C "${repo_dir}" remote set-url origin "https://github.com/o/r.git"
  setup_git_redirect "${remote_dir}"

  # round/phase present because a real state file always has them (the schema requires both).
  echo '{"schema":4,"round":1,"phase":"fixed"}' > "${state_file}"

  # Step 4 commits on top, not yet pushed.
  echo two > "${repo_dir}/f.txt"
  git -C "${repo_dir}" commit -q -am "round fix commit 1"
  fix_sha_1=$(git -C "${repo_dir}" rev-parse HEAD)
}

gh_head_facts() {
  local ref="$1" sha="$2" repo_full="$3"
  cat <<EOF
#!/usr/bin/env bash
case "\$*" in
  *"pulls/7 --jq"*) printf '%s\t%s\t%s\n' "${ref}" "${sha}" "${repo_full}" ;;
  *) echo "unexpected gh call: \$*" >&2; exit 9 ;;
esac
EOF
}

install_parent_forgery() {
  local mechanism="$1" target="$2" parent="$3" tree forged
  tree=$(git -C "${repo_dir}" rev-parse "${target}^{tree}")
  forged_side=$(printf 'forged side\n' | git -C "${repo_dir}" commit-tree "${tree}" -p "${parent}")
  if [ "${mechanism}" = replace ]; then
    forged=$(printf 'forged merge\n' | git -C "${repo_dir}" commit-tree "${tree}" \
      -p "${parent}" -p "${forged_side}")
    git -C "${repo_dir}" replace "${target}" "${forged}"
  else
    printf '%s %s %s\n' "${target}" "${parent}" "${forged_side}" \
      >"${repo_dir}/.git/info/grafts"
  fi
}

@test "PUSHED: happy path pushes the confirmed stack and records push_base/push_stack" {
  gh_head_facts "feature/x" "${head_sha}" "o/r" | stub_bin gh

  run "${SCRIPT}" "${repo_dir}" o r 7 "${state_file}" "${fix_sha_1}"
  [ "${status}" -eq 0 ]
  [[ "${output}" == *PUSHED* ]]

  remote_head=$(git -C "${remote_dir}" rev-parse refs/heads/feature/x)
  [ "${remote_head}" = "${fix_sha_1}" ]
  [ "$(jq -r '.push_base' "${state_file}")" = "${head_sha}" ]
  [ "$(jq -r '.push_stack[0]' "${state_file}")" = "${fix_sha_1}" ]
  jq -e --arg head "${fix_sha_1}" '
    .head_sha == $head and .phase == "fixed" and .run_id == null
  ' "${state_file}" >/dev/null
}

@test "PUSHED SHA-set sort and comm run with LC_ALL=C" {
  gh_head_facts "feature/x" "${head_sha}" "o/r" | stub_bin gh
  real_sort=$(command -v sort)
  real_comm=$(command -v comm)
  locale_log="${BATS_TEST_TMPDIR}/range-locale.log"
  cat >"${STUB_BIN}/sort" <<EOF
#!/usr/bin/env bash
printf 'sort:%s\n' "\${LC_ALL-}" >>"${locale_log}"
[ "\${LC_ALL-}" = C ] || exit 91
exec "${real_sort}" "\$@"
EOF
  cat >"${STUB_BIN}/comm" <<EOF
#!/usr/bin/env bash
printf 'comm:%s\n' "\${LC_ALL-}" >>"${locale_log}"
[ "\${LC_ALL-}" = C ] || exit 92
exec "${real_comm}" "\$@"
EOF
  chmod +x "${STUB_BIN}/sort" "${STUB_BIN}/comm"

  run "${SCRIPT}" "${repo_dir}" o r 7 "${state_file}" "${fix_sha_1}"
  [ "${status}" -eq 0 ] || { echo "${output}"; false; }
  grep -q '^sort:C$' "${locale_log}"
  grep -q '^comm:C$' "${locale_log}"
  run grep -Ev '^(sort|comm):C$' "${locale_log}"
  [ "${status}" -ne 0 ]
}

@test "letter-before-digit collation produces false comm differences for identical SHA sets" {
  fixture="${BATS_TEST_TMPDIR}/sha-locale-fixture"
  run python3 - "${fixture}" <<'PY'
import hashlib
import sys
values = [hashlib.sha1(("locale-fixture-%04d" % i).encode()).hexdigest()
          for i in range(1200)]
helper_bytewise_order = sorted(set(values))
def letter_before_digit_key(value):
    return tuple((0 if char.isalpha() else 1, char) for char in value)
letter_before_digit_order = sorted(set(values), key=letter_before_digit_key)
assert helper_bytewise_order != letter_before_digit_order

def false_differences(left, right):
    extra = missing = i = j = 0
    while i < len(left) and j < len(right):
        if left[i] == right[j]:
            i += 1
            j += 1
        elif letter_before_digit_key(left[i]) < letter_before_digit_key(right[j]):
            extra += 1
            i += 1
        else:
            missing += 1
            j += 1
    return extra + len(left) - i, missing + len(right) - j
extra, missing = false_differences(helper_bytewise_order, letter_before_digit_order)
assert extra > 0 and missing > 0
with open(sys.argv[1], "w") as stream:
    stream.write("\n".join(values) + "\n")
print("simulated extra={} missing={}".format(extra, missing))
PY
  [ "${status}" -eq 0 ] || { echo "${output}"; false; }

  locale_name=$(locale -a | grep -Ei '^(da_DK|nb_NO)(\.UTF-8)?$' | head -n 1 || true)
  if [ -n "${locale_name}" ]; then
    LC_ALL=C sort -u "${fixture}" >"${fixture}.bytewise"
    LC_ALL="${locale_name}" sort -u "${fixture}" >"${fixture}.localized"
    # GNU comm writes its output and then exits 1 on input out of locale order; BSD comm exits 0.
    # The written differences are the evidence, so the order-check status is not.
    LC_ALL="${locale_name}" comm -23 "${fixture}.bytewise" "${fixture}.localized" >"${fixture}.extra" 2>/dev/null || true
    LC_ALL="${locale_name}" comm -13 "${fixture}.bytewise" "${fixture}.localized" >"${fixture}.missing" 2>/dev/null || true
    [ "$(wc -l <"${fixture}.extra" | tr -d ' ')" -gt 0 ]
    [ "$(wc -l <"${fixture}.missing" | tr -d ' ')" -gt 0 ]
  fi
}

@test "printf preserves hexadecimal SHA bytes and caller order under C and another available locale" {
  fixtures=(
    a000000000000000000000000000000000000000
    9000000000000000000000000000000000000000
    ffffffffffffffffffffffffffffffffffffffff
    1000000000000000000000000000000000000000
  )
  c_output="${BATS_TEST_TMPDIR}/printf-c"
  other_output="${BATS_TEST_TMPDIR}/printf-other"
  LC_ALL=C printf '%s\n' "${fixtures[@]}" >"${c_output}"

  locale_name=$(locale -a | grep -Eiv '^(C|POSIX|C\.UTF-8)$' | head -n 1 || true)
  [ -n "${locale_name}" ] || skip "no alternate locale available"
  LC_ALL="${locale_name}" printf '%s\n' "${fixtures[@]}" >"${other_output}"
  cmp "${c_output}" "${other_output}"
}

@test "PUSH_FAILED: checkout branch does not match the PR head ref" {
  gh_head_facts "some-other-branch" "${head_sha}" "o/r" | stub_bin gh

  run "${SCRIPT}" "${repo_dir}" o r 7 "${state_file}" "${fix_sha_1}"
  [ "${status}" -eq 2 ]
  [[ "${output}" == *PUSH_FAILED* ]]
  [[ "${output}" == *"does not match PR head ref"* ]]
}

@test "PUSH_FAILED: PR head lives in a different repo (fork head out of scope)" {
  gh_head_facts "feature/x" "${head_sha}" "someoneelse/fork" | stub_bin gh

  run "${SCRIPT}" "${repo_dir}" o r 7 "${state_file}" "${fix_sha_1}"
  [ "${status}" -eq 2 ]
  [[ "${output}" == *"fork head is out of scope"* ]]
}

@test "PUSH_FAILED: no github.com remote matches head_repo (path matches but host doesn't)" {
  git -C "${repo_dir}" remote set-url origin "https://gitlab.example.com/o/r.git"
  gh_head_facts "feature/x" "${head_sha}" "o/r" | stub_bin gh

  run "${SCRIPT}" "${repo_dir}" o r 7 "${state_file}" "${fix_sha_1}"
  [ "${status}" -eq 2 ]
  [[ "${output}" == *"no github.com remote matches head_repo"* ]]
}

@test "PUSH_FAILED: credential-bearing remote URL is redacted from the diagnostic remote list" {
  git -C "${repo_dir}" remote set-url origin "https://x-access-token:ghp_secrettoken123@gitlab.example.com/o/r.git"
  gh_head_facts "feature/x" "${head_sha}" "o/r" | stub_bin gh

  run "${SCRIPT}" "${repo_dir}" o r 7 "${state_file}" "${fix_sha_1}"
  [ "${status}" -eq 2 ]
  [[ "${output}" == *"no github.com remote matches head_repo"* ]]
  [[ "${output}" != *"ghp_secrettoken123"* ]]
  [[ "${output}" == *"origin=https://gitlab.example.com/o/r.git"* ]]
}

@test "resolves an scp-style git@github.com:owner/repo remote (not just https)" {
  git -C "${repo_dir}" remote set-url origin "git@github.com:o/r.git"
  gh_head_facts "feature/x" "${head_sha}" "o/r" | stub_bin gh

  run "${SCRIPT}" "${repo_dir}" o r 7 "${state_file}" "${fix_sha_1}"
  [ "${status}" -eq 0 ]
  [[ "${output}" == *PUSHED* ]]
  [[ "${output}" != *"no github.com remote matches"* ]]

  remote_head=$(git -C "${remote_dir}" rev-parse refs/heads/feature/x)
  [ "${remote_head}" = "${fix_sha_1}" ]
}

@test "PUSH_FAILED: unconfirmed commit riding along in the push range" {
  gh_head_facts "feature/x" "${head_sha}" "o/r" | stub_bin gh

  echo three > "${repo_dir}/f.txt"
  git -C "${repo_dir}" commit -q -am "an extra, unreviewed commit"
  extra_sha=$(git -C "${repo_dir}" rev-parse HEAD)

  # Only fix_sha_1 was confirmed; extra_sha is riding along unconfirmed.
  run "${SCRIPT}" "${repo_dir}" o r 7 "${state_file}" "${fix_sha_1}"
  [ "${status}" -eq 2 ]
  [[ "${output}" == *"unconfirmed commit(s) in push range"* ]]
  [[ "${output}" == *"${extra_sha}"* ]]

  remote_head=$(git -C "${remote_dir}" rev-parse refs/heads/feature/x)
  [ "${remote_head}" = "${head_sha}" ]
}

@test "ALREADY_PUSHED: resume with a non-empty confirmed list already on the remote" {
  # push_base/push_stack are what THIS script writes immediately before every push it makes, so a
  # resume after a landed push always finds them -- the resume path needs push_base to recompute
  # the range that push introduced.
  #
  # A deliberately stale head_sha, left over from a prior round, must be backfilled by this
  # verified resume path -- not just left as it was found (see push-round.sh's write_head_sha).
  jq --arg base "${head_sha}" --argjson stack "[\"${fix_sha_1}\"]" \
    '.push_base = $base | .push_stack = $stack
     | .head_sha = "stale0000000000000000000000000000000000"' "${state_file}" > "${state_file}.tmp" \
    && mv "${state_file}.tmp" "${state_file}"

  gh_head_facts "feature/x" "${fix_sha_1}" "o/r" | stub_bin gh
  git -C "${repo_dir}" push -q realorigin feature/x

  run "${SCRIPT}" "${repo_dir}" o r 7 "${state_file}" "${fix_sha_1}"
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"ALREADY_PUSHED head_sha=${fix_sha_1}"* ]]
  [ "$(jq -r '.head_sha' "${state_file}")" = "${fix_sha_1}" ]
}

@test "PUSH_FAILED: an unconfirmed commit already on the remote is not blessed as a clean resume" {
  # The hole this closes: every confirmed sha IS an ancestor of the remote head here, so the
  # per-sha ancestry loop passes -- but the remote also carries a commit nobody confirmed, sitting
  # on top of them. Reachability says "clean resume"; the set says otherwise.
  echo three > "${repo_dir}/f.txt"
  git -C "${repo_dir}" commit -q -am "an extra, unreviewed commit"
  extra_sha=$(git -C "${repo_dir}" rev-parse HEAD)

  jq --arg base "${head_sha}" --argjson stack "[\"${fix_sha_1}\"]" \
    '.push_base = $base | .push_stack = $stack' "${state_file}" > "${state_file}.tmp" \
    && mv "${state_file}.tmp" "${state_file}"

  # Both commits are on the remote and the PR head is the extra one, so there is nothing left to
  # push; only fix_sha_1 was ever confirmed.
  gh_head_facts "feature/x" "${extra_sha}" "o/r" | stub_bin gh
  git -C "${repo_dir}" push -q realorigin feature/x

  run "${SCRIPT}" "${repo_dir}" o r 7 "${state_file}" "${fix_sha_1}"
  [ "${status}" -eq 2 ]
  [[ "${output}" == *"unverified commit(s)"* ]]
  [[ "${output}" == *"${extra_sha}"* ]]
  # head_sha must not be backfilled from a range this script just refused to bless.
  [ "$(jq -r '.head_sha // "unset"' "${state_file}")" = "unset" ]
}

@test "PUSH_FAILED: a non-empty confirmed list already on the remote, but no push_base to check the range against" {
  gh_head_facts "feature/x" "${fix_sha_1}" "o/r" | stub_bin gh
  git -C "${repo_dir}" push -q realorigin feature/x

  run "${SCRIPT}" "${repo_dir}" o r 7 "${state_file}" "${fix_sha_1}"
  [ "${status}" -eq 2 ]
  [[ "${output}" == *"no push_base"* ]]
  [ "$(jq -r '.head_sha // "unset"' "${state_file}")" = "unset" ]
}

@test "ALREADY_PUSHED: a commit dropped from this call's confirmed list is still authorized by push_stack" {
  # A resumed close may hand over a narrower confirmed list than the one actually pushed. Those
  # commits were confirmed at push time and push_stack is the durable record of it, so they must
  # not read as unverified -- otherwise the new set check turns a legitimate resume into a
  # PUSH_FAILED.
  echo three > "${repo_dir}/f.txt"
  git -C "${repo_dir}" commit -q -am "round fix commit 2"
  fix_sha_2=$(git -C "${repo_dir}" rev-parse HEAD)

  jq --arg base "${head_sha}" --argjson stack "[\"${fix_sha_1}\", \"${fix_sha_2}\"]" \
    '.push_base = $base | .push_stack = $stack' "${state_file}" > "${state_file}.tmp" \
    && mv "${state_file}.tmp" "${state_file}"

  gh_head_facts "feature/x" "${fix_sha_2}" "o/r" | stub_bin gh
  git -C "${repo_dir}" push -q realorigin feature/x

  run "${SCRIPT}" "${repo_dir}" o r 7 "${state_file}" "${fix_sha_2}"
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"ALREADY_PUSHED head_sha=${fix_sha_2}"* ]]
}

@test "ALREADY_PUSHED: resume with an empty confirmed list, verified against push_base/push_stack" {
  jq --arg base "${head_sha}" --argjson stack "[\"${fix_sha_1}\"]" \
    '.push_base = $base | .push_stack = $stack
     | .head_sha = "stale0000000000000000000000000000000000"' "${state_file}" > "${state_file}.tmp" \
    && mv "${state_file}.tmp" "${state_file}"

  gh_head_facts "feature/x" "${fix_sha_1}" "o/r" | stub_bin gh
  git -C "${repo_dir}" push -q realorigin feature/x

  run "${SCRIPT}" "${repo_dir}" o r 7 "${state_file}"
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"ALREADY_PUSHED head_sha=${fix_sha_1}"* ]]
  [ "$(jq -r '.head_sha' "${state_file}")" = "${fix_sha_1}" ]
}

@test "PUSH_FAILED: a push_base that is not an ancestor of the head makes the landed range meaningless" {
  # `push_base..head_sha` is a SET DIFFERENCE, not a record of what a push introduced: git computes
  # it for any two commits, related or not. This script only ever fast-forwards, so a push_base off
  # the head's history describes a remote that something else rewrote -- and the two set
  # comparisons below cannot tell that apart from a clean resume.
  #
  # Built as the rewind that makes the arithmetic come out right anyway: fix_sha_1 was pushed and
  # recorded as push_base, the branch went back to the base commit, and a different commit was
  # pushed in its place. `rev-list fix_sha_1..fix_sha_2` is exactly {fix_sha_2}, which matches
  # push_stack and the confirmed list in both directions -- so the set comparisons alone read it as
  # ALREADY_PUSHED, on a remote whose history this script's own non-force push could not produce.
  git -C "${repo_dir}" push -q realorigin feature/x
  git -C "${repo_dir}" reset -q --hard "${head_sha}"
  echo three > "${repo_dir}/f.txt"
  git -C "${repo_dir}" commit -q -am "the commit that replaced it"
  fix_sha_2=$(git -C "${repo_dir}" rev-parse HEAD)
  git -C "${repo_dir}" push -q --force realorigin feature/x

  # push_base names the OLD tip, which is no longer anywhere in the head's history.
  jq --arg base "${fix_sha_1}" --argjson stack "[\"${fix_sha_2}\"]" \
    '.push_base = $base | .push_stack = $stack' "${state_file}" > "${state_file}.tmp" \
    && mv "${state_file}.tmp" "${state_file}"
  run bash -c "git -C '${repo_dir}' merge-base --is-ancestor '${fix_sha_1}' '${fix_sha_2}'"
  [ "${status}" -ne 0 ]

  gh_head_facts "feature/x" "${fix_sha_2}" "o/r" | stub_bin gh
  run "${SCRIPT}" "${repo_dir}" o r 7 "${state_file}" "${fix_sha_2}"
  [ "${status}" -eq 2 ] || { echo "${output}"; false; }
  [[ "${output}" == *"could not derive the intrinsic raw commit range"* ]] || { echo "${output}"; false; }
  [[ "${output}" != *ALREADY_PUSHED* ]]
  [ "$(jq -r '.head_sha // "unset"' "${state_file}")" = "unset" ]

  # The same check on the empty-confirmed branch, which computes the same range from the same pair.
  run "${SCRIPT}" "${repo_dir}" o r 7 "${state_file}"
  [ "${status}" -eq 2 ] || { echo "${output}"; false; }
  [[ "${output}" == *"could not derive the intrinsic raw commit range"* ]] || { echo "${output}"; false; }
  [[ "${output}" != *ALREADY_PUSHED* ]]
}

@test "PUSH_FAILED: empty confirmed list but push_base/push_stack missing from state file" {
  gh_head_facts "feature/x" "${fix_sha_1}" "o/r" | stub_bin gh
  git -C "${repo_dir}" push -q realorigin feature/x

  run "${SCRIPT}" "${repo_dir}" o r 7 "${state_file}"
  [ "${status}" -eq 2 ]
  [[ "${output}" == *"push_base or push_stack missing from state file"* ]]
}

@test "PUSH_FAILED: empty confirmed list but push_stack disagrees with what's actually on the remote" {
  jq --arg base "${head_sha}" --argjson stack "[\"deadbeefdeadbeefdeadbeefdeadbeefdeadbeef\"]" \
    '.push_base = $base | .push_stack = $stack' "${state_file}" > "${state_file}.tmp" \
    && mv "${state_file}.tmp" "${state_file}"

  gh_head_facts "feature/x" "${fix_sha_1}" "o/r" | stub_bin gh
  git -C "${repo_dir}" push -q realorigin feature/x

  run "${SCRIPT}" "${repo_dir}" o r 7 "${state_file}"
  [ "${status}" -eq 2 ]
  [[ "${output}" == *"unverified commit(s)"* ]]
}

@test "state-write temps stay alongside state_file while owner-only range temps use TMPDIR" {
  gh_head_facts "feature/x" "${head_sha}" "o/r" | stub_bin gh

  # Wrap the real mktemp: record the requested template, then delegate for real so the script's
  # own read-then-mv flow still works end to end.
  real_mktemp=$(command -v mktemp)
  mktemp_log="${BATS_TEST_TMPDIR}/mktemp.log"
  cat > "${STUB_BIN}/mktemp" <<EOF
#!/usr/bin/env bash
echo "\$*" >> "${mktemp_log}"
exec "${real_mktemp}" "\$@"
EOF
  chmod +x "${STUB_BIN}/mktemp"

  # Point TMPDIR somewhere clearly not the state file's directory, so a regression back to
  # "\${TMPDIR:-/tmp}/push-round-state.XXXXXX" would show up as a mismatch below.
  other_tmpdir="${BATS_TEST_TMPDIR}/elsewhere"
  mkdir -p "${other_tmpdir}"
  TMPDIR="${other_tmpdir}" run "${SCRIPT}" "${repo_dir}" o r 7 "${state_file}" "${fix_sha_1}"
  [ "${status}" -eq 0 ]
  [[ "${output}" == *PUSHED* ]]

  # Atomic state writes stay beside state_file. The range helper's PID/output pair is owner-only
  # scratch under TMPDIR and is removed before the script returns.
  grep -q '/\.push-round-state\.' "${mktemp_log}"
  grep -q '/\.push-round-head\.' "${mktemp_log}"
  grep -q '/copilot-range-cat-file\.' "${mktemp_log}"
  grep -q '/copilot-range-output\.' "${mktemp_log}"
  bad=0
  while IFS= read -r requested_path; do
    [ -n "${requested_path}" ] || continue
    case "${requested_path}" in
      *"/.push-round-"*)
        [ "$(dirname "${requested_path}")" = "$(dirname "${state_file}")" ] || bad=1
        ;;
      *"/copilot-range-"*) [ "$(dirname "${requested_path}")" = "${other_tmpdir}" ] || bad=1 ;;
      *) bad=1 ;;
    esac
  done < "${mktemp_log}"
  [ "${bad}" -eq 0 ]
  assert_matching_files "${other_tmpdir}" 'copilot-range-*' ""
}

@test "planted range temporaries are detected before success and failure cleanup" {
  gh_head_facts "feature/x" "${head_sha}" "o/r" | stub_bin gh
  export TMPDIR="${BATS_TEST_TMPDIR}/range-cleanup"
  mkdir "${TMPDIR}"
  planted_pid="${TMPDIR}/copilot-range-cat-file.control"
  planted_output="${TMPDIR}/copilot-range-output.control"
  real_mktemp=$(command -v mktemp)
  # Return the planted files as the range wrapper's owned temporaries.
  stub_bin mktemp <<EOF
#!/usr/bin/env bash
case "\$1" in
  "${TMPDIR}/copilot-range-cat-file.XXXXXX") printf '%s\n' "${planted_pid}" ;;
  "${TMPDIR}/copilot-range-output.XXXXXX") printf '%s\n' "${planted_output}" ;;
  *) exec "${real_mktemp}" "\$@" ;;
esac
EOF
  failing_git="${BATS_TEST_TMPDIR}/cleanup-failing-git"
  cat >"${failing_git}" <<EOF
#!/usr/bin/env bash
case "\$*" in
  *"cat-file --batch"*) exit 88 ;;
esac
exec "${GIT_BIN}" "\$@"
EOF
  chmod +x "${failing_git}"

  for mode in failure success; do
    : >"${planted_pid}"
    : >"${planted_output}"
    assert_matching_files "${TMPDIR}" 'copilot-range-cat-file.*' "${planted_pid}"
    assert_matching_files "${TMPDIR}" 'copilot-range-output.*' "${planted_output}"
    if [ "${mode}" = failure ]; then
      GIT_BIN="${failing_git}" run "${SCRIPT}" "${repo_dir}" o r 7 "${state_file}" "${fix_sha_1}"
      [ "${status}" -eq 2 ] || { echo "${output}"; false; }
      [[ "${output}" == *"could not derive an intrinsic raw commit range"* ]]
      [ "$(git -C "${remote_dir}" rev-parse refs/heads/feature/x)" = "${head_sha}" ]
    else
      run "${SCRIPT}" "${repo_dir}" o r 7 "${state_file}" "${fix_sha_1}"
      [ "${status}" -eq 0 ] || { echo "${output}"; false; }
      [[ "${output}" == *PUSHED* ]]
      [ "$(git -C "${remote_dir}" rev-parse refs/heads/feature/x)" = "${fix_sha_1}" ]
    fi
    assert_matching_files "${TMPDIR}" 'copilot-range-*' ""
  done
}

@test "an abbreviated confirmed sha is normalized, not reported as a spurious PUSH_FAILED" {
  # Regression: a ledger sha is recorded in abbreviated form,
  # the caller passed it straight into the pushable stack, and the exact-set check compared it
  # against full-length range output -- so a genuinely confirmed commit failed the check.
  gh_head_facts "feature/x" "${head_sha}" "o/r" | stub_bin gh

  short_sha=$(git -C "${repo_dir}" rev-parse --short=7 "${fix_sha_1}")
  [ "${#short_sha}" -eq 7 ]

  run "${SCRIPT}" "${repo_dir}" o r 7 "${state_file}" "${short_sha}"
  [ "${status}" -eq 0 ]
  [[ "${output}" == *PUSHED* ]]
  # The recorded stack must be the full sha, so a later resume matches the full-sha range.
  [ "$(jq -r '.push_stack[0]' "${state_file}")" = "${fix_sha_1}" ]
  [ "$(jq -r '.push_stack | length' "${state_file}")" -eq 1 ]
}

@test "PUSH_FAILED: a confirmed sha this checkout cannot resolve fails loud, never silently dropped" {
  # The strict half of normalization: an unresolvable sha in the caller's own confirmed list means
  # this call was handed a commit that does not exist here. Dropping it would make the set
  # check vacuous, so it must fail rather than normalize past it.
  gh_head_facts "feature/x" "${head_sha}" "o/r" | stub_bin gh

  run "${SCRIPT}" "${repo_dir}" o r 7 "${state_file}" "deadbeefdeadbeefdeadbeefdeadbeefdeadbeef"
  [ "${status}" -eq 2 ]
  [[ "${output}" == *"cannot resolve"* ]]
  [[ "${output}" == *deadbeef* ]]
}

@test "PUSHED also records head_sha, so no caller has to remember to" {
  # head_sha is written here, not by the clerk agent: a close can write
  # push_base/push_stack correctly yet leave head_sha at the previous round's value, silently
  # emptying the orchestrator's session_head..head_sha convergence range.
  jq '.head_sha = "staleoldvaluefromapreviousround0000000000"' "${state_file}" > "${state_file}.tmp" \
    && mv "${state_file}.tmp" "${state_file}"
  gh_head_facts "feature/x" "${head_sha}" "o/r" | stub_bin gh

  run "${SCRIPT}" "${repo_dir}" o r 7 "${state_file}" "${fix_sha_1}"
  [ "${status}" -eq 0 ]
  [ "$(jq -r '.head_sha' "${state_file}")" = "${fix_sha_1}" ]
  # push_base stays the PRE-push remote head, so the pair still recomputes the pushed range.
  [ "$(jq -r '.push_base' "${state_file}")" = "${head_sha}" ]
}

@test "head_sha is NOT written when the push itself fails" {
  # Writing it before the push would claim a remote head that never came to exist.
  jq '.head_sha = "staleoldvaluefromapreviousround0000000000"' "${state_file}" > "${state_file}.tmp" \
    && mv "${state_file}.tmp" "${state_file}"
  gh_head_facts "feature/x" "${head_sha}" "o/r" | stub_bin gh

  # An unconfirmed commit in the range fails the set check before any push is attempted.
  echo three > "${repo_dir}/f.txt"
  git -C "${repo_dir}" commit -q -am "unconfirmed extra commit"

  run "${SCRIPT}" "${repo_dir}" o r 7 "${state_file}" "${fix_sha_1}"
  [ "${status}" -eq 2 ]
  [ "$(jq -r '.head_sha' "${state_file}")" = "staleoldvaluefromapreviousround0000000000" ]
}

@test "PUSH_FAILED: a multi-line git push stderr (rejected hook) still prints as exactly one line" {
  # Pins review-clerk.md's "exactly one line" contract against this script's
  # verbatim PUSH_FAILED detail: a rejecting pre-receive hook makes real git print a multi-line
  # stderr block (a "remote: ..." line per hook echo, plus git's own "To ...", "! [remote
  # rejected]" and "error: failed to push" lines). fail() must flatten that to one stdout line
  # without losing the cause text the hook itself printed.
  cat > "${remote_dir}/hooks/pre-receive" <<'EOF'
#!/usr/bin/env bash
echo "custom policy line one"
echo "custom policy line two mentions THE_ACTUAL_CAUSE right here"
exit 1
EOF
  chmod +x "${remote_dir}/hooks/pre-receive"

  gh_head_facts "feature/x" "${head_sha}" "o/r" | stub_bin gh

  # bats' plain `run` merges stderr into $output (see the note above in this same file at the
  # abbreviated-sha test) -- git's own fetch/push chatter goes to stderr and is itself multi-line,
  # which would make a merged capture fail this assertion regardless of what the script's own
  # stdout looks like. `--separate-stderr` keeps $output as stdout only, so this test measures
  # exactly the promise in this script's header: PUSH_FAILED as one line ON STDOUT.
  run --separate-stderr "${SCRIPT}" "${repo_dir}" o r 7 "${state_file}" "${fix_sha_1}"
  [ "${status}" -eq 2 ]

  # Exactly one line: bats' captured $output has no trailing newline, so a genuinely single-line
  # value contains no embedded newline at all.
  [[ "${output}" != *$'\n'* ]]
  [[ "${output}" == "PUSH_FAILED detail="* ]]
  # The flattening must not be truncation -- the cause from a LATER stderr line must survive.
  [[ "${output}" == *"THE_ACTUAL_CAUSE"* ]]

  [ "$(jq -r '.push_base' "${state_file}")" = "${head_sha}" ]
  [ "$(jq -r '.push_stack[0]' "${state_file}")" = "${fix_sha_1}" ]

  # The push must not have landed.
  remote_head=$(git -C "${remote_dir}" rev-parse refs/heads/feature/x)
  [ "${remote_head}" = "${head_sha}" ]
}

@test "PUSH_FAILED: replacement refs cannot forge the pending authorization range" {
  install_parent_forgery replace "${fix_sha_1}" "${head_sha}"
  gh_head_facts "feature/x" "${head_sha}" "o/r" | stub_bin gh

  run "${SCRIPT}" "${repo_dir}" o r 7 "${state_file}" "${fix_sha_1}" "${forged_side}"
  [ "${status}" -eq 2 ] || { echo "${output}"; false; }
  [[ "${output}" == *PUSH_FAILED* ]]
  [ "$(git -C "${remote_dir}" rev-parse refs/heads/feature/x)" = "${head_sha}" ]
}

@test "PUSH_FAILED: legacy grafts cannot forge the pending authorization range" {
  install_parent_forgery graft "${fix_sha_1}" "${head_sha}"
  gh_head_facts "feature/x" "${head_sha}" "o/r" | stub_bin gh

  run "${SCRIPT}" "${repo_dir}" o r 7 "${state_file}" "${fix_sha_1}" "${forged_side}"
  [ "${status}" -eq 2 ] || { echo "${output}"; false; }
  [[ "${output}" == *PUSH_FAILED* ]]
  [ "$(git -C "${remote_dir}" rev-parse refs/heads/feature/x)" = "${head_sha}" ]
}

@test "PUSH_FAILED: replacement refs cannot forge either ALREADY_PUSHED resume shape" {
  install_parent_forgery replace "${fix_sha_1}" "${head_sha}"
  git -C "${repo_dir}" push -q realorigin feature/x
  gh_head_facts "feature/x" "${fix_sha_1}" "o/r" | stub_bin gh
  forged_stack=$(printf '%s\n%s\n' "${fix_sha_1}" "${forged_side}" | LC_ALL=C sort | jq -R -s 'split("\n")|map(select(length>0))')

  for mode in empty nonempty; do
    echo '{"schema":4,"round":1,"phase":"fixed"}' >"${state_file}"
    jq --arg base "${head_sha}" --argjson stack "${forged_stack}" \
      '.push_base=$base|.push_stack=$stack' "${state_file}" >"${state_file}.tmp" \
      && mv "${state_file}.tmp" "${state_file}"
    if [ "${mode}" = empty ]; then
      run "${SCRIPT}" "${repo_dir}" o r 7 "${state_file}"
    else
      run "${SCRIPT}" "${repo_dir}" o r 7 "${state_file}" "${fix_sha_1}" "${forged_side}"
    fi
    [ "${status}" -eq 2 ] || { echo "${mode}: ${output}"; false; }
    [[ "${output}" != *ALREADY_PUSHED* ]]
  done
}

@test "PUSH_FAILED: legacy grafts cannot forge either ALREADY_PUSHED resume shape" {
  install_parent_forgery graft "${fix_sha_1}" "${head_sha}"
  git -C "${repo_dir}" push -q realorigin feature/x
  gh_head_facts "feature/x" "${fix_sha_1}" "o/r" | stub_bin gh
  forged_stack=$(printf '%s\n%s\n' "${fix_sha_1}" "${forged_side}" | LC_ALL=C sort | jq -R -s 'split("\n")|map(select(length>0))')

  for mode in empty nonempty; do
    echo '{"schema":4,"round":1,"phase":"fixed"}' >"${state_file}"
    jq --arg base "${head_sha}" --argjson stack "${forged_stack}" \
      '.push_base=$base|.push_stack=$stack' "${state_file}" >"${state_file}.tmp" \
      && mv "${state_file}.tmp" "${state_file}"
    if [ "${mode}" = empty ]; then
      run "${SCRIPT}" "${repo_dir}" o r 7 "${state_file}"
    else
      run "${SCRIPT}" "${repo_dir}" o r 7 "${state_file}" "${fix_sha_1}" "${forged_side}"
    fi
    [ "${status}" -eq 2 ] || { echo "${mode}: ${output}"; false; }
    [[ "${output}" != *ALREADY_PUSHED* ]]
  done
}

@test "PUSH_FAILED: range-helper failure is not treated as an empty pending range" {
  gh_head_facts "feature/x" "${head_sha}" "o/r" | stub_bin gh
  redirect_git="${GIT_BIN}"
  failing_git="${BATS_TEST_TMPDIR}/failing-range-git"
  cat >"${failing_git}" <<EOF
#!/usr/bin/env bash
case "\$*" in
  *"cat-file --batch"*) exit 88 ;;
esac
exec "${redirect_git}" "\$@"
EOF
  chmod +x "${failing_git}"

  GIT_BIN="${failing_git}" run "${SCRIPT}" "${repo_dir}" o r 7 "${state_file}" "${fix_sha_1}"
  [ "${status}" -eq 2 ] || { echo "${output}"; false; }
  [[ "${output}" == *PUSH_FAILED* ]]
  [ "$(git -C "${remote_dir}" rev-parse refs/heads/feature/x)" = "${head_sha}" ]
}

@test "raw range wrapper clears a successful result before a later helper failure" {
  wrapper="${BATS_TEST_TMPDIR}/push-raw-range.sh"
  awk 'BEGIN { copy=0 } /^RAW_RANGE=""$/ { copy=1 } copy { print } copy && /^}$/ { exit }' \
    "${SCRIPT}" >"${wrapper}"
  # shellcheck source=/dev/null
  . "${wrapper}"

  count_file="${BATS_TEST_TMPDIR}/push-range-count"
  fake_helper="${BATS_TEST_TMPDIR}/push-range-helper"
  first="1111111111111111111111111111111111111111"
  cat >"${fake_helper}" <<EOF
#!/usr/bin/env bash
n=0
[ ! -f "${count_file}" ] || n=\$(cat "${count_file}")
n=\$((n + 1))
printf '%s\n' "\${n}" >"${count_file}"
: >"\$5"
if [ "\${n}" -eq 1 ]; then
  printf '%s\n' "${first}" >"\$6"
  exit 0
fi
exit 42
EOF
  chmod +x "${fake_helper}"
  range_helper="${fake_helper}"
  repo_path="${repo_dir}"
  range_pid_file=""
  range_output_file=""

  raw_range "${head_sha}" "${fix_sha_1}"
  [ "${RAW_RANGE}" = "${first}" ]
  if raw_range "${head_sha}" "${fix_sha_1}"; then
    echo "second helper failure was accepted"
    false
  fi
  [ -z "${RAW_RANGE}" ]
  rm -f -- "${range_pid_file}" "${range_output_file}"
}

@test "PUSH_FAILED: a symbolic-ref confirmed input is rejected" {
  gh_head_facts "feature/x" "${head_sha}" "o/r" | stub_bin gh

  run "${SCRIPT}" "${repo_dir}" o r 7 "${state_file}" HEAD
  [ "${status}" -eq 2 ] || { echo "${output}"; false; }
  [[ "${output}" == *"cannot resolve"* ]]
  [ "$(git -C "${remote_dir}" rev-parse refs/heads/feature/x)" = "${head_sha}" ]
}

@test "PUSHED: irrelevant replacement and graft metadata cannot alter a normal intrinsic range" {
  tree=$(git -C "${repo_dir}" rev-parse 'HEAD^{tree}')
  unrelated=$(printf 'unrelated\n' | git -C "${repo_dir}" commit-tree "${tree}")
  replacement=$(printf 'replacement\n' | git -C "${repo_dir}" commit-tree "${tree}")
  git -C "${repo_dir}" replace "${unrelated}" "${replacement}"
  printf '%s\n' "${unrelated}" >"${repo_dir}/.git/info/grafts"
  gh_head_facts "feature/x" "${head_sha}" "o/r" | stub_bin gh

  run "${SCRIPT}" "${repo_dir}" o r 7 "${state_file}" "${fix_sha_1}"
  [ "${status}" -eq 0 ] || { echo "${output}"; false; }
  [[ "${output}" == *PUSHED* ]]
  [ "$(jq -r '.push_stack[0]' "${state_file}")" = "${fix_sha_1}" ]
}

# --- state-file shape, read side and install side ------------------------------------
#
# The read-side guard runs BEFORE the push, so every case here also asserts the remote never moved:
# refusing after a push has landed would be the failure mode the guard exists to prevent, not a fix
# for it. `gh` is stubbed as usual; the push machinery is real.

@test "PUSH_FAILED: a null-root state file is refused before the push, not rebuilt after it" {
  # A write after the push would leave the state file as exactly {push_base, push_stack, head_sha}:
  # `.field = value` constructs a fresh object out of a null root, so baseline/round/phase/
  # session_head and the whole ledger would be discarded after the commits land.
  gh_head_facts "feature/x" "${head_sha}" "o/r" | stub_bin gh
  printf 'null' > "${state_file}"
  before="${BATS_TEST_TMPDIR}/before.json"
  cp "${state_file}" "${before}"
  remote_before=$(git -C "${remote_dir}" rev-parse refs/heads/feature/x)

  run "${SCRIPT}" "${repo_dir}" o r 7 "${state_file}" "${fix_sha_1}"
  [ "${status}" -eq 2 ]
  [[ "${output}" == PUSH_FAILED* ]]
  [[ "${output}" == *"single JSON object"* ]]
  cmp "${before}" "${state_file}"
  [ "$(git -C "${remote_dir}" rev-parse refs/heads/feature/x)" = "${remote_before}" ]
}

@test "PUSH_FAILED: an empty state file is refused before the push and stays 0 bytes" {
  # `jq empty` exits 0 here, and a jq write over an empty file emits nothing, so `mv` would install
  # the empty temp.
  gh_head_facts "feature/x" "${head_sha}" "o/r" | stub_bin gh
  : > "${state_file}"
  remote_before=$(git -C "${remote_dir}" rev-parse refs/heads/feature/x)

  run "${SCRIPT}" "${repo_dir}" o r 7 "${state_file}" "${fix_sha_1}"
  [ "${status}" -eq 2 ]
  [[ "${output}" == PUSH_FAILED* ]]
  [ ! -s "${state_file}" ]
  [ "$(git -C "${remote_dir}" rev-parse refs/heads/feature/x)" = "${remote_before}" ]
}

@test "PUSH_FAILED: a non-object root, two documents and truncated JSON are all refused" {
  for root in '[1,2]' '"s"' '42' '{"schema":4} {"schema":4}' '{"schema": '; do
    gh_head_facts "feature/x" "${head_sha}" "o/r" | stub_bin gh
    printf '%s' "${root}" > "${state_file}"
    before="${BATS_TEST_TMPDIR}/before.json"
    cp "${state_file}" "${before}"
    remote_before=$(git -C "${remote_dir}" rev-parse refs/heads/feature/x)

    run "${SCRIPT}" "${repo_dir}" o r 7 "${state_file}" "${fix_sha_1}"
    [ "${status}" -eq 2 ]
    [[ "${output}" == PUSH_FAILED* ]]
    cmp "${before}" "${state_file}"
    [ "$(git -C "${remote_dir}" rev-parse refs/heads/feature/x)" = "${remote_before}" ]
  done
}

@test "a state file with no ledger is still accepted -- this script never reads one" {
  # The half that must NOT tighten. The guard is root-object only on purpose: requiring `ledger` here
  # would refuse a file that is readable for push_base, push_stack, and head_sha.
  gh_head_facts "feature/x" "${head_sha}" "o/r" | stub_bin gh
  printf '{"schema":4,"round":1,"phase":"fixed"}' > "${state_file}"

  run "${SCRIPT}" "${repo_dir}" o r 7 "${state_file}" "${fix_sha_1}"
  [ "${status}" -eq 0 ] || { echo "${output}"; false; }
  [[ "${output}" == *PUSHED* ]]
  [ "$(jq -r '.head_sha' "${state_file}")" = "${fix_sha_1}" ]
}

@test "PUSH_FAILED: an empty producer cannot install push_base/push_stack, and no push happens" {
  # This write is the one BEFORE the push. Stub jq so only that filter exits 0 with no output; every
  # other jq call, including the root guard and this check, passes through to the real jq.
  gh_head_facts "feature/x" "${head_sha}" "o/r" | stub_bin gh
  real_jq="$(command -v jq)"
  stub_bin jq <<EOF
#!/usr/bin/env bash
real_jq="${real_jq}"
for a in "\$@"; do
  case "\$a" in
    *'.push_base = \$base'*) exit 0 ;;
  esac
done
exec "\${real_jq}" "\$@"
EOF
  before="${BATS_TEST_TMPDIR}/before.json"
  cp "${state_file}" "${before}"
  remote_before=$(git -C "${remote_dir}" rev-parse refs/heads/feature/x)

  run "${SCRIPT}" "${repo_dir}" o r 7 "${state_file}" "${fix_sha_1}"
  [ "${status}" -eq 2 ]
  [[ "${output}" == *"push_base/push_stack write produced an invalid or empty state file"* ]]
  # push_base/push_stack never installed, so the state file is byte-identical.
  cmp "${before}" "${state_file}"
  [ "$(git -C "${remote_dir}" rev-parse refs/heads/feature/x)" = "${remote_before}" ]
}

@test "PUSH_FAILED: an empty producer cannot install head_sha, and the state file survives the push" {
  # This write is the one AFTER the push, so the push DOES land here -- that is the honest shape of
  # the failure. What the guard buys is that the state file still holds push_base/push_stack, so the
  # round remains resumable, rather than being replaced by a 0-byte file with the commits on the
  # remote and no record of them.
  gh_head_facts "feature/x" "${head_sha}" "o/r" | stub_bin gh
  real_jq="$(command -v jq)"
  stub_bin jq <<EOF
#!/usr/bin/env bash
real_jq="${real_jq}"
for a in "\$@"; do
  case "\$a" in
    *'.head_sha = \$head'*) exit 0 ;;
  esac
done
exec "\${real_jq}" "\$@"
EOF
  run "${SCRIPT}" "${repo_dir}" o r 7 "${state_file}" "${fix_sha_1}"
  [ "${status}" -eq 2 ]
  [[ "${output}" == *"head_sha write produced an invalid or empty state file"* ]]
  [ -s "${state_file}" ]
  [ "$(jq -r '.push_base' "${state_file}")" = "${head_sha}" ]
  [ "$(jq -r '.push_stack[0]' "${state_file}")" = "${fix_sha_1}" ]
  # The push itself did land -- head_sha's write is after it by design.
  [ "$(git -C "${remote_dir}" rev-parse refs/heads/feature/x)" = "${fix_sha_1}" ]
}

@test "PUSH_FAILED: push_base == head_sha means the recorded push introduced nothing, so nothing is confirmed-landed" {
  # Ancestry only says a confirmed commit is
  # somewhere in remote history; it does not say THIS round's push put it there. With the range
  # empty, the extra-commit check passes vacuously while every confirmed sha still satisfies
  # --is-ancestor from an earlier round, so ancestry alone reads the round as a clean resume.
  jq --arg base "${fix_sha_1}" --argjson stack "[\"${fix_sha_1}\"]" \
    '.push_base = $base | .push_stack = $stack' "${state_file}" > "${state_file}.tmp" \
    && mv "${state_file}.tmp" "${state_file}"

  gh_head_facts "feature/x" "${fix_sha_1}" "o/r" | stub_bin gh
  git -C "${repo_dir}" push -q realorigin feature/x

  run "${SCRIPT}" "${repo_dir}" o r 7 "${state_file}" "${fix_sha_1}"
  [ "${status}" -eq 2 ]
  [[ "${output}" == *"not in the range this push introduced"* ]]
  [[ "${output}" == *"${fix_sha_1}"* ]]
  [ "$(jq -r '.head_sha // "unset"' "${state_file}")" = "unset" ]
}

@test "PUSH_FAILED: the remote moving between the API read and the fetch fails closed" {
  # The head facts come from the API at the top of the script; the fetch happens further down. A
  # push landing in between leaves `head_sha` naming A while the branch holds B, and every range
  # below would then be computed against A -- ALREADY_PUSHED on a remote carrying commits nobody
  # confirmed. The fetch result is compared against the API value now.
  #
  # Built by telling the stub the head is the base commit while the branch already carries
  # fix_sha_1: exactly "the API answered before the push landed".
  git -C "${repo_dir}" push -q realorigin feature/x
  gh_head_facts "feature/x" "${head_sha}" "o/r" | stub_bin gh

  run "${SCRIPT}" "${repo_dir}" o r 7 "${state_file}" "${fix_sha_1}"
  [ "${status}" -eq 2 ] || { echo "${output}"; false; }
  [[ "${output}" == *"the remote moved between the two reads"* ]]
  [[ "${output}" == *"${fix_sha_1}"* ]]
  [ "$(jq -r '.head_sha // "unset"' "${state_file}")" = "unset" ]
}

@test "PUSH_FAILED: a push_stack sha that left the landed range is caught too, not just a confirmed one" {
  # The reverse comparison must run against `authorized` (confirmed union push_stack), as the
  # forward one does. A commit this script itself recorded as pushed can vanish from
  # push_base..head_sha -- a force-push that rewound the branch -- and with the current call's own
  # confirmed sha still in range, a reverse check against `confirmed` alone comes up empty and
  # blesses the round ALREADY_PUSHED.
  #
  # Built as that rewind: fix_sha_1 was pushed and recorded, the branch went back to base, and a
  # different commit was pushed in its place. fix_sha_1 still resolves in this checkout, so this is
  # the disappearance the check can actually see -- not a sha that merely stopped resolving.
  git -C "${repo_dir}" reset -q --hard "${head_sha}"
  echo three > "${repo_dir}/f.txt"
  git -C "${repo_dir}" commit -q -am "the commit that replaced it"
  fix_sha_2=$(git -C "${repo_dir}" rev-parse HEAD)
  git -C "${repo_dir}" rev-parse --verify --quiet "${fix_sha_1}^{commit}" >/dev/null

  jq --arg base "${head_sha}" --argjson stack "[\"${fix_sha_1}\"]" \
    '.push_base = $base | .push_stack = $stack' "${state_file}" > "${state_file}.tmp" \
    && mv "${state_file}.tmp" "${state_file}"

  gh_head_facts "feature/x" "${fix_sha_2}" "o/r" | stub_bin gh
  git -C "${repo_dir}" push -q -f realorigin feature/x

  run "${SCRIPT}" "${repo_dir}" o r 7 "${state_file}" "${fix_sha_2}"
  [ "${status}" -eq 2 ] || { echo "${output}"; false; }
  [[ "${output}" == *"not in the range this push introduced"* ]]
  [[ "${output}" == *"${fix_sha_1}"* ]]
  [ "$(jq -r '.head_sha // "unset"' "${state_file}")" = "unset" ]
}

@test "PUSH_FAILED: a confirmed sha on the remote but below push_base is not this round's push either" {
  # Same rule, the realistic shape: the sha is an ancestor of head_sha, but from a PREVIOUS
  # round's push, so it is not in push_base..head_sha.
  echo three > "${repo_dir}/f.txt"
  git -C "${repo_dir}" commit -q -am "round fix commit 2"
  fix_sha_2=$(git -C "${repo_dir}" rev-parse HEAD)

  # push_base is fix_sha_1, so the range holds only fix_sha_2 -- yet fix_sha_1 is confirmed.
  jq --arg base "${fix_sha_1}" --argjson stack "[\"${fix_sha_2}\"]" \
    '.push_base = $base | .push_stack = $stack' "${state_file}" > "${state_file}.tmp" \
    && mv "${state_file}.tmp" "${state_file}"

  gh_head_facts "feature/x" "${fix_sha_2}" "o/r" | stub_bin gh
  git -C "${repo_dir}" push -q realorigin feature/x

  run "${SCRIPT}" "${repo_dir}" o r 7 "${state_file}" "${fix_sha_1}" "${fix_sha_2}"
  [ "${status}" -eq 2 ]
  [[ "${output}" == *"not in the range this push introduced"* ]]
  [[ "${output}" == *"${fix_sha_1}"* ]]
}

# --- helpers --------------------------------------------------------

gh_head_facts_failing() {
  cat <<'EOF'
#!/usr/bin/env bash
echo 'error connecting to api.github.com: x509: certificate signed by unknown authority' >&2
exit 1
EOF
}

gh_recording() {  # <calls-file>: every call is recorded and rejected, so any call is a finding
  cat <<EOF
#!/usr/bin/env bash
printf '%s\n' "\$*" >>'$1'
exit 9
EOF
}

# --- argument shape ------------------------------------------------------------------------------

@test "a --dispatch-id option is not an option: it is taken as <repo-path> and fails" {
  run --separate-stderr "${SCRIPT}" --dispatch-id
  [ "${status}" -ne 0 ]
}
