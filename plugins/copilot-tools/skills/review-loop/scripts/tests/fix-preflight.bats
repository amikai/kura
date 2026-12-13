#!/usr/bin/env bats
# Tests for fix-preflight.sh -- the checkout assertions that run in the orchestrator's own Step 4,
# before it edits anything. Real git repo for the git reads, stubbed `gh` for the PR head facts.

load 'test_helper'

SCRIPT="${BATS_TEST_DIRNAME}/../fix-preflight.sh"

setup() {
  setup_stub_path

  repo_dir="${BATS_TEST_TMPDIR}/checkout"
  state_file="${BATS_TEST_TMPDIR}/state.json"

  git init -q -b feature/x "${repo_dir}"
  git -C "${repo_dir}" config user.email test@example.com
  git -C "${repo_dir}" config user.name "Test"

  echo one > "${repo_dir}/f.txt"
  git -C "${repo_dir}" add f.txt
  git -C "${repo_dir}" commit -q -m "base commit"
  head_sha=$(git -C "${repo_dir}" rev-parse HEAD)

  jq -n '{schema: 4, round: 1, owner: "charliie-dev", repo: "meta", pr: 116, ledger: []}' \
    > "${state_file}"

  # Default stub: the PR's head is this checkout's branch, at this checkout's HEAD.
  stub_gh_head "feature/x" "${head_sha}"
}

stub_gh_head() {  # <head_ref> <head_sha>
  stub_bin gh <<EOF
#!/usr/bin/env bash
printf '%s\n%s\n' "$1" "$2"
EOF
}

@test "happy path: reports PREFLIGHT_OK with the head facts it read" {
  run "${SCRIPT}" "${repo_dir}" "${state_file}"
  [ "${status}" -eq 0 ]
  [ "${output}" = "PREFLIGHT_OK head_ref=feature/x head_sha=${head_sha}" ]
}

@test "advisory gh stderr on a successful read stays out of the parsed head facts" {
  stub_bin gh <<EOF
#!/usr/bin/env bash
printf '%s\n' 'hint: if you need to wait for this pull request, use this instead of polling:' >&2
printf '%s\n' '    gh event listen --resource https://github.com/o/r/pull/1' >&2
printf '%s\n%s\n' "feature/x" "${head_sha}"
EOF
  run "${SCRIPT}" "${repo_dir}" "${state_file}"
  [ "${status}" -eq 0 ]
  [ "${output}" = "PREFLIGHT_OK head_ref=feature/x head_sha=${head_sha}" ]
}

@test "local HEAD ahead of the PR head still passes -- this round's own commits sit on top" {
  echo two > "${repo_dir}/f.txt"
  git -C "${repo_dir}" commit -q -am "this round's fix"

  run "${SCRIPT}" "${repo_dir}" "${state_file}"
  [ "${status}" -eq 0 ]
  [[ "${output}" == PREFLIGHT_OK* ]]
}

@test "wrong branch: names both the current branch and the expected head ref" {
  git -C "${repo_dir}" checkout -q -b some-other-branch

  run "${SCRIPT}" "${repo_dir}" "${state_file}"
  [ "${status}" -eq 2 ]
  [[ "${output}" == PREFLIGHT_FAILED\ kind=checkout\ detail=* ]]
  [[ "${output}" == *"on branch 'some-other-branch'"* ]]
  [[ "${output}" == *"'feature/x'"* ]]
}

@test "detached HEAD is reported as such, not as a branch-name mismatch" {
  git -C "${repo_dir}" checkout -q --detach

  run "${SCRIPT}" "${repo_dir}" "${state_file}"
  [ "${status}" -eq 2 ]
  [[ "${output}" == *"detached HEAD"* ]]
}

@test "dirty tree: fails and reports how many entries it found" {
  echo scratch > "${repo_dir}/untracked.txt"

  run "${SCRIPT}" "${repo_dir}" "${state_file}"
  [ "${status}" -eq 2 ]
  [[ "${output}" == *"not clean"* ]]
  [[ "${output}" == *"untracked.txt"* ]]
}

@test "an unreadable working tree fails closed, never as a clean one" {
  # `status --porcelain` prints nothing on a corrupt index, an unreadable object store, or a held
  # lock. Discarding its exit code and testing only for empty output read that as "clean", and the
  # run went on to report PREFLIGHT_OK -- past the only clean-tree guard there is.
  cat > "${STUB_BIN}/failing-git" <<EOF
#!/usr/bin/env bash
if [ "\$3" = "status" ]; then
  echo "fatal: index file corrupt" >&2
  exit 128
fi
exec $(command -v git) "\$@"
EOF
  chmod +x "${STUB_BIN}/failing-git"

  GIT_BIN="${STUB_BIN}/failing-git" run "${SCRIPT}" "${repo_dir}" "${state_file}"
  [ "${status}" -eq 2 ]
  [[ "${output}" == *"git status failed"* ]]
  [[ "${output}" == *"index file corrupt"* ]]
  [[ "${output}" != *PREFLIGHT_OK* ]]
}

