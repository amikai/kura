#!/usr/bin/env bats
# Controls for pushable-stack.sh, which derives the clerk's `<confirmed-sha ...>` list from the
# ledger and from git so the orchestrator never types one.
#
# The control that matters most is "a ledger sha git cannot resolve is a hard error": a fabricated
# sha must stop here, not reach push-round.sh. Every other test here guards a way the derivation
# could go quietly wrong instead.

SCRIPT="${BATS_TEST_DIRNAME}/../pushable-stack.sh"

# A scratch repo with five commits, and a state file naming them. `c1` is the push base.
setup() {
  REPO="${BATS_TEST_TMPDIR}/repo"
  mkdir -p "${REPO}"
  cd "${REPO}" || exit 9
  git init -q .
  git config user.email t@example.com
  git config user.name t
  for n in 1 2 3 4 5; do
    echo "$n" > "f${n}"
    git add -A
    git commit -qm "c${n}"
    eval "C${n}=\$(git rev-parse HEAD)"
  done
  STATE="${BATS_TEST_TMPDIR}/state.json"
}

# write_state <jq-filter> -- start from a minimal valid shape and apply the test's own edits.
write_state() {
  jq -n --arg base "${C1}" --argjson round 2 \
    '{round: $round, head_sha: $base, ledger: [], extra_commits: []}' \
    | jq "$1" > "${STATE}"
}

@test "a proceeding row's commits are emitted, pending-filtered, duplicates preserved" {
  # c2 addresses two comments, so it appears in two rows and must appear twice -- push-round.sh
  # sorts with `sort -u`, and SKILL.md's stack rule says not to hand-dedupe.
  write_state "$(cat <<JQ
.ledger = [
  {comment_id: "a", round: 2, commits: ["${C2}"], challenger: [{commit: "${C2}", verdict: "CONFIRMED"}]},
  {comment_id: "b", round: 2, commits: ["${C2}"], challenger: [{commit: "${C2}", verdict: "CONFIRMED"}]},
  {comment_id: "c", round: 2, commits: ["${C3}"], challenger: [{commit: "${C3}", verdict: "CONFIRMED"}]}
]
JQ
)"
  run bash "${SCRIPT}" "${REPO}" "${STATE}"
  [ "${status}" -eq 0 ] || { echo "${output}"; false; }
  [[ "${output}" == *"count=3"* ]]
  [ "$(printf '%s\n' "${output}" | grep -cxF "${C2}")" -eq 2 ]
  [ "$(printf '%s\n' "${output}" | grep -cxF "${C3}")" -eq 1 ]
}

@test "a ledger sha git cannot resolve is a hard error, never a silent skip" {
  # THE control. A fabricated 40-character sha is indistinguishable from a real one by eye; the
  # only thing that can tell them apart is git, and this is where it is asked. Skipping it here
  # would hand the clerk a short stack and move the failure into push-round.sh.
  fake="3783b60d0ac0f7e04dbeaee1fd0d09b1ac0f4e63"
  write_state "$(cat <<JQ
.ledger = [
  {comment_id: "a", round: 2, commits: ["${fake}"], challenger: [{commit: "${fake}", verdict: "CONFIRMED"}]}
]
JQ
)"
  run bash "${SCRIPT}" "${REPO}" "${STATE}"
  [ "${status}" -eq 2 ]
  [[ "${output}" == *"PUSHABLE_STACK_ERROR="* ]]
  [[ "${output}" == *"${fake}"* ]]
  [[ "${output}" == *"do NOT hand a dispatch a corrected value"* ]]
  # And nothing that looks like a usable stack came out alongside the error.
  [[ "${output}" != *"PUSHABLE_STACK round="* ]]
}

@test "an abbreviated commits entry still matches its full-length challenger verdict" {
  # `ledgerRow.commits` accepts ^[0-9a-f]{4,40}$, and record-challenger.sh normalises every sha it
  # writes into `challenger[].commit` to full length. Comparing the two as strings would make a
  # legitimately-abbreviated row fail to match its own CONFIRMED verdict: the stack would come out
  # short with exit 0 -- a silent wrong answer from the one place whose contract is that an
  # unaccountable sha is a hard error.
  short="${C2:0:8}"
  write_state "$(cat <<JQ
.ledger = [
  {comment_id: "a", round: 2, commits: ["${short}"],
   challenger: [{commit: "${C2}", verdict: "CONFIRMED"}]}
]
JQ
)"
  run bash "${SCRIPT}" "${REPO}" "${STATE}"
  [ "${status}" -eq 0 ] || { echo "${output}"; false; }
  [[ "${output}" == *"count=1"* ]]
  # Emitted at full length after shared commit-object resolution.
  [[ "${output}" == *"${C2}"* ]]
}

