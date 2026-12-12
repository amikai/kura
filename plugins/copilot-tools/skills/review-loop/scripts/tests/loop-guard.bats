#!/usr/bin/env bats

bats_require_minimum_version 1.5.0

load 'test_helper'

setup() {
  scripts="$(cd "${BATS_TEST_DIRNAME}/.." && pwd -P)"
  guard="${scripts}/loop-guard.sh"
  plugin="$(cd "${scripts}/../../.." && pwd -P)"
  repo="${BATS_TEST_TMPDIR}/repo"
  git init -q "${repo}"
}

# bash_fixture <agent-json-fragment> <cwd> <command>
bash_fixture() {
  jq -n --arg cwd "$2" --arg cmd "$3" "{tool_name: \"Bash\", cwd: \$cwd, ${1}
    tool_input: {command: \$cmd}}"
}

@test "G1: a copilot-tools dispatch with model is denied, subagent_type alone passes" {
  run --separate-stderr "${guard}" <<<'{"tool_name":"Agent","tool_input":{"subagent_type":"copilot-tools:review-challenger","model":"opus","prompt":"p"}}'
  [ "${status}" -eq 0 ]
  [ "$(jq -r .hookSpecificOutput.permissionDecision <<<"${output}")" = deny ]
  run --separate-stderr "${guard}" <<<'{"tool_name":"Agent","tool_input":{"subagent_type":"copilot-tools:review-challenger","prompt":"p"}}'
  [ "${status}" -eq 0 ]
  [ -z "${output}" ]
}

@test "G2: a leaf role's graphql mutation is denied outside any repo, a query passes" {
  nonrepo="${BATS_TEST_TMPDIR}/plain"
  mkdir -p "${nonrepo}"
  mutation='gh api graphql -f query='\''mutation { resolveReviewThread(input:{threadId:"x"}){thread{id}} }'\'
  query='gh api graphql -f query='\''query { viewer { login } }'\'
  bash_fixture 'agent_id: "a1", agent_type: "copilot-tools:loop-summarizer",' "${nonrepo}" "${mutation}" |
    "${guard}" >"${BATS_TEST_TMPDIR}/out"
  [ "$(jq -r .hookSpecificOutput.permissionDecision "${BATS_TEST_TMPDIR}/out")" = deny ]
  bash_fixture 'agent_id: "a1", agent_type: "copilot-tools:loop-summarizer",' "${nonrepo}" "${query}" |
    "${guard}" >"${BATS_TEST_TMPDIR}/out"
  [ ! -s "${BATS_TEST_TMPDIR}/out" ]
}

@test "G2: gh pr and gh issue deny every subcommand outside the read allowlist" {
  bash_fixture 'agent_id: "a1", agent_type: "copilot-tools:review-analyst",' "${repo}" \
    'gh pr lock 1' | "${guard}" >"${BATS_TEST_TMPDIR}/out"
  [ "$(jq -r .hookSpecificOutput.permissionDecision "${BATS_TEST_TMPDIR}/out")" = deny ]
  bash_fixture 'agent_id: "a1", agent_type: "copilot-tools:review-analyst",' "${repo}" \
    'gh pr view 1 --json body' | "${guard}" >"${BATS_TEST_TMPDIR}/out"
  [ ! -s "${BATS_TEST_TMPDIR}/out" ]
}

@test "G2: a gh command outside the leaf read allowlist is denied" {
  bash_fixture 'agent_id: "a1", agent_type: "copilot-tools:review-analyst",' "${repo}" \
    'gh release create v1' | "${guard}" >"${BATS_TEST_TMPDIR}/out"
  [ "$(jq -r .hookSpecificOutput.permissionDecision "${BATS_TEST_TMPDIR}/out")" = deny ]
}

@test "G2: a case pattern ) does not hide the gh command after it" {
  bash_fixture 'agent_id: "a1", agent_type: "copilot-tools:review-analyst",' "${repo}" \
    'case x in x) gh pr comment 1 -b x;; esac' | "${guard}" >"${BATS_TEST_TMPDIR}/out"
  [ "$(jq -r .hookSpecificOutput.permissionDecision "${BATS_TEST_TMPDIR}/out")" = deny ]
}

@test "G2: a leaf role's graphql query read from a file is denied" {
  bash_fixture 'agent_id: "a1", agent_type: "copilot-tools:review-analyst",' "${repo}" \
    'gh api graphql -F query=@m.graphql' | "${guard}" >"${BATS_TEST_TMPDIR}/out"
  [ "$(jq -r .hookSpecificOutput.permissionDecision "${BATS_TEST_TMPDIR}/out")" = deny ]
}

