#!/usr/bin/env bats
# Tests for seed-round.sh published-comment, GHAS, CI, and state-write contracts.

load 'test_helper'

SCRIPT="${BATS_TEST_DIRNAME}/../seed-round.sh"

setup() {
  setup_stub_path
  state_file="${BATS_TEST_TMPDIR}/state.json"
  packet="${BATS_TEST_TMPDIR}/packet.json"
  verdicts="${BATS_TEST_TMPDIR}/verdicts.json"
  export SEED_PACKET_DIR="${BATS_TEST_TMPDIR}"
  echo '{"schema":4,"owner":"o","repo":"r","pr":7,"round":1,"baseline":100,"ledger":[],"processed_reviews":[]}' > "${state_file}"
  cat > "${packet}" <<'EOF'
[{"id":555,"user":"copilot-pull-request-reviewer[bot]","state":"COMMENTED",
  "commit_id":"abc","submitted_at":"2026-07-25T00:00:00Z",
  "comments":[{"id":1001,"path":"a.md","line":5,"body":"first"}]}]
EOF
  cat > "${verdicts}" <<'EOF'
[{"comment_id":1001,"review_id":555,"verdict":"refine","rationale":"valid",
  "evidence":["x"],"reply_draft":null,"fix_hint":"do the thing"}]
EOF
  stub_bin gh <<'EOF'
#!/usr/bin/env bash
case "$*" in
  *"/comments?per_page=100"*)
    case "$*" in *reviews/777*) printf '%s\n' 2002 ;; *) printf '%s\n' 1001 ;; esac ;;
  *reviews/777*"--jq .user.login"*) echo "github-advanced-security[bot]" ;;
  *"--jq .user.login"*) echo "copilot-pull-request-reviewer[bot]" ;;
  *"repos/o/r/pulls/7 --jq .base.ref"*) echo dev ;;
  *"contents/.imp.toml?ref=dev"*)
    if [ -n "${IMP_BASE:-}" ]; then echo .imp.toml; else echo "gh: Not Found (HTTP 404)" >&2; exit 1; fi ;;
  *) echo "unexpected gh call: $*" >&2; exit 9 ;;
esac
EOF
}

@test "SEED_ERROR: followup in a repo whose base carries .imp.toml; allowed without it" {
  jq '.[0].verdict = "followup" | .[0].reply_draft = "Tracked." | del(.[0].fix_hint)
      | .[0].issue_draft = {title: "Fix it", body: "Later."}' "${verdicts}" > "${verdicts}.f"
  IMP_BASE=1 run "${SCRIPT}" "${state_file}" 1 "${packet}" "${verdicts}.f"
  [ "${status}" -eq 2 ] || { echo "${output}"; false; }
  [[ "${output}" == *"followup is not allowed"*"adopts IMP"* ]]
  [ "$(jq '.ledger | length' "${state_file}")" -eq 0 ]

  run "${SCRIPT}" "${state_file}" 1 "${packet}" "${verdicts}.f"
  [ "${status}" -eq 0 ] || { echo "${output}"; false; }
  [ "$(jq -r '.ledger[0].verdict' "${state_file}")" = "followup" ]
}

@test "SEED_ERROR: an unreadable .imp.toml stops a followup round" {
  jq '.[0].verdict = "followup" | .[0].reply_draft = "Tracked." | del(.[0].fix_hint)
      | .[0].issue_draft = {title: "Fix it", body: "Later."}' "${verdicts}" > "${verdicts}.f"
  stub_bin gh <<'GHSTUB'
#!/usr/bin/env bash
case "$*" in
  *"/comments?per_page=100"*) printf '%s\n' 1001 ;;
  *"--jq .user.login"*) echo "copilot-pull-request-reviewer[bot]" ;;
  *"--jq .base.ref"*) echo dev ;;
  *"contents/.imp.toml"*) echo "gh: Server Error (HTTP 502)" >&2; exit 1 ;;
  *) echo "unexpected gh call: $*" >&2; exit 9 ;;
esac
GHSTUB
  run "${SCRIPT}" "${state_file}" 1 "${packet}" "${verdicts}.f"
  [ "${status}" -eq 2 ] || { echo "${output}"; false; }
  [[ "${output}" == *"could not read .imp.toml"* ]]
  [ "$(jq '.ledger | length' "${state_file}")" -eq 0 ]
}

@test "idempotent: re-seeding the same round adds nothing and clobbers no downstream field" {
  run "${SCRIPT}" "${state_file}" 1 "${packet}" "${verdicts}"
  [ "${status}" -eq 0 ]
  # A downstream agent fills in fields on the existing row.
  jq '.ledger = [.ledger[] | if (.comment_id|tostring)=="1001" then .commits = ["deadbeef"] | .reply_posted = true else . end]' \
    "${state_file}" > "${state_file}.t" && mv "${state_file}.t" "${state_file}"

  run "${SCRIPT}" "${state_file}" 1 "${packet}" "${verdicts}"
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"rows_added=0"* ]]
  [[ "${output}" == *"rows_total=1"* ]]
  [ "$(jq -r '.ledger[] | select((.comment_id|tostring)=="1001") | .commits[0]' "${state_file}")" = "deadbeef" ]
  [ "$(jq -r '.ledger[] | select((.comment_id|tostring)=="1001") | .reply_posted' "${state_file}")" = "true" ]
  [ "$(jq '.processed_reviews | length' "${state_file}")" -eq 1 ]
}

@test "a resumed re-entry unions new review ids into the existing entry instead of duplicating it" {
  run "${SCRIPT}" "${state_file}" 1 "${packet}" "${verdicts}"
  [ "${status}" -eq 0 ]

  # A second review landed in the same round (Copilot and GHAS both posting, or a guard-poll catch).
  jq '.[0].id = 777 | .[0].user = "github-advanced-security[bot]"
      | .[0].comments = [{"id": 2002, "path": "c.md", "line": 1, "body": "another"}]' \
    "${packet}" > "${packet}2.json"
  cat > "${verdicts}2.json" <<'EOF'
[{"comment_id": 2002, "review_id": 777, "verdict": "accept", "rationale": "ok", "fix_hint": "tweak"}]
EOF

  run "${SCRIPT}" "${state_file}" 1 "${packet}2.json" "${verdicts}2.json"
  [ "${status}" -eq 0 ]
  [ "$(jq '.processed_reviews | length' "${state_file}")" -eq 1 ]
  [ "$(jq -r '.processed_reviews[0].review_ids | sort | join(",")' "${state_file}")" = "555,777" ]
  # new_comment_count is recomputed from the round's full row set, not added to a stale number.
  [ "$(jq -r '.processed_reviews[0].new_comment_count' "${state_file}")" = "2" ]
}

