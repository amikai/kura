#!/usr/bin/env bats
# Tests for thread-map.sh -- review-clerk's reply/resolve thread_map builder.

load 'test_helper'

SCRIPT="${BATS_TEST_DIRNAME}/../thread-map.sh"

setup() {
  setup_stub_path
}

@test "builds {databaseId -> {id, comments, total}} from a single-page reviewThreads response" {
  stub_bin gh <<'EOF'
#!/usr/bin/env bash
case "$*" in
  *"PullRequestReviewThread"*) echo "unexpected top-up call: $*" >&2; exit 9 ;;
  *"reviewThreads"*)
    cat <<'JSON'
[{"data":{"repository":{"pullRequest":{"reviewThreads":{"pageInfo":{"hasNextPage":false,"endCursor":null},"nodes":[
  {"id":"THREAD_1","comments":{"totalCount":2,"nodes":[
    {"databaseId":101,"author":{"login":"copilot-pull-request-reviewer"},"body":"first"},
    {"databaseId":102,"author":{"login":"alice"},"body":"reply"}
  ]}},
  {"id":"THREAD_2","comments":{"totalCount":1,"nodes":[
    {"databaseId":201,"author":{"login":"github-advanced-security"},"body":"finding"}
  ]}}
]}}}}}]
JSON
    ;;
  *) echo "unexpected gh call: $*" >&2; exit 9 ;;
esac
EOF

  run "${SCRIPT}" o r 7
  [ "${status}" -eq 0 ]
  [ "$(echo "${output}" | jq -r '.["101"].id')" = "THREAD_1" ]
  [ "$(echo "${output}" | jq -r '.["101"].comments | length')" -eq 2 ]
  [ "$(echo "${output}" | jq -r '.["201"].id')" = "THREAD_2" ]
}

@test "tops up a thread whose own comments were truncated at the first 100" {
  stub_bin gh <<'EOF'
#!/usr/bin/env bash
case "$*" in
  *"PullRequestReviewThread"*)
    cat <<'JSON'
[{"data":{"node":{"comments":{"pageInfo":{"hasNextPage":false,"endCursor":null},"nodes":[
  {"databaseId":301,"author":{"login":"alice"},"body":"first of many"},
  {"databaseId":302,"author":{"login":"bob"},"body":"the topped-up one"}
]}}}}]
JSON
    ;;
  *"reviewThreads"*)
    cat <<'JSON'
[{"data":{"repository":{"pullRequest":{"reviewThreads":{"pageInfo":{"hasNextPage":false,"endCursor":null},"nodes":[
  {"id":"THREAD_TRUNCATED","comments":{"totalCount":2,"nodes":[
    {"databaseId":301,"author":{"login":"alice"},"body":"first of many"}
  ]}}
]}}}}}]
JSON
    ;;
  *) echo "unexpected gh call: $*" >&2; exit 9 ;;
esac
EOF

  run "${SCRIPT}" o r 7
  [ "${status}" -eq 0 ]
  [ "$(echo "${output}" | jq -r '.["301"].comments | length')" -eq 2 ]
  [ "$(echo "${output}" | jq -r '.["301"].comments[1].databaseId')" -eq 302 ]
}

@test "THREAD_MAP_ERROR: a broken graphql fetch is never silently read as an empty map" {
  stub_bin gh <<'EOF'
#!/usr/bin/env bash
echo "graphql API error" >&2
exit 1
EOF

  run "${SCRIPT}" o r 7
  [ "${status}" -eq 2 ]
  [[ "${output}" == *THREAD_MAP_ERROR* ]]
}

@test "THREAD_MAP_ERROR: an EMPTY graphql response is refused, not emitted as a blank line at exit 0" {
  # A `gh` that exits 0 with no body is not a broken FETCH, so the check above never sees it -- and
  # `jq` given empty input exits 0 and prints nothing, so the parse check does not either.
  # Unguarded, that is one empty line on stdout at exit 0, which is neither the JSON object this
  # script's header promises nor a THREAD_MAP_ERROR, and which every consumer reads exactly as "this
  # PR has no threads". A PR that really has none emits `{}` (the `add // {}` in the parse), so the
  # legitimate empty case is untouched by this.
  stub_bin gh <<'EOF'
#!/usr/bin/env bash
exit 0
EOF

  run "${SCRIPT}" o r 7
  [ "${status}" -eq 2 ] || { echo "${output}"; false; }
  # Matched on the finding rather than on which guard names it: a body that never arrived fails the
  # response-shape check first (no body is not one-or-more pages), and the map-emptiness guard
  # below it covers whatever reaches that far. Both are "this is not a map", never a blank line.
  [[ "${output}" == *"THREAD_MAP_ERROR="*"reviewThreads"* ]] || { echo "${output}"; false; }
  [ "${output}" != "{}" ]
}

