#!/usr/bin/env bats
# Tests for reply-resolve.sh -- review-clerk Steps 2+3 for one comment, as a single call. `gh` is
# stubbed (both the REST reply POST and the GraphQL resolve mutation) and every call is logged so the
# tests can assert what was and was not sent.

load 'test_helper'

SCRIPT="${BATS_TEST_DIRNAME}/../reply-resolve.sh"

setup() {
  setup_stub_path
  state_file="${BATS_TEST_TMPDIR}/state.json"
  tmap="${BATS_TEST_TMPDIR}/thread-map.json"
  gh_log="${BATS_TEST_TMPDIR}/gh.log"
  body_log="${BATS_TEST_TMPDIR}/body.log"
  : > "${gh_log}"

  jq -n '{schema: 4, round: 1,
          ledger: [
            {comment_id: 1001, round: 1, source: "copilot", verdict: "refine",
             reply_draft: "confirmed defect, fixed", reply_posted: false, resolved: false},
            {comment_id: 2002, round: 1, source: "copilot", verdict: "push-back",
             reply_draft: "this one is a false positive", reply_posted: false, resolved: false},
            {comment_id: 3003, round: 1, source: "copilot", verdict: "refine",
             reply_draft: null, reply_posted: false, resolved: false}
          ]}' > "${state_file}"

  jq -n '{"1001": {id: "THREAD_1001", comments: [{author: {login: "copilot-pull-request-reviewer"}, body: "the original finding"}], total: 1},
          "2002": {id: "THREAD_2002", comments: [], total: 0},
          "3003": {id: "THREAD_3003", comments: [], total: 0}}' > "${tmap}"

  # gh stub: logs every invocation, records the reply body it was handed, succeeds by default.
  cat > "${STUB_BIN}/gh" <<EOF
#!/usr/bin/env bash
echo "\$*" >> "${gh_log}"
case "\$*" in
  *"/replies"*)
    for a in "\$@"; do
      case "\$a" in body=@*) cat "\${a#body=@}" >> "${body_log}"; printf '\n---\n' >> "${body_log}" ;; esac
    done
    echo '{"id": 1}'
    ;;
  *resolveReviewThread*) echo '{"data":{"resolveReviewThread":{"thread":{"isResolved":true}}}}' ;;
  *) echo "unexpected gh call: \$*" >&2; exit 9 ;;
esac
EOF
  chmod +x "${STUB_BIN}/gh"
}

@test "REPLY_RESOLVE_ERROR: a NUL-bearing thread id is rejected before reply or mutation" {
  jq '.["1001"].id = "A\u0000B"' "${tmap}" > "${tmap}.new" && mv "${tmap}.new" "${tmap}"
  run "${SCRIPT}" o r 7 "${state_file}" 1001 --thread-map "${tmap}" --me myself --sha abc1234
  [ "${status}" -eq 2 ]
  [[ "${output}" == *"invalid or unrepresentable thread node id"* ]]
  [ ! -s "${gh_log}" ]
  [ "$(jq -r '.ledger[] | select(.comment_id==1001) | .reply_posted' "${state_file}")" = "false" ]
  [ "$(jq -r '.ledger[] | select(.comment_id==1001) | .resolved' "${state_file}")" = "false" ]
}

@test "opaque injection-shaped thread id is bound as a GraphQL variable" {
  local injection=$'@/tmp/thread-id\"}) { __typename } forged\nnext' arg_log="${BATS_TEST_TMPDIR}/resolve-args.log" resolve_args
  jq --arg id "${injection}" '.["1001"].id = $id' "${tmap}" > "${tmap}.new" && mv "${tmap}.new" "${tmap}"
  cat > "${STUB_BIN}/gh" <<EOF
#!/usr/bin/env bash
printf '%q ' "\$@" >> "${arg_log}"
printf '\n' >> "${arg_log}"
case "\$*" in
  *"/replies"*) echo '{"id": 1}' ;;
  *resolveReviewThread*) echo '{"data":{"resolveReviewThread":{"thread":{"isResolved":true}}}}' ;;
  *) exit 9 ;;
