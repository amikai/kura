#!/usr/bin/env bats
# Size ratchet for the review-loop doc set: total lines, largest single section, longest single
# line. See lib/doc_size_check.py's docstring for what each number catches and why the line budget
# has no headroom while the other two do. The no-headroom half is ASSERTED here, not merely
# documented there: "each line budget is exactly its file's longest line" is what keeps that
# comment true, since the checker's own gate is one-sided and would not notice a budget left above
# the line it was set from.
#
# This is a floor, not a quality measure. A document can sit inside every budget and still restate
# the same fact in four places; that is doc-restatement-contract.bats's job.

CHECK="${BATS_TEST_DIRNAME}/lib/doc_size_check.py"
PLUGIN="${BATS_TEST_DIRNAME}/../../../.."

# DERIVED from BUDGETS, never a second hand-written list. Every test in this file consumes docs(),
# so a document with a budget and no docs() row would be gated by nothing, and the restatement
# ratchet cannot compensate because its ceilings row still resolves.
#
# From BUDGETS, NOT from disk. BUDGETS is deliberately a subset of the review-loop doc set (see the
# deliberately-ungated list below), so a disk-derived docs() would gate files that are meant to be
# outside it. The disk side is covered separately, by the coverage test below.
docs() {
  python3 -c "
import sys
sys.path.insert(0, '${BATS_TEST_DIRNAME}/lib')
from doc_size_check import BUDGETS
for k in sorted(BUDGETS):
    print('${PLUGIN}/' + k)
"
}

@test "every gated document fits its size budget" {
  files=()
  while IFS= read -r f; do files+=("$f"); done < <(docs)
  run python3 "${CHECK}" "${files[@]}"
  [ "${status}" -eq 0 ] || { echo "${output}"; false; }
  [ -z "${output}" ]
}

@test "every BUDGETS key names a document that exists" {
  # docs() IS BUDGETS, so this test checks existence only. Renaming a file, or moving one
  # between agents/ and skills/, surfaces here as a budget key pointing at nothing -- the checker
  # itself prints nothing and exits 0 for a path it cannot find a budget for, which reads exactly
  # like passing, and a key whose file is gone would otherwise silently gate nothing at all.
  while IFS= read -r f; do
    [ -f "${f}" ] || { echo "gated document does not exist: ${f}"; false; }
    run python3 -c "
import pathlib, sys
sys.path.insert(0, '${BATS_TEST_DIRNAME}/lib')
from doc_size_check import budget_for
sys.exit(0 if budget_for('${f}') else 1)
"
    [ "${status}" -eq 0 ] || { echo "no BUDGETS entry matches ${f} -- it is ungated"; false; }
  done < <(docs)
}

@test "every doc on disk is either gated or explicitly named as deliberately ungated" {
  # The disk side. The gated list IS BUDGETS, and the test above checks each of its keys names
  # a file that exists -- neither of those looks at what is actually on disk, so a new agents/*.md
  # or references/*.md would be ungated by simply existing: budget_for returns None and the
  # checker prints nothing for a path it has no budget for.
  #
  # BUDGETS is deliberately a SUBSET of the review-loop doc set, unlike
  # doc_restatement_check.py's ceilings, which covers the whole disk-derived set. So the assertion
  # cannot be "everything on disk is gated" -- it is "everything on disk is gated OR listed here as a
  # deliberate omission", which makes each omission an explicit act with a reason attached.
  ungated=(
    "README.md"                              # repo root: the marketplace's own front page
    "plugins/copilot-tools/README.md"                # plugin front page, not a contract document
    "plugins/copilot-tools/commands/review-loop.md"  # a slash-command stub, a few lines long
    "plugins/copilot-tools/skills/review-loop/references/incidents.md"  # an append-only incident log
  )
  # The same globs doc_restatement_check.py's DOC_SET_GLOBS uses, and for the same reasons -- the
  # two gates cover the same population and differ only in which members each one measures.
  run python3 -c "
import pathlib, sys
sys.path.insert(0, '${BATS_TEST_DIRNAME}/lib')
from doc_size_check import budget_for
root = pathlib.Path('${PLUGIN}/../..').resolve()
ungated = set('''$(printf '%s\n' "${ungated[@]}")'''.split())
globs = ('plugins/copilot-tools/skills/review-loop/SKILL.md',
         'plugins/copilot-tools/skills/review-loop/references/*.md',
         'plugins/copilot-tools/agents/*.md',
         'plugins/copilot-tools/commands/*.md',
         'plugins/copilot-tools/README.md',
         'README.md')
missing, stale = [], []
on_disk = set()
for g in globs:
    for p in sorted(root.glob(g)):
        if not p.is_file() or p.name.endswith('.CLAUDE.md'):
            continue
        rel = p.relative_to(root).as_posix()
        on_disk.add(rel)
        if rel in ungated:
            continue
        if budget_for(str(p)) is None:
            missing.append(rel)
stale = sorted(ungated - on_disk)
for rel in missing:
    print('UNGATED ' + rel)
for rel in stale:
    print('STALE_UNGATED_ENTRY ' + rel)
sys.exit(1 if (missing or stale) else 0)
"
  [ "${status}" -eq 0 ] || {
    echo "${output}"
    echo "a document on disk is neither in BUDGETS nor in this test's deliberately-ungated list;"
    echo "add a budget (measure it first) or add it to \${ungated} with a reason. A STALE_UNGATED_ENTRY"
    echo "means the list names a file that no longer exists -- drop the entry."
    false
  }
}

