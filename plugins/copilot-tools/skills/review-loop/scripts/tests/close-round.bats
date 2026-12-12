#!/usr/bin/env bats

bats_require_minimum_version 1.5.0

load 'test_helper'

setup() {
  setup_stub_path
  scripts="$(cd "${BATS_TEST_DIRNAME}/.." && pwd -P)"
  repo="${BATS_TEST_TMPDIR}/repo"
  git init -q "${repo}"
  git -C "${repo}" -c user.name=Test -c user.email=test@example.com commit --allow-empty -qm base
  head=$(git -C "${repo}" rev-parse HEAD)
  state="${BATS_TEST_TMPDIR}/state.json"
  export FLOW_STATE="${state}" FLOW_HEAD="${head}" FLOW_CI=green
  export FLOW_RESOLVED="${BATS_TEST_TMPDIR}/resolved"
  : >"${FLOW_RESOLVED}"
  export POLL_MAX=1 POLL_INTERVAL=0 GRACE_ITERATIONS=1 SETTLE_ITERATIONS=1
  stub_bin gh <<'PY'
#!/usr/bin/env python3
import json
import os
import subprocess
import sys

args = sys.argv[1:]
text = " ".join(args)
rows = json.load(open(os.environ["FLOW_STATE"]))["ledger"]
resolved_path = os.environ["FLOW_RESOLVED"]
resolved = set(open(resolved_path).read().splitlines())


def pr_head(lag=False):
    remote = os.environ.get("FLOW_REMOTE")
    if not remote:
        return os.environ["FLOW_HEAD"]
    tip = subprocess.check_output(["git", "--git-dir", remote, "rev-parse", "refs/heads/feature/x"],
                                  text=True).strip()
    # After a push, the first FLOW_LAG head reads still return the old head, as GitHub's API can.
    lag_path = os.environ.get("FLOW_LAG_FILE")
    if lag and lag_path and tip != os.environ["FLOW_HEAD"]:
        seen = len(open(lag_path).read())
        if seen < int(os.environ.get("FLOW_LAG", "0")):
            open(lag_path, "a").write(".")
            return os.environ["FLOW_HEAD"]
    return tip


check = {"name": "build", "status": "completed", "id": 555,
         "details_url": "https://github.com/o/r/actions/runs/555/jobs/1",
         "html_url": "https://github.com/o/r/runs/555"}
check["conclusion"] = "success" if os.environ["FLOW_CI"] == "green" else "failure"
if "/check-runs?" in text:
    print(json.dumps([{"check_runs": [check]}]))
elif "actions/runs?head_sha=" in text:
    print('[{"workflow_runs":[]}]')
elif "/status --jq" in text:
    print("success\t0")
elif args[:2] == ["run", "view"]:
    print("build failed")
elif args == ["api", "--hostname", "github.com", "rate_limit"]:
    print('{"rate":{"limit":5000}}')
elif "repos/o/r/pulls/7" in args and "@tsv" in text:
    print("feature/x\t" + pr_head() + "\to/r")
elif "repos/o/r/pulls/7" in args:
    print(pr_head(lag=True))
elif "user" in args:
    print("clerk")
elif any(value.endswith("/replies") for value in args):
    print('{"id":1}')
elif "resolveReviewThread" in text:
    tid = next(value[3:] for value in args if value.startswith("id="))
    with open(resolved_path, "a") as output:
        output.write(tid + "\n")
    print('{"data":{"resolveReviewThread":{"thread":{"isResolved":true}}}}')
elif "lastComment" in text:
    for row in rows:
        tid = "T" + str(row["comment_id"])
        if tid not in resolved:
            print(json.dumps({"id": tid, "comment_id": row["comment_id"], "ownerReviewId": 50,
                              "lastAuthor": "clerk"}))
elif "reviewThreads" in text:
    nodes = []
    for row in rows:
        cid = row["comment_id"]
        tid = "T" + str(cid)
        nodes.append({"id": tid, "isResolved": tid in resolved, "isOutdated": False, "path": "f", "line": 1,
            "firstComment": {"nodes": [{"databaseId": cid, "pullRequestReview": {"databaseId": 50, "author": {"login": "Copilot"}}}]},
            "comments": {"totalCount": 1, "nodes": [{"databaseId": cid, "author": {"login": "Copilot"}, "body": "finding"}]}})
    print(json.dumps([{"data": {"repository": {"pullRequest": {"reviewThreads": {
        "pageInfo": {"hasNextPage": False, "endCursor": None}, "nodes": nodes}}}}}]))
else:
    raise AssertionError(args)
PY
  export GH_BIN="${STUB_BIN}/gh"
  jq -n '{schema:4,owner:"o",repo:"r",pr:7,baseline:0,round:1,phase:"fixed",
    processed_reviews:[{round:1,review_ids:[50]}],
    ledger:[{comment_id:1,review_id:50,round:1,source:"copilot",verdict:"push-back",reply_draft:"handled"}]}' \
    >"${state}"
}

