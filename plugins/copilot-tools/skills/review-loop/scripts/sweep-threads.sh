#!/usr/bin/env bash
#
# sweep-threads.sh [--read-only] <owner> <repo> <pr> <state-file>
#
# The sweep step of the round close: lists EVERY unresolved thread on the PR -- active and outdated,
# never filtering isOutdated==false, since GitHub's "Unresolved conversations" counter and the
# next Copilot round both still count an outdated-but-unresolved thread. Auto-resolves an outdated
# thread only when every comment on it (not just the last one) is bot-authored -- a truncated
# read (totalCount > fetched comments) can never default to "all bot", it's an explicit "can't
# tell" bucket -- AND at least one of its comments' databaseIds appears in this state file's
# ledger, proof this loop actually processed the thread rather than merely being able to name its
# authors. isOutdated only means the diff position moved (rebase/force-push/line shift); it does
# not mean the flagged issue was fixed, so a pre-existing bot thread this loop never analyzed
# (e.g. one posted before this loop's first-ever review) is reported as SWEEP_INCOMPLETE instead of
# being auto-resolved blind. Recovers a "did I forget to resolve one" case narrowly: only when the
# thread's last comment is authored by this identity AND the round's ledger already shows that
# comment's reply as posted. Anything else unresolved is reported, never resolved blind.
#
# FOREIGN THREADS: the first reviewThreads read is provisional and can only conservatively suppress
# mutation. Routing evidence, detail lines, and counts come from one validated final snapshot after
# recovery. A foreign review has a positive integral owner id above the positive-integral processed
# review high-water mark; ids at/below that mark but absent from the processed set remain incomplete.
# Bot/human routing uses OWNER_BOT_RE below, and an unreadable owner identity is never guessed.
#
# RECOVERY AUTHORITY: the recovery read must freshly prove a thread's owner review id is in this
# invocation's processed set, its first-comment id has exactly one coherent ledger row, and its last
# author is this authenticated identity. The state owner/repo/PR must match the invocation before any
# GitHub call. Mutations use a fixed GraphQL document plus an id variable and count as successful
# only when the response explicitly proves isResolved=true.
#
# READ-ONLY MODE (--read-only): issues neither of the two resolveReviewThread mutations -- not the
# outdated-bot auto-resolve, not the did-I-forget-one recovery -- and reports both cases as
# SWEEP_INCOMPLETE instead. Everything else (classification, foreign/human split, the final count,
# the exit contract) is unchanged. This
# exists for SKILL.md's termination gate, which is a terminal decision resting on a fact a single
# subagent reported (operating rule 7) and must be able to re-derive "zero unresolved review
# threads" itself without taking a write the round close owns. Reporting a resolvable thread as
# incomplete rather than silently excusing it is the honest direction for that caller: by the time
# the gate runs, the round close's own sweep has already resolved everything it could, so a
# thread still showing here arrived afterwards and blocking on it is correct. Never use this mode
# from the round close -- its sweep is supposed to resolve, and a read-only sweep would report
# SWEEP_INCOMPLETE forever on exactly the threads it exists to close.
#
# Honors GH_BIN env override (default gh) so tests can stub it.
#
# Output (multiple lines):
#   SWEEP_INCOMPLETE detail=<...>       # zero or more -- one per thread that can't be resolved safely
#                                        # (including an unreadable owning-review id, an unreadable
#                                        # owning-review AUTHOR on an otherwise-foreign thread, an
#                                        # unaccounted-for review below the high-water mark, or no
#                                        # processed reviews recorded at all)
#   SWEEP_FOREIGN_THREAD detail=<...> owner_kind=<bot|human>   # zero or more -- one per thread owned
#                                        # by a not-yet-processed review whose author is readable;
#                                        # excluded from the blocking incompleteness either way
#   SWEEP_RESULT unresolved=<n> total=<n> foreign=<n> foreign_human=<n>   # always the last line,
#                                        # once the fetches succeed. `foreign_human` is the subset of
#                                        # `foreign` owned by a human review -- reported so the gate
#                                        # and the round close can route it to a pause rather
#                                        # than an indefinite block (see SKILL.md's
#                                        # termination gate).
#
# The classification buckets below hold their SWEEP_INCOMPLETE lines until AFTER the recovery pass
# has run, since a thread the recovery resolves would otherwise be reported as incomplete first and
# never un-reported. Only SWEEP_RESULT's position is promised (always last); the relative order of
# the SWEEP_INCOMPLETE/SWEEP_FOREIGN_THREAD lines among themselves carries no meaning.
#
# Exit: 0 if no SWEEP_INCOMPLETE line was ever emitted AND (unresolved - foreign) == 0; 1 if any
# SWEEP_INCOMPLETE line was emitted, or unresolved-minus-foreign is non-zero; 2 if a fetch/parse
# this script needs actually failed (distinct from "found something unresolved").

set -uo pipefail

GH="${GH_BIN:-gh}"
usage="usage: sweep-threads.sh [--read-only] <owner> <repo> <pr> <state-file>"

script_dir=$(cd "$(dirname "${BASH_SOURCE[0]}")" >/dev/null 2>&1 && pwd) \
  || { echo "SWEEP_INCOMPLETE detail=could not resolve this script's own directory to locate lib.sh"; exit 2; }
# shellcheck source=lib.sh
. "${script_dir}/lib.sh" \
  || { echo "SWEEP_INCOMPLETE detail=could not source lib.sh from ${script_dir}"; exit 2; }

