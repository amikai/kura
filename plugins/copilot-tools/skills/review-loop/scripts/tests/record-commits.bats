#!/usr/bin/env bats
# Tests for record-commits.sh -- Step 4's own `commits` array
# ([{sha, subject, comment_ids}]) recorded into the ledger. Uses a real git repo, with targeted
# stubs only for ambiguous object-candidate responses and the install-time producer guard.

load 'test_helper'

SCRIPT="${BATS_TEST_DIRNAME}/../record-commits.sh"

setup() {
  repo_dir="${BATS_TEST_TMPDIR}/checkout"
  state_file="${BATS_TEST_TMPDIR}/state.json"

  git init -q "${repo_dir}"
  git -C "${repo_dir}" config user.email test@example.com
  git -C "${repo_dir}" config user.name "Test"

  echo one > "${repo_dir}/f.txt"
  git -C "${repo_dir}" add f.txt
  git -C "${repo_dir}" commit -q -m "base commit"

  echo two > "${repo_dir}/f.txt"
  git -C "${repo_dir}" commit -q -am "fix for comment 111"
  sha_a=$(git -C "${repo_dir}" rev-parse HEAD)

  echo three > "${repo_dir}/f.txt"
  git -C "${repo_dir}" commit -q -am "rework, fixes 111 and 222"
  sha_b=$(git -C "${repo_dir}" rev-parse HEAD)

  short_a=$(git -C "${repo_dir}" rev-parse --short=7 "${sha_a}")

  jq -n '{schema: 4, phase: "review-received",
          ledger: [
            {comment_id: 111, round: 1},
            {comment_id: 222, round: 1},
            {comment_id: 333, round: 1}
          ]}' > "${state_file}"
}

@test "a single sha on one row is appended and phase/updated_at are written" {
  run bash -c "printf '[{\"sha\":\"${sha_a}\",\"subject\":\"fix\",\"comment_ids\":[111]}]' | '${SCRIPT}' '${repo_dir}' '${state_file}'"
  [ "${status}" -eq 0 ]
  [[ "${output}" == "COMMITS_RECORDED entries=1 rows=1" ]]

  [ "$(jq -r '.ledger[] | select(.comment_id==111) | .commits[0]' "${state_file}")" = "${sha_a}" ]
  [ "$(jq '.ledger[] | select(.comment_id==111) | .commits | length' "${state_file}")" -eq 1 ]
  [ "$(jq -r '.phase' "${state_file}")" = "fixed" ]
  [ "$(jq -r '.updated_at' "${state_file}")" != "null" ]
}

@test "one sha covering several comment_ids is appended to every named row" {
  run bash -c "printf '[{\"sha\":\"${sha_b}\",\"subject\":\"rework\",\"comment_ids\":[111,222]}]' | '${SCRIPT}' '${repo_dir}' '${state_file}'"
  [ "${status}" -eq 0 ]
  [[ "${output}" == "COMMITS_RECORDED entries=1 rows=2" ]]

  [ "$(jq -r '.ledger[] | select(.comment_id==111) | .commits[0]' "${state_file}")" = "${sha_b}" ]
  [ "$(jq -r '.ledger[] | select(.comment_id==222) | .commits[0]' "${state_file}")" = "${sha_b}" ]
  # Row 333 is not named by this payload, so it must stay exactly as it was -- no commits key is
  # created on it (a followup / external-fix row never carries one; see loop-summarizer.md's
  # ledger-field-list line documenting that).
  [ "$(jq -r '.ledger[] | select(.comment_id==333) | has("commits")' "${state_file}")" = "false" ]
}

@test "several shas on one row are appended IN ORDER" {
  run bash -c "printf '[{\"sha\":\"${sha_a}\",\"subject\":\"fix\",\"comment_ids\":[111]},{\"sha\":\"${sha_b}\",\"subject\":\"rework\",\"comment_ids\":[111]}]' | '${SCRIPT}' '${repo_dir}' '${state_file}'"
  [ "${status}" -eq 0 ]
  [[ "${output}" == "COMMITS_RECORDED entries=2 rows=1" ]]

  [ "$(jq -r '.ledger[] | select(.comment_id==111) | .commits[0]' "${state_file}")" = "${sha_a}" ]
  [ "$(jq -r '.ledger[] | select(.comment_id==111) | .commits[1]' "${state_file}")" = "${sha_b}" ]
  [ "$(jq '.ledger[] | select(.comment_id==111) | .commits | length' "${state_file}")" -eq 2 ]
}

@test "a later call backfilling an ancestor keeps ancestor-before-descendant order" {
  run bash -c "printf '[{\"sha\":\"${sha_b}\",\"subject\":\"rework\",\"comment_ids\":[111]}]' | '${SCRIPT}' '${repo_dir}' '${state_file}'"
  [ "${status}" -eq 0 ]

  run bash -c "printf '[{\"sha\":\"${sha_a}\",\"subject\":\"backfill\",\"comment_ids\":[111]}]' | '${SCRIPT}' '${repo_dir}' '${state_file}'"
  [ "${status}" -eq 0 ] || { echo "${output}"; false; }

  [ "$(jq -c '.ledger[] | select(.comment_id==111) | .commits' "${state_file}")" \
    = "[\"${sha_a}\",\"${sha_b}\"]" ]
}

