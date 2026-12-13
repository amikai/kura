#!/usr/bin/env bats
# Tests for init-round.sh -- the "round zero" three-state decision at skill entry. `gh` is stubbed;
# sibling poll, comment, and Actions scripts run against the same stub.

load 'test_helper'

SCRIPT="${BATS_TEST_DIRNAME}/../init-round.sh"

setup() {
  setup_stub_path
  export MAX_POLLS=1
  export INIT_APPEAR_MAX_POLLS=1
  export INIT_APPEAR_SLEEP=0
  head_sha="aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
  gh_log="${BATS_TEST_TMPDIR}/gh.log"
  : > "${gh_log}"
  invocation_checkout=$(git -C "${BATS_TEST_DIRNAME}" rev-parse --show-toplevel) || return 1
  outside_archive=""
  checkout="${BATS_TEST_TMPDIR}/checkout"
  git init -q "${checkout}"
  cd "${checkout}" || return 1
}

teardown() {
  [ -z "${outside_archive}" ] || rm -f "${outside_archive}"
}


run_init() {
  run bash -c "cd '${checkout}' && '${SCRIPT}' o r 7 feature/x"
}

# Builds a gh stub. $1 = reviews JSON array (the /reviews endpoint), $2 = unresolved first-comment
# databaseIds as a JSON array, $3 = review-id -> comments map, $4 = actions/runs list JSON,
# $5 = per-run detail map (id -> {head_sha, created_at}), $6 = RESOLVED first-comment databaseIds as
# a JSON array (optional, default []) -- those threads are emitted too, so the script's own
# `isResolved == false` filter is actually exercised rather than assumed. $7 = review-id -> raw
# optional review-body map used only to assert that init-round never requests review bodies.
# Each branch mimics what real `gh` would emit for that exact call shape:
#   --paginate --slurp with no --jq  -> the slurped array-of-pages, so a single page is [[...]]
#   --paginate/--jq '<expr>'         -> the result of that expr (JSONL for a `.[] | {...}` filter)
#   plain --jq '<expr>'              -> just that scalar
# Getting this wrong is how the first draft of these tests failed: poll-reviews.sh runs
# `jq 'add | ...'` over the slurped shape, and `add` on a single-level [] yields null.
make_gh() {
  # `${7:-{}}` looks like a safe default-value expansion but is not: bash's brace-matching for
  # `${...}` treats the nested `{` as needing its own closer, so it stops at the FIRST `}` and
  # leaves the second one as literal trailing text -- `f() { echo "${7:-{}}"; }; f x` prints `x}`,
  # not `x`. Compute the default in a separate step instead.
  local review_bodies="${7:-}"
  [ -n "${review_bodies}" ] || review_bodies='{}'
  cat > "${STUB_BIN}/gh" <<EOF
#!/usr/bin/env bash
echo "\$*" >> "${gh_log}"
case "\$*" in
  "api --hostname github.com repos/o/r"|"api --hostname github.com repos/O/R")
    printf '%s\n' '{"owner":{"login":"o"},"name":"r","full_name":"o/r","html_url":"https://github.com/o/r"}'
    ;;
  *"repos/o/r/rules/branches/feature%2Fx"*)
    printf '%s\n' '[{"type":"copilot_code_review","parameters":{"review_on_push":true}}]'
    ;;
  *"pulls/7/reviews/"*"/comments?"*)
    # review-comments.sh scoped endpoint: raw paginated array pages (one page in this stub).
    rid=\$(printf '%s' "\$*" | sed -n 's#.*reviews/\([0-9]*\)/comments.*#\1#p')
    printf '%s' '$3' | jq -c --arg r "\$rid" '.[\$r] // []'
    ;;
  *"pulls/7/comments?"*)
    # Optional flat metadata endpoint. It may fail without changing init-round's decision.
    if [ '${INIT_FLAT_FAIL:-0}' = 1 ]; then
      echo 'flat unavailable with attacker-controlled detail' >&2
      exit 1
    fi
    printf '%s' '$3' | jq -c '[to_entries[] as \$e | \$e.value[] | . + {pull_request_review_id:(\$e.key | tonumber), line:(.line // 77)}]'
    ;;
  *"pulls/7/reviews/"*"--jq"*".body"*)
    # Boundary trap: review bodies are not an initialization input.
    rid=\$(printf '%s' "\$*" | sed -n 's#.*reviews/\([0-9]*\).*#\1#p')
    printf '%s' '${review_bodies}' | jq -r --arg r "\$rid" '.[\$r] // ""'
    ;;
  *"pulls/7/reviews"*)
    # poll-reviews.sh: --paginate --slurp, no --jq -> array of pages
    printf '%s' '$1' | jq -c '[.]'
    ;;
  *reviewThreads*)
    # init-round.sh: --paginate --slurp with NO --jq (gh rejects that combination outright), so the
    # real shape here is the slurped array-of-pages and the script filters it itself.
    jq -cn --argjson unres '$2' --argjson res '${6:-[]}' \
      '[{data:{repository:{pullRequest:{reviewThreads:{
           pageInfo:{hasNextPage:false,endCursor:null},
           nodes:((\$unres | map({isResolved:false, comments:{nodes:[{databaseId:(.|tonumber)}]}}))
                  + (\$res | map({isResolved:true, comments:{nodes:[{databaseId:(.|tonumber)}]}})))
         }}}}}]'
    ;;
  *"pulls/7"*".head.sha"*)    printf '%s' 'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa' ;;
  *"pulls/7"*created_at*)     printf '%s' '2026-01-01T00:00:00Z' ;;
  *"actions/runs/"*)
    # by-id detail fetch: --jq '[.head_sha, .created_at] | @tsv'
    rid=\$(printf '%s' "\$*" | sed -n 's#.*actions/runs/\([0-9]*\).*#\1#p')
    printf '%s' '$5' | jq -r --arg r "\$rid" '.[\$r] | [.head_sha, .created_at] | @tsv'
    ;;
  *"actions/runs"*)
    # check-copilot-run.sh asks for --slurp on the branch scan. Enrich each list item with the
    # fixture's by-id head so the discovery path can enforce current-head identity too.
    runs=\$(printf '%s' '$4' | jq -c --argjson details '$5' \
      '.workflow_runs |= map(. + {head_sha: (\$details[(.id|tostring)].head_sha // .head_sha)})')
    case "\$*" in
      *--slurp*) printf '[%s]' "\$runs" ;;
      *)         printf '%s' "\$runs" ;;
    esac
    ;;
  *) echo "unexpected gh call: \$*" >&2; exit 9 ;;
