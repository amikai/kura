#!/usr/bin/env bats
# Tests for lib.sh -- the shared input-validation predicates.
#
# These helpers are the one place the loop's two easy-to-repeat jq mistakes are encoded, so they
# are tested directly rather than only through their callers: a caller test proves one script
# refuses one shape, while these prove the predicate itself covers every shape, including the ones
# no current caller happens to hit.
#
# Each helper prints nothing and only returns 0/1, so every assertion here is on the exit status.
# `run` is used rather than a bare call so a non-zero status does not abort the test.

load 'test_helper'

LIB="${BATS_TEST_DIRNAME}/../lib.sh"

setup() {
  # shellcheck source=../lib.sh
  . "${LIB}"
  state_file="${BATS_TEST_TMPDIR}/state.json"
}

# --- resolve_commit_object --------------------------------------------------------------------

setup_object_repo() {
  object_repo="${BATS_TEST_TMPDIR}/objects"
  git init -q "${object_repo}"
  git -C "${object_repo}" -c user.name=Test -c user.email=test@example.com commit --allow-empty -qm base
  commit=$(git -C "${object_repo}" rev-parse HEAD)
}

@test "resolve_commit_object accepts full and unique abbreviated IDs in either hex case" {
  setup_object_repo
  short=$(git -C "${object_repo}" rev-parse --short=4 "${commit}")
  for value in "${commit}" "${short}"; do
    for candidate in "${value}" "$(printf '%s' "${value}" | tr 'a-f' 'A-F')"; do
      resolve_commit_object "${object_repo}" "${candidate}"
      [ "${RESOLVED_SHA}" = "${commit}" ]
      [ "${OBJECT_MATCHES}" = "${commit}" ]
      [ "${OBJECT_MATCH_COUNT}" -eq 1 ]
      [ -z "${OBJECT_ERROR}" ]
    done
  done
  run resolve_commit_object "${object_repo}" "${commit}"
  [ "${status}" -eq 0 ]
  [ -z "${output}" ]
}

@test "resolve_commit_object returns without exiting and clears prior results on invalid input" {
  setup_object_repo
  for value in '' abc HEAD 'HEAD~1' " ${commit}" "${commit} " "${commit}"$'\n' "${commit}"$'\t' "${commit}a"; do
    resolve_commit_object "${object_repo}" "${commit}"
    if resolve_commit_object "${object_repo}" "${value}"; then
      echo "accepted invalid object ID: ${value}"
      false
    fi
    [ -z "${RESOLVED_SHA}" ]
    [ -z "${OBJECT_MATCHES}" ]
    [ "${OBJECT_MATCH_COUNT}" -eq 0 ]
    [[ "${OBJECT_ERROR}" == *"4-40 hex"* ]]
  done
  run resolve_commit_object "${object_repo}" HEAD
  [ "${status}" -eq 1 ]
  [ -z "${output}" ]
}

@test "resolve_commit_object chooses object identity over a conflicting hex ref" {
  setup_object_repo
  short=$(git -C "${object_repo}" rev-parse --short=8 "${commit}")
  git -C "${object_repo}" -c user.name=Test -c user.email=test@example.com commit --allow-empty -qm other
  git -C "${object_repo}" branch "${short}" HEAD
  resolve_commit_object "${object_repo}" "${short}"
  [ "${RESOLVED_SHA}" = "${commit}" ]
}

@test "resolve_commit_object checks intrinsic type even when a commit is replaced by a blob" {
  setup_object_repo
  blob=$(printf 'replacement' | git -C "${object_repo}" hash-object -w --stdin)
  git -C "${object_repo}" replace -f "${commit}" "${blob}"
  [ "$(git -C "${object_repo}" cat-file -t "${commit}")" = blob ]
  resolve_commit_object "${object_repo}" "${commit}"
  [ "${RESOLVED_SHA}" = "${commit}" ]
}

@test "resolve_commit_object fails closed on lookup or intrinsic type read errors" {
  setup_object_repo
  real_git=$(command -v git)
  cat > "${BATS_TEST_TMPDIR}/fake-git" <<'SH'
#!/usr/bin/env bash
for arg in "$@"; do
  case "${arg}" in
    --disambiguate=*)
      if [ "${FAIL_READ}" = lookup ]; then printf '%s\n' "${COMMIT}"; exit 9; fi ;;
    cat-file) exit 9 ;;
  esac
