#!/usr/bin/env bash
#
# thread-map.sh <owner> <repo> <pr>
#
# Builds the round's thread_map: databaseId (REST comment id, the thread's FIRST comment) ->
# {id: <thread node id>, comments: [{databaseId, author, body}], total: <thread's own totalCount>}.
# Used once per round by the reply step's ground-truth pre-send idempotency check and by the
# resolve step to look up a thread's GraphQL node id -- built once, reused by both, never rebuilt
# per comment. Tops up any thread whose own `comments` connection was truncated at the first 100
# with a second, thread-scoped paginated fetch -- never trusts a truncated read as "all comments
# seen" (a false "not sent yet" there risks a duplicate reply; skipping the top-up risks stranding
# a reply that should exist but was never confirmed).
#
# Honors GH_BIN env override (default gh) so tests can stub it.
#
# Output: the thread_map, as one JSON object, on stdout. Exit 2 with THREAD_MAP_ERROR=... on any
# fetch/parse failure -- never silently emit a partial or empty map on error.

set -uo pipefail

GH="${GH_BIN:-gh}"
usage="usage: thread-map.sh <owner> <repo> <pr>"

[ "$#" -eq 3 ] || { echo "THREAD_MAP_ERROR=${usage}"; exit 2; }
owner="$1"
repo="$2"
pr="$3"

script_dir=$(cd "$(dirname "${BASH_SOURCE[0]}")" >/dev/null 2>&1 && pwd) \
  || { echo "THREAD_MAP_ERROR=could not resolve this script's own directory to locate lib.sh"; exit 2; }
# shellcheck source=lib.sh
. "${script_dir}/lib.sh" \
  || { echo "THREAD_MAP_ERROR=could not source lib.sh from ${script_dir}"; exit 2; }

