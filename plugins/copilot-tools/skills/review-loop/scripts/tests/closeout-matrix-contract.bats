#!/usr/bin/env bats
# Static contract checks pinning references/closeout-matrix.md's two dimension tables (`source`,
# `verdict`) against what the scripts actually write and accept -- the same shape as
# role-boundary-contract.bats and line-xref-contract.bats, which pin SKILL.md's prose against the
# code the same way (see this repo's CLAUDE.md and closeout-matrix.md's own §5).
#
# Why static rather than behavioural: the drift this guards against is a documentation gap, not a
# runtime failure -- a script accepting an eighth `verdict` value tomorrow would work fine at
# runtime and simply have no row in the matrix, which is exactly the silent drift the matrix's own
# commissioning brief was written to prevent ("the point is that adding a seventh verdict later
# forces the matrix to grow with it"). There is no behaviour to run; there is prose to compare
# against code, so this stays a text/text comparison, same as its two siblings.
#
# Both directions are checked, for both dimensions, because either one alone misses half the drift
# this file exists to catch: a code-side addition with no matrix row (the case the commissioning
# brief names explicitly), and a matrix row for a value the code no longer accepts (stale
# documentation, the opposite failure).

# For `refute` only. This file has no `setup()` and needs none of the helper's stub-path or
# git-redirect machinery; `load` just brings the function definitions into scope.
load 'test_helper'

SKILL_DIR="${BATS_TEST_DIRNAME}/../.."
SCRIPTS_DIR="${SKILL_DIR}/scripts"
MATRIX="${SKILL_DIR}/references/closeout-matrix.md"
EXTRACT="${BATS_TEST_DIRNAME}/lib/extract_matrix_dims.py"
EXTRACT_PAIRS="${BATS_TEST_DIRNAME}/lib/extract_matrix_pairs.py"

# --- Code-side extraction ------------------------------------------------------------------------
#
# `verdict`: seed-round.sh's Validation 1 switch (`.verdict == "<value>"`) is the closed vocabulary
# -- anything not matched there is a hard `SEED_ERROR=unknown verdict …` (see that file's own final
# `else` arm). A grep on the `.verdict == "…"` shape reads that switch without needing jq or a
# running seed-round.sh: every arm is written exactly this way, including the three-way `or` arm for
# accept/refine/ci-fix, so one grep catches all three names on that one line too.
#
# SCOPED to Validation 1's own block, not the whole file, because the file tests `.verdict` elsewhere
# for other reasons -- Validation 3 checks `.verdict == "ci-fix"` on a row claiming `source: "ci"`.
# Unscoped, this extractor reported that as a value "the switch accepts", so it was measuring
# something other than what its own comment claims, and a verdict deleted from the switch but still
# named by another validation would keep reading as accepted.
extract_code_verdict_block() {
  awk '/^# --- Validation 1:/{f=1} /^# --- Validation 2:/{f=0} f' "${1:-${SCRIPTS_DIR}/seed-round.sh}"
}

extract_code_verdicts() {
  extract_code_verdict_block "$@" \
    | grep -oE '\.verdict == "[a-zA-Z-]+"' \
    | sed -E 's/.*"([a-zA-Z-]+)"/\1/' | sort -u
}

# `source`: two writers between them cover the whole vocabulary. seed-round.sh's own derivation
# ternary (`seed-round.sh`'s "source is derived here" comment) is the only place a row's `source`
# is actually assigned, and its literal branches ARE the vocabulary. reply-resolve.sh's `case … in
# the OTHER end (a source with no thread), not a second vocabulary.
#
# Bounded by the ternary's own delimiters -- its opening `source: ( if` line through its closing
# `end ),` -- rather than by `grep -A4`, which happened to span exactly the five lines the ternary
# occupies today and had zero margin: one more `elif` branch would push the `else` arm out of range.
# And the values come from a generic `(then|else) "<literal>"` match rather than a hardcoded list of
# the four known ones. Both matter for the same reason: this contract exists to catch a code-side
# addition the matrix has not grown a row for, and an extractor that cannot see the new branch
# reports the pre-existing four and passes.
extract_code_source_block() {
  awk '/^[[:space:]]*source: \( if/{f=1} f{print} f && /end \),[[:space:]]*$/{exit}' \
    "${1:-${SCRIPTS_DIR}/seed-round.sh}"
}

