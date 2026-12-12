#!/usr/bin/env bats
# Tests for record-challenger.sh -- the orchestrator's Step 4 write of a challenger pass into the
# ledger. Uses a real git repo for commit-object resolution, with an install-time jq stub.

load 'test_helper'

SCRIPT="${BATS_TEST_DIRNAME}/../record-challenger.sh"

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
  git -C "${repo_dir}" commit -q -am "fix for comment 111 and 222"
  sha_a=$(git -C "${repo_dir}" rev-parse HEAD)

  echo three > "${repo_dir}/f.txt"
  git -C "${repo_dir}" commit -q -am "fix for comment 222 and 333"
  sha_b=$(git -C "${repo_dir}" rev-parse HEAD)

  short_a=$(git -C "${repo_dir}" rev-parse --short=7 "${sha_a}")

  # Row 111 records the sha ABBREVIATED (the shape that produces a spurious PUSH_FAILED),
  # row 222 records both shas in full, row 333 carries a legacy scalar `challenger` string.
  jq -n --arg sa "${sha_a}" --arg sb "${sha_b}" --arg short "${short_a}" \
    '{schema: 4,
      ledger: [
        {comment_id: 111, round: 1, commits: [$short]},
        {comment_id: 222, round: 1, commits: [$sa, $sb]},
        {comment_id: 333, round: 1, commits: [$sb], challenger: "CONFIRMED"}
      ]}' > "${state_file}"
}

@test "appends one entry per matching row, matching an abbreviated ledger sha against a full one" {
  run bash -c "printf '[{\"sha\":\"${sha_a}\",\"verdict\":\"CONFIRMED\",\"notes\":\"looks right\"}]' | '${SCRIPT}' '${repo_dir}' '${state_file}'"
  [ "${status}" -eq 0 ]
  [[ "${output}" == "CHALLENGER_RECORDED entries=1 rows=2" ]]

  # Rows 111 (abbreviated) and 222 (full) both get it; row 333 does not carry sha_a.
  [ "$(jq '[.ledger[] | select(.comment_id==111) | .challenger] | flatten | length' "${state_file}")" -eq 1 ]
  [ "$(jq -r '.ledger[] | select(.comment_id==111) | .challenger[0].verdict' "${state_file}")" = "CONFIRMED" ]
  [ "$(jq -r '.ledger[] | select(.comment_id==222) | .challenger[0].notes' "${state_file}")" = "looks right" ]
  [ "$(jq '[.ledger[] | select(.comment_id==333) | .challenger] | flatten | length' "${state_file}")" -eq 1 ]
}

@test "the recorded commit is always the full 40-char sha, even when the input was abbreviated" {
  run bash -c "printf '[{\"sha\":\"${short_a}\",\"verdict\":\"CONFIRMED\"}]' | '${SCRIPT}' '${repo_dir}' '${state_file}'"
  [ "${status}" -eq 0 ]
  recorded=$(jq -r '.ledger[] | select(.comment_id==111) | .challenger[0].commit' "${state_file}")
  [ "${recorded}" = "${sha_a}" ]
  [ "${#recorded}" -eq 40 ]
}

@test "CHALLENGER_ERROR: a non-array, non-string challenger on a LEDGER row fails loud too" {
  # A ledger branch that defaults a number, a boolean or an object to `[]` appends over it:
  # the old value gone, the success line printed, exit 0. Who WROTE the value is no argument; what
  # matters is what happens when one is there. `state_shape_ok` types the ledger container and never
  # the fields on a row, so the value does reach this branch, and silently replacing it is the
  # behaviour every other writer here refuses. Absent, `null` and a legacy STRING are still the
  # compatible shapes.
  for bad in 'false' '7' '{"legacy":"CONFIRMED"}'; do
    jq --argjson bad "${bad}" '(.ledger[] | select(.comment_id==333) | .challenger) = $bad' \
      "${state_file}" > "${state_file}.tmp" && mv "${state_file}.tmp" "${state_file}"
    before=$(cat "${state_file}")

    run bash -c "printf '[{\"sha\":\"${sha_b}\",\"verdict\":\"CONFIRMED\"}]' | '${SCRIPT}' '${repo_dir}' '${state_file}'"
    [ "${status}" -eq 2 ] || { echo "accepted ${bad}: ${output}"; false; }
    [[ "${output}" == *CHALLENGER_ERROR* ]] || { echo "${bad}: ${output}"; false; }
    [ "$(cat "${state_file}")" = "${before}" ]
  done

  # ...and the shapes that ARE compatible still work: absent, null, and the legacy string.
  for good in 'null' '"CONFIRMED"'; do
    jq --argjson good "${good}" '(.ledger[] | select(.comment_id==333) | .challenger) = $good' \
      "${state_file}" > "${state_file}.tmp" && mv "${state_file}.tmp" "${state_file}"

    run bash -c "printf '[{\"sha\":\"${sha_b}\",\"verdict\":\"CONFIRMED\"}]' | '${SCRIPT}' '${repo_dir}' '${state_file}'"
    [ "${status}" -eq 0 ] || { echo "refused ${good}: ${output}"; false; }
    [ "$(jq -r '.ledger[] | select(.comment_id==333) | .challenger | type' "${state_file}")" = "array" ]
  done
}

@test "a state sha carrying a tab cannot inject a normalization mapping here either" {
  # Nothing constrains what a `.sha` in the state file holds -- `state_shape_ok` types the
  # containers, never the fields on their entries. If the normalization map were hand-assembled TSV
  # split with `split("\t")`, an entry recorded as `"beefbe<TAB><the challenged sha>"` would read
  # as the mapping `beefbe -> <that sha>`, and the verdict would land on the wrong entry.
  # `beefbe` is deliberately NOT an abbreviation of the challenged commit: it resolves to nothing,
  # so the ONLY way it can come to name that commit is through the injected mapping.
  jq --arg sa "${sha_a}" --arg sb "${sha_b}" \
    '.ledger = [{comment_id: 333, round: 1, commits: [$sa]}]
     | .extra_commits = [{sha: "beefbe", round: 1, reason: "an unresolvable historical entry"},
                         {sha: ("beefbe\t" + $sb), round: 1, reason: "a value carrying a tab"}]' \
    "${state_file}" > "${state_file}.tmp" && mv "${state_file}.tmp" "${state_file}"

  run bash -c "printf '[{\"sha\":\"${sha_b}\",\"verdict\":\"CONFIRMED\"}]' | '${SCRIPT}' '${repo_dir}' '${state_file}'"
  # Either outcome is correct here -- what must NOT happen is a success that wrote the verdict onto
  # the entry recording `beefbe`, which is neither the challenged commit nor anything a challenger
  # looked at.
  if [ "${status}" -eq 0 ]; then
    [ "$(jq -r '[.extra_commits[] | select(.sha == "beefbe") | .challenger // empty] | length' "${state_file}")" -eq 0 ] \
      || { echo "verdict landed on the short-sha entry: ${output}"; false; }
  else
    [[ "${output}" == *CHALLENGER_ERROR* ]] || { echo "${output}"; false; }
  fi
}