@test "close-round closes a full-close round from stage stdout alone" {
  run bash "${scripts}/close-round.sh" "${repo}" o r 7 "${state}" full-close no-push
  [ "${status}" -eq 0 ] || { echo "${output}"; false; }
  [ "${lines[0]}" = "ROUND_CLOSED unresolved=0 foreign=0 foreign_human=0 ci=green head=${head}" ]
  [ "$(jq -r '.phase' "${state}")" = round-closed ]
}

@test "a round the completion check rejects stops the close and leaves the phase" {
  jq '.phase = "review-received"' "${state}" >"${state}.new" && mv "${state}.new" "${state}"
  echo T1 >"${FLOW_RESOLVED}"
  run bash "${scripts}/close-round.sh" "${repo}" o r 7 "${state}" empty-verdict no-push
  [ "${status}" -eq 2 ] || { echo "${output}"; false; }
  [[ "${lines[${#lines[@]}-1]}" == "CLOSE_ROUND_ERROR code=incomplete detail=ROUND_INCOMPLETE="*"missing=reply"* ]] || { echo "${output}"; false; }
  [ "$(jq -r '.phase' "${state}")" = review-received ]
}

@test "a ledger row that lists a descendant before its ancestor stops the close and leaves the phase" {
  git -C "${repo}" -c user.name=Test -c user.email=test@example.com commit --allow-empty -qm fix
  fix=$(git -C "${repo}" rev-parse HEAD)
  export FLOW_HEAD="${fix}"
  jq --arg base "${head}" --arg fix "${fix}" '.ledger[0].commits = [$fix, $base]' "${state}" >"${state}.new" \
    && mv "${state}.new" "${state}"
  run bash "${scripts}/close-round.sh" "${repo}" o r 7 "${state}" verification-only no-push
  [ "${status}" -eq 2 ] || { echo "${output}"; false; }
  [ "${lines[${#lines[@]}-1]}" = "CLOSE_ROUND_ERROR code=state" ]
  [ "$(jq -r '.phase' "${state}")" = fixed ]
}

@test "an empty-verdict close skips replies and leaves the phase at review-received" {
  jq '.phase = "review-received" | .ledger = []' "${state}" >"${state}.new" && mv "${state}.new" "${state}"
  run bash "${scripts}/close-round.sh" "${repo}" o r 7 "${state}" empty-verdict no-push
  [ "${status}" -eq 0 ] || { echo "${output}"; false; }
  [ "${lines[0]}" = "ROUND_CLOSED unresolved=0 foreign=0 foreign_human=0 ci=green head=${head}" ]
  [ "$(printf '%s\n' "${output}" | sed -n '/^replies:$/{n;p;}')" = "  none" ]
  [ "$(jq -r '.phase' "${state}")" = review-received ]
}

@test "a failing CI gate returns CI_FAILING for the orchestrator to classify" {
  export FLOW_CI=failure
  run bash "${scripts}/close-round.sh" "${repo}" o r 7 "${state}" full-close no-push
  [ "${status}" -eq 1 ] || { echo "${output}"; false; }
  [ "${lines[0]}" = "CI_FAILING head=${head}" ]
  [ "$(jq -r '.phase' "${state}")" = ci-failed ]
}