extract_code_sources() {
  extract_code_source_block "$@" \
    | grep -oE '(then|else) "[A-Za-z0-9_-]+"' \
    | sed -E 's/.*"([A-Za-z0-9_-]+)"/\1/' | sort -u
}

# --- Matrix-side extraction -----------------------------------------------------------------------
extract_matrix_sources() {
  python3 "${EXTRACT}" "${MATRIX}" '### 1.1' '### 1.2' source | sort -u
}

extract_matrix_verdicts() {
  python3 "${EXTRACT}" "${MATRIX}" '### 1.2' '### 1.3' verdict | sort -u
}

# --- Set-difference helper, both directions in one call -------------------------------------------
# Prints nothing and returns 0 when the two sets are identical; otherwise prints which side has the
# extra value(s) and returns 1. `comm` needs sorted input on both sides, which both extractors above
# already guarantee.
assert_same_set() {
  local left="$1" right="$2" left_name="$3" right_name="$4"
  local only_left only_right
  only_left=$(comm -23 <(printf '%s\n' "${left}") <(printf '%s\n' "${right}"))
  only_right=$(comm -13 <(printf '%s\n' "${left}") <(printf '%s\n' "${right}"))
  if [ -n "${only_left}" ] || [ -n "${only_right}" ]; then
    [ -z "${only_left}" ] || echo "in ${left_name} but not ${right_name}: ${only_left}"
    [ -z "${only_right}" ] || echo "in ${right_name} but not ${left_name}: ${only_right}"
    return 1
  fi
  return 0
}

@test "every source value seed-round.sh derives has a row in the closeout matrix, and vice versa" {
  code_sources=$(extract_code_sources)
  matrix_sources=$(extract_matrix_sources)
  # Load-bearing sanity floor: if either extractor regressed to printing nothing, the set-equality
  # check below would pass vacuously (empty == empty) without having compared anything real.
  [ -n "${code_sources}" ]
  [ -n "${matrix_sources}" ]
  run assert_same_set "${code_sources}" "${matrix_sources}" "seed-round.sh" "closeout-matrix.md §1.1"
  [ "${status}" -eq 0 ] || { echo "${output}"; false; }
}

@test "every verdict value seed-round.sh accepts has a row in the closeout matrix, and vice versa" {
  code_verdicts=$(extract_code_verdicts)
  matrix_verdicts=$(extract_matrix_verdicts)
  [ -n "${code_verdicts}" ]
  [ -n "${matrix_verdicts}" ]
  run assert_same_set "${code_verdicts}" "${matrix_verdicts}" "seed-round.sh" "closeout-matrix.md §1.2"
  [ "${status}" -eq 0 ] || { echo "${output}"; false; }
}

@test "the verdict contract actually bites: a fake verdict seed-round.sh would accept, with no matrix row, fails" {
  # Negative control -- proves the test above is not vacuously green. Copies seed-round.sh into a
  # scratch dir with one extra accepted verdict spliced into the Validation 1 switch (the exact
  # shape a future eighth verdict would take), re-extracts from THAT copy, and checks it against the
  # real, unmodified matrix -- which of course has no row for a verdict that does not exist yet.
  tmp_scripts="${BATS_TEST_TMPDIR}/fake-scripts"
  mkdir -p "${tmp_scripts}"
  sed 's/elif \.verdict == "defer" then empty/elif .verdict == "defer" then empty\n      elif .verdict == "bogus-verdict" then empty/' \
    "${SCRIPTS_DIR}/seed-round.sh" > "${tmp_scripts}/seed-round.sh"
  # Confirm the splice actually landed before trusting the negative result it is meant to produce.
  grep -q 'bogus-verdict' "${tmp_scripts}/seed-round.sh"

  fake_code_verdicts=$(extract_code_verdicts "${tmp_scripts}/seed-round.sh")
  matrix_verdicts=$(extract_matrix_verdicts)

  run assert_same_set "${fake_code_verdicts}" "${matrix_verdicts}" "seed-round.sh" "closeout-matrix.md §1.2"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"bogus-verdict"* ]]
}