@test "CHALLENGER_ERROR: a sha matching several extra_commits entries is refused, not recorded on each" {
  # Normalization lets two entries name one commit -- a short sha recorded before
  # record-extra-commit.sh normalized them, and a later full one -- and the append walks EVERY
  # entry, so one verdict lands on both, each with its own round and reason. The challenger
  # verified one claim. record-extra-commit.sh already refuses to read such a file; this refuses to
  # write into it.
  short_b=$(git -C "${repo_dir}" rev-parse --short=8 "${sha_b}")
  jq --arg sa "${sha_a}" --arg sb "${sha_b}" --arg short "${short_b}" \
    '.ledger = [{comment_id: 333, round: 1, commits: [$sa]}]
     | .extra_commits = [{sha: $short, round: 1, reason: "recorded short"},
                         {sha: $sb, round: 2, reason: "recorded full later"}]' \
    "${state_file}" > "${state_file}.tmp" && mv "${state_file}.tmp" "${state_file}"
  before=$(cat "${state_file}")

  run bash -c "printf '[{\"sha\":\"${sha_b}\",\"verdict\":\"CONFIRMED\"}]' | '${SCRIPT}' '${repo_dir}' '${state_file}'"
  [ "${status}" -eq 2 ] || { echo "${output}"; false; }
  [[ "${output}" == *"match more than one extra_commits entry"* ]] || { echo "${output}"; false; }
  [ "$(cat "${state_file}")" = "${before}" ]

  # ...and ONE matching entry still records, so this refuses a duplicate rather than the shape.
  jq --arg sa "${sha_a}" --arg sb "${sha_b}" \
    '.ledger = [{comment_id: 333, round: 1, commits: [$sa]}]
     | .extra_commits = [{sha: $sb, round: 2, reason: "the only one"}]' \
    "${state_file}" > "${state_file}.tmp" && mv "${state_file}.tmp" "${state_file}"

  run bash -c "printf '[{\"sha\":\"${sha_b}\",\"verdict\":\"CONFIRMED\"}]' | '${SCRIPT}' '${repo_dir}' '${state_file}'"
  [ "${status}" -eq 0 ] || { echo "${output}"; false; }
  [ "$(jq -r '.extra_commits[0].challenger[0].verdict' "${state_file}")" = "CONFIRMED" ]
}

@test "CHALLENGER_ERROR: a non-array challenger on an extra_commits entry fails loud, never silently" {
  # extra_commits has no legacy conversion at all: anything that is not absent, null or an array
  # reaches `$have | index($one)` and jq errors. That is the documented behaviour -- the field
  # postdates the scalar shape, so a scalar there means something else wrote it, and loud beats
  # lossy. `false` is in the list on purpose: `// []` swallowed it exactly as it swallows null, so
  # the value vanished and the write reported success.
  #
  # sha_b has to belong to extra_commits ALONE here: a sha in both a ledger row and an
  # extra_commits entry is its own hard error, raised earlier, and would make this test pass
  # without ever reaching the branch it is about.
  for bad in '"CONFIRMED"' 'false' '7' '{}'; do
    jq --arg sa "${sha_a}" --arg sb "${sha_b}" --argjson bad "${bad}" \
      '.ledger = [{comment_id: 333, round: 1, commits: [$sa]}]
       | .extra_commits = [{sha: $sb, challenger: $bad}]' \
      "${state_file}" > "${state_file}.tmp" && mv "${state_file}.tmp" "${state_file}"
    before=$(cat "${state_file}")

    run bash -c "printf '[{\"sha\":\"${sha_b}\",\"verdict\":\"CONFIRMED\"}]' | '${SCRIPT}' '${repo_dir}' '${state_file}'"
    [ "${status}" -eq 2 ] || { echo "accepted ${bad}: ${output}"; false; }
    [[ "${output}" == *"CHALLENGER_ERROR=jq append of challenger entries failed"* ]]
    # The original file is untouched -- nothing half-written.
    [ "$(cat "${state_file}")" = "${before}" ]
  done
}

@test "a legacy STRING challenger value is converted to a one-entry array before appending" {
  run bash -c "printf '[{\"sha\":\"${sha_b}\",\"verdict\":\"REFUTED\",\"failure_scenario\":\"breaks on empty input\"}]' | '${SCRIPT}' '${repo_dir}' '${state_file}'"
  [ "${status}" -eq 0 ]

  # Row 333 had challenger: "CONFIRMED" (a bare string) -- it must now be an array of two.
  [ "$(jq -r '.ledger[] | select(.comment_id==333) | .challenger | type' "${state_file}")" = "array" ]
  [ "$(jq '.ledger[] | select(.comment_id==333) | .challenger | length' "${state_file}")" -eq 2 ]
  [ "$(jq -r '.ledger[] | select(.comment_id==333) | .challenger[0].verdict' "${state_file}")" = "CONFIRMED" ]
  [ "$(jq -r '.ledger[] | select(.comment_id==333) | .challenger[0].commit' "${state_file}")" = "null" ]
  [ "$(jq -r '.ledger[] | select(.comment_id==333) | .challenger[1].verdict' "${state_file}")" = "REFUTED" ]
}

@test "append-only: a re-challenge adds an entry without touching the superseded REFUTED one" {
  # First pass refutes sha_a.
  run bash -c "printf '[{\"sha\":\"${sha_a}\",\"verdict\":\"REFUTED\",\"failure_scenario\":\"first attempt was wrong\"}]' | '${SCRIPT}' '${repo_dir}' '${state_file}'"
  [ "${status}" -eq 0 ]
  # The rework's commit is challenged next and confirmed.
  run bash -c "printf '[{\"sha\":\"${sha_b}\",\"verdict\":\"CONFIRMED\"}]' | '${SCRIPT}' '${repo_dir}' '${state_file}'"
  [ "${status}" -eq 0 ]

  # Row 222 holds both shas, so it must now carry both entries, oldest first.
  [ "$(jq '.ledger[] | select(.comment_id==222) | .challenger | length' "${state_file}")" -eq 2 ]
  [ "$(jq -r '.ledger[] | select(.comment_id==222) | .challenger[0].verdict' "${state_file}")" = "REFUTED" ]
  [ "$(jq -r '.ledger[] | select(.comment_id==222) | .challenger[0].failure_scenario' "${state_file}")" = "first attempt was wrong" ]
  [ "$(jq -r '.ledger[] | select(.comment_id==222) | .challenger[1].verdict' "${state_file}")" = "CONFIRMED" ]
}