done
exec "${REAL_GIT}" "$@"
SH
  chmod +x "${BATS_TEST_TMPDIR}/fake-git"
  for mode in lookup type; do
    if GIT_BIN="${BATS_TEST_TMPDIR}/fake-git" REAL_GIT="${real_git}" COMMIT="${commit}" FAIL_READ="${mode}" \
      resolve_commit_object "${object_repo}" "${commit}"; then
      echo "accepted failed ${mode} read"
      false
    fi
    [ -z "${RESOLVED_SHA}" ]
    if [ "${mode}" = lookup ]; then
      [[ "${OBJECT_ERROR}" == *"could not look up"* ]]
      [ "${OBJECT_MATCH_COUNT}" -eq 0 ]
    else
      [[ "${OBJECT_ERROR}" == *"cannot be read"* ]]
      [ "${OBJECT_MATCH_COUNT}" -eq 1 ]
    fi
  done
}

@test "strict recorder and push-stack object discovery is defined only in lib.sh" {
  for file in record-commits.sh record-extra-commit.sh record-challenger.sh pushable-stack.sh; do
    run grep -E '^[[:space:]]*[^#[:space:]].*(rev-parse.*--disambiguate|cat-file -t)' "${BATS_TEST_DIRNAME}/../${file}"
    [ "${status}" -eq 1 ]
    run grep -E '^[^#]*resolve_commit_object ' "${BATS_TEST_DIRNAME}/../${file}"
    [ "${status}" -eq 0 ]
  done
}

# --- JQ_NONEMPTY / jq_nonempty_field ------------------------------------------------------------

@test "JQ_NONEMPTY is usable inline and ends in a semicolon so concatenation needs no separator" {
  [[ "${JQ_NONEMPTY}" == *";" ]]
  run jq -n -e "${JQ_NONEMPTY} nonempty(\"x\")"
  [ "${status}" -eq 0 ]
}

@test "jq_nonempty_field accepts a non-empty string" {
  run jq_nonempty_field '{"reason":"bumped the plugin version"}' reason
  [ "${status}" -eq 0 ]
}

@test "jq_nonempty_field rejects an empty string" {
  run jq_nonempty_field '{"reason":""}' reason
  [ "${status}" -ne 0 ]
}

@test "jq_nonempty_field rejects an object -- the defect this predicate exists for" {
  # `jq -r '.reason // empty'` hands the shell the two-character text `{}`, which passes
  # `[ -n "${reason}" ]`. Testing the type in jq is the only place the distinction survives.
  run jq_nonempty_field '{"reason":{}}' reason
  [ "${status}" -ne 0 ]
}

@test "jq_nonempty_field rejects an empty array and a populated one alike" {
  run jq_nonempty_field '{"reason":[]}' reason
  [ "${status}" -ne 0 ]
  run jq_nonempty_field '{"reason":["a"]}' reason
  [ "${status}" -ne 0 ]
}

@test "jq_nonempty_field rejects a number, a boolean and an explicit null" {
  for v in 123 true false null; do
    run jq_nonempty_field "{\"reason\":${v}}" reason
    [ "${status}" -ne 0 ]
  done
}

@test "jq_nonempty_field rejects an absent field" {
  run jq_nonempty_field '{}' reason
  [ "${status}" -ne 0 ]
}

@test "jq_nonempty_field rejects a payload that is not an object at all" {
  # Slurped, so `length == 1 and (.[0] | type == "object")` rejects every one of these before
  # `.[0][$f]` is ever indexed -- `and` short-circuits, so none of these reach a jq type error.
  run jq_nonempty_field '[1,2]' reason
  [ "${status}" -ne 0 ]
  run jq_nonempty_field '"just a string"' reason
  [ "${status}" -ne 0 ]
  run jq_nonempty_field 'null' reason
  [ "${status}" -ne 0 ]
}

@test "jq_nonempty_field rejects unparseable input" {
  run jq_nonempty_field 'not json at all' reason
  [ "${status}" -ne 0 ]
}

