#!/usr/bin/env bats
# Ratchet on how much of references/state.schema.json the rest of the doc set copies back out.
#
# SKILL.md calls that schema "the single source of truth for every field's shape and semantics".
# This measures the distance between that claim and the documents, and stops it growing. See
# lib/doc_restatement_check.py's docstring for the window, and fixtures/schema_restatement.ceilings
# for why the ceilings are today's counts rather than zero.
#
# The controls below are the point of the file. A ratchet that cannot be shown to bite is a number
# nobody has reason to believe.

CHECK="${BATS_TEST_DIRNAME}/lib/doc_restatement_check.py"
CEILINGS="${BATS_TEST_DIRNAME}/fixtures/schema_restatement.ceilings"
SCHEMA="${BATS_TEST_DIRNAME}/../../references/state.schema.json"

@test "no document copies more of the state schema than its recorded ceiling" {
  run python3 "${CHECK}" "${CEILINGS}"
  [ "${status}" -eq 0 ] || { echo "${output}"; false; }
  [ -z "${output}" ]
}

@test "the measured counts are exactly the ceilings, so the ratchet has no slack" {
  # A ceiling set above the live count is a ratchet that has already been loosened: prose can be
  # pasted in up to the gap without anything going red. Recording them equal is what makes the
  # gate mean "no new restatement", and this test is what keeps them equal -- a later change that
  # lowers a count must lower its ceiling in the same commit.
  run python3 "${CHECK}" --measure "${CEILINGS}"
  [ "${status}" -eq 0 ] || { echo "${output}"; false; }
  seen=0
  while IFS= read -r line; do
    case "${line}" in
      *"(ceiling"*)
        live=$(printf '%s' "${line}" | sed -n 's/^ *\([0-9][0-9]*\) .*/\1/p')
        ceiling=$(printf '%s' "${line}" | sed -n 's/.*(ceiling *\([0-9][0-9]*\)).*/\1/p')
        seen=$((seen + 1))
        [ "${live}" -eq "${ceiling}" ] \
          || { echo "slack in the ratchet: ${line}"; false; }
        ;;
    esac
  done <<< "${output}"
  # Without this the loop asserts nothing when the output is empty, and reports a clean ratchet.
  # That is not hypothetical: an empty ceilings file produced exactly that, and this test passed.
  [ "${seen}" -gt 0 ] || { echo "no ceiling rows in --measure output -- nothing was asserted"; false; }
}

@test "the ratchet bites: a schema description pasted into a doc goes red" {
  # THE control. Take a real `description` out of the schema and paste it verbatim into a document
  # whose ceiling is 0, which is exactly the drift this file exists to catch.
  scratch="${BATS_TEST_TMPDIR}/repo"
  mkdir -p "${scratch}"
  cp -R "${BATS_TEST_DIRNAME}/../../../../../../.claude-plugin" "${scratch}/"
  mkdir -p "${scratch}/plugins/copilot-tools/skills/review-loop/references"
  cp "${SCHEMA}" "${scratch}/plugins/copilot-tools/skills/review-loop/references/state.schema.json"

  # One covered file, at its real repository-relative path, with a pasted description in it.
  target="${scratch}/plugins/copilot-tools/skills/review-loop/references/incidents.md"
  python3 - "${SCHEMA}" "${target}" <<'PY'
import json, sys
schema = json.loads(open(sys.argv[1]).read())
found = []
def walk(node):
    if isinstance(node, dict):
        if isinstance(node.get("description"), str) and len(node["description"].split()) > 40:
            found.append(node["description"])
        for v in node.values(): walk(v)
    elif isinstance(node, list):
        for v in node: walk(v)
walk(schema)
assert found, "no description long enough to paste -- this control needs one over 40 words"
open(sys.argv[2], "w").write("# doctored\n\n" + found[0] + "\n")
PY

  cat > "${scratch}/ceilings" <<'EOF'
plugins/copilot-tools/skills/review-loop/references/incidents.md	0
EOF

  run python3 "${CHECK}" "${scratch}/ceilings"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"incidents.md"* ]]
  [[ "${output}" == *"ceiling 0"* ]]
  [[ "${output}" == *"copied out of the schema rather than pointed at"* ]]
}

