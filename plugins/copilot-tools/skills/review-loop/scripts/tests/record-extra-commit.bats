#!/usr/bin/env bats
# Tests for record-extra-commit.sh -- a top-level `extra_commits` entry for
# a commit a round legitimately produced that addresses no review comment. Uses a real git repo
# (the script resolves every sha with `git rev-parse`), no stubs.

load 'test_helper'

SCRIPT="${BATS_TEST_DIRNAME}/../record-extra-commit.sh"

setup() {
  repo_dir="${BATS_TEST_TMPDIR}/checkout"
  state_file="${BATS_TEST_TMPDIR}/state.json"

  git init -q "${repo_dir}"
  git -C "${repo_dir}" config user.email test@example.com
  git -C "${repo_dir}" config user.name "Test"

  echo one > "${repo_dir}/f.txt"
  git -C "${repo_dir}" add f.txt
  git -C "${repo_dir}" commit -q -m "base commit"

  echo two > "${repo_dir}/f.txt"
  git -C "${repo_dir}" commit -q -am "fixes comment 111"
  fix_sha=$(git -C "${repo_dir}" rev-parse HEAD)

  echo three > "${repo_dir}/f.txt"
  git -C "${repo_dir}" commit -q -am "bump plugin version"
  extra_sha=$(git -C "${repo_dir}" rev-parse HEAD)

  short_extra=$(git -C "${repo_dir}" rev-parse --short=7 "${extra_sha}")

  # The top-level `round` is what the script now compares the payload's round against.
  # It was absent from this fixture before, which no real state file ever is -- SKILL.md's schema
  # carries it and the orchestrator advances it when starting round N+1.
  jq -n --arg fs "${fix_sha}" \
    '{schema: 4, round: 1, ledger: [{comment_id: 111, round: 1, commits: [$fs]}]}' \
    > "${state_file}"
}

@test "happy path: appends an entry and normalizes the sha to full 40 chars" {
  run bash -c "printf '{\"sha\":\"${short_extra}\",\"round\":1,\"reason\":\"required plugin version bump\"}' | '${SCRIPT}' '${repo_dir}' '${state_file}'"
  [ "${status}" -eq 0 ]
  [[ "${output}" == "EXTRA_COMMIT_RECORDED sha=${extra_sha} round=1" ]]

  recorded=$(jq -r '.extra_commits[0].sha' "${state_file}")
  [ "${recorded}" = "${extra_sha}" ]
  [ "${#recorded}" -eq 40 ]
  [ "$(jq -r '.extra_commits[0].round' "${state_file}")" = "1" ]
  [ "$(jq -r '.extra_commits[0].reason' "${state_file}")" = "required plugin version bump" ]
  [ "$(jq -r '.updated_at' "${state_file}")" != "null" ]
}

@test "EXTRA_COMMIT_ERROR: a sha already listed on a ledger row's commits is rejected" {
  before=$(cat "${state_file}")
  run bash -c "printf '{\"sha\":\"${fix_sha}\",\"round\":1,\"reason\":\"x\"}' | '${SCRIPT}' '${repo_dir}' '${state_file}'"
  [ "${status}" -eq 2 ]
  [[ "${output}" == EXTRA_COMMIT_ERROR=* ]]
  [[ "${output}" == *"already listed on a ledger row"* ]]
  after=$(cat "${state_file}")
  [ "${before}" = "${after}" ]
}

@test "idempotent: re-recording the same sha for the same round is a no-op preserving challenger entries" {
  run bash -c "printf '{\"sha\":\"${extra_sha}\",\"round\":1,\"reason\":\"required plugin version bump\"}' | '${SCRIPT}' '${repo_dir}' '${state_file}'"
  [ "${status}" -eq 0 ]

  # Simulate record-challenger.sh having appended a verdict.
  jq '.extra_commits[0].challenger = [{"commit": "x", "verdict": "CONFIRMED", "failure_scenario": null, "notes": null}]' \
    "${state_file}" > "${state_file}.tmp" && mv "${state_file}.tmp" "${state_file}"
  before=$(jq -c '.extra_commits' "${state_file}")

  run bash -c "printf '{\"sha\":\"${extra_sha}\",\"round\":1,\"reason\":\"required plugin version bump\"}' | '${SCRIPT}' '${repo_dir}' '${state_file}'"
  [ "${status}" -eq 0 ]
  [[ "${output}" == "EXTRA_COMMIT_RECORDED sha=${extra_sha} round=1" ]]

  after=$(jq -c '.extra_commits' "${state_file}")
  [ "${before}" = "${after}" ]
  [ "$(jq '.extra_commits | length' "${state_file}")" -eq 1 ]
}

@test "EXTRA_COMMIT_ERROR: the same sha re-recorded under a different round is rejected" {
  run bash -c "printf '{\"sha\":\"${extra_sha}\",\"round\":1,\"reason\":\"bump\"}' | '${SCRIPT}' '${repo_dir}' '${state_file}'"
  [ "${status}" -eq 0 ]

  # The state file's `.round` must advance as well, exactly as the orchestrator advances it when
  # starting round N+1. Without that the payload's round would be rejected by the round-equality
  # check and this test would never reach the cross-round rule it exists to pin -- which is also
  # the point: "a commit belongs to exactly one round" is only a real claim once the loop has actually
  # moved on.
  jq '.round = 2' "${state_file}" > "${state_file}.tmp" && mv "${state_file}.tmp" "${state_file}"

  run bash -c "printf '{\"sha\":\"${extra_sha}\",\"round\":2,\"reason\":\"bump\"}' | '${SCRIPT}' '${repo_dir}' '${state_file}'"
  [ "${status}" -eq 2 ]
  [[ "${output}" == *"already recorded in extra_commits under round 1"* ]]
  [ "$(jq '.extra_commits | length' "${state_file}")" -eq 1 ]
}

@test "EXTRA_COMMIT_ERROR: a non-array extra_commits is rejected, not silently read as empty" {
  jq '.extra_commits = "oops"' "${state_file}" > "${state_file}.tmp" && mv "${state_file}.tmp" "${state_file}"
  before=$(cat "${state_file}")
  run bash -c "printf '{\"sha\":\"${extra_sha}\",\"round\":1,\"reason\":\"x\"}' | '${SCRIPT}' '${repo_dir}' '${state_file}'"
  [ "${status}" -eq 2 ]
  [[ "${output}" == *"array-valued extra_commits"* ]]
  after=$(cat "${state_file}")
  [ "${before}" = "${after}" ]
}

@test "EXTRA_COMMIT_ERROR: an object-valued extra_commits is also rejected" {
  jq '.extra_commits = {"sha": "x"}' "${state_file}" > "${state_file}.tmp" && mv "${state_file}.tmp" "${state_file}"
  run bash -c "printf '{\"sha\":\"${extra_sha}\",\"round\":1,\"reason\":\"x\"}' | '${SCRIPT}' '${repo_dir}' '${state_file}'"
  [ "${status}" -eq 2 ]
  [[ "${output}" == *"array-valued extra_commits"* ]]
}