@test "jq_nonempty_field rejects two concatenated JSON documents, which a bare jq -e accepts" {
  # A bare `jq -e` takes its exit status from the LAST document alone, so all three of these would
  # pass an unslurped `jq -e --arg f "$2" "${JQ_NONEMPTY} nonempty(.[\$f])"`. Slurping and requiring
  # `length == 1` is what rejects them -- the property enforced is document COUNT, not "the mixed
  # type case": the third row here has TWO individually-valid documents and is still rejected.
  run jq_nonempty_field '{"reason":{}} {"reason":"ok"}' reason
  [ "${status}" -ne 0 ]
  run jq_nonempty_field '{"reason":"ok"} {"reason":{}}' reason
  [ "${status}" -ne 0 ]
  run jq_nonempty_field '{"reason":"ok"} {"reason":"ok"}' reason
  [ "${status}" -ne 0 ]
}

@test "jq_nonempty_field prints nothing on either outcome -- the caller owns the message" {
  run jq_nonempty_field '{"reason":"ok"}' reason
  [ -z "${output}" ]
  run jq_nonempty_field '{"reason":{}}' reason
  [ -z "${output}" ]
}

# --- JQ_ABSENT_NULL_OR_STRING / jq_absent_null_or_string_field ----------------------------------

@test "JQ_ABSENT_NULL_OR_STRING is usable inline and ends in a semicolon so concatenation needs no separator" {
  [[ "${JQ_ABSENT_NULL_OR_STRING}" == *";" ]]
  run jq -n -e "${JQ_ABSENT_NULL_OR_STRING} absent_null_or_string(\"x\")"
  [ "${status}" -eq 0 ]
}

@test "jq_absent_null_or_string_field accepts an absent field, null, and any string" {
  run jq_absent_null_or_string_field '{}' reason
  [ "${status}" -eq 0 ]
  run jq_absent_null_or_string_field '{"reason":null}' reason
  [ "${status}" -eq 0 ]
  run jq_absent_null_or_string_field '{"reason":""}' reason
  [ "${status}" -eq 0 ]
  run jq_absent_null_or_string_field '{"reason":"bumped the plugin version"}' reason
  [ "${status}" -eq 0 ]
}

@test "jq_absent_null_or_string_field rejects an object, an array, a number and a boolean" {
  for v in '{}' '[]' '["a"]' '123' 'true'; do
    run jq_absent_null_or_string_field "{\"reason\":${v}}" reason
    [ "${status}" -ne 0 ]
  done
}

@test "jq_absent_null_or_string_field rejects a payload that is not an object at all" {
  run jq_absent_null_or_string_field '[1,2]' reason
  [ "${status}" -ne 0 ]
  run jq_absent_null_or_string_field '"just a string"' reason
  [ "${status}" -ne 0 ]
  # A `null` root is the one payload that indexes without a jq type error (`null | .reason` is
  # `null`, which the field-level check would otherwise accept) -- the slurped `length == 1 and
  # (.[0] | type == "object")` guard is what rejects it here instead.
  run jq_absent_null_or_string_field 'null' reason
  [ "${status}" -ne 0 ]
}

@test "jq_absent_null_or_string_field rejects unparseable input" {
  run jq_absent_null_or_string_field 'not json at all' reason
  [ "${status}" -ne 0 ]
}

@test "jq_absent_null_or_string_field rejects two concatenated JSON documents" {
  # This helper was already slurped before this round -- passes on both sides. A regression guard
  # against future un-slurping, not the failing test the sibling jq_nonempty_field test above is.
  run jq_absent_null_or_string_field '{"reason":{}} {"reason":"ok"}' reason
  [ "${status}" -ne 0 ]
  run jq_absent_null_or_string_field '{"reason":"ok"} {"reason":{}}' reason
  [ "${status}" -ne 0 ]
  run jq_absent_null_or_string_field '{"reason":"ok"} {"reason":"ok"}' reason
  [ "${status}" -ne 0 ]
}