@test "SEED_ERROR: a verdict naming a review that does not carry its comment" {
  # Two reviews in the packet; 1001 belongs to 555 but the verdict credits it to 777.
  cat > "${packet}" <<'EOF'
[
  {"id": 555, "user": "copilot-pull-request-reviewer[bot]", "state": "COMMENTED",
   "comments": [{"id": 1001, "path": "a.md", "line": 5, "body": "first"}]},
  {"id": 777, "user": "github-advanced-security[bot]", "state": "COMMENTED",
   "comments": [{"id": 2002, "path": "c.md", "line": 1, "body": "scan"}]}
]
EOF
  cat > "${verdicts}" <<'EOF'
[
  {"comment_id": 1001, "review_id": 777, "verdict": "refine", "fix_hint": "x"},
  {"comment_id": 2002, "review_id": 777, "verdict": "refine", "fix_hint": "y"}
]
EOF
  run "${SCRIPT}" "${state_file}" 1 "${packet}" "${verdicts}"
  [ "${status}" -eq 2 ]
  [[ "${output}" == *"1001: verdict says review_id 777, packet carries it under review 555"* ]]
  [ "$(jq '.ledger | length' "${state_file}")" -eq 0 ]
}

@test "SEED_ERROR: a GHAS comment relabelled with a Copilot review's id never reaches the source derivation" {
  # The consequence the check exists for: source is derived by looking review_id up in the packet's
  # login map, so this row would be seeded `source: "copilot"` -- and the unrecognized-login
  # check it would face is the Copilot review's, not its own.
  cat > "${packet}" <<'EOF'
[
  {"id": 555, "user": "copilot-pull-request-reviewer[bot]", "state": "COMMENTED",
   "comments": [{"id": 1001, "path": "a.md", "line": 5, "body": "first"}]},
  {"id": 777, "user": "github-advanced-security[bot]", "state": "COMMENTED",
   "comments": [{"id": 2002, "path": "c.md", "line": 1, "body": "scan"}]}
]
EOF
  cat > "${verdicts}" <<'EOF'
[
  {"comment_id": 1001, "review_id": 555, "verdict": "refine", "fix_hint": "x"},
  {"comment_id": 2002, "review_id": 555, "verdict": "refine", "fix_hint": "y"}
]
EOF
  run "${SCRIPT}" "${state_file}" 1 "${packet}" "${verdicts}"
  [ "${status}" -eq 2 ]
  [[ "${output}" == *"2002: verdict says review_id 555, packet carries it under review 777"* ]]
  [ "$(jq '.ledger | length' "${state_file}")" -eq 0 ]
}

@test "SEED_ERROR: a comment the packet carries under two reviews at once" {
  # The set check cannot see this: jq's `-` removes every occurrence, so the two sides still agree.
  cat > "${packet}" <<'EOF'
[
  {"id": 555, "user": "copilot-pull-request-reviewer[bot]", "state": "COMMENTED",
   "comments": [{"id": 1001, "path": "a.md", "line": 5, "body": "first"}]},
  {"id": 777, "user": "copilot-pull-request-reviewer[bot]", "state": "COMMENTED",
   "comments": [{"id": 1001, "path": "a.md", "line": 5, "body": "first, again"}]}
]
EOF
  cat > "${verdicts}" <<'EOF'
[{"comment_id": 1001, "review_id": 555, "verdict": "refine", "fix_hint": "x"}]
EOF
  run "${SCRIPT}" "${state_file}" 1 "${packet}" "${verdicts}"
  [ "${status}" -eq 2 ]
  [[ "${output}" == *"carries it under more than one review"* ]]
  [ "$(jq '.ledger | length' "${state_file}")" -eq 0 ]
}

@test "SEED_ERROR: source ci with the right comment_id form but the wrong verdict is rejected" {
  cat > "${packet}" <<'EOF'
[{"id": 555, "user": "copilot-pull-request-reviewer[bot]", "state": "COMMENTED",
  "comments": [{"id": "ci-check-42", "path": null, "line": null, "body": "lint failed"}]}]
EOF
  cat > "${verdicts}" <<'EOF'
[{"comment_id": "ci-check-42", "review_id": 555, "source": "ci", "verdict": "accept",
  "fix_hint": "fix the lint error"}]
EOF
  run "${SCRIPT}" "${state_file}" 1 "${packet}" "${verdicts}"
  [ "${status}" -eq 2 ]
  [[ "${output}" == *"source \"ci\" is only legal on a synthetic CI-fix element"* ]]
}

@test "SEED_ERROR: an empty packet cannot seed an invalid processed review entry" {
  printf '[]' > "${packet}"
  printf '[]' > "${verdicts}"
  before="${BATS_TEST_TMPDIR}/empty-packet.before"
  cp "${state_file}" "${before}"

  run "${SCRIPT}" "${state_file}" 1 "${packet}" "${verdicts}"
  [ "${status}" -eq 2 ]
  [ "${output}" = "SEED_ERROR=packet file must contain exactly one non-empty JSON array of reviews" ]
  [[ "${output}" != *"ROUND_SEEDED"* ]]
  cmp "${before}" "${state_file}"
}

@test "SEED_ERROR: concatenated packet documents are rejected before writing" {
  { printf '[]\n'; cat "${packet}"; } > "${packet}.multiple"
  before="${BATS_TEST_TMPDIR}/concatenated-packet.before"
  cp "${state_file}" "${before}"

  run "${SCRIPT}" "${state_file}" 1 "${packet}.multiple" "${verdicts}"
  [ "${status}" -eq 2 ]
  [ "${output}" = "SEED_ERROR=packet file must contain exactly one non-empty JSON array of reviews" ]
  [[ "${output}" != *"ROUND_SEEDED"* ]]
  cmp "${before}" "${state_file}"
}

@test "SEED_ERROR: concatenated verdict documents are rejected before writing" {
  { cat "${verdicts}"; printf '[]\n'; } > "${verdicts}.multiple"
  before="${BATS_TEST_TMPDIR}/concatenated-verdicts.before"
  cp "${state_file}" "${before}"

  run "${SCRIPT}" "${state_file}" 1 "${packet}" "${verdicts}.multiple"
  [ "${status}" -eq 2 ]
  [ "${output}" = "SEED_ERROR=verdicts file must contain exactly one JSON array" ]
  [[ "${output}" != *"ROUND_SEEDED"* ]]
  cmp "${before}" "${state_file}"
}