@test "an abbreviated extra_commits sha matches its verdict too" {
  # Not the same defect as the ledger half: this path must compare the challenger commit with
  # the entry's sha, or the entry's latest verdict counts whatever commit that entry names.
  # So this path is strict, not loose: an entry whose challenger entry names a different commit, or
  # none, does not proceed. That is the intended reading of the proceeds derivation, and
  # push-round.sh fails loud either way.
  write_state "$(cat <<JQ
.extra_commits = [
  {sha: "${C2:0:8}", round: 2, challenger: [{commit: "${C2}", verdict: "CONFIRMED"}]}
]
JQ
)"
  run bash "${SCRIPT}" "${REPO}" "${STATE}"
  [ "${status}" -eq 0 ] || { echo "${output}"; false; }
  [[ "${output}" == *"count=1"* ]]
  [[ "${output}" == *"${C2}"* ]]
}

@test "a row whose latest verdict is REFUTED contributes nothing" {
  write_state "$(cat <<JQ
.ledger = [
  {comment_id: "a", round: 2, commits: ["${C2}"], challenger: [{commit: "${C2}", verdict: "REFUTED"}]},
  {comment_id: "b", round: 2, commits: ["${C3}"], challenger: [{commit: "${C3}", verdict: "CONFIRMED"}]}
]
JQ
)"
  run bash "${SCRIPT}" "${REPO}" "${STATE}"
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"count=1"* ]]
  [[ "${output}" == *"${C3}"* ]]
  [[ "${output}" != *"${C2}"* ]]
}

@test "a superseded REFUTED sha rides along when its row proceeds" {
  # never-amend keeps the refuted commit in the pushable range, and git cannot push the rework
  # without it. The proceeds derivation reads the LATEST entry for the MOST RECENT commit only.
  write_state "$(cat <<JQ
.ledger = [
  {comment_id: "a", round: 2, commits: ["${C2}", "${C3}"],
   challenger: [{commit: "${C2}", verdict: "REFUTED"}, {commit: "${C3}", verdict: "CONFIRMED"}]}
]
JQ
)"
  run bash "${SCRIPT}" "${REPO}" "${STATE}"
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"count=2"* ]]
  [[ "${output}" == *"${C2}"* ]]
  [[ "${output}" == *"${C3}"* ]]
}

@test "a sha already reachable from the push base is filtered out" {
  # c1 IS the base, so it is not in `base..HEAD` and must not be offered -- push-round.sh would
  # report it as "confirmed commit(s) missing from push range".
  write_state "$(cat <<JQ
.ledger = [
  {comment_id: "a", round: 2, commits: ["${C1}"], challenger: [{commit: "${C1}", verdict: "CONFIRMED"}]},
  {comment_id: "b", round: 2, commits: ["${C2}"], challenger: [{commit: "${C2}", verdict: "CONFIRMED"}]}
]
JQ
)"
  run bash "${SCRIPT}" "${REPO}" "${STATE}"
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"count=1"* ]]
  [[ "${output}" == *"${C2}"* ]]
}

@test "an empty stack is a legitimate result, not an error" {
  # A round of pure push-backs, or a resume whose push already landed. Reading this as a failure
  # would break the one shape push-round.sh has a whole branch for.
  write_state '.ledger = []'
  run bash "${SCRIPT}" "${REPO}" "${STATE}"
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"count=0"* ]]
  [[ "${output}" == *"OVERRIDE_MARKER count=0"* ]]
}

@test "extra_commits join the stack for this round only" {
  write_state "$(cat <<JQ
.extra_commits = [
  {sha: "${C2}", round: 2, challenger: [{commit: "${C2}", verdict: "CONFIRMED"}]},
  {sha: "${C3}", round: 1, challenger: [{commit: "${C3}", verdict: "CONFIRMED"}]},
  {sha: "${C4}", round: 2, challenger: [{commit: "${C4}", verdict: "REFUTED"}]}
]
JQ
)"
  run bash "${SCRIPT}" "${REPO}" "${STATE}"
  [ "${status}" -eq 0 ]
  stack=$(printf '%s\n' "${output}" | sed -n '/^PUSHABLE_STACK /,/^OVERRIDE_MARKER /p')
  [[ "${stack}" == *"count=1"* ]]
  [[ "${stack}" == *"${C2}"* ]]
  [[ "${stack}" != *"${C3}"* ]]
  [[ "${stack}" != *"${C4}"* ]]
  # C3 belongs to a different round entirely, so it is not even a candidate FOR exclusion -- it
  # never reaches EXCLUDED_EXTRA_COMMITS any more than it reaches the stack. C4 IS this round's,
  # own verdict REFUTED and superseded by nothing, so it is correctly excluded -- and, unlike
  # before, now reported rather than silently dropped.
  [[ "${output}" == *"EXCLUDED_EXTRA_COMMITS count=1"* ]]
  excluded_section=$(printf '%s\n' "${output}" | sed -n '/^EXCLUDED_EXTRA_COMMITS /,$p')
  [[ "${excluded_section}" == *"${C4}"* ]]
  [[ "${excluded_section}" != *"${C3}"* ]]
}