@test "the verdict contract passes again once the matrix grows a row for the fake verdict" {
  # Completes the negative control: add the matching row to a SCRATCH COPY of the matrix (never the
  # real file) and confirm the same comparison that failed above now passes -- proving the check is
  # sensitive to the matrix, not just to the script.
  tmp_scripts="${BATS_TEST_TMPDIR}/fake-scripts2"
  mkdir -p "${tmp_scripts}"
  sed 's/elif \.verdict == "defer" then empty/elif .verdict == "defer" then empty\n      elif .verdict == "bogus-verdict" then empty/' \
    "${SCRIPTS_DIR}/seed-round.sh" > "${tmp_scripts}/seed-round.sh"
  fake_code_verdicts=$(extract_code_verdicts "${tmp_scripts}/seed-round.sh")

  tmp_matrix="${BATS_TEST_TMPDIR}/fake-matrix.md"
  sed 's/^| `ci-fix` |.*|$/&\n| `bogus-verdict` | test only | test only | test only |/' \
    "${MATRIX}" > "${tmp_matrix}"
  grep -q 'bogus-verdict' "${tmp_matrix}"

  fake_matrix_verdicts=$(python3 "${EXTRACT}" "${tmp_matrix}" '### 1.2' '### 1.3' verdict | sort -u)

  run assert_same_set "${fake_code_verdicts}" "${fake_matrix_verdicts}" "seed-round.sh" "closeout-matrix.md §1.2"
  [ "${status}" -eq 0 ] || { echo "${output}"; false; }
}

@test "the source contract actually bites: a stale matrix row for a source the code no longer derives fails" {
  # Negative control for the OTHER direction on the other dimension: a scratch matrix carrying an
  # extra source row the code does not derive must fail against the real (unmodified) code.
  tmp_matrix="${BATS_TEST_TMPDIR}/fake-matrix-source.md"
  sed 's/^| `ci` |.*|$/&\n| `bogus-source` | test only | test only |/' \
    "${MATRIX}" > "${tmp_matrix}"
  grep -q 'bogus-source' "${tmp_matrix}"

  code_sources=$(extract_code_sources)
  fake_matrix_sources=$(python3 "${EXTRACT}" "${tmp_matrix}" '### 1.1' '### 1.2' source | sort -u)

  run assert_same_set "${code_sources}" "${fake_matrix_sources}" "seed-round.sh" "closeout-matrix.md §1.1"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"bogus-source"* ]]
}

@test "the verdict extractor reads only Validation 1's switch, not every mention of .verdict" {
  # Drop `ci-fix` from the switch while Validation 3 goes on naming it. Unscoped, the extractor still
  # reports it as accepted -- reading a value out of a validation that only CONSTRAINS it.
  tmp_scripts="${BATS_TEST_TMPDIR}/no-ci-fix"
  mkdir -p "${tmp_scripts}"
  sed 's/or \.verdict == "ci-fix")/)/' "${SCRIPTS_DIR}/seed-round.sh" > "${tmp_scripts}/seed-round.sh"
  refute grep -q 'or \.verdict == "ci-fix")' "${tmp_scripts}/seed-round.sh"
  grep -q '\.verdict == "ci-fix"' "${tmp_scripts}/seed-round.sh"  # Validation 3 still has it

  unscoped=$(grep -oE '\.verdict == "[a-zA-Z-]+"' "${tmp_scripts}/seed-round.sh" \
    | sed -E 's/.*"([a-zA-Z-]+)"/\1/' | sort -u)
  [[ "${unscoped}" == *ci-fix* ]]

  scoped=$(extract_code_verdicts "${tmp_scripts}/seed-round.sh")
  [[ "${scoped}" != *ci-fix* ]]
  run assert_same_set "${scoped}" "$(extract_matrix_verdicts)" "seed-round.sh" "closeout-matrix.md §1.2"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *ci-fix* ]]
}