@test "SEED_ERROR: malformed inputs are rejected before anything is written" {
  echo '{"not":"an array"}' > "${verdicts}"
  run "${SCRIPT}" "${state_file}" 1 "${packet}" "${verdicts}"
  [ "${status}" -eq 2 ]
  [[ "${output}" == *"verdicts file must contain exactly one JSON array"* ]]

  run "${SCRIPT}" "${state_file}" notanumber "${packet}" "${verdicts}"
  [ "${status}" -eq 2 ]
  [[ "${output}" == *"round must be a positive integer"* ]]

  run "${SCRIPT}" "${BATS_TEST_TMPDIR}/nope.json" 1 "${packet}" "${verdicts}"
  [ "${status}" -eq 2 ]
  [[ "${output}" == *"state file not found"* ]]

  # The PACKET file's own shape check, asserted like its verdicts-file twin above.
  # Verdicts restored to valid first: the script checks the packet before the verdicts, so leaving
  # both malformed would let this assertion pass whichever guard actually fired.
  printf '[]' > "${verdicts}"
  echo '{"not":"an array"}' > "${packet}"
  run "${SCRIPT}" "${state_file}" 1 "${packet}" "${verdicts}"
  [ "${status}" -eq 2 ]
  [[ "${output}" == *"packet file must contain exactly one non-empty JSON array of reviews"* ]]
}

@test "SEED_ERROR: an object-valued processed_reviews is refused, not silently coerced to an array" {
  # The failure this rejects: an object-valued processed_reviews accepted with ROUND_SEEDED and
  # rewritten to an array with the object's own key ("saved") silently dropped.
  jq '.processed_reviews = {"saved": {"round": 1, "review_ids": [110, 105],
        "new_comment_count": 2, "contract_line_delta": null}}' "${state_file}" \
    > "${state_file}.t" && mv "${state_file}.t" "${state_file}"
  before=$(cat "${state_file}")
  run "${SCRIPT}" "${state_file}" 1 "${packet}" "${verdicts}"
  [ "${status}" -eq 2 ]
  [[ "${output}" == *"SEED_ERROR"* ]]
  [[ "${output}" != *"ROUND_SEEDED"* ]]
  [ "$(cat "${state_file}")" = "${before}" ]
}

@test "SEED_ERROR: round=0 is rejected -- rounds are 1-based everywhere in the loop" {
  run "${SCRIPT}" "${state_file}" 0 "${packet}" "${verdicts}"
  [ "${status}" -eq 2 ]
  [[ "${output}" == *"SEED_ERROR"* ]]
  [[ "${output}" == *"round must be a positive integer"* ]]
  [ "$(jq '.ledger | length' "${state_file}")" -eq 0 ]
}

@test "SEED_ERROR: a ci-check comment_id with a non-numeric or missing run id is rejected" {
  cat > "${packet}" <<'EOF'
[{"id": 555, "user": "copilot-pull-request-reviewer[bot]", "state": "COMMENTED",
  "comments": [{"id": "ci-check-lint", "path": null, "line": null, "body": "lint failed"}]}]
EOF
  cat > "${verdicts}" <<'EOF'
[{"comment_id": "ci-check-lint", "review_id": 555, "source": "ci", "verdict": "ci-fix",
  "fix_hint": "fix the lint error"}]
EOF
  run "${SCRIPT}" "${state_file}" 1 "${packet}" "${verdicts}"
  [ "${status}" -eq 2 ]
  [[ "${output}" == *"canonical comment_id contract"* ]]

  cat > "${packet}" <<'EOF'
[{"id": 555, "user": "copilot-pull-request-reviewer[bot]", "state": "COMMENTED",
  "comments": [{"id": "ci-check-", "path": null, "line": null, "body": "lint failed"}]}]
EOF
  cat > "${verdicts}" <<'EOF'
[{"comment_id": "ci-check-", "review_id": 555, "source": "ci", "verdict": "ci-fix",
  "fix_hint": "fix the lint error"}]
EOF
  run "${SCRIPT}" "${state_file}" 1 "${packet}" "${verdicts}"
  [ "${status}" -eq 2 ]
  [[ "${output}" == *"canonical comment_id contract"* ]]
}

@test "a ci-check comment_id with a genuine numeric run id still seeds successfully" {
  # Guard against an over-tightened regex breaking the legitimate path.
  run "${SCRIPT}" "${state_file}" 1 "${packet}" "${verdicts}"
  [ "${status}" -eq 0 ]

  cat > "${packet}" <<'EOF'
[{"id": 555, "user": "copilot-pull-request-reviewer[bot]", "state": "COMMENTED",
  "comments": [{"id": "ci-check-123456", "path": null, "line": null, "body": "lint failed"}]}]
EOF
  cat > "${verdicts}" <<'EOF'
[{"comment_id": "ci-check-123456", "review_id": 555, "source": "ci", "verdict": "ci-fix",
  "fix_hint": "fix the lint error"}]
EOF
  run "${SCRIPT}" "${state_file}" 1 "${packet}" "${verdicts}"
  [ "${status}" -eq 0 ]
  [ "$(jq -r '.ledger[] | select((.comment_id|tostring)=="ci-check-123456") | .source' "${state_file}")" = "ci" ]
}

@test "a CI-fix sub-round can reuse its review carrier" {
  run "${SCRIPT}" "${state_file}" 1 "${packet}" "${verdicts}"
  [ "${status}" -eq 0 ]

  cat > "${packet}" <<'EOF'
[{"id": 555, "user": "copilot-pull-request-reviewer[bot]", "state": "COMMENTED",
  "comments": [{"id": "ci-check-42", "path": null, "line": null, "body": "lint failed"}]}]
EOF
  cat > "${verdicts}" <<'EOF'
[{"comment_id": "ci-check-42", "review_id": 555, "source": "ci", "verdict": "ci-fix",
  "fix_hint": "fix the lint error"}]
EOF
  run "${SCRIPT}" "${state_file}" 1 "${packet}" "${verdicts}"
  [ "${status}" -eq 0 ] || { echo "${output}"; false; }
  [ "$(jq -r '.ledger[] | select((.comment_id|tostring)=="ci-check-42") | .source' "${state_file}")" = "ci" ]
}

@test "SEED_ERROR: an empty state file is refused, not silently rebuilt" {
  # jq exits 0 with no output on empty input, so `jq empty` -- the guard that blesses a
  # truncated temp file -- would bless this too. `-s` (length == 1) is what rejects it.
  : > "${state_file}"
  before="${BATS_TEST_TMPDIR}/before.json"
  cp "${state_file}" "${before}"
  run "${SCRIPT}" "${state_file}" 1 "${packet}" "${verdicts}"
  [ "${status}" -eq 2 ]
  [[ "${output}" == SEED_ERROR=* ]]
  [[ "${output}" == *"single JSON object"* ]]
  cmp "${before}" "${state_file}"
  [ ! -s "${state_file}" ]
}