esac
EOF
  chmod +x "${STUB_BIN}/gh"
}

@test "mixed-case target is rejected until the caller uses API canonical identity" {
  make_gh '[]' '[]' '{}' '{"workflow_runs":[]}' '{}'
  run "${SCRIPT}" O R 7 feature/x
  [ "${status}" -eq 2 ]
  [ "${output}" = "INIT_ERROR=owner/repo must use canonical GitHub casing: o/r" ]
  grep -q '^api --hostname github.com repos/O/R$' "${gh_log}"
  refute grep -q 'pulls/7/reviews' "${gh_log}"
}

@test "INIT_PENDING_REVIEW: a bot review with an unresolved thread is round 1, not a baseline" {
  # The PR-open case: Copilot reviewed automatically, nothing has processed it. `init=true` would
  # capture 5000 as the permanent baseline and exclude this review forever.
  make_gh \
    '[{"id":5000,"user":{"login":"copilot-pull-request-reviewer[bot]"},"state":"COMMENTED","commit_id":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa","submitted_at":"2026-01-01T00:01:00Z"}]' \
    '["9001"]' \
    '{"5000":[{"id":9001,"path":"a.md","line":1,"body":"finding"}]}' \
    '{"workflow_runs":[]}' '{}'

  run "${SCRIPT}" o r 7 feature/x
  [ "${status}" -eq 0 ]
  [ "${output}" = "INIT_PENDING_REVIEW baseline=5000 head_sha=${head_sha} reviews=5000" ]
  # It must not have needed the run check at all -- reviews are authoritative.
  refute grep -q "actions/runs" "${gh_log}"
}

@test "INIT_PENDING_REVIEW: raw scoped pages hydrate a null line from flat metadata" {
  make_gh \
    '[{"id":5000,"user":{"login":"copilot-pull-request-reviewer[bot]"},"state":"COMMENTED","commit_id":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa","submitted_at":"2026-01-01T00:01:00Z"}]' \
    '["9001"]' \
    '{"5000":[{"id":9001,"path":"a.md","line":null,"body":"finding"}]}' \
    '{"workflow_runs":[]}' '{}'

  run "${SCRIPT}" o r 7 feature/x
  [ "${status}" -eq 0 ]
  [ "${output}" = "INIT_PENDING_REVIEW baseline=5000 head_sha=${head_sha} reviews=5000" ]
  grep -q 'pulls/7/reviews/5000/comments?per_page=100' "${gh_log}"
  grep -q 'pulls/7/comments?per_page=100' "${gh_log}"
}