@test "a sweep stop larger than a pipe buffer keeps its own SWEEP_INCOMPLETE line" {
  copy="${BATS_TEST_TMPDIR}/scripts"
  cp -R "${scripts}" "${copy}"
  cat >"${copy}/sweep-threads.sh" <<'EOF'
#!/usr/bin/env bash
echo "SWEEP_INCOMPLETE detail=big"
for _ in $(seq 1 1000); do echo "SWEEP_INCOMPLETE detail=filler line that makes the sweep output larger than a pipe buffer"; done
exit 1
EOF
  run --separate-stderr bash "${copy}/close-round.sh" "${repo}" o r 7 "${state}" full-close no-push
  [ "${lines[0]}" = "SWEEP_INCOMPLETE detail=big" ] || { echo "${lines[0]}"; false; }
}

@test "a CI gate that exits 0 without its CI_GREEN line closes as CI_CHECK_ERROR" {
  copy="${BATS_TEST_TMPDIR}/scripts"
  cp -R "${scripts}" "${copy}"
  printf '#!/usr/bin/env bash\nexit 0\n' >"${copy}/ci-gate.sh"
  run --separate-stderr bash "${copy}/close-round.sh" "${repo}" o r 7 "${state}" full-close no-push
  [ "${status}" -eq 1 ] || { echo "${output}"; false; }
  [[ "${lines[0]}" == "CI_CHECK_ERROR detail="* ]] || { echo "${output}"; false; }
  [ "$(jq -r '.phase' "${state}")" = ci-failed ]
}

@test "a CI gate that exits 1 with a malformed CI_PENDING line closes as CI_CHECK_ERROR" {
  copy="${BATS_TEST_TMPDIR}/scripts"
  cp -R "${scripts}" "${copy}"
  printf '#!/usr/bin/env bash\necho "CI_PENDING garbage head=%s"\nexit 1\n' "${head}" >"${copy}/ci-gate.sh"
  run --separate-stderr bash "${copy}/close-round.sh" "${repo}" o r 7 "${state}" full-close no-push
  [ "${status}" -eq 1 ] || { echo "${output}"; false; }
  [[ "${lines[0]}" == "CI_CHECK_ERROR detail="* ]] || { echo "${output}"; false; }
  [ "$(jq -r '.phase' "${state}")" = ci-failed ]
}

@test "a CI gate that exits 1 with a non-JSON CI_PENDING checks field closes as CI_CHECK_ERROR" {
  copy="${BATS_TEST_TMPDIR}/scripts"
  cp -R "${scripts}" "${copy}"
  printf '#!/usr/bin/env bash\necho "CI_PENDING checks=[not-json] head=%s"\nexit 1\n' "${head}" >"${copy}/ci-gate.sh"
  run --separate-stderr bash "${copy}/close-round.sh" "${repo}" o r 7 "${state}" full-close no-push
  [ "${status}" -eq 1 ] || { echo "${output}"; false; }
  [[ "${lines[0]}" == "CI_CHECK_ERROR detail="* ]] || { echo "${output}"; false; }
  [ "$(jq -r '.phase' "${state}")" = ci-failed ]
}

@test "a sweep that exits 0 without its SWEEP_RESULT line closes as SWEEP_INCOMPLETE" {
  copy="${BATS_TEST_TMPDIR}/scripts"
  cp -R "${scripts}" "${copy}"
  printf '#!/usr/bin/env bash\necho NOT_A_SWEEP_RESULT\nexit 0\n' >"${copy}/sweep-threads.sh"
  run --separate-stderr bash "${copy}/close-round.sh" "${repo}" o r 7 "${state}" full-close no-push
  [ "${status}" -eq 1 ] || { echo "${output}"; false; }
  [ "${lines[0]}" = "SWEEP_INCOMPLETE detail=sweep-threads.sh exit 0 broke its output contract: NOT_A_SWEEP_RESULT" ] || { echo "${output}"; false; }
  [ "$(jq -r '.phase' "${state}")" = fixed ]
}