@test "a ceiling naming a file that is not on disk is an error, not a skip" {
  # A row whose path went stale measures nothing and reports green -- the same shape as an orphan
  # pin in skill_pin_check.py, and the same treatment.
  scratch="${BATS_TEST_TMPDIR}/stale"
  mkdir -p "${scratch}"
  cp -R "${BATS_TEST_DIRNAME}/../../../../../../.claude-plugin" "${scratch}/"
  mkdir -p "${scratch}/plugins/copilot-tools/skills/review-loop/references"
  cp "${SCHEMA}" "${scratch}/plugins/copilot-tools/skills/review-loop/references/state.schema.json"
  printf 'plugins/copilot-tools/agents/no-such-role.md\t0\n' > "${scratch}/ceilings"

  run python3 "${CHECK}" "${scratch}/ceilings"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"no-such-role.md"* ]]
  [[ "${output}" == *"not on disk"* ]]
}

@test "a covered document with no ceilings row is an error, not an unmeasured file" {
  # The OTHER direction of the test above. Iterating the ceilings rows catches a row whose file is
  # gone; it cannot catch a file that is there and has no row, because an unlisted file is never
  # opened -- a full paste would pass the ratchet purely by not being listed.
  scratch="${BATS_TEST_TMPDIR}/uncovered"
  mkdir -p "${scratch}"
  cp -R "${BATS_TEST_DIRNAME}/../../../../../../.claude-plugin" "${scratch}/"
  mkdir -p "${scratch}/plugins/copilot-tools/skills/review-loop/references"
  cp "${SCHEMA}" "${scratch}/plugins/copilot-tools/skills/review-loop/references/state.schema.json"
  # In the covered doc set by its path, carrying a real paste, and named in no row.
  python3 -c "
import json, pathlib
def descs(o):
    if isinstance(o, dict):
        if isinstance(o.get('description'), str):
            yield o['description']
        for v in o.values():
            yield from descs(v)
    elif isinstance(o, list):
        for v in o:
            yield from descs(v)
schema = json.load(open('${SCHEMA}'))
pathlib.Path('${scratch}/plugins/copilot-tools/skills/review-loop/references/new.md').write_text(
    max(descs(schema), key=len))
"
  # A covered sibling that DOES have a row, so the failure below is the missing row for new.md and
  # not an empty-ceilings refusal, and so the report names exactly one file.
  : > "${scratch}/plugins/copilot-tools/skills/review-loop/SKILL.md"
  printf 'plugins/copilot-tools/skills/review-loop/SKILL.md\t0\n' > "${scratch}/ceilings"

  run python3 "${CHECK}" "${scratch}/ceilings"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"references/new.md"* ]]
  [[ "${output}" == *"named in no ceilings row"* ]]
}

@test "trailing punctuation does not change a run, and a filename list is not restatement" {
  # Two halves of one decision about the tokenizer. A sentence-final period must not glue a word
  # to its position in a sentence, so the same clause quoted mid-paragraph and at a full stop gives
  # the same tokens -- the first assertion pins that.
  #
  # The second half pins what must NOT change. Dropping punctuation outright splits `push-round.sh`
  # into the three words `push`, `round` and `sh`, and scores a shared list of script filenames as
  # schema restatement: it gives a covered document several shared runs, every one a rotation of
  # the same filename list. Identifier punctuation therefore stays inside the token, and this
  # assertion is what stops a later change reverting to the tidier-looking rule.
  run python3 -c "
import sys
sys.path.insert(0, '${BATS_TEST_DIRNAME}/lib')
from doc_restatement_check import runs
a = 'the orchestrator writes it at round close and nothing else reads the field.'
b = 'the orchestrator writes it at round close and nothing else reads the field'
print(runs(a, 5) == runs(b, 5))

apos = \"the analyst's own verdict decides whether the row proceeds to the clerk\"
same = \"the analyst's own verdict decides whether the row proceeds to the clerk.\"
print(runs(apos, 5) == runs(same, 5))

# Identifiers stay whole: a filename must be ONE word, or a shared list of them looks like paste.
print(sorted(w for t in runs('push-round.sh and ci-gate.sh', 1) for w in t))
"
  [ "${status}" -eq 0 ] || { echo "${output}"; false; }
  [[ "$(printf '%s\n' "${output}" | sed -n 1p)" == "True" ]]
  [[ "$(printf '%s\n' "${output}" | sed -n 2p)" == "True" ]]
  # `-` splits, `.` does not: the tokens are `round.sh`, `gate.sh`, never `round`, `sh`.
  [[ "$(printf '%s\n' "${output}" | sed -n 3p)" == *"'round.sh'"* ]]
  [[ "$(printf '%s\n' "${output}" | sed -n 3p)" != *"'sh'"* ]]
}