esac
EOF
  chmod +x "${STUB_BIN}/gh"

  run "${SCRIPT}" o r 7 "${state_file}" 1001 --thread-map "${tmap}" --me myself --sha abc1234
  [ "${status}" -eq 0 ] || { echo "${output}"; false; }
  resolve_args=$(grep 'resolveReviewThread' "${arg_log}")
  [ "$(printf '%s' "${resolve_args}" | grep -Fo -- '-f ' | wc -l | tr -d ' ')" -eq 2 ]
  refute grep -Fq -- '-F ' <<<"${resolve_args}"
  grep -Fq -- 'id=' <<<"${resolve_args}"
  grep -Fq 'threadId:\ \$id' <<<"${resolve_args}"
  refute grep -Fq 'threadId:\ \"' <<<"${resolve_args}"
  grep -Fq 'forged' <<<"${resolve_args}"
  [ "$(jq -r '.ledger[] | select(.comment_id==1001) | .resolved' "${state_file}")" = "true" ]
}

@test "posts the reply with the sha citation appended, resolves, and sets both flags in one call" {
  run "${SCRIPT}" o r 7 "${state_file}" 1001 --thread-map "${tmap}" --me myself --sha abc1234 --sha def5678
  [ "${status}" -eq 0 ]
  [[ "${output}" == "REPLY_RESOLVED comment=1001 reply=posted resolve=done" ]]

  # Body: draft, blank line, then every sha comma-separated.
  grep -q "confirmed defect, fixed" "${body_log}"
  grep -q "addressed in abc1234, def5678" "${body_log}"
  # Both the REST reply and the GraphQL resolve went out, in that order.
  grep -q "comments/1001/replies" "${gh_log}"
  grep -q "THREAD_1001" "${gh_log}"
  [ "$(grep -c 'replies' "${gh_log}")" -eq 1 ]

  [ "$(jq -r '.ledger[] | select(.comment_id==1001) | .reply_posted' "${state_file}")" = "true" ]
  [ "$(jq -r '.ledger[] | select(.comment_id==1001) | .resolved' "${state_file}")" = "true" ]
  [ "$(jq -r '.updated_at' "${state_file}")" != "null" ]
  # Row-pollution class: top-level fields never land on a row.
  [ "$(jq '[.ledger[] | select(has("updated_at") or has("phase"))] | length' "${state_file}")" -eq 0 ]
}

@test "a push-back reply is posted as-is, with no citation appended" {
  run "${SCRIPT}" o r 7 "${state_file}" 2002 --thread-map "${tmap}" --me myself
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"reply=posted"* ]]
  grep -q "this one is a false positive" "${body_log}"
  refute grep -q "addressed in" "${body_log}"
}

@test "a null reply_draft with shas posts the citation alone, never the literal string null" {
  run "${SCRIPT}" o r 7 "${state_file}" 3003 --thread-map "${tmap}" --me myself --sha cafe123
  [ "${status}" -eq 0 ]
  grep -q "addressed in cafe123" "${body_log}"
  refute grep -qx "null" "${body_log}"
  refute grep -q "^null" "${body_log}"
}

@test "a followup appends the Tracked in line" {
  jq '.ledger += [{comment_id: 6006, round: 1, source: "copilot", verdict: "followup",
                   reply_draft: "deferred for these reasons", reply_posted: false, resolved: false}]' \
    "${state_file}" > "${state_file}.t" && mv "${state_file}.t" "${state_file}"
  jq '. + {"6006": {id: "THREAD_6006", comments: [], total: 0}}' "${tmap}" > "${tmap}.t" && mv "${tmap}.t" "${tmap}"

  run "${SCRIPT}" o r 7 "${state_file}" 6006 --thread-map "${tmap}" --me myself \
    --issue-url "https://github.com/o/r/issues/69"
  [ "${status}" -eq 0 ]
  grep -q "deferred for these reasons" "${body_log}"
  grep -q "Tracked in https://github.com/o/r/issues/69" "${body_log}"
}

@test "an external-fix appends the Addressed-outside-this-repo line, not Tracked in" {
  jq '.ledger += [{comment_id: 7007, round: 1, source: "copilot", verdict: "external-fix",
                   reply_draft: "agreed, updating the PR description directly",
                   reply_posted: false, resolved: false}]' \
    "${state_file}" > "${state_file}.t" && mv "${state_file}.t" "${state_file}"
  jq '. + {"7007": {id: "THREAD_7007", comments: [], total: 0}}' "${tmap}" > "${tmap}.t" && mv "${tmap}.t" "${tmap}"

  run "${SCRIPT}" o r 7 "${state_file}" 7007 --thread-map "${tmap}" --me myself \
    --external-ref "PR description updated (https://github.com/o/r/pull/7)"
  [ "${status}" -eq 0 ]
  grep -q "agreed, updating the PR description directly" "${body_log}"
  grep -q "Addressed outside this repo: PR description updated (https://github.com/o/r/pull/7)" "${body_log}"
  refute grep -q "Tracked in" "${body_log}"
  [ "$(jq -r '.ledger[] | select(.comment_id==7007) | .reply_posted' "${state_file}")" = "true" ]
  [ "$(jq -r '.ledger[] | select(.comment_id==7007) | .resolved' "${state_file}")" = "true" ]
}