@test "risk_override shas are reported separately, not folded into the stack" {
  # The clerk takes them as a distinct input; folding them in would let an override ride as if the
  # challenger had confirmed it.
  write_state "$(cat <<JQ
.ledger = [
  {comment_id: "a", round: 2, commits: ["${C2}"], challenger: [{commit: "${C2}", verdict: "REFUTED"}],
   risk_override: ["${C2}"]},
  {comment_id: "b", round: 2, commits: ["${C3}"], challenger: [{commit: "${C3}", verdict: "CONFIRMED"}]}
]
JQ
)"
  run bash "${SCRIPT}" "${REPO}" "${STATE}"
  [ "${status}" -eq 0 ]
  stack=$(printf '%s\n' "${output}" | sed -n '/^PUSHABLE_STACK /,/^OVERRIDE_MARKER /p')
  [[ "${stack}" == *"${C3}"* ]]
  [[ "${stack}" != *"${C2}"* ]]
  [[ "${output}" == *"OVERRIDE_MARKER count=1"* ]]
  [ "$(printf '%s\n' "${output}" | sed -n '/^OVERRIDE_MARKER /,$p' | grep -cxF "${C2}")" -eq 1 ]
}

@test "strict object identity: a hex-shaped risk_override ref is refused" {
  [ -z "$(git rev-parse --disambiguate=deadbeef)" ]
  git branch deadbeef "${C2}"
  write_state '.ledger = [{comment_id: "a", risk_override: ["deadbeef"]}]'

  run bash "${SCRIPT}" "${REPO}" "${STATE}"
  [ "${status}" -eq 2 ] || { echo "status=${status}: ${output}"; false; }
  [[ "${output}" == PUSHABLE_STACK_ERROR=*risk_override*deadbeef* ]]
  [[ "${output}" == *"no object"* ]]
  [[ "${output}" != *"OVERRIDE_MARKER"* ]]
}

@test "strict object identity: an annotated risk_override tag ID is refused" {
  git tag -a authorized-tag -m "not a commit ID" "${C2}"
  tag_obj=$(git rev-parse authorized-tag)
  [ "$(git cat-file -t "${tag_obj}")" = tag ]
  write_state ".ledger = [{comment_id: \"a\", risk_override: [\"${tag_obj}\"]}]"

  run bash "${SCRIPT}" "${REPO}" "${STATE}"
  [ "${status}" -eq 2 ] || { echo "status=${status}: ${output}"; false; }
  [[ "${output}" == PUSHABLE_STACK_ERROR=*risk_override*"${tag_obj}"* ]]
  [[ "${output}" == *"not a commit"*"tag"* ]]
  [[ "${output}" != *"OVERRIDE_MARKER"* ]]
}

write_sha_source() { # <ledger|extra|excluded|override|base> <sha>
  local source="$1" sha="$2"
  case "${source}" in
    ledger)
      write_state ".ledger = [{commits: [\"${sha}\"], challenger: [{commit: \"${sha}\", verdict: \"CONFIRMED\"}]}]" ;;
    extra)
      write_state ".extra_commits = [{sha: \"${sha}\", round: 2, challenger: [{commit: \"${sha}\", verdict: \"CONFIRMED\"}]}]" ;;
    excluded)
      write_state ".extra_commits = [{sha: \"${sha}\", round: 2}]" ;;
    override)
      write_state ".ledger = [{risk_override: [\"${sha}\"]}]" ;;
    base)
      write_state ".head_sha = \"${sha}\"" ;;
  esac
}

assert_identity_error() { # <source> <sha> <diagnostic>
  write_sha_source "$1" "$2"
  cp "${STATE}" "${STATE}.before"
  run bash "${SCRIPT}" "${REPO}" "${STATE}"
  [ "${status}" -eq 2 ] || { echo "$1 $2: status=${status}: ${output}"; false; }
  [[ "${output}" == PUSHABLE_STACK_ERROR=*"$2"* ]] || { echo "${output}"; false; }
  [[ "${output}" == *"$3"* ]] || { echo "${output}"; false; }
  [ "${#lines[@]}" -eq 1 ]
  [[ "${output}" != *"PUSHABLE_STACK round="* ]]
  [[ "${output}" != *"OVERRIDE_MARKER count="* ]]
  [[ "${output}" != *"EXCLUDED_EXTRA_COMMITS count="* ]]
  cmp "${STATE}.before" "${STATE}"
}

@test "all emitted SHA sources refuse a hex ref and revision expressions" {
  [ -z "$(git rev-parse --disambiguate=deadbeef)" ]
  git branch deadbeef "${C2}"
  for source in ledger extra excluded override; do
    assert_identity_error "${source}" deadbeef "no object"
    for bad in HEAD 'HEAD~1' 'abc' 'deadbeefdeadbeefdeadbeefdeadbeefdeadbeefdeadb'; do
      assert_identity_error "${source}" "${bad}" "4-40 hex"
    done
  done
}