@test "SEED_ERROR: a JSON null root is refused, not rebuilt into a whole fresh state object" {
  printf 'null' > "${state_file}"
  before="${BATS_TEST_TMPDIR}/before.json"
  cp "${state_file}" "${before}"
  run "${SCRIPT}" "${state_file}" 1 "${packet}" "${verdicts}"
  [ "${status}" -eq 2 ]
  [[ "${output}" == SEED_ERROR=* ]]
  [[ "${output}" == *"single JSON object"* ]]
  cmp "${before}" "${state_file}"
}

@test "SEED_ERROR: a non-object root is refused for every scalar and array shape" {
  for root in '[1,2]' '"s"' '42' 'true'; do
    printf '%s' "${root}" > "${state_file}"
    before="${BATS_TEST_TMPDIR}/before.json"
    cp "${state_file}" "${before}"
    run "${SCRIPT}" "${state_file}" 1 "${packet}" "${verdicts}"
    [ "${status}" -eq 2 ]
    [[ "${output}" == SEED_ERROR=* ]]
    cmp "${before}" "${state_file}"
  done
}

@test "SEED_ERROR: truncated JSON is refused" {
  printf '{"phase": ' > "${state_file}"
  before="${BATS_TEST_TMPDIR}/before.json"
  cp "${state_file}" "${before}"
  run "${SCRIPT}" "${state_file}" 1 "${packet}" "${verdicts}"
  [ "${status}" -eq 2 ]
  [[ "${output}" == SEED_ERROR=* ]]
  cmp "${before}" "${state_file}"
}

@test "SEED_ERROR: two concatenated state documents are refused, not both seeded" {
  # The reason the guard cannot lean on Validation 4's owner/repo/pr read: that read succeeds on
  # the LAST document, so without the shape guard the seed runs, BOTH documents get the round's
  # rows, and the script dies at the `rows_added` arithmetic with a raw bash "unbound variable"
  # error -- emitting no SEED_ERROR= token at all, which is the only thing callers route on. A bare
  # `jq -e` accepts this shape; `-s` (length == 1) is what does not.
  {
    echo '{"schema":4,"owner":"o","repo":"r","pr":7,"round":1,"baseline":100,"ledger":[],"processed_reviews":[]}'
    echo '{"schema":4,"owner":"o","repo":"r","pr":7,"round":1,"baseline":100,"ledger":[],"processed_reviews":[]}'
  } > "${state_file}"
  before="${BATS_TEST_TMPDIR}/before.json"
  cp "${state_file}" "${before}"
  run "${SCRIPT}" "${state_file}" 1 "${packet}" "${verdicts}"
  [ "${status}" -eq 2 ]
  [[ "${output}" == SEED_ERROR=* ]]
  [[ "${output}" == *"single JSON object"* ]]
  cmp "${before}" "${state_file}"
  # And specifically no bash diagnostic and no seeded rows in either document.
  [[ "${output}" != *"unbound variable"* ]]
  [ "$(jq -s '[.[].ledger[]] | length' "${state_file}")" -eq 0 ]
}

@test "SEED_ERROR: a ledger that is present but not an array is refused without leaking jq stderr" {
  # `ledger` is `optional` on the input, which relaxes PRESENCE only. Past the guard, this shape
  # reaches the write, where `.ledger = ((.ledger // []) + $new_rows)` raises "string and array
  # cannot be added". The guard refuses it first, so the operator sees one accurate message and no
  # jq internals.
  for led in '"PRECIOUS-DATA"' '7' '{"9":{"comment_id":9}}'; do
    jq -n --argjson l "${led}" \
      '{schema:4,owner:"o",repo:"r",pr:7,round:1,baseline:100,ledger:$l,processed_reviews:[]}' \
      > "${state_file}"
    before="${BATS_TEST_TMPDIR}/before.json"
    cp "${state_file}" "${before}"
    run "${SCRIPT}" "${state_file}" 1 "${packet}" "${verdicts}"
    [ "${status}" -eq 2 ]
    [[ "${output}" == SEED_ERROR=* ]]
    [[ "${output}" == *"absent or array-valued ledger"* ]]
    [[ "${output}" != *"cannot be added"* ]]
    cmp "${before}" "${state_file}"
  done
}

@test "an absent ledger is still seeded -- optional means this script may create it" {
  # The half of the guard that must NOT tighten: seeding a first round is exactly the path that
  # creates the ledger, so refusing a state file without one would refuse the script's own purpose.
  jq 'del(.ledger)' "${state_file}" > "${state_file}.tmp" && mv "${state_file}.tmp" "${state_file}"
  run "${SCRIPT}" "${state_file}" 1 "${packet}" "${verdicts}"
  [ "${status}" -eq 0 ] || { echo "${output}"; false; }
  [[ "${output}" == *"rows_added=1"* ]]
  [ "$(jq -r '.ledger | type' "${state_file}")" = "array" ]
}

@test "SEED_ERROR: an errored/empty producer cannot install -- the install-time guard" {
  # Driven deterministically: stub jq so the SPECIFIC seeding write --
  # identified by its distinctive `.ledger = ((.ledger // [])` filter text, absent from every
  # earlier read-only guard and count call -- exits 0 having produced nothing. That is what a jq
  # type error looks like from the caller's side, and the `if !` around the write cannot see it.
  real_jq="$(command -v jq)"
  stub_bin jq <<EOF
#!/usr/bin/env bash
real_jq="${real_jq}"
for a in "\$@"; do
  case "\$a" in
    *'.ledger = ((.ledger // [])'*) exit 0 ;;
  esac
done
exec "\${real_jq}" "\$@"
EOF
  before="${BATS_TEST_TMPDIR}/before.json"
  cp "${state_file}" "${before}"
  run "${SCRIPT}" "${state_file}" 1 "${packet}" "${verdicts}"
  [ "${status}" -eq 2 ]
  [[ "${output}" == SEED_ERROR=* ]]
  [[ "${output}" == *"invalid or empty state file"* ]]
  cmp "${before}" "${state_file}"
}

# --- reply_draft's type, on every arm ------------------------------------------------

@test "SEED_ERROR: an object reply_draft is rejected on an arm that never required the field" {
  # Only followup / push-back / external-fix demand a reply_draft at all, so the type check must
  # also cover accept / refine / ci-fix / defer. An object stored as `.ledger[0].reply_draft` is
  # what reply-resolve.sh stringifies with `jq -r` into a public reply body.
  jq '.[0].reply_draft = {"a": 1}' "${verdicts}" > "${verdicts}.t" && mv "${verdicts}.t" "${verdicts}"

  before="${BATS_TEST_TMPDIR}/before.json"
  cp "${state_file}" "${before}"

  run "${SCRIPT}" "${state_file}" 1 "${packet}" "${verdicts}"
  [ "${status}" -eq 2 ]
  [[ "${output}" == SEED_ERROR=* ]]
  [[ "${output}" == *"1001: reply_draft must be absent, null, or a string"* ]]
  cmp "${before}" "${state_file}"
}