@test "jq_absent_null_or_string_field prints nothing on either outcome -- the caller owns the message" {
  run jq_absent_null_or_string_field '{"reason":"ok"}' reason
  [ -z "${output}" ]
  run jq_absent_null_or_string_field '{"reason":{}}' reason
  [ -z "${output}" ]
}

# --- state_shape_ok: the root-object half -------------------------------------------------------

@test "state_shape_ok accepts a single JSON object" {
  printf '{"round":1}' > "${state_file}"
  run state_shape_ok "${state_file}"
  [ "${status}" -eq 0 ]
}

@test "state_shape_ok rejects an empty file -- the shape jq empty exits 0 on" {
  # `jq empty` on a 0-byte file exits 0. That is the guard which blessed an empty temp and
  # installed it as this loop's own state file; `-s` (length == 1) is what actually rejects it.
  : > "${state_file}"
  run state_shape_ok "${state_file}"
  [ "${status}" -ne 0 ]
  run jq empty "${state_file}"
  [ "${status}" -eq 0 ]
}

@test "state_shape_ok rejects a JSON null root" {
  printf 'null' > "${state_file}"
  run state_shape_ok "${state_file}"
  [ "${status}" -ne 0 ]
}

@test "state_shape_ok rejects a non-object root: array, string, number, boolean" {
  for root in '[1,2]' '"s"' '42' 'true'; do
    printf '%s' "${root}" > "${state_file}"
    run state_shape_ok "${state_file}"
    [ "${status}" -ne 0 ]
  done
}

@test "state_shape_ok rejects two concatenated JSON documents, which a bare jq -e accepts" {
  # A bare `jq -e` reflects only the LAST document's truthiness, so `{} {}` passes it. `-s` sees
  # length 2 and refuses -- this is why the predicate slurps.
  printf '{} {}' > "${state_file}"
  run state_shape_ok "${state_file}"
  [ "${status}" -ne 0 ]
  run jq -e 'type == "object"' "${state_file}"
  [ "${status}" -eq 0 ]
}

@test "state_shape_ok rejects truncated JSON" {
  printf '{"phase": ' > "${state_file}"
  run state_shape_ok "${state_file}"
  [ "${status}" -ne 0 ]
}

# --- state_shape_ok: the field modes ------------------------------------------------------------

@test "state_shape_ok ledger=required accepts an array ledger" {
  printf '{"ledger":[]}' > "${state_file}"
  run state_shape_ok "${state_file}" required
  [ "${status}" -eq 0 ]
}

@test "state_shape_ok rejects a string, number and object ledger under BOTH modes" {
  # `.ledger[]?` yields zero items for `"oops"` and `7`, so an unguarded `.ledger = [ ... ]` would
  # write `[]` over the real value; `{"9":{"comment_id":9}}` instead yields its own VALUES,
  # `[{"comment_id":9}]`, dropping the key while still reporting success. `optional` relaxes only
  # presence, never type -- this is the half that destroys data, so no mode may let it through.
  for led in '"oops"' '7' '{"9":{"comment_id":9}}'; do
    printf '{"ledger":%s}' "${led}" > "${state_file}"
    run state_shape_ok "${state_file}" required
    [ "${status}" -ne 0 ]
    run state_shape_ok "${state_file}" optional
    [ "${status}" -ne 0 ]
  done
}

@test "state_shape_ok ledger=required rejects a missing ledger; optional and false accept it" {
  # The distinction is whether the caller may CREATE the field, not how strict it is: seed-round.sh
  # writes the first round's ledger, so it must not be refused for not having one yet.
  printf '{"round":1}' > "${state_file}"
  run state_shape_ok "${state_file}" required
  [ "${status}" -ne 0 ]
  run state_shape_ok "${state_file}" optional
  [ "${status}" -eq 0 ]
  run state_shape_ok "${state_file}"
  [ "${status}" -eq 0 ]
}

@test "state_shape_ok ledger=optional accepts an explicit null ledger" {
  printf '{"ledger":null}' > "${state_file}"
  run state_shape_ok "${state_file}" optional
  [ "${status}" -eq 0 ]
  run state_shape_ok "${state_file}" required
  [ "${status}" -ne 0 ]
}