@test "all emitted SHA sources and head_sha refuse intrinsic blobs trees and tags" {
  blob=$(git rev-parse HEAD:f1)
  tree=$(git rev-parse 'HEAD^{tree}')
  git tag -a not-a-commit -m "tag object" "${C2}"
  tag_obj=$(git rev-parse not-a-commit)
  for source in ledger extra excluded override base; do
    for object in "${blob}" "${tree}" "${tag_obj}"; do
      assert_identity_error "${source}" "${object}" "not a commit"
    done
  done
}

@test "all emitted SHA sources and head_sha ignore replace refs for intrinsic type" {
  blob=$(git rev-parse HEAD:f1)
  git replace -f "${blob}" "${C2}"
  [ "$(git cat-file -t "${blob}")" = commit ]
  [ "$(git --no-replace-objects cat-file -t "${blob}")" = blob ]
  for source in ledger extra excluded override base; do
    assert_identity_error "${source}" "${blob}" "it is a blob"
  done
}

@test "head_sha must itself name a full commit object, never a hex ref or abbreviation" {
  fake=deadbeefdeadbeefdeadbeefdeadbeefdeadbeef
  [ -z "$(git rev-parse --disambiguate="${fake}")" ]
  git update-ref "refs/heads/${fake}" "${C1}"
  assert_identity_error base "${fake}" "no object"
  write_sha_source base "${C1:0:8}"
  run bash "${SCRIPT}" "${REPO}" "${STATE}"
  [ "${status}" -eq 2 ]
  [[ "${output}" == *"no usable head_sha"* ]]
}

@test "a real ambiguous prefix is refused across all emitted sources even with one commit match" {
  # Mine only the colliding blob, not thousands of stored objects. A commit type hint must not
  # select C2 when another intrinsic object shares the same supported four-character prefix.
  blob=$(python3 - "${REPO}" "${C2:0:4}" <<'PY'
import hashlib
import subprocess
import sys

repo, prefix = sys.argv[1:]
for nonce in range(2000000):
    data = f"strict-sha-collision-{nonce}".encode()
    oid = hashlib.sha1(b"blob " + str(len(data)).encode() + b"\0" + data).hexdigest()
    if oid.startswith(prefix):
        stored = subprocess.check_output(["git", "-C", repo, "hash-object", "-w", "--stdin"], input=data).decode().strip()
        assert stored == oid
        print(oid)
        break
else:
    raise SystemExit("no collision found within fixture bound")
PY
)
  [ "$(git cat-file -t "${blob}")" = blob ]
  matches=$(git rev-parse --disambiguate="${C2:0:4}")
  [[ "${matches}" == *"${C2}"* ]]
  [[ "${matches}" == *"${blob}"* ]]
  for source in ledger extra excluded override; do
    assert_identity_error "${source}" "${C2:0:4}" "ambiguous"
  done
}