@test "INIT_PENDING_REVIEW: flat hydration failure warns but is not INIT_ERROR" {
  export INIT_FLAT_FAIL=1
  make_gh \
    '[{"id":5000,"user":{"login":"copilot-pull-request-reviewer[bot]"},"state":"COMMENTED","commit_id":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa","submitted_at":"2026-01-01T00:01:00Z"}]' \
    '["9001"]' \
    '{"5000":[{"id":9001,"path":"a.md","line":null,"body":"finding"}]}' \
    '{"workflow_runs":[]}' '{}'

  run "${SCRIPT}" o r 7 feature/x
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"REVIEW_COMMENTS_WARNING=flat hydration unavailable"* ]]
  [[ "${output}" == *"INIT_PENDING_REVIEW baseline=5000 head_sha=${head_sha} reviews=5000"* ]]
  [[ "${output}" != *"INIT_ERROR="* ]]
}

@test "only current-head reviews with pending inline work are hydrated from comment-only reviews" {
  make_gh \
    '[{"id":5000,"user":{"login":"copilot-pull-request-reviewer[bot]"},"state":"COMMENTED","commit_id":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa","submitted_at":"2026-01-01T00:01:00Z"},
      {"id":6000,"user":{"login":"copilot-pull-request-reviewer[bot]"},"state":"COMMENTED","commit_id":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa","submitted_at":"2026-01-01T00:02:00Z"}]' \
    '["9002"]' \
    '{"5000":[{"id":9001,"path":"a.md","line":1,"body":"already handled"}],
      "6000":[{"id":9002,"path":"b.md","line":2,"body":"still open"}]}' \
    '{"workflow_runs":[]}' '{}'

  run "${SCRIPT}" o r 7 feature/x
  [ "${status}" -eq 0 ]
  [ "${output}" = "INIT_PENDING_REVIEW baseline=6000 head_sha=${head_sha} reviews=6000" ]
}

@test "INIT_WAITING_REVIEW: a run in flight for THIS head is observed without a manual request" {
  # Copilot was triggered on PR open and is still running -- no review yet. Triggering again would
  # cancel it, and if the review landed in between the fresh baseline would swallow it.
  make_gh \
    '[]' '[]' '{}' \
    '{"workflow_runs":[{"id":111,"name":"Running Copilot Code Review","status":"in_progress","conclusion":null,"created_at":"2026-01-01T00:00:30Z"}]}' \
    "{\"111\":{\"head_sha\":\"${head_sha}\",\"created_at\":\"2026-01-01T00:00:30Z\"}}"

  run "${SCRIPT}" o r 7 feature/x
  [ "${status}" -eq 0 ]
  [ "${output}" = "INIT_WAITING_REVIEW baseline=0 head_sha=${head_sha} run_id=111 status=active" ]
  refute grep -q 'pr edit\|add-reviewer' "${gh_log}"
}

@test "INIT_WAITING_REVIEW: a newer stale-head run cannot hide the active current-head run" {
  make_gh \
    '[]' '[]' '{}' \
    '{"workflow_runs":[
      {"id":111,"name":"Running Copilot Code Review","status":"in_progress","conclusion":null,"created_at":"2026-01-01T00:00:30Z"},
      {"id":222,"name":"Running Copilot Code Review","status":"completed","conclusion":"success","created_at":"2026-01-01T00:00:40Z"}]}' \
    "{\"111\":{\"head_sha\":\"${head_sha}\",\"created_at\":\"2026-01-01T00:00:30Z\"},\"222\":{\"head_sha\":\"bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb\",\"created_at\":\"2026-01-01T00:00:40Z\"}}"

  run "${SCRIPT}" o r 7 feature/x
  [ "${status}" -eq 0 ]
  [ "${output}" = "INIT_WAITING_REVIEW baseline=0 head_sha=${head_sha} run_id=111 status=active" ]
}