@test "a later unrelated commit stays last while ancestry order remains valid" {
  base=$(git -C "${repo_dir}" rev-parse "${sha_a}^")
  git -C "${repo_dir}" switch -qc stale-attempt "${base}"
  printf stale > "${repo_dir}/stale.txt"
  git -C "${repo_dir}" add stale.txt
  GIT_AUTHOR_DATE='2026-01-03T00:00:00Z' GIT_COMMITTER_DATE='2026-01-03T00:00:00Z' \
    git -C "${repo_dir}" commit -qm "stale divergent attempt"
  stale=$(git -C "${repo_dir}" rev-parse HEAD)

  git -C "${repo_dir}" switch -qc current-attempt "${base}"
  printf current > "${repo_dir}/current.txt"
  git -C "${repo_dir}" add current.txt
  GIT_AUTHOR_DATE='2026-01-02T00:00:00Z' GIT_COMMITTER_DATE='2026-01-02T00:00:00Z' \
    git -C "${repo_dir}" commit -qm "current divergent attempt"
  current=$(git -C "${repo_dir}" rev-parse HEAD)

  run bash -c "printf '[{\"sha\":\"${stale}\",\"subject\":\"stale\",\"comment_ids\":[111]}]' | '${SCRIPT}' '${repo_dir}' '${state_file}'"
  [ "${status}" -eq 0 ]
  run bash -c "printf '[{\"sha\":\"${current}\",\"subject\":\"current\",\"comment_ids\":[111]}]' | '${SCRIPT}' '${repo_dir}' '${state_file}'"
  [ "${status}" -eq 0 ] || { echo "${output}"; false; }

  [ "$(jq -c '.ledger[] | select(.comment_id==111) | .commits' "${state_file}")" \
    = "[\"${stale}\",\"${current}\"]" ]
}

@test "rework shape: an existing sha, then a new one appended after -- last element is the new one" {
  jq --arg s "${sha_a}" '.ledger = [.ledger[] | if .comment_id == 111 then .commits = [$s] else . end]' \
    "${state_file}" > "${state_file}.tmp" && mv "${state_file}.tmp" "${state_file}"

  run bash -c "printf '[{\"sha\":\"${sha_b}\",\"subject\":\"rework\",\"comment_ids\":[111]}]' | '${SCRIPT}' '${repo_dir}' '${state_file}'"
  [ "${status}" -eq 0 ]

  [ "$(jq '.ledger[] | select(.comment_id==111) | .commits | length' "${state_file}")" -eq 2 ]
  [ "$(jq -r '.ledger[] | select(.comment_id==111) | .commits[0]' "${state_file}")" = "${sha_a}" ]
  # The most recently appended (last) element is the reworked commit -- SKILL.md Step 4's proceed
  # derivation reads exactly this position.
  [ "$(jq -r '.ledger[] | select(.comment_id==111) | .commits[-1]' "${state_file}")" = "${sha_b}" ]
}

@test "an abbreviated input sha is normalized to full 40 characters before being written" {
  run bash -c "printf '[{\"sha\":\"${short_a}\",\"subject\":\"fix\",\"comment_ids\":[111]}]' | '${SCRIPT}' '${repo_dir}' '${state_file}'"
  [ "${status}" -eq 0 ]
  recorded=$(jq -r '.ledger[] | select(.comment_id==111) | .commits[0]' "${state_file}")
  [ "${recorded}" = "${sha_a}" ]
  [ "${#recorded}" -eq 40 ]
}

@test "idempotent: re-running the same payload leaves order and length unchanged" {
  run bash -c "printf '[{\"sha\":\"${sha_a}\",\"subject\":\"fix\",\"comment_ids\":[111]},{\"sha\":\"${sha_b}\",\"subject\":\"rework\",\"comment_ids\":[111]}]' | '${SCRIPT}' '${repo_dir}' '${state_file}'"
  [ "${status}" -eq 0 ]
  before=$(jq -c '.ledger[] | select(.comment_id==111) | .commits' "${state_file}")

  # A short form of sha_a is a duplicate of the already-recorded full form.
  run bash -c "printf '[{\"sha\":\"${short_a}\",\"subject\":\"fix\",\"comment_ids\":[111]},{\"sha\":\"${sha_b}\",\"subject\":\"rework\",\"comment_ids\":[111]}]' | '${SCRIPT}' '${repo_dir}' '${state_file}'"
  [ "${status}" -eq 0 ]
  after=$(jq -c '.ledger[] | select(.comment_id==111) | .commits' "${state_file}")

  [ "${before}" = "${after}" ]
  [ "$(jq '.ledger[] | select(.comment_id==111) | .commits | length' "${state_file}")" -eq 2 ]
}

@test "COMMITS_ERROR: an unresolvable sha is rejected" {
  before=$(cat "${state_file}")
  run bash -c "printf '[{\"sha\":\"deadbeefdeadbeefdeadbeefdeadbeefdeadbeef\",\"subject\":\"x\",\"comment_ids\":[111]}]' | '${SCRIPT}' '${repo_dir}' '${state_file}'"
  [ "${status}" -eq 2 ]
  [[ "${output}" == COMMITS_ERROR=* ]]
  [[ "${output}" == *"cannot resolve sha"* ]]
  after=$(cat "${state_file}")
  [ "${before}" = "${after}" ]
}

@test "COMMITS_ERROR: an unmatched comment_id is rejected, not silently dropped" {
  before=$(cat "${state_file}")
  run bash -c "printf '[{\"sha\":\"${sha_a}\",\"subject\":\"x\",\"comment_ids\":[999]}]' | '${SCRIPT}' '${repo_dir}' '${state_file}'"
  [ "${status}" -eq 2 ]
  [[ "${output}" == COMMITS_ERROR=* ]]
  [[ "${output}" == *"no ledger row has these comment_id"* ]]
  [[ "${output}" == *"999"* ]]
  after=$(cat "${state_file}")
  [ "${before}" = "${after}" ]
}

@test "COMMITS_ERROR: two payload elements for the same commit (normalized) is rejected" {
  before=$(cat "${state_file}")
  run bash -c "printf '[{\"sha\":\"${sha_a}\",\"subject\":\"a\",\"comment_ids\":[111]},{\"sha\":\"${short_a}\",\"subject\":\"a-again\",\"comment_ids\":[111]}]' | '${SCRIPT}' '${repo_dir}' '${state_file}'"
  [ "${status}" -eq 2 ]
  [[ "${output}" == *"more than one element for the same commit"* ]]
  after=$(cat "${state_file}")
  [ "${before}" = "${after}" ]
}