@test "the existing --sha and --issue-url modes are unchanged by adding --external-ref" {
  run "${SCRIPT}" o r 7 "${state_file}" 1001 --thread-map "${tmap}" --me myself --sha abc1234 --sha def5678
  [ "${status}" -eq 0 ]
  grep -q "addressed in abc1234, def5678" "${body_log}"
  refute grep -q "Addressed outside this repo" "${body_log}"

  jq '.ledger += [{comment_id: 8008, round: 1, source: "copilot", verdict: "followup",
                   reply_draft: "deferred, tracked separately", reply_posted: false, resolved: false}]' \
    "${state_file}" > "${state_file}.t" && mv "${state_file}.t" "${state_file}"
  jq '. + {"8008": {id: "THREAD_8008", comments: [], total: 0}}' "${tmap}" > "${tmap}.t" && mv "${tmap}.t" "${tmap}"
  run "${SCRIPT}" o r 7 "${state_file}" 8008 --thread-map "${tmap}" --me myself \
    --issue-url "https://github.com/o/r/issues/70"
  [ "${status}" -eq 0 ]
  grep -q "Tracked in https://github.com/o/r/issues/70" "${body_log}"
  refute grep -q "Addressed outside this repo" "${body_log}"
}

@test "the ledger fast path skips the POST entirely and queries nothing" {
  jq '.ledger = [.ledger[] | if .comment_id == 1001 then .reply_posted = true else . end]' \
    "${state_file}" > "${state_file}.t" && mv "${state_file}.t" "${state_file}"

  run "${SCRIPT}" o r 7 "${state_file}" 1001 --thread-map "${tmap}" --me myself --sha abc1234
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"reply=already-flagged"* ]]
  [[ "${output}" == *"resolve=done"* ]]
  refute grep -q "replies" "${gh_log}"
  grep -q "THREAD_1001" "${gh_log}"
}

@test "the ground-truth pre-send check catches a reply already on the thread and does not duplicate it" {
  # The interrupt shape: the POST landed but the ledger write did not, so the flag is still false.
  jq '.["1001"].comments += [{author: {login: "myself"}, body: "confirmed defect, fixed\n\naddressed in abc1234"}]' \
    "${tmap}" > "${tmap}.t" && mv "${tmap}.t" "${tmap}"

  run "${SCRIPT}" o r 7 "${state_file}" 1001 --thread-map "${tmap}" --me myself --sha abc1234
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"reply=already-on-thread"* ]]
  refute grep -q "replies" "${gh_log}"
  # It still resolves and still records both flags -- that is the point of catching it.
  [ "$(jq -r '.ledger[] | select(.comment_id==1001) | .reply_posted' "${state_file}")" = "true" ]
  [ "$(jq -r '.ledger[] | select(.comment_id==1001) | .resolved' "${state_file}")" = "true" ]
}

@test "a same-text comment by someone else does NOT count as already sent" {
  jq '.["1001"].comments += [{author: {login: "someone-else"}, body: "confirmed defect, fixed\n\naddressed in abc1234"}]' \
    "${tmap}" > "${tmap}.t" && mv "${tmap}.t" "${tmap}"

  run "${SCRIPT}" o r 7 "${state_file}" 1001 --thread-map "${tmap}" --me myself --sha abc1234
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"reply=posted"* ]]
  grep -q "replies" "${gh_log}"
}

@test "a longer earlier comment that CONTAINS this reply's body is not a match -- the POST still happens" {
  # A short body (e.g. a citation-only reply for a null reply_draft) can be a substring of any
  # longer earlier comment by the same identity. A substring match would wrongly skip the POST and
  # then still resolve, silently losing the reply.
  jq '.["3003"].comments += [{author: {login: "myself"}, body: "some much longer earlier comment that happens to contain addressed in cafe123 somewhere in its text"}]' \
    "${tmap}" > "${tmap}.t" && mv "${tmap}.t" "${tmap}"

  run "${SCRIPT}" o r 7 "${state_file}" 3003 --thread-map "${tmap}" --me myself --sha cafe123
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"reply=posted"* ]]
  grep -q "replies" "${gh_log}"
}