@test "each line budget is exactly its file's longest line, so that ratchet has no slack" {
  # `line` is the one dimension lib/doc_size_check.py's BUDGETS comment says carries NO headroom:
  # "the longest line in a document can only ever get shorter". Nothing enforced that. The gate is
  # a one-sided `live > ceiling`, so shortening a long line without lowering its budget in the same
  # commit leaves a gap the line can silently grow back into -- and the claim in that comment would
  # be false without anything going red. `total` and `section` are deliberately NOT asserted here:
  # their headroom is the point (same comment: a budget that fires on every commit gets raised
  # reflexively until it means nothing).
  seen=0
  while IFS= read -r f; do
    run python3 -c "
import sys
sys.path.insert(0, '${BATS_TEST_DIRNAME}/lib')
from doc_size_check import budget_for, longest_line
print(longest_line(open('${f}').read())[0], budget_for('${f}')[2])
"
    [ "${status}" -eq 0 ] || { echo "${output}"; false; }
    live=$(printf '%s' "${output}" | cut -d' ' -f1)
    ceiling=$(printf '%s' "${output}" | cut -d' ' -f2)
    seen=$((seen + 1))
    [ "${live}" -eq "${ceiling}" ] \
      || { echo "slack in the line ratchet: ${f} longest ${live}, budget ${ceiling}"; false; }
  done < <(docs)
  # Without this the loop asserts nothing on an empty docs() and reports a clean ratchet -- the
  # exact hole doc-restatement-contract.bats's own no-slack test already closed with a `seen` guard.
  [ "${seen}" -gt 0 ] || { echo "no gated documents measured -- nothing was asserted"; false; }
}

@test "the gate bites on each of its three dimensions" {
  # One control per budget, because they fail independently and a checker that only ever enforced
  # the total would look identical from outside.
  #
  # Every expected number is READ FROM `BUDGETS`, never typed here. Hardcoding them meant this
  # control went red on any budget change and had to be edited to match -- a test whose expectation
  # is whatever the code now says stops being a test. Reading them keeps the control on the
  # BEHAVIOUR (does each dimension fire, does it name its own limit) and off the values.
  scratch="${BATS_TEST_TMPDIR}"
  eval "$(python3 -c "
import sys
sys.path.insert(0, '${BATS_TEST_DIRNAME}/lib')
from doc_size_check import BUDGETS
t, s, l = BUDGETS['agents/review-challenger.md']
print(f'B_TOTAL={t}; B_SECTION={s}; B_LINE={l}')
")"
  [ -n "${B_TOTAL}" ] && [ -n "${B_SECTION}" ] && [ -n "${B_LINE}" ]

  # total: a real gated path, padded past its total budget.
  mkdir -p "${scratch}/agents"
  { cat "${PLUGIN}/agents/review-challenger.md"; for i in $(seq $((B_TOTAL + 10))); do echo "pad ${i}"; done; } \
    > "${scratch}/agents/review-challenger.md"
  run python3 "${CHECK}" "${scratch}/agents/review-challenger.md"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"lines, budget ${B_TOTAL}"* ]]

  # section: one heading whose body runs past the per-section budget. The expected line count is
  # derived too -- heading, blank, N padding lines, and the empty line a trailing newline leaves.
  mkdir -p "${scratch}/sec/agents"
  pad=$((B_SECTION + 10))
  { echo "# t"; echo; for i in $(seq ${pad}); do echo "line ${i}"; done; } \
    > "${scratch}/sec/agents/review-challenger.md"
  run python3 "${CHECK}" "${scratch}/sec/agents/review-challenger.md"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"has $((pad + 3)) lines, budget ${B_SECTION}"* ]]

  # line: one character past the longest this file is allowed to carry.
  mkdir -p "${scratch}/ln/agents"
  python3 -c "