@test "THREAD_MAP_ERROR: a slurped response with no pages is a broken read, not a PR without threads" {
  # The emptiness guard above cannot see this one: `--slurp` wraps each page in the outer array, and
  # the parse's `add // {}` renders a zero-page `[]` as `{}` -- a perfectly valid map that every
  # consumer reads as "this PR has no threads" (measured, exit 0). The `// {}` is right for a PR that
  # genuinely has none, which is why the two have to be told apart at the response, not at the map.
  for body in '[]' '[{"data":{"repository":{"pullRequest":{"reviewThreads":{"nodes":"nope"}}}}}]' '[{"data":{}}]'; do
    cat > "${STUB_BIN}/gh" <<EOF
#!/usr/bin/env bash
printf '%s' '${body}'
EOF
    chmod +x "${STUB_BIN}/gh"

    run "${SCRIPT}" o r 7
    [ "${status}" -eq 2 ] || { echo "accepted ${body}: ${output}"; false; }
    [[ "${output}" == *"THREAD_MAP_ERROR"* ]] || { echo "${output}"; false; }
    [[ "${output}" != "{}" ]]
  done

  # One page carrying zero threads is the legitimate empty case, and still emits `{}`.
  cat > "${STUB_BIN}/gh" <<'EOF'
#!/usr/bin/env bash
printf '%s' '[{"data":{"repository":{"pullRequest":{"reviewThreads":{"pageInfo":{"hasNextPage":false},"nodes":[]}}}}}]'
EOF
  chmod +x "${STUB_BIN}/gh"

  run "${SCRIPT}" o r 7
  [ "${status}" -eq 0 ] || { echo "${output}"; false; }
  [ "${output}" = "{}" ]
}

@test "THREAD_MAP_ERROR: a totalCount that is not a count is refused, not compared across types" {
  # `<` orders across types in jq instead of erroring, so `1 < null` is false and a thread whose
  # `totalCount` came back null looked complete. Measured: exit 0 with a map carrying `"total": null`
  # -- not the `{id, comments, total}` shape this script's header promises, and nothing a caller can
  # count against. Types are checked before the comparison now, and the comparison is equality: a
  # count ABOVE the declared total is as much a disagreement as one below.
  stub_bin gh <<'EOF'
#!/usr/bin/env bash
case "$*" in
  *"PullRequestReviewThread"*) echo "unexpected top-up call: $*" >&2; exit 9 ;;
  *"reviewThreads"*)
    printf '%s' '[{"data":{"repository":{"pullRequest":{"reviewThreads":{"pageInfo":{"hasNextPage":false},"nodes":[{"id":"T1","comments":{"totalCount":null,"nodes":[{"databaseId":101,"author":{"login":"a"},"body":"x"}]}}]}}}}}]'
    ;;
  *) echo "unexpected gh call: $*" >&2; exit 9 ;;
esac
EOF

  run "${SCRIPT}" o r 7
  [ "${status}" -eq 2 ] || { echo "${output}"; false; }
  [[ "${output}" == *"not a countable shape"* ]] || { echo "${output}"; false; }
  [[ "${output}" != *'"total": null'* ]]
}

@test "THREAD_MAP_ERROR: a failing merge of topped-up comments is never silently read as an empty map" {
  # Real top-up flow (truncated thread -> successful top-up fetch), but jq itself is stubbed to
  # fail specifically on the thread_map merge filter (the `.[$cid].comments = $comments`
  # reassignment) in thread-map.sh -- everything else
  # (the initial reviewThreads parse, the truncation check, the top-up response parse) still runs
  # through the real jq, so only the unguarded reassignment is under test.
  local real_jq
  real_jq=$(command -v jq)
  cat > "${STUB_BIN}/jq" <<EOF
#!/usr/bin/env bash
case "\$*" in
  *'.comments = \$comments'*)
    echo "jq: forced merge failure" >&2
    exit 5
    ;;
  *)
    exec "${real_jq}" "\$@"
    ;;
esac
EOF
  chmod +x "${STUB_BIN}/jq"

  stub_bin gh <<'EOF'
#!/usr/bin/env bash
case "$*" in
  *"PullRequestReviewThread"*)
    cat <<'JSON'