@test "COMMITS_ERROR: a commit element with no comment_ids is rejected" {
  run bash -c "printf '[{\"sha\":\"${sha_a}\",\"subject\":\"x\",\"comment_ids\":[]}]' | '${SCRIPT}' '${repo_dir}' '${state_file}'"
  [ "${status}" -eq 2 ]
  [[ "${output}" == *"no comment_ids"* ]]
}

@test "COMMITS_ERROR: stdin that is not a JSON array, and an empty array" {
  run bash -c "printf '{\"sha\":\"x\"}' | '${SCRIPT}' '${repo_dir}' '${state_file}'"
  [ "${status}" -eq 2 ]
  [[ "${output}" == *"not a JSON array"* ]]

  run bash -c "printf '[]' | '${SCRIPT}' '${repo_dir}' '${state_file}'"
  [ "${status}" -eq 2 ]
  [[ "${output}" == *"empty"* ]]
}

@test "rows from other rounds are left untouched" {
  jq '.ledger += [{comment_id: 444, round: 2, commits: ["x"]}]' "${state_file}" > "${state_file}.tmp" \
    && mv "${state_file}.tmp" "${state_file}"

  run bash -c "printf '[{\"sha\":\"${sha_a}\",\"subject\":\"fix\",\"comment_ids\":[111]}]' | '${SCRIPT}' '${repo_dir}' '${state_file}'"
  [ "${status}" -eq 0 ]

  [ "$(jq -c '.ledger[] | select(.comment_id==444) | .commits' "${state_file}")" = '["x"]' ]
}

@test "never adds phase or updated_at to a ledger row" {
  run bash -c "printf '[{\"sha\":\"${sha_a}\",\"subject\":\"fix\",\"comment_ids\":[111]}]' | '${SCRIPT}' '${repo_dir}' '${state_file}'"
  [ "${status}" -eq 0 ]
  [ "$(jq '[.ledger[] | select(has("updated_at") or has("phase"))] | length' "${state_file}")" -eq 0 ]
}

# --- State file corruption shapes: rejected, and the file is byte-identical afterward -----------

@test "COMMITS_ERROR: a missing state file" {
  rm -f "${state_file}"
  run bash -c "printf '[{\"sha\":\"${sha_a}\",\"subject\":\"x\",\"comment_ids\":[111]}]' | '${SCRIPT}' '${repo_dir}' '${state_file}'"
  [ "${status}" -eq 2 ]
  [[ "${output}" == COMMITS_ERROR=* ]]
  [[ "${output}" == *"not found"* ]]
}

@test "COMMITS_ERROR: an empty state file is refused, not silently rebuilt" {
  : > "${state_file}"
  before="${BATS_TEST_TMPDIR}/before.json"
  cp "${state_file}" "${before}"
  run bash -c "printf '[{\"sha\":\"${sha_a}\",\"subject\":\"x\",\"comment_ids\":[111]}]' | '${SCRIPT}' '${repo_dir}' '${state_file}'"
  [ "${status}" -eq 2 ]
  [[ "${output}" == COMMITS_ERROR=* ]]
  [[ "${output}" == *"single JSON object with a ledger array"* ]]
  cmp "${before}" "${state_file}"
}

@test "COMMITS_ERROR: a JSON null root is refused" {
  printf 'null' > "${state_file}"
  before="${BATS_TEST_TMPDIR}/before.json"
  cp "${state_file}" "${before}"
  run bash -c "printf '[{\"sha\":\"${sha_a}\",\"subject\":\"x\",\"comment_ids\":[111]}]' | '${SCRIPT}' '${repo_dir}' '${state_file}'"
  [ "${status}" -eq 2 ]
  [[ "${output}" == *"single JSON object with a ledger array"* ]]
  cmp "${before}" "${state_file}"
}

@test "COMMITS_ERROR: a non-object (array) root is refused" {
  printf '[1,2]' > "${state_file}"
  before="${BATS_TEST_TMPDIR}/before.json"
  cp "${state_file}" "${before}"
  run bash -c "printf '[{\"sha\":\"${sha_a}\",\"subject\":\"x\",\"comment_ids\":[111]}]' | '${SCRIPT}' '${repo_dir}' '${state_file}'"
  [ "${status}" -eq 2 ]
  [[ "${output}" == *"single JSON object with a ledger array"* ]]
  cmp "${before}" "${state_file}"
}

@test "COMMITS_ERROR: two concatenated JSON documents are refused, not silently doubled" {
  printf '{"ledger":[]} {"ledger":[]}' > "${state_file}"
  before="${BATS_TEST_TMPDIR}/before.json"
  cp "${state_file}" "${before}"
  run bash -c "printf '[{\"sha\":\"${sha_a}\",\"subject\":\"x\",\"comment_ids\":[111]}]' | '${SCRIPT}' '${repo_dir}' '${state_file}'"
  [ "${status}" -eq 2 ]
  [[ "${output}" == *"single JSON object with a ledger array"* ]]
  cmp "${before}" "${state_file}"
}

@test "COMMITS_ERROR: truncated JSON is refused" {
  printf '{"ledger": ' > "${state_file}"
  before="${BATS_TEST_TMPDIR}/before.json"
  cp "${state_file}" "${before}"
  run bash -c "printf '[{\"sha\":\"${sha_a}\",\"subject\":\"x\",\"comment_ids\":[111]}]' | '${SCRIPT}' '${repo_dir}' '${state_file}'"
  [ "${status}" -eq 2 ]
  [[ "${output}" == *"single JSON object with a ledger array"* ]]
  cmp "${before}" "${state_file}"
}