@test "SEED_ERROR: every non-string reply_draft container is rejected, on defer too" {
  # `defer` checked nothing at all before this clause, and an array is the other container `jq -r`
  # stringifies (to the two-character text `[]`).
  for v in '{"a":1}' '[]' '7' 'true'; do
    cp "${state_file}" "${BATS_TEST_TMPDIR}/before.json"
    jq --argjson d "${v}" '.[0].verdict = "defer" | .[0].reply_draft = $d | del(.[0].fix_hint)' \
      "${verdicts}" > "${verdicts}.t" && mv "${verdicts}.t" "${verdicts}"

    run "${SCRIPT}" "${state_file}" 1 "${packet}" "${verdicts}"
    [ "${status}" -eq 2 ]
    [[ "${output}" == *"1001: reply_draft must be absent, null, or a string"* ]]
    cmp "${BATS_TEST_TMPDIR}/before.json" "${state_file}"

    jq '.[0].verdict = "refine" | .[0].fix_hint = "do the thing" | .[0].reply_draft = null' \
      "${verdicts}" > "${verdicts}.t" && mv "${verdicts}.t" "${verdicts}"
  done
}

@test "an absent, null or empty-string reply_draft stays legal on an arm that does not require one" {
  # The non-regression half: the type clause must not
  # tighten into a non-empty-string demand, which would reject the contract-legal shapes an
  # accept/refine row is allowed to carry (the clerk falls back to "addressed in <sha>").
  for d in 'null' '""'; do
    cp "${state_file}" "${BATS_TEST_TMPDIR}/fresh.json"
    jq --argjson d "${d}" '.[0].reply_draft = $d' "${verdicts}" > "${verdicts}.t" && mv "${verdicts}.t" "${verdicts}"
    run "${SCRIPT}" "${BATS_TEST_TMPDIR}/fresh.json" 1 "${packet}" "${verdicts}"
    [ "${status}" -eq 0 ]
    [[ "${output}" == *"rows_added=1"* ]]
  done

  cp "${state_file}" "${BATS_TEST_TMPDIR}/fresh2.json"
  jq 'del(.[0].reply_draft)' "${verdicts}" > "${verdicts}.t" && mv "${verdicts}.t" "${verdicts}"
  run "${SCRIPT}" "${BATS_TEST_TMPDIR}/fresh2.json" 1 "${packet}" "${verdicts}"
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"rows_added=1"* ]]
}

@test "SEED_ERROR: two review elements with the same id are refused before ownership is derived" {
  # Validation 2b's own bypass. Unguarded, `unique` collapses the two elements into one owner, so
  # a comment under either passes the ownership check -- while the `$users` map built by
  # `from_entries` keeps the LAST element's login, which would seed the GHAS comment as
  # `source: "copilot"`.
  cat > "${packet}" <<'EOF'
[
  {"id": 555, "user": "github-advanced-security[bot]", "state": "COMMENTED",
   "comments": [{"id": 2002, "path": "c.md", "line": 1, "body": "scan"}]},
  {"id": 555, "user": "copilot-pull-request-reviewer[bot]", "state": "COMMENTED",
   "comments": [{"id": 1001, "path": "a.md", "line": 5, "body": "first"}]}
]
EOF
  cat > "${verdicts}" <<'EOF'
[
  {"comment_id": 1001, "review_id": 555, "verdict": "refine", "fix_hint": "x"},
  {"comment_id": 2002, "review_id": 555, "verdict": "refine", "fix_hint": "y"}
]
EOF
  run "${SCRIPT}" "${state_file}" 1 "${packet}" "${verdicts}"
  [ "${status}" -eq 2 ]
  [[ "${output}" == *"more than one review element with the same id (555)"* ]]
  [ "$(jq '.ledger | length' "${state_file}")" -eq 0 ]
}

@test "SEED_ERROR: a comment moved under another review is refused, however consistent the packet is" {
  # 2b checks the packet against itself, so a packet that MOVES a real comment passes it by
  # construction: take the GHAS review's comment, nest it under the Copilot review element, point
  # the verdict at that review, and the comment seeds as `source: "copilot"`. Reading the review's
  # author from the API does not catch it either -- that read is per review, and the lie is about
  # which review the comment belongs to. GitHub's own `pull_request_review_id` is the authority.
  cat > "${packet}" <<'EOF'
[{"id": 555, "user": "copilot-pull-request-reviewer[bot]", "state": "COMMENTED",
  "comments": [{"id": 2002, "path": "c.md", "line": 1, "body": "a scan finding, moved"}]}]
EOF
  cat > "${verdicts}" <<'EOF'
[{"comment_id": 2002, "review_id": 555, "verdict": "refine", "fix_hint": "x"}]
EOF
  # The API says 2002 belongs to the GHAS review it was taken from.
  stub_bin gh <<'GHSTUB'
#!/usr/bin/env bash
case "$*" in
  *"/comments?per_page=100"*) ;;   # review 555 owns no comments -- 2002 belongs to the GHAS review
  *"--jq .user.login"*) echo "copilot-pull-request-reviewer[bot]" ;;
  *"--jq .body"*) echo "Looks good, no notes." ;;
  *) echo "unexpected gh call: $*" >&2; exit 9 ;;
esac
GHSTUB

  run "${SCRIPT}" "${state_file}" 1 "${packet}" "${verdicts}"
  [ "${status}" -eq 2 ] || { echo "${output}"; false; }
  [[ "${output}" == *"under a review they do not belong to"* ]]
  # The packet carries only review 555, whose own comment list does not contain 2002 -- so the id
  # belongs to no review this packet carries.
  [[ "${output}" == *"belongs to no review this packet carries"* ]]
  [ "$(jq '.ledger | length' "${state_file}")" -eq 0 ]

  # And with BOTH reviews in the packet, the same move is named against the review that really
  # owns it -- the other half of the comparison.
  cat > "${packet}" <<'EOF'
[{"id": 555, "user": "copilot-pull-request-reviewer[bot]", "state": "COMMENTED",
  "comments": [{"id": 2002, "path": "c.md", "line": 1, "body": "a scan finding, moved"}]},
 {"id": 900, "user": "github-advanced-security[bot]", "state": "COMMENTED",
  "comments": [{"id": 2001, "path": "c.md", "line": 3, "body": "the one that stayed"}]}]
EOF
  cat > "${verdicts}" <<'EOF'