@test "EXTRA_COMMIT_ERROR: a non-array ledger is rejected" {
  printf '{"ledger": "nope"}' > "${state_file}"
  run bash -c "printf '{\"sha\":\"${extra_sha}\",\"round\":1,\"reason\":\"x\"}' | '${SCRIPT}' '${repo_dir}' '${state_file}'"
  [ "${status}" -eq 2 ]
  [[ "${output}" == *"ledger array"* ]]
}

@test "EXTRA_COMMIT_ERROR: missing reason is rejected" {
  run bash -c "printf '{\"sha\":\"${extra_sha}\",\"round\":1}' | '${SCRIPT}' '${repo_dir}' '${state_file}'"
  [ "${status}" -eq 2 ]
  [[ "${output}" == *"non-empty 'reason'"* ]]
}

@test "EXTRA_COMMIT_ERROR: an empty-string reason is rejected" {
  run bash -c "printf '{\"sha\":\"${extra_sha}\",\"round\":1,\"reason\":\"\"}' | '${SCRIPT}' '${repo_dir}' '${state_file}'"
  [ "${status}" -eq 2 ]
  [[ "${output}" == *"non-empty 'reason'"* ]]
}

@test "EXTRA_COMMIT_ERROR: a non-integer round is rejected" {
  # The message says "a positive integer"; a non-integer takes the same check as `round: 0`.
  run bash -c "printf '{\"sha\":\"${extra_sha}\",\"round\":\"one\",\"reason\":\"x\"}' | '${SCRIPT}' '${repo_dir}' '${state_file}'"
  [ "${status}" -eq 2 ]
  [[ "${output}" == *"'round' must be a positive integer"* ]]
}

@test "EXTRA_COMMIT_ERROR: an unresolvable sha is rejected" {
  # Refused at the object-id lookup now rather than at `rev-parse <sha>^{commit}`: no object in
  # this checkout has that prefix, which is the same "this is not a commit here" answer, arrived at
  # without ever consulting refs.
  run bash -c "printf '{\"sha\":\"deadbeefdeadbeefdeadbeefdeadbeefdeadbeef\",\"round\":1,\"reason\":\"x\"}' | '${SCRIPT}' '${repo_dir}' '${state_file}'"
  [ "${status}" -eq 2 ]
  [[ "${output}" == *"no object in"* ]]
  [[ "${output}" == *"deadbeefdeadbeefdeadbeefdeadbeefdeadbeef"* ]]
}

@test "EXTRA_COMMIT_ERROR: stdin that is not a JSON object is rejected" {
  run bash -c "printf '[{\"sha\":\"x\"}]' | '${SCRIPT}' '${repo_dir}' '${state_file}'"
  [ "${status}" -eq 2 ]
  [[ "${output}" == *"not a single JSON object"* ]]
}

@test "EXTRA_COMMIT_ERROR: two concatenated JSON documents on stdin fail on shape, not as an unresolvable sha" {
  # A bare `jq -e 'type == "object"'` takes its exit status from the LAST document alone, so two
  # concatenated objects pass it, and `jq -r '.sha'` then prints one line per document for
  # `git rev-parse` to fail on with a misleading "cannot resolve sha". The state file must be
  # untouched either way.
  before=$(cat "${state_file}")
  run bash -c "printf '{\"sha\":\"${extra_sha}\",\"round\":1,\"reason\":\"bump\"}{\"sha\":\"${fix_sha}\",\"round\":1,\"reason\":\"bump\"}' | '${SCRIPT}' '${repo_dir}' '${state_file}'"
  [ "${status}" -eq 2 ]
  [[ "${output}" == *"stdin is not a single JSON object"* ]]
  [[ "${output}" != *"cannot resolve sha"* ]]
  after=$(cat "${state_file}")
  [ "${before}" = "${after}" ]
}

@test "EXTRA_COMMIT_ERROR: a missing state file" {
  rm -f "${state_file}"
  run bash -c "printf '{\"sha\":\"${extra_sha}\",\"round\":1,\"reason\":\"x\"}' | '${SCRIPT}' '${repo_dir}' '${state_file}'"
  [ "${status}" -eq 2 ]
  [[ "${output}" == *"not found"* ]]
}

@test "a second, distinct extra commit in the same round is appended alongside the first" {
  run bash -c "printf '{\"sha\":\"${extra_sha}\",\"round\":1,\"reason\":\"bump\"}' | '${SCRIPT}' '${repo_dir}' '${state_file}'"
  [ "${status}" -eq 0 ]

  echo four > "${repo_dir}/f.txt"
  git -C "${repo_dir}" commit -q -am "another unaccounted commit"
  second_sha=$(git -C "${repo_dir}" rev-parse HEAD)

  run bash -c "printf '{\"sha\":\"${second_sha}\",\"round\":1,\"reason\":\"unblocking the seed\"}' | '${SCRIPT}' '${repo_dir}' '${state_file}'"
  [ "${status}" -eq 0 ]
  [ "$(jq '.extra_commits | length' "${state_file}")" -eq 2 ]
  [ "$(jq -r '.extra_commits[1].sha' "${state_file}")" = "${second_sha}" ]
}

# --- round validation -----------------------------------------------------------------

@test "EXTRA_COMMIT_ERROR: round 0 and a negative round are rejected -- rounds are 1-based" {
  for r in 0 -3; do
    before="${BATS_TEST_TMPDIR}/before.json"
    cp "${state_file}" "${before}"
    run bash -c "printf '{\"sha\":\"${extra_sha}\",\"round\":${r},\"reason\":\"bump\"}' | '${SCRIPT}' '${repo_dir}' '${state_file}'"
    [ "${status}" -eq 2 ]
    [[ "${output}" == *"'round' must be a positive integer"* ]]
    cmp "${before}" "${state_file}"
  done
}

@test "EXTRA_COMMIT_ERROR: a round ahead of the state file's own round is rejected" {
  # The mistyped-round case. An entry recorded under a round other than the state file's own is
  # invisible to the round-filtered reads in pushable-stack.sh and close-round-metrics.sh, and
  # surfaces later as push-round.sh's "unconfirmed commit(s) in push range", a misleading cause.
  before="${BATS_TEST_TMPDIR}/before.json"
  cp "${state_file}" "${before}"
  run bash -c "printf '{\"sha\":\"${extra_sha}\",\"round\":99,\"reason\":\"bump\"}' | '${SCRIPT}' '${repo_dir}' '${state_file}'"
  [ "${status}" -eq 2 ]
  [[ "${output}" == *"payload's 'round' is 99 but the state file's own 'round' is 1"* ]]
  cmp "${before}" "${state_file}"
}

@test "EXTRA_COMMIT_ERROR: a round behind the state file's own round is rejected too" {
  jq '.round = 5' "${state_file}" > "${state_file}.tmp" && mv "${state_file}.tmp" "${state_file}"
  before="${BATS_TEST_TMPDIR}/before.json"
  cp "${state_file}" "${before}"
  run bash -c "printf '{\"sha\":\"${extra_sha}\",\"round\":4,\"reason\":\"bump\"}' | '${SCRIPT}' '${repo_dir}' '${state_file}'"
  [ "${status}" -eq 2 ]
  [[ "${output}" == *"payload's 'round' is 4 but the state file's own 'round' is 5"* ]]
  cmp "${before}" "${state_file}"
}