# --read-only is the orchestrator's mode, never the round close's: it suppresses both
# resolveReviewThread mutations below and otherwise reports exactly what a normal run would. See
# the READ-ONLY MODE note in the header for why an un-resolved-but-resolvable thread reports as
# SWEEP_INCOMPLETE here. The parser loops rather than testing `$1` once, so a known flag followed
# by an unknown one is still caught by the `--*` catch-all instead of the unknown flag being
# shifted into <owner> -- a misparse that would otherwise surface as a wrong-cause
# graphql/state-file SWEEP_INCOMPLETE instead of the `unknown argument` this guard exists to report.
#
# Options are leading-only, per the usage string above and POSIX Utility Syntax Guideline 9 ("all
# options should precede operands"): the `*) break` arm below ends the option scan at the first
# non-`--` argument, so a `--*` typo landing in an operand slot (e.g. as <repo>) is taken as that
# operand's literal value rather than refused, and surfaces as a wrong-cause SWEEP_INCOMPLETE
# (state-file or graphql fetch) instead of `unknown argument`. That gap is accepted deliberately --
# every caller in this repo (SKILL.md's termination gate, close-round.sh) passes
# --read-only first, if at all, so no caller ever produces the shape this leaves unguarded. The
# catch-all shape matches reply-resolve.sh's flag parser only on the `--*` arm itself; that parser's
# loop has no `break` arm and rejects any unknown argument, because its five positionals are consumed
# via `shift 5` before the loop starts, leaving it no operand tail to misparse.
#
# What is NOT accepted is an argument AFTER the four operands. Leaving the tail unchecked would make
# the one shape that matters fail silently and in the unsafe direction: `sweep-threads.sh o r 7
# state --read-only` -- the ordinary "options after operands" habit -- would leave
# `read_only=false` and the script would issue the very `resolveReviewThread` mutations the flag
# exists to suppress, with no diagnostic. A trailing operand is refused loudly instead, naming the
# leading-only rule,
# so the caller learns the flag did not take effect rather than discovering it from the resolves.
read_only=false
while [ "$#" -gt 0 ]; do
  case "$1" in
    --read-only) read_only=true; shift ;;
    --*) echo "SWEEP_INCOMPLETE detail=unknown argument '$1'"; exit 2 ;;
    *) break ;;
  esac
done

owner="${1:?$usage}"
repo="${2:?$usage}"
pr="${3:?$usage}"
state_file="${4:?$usage}"
shift 4
if [ "$#" -gt 0 ]; then
  line="SWEEP_INCOMPLETE detail=unexpected argument after <state-file>: '$1' -- options are leading-only, put --read-only before <owner>"
  echo "${line}"
  exit 2
fi

# Everything below is wrapped in a function called through command substitution (see the bottom of
# this file) so its ENTIRE stdout, not just its last line, is captured once and printed. Every
# `exit` below exits the SUBSHELL that command substitution creates, which lands its exit code in
# `$?` right after.
run_body() {

incomplete=false

# Bind this invocation to the state before any GitHub read or write. A mismatched or unreadable
# state is not authority for another repository or PR.
if ! jq -e --arg owner "${owner}" --arg repo "${repo}" --argjson pr "${pr}" '
    (.owner | type) == "string" and .owner == $owner
    and (.repo | type) == "string" and .repo == $repo
    and (.pr | type) == "number" and (.pr % 1 == 0) and .pr > 0 and .pr == $pr
  ' "${state_file}" >/dev/null 2>&1; then
  echo "SWEEP_INCOMPLETE detail=state target is unreadable or does not match invocation owner/repo/PR"
  exit 1
fi
if ! jq -e '(.ledger | type) == "array"' "${state_file}" >/dev/null 2>&1; then
  echo "SWEEP_INCOMPLETE detail=state ledger is not an array"
  exit 1
fi
if ! jq -e '.processed_reviews == null or
    ((.processed_reviews | type) == "array" and
     all(.processed_reviews[]; type == "object" and (.review_ids | type) == "array"))' \
    "${state_file}" >/dev/null 2>&1; then
  echo "SWEEP_INCOMPLETE detail=processed_reviews/review_ids containers are not arrays"
  exit 1
fi

# Only positive integral JSON numbers can carry review authority. Never coerce strings or compare
# across JSON types. An unavailable set remains conservative: no foreign classification and no
# recovery mutation.
processed_json=""
max_processed=""
raw_processed=$(jq -c '[.processed_reviews[]?.review_ids[]?] | unique' "${state_file}" 2>/dev/null)
if [ -z "${raw_processed}" ] || [ "${raw_processed}" = "null" ] || [ "${raw_processed}" = "[]" ]; then
  echo "SWEEP_INCOMPLETE detail=state file has no processed reviews recorded, cannot classify foreign threads"
  incomplete=true
elif ! printf '%s' "${raw_processed}" | jq -e 'all(type == "number" and (. % 1 == 0) and . > 0)' >/dev/null 2>&1; then
  bad_ids=$(printf '%s' "${raw_processed}" | jq -c '[.[] | select((type != "number") or (. % 1 != 0) or . <= 0)]' 2>/dev/null)
  echo "SWEEP_INCOMPLETE detail=processed review ids are not all numeric positive integers (${bad_ids:-unreadable}), cannot classify foreign threads"
  incomplete=true
elif ! jq -e 'all(.processed_reviews[]; (.review_ids | length) > 0
    and ((.review_ids | unique | length) == (.review_ids | length)))' \
    "${state_file}" >/dev/null 2>&1; then
  echo "SWEEP_INCOMPLETE detail=processed review id arrays must be non-empty and unique"
  incomplete=true