@test "CHALLENGER_ERROR: a sha no ledger row lists is a hard error, never a silent no-op" {
  # The commit exists in the checkout but no row records it -- Step 4 never logged it, or the
  # challenger was handed a sha from outside the round. Writing nothing would leave the round
  # looking un-challenged forever.
  echo four > "${repo_dir}/f.txt"
  git -C "${repo_dir}" commit -q -am "a commit no ledger row references"
  orphan=$(git -C "${repo_dir}" rev-parse HEAD)

  run bash -c "printf '[{\"sha\":\"${orphan}\",\"verdict\":\"CONFIRMED\"}]' | '${SCRIPT}' '${repo_dir}' '${state_file}'"
  [ "${status}" -eq 2 ]
  [[ "${output}" == *"no ledger row or extra_commits entry lists these challenged sha(s)"* ]]
  [[ "${output}" == *"${orphan}"* ]]
  # Nothing was written.
  [ "$(jq '[.ledger[] | (.challenger // []) | if type == "array" then length else 1 end] | add' "${state_file}")" -eq 1 ]
}

@test "CHALLENGER_ERROR: two elements for the same commit (normalized) is rejected, never silently collapsed" {
  # CONFIRMED then REFUTED for the same commit -- from_entries would keep only the last verdict
  # while entries_n still reported 2, silently losing the CONFIRMED verdict and printing success.
  before=$(cat "${state_file}")
  run bash -c "printf '[{\"sha\":\"${sha_a}\",\"verdict\":\"CONFIRMED\"},{\"sha\":\"${sha_a}\",\"verdict\":\"REFUTED\",\"failure_scenario\":\"regressed\"}]' | '${SCRIPT}' '${repo_dir}' '${state_file}'"
  [ "${status}" -eq 2 ]
  [[ "${output}" == *"CHALLENGER_ERROR"* ]]
  [[ "${output}" == *"more than one element for the same commit"* ]]
  # State file is untouched.
  after=$(cat "${state_file}")
  [ "${before}" = "${after}" ]
}

@test "CHALLENGER_ERROR: a short sha and its full form for the same commit is also rejected" {
  before=$(cat "${state_file}")
  run bash -c "printf '[{\"sha\":\"${short_a}\",\"verdict\":\"CONFIRMED\"},{\"sha\":\"${sha_a}\",\"verdict\":\"REFUTED\",\"failure_scenario\":\"regressed\"}]' | '${SCRIPT}' '${repo_dir}' '${state_file}'"
  [ "${status}" -eq 2 ]
  [[ "${output}" == *"more than one element for the same commit"* ]]
  after=$(cat "${state_file}")
  [ "${before}" = "${after}" ]
}

@test "CHALLENGER_ERROR: REFUTED without a failure_scenario is rejected" {
  # The orchestrator's own rework has nothing to work from without it.
  run bash -c "printf '[{\"sha\":\"${sha_a}\",\"verdict\":\"REFUTED\"}]' | '${SCRIPT}' '${repo_dir}' '${state_file}'"
  [ "${status}" -eq 2 ]
  [[ "${output}" == *"no failure_scenario"* ]]
}

@test "CHALLENGER_ERROR: an unknown verdict is rejected" {
  run bash -c "printf '[{\"sha\":\"${sha_a}\",\"verdict\":\"MAYBE\"}]' | '${SCRIPT}' '${repo_dir}' '${state_file}'"
  [ "${status}" -eq 2 ]
  [[ "${output}" == *"expected CONFIRMED or REFUTED"* ]]
}

@test "CHALLENGER_ERROR: a sha this checkout cannot resolve is rejected" {
  run bash -c "printf '[{\"sha\":\"deadbeefdeadbeefdeadbeefdeadbeefdeadbeef\",\"verdict\":\"CONFIRMED\"}]' | '${SCRIPT}' '${repo_dir}' '${state_file}'"
  [ "${status}" -eq 2 ]
  [[ "${output}" == *"cannot resolve sha"* ]]
}

@test "CHALLENGER_ERROR: stdin that is not a JSON array, and an empty array" {
  run bash -c "printf '{\"sha\":\"x\"}' | '${SCRIPT}' '${repo_dir}' '${state_file}'"
  [ "${status}" -eq 2 ]
  [[ "${output}" == *"not a JSON array"* ]]

  run bash -c "printf '[]' | '${SCRIPT}' '${repo_dir}' '${state_file}'"
  [ "${status}" -eq 2 ]
  [[ "${output}" == *"empty"* ]]
}

@test "refreshes the top-level updated_at and never adds it (or phase) to a ledger row" {
  run bash -c "printf '[{\"sha\":\"${sha_a}\",\"verdict\":\"CONFIRMED\"}]' | '${SCRIPT}' '${repo_dir}' '${state_file}'"
  [ "${status}" -eq 0 ]
  [ "$(jq -r '.updated_at' "${state_file}")" != "null" ]
  # The row-pollution class: top-level fields written onto rows.
  [ "$(jq '[.ledger[] | select(has("updated_at") or has("phase"))] | length' "${state_file}")" -eq 0 ]
}

@test "multiple elements in one pass are all recorded" {
  run bash -c "printf '[{\"sha\":\"${sha_a}\",\"verdict\":\"CONFIRMED\"},{\"sha\":\"${sha_b}\",\"verdict\":\"REFUTED\",\"failure_scenario\":\"regression\"}]' | '${SCRIPT}' '${repo_dir}' '${state_file}'"
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"entries=2"* ]]

  # Row 222 lists both shas, so it gets both entries.
  [ "$(jq '.ledger[] | select(.comment_id==222) | .challenger | length' "${state_file}")" -eq 2 ]
  # Row 111 lists only sha_a.
  [ "$(jq '.ledger[] | select(.comment_id==111) | .challenger | length' "${state_file}")" -eq 1 ]
}

# --- strict commit-object identity --------------------------------------------

assert_strict_sha_error() { # candidate [diagnostic]
  local candidate="$1" diagnostic="${2:-cannot resolve sha}"
  local before="${BATS_TEST_TMPDIR}/before-object.json"
  local payload="${BATS_TEST_TMPDIR}/object-payload.json"
  cp "${state_file}" "${before}"
  jq -n --arg valid "${sha_b}" --arg bad "${candidate}" \
    '[{sha:$valid, verdict:"CONFIRMED"}, {sha:$bad, verdict:"CONFIRMED"}]' > "${payload}"
  run bash -c '"$1" "$2" "$3" < "$4"' _ "${SCRIPT}" "${repo_dir}" "${state_file}" "${payload}"
  [ "${status}" -eq 2 ] || { echo "accepted ${candidate}: ${output}"; false; }
  [[ "${output}" == *"CHALLENGER_ERROR=cannot resolve sha"* ]] || { echo "${output}"; false; }
  [[ "${output}" == *"${diagnostic}"* ]] || { echo "${output}"; false; }
  cmp "${before}" "${state_file}"
}

setup_mixed_object_collision() {
  collision_prefix="${sha_a:0:4}"
  collision_blob=$(strict_collision_blob "${repo_dir}" "${collision_prefix}")
  [ "$(git -C "${repo_dir}" --no-replace-objects cat-file -t "${collision_blob}")" = blob ]
  matches=$(git -C "${repo_dir}" rev-parse --disambiguate="${collision_prefix}")
  [[ "${matches}" == *"${sha_a}"* ]]
  [[ "${matches}" == *"${collision_blob}"* ]]
}