@test "EXTRA_COMMIT_ERROR: a state file with no top-level round is refused, not assumed to agree" {
  # The state file's `round` is orchestrator-written, so it is type-checked rather than trusted: a
  # missing one means this script cannot tell which round the commit belongs to, and defaulting to
  # "agrees" would silently restore the defect.
  jq 'del(.round)' "${state_file}" > "${state_file}.tmp" && mv "${state_file}.tmp" "${state_file}"
  before="${BATS_TEST_TMPDIR}/before.json"
  cp "${state_file}" "${before}"
  run bash -c "printf '{\"sha\":\"${extra_sha}\",\"round\":1,\"reason\":\"bump\"}' | '${SCRIPT}' '${repo_dir}' '${state_file}'"
  [ "${status}" -eq 2 ]
  [[ "${output}" == *"state file's own top-level 'round' is missing or not a positive integer"* ]]
  cmp "${before}" "${state_file}"
}

@test "EXTRA_COMMIT_ERROR: a non-integer state round is refused rather than compared against" {
  for sr in '"five"' '5.5' '0' 'null'; do
    jq --argjson r "${sr}" '.round = $r' "${state_file}" > "${state_file}.tmp" && mv "${state_file}.tmp" "${state_file}"
    run bash -c "printf '{\"sha\":\"${extra_sha}\",\"round\":1,\"reason\":\"bump\"}' | '${SCRIPT}' '${repo_dir}' '${state_file}'"
    [ "${status}" -eq 2 ]
    [[ "${output}" == *"state file's own top-level 'round' is missing or not a positive integer"* ]]
  done
}

@test "a matching round on a later round still records -- the check is equality, not a hard-coded 1" {
  jq '.round = 7' "${state_file}" > "${state_file}.tmp" && mv "${state_file}.tmp" "${state_file}"
  run bash -c "printf '{\"sha\":\"${extra_sha}\",\"round\":7,\"reason\":\"bump\"}' | '${SCRIPT}' '${repo_dir}' '${state_file}'"
  [ "${status}" -eq 0 ] || { echo "${output}"; false; }
  [[ "${output}" == "EXTRA_COMMIT_RECORDED sha=${extra_sha} round=7" ]]
  [ "$(jq -r '.extra_commits[0].round' "${state_file}")" = "7" ]
}

@test "the same-round idempotent resume still no-ops with the round check in front of it" {
  # The equality check must not break the resume path. It runs before it, so
  # a resume within the same round sees an unchanged .round and behaves as a plain resume.
  run bash -c "printf '{\"sha\":\"${extra_sha}\",\"round\":1,\"reason\":\"bump\"}' | '${SCRIPT}' '${repo_dir}' '${state_file}'"
  [ "${status}" -eq 0 ]
  jq '.extra_commits[0].challenger = [{commit: "x", verdict: "CONFIRMED"}]' "${state_file}" > "${state_file}.tmp" \
    && mv "${state_file}.tmp" "${state_file}"

  run bash -c "printf '{\"sha\":\"${extra_sha}\",\"round\":1,\"reason\":\"bump\"}' | '${SCRIPT}' '${repo_dir}' '${state_file}'"
  [ "${status}" -eq 0 ]
  [[ "${output}" == "EXTRA_COMMIT_RECORDED sha=${extra_sha} round=1" ]]
  [ "$(jq '.extra_commits | length' "${state_file}")" -eq 1 ]
  [ "$(jq -r '.extra_commits[0].challenger[0].verdict' "${state_file}")" = "CONFIRMED" ]
}

# --- typed payload strings ------------------------------------------------------------

@test "EXTRA_COMMIT_ERROR: a non-string reason is rejected, not stringified into the entry" {
  # `jq -r '.reason // empty'` hands the shell "{}" or "[]", which passes `[ -n ]`. A stringified
  # `"reason":"{}"` hands review-challenger.md, which uses `reason` as the challenger's claim for
  # the commit, nothing to verify against.
  for r in '{}' '[]' '["a"]' '123' 'true'; do
    before="${BATS_TEST_TMPDIR}/before.json"
    cp "${state_file}" "${before}"
    run bash -c "printf '{\"sha\":\"${extra_sha}\",\"round\":1,\"reason\":${r}}' | '${SCRIPT}' '${repo_dir}' '${state_file}'"
    [ "${status}" -eq 2 ]
    [[ "${output}" == EXTRA_COMMIT_ERROR=* ]]
    [[ "${output}" == *"non-empty 'reason' string"* ]]
    cmp "${before}" "${state_file}"
  done
}

@test "a reason with a trailing newline is stored exactly, not truncated (issue #97)" {
  # A command substitution strips ALL trailing newlines regardless of `-r`, so extracting the
  # reason with `$(… | jq -r '.reason')` would store "ok\n" as "ok" after the guard above had
  # validated the real, un-truncated value.
  payload="${BATS_TEST_TMPDIR}/payload.json"
  jq -n --arg sha "${extra_sha}" '{sha: $sha, round: 1, reason: "ok\n"}' > "${payload}"
  run bash -c "'${SCRIPT}' '${repo_dir}' '${state_file}' < '${payload}'"
  [ "${status}" -eq 0 ]
  [[ "${output}" == EXTRA_COMMIT_RECORDED* ]]
  # Compared via the JSON form, never `jq -r` -- `jq -r` would strip the trailing newline back off
  # inside this very assertion's own command substitution, passing vacuously even against the bug.
  [ "$(jq '.extra_commits[0].reason' "${state_file}")" = '"ok\n"' ]
}

@test "a reason of a bare newline is preserved, not emptied into a defeated guard (issue #97)" {
  # The non-empty check passes the real "\n" value (the contract is "preserve exactly", not
  # "reject whitespace-only"), so a later extraction through a command substitution would store
  # "" and defeat that same guard.
  payload="${BATS_TEST_TMPDIR}/payload2.json"
  jq -n --arg sha "${extra_sha}" '{sha: $sha, round: 1, reason: "\n"}' > "${payload}"
  run bash -c "'${SCRIPT}' '${repo_dir}' '${state_file}' < '${payload}'"
  [ "${status}" -eq 0 ]
  [[ "${output}" == EXTRA_COMMIT_RECORDED* ]]
  [ "$(jq '.extra_commits[0].reason' "${state_file}")" = '"\n"' ]
}

@test "EXTRA_COMMIT_ERROR: a non-string sha says the type is wrong, not that it cannot be resolved" {
  # `git rev-parse` would report "cannot resolve sha '{}'" -- a true statement about the wrong
  # problem. The payload's type is the problem.
  for s in '{}' '[]' '123'; do
    run bash -c "printf '{\"sha\":${s},\"round\":1,\"reason\":\"bump\"}' | '${SCRIPT}' '${repo_dir}' '${state_file}'"
    [ "${status}" -eq 2 ]
    [[ "${output}" == *"'sha' must be a non-empty string"* ]]
    [[ "${output}" != *"cannot resolve sha"* ]]
  done
}