else
  processed_json="${raw_processed}"
  max_processed=$(printf '%s' "${processed_json}" | jq 'max')
fi

current_round=$(jq -r 'if (.round|type)=="number" and .round==(.round|floor) and .round>0 then .round else empty end' "${state_file}" 2>/dev/null)
current_reviews='[]'
if [ -n "${current_round}" ]; then
  current_reviews=$(jq -c --argjson r "${current_round}" '[.processed_reviews[]? | select(.round==$r) | .review_ids[]?] | unique' "${state_file}" 2>/dev/null) \
    || current_reviews='[]'
fi

# Render untrusted detail values as one physical line while retaining readable ordinary values.
escape_detail() {
  local escaped
  escaped=$(jq -nr --arg value "$1" '$value | @json') || return 1
  escaped=${escaped#\"}
  escaped=${escaped%\"}
  printf '%s' "${escaped}"
}

escape_json_string() {  # <JSON-encoded string>
  printf '%s' "$1" | jq -r 'if type == "string" then (@json | .[1:-1]) else error("not a string") end'
}

# The mutation source is fixed; the thread id is always a GraphQL variable. A zero command exit is
# not enough: GraphQL errors, missing data, and false/null resolution all deny success.
resolve_thread() {
  local raw_tid="$1" tid response
  decode_json_string "${raw_tid}" tid || return 1
  response=$("${GH}" api --hostname github.com graphql \
    -f query='mutation($id: ID!) { resolveReviewThread(input: {threadId: $id}) { thread { isResolved } } }' \
    -f id="${tid}") || return 1
  resolve_response_ok "${response}"
}

# Section 1's three "can't resolve this safely" buckets queue their reports here instead of
# printing them immediately, because the recovery pass in section 2 may still resolve the very same
# thread. GraphQL IDs are opaque strings, so both queues are JSON arrays and membership compares
# complete values rather than relying on whitespace delimiters.
deferred='[]'
recovered_ids='[]'

defer_report() {  # <thread id> <detail text>
  local next
  if ! next=$(printf '%s' "${deferred}" | jq -c --argjson id "$1" --arg detail "$2" \
      '. + [{id:$id, detail:$detail}]'); then
    echo "SWEEP_INCOMPLETE detail=failed to encode deferred thread report"
    incomplete=true
    return 1
  fi
  deferred="${next}"
}

record_recovered() {  # <thread id>
  local next
  if ! next=$(printf '%s' "${recovered_ids}" | jq -c --argjson id "$1" '. + [$id]'); then
    echo "SWEEP_INCOMPLETE detail=failed to encode recovered thread id"
    incomplete=true
    return 1
  fi
  recovered_ids="${next}"
}

current_round_detail() {  # <owner-review> <comment-id>
  local owner_review="$1" cid="$2" count
  [ -n "${current_round}" ] || return 1
  printf '%s' "${current_reviews}" | jq -e --argjson rid "${owner_review}" 'index($rid)!=null' >/dev/null 2>&1 || return 1
  count=$(jq -r --argjson r "${current_round}" --argjson rid "${owner_review}" --arg cid "${cid}" '
    [.ledger[]? | select(.round==$r and .review_id==$rid and (.source=="copilot" or .source=="ghas") and (.comment_id|tostring)==$cid)] | length' \
    "${state_file}" 2>/dev/null) || return 1
  if [ "${count}" -eq 1 ]; then
    printf 'current-round row incomplete comment=%s review=%s' "${cid}" "${owner_review}"
  else
    printf 'current-round ledger gap review=%s comment=%s' "${owner_review}" "${cid}"
  fi
}

# 1. List every unresolved thread, outdated or not, and classify by authorship. firstComment's
# pullRequestReview.databaseId is the owning review's id, used below to split foreign/unaccounted
# from local BEFORE the authorship classification runs -- neither a foreign nor an unaccounted
# thread ever enters that classification. The existing comments(first:100) selection (used for the
# bot/human authorship classification) is untouched; firstComment is a separate, aliased selection
# alongside it.
if ! raw=$("${GH}" api --hostname github.com graphql --paginate --slurp -f query='
query($owner: String!, $repo: String!, $number: Int!, $endCursor: String) {
  repository(owner: $owner, name: $repo) {
    pullRequest(number: $number) {
      reviewThreads(first: 100, after: $endCursor) {
        pageInfo { hasNextPage endCursor }
        nodes {
          id isResolved isOutdated path line
          firstComment: comments(first: 1) { nodes { databaseId pullRequestReview { databaseId author { login } } } }
          comments(first: 100) { totalCount nodes { databaseId author { login } } }
        }
      }
    }
  }
}' -F owner="${owner}" -F repo="${repo}" -F number="${pr}"); then
  echo "SWEEP_INCOMPLETE detail=graphql reviewThreads fetch failed"
  exit 2
fi

# Every thread's `isResolved` must be a BOOLEAN before anything is partitioned by it. GraphQL
# answers a partial failure with `data` present and the failed fields null, so a node can arrive
# with `isResolved: null` on a response that is otherwise well-formed -- and `select(.isResolved ==
# false)` puts such a thread in NO partition at all. It is then never resolved, never reported, and
# never counted, while `total` still includes it: on a two-thread response where one node carries
# `isResolved: null`, the shape guard passes and the count comes back `unresolved=0`.
#
# That is the same guess this script refuses to make about an unreadable owner login one section
# down -- a thread whose state cannot be read is incomplete, not clean. Refusing here rather than
# defaulting keeps the two answers consistent.
if ! printf '%s' "${raw}" | jq -e 'all(.[]; .data.repository.pullRequest.reviewThreads.nodes
      | all(.[]; (.isResolved | type) == "boolean"))' >/dev/null 2>&1; then
  echo "SWEEP_INCOMPLETE detail=a review thread came back with a non-boolean isResolved -- its state cannot be read, so the sweep cannot be called complete"
  exit 2
fi

first_routing_valid=true
if ! printf '%s' "${raw}" | jq -e 'all(.[]; .data.repository.pullRequest.reviewThreads.nodes
      | all(.[] | select(.isResolved == false);
          (.id | type) == "string" and (.id | length) > 0
          and (.path | type) == "string"
          and (.line == null or ((.line | type) == "number" and (.line % 1 == 0)))
          and (.firstComment.nodes[0].databaseId | type) == "number"
          and (.firstComment.nodes[0].databaseId % 1 == 0)
          and .firstComment.nodes[0].databaseId > 0
          and (.firstComment.nodes[0].pullRequestReview.databaseId | type) == "number"
          and (.firstComment.nodes[0].pullRequestReview.databaseId % 1 == 0)
          and .firstComment.nodes[0].pullRequestReview.databaseId > 0))' >/dev/null 2>&1; then
  echo "SWEEP_INCOMPLETE detail=provisional review thread routing identity is malformed; no mutation is authorized from it"
  incomplete=true
  first_routing_valid=false
fi

# Partition unresolved threads into foreign / unreadable-owner / unaccounted / local. When the
# processed-reviews set is unknown (already reported above), nothing can be classified foreign or
# unaccounted -- everything stays local, the same pre-existing fallback behavior, and the
# no-processed-reviews line alone carries the incompleteness.
if [ -n "${processed_json}" ] && [ "${first_routing_valid}" = true ]; then
  if ! partitioned=$(printf '%s' "${raw}" | jq --argjson processed "${processed_json}" --argjson maxp "${max_processed}" '
      [.[] | .data.repository.pullRequest.reviewThreads.nodes[]
        | . + {ownerReviewId: (.firstComment.nodes[0].pullRequestReview.databaseId // null),
               ownerLogin: (.firstComment.nodes[0].pullRequestReview.author.login // null),
               firstCommentId: (.firstComment.nodes[0].databaseId // null)}]
      | map(select(.isResolved == false))
      | {foreign: map(select(.ownerReviewId != null and .ownerReviewId > $maxp)),
         unreadable: map(select(.ownerReviewId == null)),
         unaccounted: map(select(.ownerReviewId != null and .ownerReviewId <= $maxp
                                  and (.ownerReviewId as $rid | ($processed | index($rid)) == null))),
         local: map(select(.ownerReviewId != null
                            and (.ownerReviewId as $rid | ($processed | index($rid)) != null)))}'); then
    echo "SWEEP_INCOMPLETE detail=jq foreign/local partition of reviewThreads failed"
    exit 2
  fi
else
  if ! partitioned=$(printf '%s' "${raw}" | jq '
      {foreign: [], unreadable: [], unaccounted: [], local: []}'); then
    echo "SWEEP_INCOMPLETE detail=jq foreign/local partition of reviewThreads failed"
    exit 2
  fi
fi

# The SAME bot-login set poll-reviews.sh and seed-round.sh all match. Owner-kind
# routing is emitted only from the validated final snapshot below; this first fetch is provisional
# and is used solely to suppress unsafe local mutation/classification.
OWNER_BOT_RE='^(copilot(-pull-request-reviewer)?|github-advanced-security)(\[bot\])?$'

# allBot is null (not false) when totalCount exceeds the fetched comments -- a truncated read must
# never default to "all bot" or "not all bot", it's an explicit third bucket. Runs only over `.local`
# -- a foreign, unreadable-owner, or unaccounted thread never reaches this classification at all.
if ! classified=$(printf '%s' "${partitioned}" | jq '.local
    | map(. + {allBot: (if .comments.totalCount > (.comments.nodes | length) then null
             else ([.comments.nodes[].author.login]
                   | all(. == "copilot-pull-request-reviewer" or . == "github-advanced-security"))
             end)})
  | {active: map(select(.isOutdated == false)),
     outdated_bot: map(select(.isOutdated == true and .allBot == true)),
     outdated_unknown: map(select(.isOutdated == true and .allBot == null)),
     outdated_human: map(select(.isOutdated == true and .allBot == false))}'); then
  echo "SWEEP_INCOMPLETE detail=jq classify of reviewThreads failed"
  exit 2
fi

# active: must already have been replied+resolved earlier this round -- if it's still here, that
# resolve didn't stick, or it's a thread nobody has touched. Either way, never resolve blind.
while IFS= read -r t; do
  [ -z "${t}" ] && continue
  raw_id=$(printf '%s' "${t}" | jq -c '.id')
  path=$(printf '%s' "${t}" | jq -r '.path')
  line=$(printf '%s' "${t}" | jq -r '.line')
  owner_review=$(printf '%s' "${t}" | jq -r '.ownerReviewId')
  cid=$(printf '%s' "${t}" | jq -r '.firstCommentId')
  if detail=$(current_round_detail "${owner_review}" "${cid}"); then
    defer_report "${raw_id}" "${detail}"
  else
    defer_report "${raw_id}" "unresolved active thread not accounted for: id=$(escape_json_string "${raw_id}") path=$(escape_detail "${path}") line=${line}"
  fi
done < <(printf '%s' "${classified}" | jq -c '.active[]')

# outdated_unknown: truncated comment read, authorship can't be fully verified.
while IFS= read -r t; do
  [ -z "${t}" ] && continue
  raw_id=$(printf '%s' "${t}" | jq -c '.id')
  path=$(printf '%s' "${t}" | jq -r '.path')
  line=$(printf '%s' "${t}" | jq -r '.line')
  defer_report "${raw_id}" "outdated thread with truncated comment read, authorship unverified: id=$(escape_json_string "${raw_id}") path=$(escape_detail "${path}") line=${line}"
done < <(printf '%s' "${classified}" | jq -c '.outdated_unknown[]')

# outdated_human: at least one human-authored comment somewhere on the thread.
while IFS= read -r t; do
  [ -z "${t}" ] && continue
  raw_id=$(printf '%s' "${t}" | jq -c '.id')
  path=$(printf '%s' "${t}" | jq -r '.path')
  line=$(printf '%s' "${t}" | jq -r '.line')
  defer_report "${raw_id}" "outdated thread has a human-authored comment: id=$(escape_json_string "${raw_id}") path=$(escape_detail "${path}") line=${line}"
done < <(printf '%s' "${classified}" | jq -c '.outdated_human[]')

# outdated_bot: every comment is bot-authored throughout (any round) -- but authorship alone only
# proves nothing here needs a HUMAN, not that this loop ever looked at it. A pre-existing bot
# thread this loop never processed is never fetched into a packet or analyst verdict, so require
# ledger evidence too: resolve only when at least one of the thread's comments' databaseId matches a
# .ledger[].comment_id in the state file, proof this loop actually processed it. No match -> report
# SWEEP_INCOMPLETE and leave it for the user instead of closing an unverified finding blind.
if ! ledger_ids=$(jq -c '[.ledger[]? | .comment_id | tostring]' "${state_file}" 2>/dev/null); then
  echo "SWEEP_INCOMPLETE detail=failed to read ledger from state file for outdated-bot evidence check"
  incomplete=true
  ledger_ids='[]'
fi

while IFS= read -r t; do
  [ -z "${t}" ] && continue
  raw_tid=$(printf '%s' "${t}" | jq -c '.id')
  path=$(printf '%s' "${t}" | jq -r '.path')
  line=$(printf '%s' "${t}" | jq -r '.line')
  has_evidence=$(printf '%s' "${t}" | jq --argjson ledger_ids "${ledger_ids}" -r \
    '[.comments.nodes[].databaseId | tostring] as $dbids
     | any($dbids[]; . as $d | $ledger_ids | index($d) != null)')
  if [ "${has_evidence}" != true ]; then
    echo "SWEEP_INCOMPLETE detail=outdated bot-authored thread never processed by this loop (no ledger evidence): id=$(escape_json_string "${raw_tid}") path=$(escape_detail "${path}") line=${line}"
    incomplete=true
    continue
  fi
  if [ "${read_only}" = true ]; then
    # No deferred report exists for this bucket -- section 1 queues reports only for active /
    # outdated_unknown / outdated_human -- so without a line here the thread would leave read-only
    # mode counted in `unresolved` but never named. Report it rather than resolve it.
    echo "SWEEP_INCOMPLETE detail=read-only: outdated bot-authored thread left unresolved, a writing sweep would auto-resolve it: id=$(escape_json_string "${raw_tid}") path=$(escape_detail "${path}") line=${line}"
    incomplete=true
    continue
  fi
  resolve_thread "${raw_tid}" \
    || { echo "SWEEP_INCOMPLETE detail=failed to auto-resolve outdated bot-authored thread $(escape_json_string "${raw_tid}")"; incomplete=true; }
done < <(printf '%s' "${classified}" | jq -c '.outdated_bot[]')

# 2. "Did I forget one" recovery. The recovery read itself must freshly prove that the owning
# review belongs to this exact processed set. First-fetch foreign ids are only an optimization.
me=""
if ! me=$("${GH}" api --hostname github.com user --jq .login) || [ -z "${me}" ]; then
  echo "SWEEP_INCOMPLETE detail=failed to fetch own identity for the did-I-forget-one check"
  incomplete=true
fi

if [ -n "${me}" ]; then
  if ! forget_raw=$("${GH}" api --hostname github.com graphql --paginate -f query='
query($owner: String!, $repo: String!, $number: Int!, $endCursor: String) {
  repository(owner: $owner, name: $repo) {
    pullRequest(number: $number) {
      reviewThreads(first: 100, after: $endCursor) {
        pageInfo { hasNextPage endCursor }
        nodes {
          id
          isResolved
          firstComment: comments(first: 1) { nodes { databaseId pullRequestReview { databaseId } } }
          lastComment: comments(last: 1) { nodes { author { login } body } }
        }
      }
    }
  }
}' -F owner="${owner}" -F repo="${repo}" -F number="${pr}" \
      --jq '.data.repository.pullRequest.reviewThreads.nodes[] | select(.isResolved == false)
            | {id, comment_id: .firstComment.nodes[0].databaseId,
               ownerReviewId: .firstComment.nodes[0].pullRequestReview.databaseId,
               lastAuthor: .lastComment.nodes[0].author.login}'); then
    echo "SWEEP_INCOMPLETE detail=did-I-forget-one graphql fetch failed"
    incomplete=true
  else
    while IFS= read -r row; do
      [ -z "${row}" ] && continue
      if ! printf '%s' "${row}" | jq -e '
          (.id | type) == "string" and (.id | length) > 0
          and (.comment_id | type) == "number" and (.comment_id % 1 == 0) and .comment_id > 0
          and (.ownerReviewId | type) == "number" and (.ownerReviewId % 1 == 0) and .ownerReviewId > 0
          and (.lastAuthor | type) == "string" and (.lastAuthor | length) > 0
        ' >/dev/null 2>&1; then
        echo "SWEEP_INCOMPLETE detail=recovery row has malformed thread, comment, owner, or author identity"
        incomplete=true
        continue
      fi
      raw_tid=$(printf '%s' "${row}" | jq -c '.id')
      cid=$(printf '%s' "${row}" | jq -r '.comment_id')
      owner_review=$(printf '%s' "${row}" | jq -r '.ownerReviewId')
      row_last=$(printf '%s' "${row}" | jq -r '.lastAuthor')

      if [ -z "${processed_json}" ]; then
        echo "SWEEP_INCOMPLETE detail=recovery authorization unavailable for thread $(escape_json_string "${raw_tid}") because processed review ids are invalid"
        incomplete=true
        continue
      fi
      if ! printf '%s' "${processed_json}" | jq -e --argjson rid "${owner_review}" 'index($rid) != null' >/dev/null; then
        if [ "${owner_review}" -gt "${max_processed}" ]; then
          continue
        fi
        echo "SWEEP_INCOMPLETE detail=recovery owning review ${owner_review} is not in the processed set for thread $(escape_json_string "${raw_tid}")"
        incomplete=true
        continue
      fi

      [ "${row_last}" = "${me}" ] || continue

      # Validate unique, exactly typed ledger evidence before authorizing any mutation.
      evidence=$(jq -c --arg cid "${cid}" '
        [.ledger[]? | select((.comment_id | tostring) == $cid)
         | {reply: (.reply_posted // null),
            resolved: (if has("resolved") then .resolved else false end)}]
      ' "${state_file}" 2>/dev/null) || evidence=""
      if [ -n "${evidence}" ] && [ "$(printf '%s' "${evidence}" | jq 'length')" -eq 0 ]; then
        echo "SWEEP_INCOMPLETE detail=thread $(escape_json_string "${raw_tid}") last comment authored by self (comment_id=${cid}) but ledger shows no recorded reply"
        incomplete=true
        continue
      fi
      if [ -z "${evidence}" ] || ! printf '%s' "${evidence}" | jq -e '
          length as $n | $n == 1 and (.[0].reply | type) == "boolean" and (.[0].resolved | type) == "boolean"
        ' >/dev/null 2>&1; then
        echo "SWEEP_INCOMPLETE detail=thread $(escape_json_string "${raw_tid}") has missing, duplicate, or malformed ledger evidence for comment_id=${cid}"
        incomplete=true
        continue
      fi
      reply_flag=$(printf '%s' "${evidence}" | jq -r '.[0].reply')
      resolved_flag=$(printf '%s' "${evidence}" | jq -r '.[0].resolved')

      if [ "${reply_flag}" != true ]; then
        echo "SWEEP_INCOMPLETE detail=thread $(escape_json_string "${raw_tid}") last comment authored by self (comment_id=${cid}) but ledger shows no recorded reply"
        incomplete=true
        continue
      fi
      [ "${resolved_flag}" = true ] && continue
      [ "${read_only}" = true ] && continue

      if resolve_thread "${raw_tid}"; then
        record_recovered "${raw_tid}"
      else
        echo "SWEEP_INCOMPLETE detail=failed to resolve did-I-forget-one thread $(escape_json_string "${raw_tid}")"
        incomplete=true
      fi
    done <<<"${forget_raw}"
  fi
fi

# Flush section 1's queued reports now that the recovery pass has had its chance, skipping every
# thread the recovery actually resolved. A thread whose reply was posted but whose resolve was
# interrupted is unresolved with lastAuthor == self, so it appears in the classification queries
# above as well as in the recovery one -- landing in `active` (its line still exists),
# `outdated_human` (our own reply makes the thread not all-bot) or `outdated_unknown` (its comment
# read was truncated past 100). Reporting those buckets inline set `incomplete=true` before the
# recovery could resolve the thread, and nothing cleared it, so the final gate exited 1 with
# unresolved==0 -- a SWEEP_INCOMPLETE for exactly the resume case the recovery was built to handle.
# This drops only the ids the recovery genuinely resolved; every other queued thread still reports,
# so the recovery's own two conditions (lastAuthor == self AND a ledger-recorded reply) remain the
# only way a thread gets closed, never a relaxed bucket rule.
deferred_rows=""
if ! printf '%s' "${deferred}" | jq -e '
    type == "array" and
    all(.[]; type == "object" and (.id | type) == "string" and (.detail | type) == "string")
  ' >/dev/null 2>&1 ||
   ! printf '%s' "${recovered_ids}" | jq -e '
    type == "array" and all(.[]; type == "string")
  ' >/dev/null 2>&1; then
  echo "SWEEP_INCOMPLETE detail=deferred or recovered thread-id state is malformed"
  incomplete=true
elif ! deferred_rows=$(printf '%s' "${deferred}" | jq -c '.[]'); then
  echo "SWEEP_INCOMPLETE detail=failed to decode deferred thread reports"
  incomplete=true
fi

while IFS= read -r record; do
  [ -z "${record}" ] && continue
  raw_tid=$(printf '%s' "${record}" | jq -c '.id') || {
    echo "SWEEP_INCOMPLETE detail=failed to decode deferred thread id"
    incomplete=true
    continue
  }
  detail=$(printf '%s' "${record}" | jq -r '.detail') || {
    echo "SWEEP_INCOMPLETE detail=failed to decode deferred thread detail"
    incomplete=true
    continue
  }
  recovered=$(printf '%s' "${recovered_ids}" | jq -r --argjson id "${raw_tid}" 'index($id) != null') || {
    echo "SWEEP_INCOMPLETE detail=failed to compare recovered thread id"
    incomplete=true
    continue
  }
  [ "${recovered}" = true ] && continue
  echo "SWEEP_INCOMPLETE detail=${detail}"
  incomplete=true
done <<<"${deferred_rows}"

# 3. Final verification. This is the sole authority for foreign routing details and every count.
# Normalize every record once, then derive unresolved and routing subsets from that value.
if ! final_raw=$("${GH}" api --hostname github.com graphql --paginate --slurp -f query='
query($owner: String!, $repo: String!, $number: Int!, $endCursor: String) {
  repository(owner: $owner, name: $repo) {
    pullRequest(number: $number) {
      reviewThreads(first: 100, after: $endCursor) {
        pageInfo { hasNextPage endCursor }
        nodes { isResolved firstComment: comments(first: 1) { nodes { databaseId pullRequestReview { databaseId author { login } } } } id path line }
      }
    }
  }
}' -F owner="${owner}" -F repo="${repo}" -F number="${pr}"); then
  echo "SWEEP_INCOMPLETE detail=final unresolved-count fetch failed"
  exit 2
fi

if ! printf '%s' "${final_raw}" | jq -e 'type == "array" and length > 0
      and all(.[]; (.data.repository.pullRequest.reviewThreads.nodes | type) == "array"
                   and (.data.repository.pullRequest.reviewThreads.pageInfo.hasNextPage | type) == "boolean"
                   and (.data.repository.pullRequest.reviewThreads.nodes
                        | all(.[]; (.isResolved | type) == "boolean")))
      and (last.data.repository.pullRequest.reviewThreads.pageInfo.hasNextPage == false)' >/dev/null 2>&1; then
  echo "SWEEP_INCOMPLETE detail=final unresolved-count read returned no pages, a page with no reviewThreads array, a thread whose isResolved is not a boolean, or a pagination that never ran out -- the sweep cannot be called complete on it"
  exit 2
fi

if ! final_records=$(printf '%s' "${final_raw}" | jq -c '
    [.[] | .data.repository.pullRequest.reviewThreads.nodes[]
      | {id, isResolved, path, line,
         firstCommentId: (.firstComment.nodes[0].databaseId // null),
         ownerReviewId: (.firstComment.nodes[0].pullRequestReview.databaseId // null),
         ownerLogin: (.firstComment.nodes[0].pullRequestReview.author.login // null)}]
  '); then
  echo "SWEEP_INCOMPLETE detail=final unresolved-count parse failed"
  exit 2
fi

total=$(printf '%s' "${final_records}" | jq 'length')
unresolved=$(printf '%s' "${final_records}" | jq '[.[] | select(.isResolved == false)] | length')
foreign=0
foreign_human=0
readable_foreign=0
unreadable_foreign=0

if ! printf '%s' "${final_records}" | jq -e 'all(.[] | select(.isResolved == false);
      (.id | type) == "string" and (.id | length) > 0
      and (.path | type) == "string"
      and (.line == null or ((.line | type) == "number" and (.line % 1 == 0)))
      and (.firstCommentId | type) == "number" and (.firstCommentId % 1 == 0) and .firstCommentId > 0
      and (.ownerReviewId | type) == "number" and (.ownerReviewId % 1 == 0) and .ownerReviewId > 0)' >/dev/null 2>&1; then
  echo "SWEEP_INCOMPLETE detail=final snapshot contains a thread with malformed identity or routing fields"
  incomplete=true
fi

# Duplicate thread ids make pagination identity conflicting even if all individual fields are typed.
if ! printf '%s' "${final_records}" | jq -e '
    ([.[].id] | length) == ([.[].id] | unique | length)
  ' >/dev/null 2>&1; then
  echo "SWEEP_INCOMPLETE detail=final snapshot contains duplicate review thread ids"
  incomplete=true
fi

while IFS= read -r record; do
  [ -z "${record}" ] && continue
  raw_path=$(printf '%s' "${record}" | jq -c '.path')
  raw_line=$(printf '%s' "${record}" | jq -c '.line')
  raw_cid=$(printf '%s' "${record}" | jq -c '.firstCommentId')
  raw_owner=$(printf '%s' "${record}" | jq -c '.ownerReviewId')

  core_ok=false
  login_ok=false
  if printf '%s' "${record}" | jq -e '
      (.id | type) == "string" and (.id | length) > 0
      and (.path | type) == "string"
      and (.line == null or ((.line | type) == "number" and (.line % 1 == 0)))
      and (.firstCommentId | type) == "number" and (.firstCommentId % 1 == 0) and .firstCommentId > 0
      and (.ownerReviewId | type) == "number" and (.ownerReviewId % 1 == 0) and .ownerReviewId > 0
    ' >/dev/null 2>&1; then
    core_ok=true
  fi
  if printf '%s' "${record}" | jq -e '
      (.ownerLogin | type) == "string" and (.ownerLogin | length) > 0
    ' >/dev/null 2>&1; then
    login_ok=true
  fi

  path_text=$(escape_detail "${raw_path}")
  line_text=$(escape_detail "${raw_line}")
  cid_text=$(escape_detail "${raw_cid}")
  owner_text=$(escape_detail "${raw_owner}")

  if [ "${core_ok}" != true ]; then
    raw_display_id=$(printf '%s' "${record}" | jq -c 'if (.id | type) == "string" then .id else (.id | tojson) end')
    if ! printf '%s' "${record}" | jq -e '(.ownerReviewId | type) == "number" and (.ownerReviewId % 1 == 0) and .ownerReviewId > 0' >/dev/null 2>&1; then
      echo "SWEEP_INCOMPLETE detail=owning review id is null or unreadable, cannot classify as foreign or local: id=$(escape_json_string "${raw_display_id}") comment=${cid_text} path=${path_text} line=${line_text}"
    else
      echo "SWEEP_INCOMPLETE detail=final unresolved thread has malformed routing fields: id=$(escape_json_string "${raw_display_id}") comment=${cid_text} owning_review=${owner_text} path=${path_text} line=${line_text}"
    fi
    incomplete=true
    continue
  fi

  raw_id=$(printf '%s' "${record}" | jq -c '.id')
  path=$(printf '%s' "${record}" | jq -r '.path')
  line=$(printf '%s' "${record}" | jq -r 'if .line == null then "null" else .line end')
  cid=$(printf '%s' "${record}" | jq -r '.firstCommentId')
  owner_review=$(printf '%s' "${record}" | jq -r '.ownerReviewId')
  owner_login=$(printf '%s' "${record}" | jq -r '.ownerLogin // ""')

  if [ -z "${processed_json}" ]; then
    continue
  fi
  if detail=$(current_round_detail "${owner_review}" "${cid}"); then
    if ! printf '%s' "${deferred}" | jq -e --argjson id "${raw_id}" 'any(.[]; .id==$id)' >/dev/null 2>&1; then
      echo "SWEEP_INCOMPLETE detail=${detail}"
      incomplete=true
    fi
    continue
  fi
  if [ "${owner_review}" -gt "${max_processed}" ]; then
    foreign=$((foreign + 1))
    if [ "${login_ok}" != true ]; then
      unreadable_foreign=$((unreadable_foreign + 1))
      echo "SWEEP_INCOMPLETE detail=foreign thread's owning review author is unreadable, cannot classify as bot- or human-owned: id=$(escape_json_string "${raw_id}") comment=${cid} owning_review=${owner_review} path=$(escape_detail "${path}") line=${line}"
      incomplete=true
      continue
    fi
    if printf '%s' "${owner_login}" | grep -Eiq "${OWNER_BOT_RE}"; then
      owner_kind=bot
    else
      owner_kind=human
      foreign_human=$((foreign_human + 1))
    fi
    readable_foreign=$((readable_foreign + 1))
    echo "SWEEP_FOREIGN_THREAD detail=id=$(escape_json_string "${raw_id}") comment=${cid} owning_review=${owner_review} owner_kind=${owner_kind} path=$(escape_detail "${path}") line=${line}"
  elif ! printf '%s' "${processed_json}" | jq -e --argjson rid "${owner_review}" 'index($rid) != null' >/dev/null; then
    echo "SWEEP_INCOMPLETE detail=owning review ${owner_review} is below the processed high-water mark but was never recorded as processed: id=$(escape_json_string "${raw_id}") path=$(escape_detail "${path}") line=${line}"
    incomplete=true
  fi
done < <(printf '%s' "${final_records}" | jq -c '.[] | select(.isResolved == false)')

if [ $((readable_foreign + unreadable_foreign)) -ne "${foreign}" ]; then
  echo "SWEEP_INCOMPLETE detail=final foreign detail invariant failed"
  incomplete=true
fi

echo "SWEEP_RESULT unresolved=${unresolved} total=${total} foreign=${foreign} foreign_human=${foreign_human}"

# Exit 0 requires BOTH no SWEEP_INCOMPLETE line above AND (unresolved - foreign) == 0, per the
# header contract -- incomplete alone under-gates: a thread that appeared between the
# classification and final fetches, or a resolve mutation whose read-your-writes hasn't caught up
# yet, can leave unresolved>foreign with incomplete still false. `unresolved` keeps counting every
# unresolved thread including foreign ones, so the number stays honest; only the exit condition
# derives "unresolved that are ours" by subtracting `foreign`.
if [ "${incomplete}" = true ] || [ "$(( unresolved - foreign ))" != 0 ]; then
  exit 1
fi
exit 0

}  # end run_body

sweep_stdout=$(run_body)
ec=$?
printf '%s\n' "${sweep_stdout}"
exit "${ec}"