@test "strict identity: an incoming hex-shaped ref is rejected before any payload item is written" {
  setup_strict_object_fixtures "${repo_dir}" "${sha_a}"
  assert_strict_sha_error deadbeef
}

@test "strict identity: an incoming annotated tag ID is rejected rather than peeled" {
  setup_strict_object_fixtures "${repo_dir}" "${sha_a}"
  assert_strict_sha_error "${STRICT_TAG}"
}

@test "strict identity: an incoming blob ID remains rejected without partial writes" {
  setup_strict_object_fixtures "${repo_dir}" "${sha_a}"
  assert_strict_sha_error "${STRICT_BLOB}"
}

@test "strict identity: an incoming tree ID remains rejected without partial writes" {
  setup_strict_object_fixtures "${repo_dir}" "${sha_a}"
  assert_strict_sha_error "${STRICT_TREE}"
}

@test "strict identity: a missing object remains rejected without partial writes" {
  setup_strict_object_fixtures "${repo_dir}" "${sha_a}"
  assert_strict_sha_error "${STRICT_MISSING}"
}

@test "strict identity: a real mixed commit/blob prefix is rejected without type-hint selection" {
  setup_mixed_object_collision
  assert_strict_sha_error "${collision_prefix}"
}

@test "strict identity: core.disambiguate=commit cannot select a mixed commit/blob prefix" {
  setup_mixed_object_collision
  git -C "${repo_dir}" config core.disambiguate commit
  assert_strict_sha_error "${collision_prefix}"
}

@test "strict identity: diagnostics retain cannot resolve sha and explain the object failure" {
  setup_strict_object_fixtures "${repo_dir}" "${sha_a}"
  assert_strict_sha_error "${STRICT_BLOB}" "it is a blob"
  assert_strict_sha_error deadbeef "no object"
  assert_strict_sha_error "${STRICT_TAG}" "it is a tag"
  assert_strict_sha_error "${STRICT_TREE}" "it is a tree"
  assert_strict_sha_error "${STRICT_MISSING}" "no object"
  setup_mixed_object_collision
  assert_strict_sha_error "${collision_prefix}" "is ambiguous"
}

@test "strict identity: full and supported abbreviated IDs accept either case and persist canonical IDs" {
  short=$(git -C "${repo_dir}" rev-parse --short=4 "${sha_a}")
  for value in "${sha_a}" "${short}"; do
    for candidate in "${value}" "$(printf '%s' "${value}" | tr 'a-f' 'A-F')"; do
      run bash -c "printf '[{\"sha\":\"${candidate}\",\"verdict\":\"CONFIRMED\"}]' | '${SCRIPT}' '${repo_dir}' '${state_file}'"
      [ "${status}" -eq 0 ] || { echo "${candidate}: ${output}"; false; }
      [ "$(jq -r '.ledger[0].challenger[0].commit' "${state_file}")" = "${sha_a}" ]
      [ "$(jq '.ledger[0].challenger | length' "${state_file}")" -eq 1 ]
    done
  done
}

@test "strict identity: a conflicting hex ref cannot redirect a valid abbreviation" {
  git -C "${repo_dir}" branch "${short_a}" "${sha_b}"
  run bash -c "printf '[{\"sha\":\"${short_a}\",\"verdict\":\"CONFIRMED\"}]' | '${SCRIPT}' '${repo_dir}' '${state_file}'"
  [ "${status}" -eq 0 ] || { echo "${output}"; false; }
  [ "$(jq -r '.ledger[0].challenger[0].commit' "${state_file}")" = "${sha_a}" ]
  [ "$(jq -c '.ledger[2].challenger' "${state_file}")" = '"CONFIRMED"' ]
}

@test "strict identity: replacing a blob with a commit cannot authorize the blob ID" {
  setup_strict_object_fixtures "${repo_dir}" "${sha_a}"
  git -C "${repo_dir}" replace -f "${STRICT_BLOB}" "${sha_a}"
  [ "$(git -C "${repo_dir}" cat-file -t "${STRICT_BLOB}")" = commit ]
  jq --arg s "${STRICT_BLOB}" '.ledger += [{comment_id:444, commits:[$s]}]' \
    "${state_file}" > "${state_file}.tmp" && mv "${state_file}.tmp" "${state_file}"
  assert_strict_sha_error "${STRICT_BLOB}"
}

@test "strict identity: replacing a commit with a blob cannot deny its intrinsic commit ID" {
  setup_strict_object_fixtures "${repo_dir}" "${sha_a}"
  git -C "${repo_dir}" replace -f "${sha_a}" "${STRICT_BLOB}"
  [ "$(git -C "${repo_dir}" cat-file -t "${sha_a}")" = blob ]
  run bash -c "printf '[{\"sha\":\"${sha_a}\",\"verdict\":\"CONFIRMED\"}]' | '${SCRIPT}' '${repo_dir}' '${state_file}'"
  [ "${status}" -eq 0 ] || { echo "${output}"; false; }
  [ "$(jq -r '.ledger[0].challenger[0].commit' "${state_file}")" = "${sha_a}" ]
}

assert_history_cannot_authorize() { # ledger|extra candidate
  local source="$1" candidate="$2"
  jq -n --arg source "${source}" --arg s "${candidate}" \
    '{schema:4, ledger:[], extra_commits:[]}
     | if $source == "ledger" then .ledger = [{comment_id:111, commits:[$s]}]
       else .extra_commits = [{sha:$s, round:1, reason:"historical"}] end' > "${state_file}"
  cp "${state_file}" "${state_file}.before"
  run bash -c "printf '[{\"sha\":\"${sha_a}\",\"verdict\":\"CONFIRMED\"}]' | '${SCRIPT}' '${repo_dir}' '${state_file}'"
  [ "${status}" -eq 2 ] || { echo "${source} ${candidate}: ${output}"; false; }
  [[ "${output}" == *"no ledger row or extra_commits entry lists these challenged sha(s)"* ]]
  cmp "${state_file}.before" "${state_file}"
}

@test "strict identity: a historical ledger hex ref cannot receive its target's verdict" {
  setup_strict_object_fixtures "${repo_dir}" "${sha_a}"
  assert_history_cannot_authorize ledger deadbeef
}

@test "strict identity: a historical ledger tag ID cannot receive its target's verdict" {
  setup_strict_object_fixtures "${repo_dir}" "${sha_a}"
  assert_history_cannot_authorize ledger "${STRICT_TAG}"
}

@test "strict identity: a historical extra hex ref cannot receive its target's verdict" {
  setup_strict_object_fixtures "${repo_dir}" "${sha_a}"
  assert_history_cannot_authorize extra deadbeef
}

@test "strict identity: a historical extra tag ID cannot receive its target's verdict" {
  setup_strict_object_fixtures "${repo_dir}" "${sha_a}"
  assert_history_cannot_authorize extra "${STRICT_TAG}"
}