@test "a CRLF/trailing-whitespace difference still counts as already sent (normalized equality)" {
  jq '.["1001"].comments += [{author: {login: "myself"}, body: "confirmed defect, fixed\r\n\r\naddressed in abc1234\n  "}]' \
    "${tmap}" > "${tmap}.t" && mv "${tmap}.t" "${tmap}"

  run "${SCRIPT}" o r 7 "${state_file}" 1001 --thread-map "${tmap}" --me myself --sha abc1234
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"reply=already-on-thread"* ]]
  refute grep -q "replies" "${gh_log}"
}

@test "REPLY_RESOLVE_ERROR: a failed resolve fails loud but DOES flag the reply as posted" {
  cat > "${STUB_BIN}/gh" <<EOF
#!/usr/bin/env bash
echo "\$*" >> "${gh_log}"
case "\$*" in
  *"/replies"*) echo '{"id": 1}' ;;
  *resolveReviewThread*) echo "graphql: something broke" >&2; exit 1 ;;
  *) exit 9 ;;
esac
EOF
  chmod +x "${STUB_BIN}/gh"

  run "${SCRIPT}" o r 7 "${state_file}" 1001 --thread-map "${tmap}" --me myself --sha abc1234
  [ "${status}" -eq 2 ]
  [[ "${output}" == *"resolveReviewThread failed"* ]]
  [[ "${output}" == *"replied-but-unresolved"* ]]
  # The reply flag IS set -- the reply is genuinely on the thread, and this is exactly the
  # recoverable state the sweep's did-I-forget recovery and SKILL.md's resume check 5 need to see.
  [ "$(jq -r '.ledger[] | select(.comment_id==1001) | .reply_posted' "${state_file}")" = "true" ]
  [ "$(jq -r '.ledger[] | select(.comment_id==1001) | .resolved' "${state_file}")" = "false" ]
}

@test "REPLY_RESOLVE_ERROR: a 200 that refuses the mutation is not read as a resolve" {
  # GitHub answers a refused mutation with HTTP 200, a null payload and an `errors` array. gh
  # documents no exit code for that shape, so the script must read the mutation's own
  # `thread { isResolved }` rather than trust the exit status -- writing `resolved: true` here
  # would claim a thread is closed on GitHub when it is still open.
  cat > "${STUB_BIN}/gh" <<EOF
#!/usr/bin/env bash
echo "\$*" >> "${gh_log}"
case "\$*" in
  *"/replies"*) echo '{"id": 1}' ;;
  *resolveReviewThread*)
    echo '{"data":{"resolveReviewThread":null},"errors":[{"type":"NOT_FOUND","message":"Could not resolve to a node with the global id."}]}'
    ;;
  *) exit 9 ;;
esac
EOF
  chmod +x "${STUB_BIN}/gh"

  run "${SCRIPT}" o r 7 "${state_file}" 1001 --thread-map "${tmap}" --me myself --sha abc1234
  [ "${status}" -eq 2 ]
  [[ "${output}" == *"did not report the thread as resolved"* ]]
  [[ "${output}" == *"replied-but-unresolved"* ]]
  [ "$(jq -r '.ledger[] | select(.comment_id==1001) | .reply_posted' "${state_file}")" = "true" ]
  [ "$(jq -r '.ledger[] | select(.comment_id==1001) | .resolved' "${state_file}")" = "false" ]
}

@test "REPLY_RESOLVE_ERROR: an explicit isResolved:false is not read as a resolve either" {
  cat > "${STUB_BIN}/gh" <<EOF
#!/usr/bin/env bash
echo "\$*" >> "${gh_log}"
case "\$*" in
  *"/replies"*) echo '{"id": 1}' ;;
  *resolveReviewThread*) echo '{"data":{"resolveReviewThread":{"thread":{"isResolved":false}}}}' ;;
  *) exit 9 ;;
esac
EOF
  chmod +x "${STUB_BIN}/gh"

  run "${SCRIPT}" o r 7 "${state_file}" 1001 --thread-map "${tmap}" --me myself --sha abc1234
  [ "${status}" -eq 2 ]
  [[ "${output}" == *"isResolved=false"* ]]
  [ "$(jq -r '.ledger[] | select(.comment_id==1001) | .resolved' "${state_file}")" = "false" ]
}