@test "an existing abbreviated sha is the same commit, not a second entry" {
  # The idempotent-re-entry step compares normalized values: an entry carrying a short sha must
  # match the full one resolved here, or the same commit is appended twice with none of the
  # existing entry's challenger history.
  short=$(git -C "${repo_dir}" rev-parse --short=7 "${extra_sha}")
  jq --arg s "${short}" \
    '.extra_commits = [{sha: $s, round: 1, reason: "recorded short by an older writer",
                        challenger: [{commit: $s, verdict: "CONFIRMED"}]}]' \
    "${state_file}" > "${state_file}.tmp" && mv "${state_file}.tmp" "${state_file}"

  run bash -c "printf '{\"sha\":\"${extra_sha}\",\"round\":1,\"reason\":\"the same commit again\"}' | '${SCRIPT}' '${repo_dir}' '${state_file}'"
  [ "${status}" -eq 0 ] || { echo "${output}"; false; }
  [ "$(jq '.extra_commits | length' "${state_file}")" -eq 1 ]
  [ "$(jq -c '.extra_commits[0].challenger' "${state_file}")" = '[{"commit":"'"${short}"'","verdict":"CONFIRMED"}]' ]
}

@test "a revision expression is refused, not resolved" {
  # `rev-parse` resolves HEAD, a branch or a tag as happily as a sha, so a caller passing one
  # recorded whatever that name pointed at rather than the commit it meant. The sibling recorders
  # already refuse anything but hex; this one did not.
  for rev in HEAD main "HEAD~1" "v1.0"; do
    run bash -c "printf '{\"sha\":\"${rev}\",\"round\":1,\"reason\":\"x\"}' | '${SCRIPT}' '${repo_dir}' '${state_file}'"
    [ "${status}" -eq 2 ] || { echo "accepted ${rev}: ${output}"; false; }
    [[ "${output}" == *"not a revision expression"* ]] || [[ "${output}" == *"4-40 hex"* ]]
  done
}

@test "a sha wrapped in whitespace is refused by the shape check, not trimmed past it" {
  # A shape check on `sha=$(… | jq -r '.sha')` would see `{"sha": "<40-hex>\n"}` as clean hex,
  # because a command substitution strips EVERY trailing newline. The check is anchored on the JSON
  # value with `\z` rather than `$`: jq's `$` matches BEFORE a trailing newline, so the obvious
  # anchor is the one that leaves the hole open.
  # Built with jq, not printf: the payload must be VALID JSON whose `.sha` string ends in a real
  # newline, and a raw newline typed into the text would just make it invalid JSON -- which fails
  # for an unrelated reason one check earlier and proves nothing about this one.
  for suffix in $'\n' $'\n\n' ' ' $'\t'; do
    payload_file="${BATS_TEST_TMPDIR}/payload.json"
    jq -n --arg s "${extra_sha}${suffix}" '{sha: $s, round: 1, reason: "x"}' > "${payload_file}"
    run bash -c "'${SCRIPT}' '${repo_dir}' '${state_file}' < '${payload_file}'"
    [ "${status}" -eq 2 ] || { echo "accepted a sha with a trailing separator: ${output}"; false; }
    [[ "${output}" == *"4-40 hex"* ]] || { echo "${output}"; false; }
    [ "$(jq '.extra_commits // [] | length' "${state_file}")" -eq 0 ]
  done

  # A leading one too, which the length check alone never covered in either direction.
  jq -n --arg s " ${extra_sha}" '{sha: $s, round: 1, reason: "x"}' > "${payload_file}"
  run bash -c "'${SCRIPT}' '${repo_dir}' '${state_file}' < '${payload_file}'"
  [ "${status}" -eq 2 ] || { echo "${output}"; false; }
  [[ "${output}" == *"4-40 hex"* ]] || { echo "${output}"; false; }

  # ...and the clean value still records, so this is a shape check and not a refusal of everything.
  run bash -c "printf '{\"sha\":\"${extra_sha}\",\"round\":1,\"reason\":\"x\"}' | '${SCRIPT}' '${repo_dir}' '${state_file}'"
  [ "${status}" -eq 0 ] || { echo "${output}"; false; }
  [ "$(jq -r '.extra_commits[0].sha' "${state_file}")" = "${extra_sha}" ]
}

@test "EXTRA_COMMIT_ERROR: a hex-shaped ref name is not an object id" {
  # The hex-shape check closed the revision-expression path but not this one: git allows a branch
  # called `deadbeef`, and with no object under that prefix `rev-parse deadbeef^{commit}` resolves
  # the BRANCH. `--disambiguate` never consults refs, so it answers the question the shape check
  # was really asking.
  git -C "${repo_dir}" branch deadbeef

  run bash -c "printf '{\"sha\":\"deadbeef\",\"round\":1,\"reason\":\"r\"}' | '${SCRIPT}' '${repo_dir}' '${state_file}'"
  [ "${status}" -eq 2 ]
  [[ "${output}" == *"is not an object id"* ]]
  [ "$(jq '.extra_commits | length' "${state_file}")" -eq 0 ]
}

@test "EXTRA_COMMIT_ERROR: an object id that is not a commit is refused" {
  tree=$(git -C "${repo_dir}" rev-parse 'HEAD^{tree}')
  run bash -c "printf '{\"sha\":\"${tree}\",\"round\":1,\"reason\":\"r\"}' | '${SCRIPT}' '${repo_dir}' '${state_file}'"
  [ "${status}" -eq 2 ]
  [[ "${output}" == *"is not a commit"* ]]
  # One line, not git's own stderr alongside it.
  [ "$(printf '%s\n' "${output}" | grep -c .)" -eq 1 ]
}

@test "EXTRA_COMMIT_ERROR: an annotated tag's own object id is refused, not peeled" {
  # `^{commit}` PEELS an annotated tag, so the type check that was written as a peel accepted a tag
  # object's 40-char id and recorded the commit underneath it -- a different id from the one the
  # caller named, stored as though it were the commit that was made. The tree case above passed
  # only because a tree peels to nothing.
  git -C "${repo_dir}" tag -a v9 -m "annotated"
  tag_obj=$(git -C "${repo_dir}" rev-parse v9)
  [ "$(git -C "${repo_dir}" cat-file -t "${tag_obj}")" = "tag" ]

  run bash -c "printf '{\"sha\":\"${tag_obj}\",\"round\":1,\"reason\":\"r\"}' | '${SCRIPT}' '${repo_dir}' '${state_file}'"
  [ "${status}" -eq 2 ] || { echo "${output}"; false; }
  [[ "${output}" == *"is not a commit"* ]]
  [ "$(jq '.extra_commits // [] | length' "${state_file}")" -eq 0 ]
}

@test "EXTRA_COMMIT_ERROR: a replace ref cannot make a non-commit object read as a commit" {
  # `git cat-file -t` honours `refs/replace/*`, so a blob whose id a replacement ref points at a
  # commit reports its type as `commit` -- measured. The type check would then accept an id that is
  # not a commit, which is the one thing it exists to refuse, so the read is taken with
  # `--no-replace-objects`: the question is what the object IS, not what a ref says to read instead.
  blob=$(git -C "${repo_dir}" rev-parse HEAD:f.txt)
  git -C "${repo_dir}" replace -f "${blob}" "${extra_sha}"
  [ "$(git -C "${repo_dir}" cat-file -t "${blob}")" = "commit" ]

  run bash -c "printf '{\"sha\":\"${blob}\",\"round\":1,\"reason\":\"r\"}' | '${SCRIPT}' '${repo_dir}' '${state_file}'"
  [ "${status}" -eq 2 ] || { echo "${output}"; false; }
  [[ "${output}" == *"is not a commit"* ]]
  [ "$(jq '.extra_commits // [] | length' "${state_file}")" -eq 0 ]
}