@test "strict identity: historical ledger refs and tags stay untouched beside a valid matching row" {
  setup_strict_object_fixtures "${repo_dir}" "${sha_a}"
  for candidate in deadbeef "${STRICT_TAG}"; do
    jq -n --arg s "${candidate}" --arg valid "${sha_a}" \
      '{schema:4, ledger:[{comment_id:111, commits:[$s]}, {comment_id:222, commits:[$valid]}]}' > "${state_file}"
    history=$(jq -c '.ledger[0]' "${state_file}")
    run bash -c "printf '[{\"sha\":\"${sha_a}\",\"verdict\":\"CONFIRMED\"}]' | '${SCRIPT}' '${repo_dir}' '${state_file}'"
    [ "${status}" -eq 0 ] || { echo "${candidate}: ${output}"; false; }
    [ "$(jq -c '.ledger[0]' "${state_file}")" = "${history}" ]
    [ "$(jq -r '.ledger[1].challenger[0].commit' "${state_file}")" = "${sha_a}" ]
  done
}

@test "strict identity: historical extra refs and tags do not collide with a valid ledger commit" {
  setup_strict_object_fixtures "${repo_dir}" "${sha_a}"
  for candidate in deadbeef "${STRICT_TAG}"; do
    jq -n --arg s "${candidate}" --arg valid "${sha_a}" \
      '{schema:4, ledger:[{comment_id:111, commits:[$valid]}],
        extra_commits:[{sha:$s, round:1, reason:"historical"}]}' > "${state_file}"
    history=$(jq -c '.extra_commits' "${state_file}")
    run bash -c "printf '[{\"sha\":\"${sha_a}\",\"verdict\":\"CONFIRMED\"}]' | '${SCRIPT}' '${repo_dir}' '${state_file}'"
    [ "${status}" -eq 0 ] || { echo "${candidate}: ${output}"; false; }
    [ "$(jq -c '.extra_commits' "${state_file}")" = "${history}" ]
    [ "$(jq -r '.ledger[0].challenger[0].commit' "${state_file}")" = "${sha_a}" ]
  done
}

@test "strict identity: historical extra refs and tags do not duplicate a valid extra commit" {
  setup_strict_object_fixtures "${repo_dir}" "${sha_a}"
  for candidate in deadbeef "${STRICT_TAG}"; do
    jq -n --arg s "${candidate}" --arg valid "${sha_a}" \
      '{schema:4, ledger:[], extra_commits:[{sha:$s, round:1, reason:"historical"},
        {sha:$valid, round:1, reason:"valid"}]}' > "${state_file}"
    history=$(jq -c '.extra_commits[0]' "${state_file}")
    run bash -c "printf '[{\"sha\":\"${sha_a}\",\"verdict\":\"CONFIRMED\"}]' | '${SCRIPT}' '${repo_dir}' '${state_file}'"
    [ "${status}" -eq 0 ] || { echo "${candidate}: ${output}"; false; }
    [ "$(jq -c '.extra_commits[0]' "${state_file}")" = "${history}" ]
    [ "$(jq -r '.extra_commits[1].challenger[0].commit' "${state_file}")" = "${sha_a}" ]
  done
}

@test "strict identity: unrelated unresolved and ambiguous history stays soft in ledger and extra" {
  setup_strict_object_fixtures "${repo_dir}" "${sha_a}"
  setup_mixed_object_collision
  git -C "${repo_dir}" config core.disambiguate commit
  jq -n --arg valid "${sha_b}" --arg missing "${STRICT_MISSING}" --arg ambiguous "${collision_prefix}" \
    --arg tag "${STRICT_TAG}" \
    '[$missing, $ambiguous, "deadbeef", $tag, "HEAD~99"] as $history
     | {schema:4, ledger:([{comment_id:111, commits:[$valid]}] +
         [$history[] | {commits:[.], challenger:[]}]),
        extra_commits:[$history[] | {sha:., round:1, reason:"historical", challenger:[]}]}' > "${state_file}"
  history=$(jq -c '{ledger:.ledger[1:], extra_commits}' "${state_file}")
  run bash -c "printf '[{\"sha\":\"${sha_b}\",\"verdict\":\"CONFIRMED\"}]' | '${SCRIPT}' '${repo_dir}' '${state_file}'"
  [ "${status}" -eq 0 ] || { echo "${output}"; false; }
  [ "$(jq -c '{ledger:.ledger[1:], extra_commits}' "${state_file}")" = "${history}" ]
  [ "$(jq -r '.ledger[0].challenger[0].commit' "${state_file}")" = "${sha_b}" ]
}

# --- extra_commits ---------------------------------------------------

@test "a sha matching an extra_commits entry (not any ledger row) appends to its own challenger array" {
  echo four > "${repo_dir}/f.txt"
  git -C "${repo_dir}" commit -q -am "bump plugin version"
  extra_sha=$(git -C "${repo_dir}" rev-parse HEAD)
  jq --arg s "${extra_sha}" '.extra_commits = [{sha: $s, round: 1, reason: "version bump"}]' \
    "${state_file}" > "${state_file}.tmp" && mv "${state_file}.tmp" "${state_file}"

  run bash -c "printf '[{\"sha\":\"${extra_sha}\",\"verdict\":\"CONFIRMED\",\"notes\":\"fine\"}]' | '${SCRIPT}' '${repo_dir}' '${state_file}'"
  [ "${status}" -eq 0 ]
  [[ "${output}" == "CHALLENGER_RECORDED entries=1 rows=0" ]]

  [ "$(jq '.extra_commits[0].challenger | length' "${state_file}")" -eq 1 ]
  [ "$(jq -r '.extra_commits[0].challenger[0].verdict' "${state_file}")" = "CONFIRMED" ]
  [ "$(jq -r '.extra_commits[0].challenger[0].commit' "${state_file}")" = "${extra_sha}" ]
  # No ledger row was touched.
  [ "$(jq '[.ledger[] | (.challenger // []) | if type=="array" then length else 1 end] | add' "${state_file}")" -eq 1 ]
}

@test "CHALLENGER_ERROR: a sha matching neither a ledger row nor an extra_commits entry" {
  echo four > "${repo_dir}/f.txt"
  git -C "${repo_dir}" commit -q -am "orphan commit"
  orphan=$(git -C "${repo_dir}" rev-parse HEAD)

  run bash -c "printf '[{\"sha\":\"${orphan}\",\"verdict\":\"CONFIRMED\"}]' | '${SCRIPT}' '${repo_dir}' '${state_file}'"
  [ "${status}" -eq 2 ]
  [[ "${output}" == *"no ledger row or extra_commits entry lists these challenged sha(s)"* ]]
  [[ "${output}" == *"${orphan}"* ]]
}