@test "INIT_WAITING_REVIEW: an active current-head run wins over a newer completed run" {
  make_gh \
    '[]' '[]' '{}' \
    '{"workflow_runs":[
      {"id":111,"name":"Running Copilot Code Review","status":"in_progress","conclusion":null,"created_at":"2026-01-01T00:00:30Z"},
      {"id":222,"name":"Running Copilot Code Review","status":"completed","conclusion":"success","created_at":"2026-01-01T00:00:40Z"}]}' \
    "{\"111\":{\"head_sha\":\"${head_sha}\",\"created_at\":\"2026-01-01T00:00:30Z\"},\"222\":{\"head_sha\":\"${head_sha}\",\"created_at\":\"2026-01-01T00:00:40Z\"}}"

  run "${SCRIPT}" o r 7 feature/x
  [ "${status}" -eq 0 ]
  [ "${output}" = "INIT_WAITING_REVIEW baseline=0 head_sha=${head_sha} run_id=111 status=active" ]
}

@test "INIT_WAITING_REVIEW: a just-completed run with no review yet is observed without a manual request" {
  # The review can lag run completion by ~90s. watch-review.sh's review grace decides this,
  # not a re-trigger from here, which would cancel a run that may still produce the review.
  make_gh \
    '[]' '[]' '{}' \
    '{"workflow_runs":[{"id":222,"name":"Running Copilot Code Review","status":"completed","conclusion":"success","created_at":"2026-01-01T00:00:30Z"}]}' \
    "{\"222\":{\"head_sha\":\"${head_sha}\",\"created_at\":\"2026-01-01T00:00:30Z\"}}"

  run "${SCRIPT}" o r 7 feature/x
  [ "${status}" -eq 0 ]
  [[ "${output}" == "INIT_WAITING_REVIEW baseline=0 head_sha=${head_sha} run_id=222 status=completed" ]]
}

@test "INIT_ERROR: a stale-head run is not automatic-review evidence for the current head" {
  # A run from a previous push. Relevance by head avoids both a stale-run false positive and any
  # non-portable date arithmetic.
  make_gh \
    '[]' '[]' '{}' \
    '{"workflow_runs":[{"id":333,"name":"Running Copilot Code Review","status":"completed","conclusion":"success","created_at":"2026-01-01T00:00:30Z"}]}' \
    '{"333":{"head_sha":"bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb","created_at":"2026-01-01T00:00:30Z"}}'

  run "${SCRIPT}" o r 7 feature/x
  [ "${status}" -eq 2 ]
  [[ "${output}" == *"INIT_ERROR=AUTOMATIC_REVIEW_REQUIRED: no current-head Copilot review or Actions run appeared"* ]]
}

@test "INIT_ERROR: no current-head review or run after the appearance window" {
  make_gh '[]' '[]' '{}' '{"workflow_runs":[]}' '{}'
  run "${SCRIPT}" o r 7 feature/x
  [ "${status}" -eq 2 ]
  [[ "${output}" == *"INIT_ERROR=AUTOMATIC_REVIEW_REQUIRED: no current-head Copilot review or Actions run appeared"* ]]
}

@test "automatic entry: fully handled comment-only reviews still need fresh current-head evidence" {
  # A loop that already ran and terminated cleanly (state file deleted, threads resolved). Nothing is
  # unprocessed, so this is the ordinary first-round path -- and the baseline must be the current
  # max, not 0, or the whole history would be reprocessed.
  make_gh \
    '[{"id":5000,"user":{"login":"copilot-pull-request-reviewer[bot]"},"state":"COMMENTED","commit_id":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa","submitted_at":"2026-01-01T00:01:00Z"},
      {"id":6000,"user":{"login":"copilot-pull-request-reviewer[bot]"},"state":"COMMENTED","commit_id":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa","submitted_at":"2026-01-01T00:02:00Z"}]' \
    '[]' \
    '{"5000":[{"id":9001,"path":"a.md","line":1,"body":"handled"}],"6000":[{"id":9002,"path":"b.md","line":2,"body":"handled"}]}' \
    '{"workflow_runs":[]}' '{}'

  run "${SCRIPT}" o r 7 feature/x
  [ "${status}" -eq 2 ]
  [[ "${output}" == *"INIT_ERROR=AUTOMATIC_REVIEW_REQUIRED: no current-head Copilot review or Actions run appeared"* ]]
}

@test "automatic entry: a foreign unresolved thread does not replace current-head review evidence" {
  # A human comment left unresolved on a PR whose bot reviews are all handled. That is the user's to
  # deal with, not an unprocessed Copilot round.
  make_gh \
    '[{"id":5000,"user":{"login":"copilot-pull-request-reviewer[bot]"},"state":"COMMENTED","commit_id":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa","submitted_at":"2026-01-01T00:01:00Z"}]' \
    '["7777"]' \
    '{"5000":[{"id":9001,"path":"a.md","line":1,"body":"handled"}]}' \
    '{"workflow_runs":[]}' '{}'

  run "${SCRIPT}" o r 7 feature/x
  [ "${status}" -eq 2 ]
  [[ "${output}" == *"INIT_ERROR=AUTOMATIC_REVIEW_REQUIRED: no current-head Copilot review or Actions run appeared"* ]]
}

@test "INIT_ERROR: a broken reviews read is never mistaken for a fresh start" {
  cat > "${STUB_BIN}/gh" <<'EOF'
#!/usr/bin/env bash
case "$*" in
  "api --hostname github.com repos/o/r") printf '%s\n' '{"owner":{"login":"o"},"name":"r","full_name":"o/r","html_url":"https://github.com/o/r"}' ;;
  *"pulls/7"*".head.sha"*) printf '%s' 'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa' ;;
  *"rules/branches/feature%2Fx"*) printf '%s' '[{"type":"copilot_code_review","parameters":{"review_on_push":true}}]' ;;
  *"pulls/7/reviews"*) echo "boom: rate limited" >&2; exit 1 ;;
  *) echo "unexpected: $*" >&2; exit 9 ;;