@test "COMMITS_ERROR: a ledger that is a string is refused, not silently replaced" {
  printf '{"ledger": "nope"}' > "${state_file}"
  before="${BATS_TEST_TMPDIR}/before.json"
  cp "${state_file}" "${before}"
  run bash -c "printf '[{\"sha\":\"${sha_a}\",\"subject\":\"x\",\"comment_ids\":[111]}]' | '${SCRIPT}' '${repo_dir}' '${state_file}'"
  [ "${status}" -eq 2 ]
  [[ "${output}" == *"single JSON object with a ledger array"* ]]
  cmp "${before}" "${state_file}"
}

@test "COMMITS_ERROR: a missing ledger is refused, not fabricated as []" {
  printf '{"schema":4}' > "${state_file}"
  before="${BATS_TEST_TMPDIR}/before.json"
  cp "${state_file}" "${before}"
  run bash -c "printf '[{\"sha\":\"${sha_a}\",\"subject\":\"x\",\"comment_ids\":[111]}]' | '${SCRIPT}' '${repo_dir}' '${state_file}'"
  [ "${status}" -eq 2 ]
  [[ "${output}" == *"single JSON object with a ledger array"* ]]
  cmp "${before}" "${state_file}"
}

@test "COMMITS_ERROR: an errored/empty producer cannot install -- the install-time guard" {
  # Stub jq (shadowed via PATH) so the SPECIFIC write invocation -- identified by its distinctive
  # `.ledger = [` filter text, never present in the earlier read-only guard/count calls -- succeeds
  # (exit 0) but produces empty output. Every other jq invocation passes through to the real jq.
  setup_stub_path
  real_jq="$(command -v jq)"
  stub_bin jq <<EOF
#!/usr/bin/env bash
real_jq="${real_jq}"
for a in "\$@"; do
  case "\$a" in
    *'.ledger = ['*) exit 0 ;;
  esac
done
exec "\${real_jq}" "\$@"
EOF
  before="${BATS_TEST_TMPDIR}/before.json"
  cp "${state_file}" "${before}"
  run bash -c "printf '[{\"sha\":\"${sha_a}\",\"subject\":\"x\",\"comment_ids\":[111]}]' | '${SCRIPT}' '${repo_dir}' '${state_file}'"
  [ "${status}" -eq 2 ]
  [[ "${output}" == COMMITS_ERROR=* ]]
  [[ "${output}" == *"invalid or empty state file"* ]]
  cmp "${before}" "${state_file}"
}

# --- comment_ids' CONTAINER type ------------------------------------------------------

@test "COMMITS_ERROR: an object-shaped comment_ids is rejected, not read as its values" {
  # The defect: `all(...)` iterates an object's VALUES and `map(tostring)` converts an object to the
  # array of its values, so this passed the non-empty gate and the element-type gate and recorded the
  # sha against row 111 with the key silently dropped.
  before="${BATS_TEST_TMPDIR}/before.json"
  cp "${state_file}" "${before}"
  run bash -c "printf '[{\"sha\":\"${sha_a}\",\"subject\":\"s\",\"comment_ids\":{\"first\":111}}]' | '${SCRIPT}' '${repo_dir}' '${state_file}'"
  [ "${status}" -eq 2 ]
  [[ "${output}" == COMMITS_ERROR=* ]]
  [[ "${output}" == *"comment_ids of type object, expected an array"* ]]
  cmp "${before}" "${state_file}"
}

@test "COMMITS_ERROR: keys-are-ids/values-are-other-ids is the shape that wrote a false row" {
  # The shape with a durable wrong write rather than a loud error: iterating `{"111": 222}` as an
  # array would record the sha on row 222 and leave 111 looking un-fixed.
  before="${BATS_TEST_TMPDIR}/before.json"
  cp "${state_file}" "${before}"
  run bash -c "printf '[{\"sha\":\"${sha_a}\",\"subject\":\"s\",\"comment_ids\":{\"111\":222}}]' | '${SCRIPT}' '${repo_dir}' '${state_file}'"
  [ "${status}" -eq 2 ]
  [[ "${output}" == *"comment_ids of type object, expected an array"* ]]
  cmp "${before}" "${state_file}"
  # Neither row may have gained a commits array.
  [ "$(jq '[.ledger[] | select(has("commits"))] | length' "${state_file}")" -eq 0 ]
}

@test "COMMITS_ERROR: string, number and boolean comment_ids each get one accurate message" {
  # The payload HAS comment_ids of the wrong type, so raw jq stderr ("Cannot iterate over string"),
  # a shell `[: : integer expected` and "has no comment_ids" are each a misdiagnosis and must be
  # absent.
  for cids in '"111"' '111' 'true'; do
    before="${BATS_TEST_TMPDIR}/before.json"
    cp "${state_file}" "${before}"
    run bash -c "printf '[{\"sha\":\"${sha_a}\",\"subject\":\"s\",\"comment_ids\":${cids}}]' | '${SCRIPT}' '${repo_dir}' '${state_file}'"
    [ "${status}" -eq 2 ]
    [[ "${output}" == COMMITS_ERROR=* ]]
    [[ "${output}" == *"expected an array of comment ids"* ]]
    [[ "${output}" != *"Cannot iterate"* ]]
    [[ "${output}" != *"integer expected"* ]]
    [[ "${output}" != *"has no comment_ids"* ]]
    cmp "${before}" "${state_file}"
  done
}

@test "an absent comment_ids keeps its own message rather than the container one" {
  # Two different mistakes: naming no comment, and naming comments in the wrong container. The
  # absent case must not be folded into the new error.
  run bash -c "printf '[{\"sha\":\"${sha_a}\",\"subject\":\"s\"}]' | '${SCRIPT}' '${repo_dir}' '${state_file}'"
  [ "${status}" -eq 2 ]
  [[ "${output}" == *"has no comment_ids"* ]]
  [[ "${output}" != *"expected an array"* ]]
}