@test "closeout-matrix.md's §2 tick grid and §1.2's legal-sources column state the same pairs" {
  # The matrix says which (source, verdict) pairs are legal in TWO places and two shapes -- §2's tick
  # grid and §1.2's "Legal `source`s" column -- and nothing but this comparison stops them drifting.
  #
  # This replaces a `[ "${legal}" -eq 19 ]` count of ✓ marks. A cardinality check is blind to the
  # drift that matters: MOVING a tick between cells keeps the count at 19 while licensing a pair
  # §1.2 forbids and forbidding one it allows. The negative control below moves one and shows the
  # count still reads 19.
  diff <(python3 "${EXTRACT_PAIRS}" "${MATRIX}" grid) \
       <(python3 "${EXTRACT_PAIRS}" "${MATRIX}" column)
}

@test "the pair contract actually bites: a tick moved to a cell §1.2 forbids fails, though the count does not" {
  # `ghas`/`ci-fix` gains a tick and `ghas`/`external-fix` loses one -- 19 marks before, 19 after.
  tmp_matrix="${BATS_TEST_TMPDIR}/moved-tick.md"
  sed 's/^| `ghas` | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | — |$/| `ghas` | ✓ | ✓ | ✓ | ✓ | ✓ | — | ✓ |/' \
    "${MATRIX}" > "${tmp_matrix}"
  refute diff <(awk '/^## 2\. Legal/{f=1} /^## 3\./{f=0} f' "${MATRIX}") \
              <(awk '/^## 2\. Legal/{f=1} /^## 3\./{f=0} f' "${tmp_matrix}")

  # A tick count cannot see a moved tick: the count is the same on both sides.
  before=$(awk '/^## 2\. Legal/{f=1; next} /^## 3\./{f=0} f' "${MATRIX}" | grep -o '✓' | wc -l | tr -d ' ')
  after=$(awk '/^## 2\. Legal/{f=1; next} /^## 3\./{f=0} f' "${tmp_matrix}" | grep -o '✓' | wc -l | tr -d ' ')
  [ "${before}" -eq 13 ]
  [ "${after}" -eq 13 ]

  # The comparison this test uses instead: fails, and names both halves of the move.
  run diff <(python3 "${EXTRACT_PAIRS}" "${tmp_matrix}" grid) \
           <(python3 "${EXTRACT_PAIRS}" "${tmp_matrix}" column)
  [ "${status}" -ne 0 ]
  [[ "${output}" == *"ghas	ci-fix"* ]]
  [[ "${output}" == *"ghas	external-fix"* ]]
}

@test "the pair contract bites from the other side too: a legal-sources cell §2 does not tick fails" {
  # Same drift, opposite direction -- §1.2 grows a source for a verdict whose grid row has no tick
  # there. The `ci-fix` row's "`ci` only" prose is the one that must keep parsing as a set, so it is
  # the row edited here.
  tmp_matrix="${BATS_TEST_TMPDIR}/extra-source.md"
  sed 's/^| `ci-fix` | \*\*orchestrator\*\* (Step 5, `CI_FAILING` simple) | yes | `ci` only |$/| `ci-fix` | **orchestrator** (Step 5, `CI_FAILING` simple) | yes | `ci` and `ghas` only |/' \
    "${MATRIX}" > "${tmp_matrix}"
  grep -q '`ci` and `ghas` only' "${tmp_matrix}"

  run diff <(python3 "${EXTRACT_PAIRS}" "${tmp_matrix}" grid) \
           <(python3 "${EXTRACT_PAIRS}" "${tmp_matrix}" column)
  [ "${status}" -ne 0 ]
  [[ "${output}" == *"ghas	ci-fix"* ]]
}