@test "state_shape_ok extra_commits=optional accepts an array, an absent key and null" {
  for extra in ',"extra_commits":[]' '' ',"extra_commits":null'; do
    printf '{"ledger":[]%s}' "${extra}" > "${state_file}"
    run state_shape_ok "${state_file}" required optional
    [ "${status}" -eq 0 ]
  done
}

@test "state_shape_ok extra_commits=optional rejects a string and an object" {
  for extra in '"oops"' '{"sha":"x"}'; do
    printf '{"ledger":[],"extra_commits":%s}' "${extra}" > "${state_file}"
    run state_shape_ok "${state_file}" required optional
    [ "${status}" -ne 0 ]
  done
}

@test "state_shape_ok processed_reviews=required accepts an array, rejects a string, number and object under BOTH modes" {
  # Mirrors the extra_commits cases above: `.processed_reviews[]?` on an object yields the object's
  # VALUES rather than erroring, so an entry-count check over it can read a plausible count while
  # the type is wrong -- the exact exposure this mode closes.
  printf '{"ledger":[],"processed_reviews":[]}' > "${state_file}"
  run state_shape_ok "${state_file}" required optional required
  [ "${status}" -eq 0 ]

  for pr in '"oops"' '7' '{"saved":{"round":3}}'; do
    printf '{"ledger":[],"processed_reviews":%s}' "${pr}" > "${state_file}"
    run state_shape_ok "${state_file}" required optional required
    [ "${status}" -ne 0 ]
    run state_shape_ok "${state_file}" required optional optional
    [ "${status}" -ne 0 ]
  done
}

@test "state_shape_ok processed_reviews=required rejects a missing field; optional and false accept it" {
  # seed-round.sh CREATES processed_reviews on a first round, so it must not be refused for not
  # having one yet -- the same distinction ledger already draws.
  printf '{"ledger":[]}' > "${state_file}"
  run state_shape_ok "${state_file}" required false required
  [ "${status}" -ne 0 ]
  run state_shape_ok "${state_file}" required false optional
  [ "${status}" -eq 0 ]
  run state_shape_ok "${state_file}" required false
  [ "${status}" -eq 0 ]
}

@test "state_shape_ok processed_reviews=optional accepts an explicit null" {
  printf '{"ledger":[],"processed_reviews":null}' > "${state_file}"
  run state_shape_ok "${state_file}" required false optional
  [ "${status}" -eq 0 ]
  run state_shape_ok "${state_file}" required false required
  [ "${status}" -ne 0 ]
}

@test "state_shape_ok fails closed on an unrecognized mode instead of skipping the check" {
  # A typo'd mode must never read as "don't check". It returns non-zero without testing anything, so
  # the caller's guard refuses rather than silently disabling itself.
  printf '{"ledger":[]}' > "${state_file}"
  run state_shape_ok "${state_file}" true
  [ "${status}" -ne 0 ]
  run state_shape_ok "${state_file}" REQUIRED
  [ "${status}" -ne 0 ]
  run state_shape_ok "${state_file}" required nonsense
  [ "${status}" -ne 0 ]
  run state_shape_ok "${state_file}" required false nonsense
  [ "${status}" -ne 0 ]
  # The fifth positional too.
  run state_shape_ok "${state_file}" required false false nonsense
  [ "${status}" -ne 0 ]
}

# --- state_shape_ok: the stdin form -------------------------------------------------------------

@test "state_shape_ok reads the candidate from stdin when given -" {
  run bash -c ". '${LIB}'; printf '{\"ledger\":[]}' | state_shape_ok - required"
  [ "${status}" -eq 0 ]
}

@test "state_shape_ok on stdin rejects empty input -- the produced-temp case" {
  # The install-time half: a producer that exits 0 having written nothing must not
  # reach the destination. Same predicate as the file form, so the pair cannot drift.
  run bash -c ". '${LIB}'; printf '' | state_shape_ok -"
  [ "${status}" -ne 0 ]
}

@test "state_shape_ok prints nothing on either outcome -- the caller owns the message" {
  printf '{"ledger":[]}' > "${state_file}"
  run state_shape_ok "${state_file}" required
  [ -z "${output}" ]
  printf 'null' > "${state_file}"
  run state_shape_ok "${state_file}" required
  [ -z "${output}" ]
}