@test "an empty source is refused rather than scoring every document zero" {
  # With no descriptions to compare against, every count is 0 and every ceiling passes. That is the
  # worst possible green: the check reports agreement having measured nothing.
  scratch="${BATS_TEST_TMPDIR}/empty"
  mkdir -p "${scratch}/plugins/copilot-tools/skills/review-loop/references"
  cp -R "${BATS_TEST_DIRNAME}/../../../../../../.claude-plugin" "${scratch}/"
  printf '{"type": "object"}\n' > "${scratch}/plugins/copilot-tools/skills/review-loop/references/state.schema.json"
  printf 'plugins/copilot-tools/README.md\t0\n' > "${scratch}/ceilings"
  : > "${scratch}/plugins/copilot-tools/README.md"

  run python3 "${CHECK}" "${scratch}/ceilings"
  [ "${status}" -ne 0 ]
  [[ "${output}" == *"RESTATEMENT_ERROR=no description strings found"* ]]
}

@test "the one-token examples in the docstrings really are one token" {
  # Script it, do not state it. Both docstrings name an example of what the tokenizer keeps whole,
  # and both got it wrong the same way: they said `push-round.sh` while the same paragraph said
  # `-` splits, which the regex agrees with. Prose cannot hold that invariant; this can.
  #
  # It pins the clause `` `X` and `field's` are one <token|word> each ``, not the example alone and
  # not the whole sentence -- rewording the rest of either docstring is free, rewording the clause
  # out of shape is not. That is fail-closed and deliberate, and the failure reports LINE NUMBERS
  # because both docstrings name the same example: without them the message is identical whichever
  # one dropped out.
  #
  # It tokenizes the example with the tokenizer regex itself and requires the result to be the
  # example, not merely one token. Two ways a count alone let a bad example through: `runs()`
  # returns a SET, so `push-push` deduped to a single run; and the regex silently drops leading and
  # trailing punctuation, so `-round.sh` yields one token while a reader sees the `-` this very
  # check exists to catch.
  run python3 - "${BATS_TEST_DIRNAME}/lib" <<'EXAMPLES'
import re, sys
sys.path.insert(0, sys.argv[1])
import doc_restatement_check as m

src = open(m.__file__).read()
found = [(src.count("\n", 0, hit.start()) + 1, hit.group(1))
         for hit in re.finditer(r"`([^`]+)` and `field's` are one (?:token|word) each", src)]
assert len(found) == 2, f"expected exactly 2 docstrings to name an example, found {found}"
bad = [f for f in found if m.WORD.findall(f[1].lower()) != [f[1].lower()]]
assert not bad, (
    "named as one token, but the tokenizer does not read it as that one token -- it splits it "
    f"or drops a character. At (line, example): {bad}"
)
print("ok", found)
EXAMPLES
  [ "${status}" -eq 0 ] || { echo "${output}"; false; }
  [[ "${output}" == *"ok"* ]]
}