esac
EOF
  chmod +x "${STUB_BIN}/gh"

  run "${SCRIPT}" o r 7 feature/x
  [ "${status}" -eq 2 ]
  # bats' `run` merges stderr into $output, so match on containment, not on the line start.
  [[ "${output}" == *INIT_ERROR=* ]]
  [[ "${output}" == *"reviews read failed"* ]]
}

@test "INIT_ERROR: a broken run check is never mistaken for NO_RUN" {
  cat > "${STUB_BIN}/gh" <<EOF
#!/usr/bin/env bash
case "\$*" in
  "api --hostname github.com repos/o/r") printf '%s\n' '{"owner":{"login":"o"},"name":"r","full_name":"o/r","html_url":"https://github.com/o/r"}' ;;
  *"pulls/7"*".head.sha"*) printf '%s' 'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa' ;;
  *"rules/branches/feature%2Fx"*) printf '%s' '[{"type":"copilot_code_review","parameters":{"review_on_push":true}}]' ;;
  *"pulls/7/reviews"*)      printf '%s' '[[]]' ;;
  *reviewThreads*)          printf '%s' '[]' ;;
  *"pulls/7"*".head.sha"*)  printf '%s' 'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa' ;;
  *"pulls/7"*created_at*)   printf '%s' '2026-01-01T00:00:00Z' ;;
  *"actions/runs"*)         echo "boom" >&2; exit 1 ;;
  *) exit 9 ;;
esac
EOF
  chmod +x "${STUB_BIN}/gh"

  run "${SCRIPT}" o r 7 feature/x
  [ "${status}" -eq 2 ]
  [[ "${output}" == *"run check failed"* ]]
}

@test "INIT_ERROR: a broken graphql threads read fails loud rather than assuming nothing is pending" {
  make_gh \
    '[{"id":5000,"user":{"login":"copilot-pull-request-reviewer[bot]"},"state":"COMMENTED","commit_id":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa","submitted_at":"2026-01-01T00:01:00Z"}]' \
    '[]' '{}' '{"workflow_runs":[]}' '{}'
  # Override just the graphql branch to fail.
  cat > "${STUB_BIN}/gh" <<EOF
#!/usr/bin/env bash
case "\$*" in
  "api --hostname github.com repos/o/r") printf '%s\n' '{"owner":{"login":"o"},"name":"r","full_name":"o/r","html_url":"https://github.com/o/r"}' ;;
  *"pulls/7"*".head.sha"*) printf '%s' 'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa' ;;
  *"rules/branches/feature%2Fx"*) printf '%s' '[{"type":"copilot_code_review","parameters":{"review_on_push":true}}]' ;;
  *"pulls/7/reviews"*) printf '%s' '[[{"id":5000,"user":{"login":"copilot-pull-request-reviewer[bot]"},"state":"COMMENTED","commit_id":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa","submitted_at":"2026-01-01T00:01:00Z"}]]' ;;
  *reviewThreads*)     echo "graphql exploded" >&2; exit 1 ;;
  *) exit 9 ;;
esac
EOF
  chmod +x "${STUB_BIN}/gh"

  run "${SCRIPT}" o r 7 feature/x
  [ "${status}" -eq 2 ]
  [[ "${output}" == *"reviewThreads read failed"* ]]
}