@test "a sweep that exits 0 with a SWEEP_INCOMPLETE line closes as SWEEP_INCOMPLETE" {
  copy="${BATS_TEST_TMPDIR}/scripts"
  cp -R "${scripts}" "${copy}"
  printf '#!/usr/bin/env bash\necho "SWEEP_INCOMPLETE detail=stub"\necho "SWEEP_RESULT unresolved=0 total=0 foreign=0 foreign_human=0"\nexit 0\n' \
    >"${copy}/sweep-threads.sh"
  run --separate-stderr bash "${copy}/close-round.sh" "${repo}" o r 7 "${state}" full-close no-push
  [ "${status}" -eq 1 ] || { echo "${output}"; false; }
  [ "${lines[0]}" = "SWEEP_INCOMPLETE detail=stub" ] || { echo "${output}"; false; }
  [ "$(jq -r '.phase' "${state}")" = fixed ]
}

@test "a reply-round error closes as REPLY_RESOLVE_ERROR and leaves the phase" {
  copy="${BATS_TEST_TMPDIR}/scripts"
  cp -R "${scripts}" "${copy}"
  printf '#!/usr/bin/env bash\necho "REPLY_ROUND_ERROR code=usage comment=none"\nexit 2\n' >"${copy}/reply-round.sh"
  run --separate-stderr bash "${copy}/close-round.sh" "${repo}" o r 7 "${state}" full-close no-push
  [ "${status}" -eq 1 ] || { echo "${output}"; false; }
  [ "${lines[0]}" = "REPLY_RESOLVE_ERROR detail=REPLY_ROUND_ERROR code=usage comment=none" ] || { echo "${output}"; false; }
  [ "$(jq -r '.phase' "${state}")" = fixed ]
}

# A bare remote behind a github.com origin, and one confirmed fix commit pending on top of it.
push_fixture() {
  remote="${BATS_TEST_TMPDIR}/remote.git"
  git init --bare -q "${remote}"
  git -C "${repo}" checkout -q -b feature/x
  git -C "${repo}" push -q "${remote}" feature/x
  git -C "${repo}" remote add origin "https://github.com/o/r.git"
  setup_git_redirect "${remote}"
  git -C "${repo}" -c user.name=Test -c user.email=test@example.com commit --allow-empty -qm fix
  fix=$(git -C "${repo}" rev-parse HEAD)
  export FLOW_REMOTE="${remote}" FLOW_LAG=2 FLOW_LAG_FILE="${BATS_TEST_TMPDIR}/lag" HEAD_SETTLE_INTERVAL=0
  : >"${FLOW_LAG_FILE}"
  jq --arg base "${head}" --arg fix "${fix}" '.head_sha = $base | .ledger[0] += {verdict:"accept",
    commits:[$fix], challenger:[{commit:$fix,verdict:"CONFIRMED",failure_scenario:null,notes:null}]}' \
    "${state}" >"${state}.new" && mv "${state}.new" "${state}"
}

@test "a push-required close waits for the pushed PR head before it replies" {
  push_fixture
  run --separate-stderr bash "${scripts}/close-round.sh" "${repo}" o r 7 "${state}" full-close push-required
  [ "${status}" -eq 0 ] || { echo "${output}${stderr}"; false; }
  [ "${lines[0]}" = "ROUND_CLOSED unresolved=0 foreign=0 foreign_human=0 ci=green head=${fix}" ]
  [ "$(git --git-dir "${remote}" rev-parse refs/heads/feature/x)" = "${fix}" ]
  [ "$(jq -r '.head_sha + " " + .phase' "${state}")" = "${fix} round-closed" ]
}

@test "a push stage that dies with no stdout stops the close before any reply" {
  push_fixture
  # The git push signals push-round.sh itself -- the parent of the command-substitution subshell
  # that runs git -- so push-round.sh exits before it can print PUSH_FAILED.
  printf '#!/usr/bin/env bash\ncase " $* " in *" push "*) kill -TERM "$(ps -o ppid= -p "${PPID}")"; exit 1 ;; esac\nexec %q "$@"\n' \
    "${GIT_BIN}" >"${STUB_BIN}/dying-git"
  chmod +x "${STUB_BIN}/dying-git"
  export GIT_BIN="${STUB_BIN}/dying-git"

  run --separate-stderr bash "${scripts}/close-round.sh" "${repo}" o r 7 "${state}" full-close push-required
  [ "${status}" -eq 2 ] || { echo "${output}${stderr}"; false; }
  [[ "${lines[${#lines[@]}-1]}" == "CLOSE_ROUND_ERROR code=push-round "* ]]
  [ ! -s "${FLOW_RESOLVED}" ]
  [ "$(jq -r '.ledger[0].reply_posted // false' "${state}")" = false ]
}