@test "an empty comment_ids array still reports naming no comment, not a container error" {
  run bash -c "printf '[{\"sha\":\"${sha_a}\",\"subject\":\"s\",\"comment_ids\":[]}]' | '${SCRIPT}' '${repo_dir}' '${state_file}'"
  [ "${status}" -eq 2 ]
  [[ "${output}" == *"has no comment_ids"* ]]
  [[ "${output}" != *"expected an array"* ]]
}

# --- typed payload strings ------------------------------------------------------------

@test "COMMITS_ERROR: a non-string sha says the type is wrong, not that it cannot be resolved" {
  # `git rev-parse` would report "cannot resolve sha '{}'", which is true about the wrong problem.
  for s in '{}' '[]' '123'; do
    run bash -c "printf '[{\"sha\":${s},\"subject\":\"s\",\"comment_ids\":[111]}]' | '${SCRIPT}' '${repo_dir}' '${state_file}'"
    [ "${status}" -eq 2 ]
    [[ "${output}" == *"'sha' must be a non-empty string"* ]]
    [[ "${output}" != *"cannot resolve sha"* ]]
  done
}

# --- the sha's text form -------------------------------------------------------------

@test "COMMITS_ERROR: a sha carrying a trailing newline is rejected instead of persisted raw" {
  # The failure this rejects: a guard that sees the newline-split first line (clean, resolvable)
  # while the write persists the raw JSON string, leaving `["<40-hex>\n"]` in `commits` -- a sha no
  # `git rev-list` output can ever match.
  payload="${BATS_TEST_TMPDIR}/payload.json"
  jq -nc --arg s "${sha_a}" '[{sha: ($s + "\n"), subject: "x", comment_ids: [111]}]' > "${payload}"

  before="${BATS_TEST_TMPDIR}/before.json"
  cp "${state_file}" "${before}"

  run bash -c "'${SCRIPT}' '${repo_dir}' '${state_file}' < '${payload}'"
  [ "${status}" -eq 2 ]
  [[ "${output}" == COMMITS_ERROR=* ]]
  [[ "${output}" == *"4-40 hex characters"* ]]
  cmp "${before}" "${state_file}"

  # Compared as JSON, never through `jq -r` and a command substitution: that strips trailing
  # newlines, so a raw-persisted `"<40-hex>\n"` and a clean `"<40-hex>"` would read as equal and this
  # assertion would hold vacuously.
  [ "$(jq -c '.ledger[] | select(.comment_id==111) | .commits' "${state_file}")" = "null" ]
}

@test "COMMITS_ERROR: leading/trailing whitespace and a revision expression are rejected too" {
  # Same anchor, the neighbouring text forms. `HEAD` is the one deliberate widening of what this
  # script refuses: `git rev-parse` resolves it, and the payload contract (the caller's own just-made
  # commit shas) never carried it.
  before="${BATS_TEST_TMPDIR}/before.json"
  cp "${state_file}" "${before}"

  for s in " ${sha_a}" "${sha_a} " "HEAD"; do
    payload="${BATS_TEST_TMPDIR}/payload.json"
    jq -nc --arg s "${s}" '[{sha: $s, subject: "x", comment_ids: [111]}]' > "${payload}"
    run bash -c "'${SCRIPT}' '${repo_dir}' '${state_file}' < '${payload}'"
    [ "${status}" -eq 2 ]
    [[ "${output}" == *"4-40 hex characters"* ]]
    cmp "${before}" "${state_file}"
  done
}

@test "an uppercase sha is still accepted and recorded in git's canonical lowercase form" {
  # The non-regression half of the anchor above: the rule refuses nothing `git rev-parse --verify`
  # resolves, and uppercase hex resolves.
  upper=$(printf '%s' "${sha_a}" | tr 'a-f' 'A-F')
  payload="${BATS_TEST_TMPDIR}/payload.json"
  jq -nc --arg s "${upper}" '[{sha: $s, subject: "x", comment_ids: [111]}]' > "${payload}"

  run bash -c "'${SCRIPT}' '${repo_dir}' '${state_file}' < '${payload}'"
  [ "${status}" -eq 0 ]
  [[ "${output}" == "COMMITS_RECORDED entries=1 rows=1" ]]
  [ "$(jq -c '.ledger[] | select(.comment_id==111) | .commits' "${state_file}")" = "$(jq -nc --arg s "${sha_a}" '[$s]')" ]
}

@test "a ledger holding two rows for one comment_id is refused, not written to both" {
  # The write matched by comment_id and would append the sha to EVERY row sharing one, while the
  # reported count came from a different expression and said 1 -- a sha recorded against a row it
  # does not belong to, reported as if it were not. Nothing legitimately creates a duplicate, so a
  # state file holding one is already corrupt and this writer refuses rather than picking a row.
  jq '.ledger += [{comment_id: 111, round: 1, note: "a duplicate row"}]' \
    "${state_file}" > "${state_file}.tmp" && mv "${state_file}.tmp" "${state_file}"

  run bash -c "printf '[{\"sha\":\"${sha_a}\",\"subject\":\"x\",\"comment_ids\":[\"111\"]}]' | '${SCRIPT}' '${repo_dir}' '${state_file}'"
  [ "${status}" -eq 2 ]
  [[ "${output}" == *"more than one row for comment_id"* ]]
  [[ "${output}" == *"111"* ]]
  # And nothing was written.
  [ "$(jq '[.ledger[] | select(has("commits"))] | length' "${state_file}")" -eq 0 ]
}

# --- ledger/extra_commits SHA ownership ----------------------------------------------