@test "automatic entry: a resolved comment-only review still needs fresh current-head evidence" {
  # The isResolved filter now runs in the script rather than inside gh's own --jq (gh refuses
  # --slurp with --jq), so it needs real coverage: this thread's first comment belongs to review
  # 5000, and only its resolved state keeps this out of INIT_PENDING_REVIEW.
  make_gh \
    '[{"id":5000,"user":{"login":"copilot-pull-request-reviewer[bot]"},"state":"COMMENTED","commit_id":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa","submitted_at":"2026-01-01T00:01:00Z"}]' \
    '[]' \
    '{"5000":[{"id":9001,"path":"a.md","line":1,"body":"already resolved"}]}' \
    '{"workflow_runs":[]}' '{}' \
    '["9001"]'

  run "${SCRIPT}" o r 7 feature/x
  [ "${status}" -eq 2 ]
  [[ "${output}" == *"INIT_ERROR=AUTOMATIC_REVIEW_REQUIRED: no current-head Copilot review or Actions run appeared"* ]]
}

@test "INIT_PENDING_REVIEW: an unresolved thread is still found alongside resolved ones" {
  # The mirror of the test above -- proves the filter selects rather than rejects wholesale.
  make_gh \
    '[{"id":5000,"user":{"login":"copilot-pull-request-reviewer[bot]"},"state":"COMMENTED","commit_id":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa","submitted_at":"2026-01-01T00:01:00Z"}]' \
    '["9002"]' \
    '{"5000":[{"id":9001,"path":"a.md","line":1,"body":"done"},{"id":9002,"path":"b.md","line":2,"body":"open"}]}' \
    '{"workflow_runs":[]}' '{}' \
    '["9001"]'

  run "${SCRIPT}" o r 7 feature/x
  [ "${status}" -eq 0 ]
  [ "${output}" = "INIT_PENDING_REVIEW baseline=5000 head_sha=${head_sha} reviews=5000" ]
}

@test "INIT_ERROR: an unparseable graphql payload is never read as nothing-pending" {
  cat > "${STUB_BIN}/gh" <<EOF
#!/usr/bin/env bash
case "\$*" in
  "api --hostname github.com repos/o/r") printf '%s\n' '{"owner":{"login":"o"},"name":"r","full_name":"o/r","html_url":"https://github.com/o/r"}' ;;
  *"pulls/7"*".head.sha"*) printf '%s' 'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa' ;;
  *"rules/branches/feature%2Fx"*) printf '%s' '[{"type":"copilot_code_review","parameters":{"review_on_push":true}}]' ;;
  *"pulls/7/reviews"*) printf '%s' '[[{"id":5000,"user":{"login":"copilot-pull-request-reviewer[bot]"},"state":"COMMENTED","commit_id":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa","submitted_at":"2026-01-01T00:01:00Z"}]]' ;;
  *reviewThreads*)     printf '%s' '{"errors":[{"message":"something changed"}]}' ;;
  *) exit 9 ;;
esac
EOF
  chmod +x "${STUB_BIN}/gh"

  run "${SCRIPT}" o r 7 feature/x
  [ "${status}" -eq 2 ]
  [[ "${output}" == *"reviewThreads response could not be parsed"* ]]
}

@test "a current-head commented review with no inline comments is pending, not AUTOMATIC_REVIEW_REQUIRED" {
  # The review of this head exists; its Actions run may have expired. The empty-verdict route
  # closes it, and the review body is not read to decide that.
  make_gh \
    '[{"id":5000,"user":{"login":"copilot-pull-request-reviewer[bot]"},"state":"COMMENTED","commit_id":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa","submitted_at":"2026-01-01T00:01:00Z","body":"<details><summary>Suppressed comments (1)</summary></details>"}]' \
    '[]' '{"5000":[]}' '{"workflow_runs":[]}' '{}'

  run_init
  [ "${status}" -eq 0 ]
  [ "${output}" = "INIT_PENDING_REVIEW baseline=5000 head_sha=${head_sha} reviews=5000" ]
  refute grep -q -- '--jq .body' "${gh_log}"
}

@test "a current-head approval with no inline comments still starts round work" {
  make_gh \
    '[{"id":5000,"user":{"login":"copilot-pull-request-reviewer[bot]"},"state":"APPROVED","commit_id":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa","submitted_at":"2026-01-01T00:01:00Z"}]' \
    '[]' '{"5000":[]}' '{"workflow_runs":[]}' '{}'

  run_init
  [ "${status}" -eq 0 ]
  [ "${output}" = "INIT_PENDING_REVIEW baseline=5000 head_sha=${head_sha} reviews=5000" ]
}