@test "CHALLENGER_ERROR: a sha matching both a ledger row and an extra_commits entry is rejected" {
  # This should never happen in practice -- record-extra-commit.sh refuses to record a sha already
  # on a ledger row -- but if the state file is corrupted this way anyway, it must fail loud.
  jq --arg s "${sha_a}" '.extra_commits = [{sha: $s, round: 1, reason: "duplicate bookkeeping"}]' \
    "${state_file}" > "${state_file}.tmp" && mv "${state_file}.tmp" "${state_file}"

  before=$(cat "${state_file}")
  run bash -c "printf '[{\"sha\":\"${sha_a}\",\"verdict\":\"CONFIRMED\"}]' | '${SCRIPT}' '${repo_dir}' '${state_file}'"
  [ "${status}" -eq 2 ]
  [[ "${output}" == *"match both a ledger row's commits and an extra_commits entry"* ]]
  after=$(cat "${state_file}")
  [ "${before}" = "${after}" ]
}

@test "CHALLENGER_ERROR: a non-array extra_commits is rejected, not silently read as empty" {
  jq '.extra_commits = "oops"' "${state_file}" > "${state_file}.tmp" && mv "${state_file}.tmp" "${state_file}"
  run bash -c "printf '[{\"sha\":\"${sha_a}\",\"verdict\":\"CONFIRMED\"}]' | '${SCRIPT}' '${repo_dir}' '${state_file}'"
  [ "${status}" -eq 2 ]
  [[ "${output}" == *"array-valued extra_commits"* ]]
}

@test "a state file with no extra_commits field is left without one after recording" {
  run bash -c "printf '[{\"sha\":\"${sha_a}\",\"verdict\":\"CONFIRMED\"}]' | '${SCRIPT}' '${repo_dir}' '${state_file}'"
  [ "${status}" -eq 0 ]
  [ "$(jq 'has("extra_commits")' "${state_file}")" = "false" ]
}

# --- state-file shape: read side and install side ------------------------------------
#
# The read-side cases below pin the step-0 guard: the non-array `extra_commits` case, the `ledger`
# half and the root shapes. The install-side case at the end of this block pins the install-time
# guard.

@test "CHALLENGER_ERROR: a non-array ledger is refused, not rewritten over" {
  # `.ledger = [ .ledger[]? | … ]` never errors on a non-array ledger: "PRECIOUS" and 7 iterate to
  # nothing and the reassignment writes `[]`, while the object iterates to its VALUES and writes
  # `[{"comment_id":111}]` with the key gone; both destroy the real value and report success.
  for led in '"PRECIOUS"' '7' '{"111":{"comment_id":111}}'; do
    jq -n --argjson l "${led}" '{schema:4, ledger:$l}' > "${state_file}"
    before="${BATS_TEST_TMPDIR}/before.json"
    cp "${state_file}" "${before}"
    run bash -c "printf '[{\"sha\":\"${sha_a}\",\"verdict\":\"CONFIRMED\",\"notes\":\"n\"}]' | '${SCRIPT}' '${repo_dir}' '${state_file}'"
    [ "${status}" -eq 2 ]
    [[ "${output}" == CHALLENGER_ERROR=* ]]
    [[ "${output}" == *"ledger array"* ]]
    cmp "${before}" "${state_file}"
  done
}

@test "CHALLENGER_ERROR: a missing ledger is refused, not fabricated as []" {
  # `required`, not `optional`: this script only ever runs mid-round against a state file that
  # provably already has a ledger, so a missing one means it was pointed at the wrong file.
  printf '{"schema":4}' > "${state_file}"
  before="${BATS_TEST_TMPDIR}/before.json"
  cp "${state_file}" "${before}"
  run bash -c "printf '[{\"sha\":\"${sha_a}\",\"verdict\":\"CONFIRMED\",\"notes\":\"n\"}]' | '${SCRIPT}' '${repo_dir}' '${state_file}'"
  [ "${status}" -eq 2 ]
  [[ "${output}" == CHALLENGER_ERROR=* ]]
  cmp "${before}" "${state_file}"
}

@test "CHALLENGER_ERROR: an empty file, a null root, a non-object root and two documents are refused" {
  # `jq empty` exits 0 on the first of these and a bare `jq -e` accepts the last, which is why the
  # predicate slurps and tests `length == 1`.
  for root in '' 'null' '[1,2]' '"s"' '{"schema":4,"ledger":[]} {"schema":4,"ledger":[]}'; do
    printf '%s' "${root}" > "${state_file}"
    before="${BATS_TEST_TMPDIR}/before.json"
    cp "${state_file}" "${before}"
    run bash -c "printf '[{\"sha\":\"${sha_a}\",\"verdict\":\"CONFIRMED\",\"notes\":\"n\"}]' | '${SCRIPT}' '${repo_dir}' '${state_file}'"
    [ "${status}" -eq 2 ]
    [[ "${output}" == CHALLENGER_ERROR=* ]]
    cmp "${before}" "${state_file}"
  done
}

@test "CHALLENGER_ERROR: an errored/empty producer cannot install -- the install-time guard" {
  # The install-side half. Stub jq so the FINAL write -- identified by
  # its `.updated_at = $now` filter, which appears at no other call site in this script -- exits 0
  # having produced nothing. That is what jq does on empty input, and the `if` around the write reads
  # it as success, so without this guard the 0-byte temp is `mv`d over the state file. Every other
  # jq call, including the step-0 guard and this very check, passes through to the real jq.
  setup_stub_path
  real_jq="$(command -v jq)"
  stub_bin jq <<EOF
#!/usr/bin/env bash
real_jq="${real_jq}"
for a in "\$@"; do
  case "\$a" in
    *'.updated_at = \$now'*) exit 0 ;;
  esac
done
exec "\${real_jq}" "\$@"
EOF
  before="${BATS_TEST_TMPDIR}/before.json"
  cp "${state_file}" "${before}"
  run bash -c "printf '[{\"sha\":\"${sha_a}\",\"verdict\":\"CONFIRMED\",\"notes\":\"n\"}]' | '${SCRIPT}' '${repo_dir}' '${state_file}'"
  [ "${status}" -eq 2 ]
  [[ "${output}" == CHALLENGER_ERROR=* ]]
  [[ "${output}" == *"invalid or empty state file"* ]]
  # The original must be untouched -- and specifically not a 0-byte file.
  cmp "${before}" "${state_file}"
  [ -s "${state_file}" ]
}

# --- typed payload strings ------------------------------------------------------------

@test "CHALLENGER_ERROR: a non-string failure_scenario on REFUTED is rejected" {
  # The append uses `--argjson payload`, so an unguarded object
  # here is not merely stringified -- it is persisted as an actual JSON object:
  #   .ledger[0].challenger == [{"commit":"…","verdict":"REFUTED","failure_scenario":{},"notes":"n"}]
  # SKILL.md Step 4's double-REFUTED pause reads every outstanding failure_scenario string out of that
  # array to show the user, so an object there degrades the one display the pause exists for.
  for fs in '{}' '[]' '["a"]' '123' 'true'; do
    before="${BATS_TEST_TMPDIR}/before.json"
    cp "${state_file}" "${before}"
    run bash -c "printf '[{\"sha\":\"${sha_a}\",\"verdict\":\"REFUTED\",\"failure_scenario\":${fs},\"notes\":\"n\"}]' | '${SCRIPT}' '${repo_dir}' '${state_file}'"
    [ "${status}" -eq 2 ]
    [[ "${output}" == CHALLENGER_ERROR=* ]]
    [[ "${output}" == *"has no failure_scenario"* ]]
    cmp "${before}" "${state_file}"
  done
}