@test "a state-side sha resolves through object ids too, so a hex branch name cannot capture it" {
  # The incoming sha goes through `--disambiguate`, but the STATE side went back through
  # `rev-parse <s>^{commit}`, which consults refs. With `deadbeef` in extra_commits, no object
  # under that prefix, and a branch of that name pointing at the commit being recorded, the state
  # entry normalized to that commit and the recorder reported EXTRA_COMMIT_RECORDED while
  # recording nothing -- the real commit dropped, the bogus entry and its reason left in place.
  git -C "${repo_dir}" branch deadbeef "${extra_sha}"
  jq '.extra_commits = [{sha: "deadbeef", round: 1, reason: "an unresolvable historical value"}]' \
    "${state_file}" > "${state_file}.tmp" && mv "${state_file}.tmp" "${state_file}"

  run bash -c "printf '{\"sha\":\"${extra_sha}\",\"round\":1,\"reason\":\"the real bump\"}' | '${SCRIPT}' '${repo_dir}' '${state_file}'"
  [ "${status}" -eq 0 ] || { echo "${output}"; false; }
  [ "$(jq '.extra_commits | length' "${state_file}")" -eq 2 ]
  [ "$(jq -r '.extra_commits[1].sha' "${state_file}")" = "${extra_sha}" ]
  [ "$(jq -r '.extra_commits[1].reason' "${state_file}")" = "the real bump" ]
  # The unresolvable historical value is still kept verbatim -- soft normalization, not a rewrite.
  [ "$(jq -r '.extra_commits[0].sha' "${state_file}")" = "deadbeef" ]
}

@test "EXTRA_COMMIT_ERROR: an ambiguous recorded prefix that covers this commit is refused, not appended twice" {
  # An abbreviation that was unique when it was recorded can become ambiguous later. While it is,
  # soft normalization keeps the short value, so the incoming full sha matches neither the ledger
  # collision check nor the idempotence check and the same commit is recorded a second time. The
  # narrow case that produces that -- ambiguous prefix, and one of its candidates IS this commit --
  # stops the run instead; any other ambiguous prefix is unrelated to the call and stays soft.
  #
  # `--disambiguate` is stubbed rather than a real 4-hex collision being mined: what is under test is
  # how this script reads git's answer, and building a genuine prefix collision costs thousands of
  # objects for a coin flip. Every other git call goes straight through.
  real_git=$(command -v git)
  short="${extra_sha:0:6}"
  cat > "${BATS_TEST_TMPDIR}/fake-git" <<EOF
#!/usr/bin/env bash
for a in "\$@"; do
  case "\$a" in
    --disambiguate=${short})
      printf '%s\n' "${extra_sha}" "0000000000000000000000000000000000000000"
      exit 0 ;;
  esac
done
exec "${real_git}" "\$@"
EOF
  chmod +x "${BATS_TEST_TMPDIR}/fake-git"

  jq --arg s "${short}" '.extra_commits = [{sha: $s, round: 1, reason: "recorded when it was unique"}]' \
    "${state_file}" > "${state_file}.t" && mv "${state_file}.t" "${state_file}"

  run bash -c "printf '{\"sha\":\"${extra_sha}\",\"round\":1,\"reason\":\"r\"}' | GIT_BIN='${BATS_TEST_TMPDIR}/fake-git' '${SCRIPT}' '${repo_dir}' '${state_file}'"
  [ "${status}" -eq 2 ] || { echo "${output}"; false; }
  [[ "${output}" == *"ambiguous prefix"* ]]
  [[ "${output}" == *"${extra_sha}"* ]]
  [ "$(jq '.extra_commits | length' "${state_file}")" -eq 1 ]
  [ "$(jq -r '.extra_commits[0].sha' "${state_file}")" = "${short}" ]
}

@test "an ambiguous ledger prefix covering the incoming extra commit also fails without mutation" {
  real_git=$(command -v git)
  short="${extra_sha:0:6}"
  cat > "${BATS_TEST_TMPDIR}/fake-git" <<EOF
#!/usr/bin/env bash
for arg in "\$@"; do
  case "\$arg" in
    --disambiguate=${short})
      printf '%s\n' "${extra_sha}" "0000000000000000000000000000000000000000"
      exit 0 ;;
  esac
done
exec "${real_git}" "\$@"
EOF
  chmod +x "${BATS_TEST_TMPDIR}/fake-git"
  jq --arg s "${short}" '.ledger[0].commits = [$s]' "${state_file}" > "${state_file}.tmp"
  mv "${state_file}.tmp" "${state_file}"
  cp "${state_file}" "${state_file}.before"

  run bash -c "printf '{\"sha\":\"${extra_sha}\",\"round\":1,\"reason\":\"r\"}' | GIT_BIN='${BATS_TEST_TMPDIR}/fake-git' '${SCRIPT}' '${repo_dir}' '${state_file}'"
  [ "${status}" -eq 2 ]
  [[ "${output}" == EXTRA_COMMIT_ERROR=*"ambiguous prefix"*"${extra_sha}"* ]]
  cmp "${state_file}.before" "${state_file}"
}

@test "a state sha carrying a tab cannot inject a normalization mapping and fake the no-op" {
  # Nothing constrains what a `.sha` STRING in the state file holds (step 0 types the container,
  # not its members). If the normalization map were hand-written TSV split with `split("\t")`, an
  # entry recorded as `"beefbe<TAB><the sha being recorded>"` would read as the mapping
  # `beefbe -> <the sha being recorded>`, the legitimate `beefbe` entry would normalize onto the
  # incoming commit, and the run would print `EXTRA_COMMIT_RECORDED` having recorded nothing.
  jq --arg s "${extra_sha}" '.extra_commits = [
      {sha: "beefbe", round: 1, reason: "an older abbreviated entry"},
      {sha: ("beefbe\t" + $s), round: 1, reason: "a value carrying a tab"}]' \
    "${state_file}" > "${state_file}.t" && mv "${state_file}.t" "${state_file}"

  run bash -c "printf '{\"sha\":\"${extra_sha}\",\"round\":1,\"reason\":\"must be recorded\"}' | '${SCRIPT}' '${repo_dir}' '${state_file}'"
  [ "${status}" -eq 0 ] || { echo "${output}"; false; }
  [[ "${output}" == "EXTRA_COMMIT_RECORDED sha=${extra_sha} round=1" ]]
  # The success line is only true if the commit is actually there afterwards.
  [ "$(jq '.extra_commits | length' "${state_file}")" -eq 3 ]
  [ "$(jq -r --arg s "${extra_sha}" '[.extra_commits[] | select(.sha == $s)] | length' "${state_file}")" -eq 1 ]
}