@test "a push stage that reports another head stops the close and leaves the phase" {
  copy="${BATS_TEST_TMPDIR}/scripts"
  cp -R "${scripts}" "${copy}"
  printf '#!/usr/bin/env bash\necho "PUSHED head_sha=%s remote=origin stack=%s"\nexit 0\n' \
    0000000000000000000000000000000000000000 "${head}" >"${copy}/push-round.sh"
  jq --arg h "${head}" '.head_sha = $h | .ledger[0] += {reply_posted:true,resolved:true}' "${state}" \
    >"${state}.new" && mv "${state}.new" "${state}"
  echo T1 >"${FLOW_RESOLVED}"
  run --separate-stderr bash "${copy}/close-round.sh" "${repo}" o r 7 "${state}" full-close push-required
  [ "${status}" -eq 2 ] || { echo "${output}${stderr}"; false; }
  [[ "${lines[${#lines[@]}-1]}" == "CLOSE_ROUND_ERROR code=push-round detail=push-round.sh exit 0 broke its output contract: PUSHED"* ]] || { echo "${output}"; false; }
  [ "$(jq -r '.phase' "${state}")" = fixed ]
}

@test "a push stage that breaks its output contract stops the close and leaves the phase" {
  copy="${BATS_TEST_TMPDIR}/scripts"
  cp -R "${scripts}" "${copy}"
  printf '#!/usr/bin/env bash\necho "ROUND_CLOSED unresolved=0 foreign=0 foreign_human=0 ci=green head=%s"\nexit 1\n' \
    "${head}" >"${copy}/push-round.sh"
  jq --arg h "${head}" '.head_sha = $h | .ledger[0] += {reply_posted:true,resolved:true}' "${state}" \
    >"${state}.new" && mv "${state}.new" "${state}"
  echo T1 >"${FLOW_RESOLVED}"
  run --separate-stderr bash "${copy}/close-round.sh" "${repo}" o r 7 "${state}" full-close push-required
  [ "${status}" -eq 2 ] || { echo "${output}${stderr}"; false; }
  [[ "${lines[${#lines[@]}-1]}" == "CLOSE_ROUND_ERROR code=push-round detail=push-round.sh exit 1 broke its output contract: ROUND_CLOSED"* ]] || { echo "${output}"; false; }
  [ "$(jq -r '.phase' "${state}")" = fixed ]
}

@test "a failed push whose commits reached the PR head stops the close and leaves the phase" {
  push_fixture
  export FLOW_LAG=0
  printf '#!/usr/bin/env bash\n%q "$@"\ncase " $* " in *" push "*) exit 1 ;; esac\n' "${GIT_BIN}" >"${STUB_BIN}/lost-ack-git"
  chmod +x "${STUB_BIN}/lost-ack-git"
  export GIT_BIN="${STUB_BIN}/lost-ack-git"

  run --separate-stderr bash "${scripts}/close-round.sh" "${repo}" o r 7 "${state}" full-close push-required
  [ "${status}" -eq 2 ] || { echo "${output}${stderr}"; false; }
  [[ "${lines[0]}" == PUSH_FAILED* ]] || { echo "${output}"; false; }
  [ "${lines[${#lines[@]}-1]}" = "CLOSE_ROUND_ERROR code=head-moved" ]
  [ "$(jq -r '.phase' "${state}")" = fixed ]
}