@test "G2: a \$(...) inside an array does not end the array words" {
  bash_fixture 'agent_id: "a1", agent_type: "copilot-tools:review-analyst",' "${repo}" \
    'arr=($(printf x) gh release create v1)' | "${guard}" >"${BATS_TEST_TMPDIR}/out"
  [ ! -s "${BATS_TEST_TMPDIR}/out" ]
  bash_fixture 'agent_id: "a1", agent_type: "copilot-tools:review-analyst",' "${repo}" \
    'arr=($(printf x)); gh release create v1' | "${guard}" >"${BATS_TEST_TMPDIR}/out"
  [ "$(jq -r .hookSpecificOutput.permissionDecision "${BATS_TEST_TMPDIR}/out")" = deny ]
  # A joined `);(` token and a quoted `(` do not keep the array open.
  for c in 'arr=(a);(gh release create v1)' "arr=('(' x); gh release create v1" \
    'arr=(a)>x; gh release create v1'; do
    bash_fixture 'agent_id: "a1", agent_type: "copilot-tools:review-analyst",' "${repo}" "${c}" |
      "${guard}" >"${BATS_TEST_TMPDIR}/out"
    [ "$(jq -r .hookSpecificOutput.permissionDecision "${BATS_TEST_TMPDIR}/out")" = deny ]
  done
}

@test "G2: a gh api short flag with an attached value is a write" {
  for c in 'gh api repos/o/r/pulls/7/comments/1 -X=DELETE' 'gh api repos/o/r/pulls/7/comments -fbody=x' \
    'gh api repos/o/r/pulls/7/comments -Fbody=x'; do
    bash_fixture 'agent_id: "a1", agent_type: "copilot-tools:review-analyst",' "${repo}" "${c}" |
      "${guard}" >"${BATS_TEST_TMPDIR}/out"
    [ "$(jq -r .hookSpecificOutput.permissionDecision "${BATS_TEST_TMPDIR}/out")" = deny ]
  done
  bash_fixture 'agent_id: "a1", agent_type: "copilot-tools:review-analyst",' "${repo}" \
    'gh api repos/o/r/pulls/7/comments -XGET -fper_page=100' | "${guard}" >"${BATS_TEST_TMPDIR}/out"
  [ ! -s "${BATS_TEST_TMPDIR}/out" ]
}

@test "G2: a quoted or escaped gh command name still reaches the classifier" {
  for c in 'g\h release create v1' "'g'h release create v1"; do
    bash_fixture 'agent_id: "a1", agent_type: "copilot-tools:review-analyst",' "${repo}" "${c}" |
      "${guard}" >"${BATS_TEST_TMPDIR}/out"
    [ "$(jq -r .hookSpecificOutput.permissionDecision "${BATS_TEST_TMPDIR}/out")" = deny ]
  done
}

@test "G2: a NAME+=value word before gh does not hide the command" {
  bash_fixture 'agent_id: "a1", agent_type: "copilot-tools:review-analyst",' "${repo}" \
    'X+=1 gh release create v1' | "${guard}" >"${BATS_TEST_TMPDIR}/out"
  [ "$(jq -r .hookSpecificOutput.permissionDecision "${BATS_TEST_TMPDIR}/out")" = deny ]
}

@test "G2: the -p option of time does not hide the gh command" {
  bash_fixture 'agent_id: "a1", agent_type: "copilot-tools:review-analyst",' "${repo}" \
    'time -p -- gh release create v1' | "${guard}" >"${BATS_TEST_TMPDIR}/out"
  [ "$(jq -r .hookSpecificOutput.permissionDecision "${BATS_TEST_TMPDIR}/out")" = deny ]
}

@test "G2: a reserved word before gh does not hide the command" {
  for c in 'if gh pr comment 1 -b x; then :; fi' 'coproc gh pr comment 1 -b x' \
    'coproc NAME { gh pr comment 1 -b x; }' 'function f { gh pr comment 1 -b x; }; f'; do
    bash_fixture 'agent_id: "a1", agent_type: "copilot-tools:review-analyst",' "${repo}" "${c}" |
      "${guard}" >"${BATS_TEST_TMPDIR}/out"
    [ "$(jq -r .hookSpecificOutput.permissionDecision "${BATS_TEST_TMPDIR}/out")" = deny ]
  done
}

@test "heredoc: a quoted spaced delimiter hides its body, arithmetic << does not open one" {
  : >"$(git -C "${repo}" rev-parse --absolute-git-dir)/copilot-review-loop-7.json"
  bash_fixture '' "${repo}" $'cat >n <<\'END DOC\'\ngit push\nEND DOC' | "${guard}" >"${BATS_TEST_TMPDIR}/out"
  [ ! -s "${BATS_TEST_TMPDIR}/out" ]
  for c in $'echo $((1<<2))\ngit push' $'echo $(( (a+(b))<<2 ))\ngit push' $'echo $[1<<2]\ngit push' \
    $'echo $[1 << EOF]\ngit push\nEOF' $'cat >n <<E"OF"\nx\nEOF\ngit push' \
    $'echo $(( (a+(b)) << EOF ))\ngit push\nEOF'; do
    bash_fixture '' "${repo}" "${c}" | "${guard}" >"${BATS_TEST_TMPDIR}/out"
    [ "$(jq -r .hookSpecificOutput.permissionDecision "${BATS_TEST_TMPDIR}/out")" = deny ]
  done
}