@test "REPLY_RESOLVE_ERROR: malformed errors and concatenated resolve responses are refused" {
  local response response_file="${BATS_TEST_TMPDIR}/resolve-response.json"
  cat > "${STUB_BIN}/gh" <<EOF
#!/usr/bin/env bash
echo "\$*" >> "${gh_log}"
case "\$*" in
  *"/replies"*) echo '{"id": 1}' ;;
  *resolveReviewThread*) cat "${response_file}" ;;
  *) exit 9 ;;
esac
EOF
  chmod +x "${STUB_BIN}/gh"

  for response in '{"errors":false,"data":{"resolveReviewThread":{"thread":{"isResolved":true}}}}' '{"errors":{},"data":{"resolveReviewThread":{"thread":{"isResolved":true}}}}' '{"errors":"","data":{"resolveReviewThread":{"thread":{"isResolved":true}}}}' '{"errors":[],"data":{"resolveReviewThread":{"thread":{"isResolved":true}}}}' '{"errors":null,"data":{"resolveReviewThread":{"thread":{"isResolved":true}}}}' '{"errors":[{"message":"no"}]} {"data":{"resolveReviewThread":{"thread":{"isResolved":true}}}}' '{"data":{"resolveReviewThread":{"thread":{"isResolved":true}}}} {}'; do
    jq '(.ledger[] | select(.comment_id == 1001)) |= (.reply_posted = false | .resolved = false)' "${state_file}" > "${state_file}.new" && mv "${state_file}.new" "${state_file}"
    printf '%s\n' "${response}" > "${response_file}"
    run "${SCRIPT}" o r 7 "${state_file}" 1001 --thread-map "${tmap}" --me myself --sha abc1234
    [ "${status}" -eq 2 ]
    [ "$(jq -r '.ledger[] | select(.comment_id==1001) | .resolved' "${state_file}")" = "false" ]
  done
}

@test "REPLY_RESOLVE_ERROR: a non-JSON resolve response is refused, not silently accepted" {
  cat > "${STUB_BIN}/gh" <<EOF
#!/usr/bin/env bash
echo "\$*" >> "${gh_log}"
case "\$*" in
  *"/replies"*) echo '{"id": 1}' ;;
  *resolveReviewThread*) echo '<html>502 Bad Gateway</html>' ;;
  *) exit 9 ;;
esac
EOF
  chmod +x "${STUB_BIN}/gh"

  run "${SCRIPT}" o r 7 "${state_file}" 1001 --thread-map "${tmap}" --me myself --sha abc1234
  [ "${status}" -eq 2 ]
  [[ "${output}" == *"could not be parsed"* ]]
  [ "$(jq -r '.ledger[] | select(.comment_id==1001) | .resolved' "${state_file}")" = "false" ]
}

@test "REPLY_RESOLVE_ERROR: a failed reply POST never reaches the resolve step" {
  cat > "${STUB_BIN}/gh" <<EOF
#!/usr/bin/env bash
echo "\$*" >> "${gh_log}"
case "\$*" in
  *"/replies"*) echo "403 Forbidden" >&2; exit 1 ;;
  *resolveReviewThread*) echo '{"data":{"resolveReviewThread":{"thread":{"isResolved":true}}}}' ;;
  *) exit 9 ;;
esac
EOF
  chmod +x "${STUB_BIN}/gh"

  run "${SCRIPT}" o r 7 "${state_file}" 1001 --thread-map "${tmap}" --me myself --sha abc1234
  [ "${status}" -eq 2 ]
  [[ "${output}" == *"posting the reply"* ]]
  refute grep -q "resolveReviewThread" "${gh_log}"
  [ "$(jq -r '.ledger[] | select(.comment_id==1001) | .resolved' "${state_file}")" = "false" ]
}

@test "REPLY_RESOLVE_ERROR: no thread node id in the map, and a missing ledger row" {
  jq 'del(.["1001"])' "${tmap}" > "${tmap}.t" && mv "${tmap}.t" "${tmap}"
  run "${SCRIPT}" o r 7 "${state_file}" 1001 --thread-map "${tmap}" --me myself --sha abc1234
  [ "${status}" -eq 2 ]
  [[ "${output}" == *"no thread node id"* ]]

  run "${SCRIPT}" o r 7 "${state_file}" 9999 --thread-map "${tmap}" --me myself --sha abc1234
  [ "${status}" -eq 2 ]
  [[ "${output}" == *"expected exactly 1 ledger row"* ]]
}

