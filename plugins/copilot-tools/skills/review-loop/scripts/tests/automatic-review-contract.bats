#!/usr/bin/env bats

load 'test_helper'

SKILL="${BATS_TEST_DIRNAME}/../../SKILL.md"
README="${BATS_TEST_DIRNAME}/../../../../README.md"
COMMAND="${BATS_TEST_DIRNAME}/../../../../commands/review-loop.md"
SCRIPTS="${BATS_TEST_DIRNAME}/.."
HEAD=aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa

@test "skill entry requires the effective current-branch automatic review rule" {
  grep -q 'rules/branches/' "${SCRIPTS}/init-round.sh"
  grep -q 'copilot_code_review' "${SCRIPTS}/init-round.sh"
  grep -q 'review_on_push' "${SCRIPTS}/init-round.sh"
  grep -q 'AUTOMATIC_REVIEW_REQUIRED' "${SCRIPTS}/init-round.sh"
}

@test "missing effective automatic-review rule fails before review polling" {
  setup_stub_path
  log="${BATS_TEST_TMPDIR}/gh.log"
  cat > "${STUB_BIN}/gh" <<EOF
#!/usr/bin/env bash
echo "\$*" >> "${log}"
case "\$*" in
  "api --hostname github.com repos/o/r")
    printf '%s' '{"owner":{"login":"o"},"name":"r","full_name":"o/r","html_url":"https://github.com/o/r"}' ;;
  *"pulls/7"*".head.sha"*) printf '%s' '${HEAD}' ;;
  *"rules/branches/feature%2Fx"*) printf '%s' '[]' ;;
  *) echo unexpected >&2; exit 9 ;;
esac
EOF
  chmod +x "${STUB_BIN}/gh"
  checkout="${BATS_TEST_TMPDIR}/checkout"
  git init -q "${checkout}"
  run bash -c "cd '${checkout}' && '${SCRIPTS}/init-round.sh' o r 7 feature/x"
  [ "${status}" -eq 2 ]
  [[ "${output}" == *'INIT_ERROR=AUTOMATIC_REVIEW_REQUIRED'*'review_on_push=true'* ]] || { echo "${output}"; false; }
  refute grep -q 'pulls/7/reviews' "${log}"
}

@test "automatic review flow has no manual request path" {
  run grep -R --exclude=automatic-review-contract.bats --exclude=loop-guard.sh -E -- \
    '--add-reviewer[[:space:]]+@?copilot|requestReviewsByLogin|requested_reviewers' \
    "${SCRIPTS}" "${SKILL}"
  [ "${status}" -eq 1 ] || { echo "${output}"; false; }
}

@test "watch-review.sh observes a current-head run and review id without triggering" {
  text=$(tr '\n' ' ' < "${SCRIPTS}/watch-review.sh" | tr -s ' #')
  [[ "${text}" == *'never requests or retries a review'* ]]
  [[ "${text}" == *'live PR head and the local HEAD must both equal `head_sha`'* ]]
  [[ "${text}" == *'review ids are the authority'* ]]
}

@test "shipped entry points describe automatic observation only" {
  grep -q 'ruleset 自動啟動' "${README}"
  grep -q 'observe automatic ruleset review' "${COMMAND}"
  refute grep -E '觸發監看|驗證觸發|觸發 Copilot review' "${README}"
}

@test "no-push rounds close without waiting for a same-head Copilot review" {
  text=$(tr '\n' ' ' < "${SKILL}")
  [[ "${text}" == *'no commit to push'*'do not run `watch-review.sh`'* ]]
  [[ "${text}" == *'reply/resolve'*'sweep'*'CI'*'termination gate'* ]]
}

@test "schema 2 recovery is distinct from corrupt-state routing" {
  grep -q 'STATE_INCOMPATIBLE schema=<n> expected=4 action=delete-state-and-re-enter' "${SKILL}"
  grep -q 'delete this PR.*live state file' "${SKILL}"
  grep -q 'init-round.sh.*reconstructs' "${SKILL}"
  grep -q 'Do not classify this as corrupt JSON' "${SKILL}"
}

@test "manual trigger compatibility artifacts are deleted" {
  [ ! -e "${SCRIPTS}/trigger-copilot.sh" ]
  [ ! -e "${SCRIPTS}/reconcile-trigger.sh" ]
  [ ! -e "${SCRIPTS}/record-trigger-state.sh" ]
  [ ! -e "${BATS_TEST_DIRNAME}/trigger-copilot.bats" ]
  [ ! -e "${BATS_TEST_DIRNAME}/reconcile-trigger.bats" ]
  [ ! -e "${BATS_TEST_DIRNAME}/record-trigger-state.bats" ]
}