@test "a push that stops before its push_base write does not accept a remote at an older push_base" {
  push_fixture
  # An earlier push landed mid on top of push_base; the remote is back at push_base.
  mid="${fix}"
  git -C "${repo}" -c user.name=Test -c user.email=test@example.com commit --allow-empty -qm fix2
  fix=$(git -C "${repo}" rev-parse HEAD)
  jq --arg base "${head}" --arg mid "${mid}" --arg fix "${fix}" '.head_sha = $mid
    | .push_base = $base | .push_stack = [$mid] | .ledger[0].commits = [$fix]
    | .ledger[0].challenger = [{commit:$fix,verdict:"CONFIRMED",failure_scenario:null,notes:null}]' \
    "${state}" >"${state}.new" && mv "${state}.new" "${state}"
  run --separate-stderr bash "${scripts}/close-round.sh" "${repo}" o r 7 "${state}" full-close push-required
  [ "${status}" -eq 2 ] || { echo "${output}${stderr}"; false; }
  [[ "${lines[0]}" == "PUSH_FAILED detail=unconfirmed commit(s) in push range: ${mid}"* ]] || { echo "${output}"; false; }
  [ "${lines[${#lines[@]}-1]}" = "CLOSE_ROUND_ERROR code=head-moved" ] || { echo "${output}"; false; }
  [ "$(jq -r '.phase' "${state}")" = fixed ]
}

@test "a state write during the close checks stops the close and leaves the phase" {
  # The head check's PR read runs after the snapshot exists, so writing the state there lands
  # between the snapshot and the compare.
  cat >"${STUB_BIN}/moving-gh" <<'SH'
#!/usr/bin/env bash
case " $* " in
  *" repos/o/r/pulls/7 --jq .head.sha "*)
    if compgen -G "$(dirname "${FLOW_STATE}")/.close-round.*" >/dev/null; then
      jq '.baseline = 1' "${FLOW_STATE}" >"${FLOW_STATE}.new" && mv "${FLOW_STATE}.new" "${FLOW_STATE}"
    fi ;;
esac
exec "$(dirname "$0")/gh" "$@"
SH
  chmod +x "${STUB_BIN}/moving-gh"
  export GH_BIN="${STUB_BIN}/moving-gh"
  run bash "${scripts}/close-round.sh" "${repo}" o r 7 "${state}" verification-only no-push
  [ "${status}" -eq 2 ] || { echo "${output}"; false; }
  [ "${lines[${#lines[@]}-1]}" = "CLOSE_ROUND_ERROR code=state-moved" ] || { echo "${output}"; false; }
  [ "$(jq -r '.phase' "${state}")" = fixed ]
}

@test "a phase write during the close stages stops the close and leaves the phase" {
  cat >"${STUB_BIN}/phase-gh" <<'SH'
#!/usr/bin/env bash
case " $* " in
  *"/check-runs?"*)
    jq '.phase = "watching"' "${FLOW_STATE}" >"${FLOW_STATE}.new" && mv "${FLOW_STATE}.new" "${FLOW_STATE}" ;;
esac
exec "$(dirname "$0")/gh" "$@"
SH
  chmod +x "${STUB_BIN}/phase-gh"
  export GH_BIN="${STUB_BIN}/phase-gh"
  run bash "${scripts}/close-round.sh" "${repo}" o r 7 "${state}" full-close no-push
  [ "${status}" -eq 2 ] || { echo "${output}"; false; }
  [ "${lines[${#lines[@]}-1]}" = "CLOSE_ROUND_ERROR code=state-moved" ] || { echo "${output}"; false; }
  [ "$(jq -r '.phase' "${state}")" = watching ]
}

@test "a settle setting Bash arithmetic misreads stops the close before any write" {
  run --separate-stderr env HEAD_SETTLE_POLLS=08 bash "${scripts}/close-round.sh" "${repo}" o r 7 "${state}" \
    full-close no-push
  [ "${status}" -eq 2 ] || { echo "${output}${stderr}"; false; }
  [[ "${lines[${#lines[@]}-1]}" == "CLOSE_ROUND_ERROR code=settle "* ]]
  [ "$(jq -r '.phase' "${state}")" = fixed ]
}

@test "a non-canonical PR argument stops the close before the lock path" {
  mkdir "$(dirname "${state}")/.review-loop-close."
  jq '.pr = "/../../x"' "${state}" >"${state}.new" && mv "${state}.new" "${state}"
  run --separate-stderr bash "${scripts}/close-round.sh" "${repo}" o r /../../x "${state}" full-close no-push
  [ "${status}" -eq 2 ] || { echo "${output}${stderr}"; false; }
  [ "${lines[${#lines[@]}-1]}" = "CLOSE_ROUND_ERROR code=usage" ] || { echo "${output}"; false; }
}