@test "CHALLENGER_ERROR: a non-string sha says the type is wrong, not that it cannot be resolved" {
  for s in '{}' '[]' '123'; do
    run bash -c "printf '[{\"sha\":${s},\"verdict\":\"CONFIRMED\",\"notes\":\"n\"}]' | '${SCRIPT}' '${repo_dir}' '${state_file}'"
    [ "${status}" -eq 2 ]
    [[ "${output}" == *"'sha' must be a non-empty string"* ]]
    [[ "${output}" != *"cannot resolve sha"* ]]
  done
}

@test "a non-string verdict is rejected with an accurate message" {
  # The verdict is matched by a direct jq equality check on the
  # JSON value, not a shell `case` on a `jq -r` extraction, so a non-string verdict never reaches a
  # shell comparison at all -- it fails here.
  for v in '{}' '[]' '123' 'null'; do
    run bash -c "printf '[{\"sha\":\"${sha_a}\",\"verdict\":${v},\"notes\":\"n\"}]' | '${SCRIPT}' '${repo_dir}' '${state_file}'"
    [ "${status}" -eq 2 ]
    [[ "${output}" == *"expected CONFIRMED or REFUTED"* ]]
  done
}

@test "CHALLENGER_ERROR: a verdict with a trailing newline is rejected, not silently persisted raw (issue #97)" {
  # A command substitution strips ALL trailing newlines, so a `case` on
  # `$(… | jq -r '.verdict // empty')` would see "CONFIRMED\n" as plain "CONFIRMED", while
  # `--argjson payload` appends from the JSON value, newline intact.
  before="${BATS_TEST_TMPDIR}/before.json"
  cp "${state_file}" "${before}"
  payload="${BATS_TEST_TMPDIR}/payload.json"
  jq -n --arg sha "${sha_a}" '[{sha: $sha, verdict: "CONFIRMED\n", notes: "n"}]' > "${payload}"
  run bash -c "'${SCRIPT}' '${repo_dir}' '${state_file}' < '${payload}'"
  [ "${status}" -eq 2 ]
  [[ "${output}" == CHALLENGER_ERROR=* ]]
  [[ "${output}" == *"expected CONFIRMED or REFUTED"* ]]
  cmp "${before}" "${state_file}"
}

@test "CHALLENGER_ERROR: a non-string failure_scenario on CONFIRMED is rejected (round 2 finding)" {
  # The same raw-persist exposure the REFUTED test above pins, one `case` arm over.
  for fs in '{}' '[]' '["a"]' '123' 'true'; do
    before="${BATS_TEST_TMPDIR}/before.json"
    cp "${state_file}" "${before}"
    run bash -c "printf '[{\"sha\":\"${sha_a}\",\"verdict\":\"CONFIRMED\",\"failure_scenario\":${fs},\"notes\":\"n\"}]' | '${SCRIPT}' '${repo_dir}' '${state_file}'"
    [ "${status}" -eq 2 ]
    [[ "${output}" == CHALLENGER_ERROR=* ]]
    [[ "${output}" == *"CONFIRMED element for"*"non-string failure_scenario"* ]]
    cmp "${before}" "${state_file}"
  done
}

@test "a CONFIRMED failure_scenario stays legal when absent, null, or an empty string" {
  # review-challenger.md's Final message contract says "omit or leave empty when CONFIRMED" -- this
  # pins that the new guard does NOT reuse jq_nonempty_field, which would wrongly reject these.
  run bash -c "printf '[{\"sha\":\"${sha_a}\",\"verdict\":\"CONFIRMED\"}]' | '${SCRIPT}' '${repo_dir}' '${state_file}'"
  [ "${status}" -eq 0 ]

  run bash -c "printf '[{\"sha\":\"${sha_b}\",\"verdict\":\"CONFIRMED\",\"failure_scenario\":null}]' | '${SCRIPT}' '${repo_dir}' '${state_file}'"
  [ "${status}" -eq 0 ]

  echo four > "${repo_dir}/f.txt"
  git -C "${repo_dir}" commit -q -am "fourth commit for comment 333"
  jq --arg s "$(git -C "${repo_dir}" rev-parse HEAD)" '.ledger += [{comment_id: 444, round: 1, commits: [$s]}]' \
    "${state_file}" > "${state_file}.tmp" && mv "${state_file}.tmp" "${state_file}"
  sha_d=$(git -C "${repo_dir}" rev-parse HEAD)
  run bash -c "printf '[{\"sha\":\"${sha_d}\",\"verdict\":\"CONFIRMED\",\"failure_scenario\":\"\"}]' | '${SCRIPT}' '${repo_dir}' '${state_file}'"
  [ "${status}" -eq 0 ]
}

@test "CHALLENGER_ERROR: a non-string notes is rejected on both verdicts (round 2 finding)" {
  # notes has the identical raw-persist exposure as CONFIRMED's failure_scenario, on BOTH arms, and
  # unlike failure_scenario it also has a live reader (loop-summarizer.md reads it as prose).
  for n in '{}' '[]' '["also raw"]' '123' 'true'; do
    before="${BATS_TEST_TMPDIR}/before.json"
    cp "${state_file}" "${before}"
    run bash -c "printf '[{\"sha\":\"${sha_a}\",\"verdict\":\"CONFIRMED\",\"notes\":${n}}]' | '${SCRIPT}' '${repo_dir}' '${state_file}'"
    [ "${status}" -eq 2 ]
    [[ "${output}" == CHALLENGER_ERROR=* ]]
    [[ "${output}" == *"non-string notes"* ]]
    cmp "${before}" "${state_file}"

    before2="${BATS_TEST_TMPDIR}/before2.json"
    cp "${state_file}" "${before2}"
    run bash -c "printf '[{\"sha\":\"${sha_b}\",\"verdict\":\"REFUTED\",\"failure_scenario\":\"real\",\"notes\":${n}}]' | '${SCRIPT}' '${repo_dir}' '${state_file}'"
    [ "${status}" -eq 2 ]
    [[ "${output}" == CHALLENGER_ERROR=* ]]
    [[ "${output}" == *"non-string notes"* ]]
    cmp "${before2}" "${state_file}"
  done
}

@test "CHALLENGER_ERROR: a non-string failure_scenario on an extra_commits CONFIRMED element is rejected" {
  echo five > "${repo_dir}/f.txt"
  git -C "${repo_dir}" commit -q -am "bump plugin version"
  extra_sha=$(git -C "${repo_dir}" rev-parse HEAD)
  jq --arg s "${extra_sha}" '.extra_commits = [{sha: $s, round: 1, reason: "version bump"}]' \
    "${state_file}" > "${state_file}.tmp" && mv "${state_file}.tmp" "${state_file}"

  before="${BATS_TEST_TMPDIR}/before.json"
  cp "${state_file}" "${before}"
  run bash -c "printf '[{\"sha\":\"${extra_sha}\",\"verdict\":\"CONFIRMED\",\"failure_scenario\":{}}]' | '${SCRIPT}' '${repo_dir}' '${state_file}'"
  [ "${status}" -eq 2 ]
  [[ "${output}" == CHALLENGER_ERROR=* ]]
  [[ "${output}" == *"CONFIRMED element for"*"non-string failure_scenario"* ]]
  cmp "${before}" "${state_file}"
}