@test "full and unique short IDs preserve exact stack order duplicates and override separation" {
  for form in full short; do
    if [ "${form}" = short ]; then
      c2=$(git rev-parse --short=4 "${C2}")
      c3=$(git rev-parse --short=4 "${C3}")
      c4=$(git rev-parse --short=4 "${C4}")
      c5=$(git rev-parse --short=4 "${C5}")
    else
      c2="${C2}"; c3="${C3}"; c4="${C4}"; c5="${C5}"
    fi
    write_state ".ledger = [
      {commits: [\"${C1}\", \"${c2}\"], challenger: [{commit: \"${C2}\", verdict: \"CONFIRMED\"}]},
      {commits: [\"${c2}\"], challenger: [{commit: \"${C2}\", verdict: \"CONFIRMED\"}]},
      {commits: [\"${c4}\"], challenger: [{commit: \"${C4}\", verdict: \"REFUTED\"}], risk_override: [\"${C1}\", \"${c4}\"]}
    ] | .extra_commits = [
      {sha: \"${c3}\", round: 2, challenger: [{commit: \"${C3}\", verdict: \"CONFIRMED\"}]},
      {sha: \"${c5}\", round: 2}
    ]"
    run bash "${SCRIPT}" "${REPO}" "${STATE}"
    [ "${status}" -eq 0 ] || { echo "${form}: ${output}"; false; }
    expected="$(printf 'PUSHABLE_STACK round=2 base=%s count=3\n%s\n%s\n%s\nOVERRIDE_MARKER count=1\n%s\nEXCLUDED_EXTRA_COMMITS count=1\n%s' "${C1}" "${C2}" "${C2}" "${C3}" "${C4}" "${C5}")"
    [ "${output}" = "${expected}" ] || { echo "${form}: ${output}"; false; }
  done
}

@test "missing or null head_sha is refused without a trigger fallback" {
  for filter in 'del(.head_sha)' '.head_sha = null'; do
    write_state "${filter}"
    run bash "${SCRIPT}" "${REPO}" "${STATE}"
    [ "${status}" -eq 2 ]
    [[ "${output}" == *"no usable head_sha"* ]]
  done
}

@test "an invalid empty head_sha is refused" {
  write_state '.head_sha = ""'

  run bash "${SCRIPT}" "${REPO}" "${STATE}"

  [ "${status}" -eq 2 ]
  [[ "${output}" == *"no usable head_sha"* ]]
}

@test "a REFUTED extra_commits entry superseded by a CONFIRMED rework proceeds too (issue #92)" {
  # A four-REFUTED-then-CONFIRMED
  # rework chain must not report count=2 against six commits actually pending,
  # which happens when proceeds_extra judges each entry on its OWN latest verdict alone. Both shas
  # here must reach the stack -- git cannot push the rework without the commit it reworks.
  write_state "$(cat <<JQ
.extra_commits = [
  {sha: "${C2}", round: 2, supersedes: null, challenger: [{commit: "${C2}", verdict: "REFUTED"}]},
  {sha: "${C3}", round: 2, supersedes: "${C2}", challenger: [{commit: "${C3}", verdict: "CONFIRMED"}]}
]
JQ
)"
  run bash "${SCRIPT}" "${REPO}" "${STATE}"
  [ "${status}" -eq 0 ] || { echo "${output}"; false; }
  stack=$(printf '%s\n' "${output}" | sed -n '/^PUSHABLE_STACK /,/^OVERRIDE_MARKER /p')
  [[ "${stack}" == *"count=2"* ]]
  [[ "${stack}" == *"${C2}"* ]]
  [[ "${stack}" == *"${C3}"* ]]
  [[ "${output}" == *"EXCLUDED_EXTRA_COMMITS count=0"* ]]
}

@test "a multi-hop supersedes chain proceeds end to end, not just the last hop" {
  # Four REFUTED reworks, the fifth CONFIRMED -- a long rework chain.
  write_state "$(cat <<JQ
.extra_commits = [
  {sha: "${C1}", round: 2, supersedes: null, challenger: [{commit: "${C1}", verdict: "REFUTED"}]},
  {sha: "${C2}", round: 2, supersedes: "${C1}", challenger: [{commit: "${C2}", verdict: "REFUTED"}]},
  {sha: "${C3}", round: 2, supersedes: "${C2}", challenger: [{commit: "${C3}", verdict: "REFUTED"}]},
  {sha: "${C4}", round: 2, supersedes: "${C3}", challenger: [{commit: "${C4}", verdict: "REFUTED"}]},
  {sha: "${C5}", round: 2, supersedes: "${C4}", challenger: [{commit: "${C5}", verdict: "CONFIRMED"}]}
]
JQ
)"
  # head_sha is C1 in this file's fixture, so C1 itself is not in the pending range -- only the
  # four reworks after it are. That is a real, common shape (the entry a chain STARTS from was
  # pushed in an earlier round) and must not stop the rest of the chain from proceeding.
  run bash "${SCRIPT}" "${REPO}" "${STATE}"
  [ "${status}" -eq 0 ] || { echo "${output}"; false; }
  stack=$(printf '%s\n' "${output}" | sed -n '/^PUSHABLE_STACK /,/^OVERRIDE_MARKER /p')
  [[ "${stack}" == *"count=4"* ]]
  for c in "${C2}" "${C3}" "${C4}" "${C5}"; do
    [[ "${stack}" == *"${c}"* ]] || { echo "missing ${c}: ${stack}"; false; }
  done
}

@test "an abbreviated supersedes target still chains, via the same prefix comparison as elsewhere" {
  short_c2="${C2:0:8}"
  write_state "$(cat <<JQ
.extra_commits = [
  {sha: "${C2}", round: 2, supersedes: null, challenger: [{commit: "${C2}", verdict: "REFUTED"}]},
  {sha: "${C3}", round: 2, supersedes: "${short_c2}", challenger: [{commit: "${C3}", verdict: "CONFIRMED"}]}
]
JQ
)"
  run bash "${SCRIPT}" "${REPO}" "${STATE}"
  [ "${status}" -eq 0 ] || { echo "${output}"; false; }
  stack=$(printf '%s\n' "${output}" | sed -n '/^PUSHABLE_STACK /,/^OVERRIDE_MARKER /p')
  [[ "${stack}" == *"count=2"* ]]
  [[ "${stack}" == *"${C2}"* ]]
  [[ "${stack}" == *"${C3}"* ]]
}

@test "a REFUTED entry superseded by nothing is excluded and reported, not silently dropped" {
  write_state "$(cat <<JQ
.extra_commits = [
  {sha: "${C2}", round: 2, supersedes: null, challenger: [{commit: "${C2}", verdict: "REFUTED"}]}
]
JQ
)"
  run bash "${SCRIPT}" "${REPO}" "${STATE}"
  [ "${status}" -eq 0 ] || { echo "${output}"; false; }
  stack=$(printf '%s\n' "${output}" | sed -n '/^PUSHABLE_STACK /,/^OVERRIDE_MARKER /p')
  [[ "${stack}" == *"count=0"* ]]
  [[ "${output}" == *"EXCLUDED_EXTRA_COMMITS count=1"* ]]
  [ "$(printf '%s\n' "${output}" | sed -n '/^EXCLUDED_EXTRA_COMMITS /,$p' | grep -cxF "${C2}")" -eq 1 ]
}

@test "a supersedes cycle is a hard PUSHABLE_STACK_ERROR, not a hang" {
  # A two-entry cycle: only reachable by hand-editing a state file, since record-extra-commit.sh
  # itself refuses an entry naming its own sha. Must fail loud and fast, never recurse forever --
  # jq has no loop-iteration budget of its own to stop it.
  write_state "$(cat <<JQ
.extra_commits = [
  {sha: "${C2}", round: 2, supersedes: "${C3}", challenger: [{commit: "${C2}", verdict: "REFUTED"}]},
  {sha: "${C3}", round: 2, supersedes: "${C2}", challenger: [{commit: "${C3}", verdict: "REFUTED"}]}
]
JQ
)"
  # No `timeout` wrapper (not portable to this suite's macOS runners): the assertion below IS the
  # non-hang proof -- `error(...)` in chain_confirmed makes the cycle a hard, immediate failure
  # rather than an unbounded recursive descent, so this test simply completing at all, with exit 2,
  # is the negative control.
  run bash "${SCRIPT}" "${REPO}" "${STATE}"
  [ "${status}" -eq 2 ] || { echo "status=${status}: ${output}"; false; }
  [[ "${output}" == *"PUSHABLE_STACK_ERROR="* ]]
  [[ "${output}" == *"cycle"* ]]
  [[ "${output}" != *"PUSHABLE_STACK round="* ]]
}

@test "a cycle containing a CONFIRMED entry is still a hard PUSHABLE_STACK_ERROR" {
  # The control the test above cannot give. With both entries REFUTED, the descent reaches the
  # cycle check because nothing answers earlier; flip one to CONFIRMED and an own-verdict test
  # placed before the walk short-circuits the whole thing, so the same cyclic state exits 0 with
  # both entries in the stack. The header's "a cycle ... is a hard PUSHABLE_STACK_ERROR" is a
  # universal, and this is the shape that decides whether it is true.
  write_state "$(cat <<JQ
.extra_commits = [
  {sha: "${C2}", round: 2, supersedes: "${C3}", challenger: [{commit: "${C2}", verdict: "REFUTED"}]},
  {sha: "${C3}", round: 2, supersedes: "${C2}", challenger: [{commit: "${C3}", verdict: "CONFIRMED"}]}
]
JQ
)"
  run bash "${SCRIPT}" "${REPO}" "${STATE}"
  [ "${status}" -eq 2 ] || { echo "status=${status}: ${output}"; false; }
  [[ "${output}" == *"PUSHABLE_STACK_ERROR="* ]]
  [[ "${output}" == *"cycle"* ]]
  [[ "${output}" != *"PUSHABLE_STACK round="* ]]
}

@test "an empty sha in a proceeding row is a hard stop, not a short stack" {
  # A blank entry skipped by a `[ -n ]` guard would leave the row counted as proceeding while it
  # contributes nothing: a short stack, exit 0, no diagnostic. Schema-invalid input, but silence
  # about it is the one failure mode this script is supposed not to have.
  write_state "$(cat <<JQ
.ledger = [
  {comment_id: "a", round: 2, commits: ["", "${C2}"],
   challenger: [{commit: "${C2}", verdict: "CONFIRMED"}]}
]
JQ
)"
  run bash "${SCRIPT}" "${REPO}" "${STATE}"
  [ "${status}" -eq 2 ]
  [[ "${output}" == *"PUSHABLE_STACK_ERROR="* ]]
  [[ "${output}" == *"empty sha"* ]]
  [[ "${output}" != *"PUSHABLE_STACK round="* ]]
}