@test "a state for another PR stops the close before any write" {
  push_fixture
  run --separate-stderr bash "${scripts}/close-round.sh" "${repo}" o r 8 "${state}" full-close push-required
  [ "${status}" -eq 2 ] || { echo "${output}${stderr}"; false; }
  [ "${lines[${#lines[@]}-1]}" = "CLOSE_ROUND_ERROR code=state" ]
  [ "$(jq -r '.phase' "${state}")" = fixed ]
  [ "$(git --git-dir "${remote}" rev-parse refs/heads/feature/x)" = "${head}" ]
}

@test "a second close for the same PR stops on the lock and leaves the lock and state alone" {
  lock="$(dirname "${state}")/.review-loop-close.7.lock"
  mkdir "${lock}"
  cp "${state}" "${state}.before"
  run --separate-stderr bash "${scripts}/close-round.sh" "${repo}" o r 7 "${state}" full-close no-push
  [ "${status}" -eq 2 ] || { echo "${output}${stderr}"; false; }
  [ "${output}" = "CLOSE_ROUND_ERROR code=locked detail=${lock}" ]
  cmp "${state}.before" "${state}"
  [ -d "${lock}" ]
}

@test "a lock that mkdir cannot create is an operation error, not locked" {
  lock="$(dirname "${state}")/.review-loop-close.7.lock"
  : >"${lock}"
  run --separate-stderr bash "${scripts}/close-round.sh" "${repo}" o r 7 "${state}" full-close no-push
  [ "${status}" -eq 2 ] || { echo "${output}${stderr}"; false; }
  [[ "${output}" == "CLOSE_ROUND_ERROR code=operation detail="*"File exists"* ]] || { echo "${output}"; false; }
  [ -f "${lock}" ]
}

@test "the lock is gone after a ROUND_CLOSED close and after a CLOSE_ROUND_ERROR close" {
  lock="$(dirname "${state}")/.review-loop-close.7.lock"
  cp "${state}" "${state}.orig"
  run bash "${scripts}/close-round.sh" "${repo}" o r 7 "${state}" full-close no-push
  [ "${status}" -eq 0 ] || { echo "${output}"; false; }
  [ ! -e "${lock}" ]

  cp "${state}.orig" "${state}"
  jq '.phase = "review-received"' "${state}" >"${state}.new" && mv "${state}.new" "${state}"
  echo T1 >"${FLOW_RESOLVED}"
  run bash "${scripts}/close-round.sh" "${repo}" o r 7 "${state}" empty-verdict no-push
  [ "${status}" -eq 2 ] || { echo "${output}"; false; }
  [[ "${lines[${#lines[@]}-1]}" == "CLOSE_ROUND_ERROR code=incomplete "* ]]
  [ ! -e "${lock}" ]
}

@test "a close that crashed after the push leaves the phase and a rerun closes ROUND_CLOSED" {
  push_fixture
  export FLOW_LAG=0
  copy="${BATS_TEST_TMPDIR}/scripts"
  cp -R "${scripts}" "${copy}"
  printf '#!/usr/bin/env bash\nkill -TERM "${PPID}"\nsleep 2\ntouch %q\n' "${BATS_TEST_TMPDIR}/stage-done" >"${copy}/reply-round.sh"
  run --separate-stderr bash "${copy}/close-round.sh" "${repo}" o r 7 "${state}" full-close push-required
  [ "${status}" -ne 0 ]
  [ "$(git --git-dir "${remote}" rev-parse refs/heads/feature/x)" = "${fix}" ]
  [ "$(jq -r '.phase' "${state}")" = fixed ]
  [ ! -e "$(dirname "${state}")/.review-loop-close.7.lock" ]
  # The lock outlives the running stage: a second close cannot overlap it.
  [ -e "${BATS_TEST_TMPDIR}/stage-done" ]

  run --separate-stderr bash "${scripts}/close-round.sh" "${repo}" o r 7 "${state}" full-close push-required
  [ "${status}" -eq 0 ] || { echo "${output}${stderr}"; false; }
  [ "${lines[0]}" = "ROUND_CLOSED unresolved=0 foreign=0 foreign_human=0 ci=green head=${fix}" ]
  [ "$(jq -r '.phase' "${state}")" = round-closed ]
}