@test "REPLY_RESOLVE_ERROR: required options and a body with nothing to say" {
  run "${SCRIPT}" o r 7 "${state_file}" 1001 --me myself
  [ "${status}" -eq 2 ]
  [[ "${output}" == *"--thread-map is required"* ]]

  run "${SCRIPT}" o r 7 "${state_file}" 1001 --thread-map "${tmap}"
  [ "${status}" -eq 2 ]
  [[ "${output}" == *"--me is required"* ]]

  # No draft, no shas, no issue url: nothing to post.
  run "${SCRIPT}" o r 7 "${state_file}" 3003 --thread-map "${tmap}" --me myself
  [ "${status}" -eq 2 ]
  [[ "${output}" == *"nothing to post"* ]]
}

@test "a body containing a bare EOF line is posted intact (never routed through a heredoc)" {
  marker="${BATS_TEST_TMPDIR}/pwned"
  jq --arg m "${marker}" '.ledger = [.ledger[] | if .comment_id == 2002
      then .reply_draft = "before\nEOF\ntouch \($m)\nafter" else . end]' \
    "${state_file}" > "${state_file}.t" && mv "${state_file}.t" "${state_file}"

  run "${SCRIPT}" o r 7 "${state_file}" 2002 --thread-map "${tmap}" --me myself
  [ "${status}" -eq 0 ]
  grep -q "^before$" "${body_log}"
  grep -q "^EOF$" "${body_log}"
  grep -q "touch ${marker}" "${body_log}"
  grep -q "^after$" "${body_log}"
  # A marker-creating command, not a deleting one: if the heredoc escape ever regressed and this
  # payload executed as shell, "touch" would CREATE the marker, so this assertion actually
  # discriminates executed-vs-not (a "rm -rf" payload whose non-existence assertion is satisfied
  # either way it went is never a proof it didn't run).
  [ ! -e "${marker}" ]
}

@test "REPLY_RESOLVE_ERROR: two citation modes at once is refused, never silently resolved by precedence" {
  # A row is addressed by commits, OR tracked in an issue, OR remedied outside the repo -- never two.
  # Resolved by precedence instead, a followup row handed a stray --sha would post
  # "addressed in <sha>" and never mention its issue, with no error anywhere.
  run "${SCRIPT}" o r 7 "${state_file}" 1001 --thread-map "${tmap}" --me myself \
    --sha abc1234 --issue-url https://github.com/o/r/issues/9
  [ "${status}" -eq 2 ]
  [[ "${output}" == *"more than one citation mode"* ]]

  run "${SCRIPT}" o r 7 "${state_file}" 1001 --thread-map "${tmap}" --me myself \
    --sha abc1234 --external-ref "PR body updated"
  [ "${status}" -eq 2 ]
  [[ "${output}" == *"more than one citation mode"* ]]

  run "${SCRIPT}" o r 7 "${state_file}" 1001 --thread-map "${tmap}" --me myself \
    --issue-url https://github.com/o/r/issues/9 --external-ref "PR body updated"
  [ "${status}" -eq 2 ]
  [[ "${output}" == *"more than one citation mode"* ]]

  # Nothing was posted or resolved on any of the three.
  [ ! -s "${gh_log}" ]
}

# --- reply_draft's type at the one outward-facing call site --------------------------

@test "REPLY_RESOLVE_ERROR: an object reply_draft is refused instead of stringified onto the thread" {
  # `jq -r` stringifies a non-string, so the object arrives as JSON text, passes a
  # `[ -n "${draft}" ]` test, and would become the reply body posted to a public PR thread.
  jq '.ledger = [.ledger[] | if .comment_id == 2002 then .reply_draft = {"a": 1} else . end]' \
    "${state_file}" > "${state_file}.t" && mv "${state_file}.t" "${state_file}"

  before="${BATS_TEST_TMPDIR}/before.json"
  cp "${state_file}" "${before}"

  run "${SCRIPT}" o r 7 "${state_file}" 2002 --thread-map "${tmap}" --me myself
  [ "${status}" -eq 2 ]
  [[ "${output}" == REPLY_RESOLVE_ERROR=* ]]
  [[ "${output}" == *"reply_draft of type object"* ]]

  # Nothing was sent: no reply POST, no resolve mutation, and the state file is untouched.
  [ ! -s "${gh_log}" ]
  [ ! -f "${body_log}" ]
  cmp "${before}" "${state_file}"
}