[{"data":{"node":{"comments":{"pageInfo":{"hasNextPage":false,"endCursor":null},"nodes":[
  {"databaseId":301,"author":{"login":"alice"},"body":"first of many"},
  {"databaseId":302,"author":{"login":"bob"},"body":"the topped-up one"}
]}}}}]
JSON
    ;;
  *"reviewThreads"*)
    cat <<'JSON'
[{"data":{"repository":{"pullRequest":{"reviewThreads":{"pageInfo":{"hasNextPage":false,"endCursor":null},"nodes":[
  {"id":"THREAD_TRUNCATED","comments":{"totalCount":2,"nodes":[
    {"databaseId":301,"author":{"login":"alice"},"body":"first of many"}
  ]}}
]}}}}}]
JSON
    ;;
  *) echo "unexpected gh call: $*" >&2; exit 9 ;;
esac
EOF

  run "${SCRIPT}" o r 7
  [ "${status}" -eq 2 ]
  [[ "${output}" == *THREAD_MAP_ERROR* ]]
  [[ "${output}" != *'"301"'* ]]
}

@test "THREAD_MAP_ERROR: a top-up that comes back short is refused, not emitted as a partial map" {
  # A page that comes back short -- `--paginate` stopping early, a
  # connection reporting hasNextPage with nothing behind it, totalCount disagreeing with the nodes
  # at source -- leaves the map partial. Downstream that is invisible at exit 0:
  # reply-resolve looks up a thread id and finds one, and the sweep counts a thread whose history
  # it cannot see.
  stub_bin gh <<'EOF'
#!/usr/bin/env bash
case "$*" in
  *"PullRequestReviewThread"*)
    cat <<'JSON'
[{"data":{"node":{"comments":{"pageInfo":{"hasNextPage":true,"endCursor":"CUR"},"nodes":[
  {"databaseId":301,"author":{"login":"alice"},"body":"first"},
  {"databaseId":302,"author":{"login":"bob"},"body":"second"}
]}}}}]
JSON
    ;;
  *"reviewThreads"*)
    cat <<'JSON'
[{"data":{"repository":{"pullRequest":{"reviewThreads":{"pageInfo":{"hasNextPage":false,"endCursor":null},"nodes":[
  {"id":"THREAD_TRUNCATED","comments":{"totalCount":150,"nodes":[
    {"databaseId":301,"author":{"login":"alice"},"body":"first"}
  ]}}
]}}}}}]
JSON
    ;;
  *) echo "unexpected gh call: $*" >&2; exit 9 ;;
esac
EOF

  run "${SCRIPT}" o r 7
  [ "${status}" -eq 2 ]
  [[ "${output}" == THREAD_MAP_ERROR=* ]]
  [[ "${output}" == *"still short after the top-up"* ]]
  [[ "${output}" == *"have 2 of 150"* ]]
}

@test "THREAD_MAP_ERROR: a last page still declaring hasNextPage is a truncated read" {
  # The outer connection's half of the completeness promise. A thread that was never fetched has no
  # entry to look short, so the inner totalCount check cannot see it: the map is silently partial
  # and the script exits 0, which its header promises never to do.
  stub_bin gh <<'EOF'
#!/usr/bin/env bash
case "$*" in
  *"PullRequestReviewThread"*) echo "unexpected top-up call: $*" >&2; exit 9 ;;
  *"reviewThreads"*)
    cat <<'JSON'
[{"data":{"repository":{"pullRequest":{"reviewThreads":{"pageInfo":{"hasNextPage":true,"endCursor":"c1"},"nodes":[
  {"id":"THREAD_1","comments":{"totalCount":1,"nodes":[{"databaseId":101,"author":{"login":"copilot"},"body":"first"}]}}
]}}}}}]
JSON
    ;;
  *) echo "unexpected gh call: $*" >&2; exit 9 ;;
esac
EOF

  run "${SCRIPT}" o r 7
  [ "${status}" -eq 2 ] || { echo "${output}"; false; }
  [[ "${output}" == *"hasNextPage ending false"* ]] || { echo "${output}"; false; }
}

@test "fewer than three arguments is a usage error" {
  run "${SCRIPT}" o r
  [ "${status}" -eq 2 ]
  [[ "${output}" == "THREAD_MAP_ERROR=usage:"* ]]
}

@test "a state-file argument is a usage error" {
  run "${SCRIPT}" o r 7 "${BATS_TEST_TMPDIR}/state.json"
  [ "${status}" -eq 2 ]
  [[ "${output}" == "THREAD_MAP_ERROR=usage:"* ]]
}