@test "descriptions too short to yield a run are refused the same way as none at all" {
  # The second door into the same worst-possible-green, and the guard above does not reach it: the
  # schema HAS descriptions, so `descriptions()` is satisfied, but every one is shorter than the
  # window, so `runs()` returns nothing for each and the source set is empty anyway. The live
  # schema already has descriptions under the window; the failure needs EVERY one of them to be.
  #
  # The long-description control runs first, against the same document, so this test shows the gate
  # measuring something before it shows it refusing to measure nothing.
  scratch="${BATS_TEST_TMPDIR}/short"
  schema_dir="${scratch}/plugins/copilot-tools/skills/review-loop/references"
  mkdir -p "${schema_dir}"
  cp -R "${BATS_TEST_DIRNAME}/../../../../../../.claude-plugin" "${scratch}/"
  printf 'plugins/copilot-tools/README.md\t0\n' > "${scratch}/ceilings"

  long='a deliberately long field description whose words are pasted verbatim into the doc below'
  printf '{"type":"object","properties":{"f":{"description":"%s"}}}\n' "${long}" \
    > "${schema_dir}/state.schema.json"
  printf '# doctored\n\n%s\n' "${long}" > "${scratch}/plugins/copilot-tools/README.md"
  run python3 "${CHECK}" "${scratch}/ceilings"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"ceiling 0"* ]]

  # Same document, same ceiling; only the descriptions shrink below the window.
  printf '{"type":"object","properties":{"f":{"description":"too short"},
                                   "g":{"description":"also short"}}}\n' \
    > "${schema_dir}/state.schema.json"
  run python3 "${CHECK}" "${scratch}/ceilings"
  [ "${status}" -ne 0 ]
  [[ "${output}" == *"RESTATEMENT_ERROR=no 10-word runs in any description"* ]]
}

@test "the repository root is found by marker, never by counting directories up" {
  # Counting `parents[N]` from the fixture would land on whatever directory sits at that depth, and
  # a sibling checkout there would be measured silently. Assert the marker walk refuses rather than
  # guesses.
  scratch="${BATS_TEST_TMPDIR}/rootless/a/b"
  mkdir -p "${scratch}"
  printf 'plugins/copilot-tools/README.md\t0\n' > "${scratch}/ceilings"

  run python3 "${CHECK}" "${scratch}/ceilings"
  [ "${status}" -ne 0 ]
  [[ "${output}" == *"RESTATEMENT_ERROR=no .claude-plugin/marketplace.json"* ]]
}

@test "an empty ceilings file is refused, the same as an empty source" {
  # The mirror of the control above. With no rows to measure, the gate and --measure would print
  # nothing and exit 0, and the no-slack test's loop body would never run -- greens with nothing
  # measured. A truncated or accidentally-emptied fixture is how it happens.
  scratch="${BATS_TEST_TMPDIR}/noceil"
  mkdir -p "${scratch}/plugins/copilot-tools/skills/review-loop/references"
  cp -R "${BATS_TEST_DIRNAME}/../../../../../../.claude-plugin" "${scratch}/"
  cp "${SCHEMA}" "${scratch}/plugins/copilot-tools/skills/review-loop/references/state.schema.json"

  : > "${scratch}/empty.ceilings"
  run python3 "${CHECK}" "${scratch}/empty.ceilings"
  [ "${status}" -ne 0 ]
  [[ "${output}" == *"RESTATEMENT_ERROR=no ceilings found"* ]]

  # A comments-only file is the same case and must not slip through: the check is on the parsed
  # rows, not on file size.
  printf '# just a comment\n\n' > "${scratch}/comments.ceilings"
  run python3 "${CHECK}" "${scratch}/comments.ceilings"
  [ "${status}" -ne 0 ]
  [[ "${output}" == *"RESTATEMENT_ERROR=no ceilings found"* ]]

  # And --measure refuses too, not just the gate.
  run python3 "${CHECK}" --measure "${scratch}/empty.ceilings"
  [ "${status}" -ne 0 ]
  [[ "${output}" == *"RESTATEMENT_ERROR=no ceilings found"* ]]
}