@test "an unreadable current branch is not reported as a detached HEAD" {
  # Same shape one check earlier: an empty string from a FAILED call means nothing, and calling it
  # "detached HEAD" sends the reader looking for a state that may not exist.
  cat > "${STUB_BIN}/failing-git" <<EOF
#!/usr/bin/env bash
if [ "\$3" = "branch" ]; then
  echo "fatal: not a git repository" >&2
  exit 128
fi
exec $(command -v git) "\$@"
EOF
  chmod +x "${STUB_BIN}/failing-git"

  GIT_BIN="${STUB_BIN}/failing-git" run "${SCRIPT}" "${repo_dir}" "${state_file}"
  [ "${status}" -eq 2 ]
  [[ "${output}" == *"could not read the current branch"* ]]
  [[ "${output}" != *"detached HEAD"* ]]
}

@test "diverged history: the PR head is not an ancestor of local HEAD" {
  # A sha that exists but is on an unrelated history: rewrite the branch so the recorded head_sha
  # is no longer reachable from HEAD.
  git -C "${repo_dir}" checkout -q --orphan rewritten
  echo other > "${repo_dir}/g.txt"
  git -C "${repo_dir}" add g.txt
  git -C "${repo_dir}" commit -q -m "unrelated history"
  git -C "${repo_dir}" branch -q -M feature/x

  run "${SCRIPT}" "${repo_dir}" "${state_file}"
  [ "${status}" -eq 2 ]
  [[ "${output}" == PREFLIGHT_FAILED\ kind=checkout\ detail=* ]]
  [[ "${output}" == *"is not an ancestor of local HEAD"* ]]
}

@test "an ancestry git could not decide is a read failure, not a divergence" {
  # `--is-ancestor` answers "no" with exit 1; anything else means it could not answer -- an
  # unreadable object, a corrupt database, a sha it cannot resolve. Read as a divergence, that
  # invites Step 4 to rebase or reset a repository whose history it just failed to read.
  cat > "${STUB_BIN}/git" <<'GITSTUB'
#!/usr/bin/env bash
for a in "$@"; do
  if [ "$a" = "merge-base" ]; then
    echo "fatal: bad object" >&2
    exit 128
  fi
done
exec /usr/bin/git "$@"
GITSTUB
  chmod +x "${STUB_BIN}/git"

  run "${SCRIPT}" "${repo_dir}" "${state_file}"
  [ "${status}" -eq 2 ]
  [[ "${output}" == PREFLIGHT_FAILED\ kind=read\ detail=* ]]
  [[ "${output}" == *"exited 128"* ]]
  [[ "${output}" != *"history diverged"* ]]
}

@test "a failed gh call is its own failure, never read as a passing branch check" {
  stub_bin gh <<'EOF'
#!/usr/bin/env bash
echo "HTTP 403: API rate limit exceeded" >&2
exit 1
EOF

  run "${SCRIPT}" "${repo_dir}" "${state_file}"
  [ "${status}" -eq 2 ]
  [[ "${output}" == PREFLIGHT_FAILED\ kind=read\ detail=* ]]
  [[ "${output}" == *"could not read the PR's head facts"* ]]
  [[ "${output}" == *"rate limit"* ]]
}

@test "a null head.ref from the API is a failure, not an empty-string branch comparison" {
  stub_gh_head "null" "${head_sha}"

  run "${SCRIPT}" "${repo_dir}" "${state_file}"
  [ "${status}" -eq 2 ]
  [[ "${output}" == *"no head.ref"* ]]
}

@test "an empty head.ref is reported as the ref, not shifted onto the sha check" {
  stub_gh_head "" "${head_sha}"

  run "${SCRIPT}" "${repo_dir}" "${state_file}"
  [ "${status}" -eq 2 ]
  [[ "${output}" == *"no head.ref"* ]]
  [[ "${output}" != *"no head.sha"* ]]
}

@test "a single-line head read is refused rather than compared against itself" {
  stub_bin gh <<'EOF'
#!/usr/bin/env bash
printf 'feature/x\n'
EOF

  run "${SCRIPT}" "${repo_dir}" "${state_file}"
  [ "${status}" -eq 2 ]
  [[ "${output}" == *"unreadable head"* ]]
}

@test "state file missing owner: named field, no gh call attempted" {
  jq 'del(.owner)' "${state_file}" > "${state_file}.tmp" && mv "${state_file}.tmp" "${state_file}"
  stub_bin gh <<'EOF'
#!/usr/bin/env bash
echo "gh should not have been called" >&2
exit 1
EOF

  run "${SCRIPT}" "${repo_dir}" "${state_file}"
  [ "${status}" -eq 2 ]
  [[ "${output}" == *"'owner' is missing or null"* ]]
}

@test "a state file with a non-array ledger is refused before anything is read out of it" {
  jq '.ledger = "nope"' "${state_file}" > "${state_file}.tmp" && mv "${state_file}.tmp" "${state_file}"

  run "${SCRIPT}" "${repo_dir}" "${state_file}"
  [ "${status}" -eq 2 ]
  [[ "${output}" == *"not a single JSON object with a ledger array"* ]]
}

@test "a missing state file is named, not treated as an empty one" {
  run "${SCRIPT}" "${repo_dir}" "${BATS_TEST_TMPDIR}/absent.json"
  [ "${status}" -eq 2 ]
  [[ "${output}" == *"state file not found"* ]]
}