[{"comment_id": 2002, "review_id": 555, "verdict": "refine", "fix_hint": "x"},
 {"comment_id": 2001, "review_id": 900, "verdict": "refine", "fix_hint": "y"}]
EOF
  stub_bin gh <<'GHSTUB'
#!/usr/bin/env bash
case "$*" in
  *"reviews/900/comments"*) printf '%s\n' 2001 2002 ;;
  *"/comments?per_page=100"*) ;;
  *"--jq .user.login"*) case "$*" in *reviews/900*) echo "github-advanced-security[bot]" ;; *) echo "copilot-pull-request-reviewer[bot]" ;; esac ;;
  *"--jq .body"*) echo "Looks good, no notes." ;;
  *) echo "unexpected gh call: $*" >&2; exit 9 ;;
esac
GHSTUB

  run "${SCRIPT}" "${state_file}" 1 "${packet}" "${verdicts}"
  [ "${status}" -eq 2 ] || { echo "${output}"; false; }
  [[ "${output}" == *"GitHub says review 900"* ]]
  [ "$(jq '.ledger | length' "${state_file}")" -eq 0 ]
}

@test "SEED_ERROR: a ci-check-shaped id that declares no source is checked like any other comment" {
  # The exemption is the DECLARATION, not the spelling. Validation 3 constrains ids that declare
  # `source: "ci"`; an id merely spelled `ci-check-<n>` declares nothing, so exempting on the prefix
  # let it skip the ownership read AND Validation 3, and -- alongside an ordinary comment, so the
  # ci-only carve-out does not apply either -- seed as a reviewer row with no GitHub thread behind
  # it.
  cat > "${packet}" <<'EOF'
[{"id": 555, "user": "copilot-pull-request-reviewer[bot]", "state": "COMMENTED",
  "comments": [{"id": 1001, "path": "a.md", "line": 5, "body": "first"},
               {"id": "ci-check-42", "path": null, "line": null, "body": "invented"}]}]
EOF
  cat > "${verdicts}" <<'EOF'
[{"comment_id": 1001, "review_id": 555, "verdict": "refine", "fix_hint": "x"},
 {"comment_id": "ci-check-42", "review_id": 555, "verdict": "refine", "fix_hint": "y"}]
EOF
  stub_bin gh <<'GHSTUB'
#!/usr/bin/env bash
case "$*" in
  *"reviews/555/comments"*) echo 1001 ;;
  *"/comments?per_page=100"*) ;;
  *"--jq .user.login"*) echo "copilot-pull-request-reviewer[bot]" ;;
  *"--jq .body"*) echo "Looks good, no notes." ;;
  *) echo "unexpected gh call: $*" >&2; exit 9 ;;
esac
GHSTUB

  run "${SCRIPT}" "${state_file}" 1 "${packet}" "${verdicts}"
  [ "${status}" -eq 2 ] || { echo "${output}"; false; }
  [[ "${output}" == *"belongs to no review this packet carries"* ]]
  [[ "${output}" == *"ci-check-42"* ]]
  [ "$(jq '.ledger | length' "${state_file}")" -eq 0 ]
}

@test "a declared CI-fix element is still exempt from the ownership read" {
  # Polarity check: the exemption has to keep working for the shape it exists for, or a legitimate
  # CI sub-round fails on an id that names no GitHub comment by design.
  run "${SCRIPT}" "${state_file}" 1 "${packet}" "${verdicts}"
  [ "${status}" -eq 0 ]

  cat > "${packet}" <<'EOF'
[{"id": 555, "user": "copilot-pull-request-reviewer[bot]", "state": "COMMENTED",
  "comments": [{"id": "ci-check-42", "path": null, "line": null, "body": "lint failed"}]}]
EOF
  cat > "${verdicts}" <<'EOF'
[{"comment_id": "ci-check-42", "review_id": 555, "source": "ci", "verdict": "ci-fix",
  "fix_hint": "fix the lint error"}]
EOF
  run "${SCRIPT}" "${state_file}" 1 "${packet}" "${verdicts}"
  [ "${status}" -eq 0 ] || { echo "${output}"; false; }
  [ "$(jq -r '.ledger[] | select((.comment_id|tostring)=="ci-check-42") | .source' "${state_file}")" = "ci" ]
}

@test "a ci-check carrier legitimately carries none of its review's comments" {
  # The one exemption, and it is not an omission: a CI sub-round hangs a synthetic element off a
  # real review. Its licence is the completed verification the carve-out requires, which the first
  # seed below records.
  run "${SCRIPT}" "${state_file}" 1 "${packet}" "${verdicts}"
  [ "${status}" -eq 0 ] || { echo "${output}"; false; }

  cat > "${packet}" <<'EOF'
[{"id": 555, "user": "copilot-pull-request-reviewer[bot]", "state": "COMMENTED",
  "comments": [{"id": "ci-check-42", "path": null, "line": null, "body": "lint failed"}]}]
EOF
  cat > "${verdicts}" <<'EOF'
[{"comment_id": "ci-check-42", "review_id": 555, "source": "ci", "verdict": "ci-fix",
  "fix_hint": "fix the lint error"}]
EOF
  stub_bin gh <<'GHSTUB'
#!/usr/bin/env bash
case "$*" in
  *"reviews/555/comments"*) printf '%s\n' 1001 ;;
  *"/comments?per_page=100"*) ;;
  *"--jq .user.login"*) echo "copilot-pull-request-reviewer[bot]" ;;
  *"--jq .body"*) echo "Looks good, no notes." ;;
  *) echo "unexpected gh call: $*" >&2; exit 9 ;;
esac
GHSTUB

  run "${SCRIPT}" "${state_file}" 1 "${packet}" "${verdicts}"
  [ "${status}" -eq 0 ] || { echo "${output}"; false; }
  [ "$(jq -r '.ledger[] | select((.comment_id|tostring)=="ci-check-42") | .source' "${state_file}")" = "ci" ]
}

@test "SEED_ERROR: a comment id no review in the packet carries is refused" {
  # The other half of the same read: an id the packet invented has no owner to compare against, and
  # inventing one is how a row with no thread behind it would reach reply and resolve.
  cat > "${packet}" <<'EOF'
[{"id": 555, "user": "copilot-pull-request-reviewer[bot]", "state": "COMMENTED",
  "comments": [{"id": 4242, "path": "a.md", "line": 5, "body": "made up"}]}]
EOF
  cat > "${verdicts}" <<'EOF'
[{"comment_id": 4242, "review_id": 555, "verdict": "refine", "fix_hint": "x"}]
EOF
  stub_bin gh <<'GHSTUB'
#!/usr/bin/env bash
case "$*" in
  *"reviews/555/comments"*) echo 1001 ;;
  *"/comments?per_page=100"*) ;;
  *"--jq .user.login"*) echo "copilot-pull-request-reviewer[bot]" ;;
  *"--jq .body"*) echo "Looks good, no notes." ;;
  *) echo "unexpected gh call: $*" >&2; exit 9 ;;