@test "EXTRA_COMMIT_ERROR: the same commit recorded twice is refused, whichever order it sits in" {
  # Normalization makes two entries able to name one commit -- a short sha and a full one. Reading
  # `.[0]` of the matches would make the answer depend on ARRAY ORDER, so both orders run here and
  # both must refuse with the state file unchanged.
  short=$(git -C "${repo_dir}" rev-parse --short=8 "${extra_sha}")
  for order in short-first full-first; do
    if [ "${order}" = short-first ]; then
      entries="[{\"sha\":\"${short}\",\"round\":1,\"reason\":\"older\",\"challenger\":[{\"commit\":\"${short}\",\"verdict\":\"CONFIRMED\"}]},{\"sha\":\"${extra_sha}\",\"round\":2,\"reason\":\"newer\"}]"
    else
      entries="[{\"sha\":\"${extra_sha}\",\"round\":2,\"reason\":\"newer\"},{\"sha\":\"${short}\",\"round\":1,\"reason\":\"older\",\"challenger\":[{\"commit\":\"${short}\",\"verdict\":\"CONFIRMED\"}]}]"
    fi
    jq --argjson e "${entries}" '.round = 2 | .extra_commits = $e' "${state_file}" > "${state_file}.t" \
      && mv "${state_file}.t" "${state_file}"
    before=$(cat "${state_file}")

    run bash -c "printf '{\"sha\":\"${extra_sha}\",\"round\":2,\"reason\":\"resume\"}' | '${SCRIPT}' '${repo_dir}' '${state_file}'"
    [ "${status}" -eq 2 ] || { echo "${order}: ${output}"; false; }
    [[ "${output}" == *"is recorded 2 times in extra_commits"* ]] || { echo "${order}: ${output}"; false; }
    [[ "${output}" != *EXTRA_COMMIT_RECORDED* ]]
    [ "$(cat "${state_file}")" = "${before}" ]
  done
}

@test "EXTRA_COMMIT_ERROR: a matched entry with no usable round is refused, not appended alongside" {
  # Whether the sha matched is the match COUNT, not whether a round could be read off the match.
  # Step 0 types the container rather than its members, so an entry whose `round` is absent or
  # `null` would read as "not recorded yet" under `.[0].round // empty`, and the script would
  # append a SECOND entry for a commit already there.
  # `"1"` is the case a shell character test cannot see: `jq -r` stringifies it to `1`, which
  # compares equal to the payload's numeric round. The scripts named in the writer's contract
  # filter with `.round == $r`, which a string never satisfies, so the entry stays invisible to
  # the round it claims. The round is typed in jq, on the JSON value.
  for entry in '{"sha":"SHA","reason":"no round key at all"}' '{"sha":"SHA","round":null,"reason":"null round"}' '{"sha":"SHA","round":0,"reason":"zero"}' '{"sha":"SHA","round":"1","reason":"a string round"}' '{"sha":"SHA","round":1.5,"reason":"not an integer"}'; do
    jq --argjson e "[${entry//SHA/${extra_sha}}]" '.extra_commits = $e' "${state_file}" > "${state_file}.t" \
      && mv "${state_file}.t" "${state_file}"
    before=$(cat "${state_file}")

    run bash -c "printf '{\"sha\":\"${extra_sha}\",\"round\":1,\"reason\":\"resume\"}' | '${SCRIPT}' '${repo_dir}' '${state_file}'"
    [ "${status}" -eq 2 ] || { echo "accepted ${entry}: ${output}"; false; }
    [[ "${output}" == *"not a positive integer number"* ]] || { echo "${output}"; false; }
    [[ "${output}" != *EXTRA_COMMIT_RECORDED* ]]
    [ "$(cat "${state_file}")" = "${before}" ]
    [ "$(jq '.extra_commits | length' "${state_file}")" -eq 1 ]
  done
}

@test "EXTRA_COMMIT_ERROR: a state read that jq cannot evaluate stops the write instead of passing vacuously" {
  # Step 0 checks that `extra_commits` is an ARRAY; it says nothing about what is inside one. An
  # entry whose `.sha` is a number makes the idempotence read's `$m[.sha]` raise "Cannot index
  # object with number" -- and this script sets `-uo pipefail`, not `-e`, so an UNCHECKED read
  # would leave `existing_round` empty and pass the guard for the one reason it may never pass:
  # it never ran.
  jq --arg s "${extra_sha}" '.extra_commits = [
      {sha: 12345, round: 1, reason: "written by something else"},
      {sha: $s, round: 1, reason: "already here", challenger: [{commit: $s, verdict: "CONFIRMED"}]}]' \
    "${state_file}" > "${state_file}.t" && mv "${state_file}.t" "${state_file}"
  before=$(cat "${state_file}")

  run bash -c "printf '{\"sha\":\"${extra_sha}\",\"round\":1,\"reason\":\"r\"}' | '${SCRIPT}' '${repo_dir}' '${state_file}'"
  [ "${status}" -eq 2 ] || { echo "${output}"; false; }
  [[ "${output}" == *"EXTRA_COMMIT_ERROR"* ]]
  [[ "${output}" == *"idempotence check could not be evaluated"* ]]
  [[ "${output}" != *"EXTRA_COMMIT_RECORDED"* ]]
  # Nothing appended, and the challenger history still sits on the entry that owns it.
  [ "$(cat "${state_file}")" = "${before}" ]
}

@test "an ambiguous recorded prefix unrelated to this commit stays soft" {
  # The other side of that narrowing: an ambiguous entry that does not cover the commit being
  # recorded is still just an unresolvable historical value, and must not block the write.
  real_git=$(command -v git)
  cat > "${BATS_TEST_TMPDIR}/fake-git" <<EOF
#!/usr/bin/env bash
for a in "\$@"; do
  case "\$a" in
    --disambiguate=beefbe)
      printf '%s\n' "1111111111111111111111111111111111111111" "2222222222222222222222222222222222222222"
      exit 0 ;;
  esac
done
exec "${real_git}" "\$@"
EOF
  chmod +x "${BATS_TEST_TMPDIR}/fake-git"

  jq '.extra_commits = [{sha: "beefbe", round: 1, reason: "someone else entirely"}]' \
    "${state_file}" > "${state_file}.t" && mv "${state_file}.t" "${state_file}"

  run bash -c "printf '{\"sha\":\"${extra_sha}\",\"round\":1,\"reason\":\"r\"}' | GIT_BIN='${BATS_TEST_TMPDIR}/fake-git' '${SCRIPT}' '${repo_dir}' '${state_file}'"
  [ "${status}" -eq 0 ] || { echo "${output}"; false; }
  [ "$(jq '.extra_commits | length' "${state_file}")" -eq 2 ]
  [ "$(jq -r '.extra_commits[1].sha' "${state_file}")" = "${extra_sha}" ]
}

@test "a ledger sha that no longer resolves still blocks nothing and stays verbatim" {
  # The other half of soft normalization, pinned against the narrowing above: a ledger row whose
  # sha this checkout cannot resolve at all must neither fail the run nor be rewritten.
  jq --arg s "0000000000000000000000000000000000000000" \
    '.ledger = [{comment_id: 111, round: 1, commits: [$s]}]' \
    "${state_file}" > "${state_file}.tmp" && mv "${state_file}.tmp" "${state_file}"

  run bash -c "printf '{\"sha\":\"${extra_sha}\",\"round\":1,\"reason\":\"r\"}' | '${SCRIPT}' '${repo_dir}' '${state_file}'"
  [ "${status}" -eq 0 ] || { echo "${output}"; false; }
  [ "$(jq -r '.extra_commits[0].sha' "${state_file}")" = "${extra_sha}" ]
  [ "$(jq -r '.ledger[0].commits[0]' "${state_file}")" = "0000000000000000000000000000000000000000" ]
}

