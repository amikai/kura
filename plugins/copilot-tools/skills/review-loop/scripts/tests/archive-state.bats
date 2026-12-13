#!/usr/bin/env bats
# Tests for archive-state.sh -- copies a review-loop state file into a durable, per-round archive
# under .git/ before SKILL.md's summarizer step deletes the live one. Uses a real git repo (the
# script resolves its destination with `git rev-parse --git-path`), no stubs except a pinned
# `date` in the same-second collision test.

load 'test_helper'

SCRIPT="${BATS_TEST_DIRNAME}/../archive-state.sh"

setup() {
  repo_dir="${BATS_TEST_TMPDIR}/checkout"
  git init -q "${repo_dir}"
  git -C "${repo_dir}" config user.email test@example.com
  git -C "${repo_dir}" config user.name "Test"

  state_file="${repo_dir}/state.json"
  jq -n '{schema:4, owner:"o", repo:"r", pr:42, baseline:0, round:3,
          phase:"round-closed", processed_reviews:[], ledger:[]}' > "${state_file}"

  archive_dir=$(cd "${repo_dir}" && git rev-parse --path-format=absolute --git-path copilot-review-loop-archive)
}

@test "happy path: archives to pr<PR>-round<N>-<ts>.json under .git/ and prints the path" {
  run bash -c "cd '${repo_dir}' && '${SCRIPT}' '${repo_dir}' '${state_file}'"
  [ "${status}" -eq 0 ]
  [[ "${output}" =~ ^STATE_ARCHIVED\ path=.*/copilot-review-loop-archive/pr42-round3-[0-9]{8}T[0-9]{6}Z\.json$ ]]

  dest="${output#STATE_ARCHIVED path=}"
  [ -f "${dest}" ]
  [[ "${dest}" == "${archive_dir}"/* ]]
  diff "${state_file}" "${dest}"
}

@test "the archive directory is created on first use" {
  [ ! -d "${archive_dir}" ]
  run bash -c "cd '${repo_dir}' && '${SCRIPT}' '${repo_dir}' '${state_file}'"
  [ "${status}" -eq 0 ]
  [ -d "${archive_dir}" ]
}

@test "the original state file is left untouched (copy, never move)" {
  run bash -c "cd '${repo_dir}' && '${SCRIPT}' '${repo_dir}' '${state_file}'"
  [ "${status}" -eq 0 ]
  [ -f "${state_file}" ]
  [ "$(jq -r '.round' "${state_file}")" = "3" ]
}

@test "two archives of the same round in the SAME SECOND get distinct names, neither overwritten" {
  # No `sleep 1`: with a second between the two runs the timestamps differ and the destination
  # never collides, so the one path that loses data is the one path the test would avoid.
  #
  # The contents differ so a clobber is detectable as more than a name collision.
  #
  # `date` is pinned so both runs are GUARANTEED to land in the same second. Without it the two
  # invocations can straddle a second boundary, in which case the timestamps differ, `ln` never
  # collides, and this negative control passes green without ever entering the `-2` fallback --
  # the same silent vacuity the removed `sleep 1` caused, just at a lower rate instead of always.
  # Test-local, not in `setup()`: every other test wants the real clock.
  stub="${BATS_TEST_TMPDIR}/stub"
  mkdir -p "${stub}"
  cat > "${stub}/date" <<'DATEEOF'
#!/usr/bin/env bash
echo "20260805T000000Z"
DATEEOF
  chmod +x "${stub}/date"

  jq '.pr=142 | .session_head="aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"' "${state_file}" \
    > "${state_file}.tmp" && mv "${state_file}.tmp" "${state_file}"
  run bash -c "cd '${repo_dir}' && PATH='${stub}:${PATH}' '${SCRIPT}' '${repo_dir}' '${state_file}'"
  [ "${status}" -eq 0 ]
  first="${output#STATE_ARCHIVED path=}"

  jq '.session_head="bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"' "${state_file}" \
    > "${state_file}.tmp" && mv "${state_file}.tmp" "${state_file}"
  run bash -c "cd '${repo_dir}' && PATH='${stub}:${PATH}' '${SCRIPT}' '${repo_dir}' '${state_file}'"
  [ "${status}" -eq 0 ]
  second="${output#STATE_ARCHIVED path=}"

  [ "${first}" != "${second}" ]
  # They must differ by the `-2` SUFFIX, not by timestamp: that is what proves the `ln` conflict
  # path ran. If the stub ever stops taking effect this fails loudly instead of letting the test go
  # quietly vacuous again.
  [[ "${second}" == *"-round3-20260805T000000Z-2.json" ]]
  [ -f "${first}" ]
  [ -f "${second}" ]
  [ "$(jq -r '.session_head' "${first}")" = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa" ]
  [ "$(jq -r '.session_head' "${second}")" = "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb" ]
}

@test "zero arguments are refused through the exact two-argument contract" {
  run "${SCRIPT}"
  [ "${status}" -eq 2 ]
  [ "${output}" = "ARCHIVE_ERROR=usage: archive-state.sh <repo_path> <state_file> -- expected exactly 2 arguments, got 0" ]
}

@test "one argument is refused through the exact two-argument contract" {
  run "${SCRIPT}" "${repo_dir}"
  [ "${status}" -eq 2 ]
  [ "${output}" = "ARCHIVE_ERROR=usage: archive-state.sh <repo_path> <state_file> -- expected exactly 2 arguments, got 1" ]
  [ ! -d "${archive_dir}" ]
}

@test "three arguments are refused through the exact two-argument contract" {
  run "${SCRIPT}" "${repo_dir}" "${state_file}" extra
  [ "${status}" -eq 2 ]
  [ "${output}" = "ARCHIVE_ERROR=usage: archive-state.sh <repo_path> <state_file> -- expected exactly 2 arguments, got 3" ]
  [ ! -d "${archive_dir}" ]
}

@test "a nonexistent state file is refused, never silently archived" {
  run "${SCRIPT}" "${repo_dir}" "${repo_dir}/does-not-exist.json"
  [ "${status}" -eq 2 ]
  [[ "${output}" == "ARCHIVE_ERROR="*"not found"* ]]
  [ ! -d "${archive_dir}" ]
}

@test "an empty (0-byte) state file is refused, not archived as a blessed empty file" {
  : > "${state_file}"
  run bash -c "cd '${repo_dir}' && '${SCRIPT}' '${repo_dir}' '${state_file}'"
  [ "${status}" -eq 2 ]
  [[ "${output}" == "ARCHIVE_ERROR="* ]]
  [ ! -d "${archive_dir}" ]
}

@test "a JSON null root is refused" {
  echo 'null' > "${state_file}"
  run bash -c "cd '${repo_dir}' && '${SCRIPT}' '${repo_dir}' '${state_file}'"
  [ "${status}" -eq 2 ]
  [[ "${output}" == "ARCHIVE_ERROR="* ]]
}

@test "a non-object root (array) is refused" {
  echo '[1,2,3]' > "${state_file}"
  run bash -c "cd '${repo_dir}' && '${SCRIPT}' '${repo_dir}' '${state_file}'"
  [ "${status}" -eq 2 ]
  [[ "${output}" == "ARCHIVE_ERROR="* ]]
}

@test "two concatenated JSON documents are refused" {
  printf '{}\n{}\n' > "${state_file}"
  run bash -c "cd '${repo_dir}' && '${SCRIPT}' '${repo_dir}' '${state_file}'"
  [ "${status}" -eq 2 ]
  [[ "${output}" == "ARCHIVE_ERROR="* ]]
}

@test "schema 2 is refused with the delete-and-re-enter recovery before archiving" {
  jq '.schema = 2' "${state_file}" > "${state_file}.t" && mv "${state_file}.t" "${state_file}"
  run bash -c "cd '${repo_dir}' && '${SCRIPT}' '${repo_dir}' '${state_file}'"
  [ "${status}" -eq 2 ]
  [[ "${output}" == *"STATE_INCOMPATIBLE schema=2 expected=4 action=delete-state-and-re-enter"* ]]
  [ ! -d "${archive_dir}" ]
}

@test "an invalid archived review id is refused before archiving" {
  jq '.processed_reviews = [{round:1, review_ids:[0]}]' "${state_file}" > "${state_file}.t" \
    && mv "${state_file}.t" "${state_file}"
  run bash -c "cd '${repo_dir}' && '${SCRIPT}' '${repo_dir}' '${state_file}'"
  [ "${status}" -eq 2 ]
  [[ "${output}" == *"state validation failed"* ]]
  [[ "${output}" == *"review_ids must be a non-empty array of unique positive integers"* ]]
  [ ! -d "${archive_dir}" ]
}

@test "a missing top-level 'pr' field is refused" {
  jq 'del(.pr)' "${state_file}" > "${state_file}.t" && mv "${state_file}.t" "${state_file}"
  run bash -c "cd '${repo_dir}' && '${SCRIPT}' '${repo_dir}' '${state_file}'"
  [ "${status}" -eq 2 ]
  [[ "${output}" == *"no top-level 'pr' field"* ]]
}

@test "a non-integer 'pr' field is refused" {
  jq '.pr = "abc"' "${state_file}" > "${state_file}.t" && mv "${state_file}.t" "${state_file}"
  run bash -c "cd '${repo_dir}' && '${SCRIPT}' '${repo_dir}' '${state_file}'"
  [ "${status}" -eq 2 ]
  [[ "${output}" == *"'pr' is not a positive integer"* ]]
}

@test "a 'pr' that is a numeric STRING is refused, not accepted for its printed form" {
  # The test above is named for the field's type but only exercises a value that is also not
  # digits. `jq -r` stringifies before the shell sees the value, and the `case`/`-gt` pair can only
  # judge what was printed, so `"42"` needs a type check on the JSON value.
  jq '.pr = "42"' "${state_file}" > "${state_file}.t" && mv "${state_file}.t" "${state_file}"
  run bash -c "cd '${repo_dir}' && '${SCRIPT}' '${repo_dir}' '${state_file}'"
  [ "${status}" -eq 2 ]
  [[ "${output}" == *"'pr' is not a positive integer"* ]]
  [ ! -d "${archive_dir}" ]
}

@test "a 'round' that is a numeric STRING is refused, leading zeros included" {
  # Not a pedantic case: a string round is interpolated verbatim, so `"0042"` archives as
  # `round0042` where the correctly-typed 42 archives as `round42` -- two archives of one logical
  # round under different names, which is exactly what the collision suffix exists to prevent.
  jq '.round = "0042"' "${state_file}" > "${state_file}.t" && mv "${state_file}.t" "${state_file}"
  run bash -c "cd '${repo_dir}' && '${SCRIPT}' '${repo_dir}' '${state_file}'"
  [ "${status}" -eq 2 ]
  [[ "${output}" == *"'round' is not a positive integer"* ]]
  [ ! -d "${archive_dir}" ]
}

@test "a missing top-level 'round' field is refused" {
  jq 'del(.round)' "${state_file}" > "${state_file}.t" && mv "${state_file}.t" "${state_file}"
  run bash -c "cd '${repo_dir}' && '${SCRIPT}' '${repo_dir}' '${state_file}'"
  [ "${status}" -eq 2 ]
  [[ "${output}" == *"no top-level 'round' field"* ]]
}

@test "a zero or negative 'round' is refused" {
  jq '.round = 0' "${state_file}" > "${state_file}.t" && mv "${state_file}.t" "${state_file}"
  run bash -c "cd '${repo_dir}' && '${SCRIPT}' '${repo_dir}' '${state_file}'"
  [ "${status}" -eq 2 ]
  [[ "${output}" == *"'round' is not a positive integer"* ]]
}

@test "caller cwd does not select archive ownership" {
  outside="${BATS_TEST_TMPDIR}/caller-cwd"
  mkdir -p "${outside}"

  run bash -c "cd '${outside}' && '${SCRIPT}' '${repo_dir}' '${state_file}'"
  [ "${status}" -eq 0 ]
  dest="${output#STATE_ARCHIVED path=}"
  [[ "${dest}" == "${archive_dir}"/* ]]
  [ ! -d "${outside}/copilot-review-loop-archive" ]
}

@test "main checkout and linked worktree use their own git-path archive directories" {
  git -C "${repo_dir}" commit --allow-empty -qm "test: seed worktree"
  linked="${BATS_TEST_TMPDIR}/linked"
  git -C "${repo_dir}" worktree add -q --detach "${linked}" HEAD
  linked_archive=$(git -C "${linked}" rev-parse --path-format=absolute --git-path copilot-review-loop-archive)
  linked_state="${BATS_TEST_TMPDIR}/linked-state.json"
  cp "${state_file}" "${linked_state}"
  caller="${BATS_TEST_TMPDIR}/unrelated"
  mkdir -p "${caller}"

  run bash -c "cd '${caller}' && '${SCRIPT}' '${repo_dir}' '${state_file}'"
  [ "${status}" -eq 0 ]
  main_dest="${output#STATE_ARCHIVED path=}"
  [[ "${main_dest}" == "${archive_dir}"/* ]]

  run bash -c "cd '${caller}' && '${SCRIPT}' '${linked}' '${linked_state}'"
  [ "${status}" -eq 0 ]
  linked_dest="${output#STATE_ARCHIVED path=}"
  [[ "${linked_dest}" == "${linked_archive}"/* ]]
  [ "${archive_dir}" != "${linked_archive}" ]
}

@test "a state file outside the target repo is accepted and archived for that repo" {
  outside_state="${BATS_TEST_TMPDIR}/outside-state.json"
  cp "${state_file}" "${outside_state}"

  run "${SCRIPT}" "${repo_dir}" "${outside_state}"
  [ "${status}" -eq 0 ]
  dest="${output#STATE_ARCHIVED path=}"
  [[ "${dest}" == "${archive_dir}"/* ]]
  diff "${outside_state}" "${dest}"
}

@test "a nonexistent repo path is refused before state access or archive creation" {
  missing_repo="${BATS_TEST_TMPDIR}/missing-repo"

  run "${SCRIPT}" "${missing_repo}" "${BATS_TEST_TMPDIR}/missing-state.json"
  [ "${status}" -eq 2 ]
  [[ "${output}" == "ARCHIVE_ERROR=repo path is not a directory:"* ]]
  [[ "${output}" != *"state file"* ]]
}

@test "a non-Git directory is refused before state access or archive creation" {
  non_git="${BATS_TEST_TMPDIR}/non-git"
  mkdir -p "${non_git}"

  run "${SCRIPT}" "${non_git}" "${BATS_TEST_TMPDIR}/missing-state.json"
  [ "${status}" -eq 2 ]
  [[ "${output}" == "ARCHIVE_ERROR=repo path is not a Git worktree:"* ]]
  [ ! -d "${non_git}/copilot-review-loop-archive" ]
}

@test "invalid repo wins over a missing state file" {
  non_git="${BATS_TEST_TMPDIR}/non-git-missing"
  mkdir -p "${non_git}"

  run "${SCRIPT}" "${non_git}" "${BATS_TEST_TMPDIR}/missing-state.json"
  [ "${status}" -eq 2 ]
  [ "${output}" = "ARCHIVE_ERROR=repo path is not a Git worktree: ${non_git}" ]
}

@test "invalid repo wins over a malformed state file" {
  non_git="${BATS_TEST_TMPDIR}/non-git-malformed"
  mkdir -p "${non_git}"
  malformed="${BATS_TEST_TMPDIR}/malformed.json"
  printf '{' > "${malformed}"

  run "${SCRIPT}" "${non_git}" "${malformed}"
  [ "${status}" -eq 2 ]
  [ "${output}" = "ARCHIVE_ERROR=repo path is not a Git worktree: ${non_git}" ]
}

@test "a bare repository is refused as not a worktree before missing state access" {
  bare="${BATS_TEST_TMPDIR}/bare.git"
  git init -q --bare "${bare}"

  run "${SCRIPT}" "${bare}" "${BATS_TEST_TMPDIR}/missing-state.json"
  [ "${status}" -eq 2 ]
  [ "${output}" = "ARCHIVE_ERROR=repo path is not a Git worktree: ${bare}" ]
  [ ! -d "${bare}/copilot-review-loop-archive" ]
}

@test "a bare repository is refused as not a worktree before malformed state access" {
  bare="${BATS_TEST_TMPDIR}/bare-malformed.git"
  git init -q --bare "${bare}"
  malformed="${BATS_TEST_TMPDIR}/bare-malformed.json"
  printf '{' > "${malformed}"

  run "${SCRIPT}" "${bare}" "${malformed}"
  [ "${status}" -eq 2 ]
  [ "${output}" = "ARCHIVE_ERROR=repo path is not a Git worktree: ${bare}" ]
  [ ! -d "${bare}/copilot-review-loop-archive" ]
}