@test "COMMITS_ERROR: an extra-first full sha cannot later be recorded on a ledger row" {
  jq --arg s "${sha_a}" '.extra_commits = [{sha: $s, reason: "follow-up", round: 1}]' \
    "${state_file}" > "${state_file}.tmp" && mv "${state_file}.tmp" "${state_file}"
  before="${BATS_TEST_TMPDIR}/before.json"
  cp "${state_file}" "${before}"

  run bash -c "printf '[{\"sha\":\"${sha_a}\",\"subject\":\"fix\",\"comment_ids\":[111]}]' | '${SCRIPT}' '${repo_dir}' '${state_file}'"
  [ "${status}" -eq 2 ] || { echo "status=${status} output=${output}"; false; }
  [[ "${output}" == COMMITS_ERROR=* ]]
  [[ "${output}" == *"${sha_a}"* ]]
  [[ "${output}" == *"already in extra_commits"* ]]
  [[ "${output}" == *"ledger row"* ]]
  cmp "${before}" "${state_file}"
  [ "$(jq '[.ledger[] | select(has("commits"))] | length' "${state_file}")" -eq 0 ]
}

@test "COMMITS_ERROR: full and abbreviated aliases collide in either writer order" {
  for extra_sha in "${short_a}" "${sha_a}"; do
    if [ "${extra_sha}" = "${short_a}" ]; then incoming_sha="${sha_a}"; else incoming_sha="${short_a}"; fi
    jq --arg s "${extra_sha}" '.extra_commits = [{sha: $s, reason: "follow-up", round: 1}]' \
      "${state_file}" > "${state_file}.tmp" && mv "${state_file}.tmp" "${state_file}"
    before="${BATS_TEST_TMPDIR}/before.json"
    cp "${state_file}" "${before}"

    run bash -c "printf '[{\"sha\":\"${incoming_sha}\",\"subject\":\"fix\",\"comment_ids\":[111]}]' | '${SCRIPT}' '${repo_dir}' '${state_file}'"
    [ "${status}" -eq 2 ] || { echo "extra=${extra_sha} incoming=${incoming_sha} status=${status} output=${output}"; false; }
    [[ "${output}" == *"${sha_a}"* ]]
    cmp "${before}" "${state_file}"
  done
}

@test "COMMITS_ERROR: an ambiguous extra prefix containing the incoming commit is refused" {
  real_git=$(command -v git)
  short="${sha_a:0:6}"
  cat > "${BATS_TEST_TMPDIR}/fake-git" <<EOF
#!/usr/bin/env bash
for arg in "\$@"; do
  case "\$arg" in
    --disambiguate=${short})
      printf '%s\n' "${sha_a}" "0000000000000000000000000000000000000000"
      exit 0 ;;
  esac
done
case "\$*" in
  *"rev-parse --verify --quiet ${short}^{commit}"*) exit 1 ;;
esac
exec "${real_git}" "\$@"
EOF
  chmod +x "${BATS_TEST_TMPDIR}/fake-git"
  jq --arg s "${short}" '.extra_commits = [{sha:$s, reason:"once unique", round:1}]' \
    "${state_file}" > "${state_file}.tmp" && mv "${state_file}.tmp" "${state_file}"
  before="${BATS_TEST_TMPDIR}/before-ambiguous.json"
  cp "${state_file}" "${before}"

  run bash -c "printf '[{\"sha\":\"${sha_a}\",\"subject\":\"fix\",\"comment_ids\":[111]}]' | GIT_BIN='${BATS_TEST_TMPDIR}/fake-git' '${SCRIPT}' '${repo_dir}' '${state_file}'"

  [ "${status}" -eq 2 ]
  [[ "${output}" == *"ambiguous prefix"* ]]
  [[ "${output}" == *"${sha_a}"* ]]
  cmp "${before}" "${state_file}"
}

@test "an unrelated ambiguous extra prefix remains soft" {
  real_git=$(command -v git)
  short="cafe"
  cat > "${BATS_TEST_TMPDIR}/fake-git" <<EOF
#!/usr/bin/env bash
for arg in "\$@"; do
  case "\$arg" in
    --disambiguate=${short})
      printf '%s\n' "${sha_b}" "0000000000000000000000000000000000000000"
      exit 0 ;;
  esac
done
case "\$*" in
  *"rev-parse --verify --quiet ${short}^{commit}"*) exit 1 ;;
esac
exec "${real_git}" "\$@"
EOF
  chmod +x "${BATS_TEST_TMPDIR}/fake-git"
  jq --arg s "${short}" '.extra_commits = [{sha:$s, reason:"unrelated", round:1}]' \
    "${state_file}" > "${state_file}.tmp" && mv "${state_file}.tmp" "${state_file}"

  run bash -c "printf '[{\"sha\":\"${sha_a}\",\"subject\":\"fix\",\"comment_ids\":[111]}]' | GIT_BIN='${BATS_TEST_TMPDIR}/fake-git' '${SCRIPT}' '${repo_dir}' '${state_file}'"

  [ "${status}" -eq 0 ] || { echo "${output}"; false; }
  [ "$(jq -r '.ledger[0].commits[0]' "${state_file}")" = "${sha_a}" ]
  [ "$(jq -r '.extra_commits[0].sha' "${state_file}")" = "${short}" ]
}

@test "a hex-shaped branch cannot capture an unresolved extra sha" {
  git -C "${repo_dir}" branch deadbeef "${sha_a}"
  jq '.extra_commits = [{sha:"deadbeef", reason:"historical", round:1}]' \
    "${state_file}" > "${state_file}.tmp" && mv "${state_file}.tmp" "${state_file}"

  run bash -c "printf '[{\"sha\":\"${sha_a}\",\"subject\":\"fix\",\"comment_ids\":[111]}]' | '${SCRIPT}' '${repo_dir}' '${state_file}'"

  [ "${status}" -eq 0 ] || { echo "${output}"; false; }
  [ "$(jq -r '.ledger[0].commits[0]' "${state_file}")" = "${sha_a}" ]
  [ "$(jq -r '.extra_commits[0].sha' "${state_file}")" = "deadbeef" ]
}