@test "a genuine sha, full or abbreviated, still records through the object-id lookup" {
  # Polarity check: the narrowing must not reject the ordinary case it sits in front of.
  head_sha=$(git -C "${repo_dir}" rev-parse HEAD)
  run bash -c "printf '{\"sha\":\"${head_sha:0:8}\",\"round\":1,\"reason\":\"r\"}' | '${SCRIPT}' '${repo_dir}' '${state_file}'"
  [ "${status}" -eq 0 ]
  [ "$(jq -r '.extra_commits[0].sha' "${state_file}")" = "${head_sha}" ]
}

# --- supersedes ------------------------------------------------------------------

@test "supersedes absent is recorded as null" {
  run bash -c "printf '{\"sha\":\"${extra_sha}\",\"round\":1,\"reason\":\"bump\"}' | '${SCRIPT}' '${repo_dir}' '${state_file}'"
  [ "${status}" -eq 0 ] || { echo "${output}"; false; }
  [ "$(jq -r '.extra_commits[0].supersedes' "${state_file}")" = "null" ]
}

@test "supersedes explicit null is recorded as null" {
  run bash -c "printf '{\"sha\":\"${extra_sha}\",\"round\":1,\"reason\":\"bump\",\"supersedes\":null}' | '${SCRIPT}' '${repo_dir}' '${state_file}'"
  [ "${status}" -eq 0 ] || { echo "${output}"; false; }
  [ "$(jq -r '.extra_commits[0].supersedes' "${state_file}")" = "null" ]
}

@test "supersedes naming an existing same-round entry is resolved to full length and stored" {
  # Seed the entry being superseded directly -- it names the same "bump" fixture commit
  # (extra_sha) the happy-path test records, so this pins the write shape without depending on a
  # prior script call.
  jq --arg s "${extra_sha}" '.extra_commits = [{sha: $s, round: 1, reason: "first attempt", supersedes: null}]' \
    "${state_file}" > "${state_file}.tmp" && mv "${state_file}.tmp" "${state_file}"

  echo four > "${repo_dir}/f.txt"
  git -C "${repo_dir}" commit -q -am "reworked bump"
  rework_sha=$(git -C "${repo_dir}" rev-parse HEAD)

  # `short_extra` (7-char abbreviation of extra_sha) is already computed by setup().
  run bash -c "printf '{\"sha\":\"${rework_sha}\",\"round\":1,\"reason\":\"reworked bump\",\"supersedes\":\"${short_extra}\"}' | '${SCRIPT}' '${repo_dir}' '${state_file}'"
  [ "${status}" -eq 0 ] || { echo "${output}"; false; }
  [ "$(jq -r '.extra_commits[1].sha' "${state_file}")" = "${rework_sha}" ]
  recorded_supersedes=$(jq -r '.extra_commits[1].supersedes' "${state_file}")
  [ "${recorded_supersedes}" = "${extra_sha}" ]
  [ "${#recorded_supersedes}" -eq 40 ]
}

@test "EXTRA_COMMIT_ERROR: supersedes of the wrong shape is rejected, state untouched" {
  before=$(cat "${state_file}")
  for bad in '"not-hex"' '"ab"' '123' '{}' '[]' 'true'; do
    run bash -c "printf '{\"sha\":\"${extra_sha}\",\"round\":1,\"reason\":\"bump\",\"supersedes\":${bad}}' | '${SCRIPT}' '${repo_dir}' '${state_file}'"
    [ "${status}" -eq 2 ] || { echo "accepted supersedes=${bad}: ${output}"; false; }
    [[ "${output}" == *"'supersedes'"*"4-40 hex"* ]] || { echo "${output}"; false; }
  done
  after=$(cat "${state_file}")
  [ "${before}" = "${after}" ]
}

@test "EXTRA_COMMIT_ERROR: an unresolvable supersedes is rejected" {
  before=$(cat "${state_file}")
  run bash -c "printf '{\"sha\":\"${extra_sha}\",\"round\":1,\"reason\":\"bump\",\"supersedes\":\"deadbeefdeadbeefdeadbeefdeadbeefdeadbeef\"}' | '${SCRIPT}' '${repo_dir}' '${state_file}'"
  [ "${status}" -eq 2 ] || { echo "${output}"; false; }
  [[ "${output}" == *"no object in"* ]]
  [[ "${output}" == *"deadbeefdeadbeefdeadbeefdeadbeefdeadbeef"* ]]
  after=$(cat "${state_file}")
  [ "${before}" = "${after}" ]
}

@test "EXTRA_COMMIT_ERROR: supersedes cannot name the entry's own sha" {
  before=$(cat "${state_file}")
  run bash -c "printf '{\"sha\":\"${extra_sha}\",\"round\":1,\"reason\":\"bump\",\"supersedes\":\"${extra_sha}\"}' | '${SCRIPT}' '${repo_dir}' '${state_file}'"
  [ "${status}" -eq 2 ] || { echo "${output}"; false; }
  [[ "${output}" == *"cannot supersede itself"* ]]
  after=$(cat "${state_file}")
  [ "${before}" = "${after}" ]
}

@test "EXTRA_COMMIT_ERROR: supersedes naming a commit not in extra_commits is rejected" {
  # A real, resolvable commit -- just never recorded as an extra_commits entry.
  before=$(cat "${state_file}")
  run bash -c "printf '{\"sha\":\"${extra_sha}\",\"round\":1,\"reason\":\"bump\",\"supersedes\":\"${fix_sha}\"}' | '${SCRIPT}' '${repo_dir}' '${state_file}'"
  [ "${status}" -eq 2 ] || { echo "${output}"; false; }
  [[ "${output}" == *"not recorded in this state file's extra_commits"* ]]
  after=$(cat "${state_file}")
  [ "${before}" = "${after}" ]
}

@test "EXTRA_COMMIT_ERROR: supersedes naming an entry from a different round is rejected" {
  jq --arg s "${fix_sha}" '.extra_commits = [{sha: $s, round: 1, reason: "wrong ledger collision avoided", supersedes: null}]' \
    "${state_file}" > "${state_file}.tmp" && mv "${state_file}.tmp" "${state_file}"
  # fix_sha would collide with the ledger row, so use a dedicated commit instead.
  echo four > "${repo_dir}/f.txt"
  git -C "${repo_dir}" commit -q -am "an older round's own commit"
  older_sha=$(git -C "${repo_dir}" rev-parse HEAD)
  jq --arg s "${older_sha}" '.extra_commits = [{sha: $s, round: 1, reason: "an older round entry", supersedes: null}]' \
    "${state_file}" > "${state_file}.tmp" && mv "${state_file}.tmp" "${state_file}"

  jq '.round = 2' "${state_file}" > "${state_file}.tmp" && mv "${state_file}.tmp" "${state_file}"
  before=$(cat "${state_file}")

  run bash -c "printf '{\"sha\":\"${extra_sha}\",\"round\":2,\"reason\":\"a round-2 rework\",\"supersedes\":\"${older_sha}\"}' | '${SCRIPT}' '${repo_dir}' '${state_file}'"
  [ "${status}" -eq 2 ] || { echo "${output}"; false; }
  [[ "${output}" == *"recorded under round 1, but this entry is being recorded under round 2"* ]]
  after=$(cat "${state_file}")
  [ "${before}" = "${after}" ]
}