# Everything below is wrapped in a function called through command substitution (see the bottom of
# this file), same shape and same reason as sweep-threads.sh's `run_body` -- every `exit` below
# exits the SUBSHELL command substitution creates, landing in `$?` right after, unchanged from this
# script's behavior before the wrap.
run_body() {

# --paginate walks the OUTER reviewThreads connection's cursor only -- it does not paginate the
# nested comments connection per thread, so a thread past 100 comments would silently truncate
# here. Carry totalCount alongside the first 100 comment nodes so truncation is detectable.
if ! raw=$("${GH}" api --hostname github.com graphql --paginate --slurp -f query='
query($owner: String!, $repo: String!, $number: Int!, $endCursor: String) {
  repository(owner: $owner, name: $repo) {
    pullRequest(number: $number) {
      reviewThreads(first: 100, after: $endCursor) {
        pageInfo { hasNextPage endCursor }
        nodes {
          id
          comments(first: 100) { totalCount nodes { databaseId author { login } body } }
        }
      }
    }
  }
}' -F owner="${owner}" -F repo="${repo}" -F number="${pr}"); then
  echo "THREAD_MAP_ERROR=graphql reviewThreads fetch failed"
  exit 2
fi

# The SHAPE of the response, before the parse below turns it into a map. `--slurp` wraps each page
# in the outer array, so an answered request always carries at least one page with a `nodes` array;
# `[]` is zero pages, which is a broken read. It slips past the emptiness guard further down all on
# its own: the parse's `add // {}` renders it as `{}`, a perfectly valid map that every consumer
# reads as "this PR has no threads" (measured, exit 0). The `// {}` is right for a PR that genuinely
# has none -- one page, zero nodes -- and this is what keeps the two apart.
#
# The OUTER pagination is checked here too, and it is the same fail-open the completeness check
# further down closes for the inner one: if the last page still declares `hasNextPage: true`, whole
# threads were never fetched. Nothing downstream can see that -- a thread that never arrived has no
# entry to look short -- so the map is silently partial and this script exits 0, which its header
# promises never to do. `--paginate` is supposed to follow to the end; this script already treats
# "it stopped early" as a real failure mode for the comment connection, and the outer one deserves
# the same distrust. TYPES first, since `hasNextPage: null` on a partial response is neither true
# nor false and would slip past a bare `== true` test.
if ! printf '%s' "${raw}" | jq -e 'type == "array" and length > 0
      and all(.[]; (.data.repository.pullRequest.reviewThreads.nodes | type) == "array"
                   and (.data.repository.pullRequest.reviewThreads.pageInfo.hasNextPage | type) == "boolean")
      and (last.data.repository.pullRequest.reviewThreads.pageInfo.hasNextPage == false)' >/dev/null 2>&1; then
  echo "THREAD_MAP_ERROR=the reviewThreads response is not one or more pages each carrying a nodes array and a boolean hasNextPage ending false, so it cannot be read as this PR's threads"
  exit 2
fi

if ! thread_map=$(printf '%s' "${raw}" | jq '[.[] | .data.repository.pullRequest.reviewThreads.nodes[]]
  | map({(.comments.nodes[0].databaseId | tostring):
          {id: .id, comments: .comments.nodes, total: .comments.totalCount}}) | add // {}'); then
  echo "THREAD_MAP_ERROR=jq parse of reviewThreads response failed"
  exit 2
fi

# `jq` succeeding is not the same as `jq` producing something: on EMPTY input it exits 0 and writes
# nothing, so a response that never arrived -- a `gh` that exits 0 with no body, a truncated pipe --
# leaves `thread_map` as the empty string and every check after this one would run on it vacuously.
# Unchecked, a `gh` stub that prints nothing makes this script print one empty line at exit 0,
# which is neither the JSON object its header promises nor the `THREAD_MAP_ERROR` a broken read is
# supposed to be -- and downstream an empty map reads exactly like a PR with no threads at all.
# A PR that genuinely has none is `{}`, which the `add // {}` above already guarantees, so requiring
# an object here costs that case nothing.
if [ -z "${thread_map}" ] || ! printf '%s' "${thread_map}" | jq -e 'type == "object"' >/dev/null 2>&1; then
  echo "THREAD_MAP_ERROR=the reviewThreads response produced no map at all (a PR with no threads is {}, not empty)"
  exit 2
fi

# Top up any thread whose comments were truncated at 100, keyed by the thread's own node id (the
# outer reviewThreads connection above is already exhausted, so this re-queries just that one
# thread's comments connection with its own cursor). --slurp wraps each page's response in its own
# {"data": {...}} envelope, so the flattening filter below must select .data.node, not .node --
# omitting the .data hop makes every top-up silently resolve to an empty array, wiping out a
# truncated thread's comments instead of completing them.
for cid in $(printf '%s' "${thread_map}" | jq -r 'to_entries[] | select((.value.comments | length) < .value.total) | .key'); do
  tid=$(printf '%s' "${thread_map}" | jq -r --arg cid "${cid}" '.[$cid].id')
  if ! full_comments=$("${GH}" api --hostname github.com graphql --paginate --slurp -f query='
query($id: ID!, $endCursor: String) {
  node(id: $id) {
    ... on PullRequestReviewThread {
      comments(first: 100, after: $endCursor) {
        pageInfo { hasNextPage endCursor }
        nodes { databaseId author { login } body }
      }
    }
  }
}' -F id="${tid}" \
    | jq '[.[] | .data.node.comments.nodes[]]'); then
    echo "THREAD_MAP_ERROR=graphql comment top-up fetch failed for thread ${tid}"
    exit 2
  fi
  if ! thread_map=$(printf '%s' "${thread_map}" | jq --arg cid "${cid}" --argjson comments "${full_comments}" \
    '.[$cid].comments = $comments'); then
    echo "THREAD_MAP_ERROR=jq merge of topped-up comments failed for thread ${tid}"
    exit 2
  fi
done

# Every thread must now hold as many comments as it declared. The top-up loop cannot check its own
# result: a page that comes back short -- because `--paginate` stopped early, because the connection
# reported `hasNextPage` and nothing followed it, because `totalCount` and the nodes disagree at
# source -- leaves the map partial, and without this check this script would exit 0 anyway. That is
# the one thing its header
# promises never to do, and a partial map is not a visible failure downstream: `reply-resolve.sh`
# looks up a thread id and finds one, and the sweep counts a thread whose history it cannot see.
# TYPES first, then the comparison. `<` orders across types in jq rather than erroring, so a
# `totalCount` that came back `null` -- a partial GraphQL response, which is a thing this endpoint
# does -- makes `1 < null` false and every thread looks complete: a map emitted at exit 0
# carrying `"total": null`, which is not the `{id, comments, total}` shape this script's header
# promises and not something a caller can count against.
if ! printf '%s' "${thread_map}" | jq -e 'all(.[];
      (.comments | type) == "array" and (.total | type) == "number"
      and .total == (.total | floor) and .total >= 0)' >/dev/null 2>&1; then
  bad=$(printf '%s' "${thread_map}" | jq -c '[to_entries[]
        | select(((.value.comments | type) != "array") or ((.value.total | type) != "number")
                 or (.value.total != (.value.total | floor)) or (.value.total < 0))
        | {key, total: .value.total, comments: (.value.comments | type)}]' 2>/dev/null)
  echo "THREAD_MAP_ERROR=thread entries whose comments or totalCount are not a countable shape, so completeness cannot be decided: ${bad}"
  exit 2
fi

# Equality, not "not short": a count ABOVE the declared total is as much a disagreement between the
# two as one below it, and neither is a map a caller can trust.
short=$(printf '%s' "${thread_map}" | jq -r \
  '[to_entries[] | select((.value.comments | length) != .value.total)
    | "\(.key)(have \(.value.comments | length) of \(.value.total))"] | join(" ")') \
  || { echo "THREAD_MAP_ERROR=jq completeness check failed"; exit 2; }
if [ -n "${short}" ]; then
  echo "THREAD_MAP_ERROR=thread comment lists are still short after the top-up, refusing to emit a partial map: ${short}"
  exit 2
fi

printf '%s\n' "${thread_map}"

}  # end run_body

map_stdout=$(run_body)
ec=$?
printf '%s\n' "${map_stdout}"
exit "${ec}"