# --- the predicate really is shared -------------------------------------------------------------

@test "no script defines its own nonempty or absent_null_or_string predicate -- lib.sh is the only definition" {
  # The rule this file exists to keep: one correct `def nonempty` lives in lib.sh, while a sibling
  # that hand-rolls `jq -r` plus a shell test drifts. If a script
  # redefines either shared predicate locally, the two can drift and this catches that.
  run grep -l 'def nonempty(\|def absent_null_or_string(' "${BATS_TEST_DIRNAME}"/../*.sh
  [ "${status}" -eq 0 ]
  [ "$(printf '%s\n' "${output}" | wc -l | tr -d ' ')" -eq 1 ]
  [[ "${output}" == */lib.sh ]]
}

@test "no script spells the root-shape predicate out itself -- lib.sh is the only implementation" {
  # The companion to the nonempty contract above. A copy of the `jq -e -s 'length == 1 and …'`
  # expression in a script could be tightened or relaxed alone, and the result would be a state
  # file one writer touches and another refuses. Comments may still
  # DESCRIBE the predicate; only code lines are checked.
  offenders=""
  for f in "${BATS_TEST_DIRNAME}"/../*.sh; do
    case "${f}" in */lib.sh) continue ;; esac
    if grep -v '^[[:space:]]*#' "${f}" | grep -q 'length == 1 and'; then
      offenders="${offenders} $(basename "${f}")"
    fi
  done
  [ -z "${offenders}" ] || { echo "scripts still inlining the root-shape predicate:${offenders}"; false; }
}

@test "every script that guards a state file sources lib.sh exactly once" {
  # A second copy of the source line is as much a drift risk as a second copy of the predicate: the
  # two could end up resolving different paths.
  #
  # The token list below is hand-maintained, not derived from lib.sh -- a new helper needs its own
  # name and/or constant added here, or a script using only that helper is silently skipped by
  # this loop.
  for f in "${BATS_TEST_DIRNAME}"/../*.sh; do
    case "${f}" in */lib.sh) continue ;; esac
    # Naming a helper in a full-line comment is not using it.
    uses=$(grep -cE '^[^#]*(resolve_commit_object|state_shape_ok|github_owner_ok|github_repo_ok|jq_nonempty_field|JQ_NONEMPTY|jq_absent_null_or_string_field|JQ_ABSENT_NULL_OR_STRING)' "${f}" || true)
    sources=$(grep -c '^\. "${script_dir}/lib.sh"' "${f}" || true)
    if [ "${uses}" -gt 0 ]; then
      [ "${sources}" -eq 1 ] || { echo "$(basename "${f}"): uses lib.sh helpers but sources it ${sources} time(s)"; false; }
    fi
  done
}

@test "GitHub owner and repo predicates reject encoded separators controls and dot paths" {
  . "${LIB}"
  for value in o charliie-dev; do github_owner_ok "${value}"; done
  for value in r .github repo_name repo.with-dots; do github_repo_ok "${value}"; done
  for value in '%evil' 'bad\name' '.' '..' 'o/evil' $'o\ncontrol' '-leading' 'trailing-' 'double--hyphen' 'evil@github.com'; do
    if github_owner_ok "${value}"; then echo "owner accepted: ${value}"; false; fi
  done
  for value in '%evil' 'bad\name' '.' '..' '...' 'r/evil' $'r\tcontrol' 'extra?path' 'evil#fragment'; do
    if github_repo_ok "${value}"; then echo "repo accepted: ${value}"; false; fi
  done
}

@test "english: refuses a code point from each CJK block and accepts English symbols" {
  local cp
  for cp in 3105 31A0 31C0 3190 3220 32A3 338F 2FF0 FE10 FE30 FE50; do
    run jq -en "${JQ_ENGLISH} english(\"x \\u${cp} y\")"
    [ "${status}" -ne 0 ] || { echo "U+${cp} passed the english check"; false; }
  done
  run jq -en "${JQ_ENGLISH}"' english("Fixed in `lib.sh` -- 100% ok! — → é ˇ ˙")'
  [ "${status}" -eq 0 ] || { echo "${output}"; false; }
}