@test "the idempotent same-sha-same-round resume does not overwrite an existing entry's supersedes" {
  echo four > "${repo_dir}/f.txt"
  git -C "${repo_dir}" commit -q -am "an older entry to supersede"
  older_sha=$(git -C "${repo_dir}" rev-parse HEAD)
  jq --arg s "${older_sha}" '.extra_commits = [{sha: $s, round: 1, reason: "older", supersedes: null}]' \
    "${state_file}" > "${state_file}.tmp" && mv "${state_file}.tmp" "${state_file}"

  run bash -c "printf '{\"sha\":\"${extra_sha}\",\"round\":1,\"reason\":\"rework\",\"supersedes\":\"${older_sha}\"}' | '${SCRIPT}' '${repo_dir}' '${state_file}'"
  [ "${status}" -eq 0 ] || { echo "${output}"; false; }
  [ "$(jq -r '.extra_commits[1].supersedes' "${state_file}")" = "${older_sha}" ]

  # Resume the SAME sha/round, this time with supersedes omitted -- the no-op must leave the
  # already-recorded supersedes value alone, never null it out.
  run bash -c "printf '{\"sha\":\"${extra_sha}\",\"round\":1,\"reason\":\"rework\"}' | '${SCRIPT}' '${repo_dir}' '${state_file}'"
  [ "${status}" -eq 0 ] || { echo "${output}"; false; }
  [ "$(jq -r '.extra_commits[1].supersedes' "${state_file}")" = "${older_sha}" ]
  [ "$(jq '.extra_commits | length' "${state_file}")" -eq 2 ]
}

# --- immutable idempotent re-entry -----------------------------------------------

@test "EXTRA_COMMIT_ERROR: re-entry cannot backfill a previously null supersedes link" {
  echo four > "${repo_dir}/f.txt"
  git -C "${repo_dir}" commit -q -am "older extra"
  older_sha=$(git -C "${repo_dir}" rev-parse HEAD)
  jq --arg old "${older_sha}" --arg current "${extra_sha}" \
    '.extra_commits = [{sha:$old, round:1, reason:"older", supersedes:null},
                       {sha:$current, round:1, reason:"original reason", supersedes:null,
                        challenger:[{commit:$current, verdict:"CONFIRMED"}]}]' \
    "${state_file}" > "${state_file}.tmp" && mv "${state_file}.tmp" "${state_file}"
  cp "${state_file}" "${state_file}.before"

  run bash -c "printf '{\"sha\":\"${extra_sha}\",\"round\":1,\"reason\":\"replacement reason\",\"supersedes\":\"${older_sha}\"}' | '${SCRIPT}' '${repo_dir}' '${state_file}'"
  [ "${status}" -eq 2 ] || { echo "${output}"; false; }
  [[ "${output}" == EXTRA_COMMIT_ERROR=*stored*null*requested*"${older_sha}"* ]]
  [[ "${output}" != *EXTRA_COMMIT_RECORDED* ]]
  cmp "${state_file}.before" "${state_file}"
}

@test "EXTRA_COMMIT_ERROR: re-entry cannot replace one non-null supersedes link with another" {
  for label in older-a older-b; do
    echo "${label}" > "${repo_dir}/${label}"
    git -C "${repo_dir}" add "${label}"
    git -C "${repo_dir}" commit -q -m "${label}"
    eval "${label//-/_}_sha=\$(git -C \"${repo_dir}\" rev-parse HEAD)"
  done
  jq --arg a "${older_a_sha}" --arg b "${older_b_sha}" --arg current "${extra_sha}" \
    '.extra_commits = [{sha:$a, round:1, reason:"a", supersedes:null},
                       {sha:$b, round:1, reason:"b", supersedes:null},
                       {sha:$current, round:1, reason:"original", supersedes:$a,
                        challenger:[{commit:$current, verdict:"REFUTED", failure_scenario:"kept"}]}]' \
    "${state_file}" > "${state_file}.tmp" && mv "${state_file}.tmp" "${state_file}"
  cp "${state_file}" "${state_file}.before"

  run bash -c "printf '{\"sha\":\"${extra_sha}\",\"round\":1,\"reason\":\"replacement\",\"supersedes\":\"${older_b_sha}\"}' | '${SCRIPT}' '${repo_dir}' '${state_file}'"
  [ "${status}" -eq 2 ] || { echo "${output}"; false; }
  [[ "${output}" == *stored*"${older_a_sha}"*requested*"${older_b_sha}"* ]]
  [[ "${output}" != *EXTRA_COMMIT_RECORDED* ]]
  cmp "${state_file}.before" "${state_file}"
}

@test "idempotent re-entry accepts equal short/full links and preserves every stored byte" {
  echo four > "${repo_dir}/f.txt"
  git -C "${repo_dir}" commit -q -am "older extra"
  older_sha=$(git -C "${repo_dir}" rev-parse HEAD)
  older_short=$(git -C "${repo_dir}" rev-parse --short=8 "${older_sha}")
  jq --arg old "${older_short}" --arg current "${extra_sha}" \
    '.extra_commits = [{sha:$old, round:1, reason:"older short", supersedes:null},
                       {sha:$current, round:1, reason:"stored reason", supersedes:$old,
                        challenger:[{commit:$current, verdict:"CONFIRMED", notes:"kept"}]}]' \
    "${state_file}" > "${state_file}.tmp" && mv "${state_file}.tmp" "${state_file}"
  cp "${state_file}" "${state_file}.before"

  run bash -c "printf '{\"sha\":\"${extra_sha}\",\"round\":1,\"reason\":\"ignored\",\"supersedes\":\"${older_sha}\"}' | '${SCRIPT}' '${repo_dir}' '${state_file}'"
  [ "${status}" -eq 0 ] || { echo "${output}"; false; }
  [[ "${output}" == "EXTRA_COMMIT_RECORDED sha=${extra_sha} round=1" ]]
  cmp "${state_file}.before" "${state_file}"
}

@test "strict invalid supersedes validation precedes immutable re-entry comparison" {
  jq --arg current "${extra_sha}" \
    '.extra_commits = [{sha:$current, round:1, reason:"stored", supersedes:null}]' \
    "${state_file}" > "${state_file}.tmp" && mv "${state_file}.tmp" "${state_file}"
  cp "${state_file}" "${state_file}.before"

  run bash -c "printf '{\"sha\":\"${extra_sha}\",\"round\":1,\"reason\":\"ignored\",\"supersedes\":\"deadbeefdeadbeefdeadbeefdeadbeefdeadbeef\"}' | '${SCRIPT}' '${repo_dir}' '${state_file}'"
  [ "${status}" -eq 2 ]
  [[ "${output}" == *"no object in"* ]]
  [[ "${output}" != *"stored"*"requested"* ]]
  [[ "${output}" != *EXTRA_COMMIT_RECORDED* ]]
  cmp "${state_file}.before" "${state_file}"
}