# Each `@test` named "a lone empty sha ..." is the sole-empty shape of the same defect, one per
# emitted block -- named rather than counted, and not all contiguous with this comment. The
# test above pairs its blank with a real sha, so the blank reaches the loop only because a valid
# sibling keeps the joined string non-empty. Alone, the blank collapses the whole variable to "",
# and a `[ -n ]` guard opening the loop would skip it and put that loop's own hard stop out of
# reach. Each loop opens on its element count instead.

@test "a lone empty sha in a proceeding row is a hard stop, not count=0" {
  write_state "$(cat <<JQ
.ledger = [
  {comment_id: "a", round: 2, commits: [""],
   challenger: [{commit: "", verdict: "CONFIRMED"}]}
]
JQ
)"
  run bash "${SCRIPT}" "${REPO}" "${STATE}"
  [ "${status}" -eq 2 ]
  [[ "${output}" == *"PUSHABLE_STACK_ERROR="* ]]
  [[ "${output}" == *"empty sha"* ]]
  [[ "${output}" != *"PUSHABLE_STACK round="* ]]
}

@test "a lone empty sha in risk_override is a hard stop, not OVERRIDE_MARKER count=0" {
  # `risk_override` is hand-written by Step 4 mid-round, after validate-state.sh has run at skill
  # entry, so nothing else is left to catch a blank in it.
  write_state "$(cat <<JQ
.ledger = [
  {comment_id: "a", round: 2, commits: ["${C2}"],
   challenger: [{commit: "${C2}", verdict: "CONFIRMED"}],
   risk_override: [""]}
]
JQ
)"
  run bash "${SCRIPT}" "${REPO}" "${STATE}"
  [ "${status}" -eq 2 ]
  [[ "${output}" == *"PUSHABLE_STACK_ERROR="* ]]
  [[ "${output}" == *"empty sha"* ]]
  [[ "${output}" != *"OVERRIDE_MARKER count=0"* ]]
}