import pathlib, sys
pathlib.Path('${scratch}/ln/agents/review-challenger.md').write_text('x' * (${B_LINE} + 1) + '\n')"
  run python3 "${CHECK}" "${scratch}/ln/agents/review-challenger.md"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"single line of $((B_LINE + 1)) characters, budget ${B_LINE}"* ]]
}

@test "a heading inside a fenced code block is not counted as a section" {
  # The map reuses no_positional_line_refs' fence scanner precisely so a `# comment` in a bash
  # example does not split a section in two -- which would make an oversized section look compliant
  # by cutting it at a line that is not a heading at all.
  scratch="${BATS_TEST_TMPDIR}/fence.md"
  {
    echo "# real heading"
    echo
    echo '```bash'
    echo "# not a heading"
    echo '```'
  } > "${scratch}"
  run python3 -c "
import sys
sys.path.insert(0, '${BATS_TEST_DIRNAME}/lib')
from doc_size_check import section_map
m = section_map(open('${scratch}').read())
print(len(m), m[0][2])
"
  [ "${status}" -eq 0 ] || { echo "${output}"; false; }
  [[ "${output}" == "1 real heading" ]]
}

@test "a document whose bulk sits before its first heading still fires the section gate" {
  # If section_map starts at the first heading, everything above it is measured by nothing -- and
  # a document with NO heading produces an empty map, skipping the section dimension outright
  # while only `total` could ever fire. Both shapes are gated.
  eval "$(python3 -c "
import sys
sys.path.insert(0, '${BATS_TEST_DIRNAME}/lib')
from doc_size_check import BUDGETS
print('B_SECTION=%d' % BUDGETS['agents/review-challenger.md'][1])
")"
  pad=$((B_SECTION + 10))

  mkdir -p "${BATS_TEST_TMPDIR}/pre/agents"
  { for i in $(seq ${pad}); do echo "preamble ${i}"; done; echo "# a heading, far too late"; } \
    > "${BATS_TEST_TMPDIR}/pre/agents/review-challenger.md"
  run python3 "${CHECK}" "${BATS_TEST_TMPDIR}/pre/agents/review-challenger.md"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"section (preamble) has"* ]]
  # ...and the label carries no empty hash run where the level would be.
  [[ "${output}" != *"section  "* ]]

  mkdir -p "${BATS_TEST_TMPDIR}/none/agents"
  for i in $(seq ${pad}); do echo "no headings here ${i}"; done \
    > "${BATS_TEST_TMPDIR}/none/agents/review-challenger.md"
  run python3 "${CHECK}" "${BATS_TEST_TMPDIR}/none/agents/review-challenger.md"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"section (preamble) has"* ]]
}

@test "the map's sizes sum to the file's line count, which is what the docstring claims" {
  # The property the preamble row exists to make true. Asserted over the real gated documents, not
  # a fixture: the docstring stated it while it was false on every file with a preamble.
  while IFS= read -r f; do
    run python3 -c "
import sys
sys.path.insert(0, '${BATS_TEST_DIRNAME}/lib')
from doc_size_check import section_map
t = open('${f}').read()
print(sum(s for _, _, _, s in section_map(t)), len(t.split(chr(10))))
"
    [ "${status}" -eq 0 ] || { echo "${output}"; false; }
    total=$(printf '%s' "${output}" | cut -d' ' -f1)
    lines=$(printf '%s' "${output}" | cut -d' ' -f2)
    [ "${total}" -eq "${lines}" ] || { echo "${f}: sizes sum to ${total}, file has ${lines} lines"; false; }
  done < <(docs)
}