# --- The defer transition set ---------------------------------------------------------------------
# §3.6 states which verdicts a `defer` can be converted into at pause point 1. That is a state-machine
# claim about SKILL.md's own rule, and the three pins above do not touch it -- they pin the `source` and
# `verdict` VOCABULARIES and the legal-pair grid, not the transitions between them, so none of them
# sees §3.6 offering a wider set than the loop accepts.
#
# The shape below follows the failures documented in
# `lib/extract_defer_set.py` for the measurements.
#
#   * The predicate is a FUNCTION, so the negative controls can run it against a mutated tree. A
#     control that re-asserts copied literals stays green when an assertion is deleted from the pin.
#   * The check asserts ABSENCE of forbidden verdicts rather than an exact string for the permitted
#     set. A string comparison passes widened rules through alternate separators and markup.
EXTRACT_DEFER="${BATS_TEST_DIRNAME}/lib/extract_defer_set.py"

# Returns 0 when SKILL.md's defer statements and §3.6 agree on the three permitted verdicts; non-zero,
# with a reason on stdout, otherwise. $1 = SKILL.md path, $2 = matrix path.
defer_pin() {
  local skill="$1" matrix="$2" lines bad count cell v
  lines=$(python3 "${EXTRACT_DEFER}" "${skill}")
  [ -n "${lines}" ] || { echo "no defer conversion statement found in ${skill}"; return 1; }
  count=$(printf '%s\n' "${lines}" | grep -c .)
  [ "${count}" -ge 2 ] || { echo "expected the defer rule stated at >=2 sites, found ${count}"; return 1; }
  bad=$(printf '%s\n' "${lines}" | grep -v '^OK ' || true)
  [ -z "${bad}" ] || { echo "defer statement problem: ${bad}"; return 1; }

  cell=$(awk '/^### 3\.6/{f=1} /^### 3\.7/{f=0} f' "${matrix}")
  [ -n "${cell}" ] || { echo "§3.6 not found in ${matrix}"; return 1; }
  for v in accept refine push-back; do
    [[ "${cell}" == *"\`${v}\`"* ]] || { echo "§3.6 does not name \`${v}\`"; return 1; }
  done
  # Blunt on purpose: the wider wording and a pointer at any cell those three verdicts cannot reach are
  # forbidden anywhere in this cell, quotation included. Distinguishing a quotation from an assertion by
  # string match is the kind of cleverness that fails quietly.
  [[ "${cell}" != *"other five values"* ]] || { echo "§3.6 still offers the wider set"; return 1; }
  for v in 3.7 3.8 3.9 3.10; do
    [[ "${cell}" != *"${v}"* ]] || { echo "§3.6 points at §${v}, unreachable from this pause"; return 1; }
  done
  return 0
}

@test "closeout-matrix §3.6's defer transition set is the one SKILL.md states, and only that" {
  run defer_pin "${SKILL_DIR}/SKILL.md" "${MATRIX}"
  [ "${status}" -eq 0 ] || { echo "${output}"; false; }
}

@test "the defer pin bites on four spellings a string comparison passed" {
  # Spellings of the same widening, each of which a string comparison passes.
  # NOT every spelling -- `ci_fix`, `external fix` and a verdict past the tail window are measured
  # misses, stated as the bound in lib/extract_defer_set.py rather than chased with a bigger pattern.
  # Every mutant runs the real predicate.
  local i=0 patch
  for patch in \
    'accept/refine/push-back/followup' \
    'accept/refine/push-back or followup' \
    'accept/refine/push-back/`followup`' \
    'accept/refine/push-back, or followup'
  do
    i=$((i + 1))
    skill="${BATS_TEST_TMPDIR}/skill-wide-${i}.md"
    SET="${patch}" perl -0pe 's|(convert(?:ed)? (?:each defer )?(?:in)?to)(\s+)accept/refine/push-back|$1.$2.$ENV{SET}|ge' \
      "${SKILL_DIR}/SKILL.md" > "${skill}"
    refute diff -q "${SKILL_DIR}/SKILL.md" "${skill}"
    run defer_pin "${skill}" "${MATRIX}"
    [ "${status}" -ne 0 ] || { echo "mutant ${i} (${patch}) was not caught"; false; }
    [[ "${output}" == *"EXTRA:followup"* ]]
  done
}