@test "round 0 is refused, not answered with a clean count=0" {
  # validate-state.sh requires a positive round; this consumer accepted 0 and, with nothing able to
  # match it, printed an empty stack at exit 0 -- a validator and its consumer disagreeing about
  # what a legal state file is, with the consumer giving the reassuring answer.
  write_state "$(cat <<JQ
.round = 0
| .ledger = [
  {comment_id: "a", round: 0, commits: ["${C2}"],
   challenger: [{commit: "${C2}", verdict: "CONFIRMED"}]}
]
JQ
)"
  run bash "${SCRIPT}" "${REPO}" "${STATE}"
  [ "${status}" -eq 2 ]
  [[ "${output}" == *"PUSHABLE_STACK_ERROR="* ]]
  [[ "${output}" == *"positive integer"* ]]
  [[ "${output}" != *"PUSHABLE_STACK round="* ]]
}

@test "round 1 still passes, so the guard above bounds rather than bans" {
  write_state "$(cat <<JQ
.round = 1
| .ledger = [
  {comment_id: "a", round: 1, commits: ["${C2}"],
   challenger: [{commit: "${C2}", verdict: "CONFIRMED"}]}
]
JQ
)"
  run bash "${SCRIPT}" "${REPO}" "${STATE}"
  [ "${status}" -eq 0 ] || { echo "${output}"; false; }
  [[ "${output}" == *"PUSHABLE_STACK round=1"* ]]
  [[ "${output}" == *"count=1"* ]]
}

@test "a lone empty sha in an excluded extra_commits entry is a hard stop" {
  write_state "$(cat <<JQ
.extra_commits = [{sha: "", round: 2, reason: "unconfirmed rework", supersedes: null}]
JQ
)"
  run bash "${SCRIPT}" "${REPO}" "${STATE}"
  [ "${status}" -eq 2 ]
  [[ "${output}" == *"PUSHABLE_STACK_ERROR="* ]]
  [[ "${output}" == *"empty sha"* ]]
  [[ "${output}" != *"EXCLUDED_EXTRA_COMMITS count=0"* ]]
}

@test "boolean false supersedes is unusable, not an absent link" {
  write_state "$(cat <<JQ
.extra_commits = [
  {sha: "${C2}", round: 2, supersedes: false,
   challenger: [{commit: "${C2}", verdict: "CONFIRMED"}]}
]
JQ
)"
  run bash "${SCRIPT}" "${REPO}" "${STATE}"
  [ "${status}" -eq 2 ]
  [[ "${output}" == *"PUSHABLE_STACK_ERROR="* ]]
  [[ "${output}" == *"unusable sha or supersedes value"* ]]
  [[ "${output}" != *"PUSHABLE_STACK round="* ]]
}

# --- complete graph guard and bounded iterative derivation -------------------------

@test "dangling, cross-round, and reverse supersedes links fail before round filtering" {
  cases=(dangling cross-round reverse)
  for case_name in "${cases[@]}"; do
    case "${case_name}" in
      dangling)
        graph='[{"sha":"'"${C2}"'","round":2,"supersedes":"ffffffffffffffffffffffffffffffffffffffff"}]' ;;
      cross-round)
        graph='[{"sha":"'"${C2}"'","round":1,"supersedes":null},{"sha":"'"${C3}"'","round":2,"supersedes":"'"${C2}"'"}]' ;;
      reverse)
        graph='[{"sha":"'"${C2}"'","round":2,"supersedes":"'"${C3}"'"},{"sha":"'"${C3}"'","round":2,"supersedes":null}]' ;;
    esac
    jq -n --arg base "${C1}" --argjson graph "${graph}" \
      '{round:2, head_sha:$base, ledger:[], extra_commits:$graph}' > "${STATE}"
    run bash "${SCRIPT}" "${REPO}" "${STATE}"
    [ "${status}" -eq 2 ] || { echo "${case_name}: ${output}"; false; }
    [[ "${output}" == PUSHABLE_STACK_ERROR=*supersedes* ]] || { echo "${case_name}: ${output}"; false; }
    [[ "${output}" != *"PUSHABLE_STACK round="* ]]
  done
}