# --- the sha's text form -------------------------------------------------------------

@test "CHALLENGER_ERROR: a sha carrying a trailing newline is refused rather than spread into challenger[]" {
  # The ledger here ALREADY carries `<40-hex>\n`, so without the shape check the two raw values
  # would match each other and the newline would spread into `challenger[0].commit`.
  jq --arg s "${sha_a}" '.ledger = [.ledger[] | if .comment_id == 222 then .commits = [($s + "\n")] else . end]' \
    "${state_file}" > "${state_file}.tmp" && mv "${state_file}.tmp" "${state_file}"

  payload="${BATS_TEST_TMPDIR}/payload.json"
  jq -nc --arg s "${sha_a}" '[{sha: ($s + "\n"), verdict: "CONFIRMED"}]' > "${payload}"

  before="${BATS_TEST_TMPDIR}/before.json"
  cp "${state_file}" "${before}"

  run bash -c "'${SCRIPT}' '${repo_dir}' '${state_file}' < '${payload}'"
  [ "${status}" -eq 2 ]
  [[ "${output}" == CHALLENGER_ERROR=* ]]
  [[ "${output}" == *"4-40 hex characters"* ]]
  cmp "${before}" "${state_file}"

  # JSON form, not `jq -r` through a command substitution -- that strips the trailing newline and
  # the assertion would then hold vacuously.
  [ "$(jq -c '.ledger[] | select(.comment_id==222) | (.challenger // null)' "${state_file}")" = "null" ]
}

@test "re-running the same payload does not append the verdict twice" {
  # Every writer here is re-run on resume, and an append on each run turns one REFUTED into two,
  # which is exactly what the double-REFUTED pause in Step 4 counts. Identity is the whole entry,
  # so a genuinely different verdict for the same commit still appends -- the second half checks
  # that history is not lost to the dedup.
  same="printf '[{\"sha\":\"${sha_a}\",\"verdict\":\"REFUTED\",\"failure_scenario\":\"breaks an edge case\"}]' | '${SCRIPT}' '${repo_dir}' '${state_file}'"

  run bash -c "${same}"
  [ "${status}" -eq 0 ] || { echo "${output}"; false; }
  run bash -c "${same}"
  [ "${status}" -eq 0 ] || { echo "${output}"; false; }
  [ "$(jq '[.ledger[] | select(.comment_id == 111) | .challenger[]] | length' "${state_file}")" -eq 1 ]

  run bash -c "printf '[{\"sha\":\"${sha_a}\",\"verdict\":\"CONFIRMED\",\"notes\":\"reworked\"}]' | '${SCRIPT}' '${repo_dir}' '${state_file}'"
  [ "${status}" -eq 0 ] || { echo "${output}"; false; }
  [ "$(jq -c '[.ledger[] | select(.comment_id == 111) | .challenger[].verdict]' "${state_file}")" = '["REFUTED","CONFIRMED"]' ]
}

@test "an entry differing only in key order, or absent vs null, is the same entry" {
  # Identity is jq VALUE equality, not byte identity: `index` compares jq VALUES, so key order does
  # not matter, and each optional field is filled with `null` before comparing, so an absent
  # `notes` and an explicit `notes: null` are one entry. Swapping `index($a)` for a `tojson` string
  # comparison makes this test red.
  jq --arg s "${sha_a}" '.ledger = [{comment_id: 111, round: 1, commits: [$s],
        challenger: [{commit: $s, verdict: "CONFIRMED", failure_scenario: null, notes: null}]}]' \
    "${state_file}" > "${state_file}.t" && mv "${state_file}.t" "${state_file}"

  # Same entry, keys reordered, and the two optional fields simply absent.
  run bash -c "printf '[{\"verdict\":\"CONFIRMED\",\"sha\":\"${sha_a}\"}]' | '${SCRIPT}' '${repo_dir}' '${state_file}'"
  [ "${status}" -eq 0 ] || { echo "${output}"; false; }
  [ "$(jq '.ledger[0].challenger | length' "${state_file}")" -eq 1 ]
}

@test "an EXISTING entry missing the optional keys is still the same entry" {
  # The other direction of the normalization. `$add` always carries `failure_scenario` and
  # `notes`, filled with null when absent; a stored entry may carry neither, and without the same
  # normalization on the stored side `index` finds no match and appends a second copy of the same
  # verdict. On a REFUTED that is a false double-REFUTED -- the pause this dedup exists to keep
  # honest.
  #
  # The previous test covers absent-in-the-PAYLOAD; this one covers absent-in-the-STATE.
  jq --arg s "${sha_a}" '.ledger = [{comment_id: 111, round: 1, commits: [$s],
        challenger: [{commit: $s, verdict: "CONFIRMED", failure_scenario: null}]}]' \
    "${state_file}" > "${state_file}.t" && mv "${state_file}.t" "${state_file}"

  run bash -c "printf '[{\"sha\":\"${sha_a}\",\"verdict\":\"CONFIRMED\"}]' | '${SCRIPT}' '${repo_dir}' '${state_file}'"
  [ "${status}" -eq 0 ] || { echo "${output}"; false; }
  [ "$(jq '.ledger[0].challenger | length' "${state_file}")" -eq 1 ]
  # ...and the existing entry is left exactly as it was: this normalizes the COMPARISON, not the
  # stored value, so an old row is never silently rewritten.
  [ "$(jq -c '.ledger[0].challenger[0] | has("notes")' "${state_file}")" = "false" ]
}

@test "an extra_commits entry missing the optional keys is the same entry too" {
  # The `extra_commits` branch compares the same way and had the same asymmetry.
  echo four > "${repo_dir}/f.txt"
  git -C "${repo_dir}" commit -q -am "bump plugin version"
  extra_sha=$(git -C "${repo_dir}" rev-parse HEAD)
  jq --arg s "${extra_sha}" '.ledger = [] | .extra_commits = [{sha: $s, round: 1,
        reason: "a version bump", challenger: [{commit: $s, verdict: "CONFIRMED"}]}]' \
    "${state_file}" > "${state_file}.t" && mv "${state_file}.t" "${state_file}"

  run bash -c "printf '[{\"sha\":\"${extra_sha}\",\"verdict\":\"CONFIRMED\"}]' | '${SCRIPT}' '${repo_dir}' '${state_file}'"
  [ "${status}" -eq 0 ] || { echo "${output}"; false; }
  [ "$(jq '.extra_commits[0].challenger | length' "${state_file}")" -eq 1 ]
}
