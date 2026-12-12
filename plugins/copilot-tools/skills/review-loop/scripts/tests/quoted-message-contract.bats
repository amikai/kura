#!/usr/bin/env bats
# Pin the strings SKILL.md quotes out of `record-challenger.sh` to the script.
#
# A description that quotes a failure message the script does not contain leaves a reader grepping
# the quoted text with zero hits. See lib/quoted_message_check.py for
# why quoting is right and unpinned quoting is
# not, and why the script's OTHER failure message is deliberately described rather than quoted.
#
# The issue's own implementation note is why every control below doctors a copy rather than
# grepping: both strings are line-wrapped in SKILL.md, so a literal `grep -F` for a stale
# text exits 1 whether or not the text is stale. It "passes" for the wrong reason.

CHECK="${BATS_TEST_DIRNAME}/lib/quoted_message_check.py"
SKILL="${BATS_TEST_DIRNAME}/../../SKILL.md"
SCRIPT="${BATS_TEST_DIRNAME}/../record-challenger.sh"

@test "SKILL.md's quote and count agree with record-challenger.sh" {
  run python3 "${CHECK}" "${SKILL}" "${SCRIPT}"
  [ "${status}" -eq 0 ] || { echo "${output}"; false; }
  [ -z "${output}" ]
}

@test "the quote check bites when the script's message changes under it" {
  # The exact historical shape: the script's wording moves, the document's quote does not.
  doctored="${BATS_TEST_TMPDIR}/record-challenger.sh"
  sed 's/no ledger row or extra_commits entry lists these challenged sha(s)/no ledger row matches these shas/' \
    "${SCRIPT}" > "${doctored}"
  grep -qF 'no ledger row matches these shas' "${doctored}"

  run python3 "${CHECK}" "${SKILL}" "${doctored}"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"quotes a string"* ]]
  [[ "${output}" == *"does not contain"* ]]
}

@test "the quote check bites when the document stops quoting at all" {
  # Describing the error instead of quoting it is what made the rot invisible: nothing to grep, so
  # nothing to notice. Dropping the quote must not read as compliance.
  doctored="${BATS_TEST_TMPDIR}/SKILL.md"
  sed 's/`record-challenger.sh`'"'"'s "no ledger row or extra_commits entry lists these challenged sha(s)",/`record-challenger.sh`'"'"'s complaint about unmatched shas,/' \
    "${SKILL}" > "${doctored}"
  if grep -qF '`record-challenger.sh`'"'"'s "no ledger row' "${doctored}"; then
    echo "the sed did not remove the quote, so this test would pass for the wrong reason"; false
  fi

  run python3 "${CHECK}" "${doctored}" "${SCRIPT}"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"no longer quotes"* ]]
}

@test "the count check bites when the script grows a guarantee the document does not" {
  # A document count lower than the script's own list leaves a guarantee undocumented. Add one
  # more item to the script's own list and require the stale count to go red.
  doctored="${BATS_TEST_TMPDIR}/grown.sh"
  python3 - "${SCRIPT}" "${doctored}" <<'PY'
import sys
src, dst = sys.argv[1], sys.argv[2]
lines = open(src).read().split("\n")
# Inserted directly under the header, which is unambiguously inside the list and needs no boundary
# logic of its own. Locating the list's END here would mean reimplementing the very rule under test
# -- and scanning for the last `#   * ` within 40 lines can land in the legacy-conversion list,
# which adds an item to a list the check does not count and reports the check broken.
start = next(i for i, l in enumerate(lines) if l.startswith("# What this enforces"))
lines[start + 1:start + 1] = ["#   * A fabricated extra guarantee, for this control only."]
open(dst, "w").write("\n".join(lines))
PY
  [ "$(grep -c '^#   \* ' "${doctored}")" -gt "$(grep -c '^#   \* ' "${SCRIPT}")" ]

  run python3 "${CHECK}" "${SKILL}" "${doctored}"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"things it enforces"* ]]
  [[ "${output}" == *"lists 5"* ]]
}

@test "the count stops at the paragraph break, not at the end of the comment block" {
  # Non-vacuity for the boundary itself. The script's header carries another `*` list, under the
  # legacy `challenger` conversion heading. Counting through to it over-counts the guarantees list,
  # and a reader would take that for document drift and "fix" a number that is already right --
  # the worst outcome available here.
  run python3 -c "
import sys
sys.path.insert(0, '${BATS_TEST_DIRNAME}/lib')
from quoted_message_check import script_enforces_count
text = open('${SCRIPT}').read()
print(script_enforces_count(text), text.count('#   * '))
"
  [ "${status}" -eq 0 ] || { echo "${output}"; false; }
  counted=$(printf '%s' "${output}" | cut -d' ' -f1)
  total=$(printf '%s' "${output}" | cut -d' ' -f2)
  [ "${counted}" -eq 4 ]
  # And the file really does carry more `*` items than the list, or this control proves nothing.
  [ "${total}" -gt "${counted}" ]
}

@test "a missing enforces header is an error, not a skipped check" {
  doctored="${BATS_TEST_TMPDIR}/headerless.sh"
  grep -v '^# What this enforces' "${SCRIPT}" > "${doctored}"

  run python3 "${CHECK}" "${SKILL}" "${doctored}"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"header block is gone"* ]]
}