@test "heredoc: a space-indented EOF does not end a <<EOF body" {
  : >"$(git -C "${repo}" rev-parse --absolute-git-dir)/copilot-review-loop-7.json"
  bash_fixture '' "${repo}" $'git commit -F - <<EOF\nfix: x\n EOF\ngit push\nEOF' |
    "${guard}" >"${BATS_TEST_TMPDIR}/out"
  [ ! -s "${BATS_TEST_TMPDIR}/out" ]
}

@test "heredoc: a quoted delimiter with a hyphen hides its body from G3" {
  : >"$(git -C "${repo}" rev-parse --absolute-git-dir)/copilot-review-loop-7.json"
  bash_fixture '' "${repo}" $'git commit -F - <<\'COMMIT-MSG\'\nfix: x\n\ngit push\nCOMMIT-MSG' |
    "${guard}" >"${BATS_TEST_TMPDIR}/out"
  [ ! -s "${BATS_TEST_TMPDIR}/out" ]
}

@test "heredoc: a quoted <<EOF opener does not hide the next line from G2" {
  bash_fixture 'agent_id: "a1", agent_type: "copilot-tools:review-analyst",' "${repo}" \
    $'printf \'%s\\n\' \'<<EOF\'\ngh pr comment 1 -b x' | "${guard}" >"${BATS_TEST_TMPDIR}/out"
  [ "$(jq -r .hookSpecificOutput.permissionDecision "${BATS_TEST_TMPDIR}/out")" = deny ]
}

@test "G3: a live loop denies push by position only in the main session" {
  : >"$(git -C "${repo}" rev-parse --absolute-git-dir)/copilot-review-loop-7.json"
  for c in 'git push origin HEAD' 'echo ok && git push' $'cd x\ngit push' \
    $'git commit -m "fix: x\n\nCloses #12" && git push' 'git --git-dir .git push' 'git --work-tree . push'; do
    bash_fixture '' "${repo}" "${c}" | "${guard}" >"${BATS_TEST_TMPDIR}/out"
    [ "$(jq -r .hookSpecificOutput.permissionDecision "${BATS_TEST_TMPDIR}/out")" = deny ]
  done
  for c in 'git commit -m "stop raw git push"' "rg -n 'git push' scripts/" \
    'bash scripts/close-round.sh o r 7' $'git commit -F - <<\'EOF\'\nfix: x\n\ngit push\nEOF' \
    $'git commit -m "don\'t $(cat <<\'EOF\'\nfix\n\ngit push\nEOF\n)"' $'cat >n <<\\EOF\ngit push\nEOF' \
    $'((cat <<EOF) )\ngit push\nEOF' \
    'git status # (git push later)' 'arr=(git push)'; do
    bash_fixture '' "${repo}" "${c}" | "${guard}" >"${BATS_TEST_TMPDIR}/out"
    [ ! -s "${BATS_TEST_TMPDIR}/out" ]
  done
  rm "$(git -C "${repo}" rev-parse --absolute-git-dir)/copilot-review-loop-7.json"
  bash_fixture '' "${repo}" 'git push origin HEAD' | "${guard}" >"${BATS_TEST_TMPDIR}/out"
  [ ! -s "${BATS_TEST_TMPDIR}/out" ]
}

@test "G3: a live loop denies gh pr edit --add-reviewer in the main session" {
  : >"$(git -C "${repo}" rev-parse --absolute-git-dir)/copilot-review-loop-7.json"
  bash_fixture '' "${repo}" 'gh pr edit 7 --add-reviewer octocat' | "${guard}" >"${BATS_TEST_TMPDIR}/out"
  [ "$(jq -r .hookSpecificOutput.permissionDecision "${BATS_TEST_TMPDIR}/out")" = deny ]
}

@test "G3: a live loop is found under a path with glob metacharacters" {
  repo="${BATS_TEST_TMPDIR}/a[x]/repo"
  git init -q "${repo}"
  : >"$(git -C "${repo}" rev-parse --absolute-git-dir)/copilot-review-loop-7.json"
  bash_fixture '' "${repo}" 'git push origin HEAD' | "${guard}" >"${BATS_TEST_TMPDIR}/out"
  [ "$(jq -r .hookSpecificOutput.permissionDecision "${BATS_TEST_TMPDIR}/out")" = deny ]
}