esac
GHSTUB

  run "${SCRIPT}" "${state_file}" 1 "${packet}" "${verdicts}"
  [ "${status}" -eq 2 ] || { echo "${output}"; false; }
  [[ "${output}" == *"belongs to no review this packet carries"* ]]
  [ "$(jq '.ledger | length' "${state_file}")" -eq 0 ]
}

@test "a decimal-string review id is legal, and a leading-zero one is not" {
  # The ownership comparison is stringified on purpose -- packet builders supply a number or its
  # decimal text -- so a type check accepting only numbers rejected a legal packet. `"0555"` stays
  # refused: it stringifies to a value the other side of that comparison never matches.
  cat > "${packet}" <<'EOF'
[{"id": "556", "user": "copilot-pull-request-reviewer[bot]", "state": "COMMENTED",
  "comments": [{"id": 1001, "path": "a.md", "line": 5, "body": "first"}]}]
EOF
  cat > "${verdicts}" <<'EOF'
[{"comment_id": 1001, "review_id": "556", "verdict": "refine", "fix_hint": "x"}]
EOF
  run "${SCRIPT}" "${state_file}" 1 "${packet}" "${verdicts}"
  [ "${status}" -eq 0 ] || { echo "${output}"; false; }
  [ "$(jq -r '.ledger[0].source' "${state_file}")" = "copilot" ]
  # ...and what is WRITTEN is a number, whichever form arrived: close-round-metrics.sh refuses a
  # non-numeric review id, so a seeded string would block the round from closing one step later.
  [ "$(jq -r '.ledger[0].review_id | type' "${state_file}")" = "number" ]
  [ "$(jq -r '[.processed_reviews[0].review_ids[] | type] | unique | join(",")' "${state_file}")" = "number" ]

  jq '[ .[] | .id = "0555" ]' "${packet}" > "${packet}.t" && mv "${packet}.t" "${packet}"
  jq '[ .[] | .review_id = "0555" ]' "${verdicts}" > "${verdicts}.t" && mv "${verdicts}.t" "${verdicts}"
  run "${SCRIPT}" "${state_file}" 1 "${packet}" "${verdicts}"
  [ "${status}" -eq 2 ] || { echo "${output}"; false; }
  [[ "${output}" == *"positive integer"* ]]
}

@test "SEED_ERROR: a null review id is refused, not stringified into a match" {
  # Compared as strings, `(.review_id // null) | tostring` against the owner map's
  # `(.id | tostring)`, a packet element with `id: null` and a verdict with no `review_id` both
  # become "null" and match each other. The row would carry `review_id: null` and
  # `processed_reviews.review_ids` gain a `null` -- which close-round-metrics.sh refuses as a
  # non-numeric review id and sweep-threads.sh degrades to SWEEP_INCOMPLETE over, one step removed
  # from the packet that caused it.
  cat > "${packet}" <<'EOF'
[{"id": null, "user": "copilot-pull-request-reviewer[bot]", "state": "COMMENTED",
  "comments": [{"id": 1001, "path": "a.md", "line": 5, "body": "first"}]}]
EOF
  cat > "${verdicts}" <<'EOF'
[{"comment_id": 1001, "verdict": "refine", "fix_hint": "x"}]
EOF
  run "${SCRIPT}" "${state_file}" 1 "${packet}" "${verdicts}"
  [ "${status}" -eq 2 ] || { echo "${output}"; false; }
  [[ "${output}" == *"positive integer"* ]]
  [ "$(jq '.ledger | length' "${state_file}")" -eq 0 ]

  # And the verdict half of the same coercion: a real packet review, a verdict naming none.
  cat > "${packet}" <<'EOF'
[{"id": 555, "user": "copilot-pull-request-reviewer[bot]", "state": "COMMENTED",
  "comments": [{"id": 1001, "path": "a.md", "line": 5, "body": "first"}]}]
EOF
  run "${SCRIPT}" "${state_file}" 1 "${packet}" "${verdicts}"
  [ "${status}" -eq 2 ] || { echo "${output}"; false; }
  [[ "${output}" == *"positive integer"* ]]
  [ "$(jq '.ledger | length' "${state_file}")" -eq 0 ]
}

@test "SEED_ERROR: issue_reuse_url must be an exact canonical URL in the state repository" {
  urls=(
    https://github.com/o/r/issues/42
    https://github.com/O/r/issues/42
    https://github.com/o/other/issues/42
    https://github.com/o/r/issues/042
    'https://github.com/o/r/issues/42?x=1'
  )
  for url in "${urls[@]}"; do
    jq --arg u "${url}" '.[0] |= (.verdict="followup"|.reply_draft="track"|.issue_reuse_url=$u|del(.fix_hint))' \
      "${verdicts}" > "${verdicts}.t" && mv "${verdicts}.t" "${verdicts}"
    run "${SCRIPT}" "${state_file}" 1 "${packet}" "${verdicts}"
    if [ "${url}" = https://github.com/o/r/issues/42 ]; then
      [ "${status}" -eq 0 ] || { echo "${output}"; false; }
    else
      [ "${status}" -eq 2 ] || { echo "${url}: ${output}"; false; }
      [[ "${output}" == *"canonical same-repository issue URL"* ]]
      [ "$(jq '.ledger|length' "${state_file}")" -eq 0 ]
    fi
    setup
  done
}

@test "SEED_ERROR: malformed owner and repo identifiers fail before network or write" {
  fields=(owner owner owner owner repo repo repo repo)
  values=('%evil' 'bad\name' '.' 'o/evil' '%evil' 'bad\name' '..' 'r/evil')
  for ((i=0; i<${#fields[@]}; i++)); do
    jq --arg field "${fields[i]}" --arg value "${values[i]}" '.[$field]=$value' \
      "${state_file}" > "${state_file}.t" && mv "${state_file}.t" "${state_file}"
    before="${BATS_TEST_TMPDIR}/segment-before.json"
    cp "${state_file}" "${before}"
    : > "${BATS_TEST_TMPDIR}/network.log"
    stub_bin gh <<EOF
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "${BATS_TEST_TMPDIR}/network.log"
exit 9
EOF
    run "${SCRIPT}" "${state_file}" 1 "${packet}" "${verdicts}"
    [ "${status}" -eq 2 ] || { printf '%s=%q: %s\n' "${fields[i]}" "${values[i]}" "${output}"; false; }
    [[ "${output}" == *"owner/repo must be canonical GitHub path segments"* ]]
    [ ! -s "${BATS_TEST_TMPDIR}/network.log" ]
    cmp "${before}" "${state_file}"
    setup
  done
}

@test "review body findings are ignored while published inline comments are seeded" {
  jq '.[0].comments = [.[0].comments[] | select((.id | type) == "number")]' \
    "${packet}" > "${packet}.t" && mv "${packet}.t" "${packet}"
  jq '[.[] | select((.comment_id | type) == "number")]' \
    "${verdicts}" > "${verdicts}.t" && mv "${verdicts}.t" "${verdicts}"
  api_log="${BATS_TEST_TMPDIR}/seed-api.log"
  : > "${api_log}"
  stub_bin gh <<EOF
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "${api_log}"
case "\$*" in
  *"/comments?per_page=100"*) printf '%s\n' 1001 ;;
  *"--jq .user.login"*) printf '%s\n' 'copilot-pull-request-reviewer[bot]' ;;
  *"--jq .body"*) echo 'review body must not be fetched' >&2; exit 9 ;;
  *) echo "unexpected gh call: \$*" >&2; exit 9 ;;
esac
EOF

  run "${SCRIPT}" "${state_file}" 1 "${packet}" "${verdicts}"
  [ "${status}" -eq 0 ] || { echo "${output}"; false; }
  [ "$(jq '.ledger | length' "${state_file}")" -eq 1 ]
  [ "$(jq -r '.ledger[0].source' "${state_file}")" = "copilot" ]
  refute grep -q -- '--jq .body' "${api_log}"
}