@test "REPLY_RESOLVE_ERROR: an array reply_draft is refused for the same reason" {
  jq '.ledger = [.ledger[] | if .comment_id == 2002 then .reply_draft = ["a"] else . end]' \
    "${state_file}" > "${state_file}.t" && mv "${state_file}.t" "${state_file}"

  run "${SCRIPT}" o r 7 "${state_file}" 2002 --thread-map "${tmap}" --me myself
  [ "${status}" -eq 2 ]
  [[ "${output}" == *"reply_draft of type array"* ]]
  [ ! -s "${gh_log}" ]
}

# --- state-file shape, both ends -----------------------------------------------------

@test "REPLY_RESOLVE_ERROR: an object ledger is refused, not silently rewritten to an array" {
  # jq iterates an OBJECT's values, so `.ledger[]?` in the row count finds the row, and
  # `.ledger = [ .ledger[] | … ]` would write the values back AS AN ARRAY with the object's keys
  # gone (here key "9").
  jq -n '{schema: 4, ledger: {"9": {comment_id: 2002, round: 1, source: "copilot",
          verdict: "push-back", reply_draft: "d", reply_posted: false, resolved: false}}}' > "${state_file}"
  before="${BATS_TEST_TMPDIR}/before.json"
  cp "${state_file}" "${before}"

  run "${SCRIPT}" o r 7 "${state_file}" 2002 --thread-map "${tmap}" --me myself
  [ "${status}" -eq 2 ]
  [[ "${output}" == REPLY_RESOLVE_ERROR=* ]]
  [[ "${output}" == *"not a single JSON object with a ledger array"* ]]
  cmp "${before}" "${state_file}"
  [ ! -s "${gh_log}" ]
}

@test "REPLY_RESOLVE_ERROR: empty, null root, non-object root, two documents and a scalar ledger are named accurately" {
  # The shape guard names each of these as a shape error, not as the row-count diagnosis
  # ("expected exactly 1 ledger row") and not with raw jq stderr ("Cannot index ...").
  for content in '' 'null' '[1,2]' '"PRECIOUS"' '{"ledger":[]} {"ledger":[]}' '{"ledger":"PRECIOUS"}' '{"schema":4}'; do
    printf '%s' "${content}" > "${state_file}"
    before="${BATS_TEST_TMPDIR}/before.json"
    cp "${state_file}" "${before}"
    : > "${gh_log}"

    run "${SCRIPT}" o r 7 "${state_file}" 2002 --thread-map "${tmap}" --me myself
    [ "${status}" -eq 2 ]
    [[ "${output}" == REPLY_RESOLVE_ERROR=* ]]
    [[ "${output}" == *"not a single JSON object with a ledger array"* ]]
    [[ "${output}" != *"Cannot index"* ]]
    [[ "${output}" != *"expected exactly 1 ledger row"* ]]
    cmp "${before}" "${state_file}"
    [ ! -s "${gh_log}" ]
  done
}

@test "REPLY_RESOLVE_ERROR: an errored/empty producer cannot install at the reply-flag write" {
  # The 0-byte install, at the one site it is reachable from: a producer that exits 0 having
  # written nothing. jq is stubbed so ONLY the reply-flag write (identified by the filter text it
  # alone carries) behaves that way; every other invocation passes through to the real jq. Without
  # the produced-temp check this `mv` installs a 0-byte state file and the script goes on to report
  # REPLY_RESOLVED -- the empty-temp mechanism, in the script that runs it twice per comment.
  real_jq="$(command -v jq)"
  stub_bin jq <<EOF
#!/usr/bin/env bash
real_jq="${real_jq}"
for a in "\$@"; do
  case "\$a" in
    *'.resolved = true'*) : ;;
    *'.reply_posted = true'*) exit 0 ;;
  esac
done
exec "\${real_jq}" "\$@"
EOF
  before="${BATS_TEST_TMPDIR}/before.json"
  cp "${state_file}" "${before}"

  run "${SCRIPT}" o r 7 "${state_file}" 2002 --thread-map "${tmap}" --me myself
  [ "${status}" -eq 2 ]
  [[ "${output}" == *"invalid or empty state file"* ]]
  cmp "${before}" "${state_file}"
  [ -s "${state_file}" ]
}

@test "REPLY_RESOLVE_ERROR: an errored/empty producer cannot install at the final write" {
  # Same guard, the second install site -- the one that also carries `.resolved = true`.
  real_jq="$(command -v jq)"
  stub_bin jq <<EOF
#!/usr/bin/env bash
real_jq="${real_jq}"
for a in "\$@"; do
  case "\$a" in
    *'.resolved = true'*) exit 0 ;;
  esac
