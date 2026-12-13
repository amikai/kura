#!/usr/bin/env bats
# sync-pr-head.sh against a real bare remote and checkout; only `gh` (the PR head facts) is stubbed.

bats_require_minimum_version 1.5.0

load 'test_helper'

SCRIPT="${BATS_TEST_DIRNAME}/../sync-pr-head.sh"

setup() {
  setup_stub_path
  remote_dir="${BATS_TEST_TMPDIR}/remote.git"
  repo_dir="${BATS_TEST_TMPDIR}/checkout"
  other_dir="${BATS_TEST_TMPDIR}/other"
  state_file="${BATS_TEST_TMPDIR}/state.json"
  git init --bare -q "${remote_dir}"
  git clone -q "${remote_dir}" "${repo_dir}"
  git -C "${repo_dir}" checkout -q -b feature/x
  git -C "${repo_dir}" -c user.email=a@b -c user.name=a commit -q --allow-empty -m base
  git -C "${repo_dir}" push -q -u origin feature/x
  old_head=$(git -C "${repo_dir}" rev-parse HEAD)
  bash "${BATS_TEST_DIRNAME}/../create-state.sh" "${repo_dir}" "${state_file}" o r 7 waiting 0 "${old_head}" 11 >/dev/null
  jq '.phase = "round-closed" | .round = 2' "${state_file}" > "${state_file}.t" && mv "${state_file}.t" "${state_file}"
}

@test "a push by someone else: the checkout fast-forwards and the state watches the new head" {
  git clone -q -b feature/x "${remote_dir}" "${other_dir}"
  git -C "${other_dir}" -c user.email=a@b -c user.name=a commit -q --allow-empty -m other
  git -C "${other_dir}" push -q origin feature/x
  new_head=$(git -C "${other_dir}" rev-parse HEAD)
  printf '#!/usr/bin/env bash\nprintf "feature/x\\t%s\\to/r\\n"\n' "${new_head}" | stub_bin gh

  run "${SCRIPT}" "${repo_dir}" o r 7 "${state_file}"
  [ "${status}" -eq 0 ]
  [ "${output}" = "PR_HEAD_SYNCED head_sha=${new_head} from=${old_head}" ]
  [ "$(git -C "${repo_dir}" rev-parse HEAD)" = "${new_head}" ]
  jq -e --arg h "${new_head}" '.head_sha == $h and .session_head == $h and .run_id == null
    and .phase == "watching" and .round == 2' "${state_file}" >/dev/null
}

# Each refusal: exit 2, the named SYNC_PR_HEAD_ERROR, and neither HEAD nor the state file moves.
refuses() {
  local pr="$1" expect="$2" head_before
  head_before=$(git -C "${repo_dir}" rev-parse HEAD)
  cp "${state_file}" "${BATS_TEST_TMPDIR}/state.before"
  run "${SCRIPT}" "${repo_dir}" o r "${pr}" "${state_file}"
  [ "${status}" -eq 2 ]
  [[ "${output}" == "SYNC_PR_HEAD_ERROR="*"${expect}"* ]] || { echo "${output}"; false; }
  [ "$(git -C "${repo_dir}" rev-parse HEAD)" = "${head_before}" ]
  cmp -s "${state_file}" "${BATS_TEST_TMPDIR}/state.before"
}

stub_pr_head() {
  printf '#!/usr/bin/env bash\nprintf "feature/x\\t%s\\to/r\\n"\n' "$1" | stub_bin gh
}

push_other() {
  git clone -q -b feature/x "${remote_dir}" "${other_dir}"
  git -C "${other_dir}" -c user.email=a@b -c user.name=a commit -q --allow-empty -m other
  git -C "${other_dir}" push -q origin feature/x
  git -C "${other_dir}" rev-parse HEAD
}

@test "refuses a state file for another PR" {
  stub_pr_head "${old_head}"
  refuses 8 "state names another owner/repo/PR"
}

@test "refuses a dirty tree" {
  stub_pr_head "$(push_other)"
  touch "${repo_dir}/stray"
  refuses 7 "the working tree is not clean"
}

@test "refuses a round that already holds local commits" {
  stub_pr_head "$(push_other)"
  git -C "${repo_dir}" -c user.email=a@b -c user.name=a commit -q --allow-empty -m local
  refuses 7 "this round already holds local commits"
}

@test "refuses an API head the fetch does not find" {
  stub_pr_head "$(printf 'f%.0s' {1..40})"
  refuses 7 "but fetching feature/x"
}

@test "refuses diverged history" {
  stub_pr_head "$(push_other)"
  git -C "${repo_dir}" -c user.email=a@b -c user.name=a commit -q --allow-empty -m local
  local_head=$(git -C "${repo_dir}" rev-parse HEAD)
  jq --arg h "${local_head}" '.session_head = $h' "${state_file}" > "${state_file}.t" && mv "${state_file}.t" "${state_file}"
  refuses 7 "is not an ancestor of the PR head"
}

@test "refuses a checkout branch that is not the PR head ref" {
  printf '#!/usr/bin/env bash\nprintf "feature/other\\t%s\\to/r\\n"\n' "${old_head}" | stub_bin gh
  refuses 7 "is not the PR head ref"
}