@test "a hex-shaped branch cannot satisfy an incoming commit id" {
  git -C "${repo_dir}" branch deadbeef "${sha_b}"

  run bash -c "printf '[{\"sha\":\"deadbeef\",\"subject\":\"fix\",\"comment_ids\":[111]}]' | '${SCRIPT}' '${repo_dir}' '${state_file}'"

  [ "${status}" -eq 2 ]
  [[ "${output}" == *"cannot resolve sha 'deadbeef' to a unique commit object"* ]]
  [ "$(jq -r '.ledger[0] | has("commits")' "${state_file}")" = "false" ]
}

@test "incoming blob tree and tag IDs remain strict commit-object errors" {
  blob=$(git -C "${repo_dir}" rev-parse HEAD:f.txt)
  tree=$(git -C "${repo_dir}" rev-parse 'HEAD^{tree}')
  git -C "${repo_dir}" tag -a not-a-commit -m "tag object" "${sha_a}"
  tag_obj=$(git -C "${repo_dir}" rev-parse not-a-commit)
  cp "${state_file}" "${state_file}.before"
  for object in "${blob}" "${tree}" "${tag_obj}"; do
    run bash -c "printf '[{\"sha\":\"${object}\",\"subject\":\"fix\",\"comment_ids\":[111]}]' | '${SCRIPT}' '${repo_dir}' '${state_file}'"
    [ "${status}" -eq 2 ]
    [[ "${output}" == COMMITS_ERROR=*"cannot resolve sha"*"not a commit"* ]]
    cmp "${state_file}.before" "${state_file}"
  done
}

@test "a hex-shaped branch cannot reorder a historical ledger value" {
  git -C "${repo_dir}" branch deadbeef "${sha_b}"
  jq '.ledger[0].commits = ["deadbeef"]' "${state_file}" \
    > "${state_file}.tmp" && mv "${state_file}.tmp" "${state_file}"

  run bash -c "printf '[{\"sha\":\"${sha_a}\",\"subject\":\"fix\",\"comment_ids\":[111]}]' | '${SCRIPT}' '${repo_dir}' '${state_file}'"

  [ "${status}" -eq 0 ] || { echo "${output}"; false; }
  [ "$(jq -c '.ledger[0].commits' "${state_file}")" = "[\"deadbeef\",\"${sha_a}\"]" ]
}

@test "a one-to-three-character historical hex value remains unrelated" {
  short="${sha_a:0:1}"
  jq --arg s "${short}" '.extra_commits = [{sha:$s, reason:"too short", round:1}]' \
    "${state_file}" > "${state_file}.tmp" && mv "${state_file}.tmp" "${state_file}"

  run bash -c "printf '[{\"sha\":\"${sha_a}\",\"subject\":\"fix\",\"comment_ids\":[111]}]' | '${SCRIPT}' '${repo_dir}' '${state_file}'"

  [ "${status}" -eq 0 ] || { echo "${output}"; false; }
  [ "$(jq -r '.ledger[0].commits[0]' "${state_file}")" = "${sha_a}" ]
  [ "$(jq -r '.extra_commits[0].sha' "${state_file}")" = "${short}" ]
}

@test "COMMITS_ERROR: every distinct extra collision is reported deterministically" {
  jq --arg a "${sha_a}" --arg b "${sha_b}" \
    '.extra_commits = [{sha: $a, reason: "a", round: 1}, {sha: $b, reason: "b", round: 1}]' \
    "${state_file}" > "${state_file}.tmp" && mv "${state_file}.tmp" "${state_file}"
  before="${BATS_TEST_TMPDIR}/before.json"
  cp "${state_file}" "${before}"
  expected=$(printf '%s\n%s\n' "${sha_a}" "${sha_b}" | sort | paste -sd ' ' -)

  run bash -c "printf '[{\"sha\":\"${sha_b}\",\"subject\":\"b\",\"comment_ids\":[222]},{\"sha\":\"${sha_a}\",\"subject\":\"a\",\"comment_ids\":[111]}]' | '${SCRIPT}' '${repo_dir}' '${state_file}'"
  [ "${status}" -eq 2 ] || { echo "status=${status} output=${output}"; false; }
  [[ "${output}" == *"${expected}"* ]]
  cmp "${before}" "${state_file}"
}

@test "unrelated resolvable and unresolvable historical extra shas do not block ledger writes" {
  for extra_sha in "${sha_b}" "deadbeefdeadbeefdeadbeefdeadbeefdeadbeef"; do
    jq --arg s "${extra_sha}" '.extra_commits = [{sha: $s, reason: "historical", round: 1}]' \
      "${state_file}" > "${state_file}.tmp" && mv "${state_file}.tmp" "${state_file}"

    run bash -c "printf '[{\"sha\":\"${sha_a}\",\"subject\":\"fix\",\"comment_ids\":[111]}]' | '${SCRIPT}' '${repo_dir}' '${state_file}'"
    [ "${status}" -eq 0 ] || { echo "extra=${extra_sha} output=${output}"; false; }
    [ "$(jq -r '.ledger[] | select(.comment_id==111) | .commits[0]' "${state_file}")" = "${sha_a}" ]
    jq '(.ledger[] | select(.comment_id==111)) |= del(.commits) | .phase = "review-received" | del(.updated_at)' \
      "${state_file}" > "${state_file}.tmp" && mv "${state_file}.tmp" "${state_file}"
  done
}

@test "absent and null extra_commits preserve normal ledger writes" {
  for mode in absent null; do
    if [ "${mode}" = null ]; then
      jq '.extra_commits = null' "${state_file}" > "${state_file}.tmp" && mv "${state_file}.tmp" "${state_file}"
    else
      jq 'del(.extra_commits)' "${state_file}" > "${state_file}.tmp" && mv "${state_file}.tmp" "${state_file}"
    fi
    run bash -c "printf '[{\"sha\":\"${sha_a}\",\"subject\":\"fix\",\"comment_ids\":[111]}]' | '${SCRIPT}' '${repo_dir}' '${state_file}'"
    [ "${status}" -eq 0 ] || { echo "mode=${mode} output=${output}"; false; }
    [ "$(jq -r '.ledger[] | select(.comment_id==111) | .commits[0]' "${state_file}")" = "${sha_a}" ]
    jq '(.ledger[] | select(.comment_id==111)) |= del(.commits) | .phase = "review-received" | del(.updated_at)' \
      "${state_file}" > "${state_file}.tmp" && mv "${state_file}.tmp" "${state_file}"
  done
}