@test "G3: a live loop denies a graphql review-thread reply in the main session" {
  : >"$(git -C "${repo}" rev-parse --absolute-git-dir)/copilot-review-loop-7.json"
  bash_fixture '' "${repo}" \
    'gh api graphql -f query='\''mutation { addPullRequestReviewThreadReply(input:{pullRequestReviewThreadId:"x",body:"y"}){comment{id}} }'\' |
    "${guard}" >"${BATS_TEST_TMPDIR}/out"
  [ "$(jq -r .hookSpecificOutput.permissionDecision "${BATS_TEST_TMPDIR}/out")" = deny ]
  # An explicit GET with query fields is a read, not a review write.
  bash_fixture '' "${repo}" 'gh api repos/o/r/pulls/7/comments -X GET -f per_page=100' |
    "${guard}" >"${BATS_TEST_TMPDIR}/out"
  [ ! -s "${BATS_TEST_TMPDIR}/out" ]
  # A graphql endpoint spelled with a slash or a full URL, any scheme case, is still graphql.
  for e in /graphql HTTPS://api.github.com/graphql; do
    bash_fixture '' "${repo}" \
      "gh api ${e} -f query='mutation { resolveReviewThread(input:{threadId:\"x\"}){thread{id}} }'" |
      "${guard}" >"${BATS_TEST_TMPDIR}/out"
    [ "$(jq -r .hookSpecificOutput.permissionDecision "${BATS_TEST_TMPDIR}/out")" = deny ]
  done
  # A REST path that ends in graphql, or a query string that holds it, is not the graphql API.
  bash_fixture '' "${repo}" 'gh api "repos/o/r/pulls/7/comments?x=/graphql" -f body=x' |
    "${guard}" >"${BATS_TEST_TMPDIR}/out"
  [ "$(jq -r .hookSpecificOutput.permissionDecision "${BATS_TEST_TMPDIR}/out")" = deny ]
  # A REST write reaches the review surface only through its endpoint, not a field value.
  bash_fixture '' "${repo}" 'gh api repos/o/r/issues/1 -f body=PullRequestReview' |
    "${guard}" >"${BATS_TEST_TMPDIR}/out"
  [ ! -s "${BATS_TEST_TMPDIR}/out" ]
}

@test "G3: a live loop denies gh pr comment inside a process substitution" {
  : >"$(git -C "${repo}" rev-parse --absolute-git-dir)/copilot-review-loop-7.json"
  bash_fixture '' "${repo}" 'cat <(gh pr comment 7 -b x)' | "${guard}" >"${BATS_TEST_TMPDIR}/out"
  [ "$(jq -r .hookSpecificOutput.permissionDecision "${BATS_TEST_TMPDIR}/out")" = deny ]
}

@test "G3: a live loop denies gh pr comment after a -R repo flag" {
  : >"$(git -C "${repo}" rev-parse --absolute-git-dir)/copilot-review-loop-7.json"
  bash_fixture '' "${repo}" 'gh -R o/r pr comment 7 -b x' | "${guard}" >"${BATS_TEST_TMPDIR}/out"
  [ "$(jq -r .hookSpecificOutput.permissionDecision "${BATS_TEST_TMPDIR}/out")" = deny ]
}

@test "G3: a live loop denies a graphql --input call after gh api --preview" {
  : >"$(git -C "${repo}" rev-parse --absolute-git-dir)/copilot-review-loop-7.json"
  bash_fixture '' "${repo}" 'gh api --preview foo graphql --input payload.json' |
    "${guard}" >"${BATS_TEST_TMPDIR}/out"
  [ "$(jq -r .hookSpecificOutput.permissionDecision "${BATS_TEST_TMPDIR}/out")" = deny ]
}

@test "fail-open: empty and non-JSON stdin print nothing and exit 0" {
  run --separate-stderr "${guard}" </dev/null
  [ "${status}" -eq 0 ]
  [ -z "${output}" ]
  run --separate-stderr "${guard}" <<<'not json'
  [ "${status}" -eq 0 ]
  [ -z "${output}" ]
}

@test "hooks.json registers an executable guard script" {
  [ "$(jq -r 'has("hooks")' "${plugin}/hooks/hooks.json")" = true ]
  # kura's generated hook runs the script through _kura_run.py, with the script path relative to
  # hooks/ as the last word.
  cmd=$(jq -r '.hooks.PreToolUse[0].hooks[0].command' "${plugin}/hooks/hooks.json")
  [[ "${cmd}" == *'${CLAUDE_PLUGIN_ROOT}/hooks/_kura_run.py'* ]]
  [ -f "${plugin}/hooks/_kura_run.py" ]
  [ -x "${plugin}/hooks/${cmd##* }" ]
}