done
exec "\${real_jq}" "\$@"
EOF
  run "${SCRIPT}" o r 7 "${state_file}" 2002 --thread-map "${tmap}" --me myself
  [ "${status}" -eq 2 ]
  [[ "${output}" == *"invalid or empty state file"* ]]
  # The reply-flag write landed first, so the file is the real state file plus reply_posted -- not
  # a 0-byte one. Byte count, not `jq -r`: an empty install is exactly what this asserts against.
  [ -s "${state_file}" ]
  [ "$(jq -r '.ledger[] | select(.comment_id==2002) | .reply_posted' "${state_file}")" = "true" ]
}

@test "REPLY_RESOLVE_ERROR: the JSON string \"true\" is not the boolean true" {
  # `(… // false) | tostring` renders both as the same four characters, so a type-confused
  # response read as resolved while the comment beside it claimed only a literal true counted.
  # The comparison now happens inside jq, on the JSON value.
  cat > "${STUB_BIN}/gh" <<EOF
#!/usr/bin/env bash
echo "\$*" >> "${gh_log}"
case "\$*" in
  *"/replies"*) echo '{"id": 1}' ;;
  *resolveReviewThread*) echo '{"data":{"resolveReviewThread":{"thread":{"isResolved":"true"}}}}' ;;
  *) exit 9 ;;
esac
EOF
  chmod +x "${STUB_BIN}/gh"

  run "${SCRIPT}" o r 7 "${state_file}" 1001 --thread-map "${tmap}" --me myself --sha abc1234
  [ "${status}" -eq 2 ]
  [[ "${output}" == *"did not report the thread as resolved"* ]]
  [ "$(jq -r '.ledger[] | select(.comment_id==1001) | .resolved' "${state_file}")" = "false" ]
}

@test "REPLY_RESOLVE_ERROR: a numeric 1 is not the boolean true either" {
  cat > "${STUB_BIN}/gh" <<EOF
#!/usr/bin/env bash
echo "\$*" >> "${gh_log}"
case "\$*" in
  *"/replies"*) echo '{"id": 1}' ;;
  *resolveReviewThread*) echo '{"data":{"resolveReviewThread":{"thread":{"isResolved":1}}}}' ;;
  *) exit 9 ;;
esac
EOF
  chmod +x "${STUB_BIN}/gh"

  run "${SCRIPT}" o r 7 "${state_file}" 1001 --thread-map "${tmap}" --me myself --sha abc1234
  [ "${status}" -eq 2 ]
  [[ "${output}" == *"did not report the thread as resolved"* ]]
  [ "$(jq -r '.ledger[] | select(.comment_id==1001) | .resolved' "${state_file}")" = "false" ]
}

@test "REPLY_RESOLVE_ERROR: a CJK reply_draft written directly to the ledger is refused before any gh call" {
  jq '.ledger |= map(if .comment_id == 2002 then .reply_draft = "The reviewer wrote `這是錯的`." else . end)' \
    "${state_file}" > "${state_file}.new" && mv "${state_file}.new" "${state_file}"
  before="${BATS_TEST_TMPDIR}/before.json"
  cp "${state_file}" "${before}"
  run "${SCRIPT}" o r 7 "${state_file}" 2002 --thread-map "${tmap}" --me myself
  [ "${status}" -eq 2 ] || { echo "${output}"; false; }
  [[ "${output}" == REPLY_RESOLVE_ERROR=*"CJK characters"* ]]
  [ ! -s "${gh_log}" ]
  [ ! -f "${body_log}" ]
  cmp "${before}" "${state_file}"
}

@test "REPLY_RESOLVE_ERROR: a CJK external_ref is refused before the reply is posted" {
  before="${BATS_TEST_TMPDIR}/before.json"
  cp "${state_file}" "${before}"
  run "${SCRIPT}" o r 7 "${state_file}" 2002 --thread-map "${tmap}" --me myself \
    --external-ref '已在上游修正 owner/repo#5'
  [ "${status}" -eq 2 ] || { echo "${output}"; false; }
  [[ "${output}" == REPLY_RESOLVE_ERROR=*"CJK characters"* ]]
  refute grep -q 'replies' "${gh_log}"
  [ ! -f "${body_log}" ]
  cmp "${before}" "${state_file}"
}