@test "COMMITS_ERROR: present non-array extra_commits containers fail the initial shape guard" {
  for value in '{}' '"bad"' '7' 'true'; do
    jq --argjson v "${value}" '.extra_commits = $v' "${state_file}" > "${state_file}.tmp" \
      && mv "${state_file}.tmp" "${state_file}"
    before="${BATS_TEST_TMPDIR}/before.json"
    cp "${state_file}" "${before}"
    run bash -c "printf '[{\"sha\":\"${sha_a}\",\"subject\":\"fix\",\"comment_ids\":[111]}]' | '${SCRIPT}' '${repo_dir}' '${state_file}'"
    [ "${status}" -eq 2 ] || { echo "value=${value} status=${status} output=${output}"; false; }
    [[ "${output}" == *"array-valued extra_commits"* ]]
    cmp "${before}" "${state_file}"
  done
}

@test "COMMITS_ERROR: malformed extra_commits members fail closed before any mutation" {
  for member in '{}' '{"sha":7}'; do
    jq --argjson member "${member}" '.extra_commits = [$member]' "${state_file}" > "${state_file}.tmp" \
      && mv "${state_file}.tmp" "${state_file}"
    before="${BATS_TEST_TMPDIR}/before.json"
    cp "${state_file}" "${before}"

    run bash -c "printf '[{\"sha\":\"${sha_a}\",\"subject\":\"fix\",\"comment_ids\":[111]}]' | '${SCRIPT}' '${repo_dir}' '${state_file}'"
    [ "${status}" -eq 2 ] || { echo "member=${member} status=${status} output=${output} phase=$(jq -r .phase "${state_file}") commits=$(jq -c '.ledger[0].commits // null' "${state_file}")"; false; }
    [ "${#lines[@]}" -eq 1 ]
    [[ "${output}" == COMMITS_ERROR=* ]]
    [[ "${output}" != *COMMITS_RECORDED* ]]
    [[ "${output}" != *"jq:"* ]]
    cmp "${before}" "${state_file}"
    [ "$(jq '[.ledger[] | select(has("commits"))] | length' "${state_file}")" -eq 0 ]
  done
}

@test "COMMITS_ERROR: an extra_commits member-read failure cannot fall through as an empty set" {
  jq --arg s "${sha_b}" '.extra_commits = [{sha: $s, reason: "valid", round: 1}]' \
    "${state_file}" > "${state_file}.tmp" && mv "${state_file}.tmp" "${state_file}"
  setup_stub_path
  real_jq="$(command -v jq)"
  stub_bin jq <<EOF
#!/usr/bin/env bash
real_jq="${real_jq}"
for a in "\$@"; do
  case "\$a" in
    *'all(.[]; (.sha | type) == "string")'*) exit 9 ;;
  esac
done
exec "\${real_jq}" "\$@"
EOF
  before="${BATS_TEST_TMPDIR}/before.json"
  cp "${state_file}" "${before}"

  run bash -c "printf '[{\"sha\":\"${sha_a}\",\"subject\":\"fix\",\"comment_ids\":[111]}]' | '${SCRIPT}' '${repo_dir}' '${state_file}'"
  [ "${status}" -eq 2 ] || { echo "status=${status} output=${output} phase=$(jq -r .phase "${state_file}") commits=$(jq -c '.ledger[0].commits // null' "${state_file}")"; false; }
  [ "${#lines[@]}" -eq 1 ]
  [[ "${output}" == COMMITS_ERROR=* ]]
  [[ "${output}" != *COMMITS_RECORDED* ]]
  [[ "${output}" != *"jq:"* ]]
  cmp "${before}" "${state_file}"
}

@test "a ledger sha carrying a tab cannot inject a normalization mapping and fake the append" {
  # Nothing constrains what a string inside `commits` holds. If the ledger side of the map were
  # hand-written TSV split with `split("\t")`, a value recorded as
  # `"beefbe<TAB><the sha being recorded>"` would read as the mapping
  # `beefbe -> <the sha being recorded>`, the row holding `beefbe` would normalize onto the incoming
  # commit, and the run would print `COMMITS_RECORDED` over a row whose `commits` never gained the
  # sha.
  jq --arg s "${sha_a}" '.ledger = [
      {comment_id: 111, round: 1, commits: ["beefbe"]},
      {comment_id: 222, round: 1, commits: [("beefbe\t" + $s)]}
    ]' "${state_file}" > "${state_file}.t" && mv "${state_file}.t" "${state_file}"

  run bash -c "printf '[{\"sha\":\"${sha_a}\",\"subject\":\"fix\",\"comment_ids\":[111]}]' | '${SCRIPT}' '${repo_dir}' '${state_file}'"
  [ "${status}" -eq 0 ] || { echo "${output}"; false; }
  [[ "${output}" == "COMMITS_RECORDED entries=1 rows=1" ]]
  # `rows=1` is only true if the row actually gained the sha -- which is exactly what it did not.
  [ "$(jq -r --arg s "${sha_a}" '[.ledger[] | select(.comment_id==111) | .commits[] | select(. == $s)] | length' "${state_file}")" -eq 1 ]
  # ...and the tab-carrying value is left exactly as it was: this is a read fix, not a rewrite.
  [ "$(jq -r --arg s "${sha_a}" '.ledger[] | select(.comment_id==222) | .commits[0] == ("beefbe\t" + $s)' "${state_file}")" = "true" ]
}