@test "the defer pin bites on a rule widened to keep defer itself as a target" {
  # Its own test rather than a fifth entry above, because that loop asserts EXTRA:followup for every
  # element. `defer` was the one ledger verdict missing from FORBIDDEN, and omitting it leaves a
  # hole: a helper without it prints `OK accept/refine/push-back/defer` on this mutant.
  skill="${BATS_TEST_TMPDIR}/skill-wide-defer.md"
  perl -0pe 's|(convert(?:ed)? (?:each defer )?(?:in)?to)(\s+)accept/refine/push-back|$1$2accept/refine/push-back/defer|g' \
    "${SKILL_DIR}/SKILL.md" > "${skill}"
  refute diff -q "${SKILL_DIR}/SKILL.md" "${skill}"
  run defer_pin "${skill}" "${MATRIX}"
  [ "${status}" -ne 0 ] || { echo "the widened-to-defer mutant was not caught"; false; }
  [[ "${output}" == *"EXTRA:defer"* ]]
}

@test "the defer pin bites on a narrowed rule, and on a divergence between the two sites" {
  skill_narrow="${BATS_TEST_TMPDIR}/skill-narrow.md"
  perl -0pe 's|(convert(?:ed)? (?:each defer )?(?:in)?to)(\s+)accept/refine/push-back|$1$2accept/refine|g' \
    "${SKILL_DIR}/SKILL.md" > "${skill_narrow}"
  run defer_pin "${skill_narrow}" "${MATRIX}"
  [ "${status}" -ne 0 ]
  [[ "${output}" == *"MISSING:push-back"* ]]

  # One site only -- the shape a partial edit takes.
  skill_one="${BATS_TEST_TMPDIR}/skill-one.md"
  perl -0pe 's|convert each defer into accept/refine/push-back|convert each defer into accept/refine/push-back/followup|' \
    "${SKILL_DIR}/SKILL.md" > "${skill_one}"
  run defer_pin "${skill_one}" "${MATRIX}"
  [ "${status}" -ne 0 ]
  [[ "${output}" == *"EXTRA:followup"* ]]
}

@test "the defer pin bites on a §3.6 that reopens the followup/external-fix cells, or drops a verdict" {
  tmp_matrix="${BATS_TEST_TMPDIR}/defer-wide.md"
  sed 's|§3.1/§3.2 (accept, refine) or §3.4/§3.5 (push-back)|§3.1–3.5/§3.7/§3.8|' "${MATRIX}" > "${tmp_matrix}"
  refute diff -q "${MATRIX}" "${tmp_matrix}"
  run defer_pin "${SKILL_DIR}/SKILL.md" "${tmp_matrix}"
  [ "${status}" -ne 0 ]
  [[ "${output}" == *"points at §3.7"* ]]

  # The control for the assertion that pins the wider-set wording.
  tmp_five="${BATS_TEST_TMPDIR}/defer-five.md"
  sed 's|converts `verdict` to|converts `verdict` to one of the other five values, i.e.|' "${MATRIX}" > "${tmp_five}"
  refute diff -q "${MATRIX}" "${tmp_five}"
  run defer_pin "${SKILL_DIR}/SKILL.md" "${tmp_five}"
  [ "${status}" -ne 0 ]
  [[ "${output}" == *"still offers the wider set"* ]]

  # And the three-verdicts-named loop, a separate case. Scoped to the §3.6 range rather
  # than to the transition-set sentence: the predicate asks whether the CELL names the verdict, so a
  # mutant that edits one sentence stops being a mutant the moment the cell mentions that verdict
  # anywhere else.
  tmp_drop="${BATS_TEST_TMPDIR}/defer-drop.md"
  sed '/^### 3\.6/,/^### 3\.7/ s|`push-back`|`refine`|g' "${MATRIX}" > "${tmp_drop}"
  refute diff -q "${MATRIX}" "${tmp_drop}"
  run defer_pin "${SKILL_DIR}/SKILL.md" "${tmp_drop}"
  [ "${status}" -ne 0 ]
  [[ "${output}" == *"does not name"* ]]
}