@test "a review an earlier round seeded can seed the next round with no comments" {
  # Step 6's previously_missed route seeds the same review into round N+1 with an empty verdict
  # array. Its inline comments already have round-N rows, so leaving them out is not an omission.
  run "${SCRIPT}" "${state_file}" 1 "${packet}" "${verdicts}"
  [ "${status}" -eq 0 ] || { echo "${output}"; false; }
  jq '.[0].comments = []' "${packet}" > "${packet}.empty"
  echo '[]' > "${verdicts}.empty"
  run "${SCRIPT}" "${state_file}" 2 "${packet}.empty" "${verdicts}.empty"
  [ "${status}" -eq 0 ] || { echo "${output}"; false; }
  [[ "${output}" == "ROUND_SEEDED round=2 rows_added=0 rows_total=0 reviews=1 new_comment_count=0" ]]
  [ "$(jq -r '.processed_reviews[] | select(.round == 2) | .review_ids | join(",")' "${state_file}")" = "555" ]
  [ "$(jq '.ledger | length' "${state_file}")" -eq 1 ]
}

@test "SEED_ERROR: a review no earlier round seeded still cannot drop its comments" {
  jq '.[0].comments = []' "${packet}" > "${packet}.empty"
  echo '[]' > "${verdicts}.empty"
  run "${SCRIPT}" "${state_file}" 2 "${packet}.empty" "${verdicts}.empty"
  [ "${status}" -eq 2 ] || { echo "${output}"; false; }
  [[ "${output}" == *"review 555 is missing comment(s) GitHub carries under it: 1001"* ]]
  [ "$(jq '.ledger | length' "${state_file}")" -eq 0 ]
}

@test "Step 6's packet jq turns --findings output into a seed packet, alternate login included" {
  # The jq is read from SKILL.md's previously_missed route, so the doc and this test cannot drift.
  filter=$(rg -o "jq '(\[\.\[\] \| \{id: \.review_id, user, commit_id, comments: \[\]\}\])'" -r '$1' \
    "${BATS_TEST_DIRNAME}/../../SKILL.md")
  [ -n "${filter}" ] || { echo "SKILL.md no longer carries the previously_missed packet jq"; false; }
  run "${SCRIPT}" "${state_file}" 1 "${packet}" "${verdicts}"
  [ "${status}" -eq 0 ] || { echo "${output}"; false; }
  stub_bin gh <<'GHSTUB'
#!/usr/bin/env bash
case "$*" in
  *"/comments?per_page=100"*) printf '%s\n' 1001 ;;
  *"--jq .user.login"*) echo "Copilot" ;;
  *) echo "unexpected gh call: $*" >&2; exit 9 ;;
esac
GHSTUB
  echo '[{"id":"missed-555","review_id":555,"user":"Copilot","commit_id":"abc","body":"x"}]' \
    | jq "${filter}" > "${packet}.overview"
  echo '[]' > "${verdicts}.empty"
  run "${SCRIPT}" "${state_file}" 2 "${packet}.overview" "${verdicts}.empty"
  [ "${status}" -eq 0 ] || { echo "${output}"; false; }
  [[ "${output}" == "ROUND_SEEDED round=2 rows_added=0 rows_total=0 reviews=1 new_comment_count=0" ]]
}

@test "SEED_ERROR: a reply_draft or issue_draft with CJK text is refused, in a code span or not" {
  for draft in '這是錯的。' 'The reviewer wrote `這是錯的`.' 'The reviewer wrote \`這是錯的\`.' \
               $'\xe3\x84\x93\xe3\x84\x9c \xe3\x84\x95 \xe3\x84\x98\xe3\x84\xa8\xe3\x84\x9b'; do
    jq --arg d "${draft}" '.[0].verdict = "push-back" | .[0].reply_draft = $d | del(.[0].fix_hint)' \
      "${verdicts}" > "${verdicts}.cjk"
    run "${SCRIPT}" "${state_file}" 1 "${packet}" "${verdicts}.cjk"
    [ "${status}" -eq 2 ] || { echo "draft=${draft}: ${output}"; false; }
    [[ "${output}" == *"must have no CJK characters"* ]]
    [ "$(jq '.ledger | length' "${state_file}")" -eq 0 ]
  done

  jq '.[0].verdict = "followup" | .[0].reply_draft = "Tracked." | del(.[0].fix_hint)
      | .[0].issue_draft = {title: "Fix it", body: "請修正。"}' "${verdicts}" > "${verdicts}.cjk"
  run "${SCRIPT}" "${state_file}" 1 "${packet}" "${verdicts}.cjk"
  [ "${status}" -eq 2 ] || { echo "${output}"; false; }
  [[ "${output}" == *"must have no CJK characters"* ]]

  jq '.[0].verdict = "push-back" | .[0].reply_draft = "Fixed in `seed-round.sh`." | del(.[0].fix_hint)' \
    "${verdicts}" > "${verdicts}.en"
  run "${SCRIPT}" "${state_file}" 1 "${packet}" "${verdicts}.en"
  [ "${status}" -eq 0 ] || { echo "${output}"; false; }
}