@test "a valid fork proceeds when any later branch is confirmed" {
  write_state "$(cat <<JQ
.extra_commits = [
  {sha: "${C2}", round: 2, supersedes: null, challenger: [{commit:"${C2}",verdict:"REFUTED"}]},
  {sha: "${C3}", round: 2, supersedes: "${C2}", challenger: [{commit:"${C3}",verdict:"REFUTED"}]},
  {sha: "${C4}", round: 2, supersedes: "${C2}", challenger: [{commit:"${C4}",verdict:"CONFIRMED"}]}
]
JQ
)"
  run bash "${SCRIPT}" "${REPO}" "${STATE}"
  [ "${status}" -eq 0 ] || { echo "${output}"; false; }
  stack=$(printf '%s\n' "${output}" | sed -n '/^PUSHABLE_STACK /,/^OVERRIDE_MARKER /p')
  for sha in "${C2}" "${C4}"; do [[ "${stack}" == *"${sha}"* ]]; done
  [[ "${stack}" != *"${C3}"* ]]
  [[ "${output}" == *"EXCLUDED_EXTRA_COMMITS count=1"* ]]
}

make_synthetic_graph() { # kind count state list fake-git
  local kind="$1" count="$2" list="$3" fake="$4"
  python3 - "${kind}" "${count}" "${STATE}" "${list}" <<'PY'
import json, sys
kind, count, state_path, list_path = sys.argv[1], int(sys.argv[2]), sys.argv[3], sys.argv[4]
shas = [f"{i:040x}" for i in range(1, count + 2)]
entries = []
for i, sha in enumerate(shas[1:]):
    if kind == "chain":
        target = None if i == 0 else shas[i]
    else:
        target = None if i == 0 else shas[1]
    verdict = "CONFIRMED" if i == len(shas[1:]) - 1 else "REFUTED"
    entries.append({"sha": sha, "round": 2, "reason": kind, "supersedes": target,
                    "challenger": [{"commit": sha, "verdict": verdict}]})
# Keep the adversarial graph in an unrelated round so the timeout measures complete-graph
# validation/derivation rather than hundreds of intentionally separate fake-git process launches.
json.dump({"round": 3, "head_sha": shas[0], "ledger": [], "extra_commits": entries}, open(state_path, "w"))
open(list_path, "w").write("\n".join(e["sha"] for e in entries) + "\n")
PY
  cat > "${fake}" <<'SH'
#!/usr/bin/env bash
if [[ "$*" == *" rev-list "* ]]; then cat "${GRAPH_SHA_LIST}"; exit 0; fi
for arg in "$@"; do
  case "${arg}" in
    --disambiguate=*) printf '%s\n' "${arg#--disambiguate=}"; exit 0 ;;
    cat-file) printf 'commit\n'; exit 0 ;;
  esac
done
exit 2
SH
  chmod +x "${fake}"
}

@test "a long valid chain completes within the bounded iterative contract" {
  list="${BATS_TEST_TMPDIR}/chain-shas"
  fake="${BATS_TEST_TMPDIR}/graph-git"
  make_synthetic_graph chain 700 "${list}" "${fake}"
  run env SCRIPT="${SCRIPT}" REPO="${REPO}" STATE="${STATE}" GIT_BIN="${fake}" GRAPH_SHA_LIST="${list}" python3 - <<'PY'
import os, subprocess
p = subprocess.run(["bash", os.environ["SCRIPT"], os.environ["REPO"], os.environ["STATE"]],
                   env=os.environ, text=True, stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
                   timeout=8)
print(p.stdout, end="")
raise SystemExit(p.returncode)
PY
  [ "${status}" -eq 0 ] || { echo "${output}"; false; }
  [[ "${output}" == *"PUSHABLE_STACK round=3"* ]]
}

@test "a wide valid fork completes within the bounded memoized contract" {
  list="${BATS_TEST_TMPDIR}/fork-shas"
  fake="${BATS_TEST_TMPDIR}/graph-git"
  make_synthetic_graph fork 700 "${list}" "${fake}"
  run env SCRIPT="${SCRIPT}" REPO="${REPO}" STATE="${STATE}" GIT_BIN="${fake}" GRAPH_SHA_LIST="${list}" python3 - <<'PY'
import os, subprocess
p = subprocess.run(["bash", os.environ["SCRIPT"], os.environ["REPO"], os.environ["STATE"]],
                   env=os.environ, text=True, stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
                   timeout=8)
print(p.stdout, end="")
raise SystemExit(p.returncode)
PY
  [ "${status}" -eq 0 ] || { echo "${output}"; false; }
  [[ "${output}" == *"PUSHABLE_STACK round=3"* ]]
}
