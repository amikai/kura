#!/usr/bin/env bats
# Controls for lib/doc_move_audit.py, the tool that proves a documentation move lost nothing.
#
# It is the one tool in this set whose failure mode is a FALSE PASS: every other check reports a
# problem it found, this one reports the absence of one. So its own behaviour needs pinning harder
# than theirs, and the three-way below (clean -> red on a real loss -> clean again once the lines
# land somewhere) was run by hand during the de-bloat and is committed here so it stays run.

AUDIT="${BATS_TEST_DIRNAME}/lib/doc_move_audit.py"
REPO="${BATS_TEST_DIRNAME}/../../../../../.."

@test "an indented hash line is not normalised as a heading" {
  # Matching the heading pattern against a STRIPPED line would give `    # text` and `# text` the
  # same key, so a line could gain or lose its indentation and the audit would still report zero
  # lost. The module's own stated contract is that indentation is significant.
  run python3 -c "
import sys
sys.path.insert(0, '${BATS_TEST_DIRNAME}/lib')
from doc_move_audit import normalise
print(normalise('    # text') == normalise('# text'))
print(sorted(normalise('    # text')) == ['    # text'])
print(sorted(normalise('# text')) == ['# text'])
"
  [ "${status}" -eq 0 ] || { echo "${output}"; false; }
  [[ "${output}" == "False
True
True" ]]
}

@test "a column-0 heading is still compared by title, so re-levelling is not a loss" {
  # The other half of the same rule, and the reason it is not simply "compare raw lines": promoting
  # `### X` to `## X` when a section becomes a file of its own is the ordinary shape of the move
  # this tool audits, and reporting it would train the reader to ignore the output.
  run python3 -c "
import sys
sys.path.insert(0, '${BATS_TEST_DIRNAME}/lib')
from doc_move_audit import normalise
print(normalise('### X') == normalise('## X'))
print(normalise('### X') == normalise('### Y'))
"
  [ "${status}" -eq 0 ] || { echo "${output}"; false; }
  [[ "${output}" == "True
False" ]]
}

@test "a heading demoted to bare prose is a loss, not a match" {
  # The other half of THAT rule, and the reason the `#` run is collapsed to one rather than
  # removed. Stripping it put headings and prose in one namespace: `## X` at the base ref, replaced
  # by a bare `X`, keyed identically on both sides and the audit reported zero lost -- a structural
  # deletion invisible to the one tool here whose failure mode is a false pass. The unit assertion
  # and the end-to-end shape are both here on purpose; the assertion alone would leave the actual
  # reporting path untested for this case.
  run python3 -c "
import sys
sys.path.insert(0, '${BATS_TEST_DIRNAME}/lib')
from doc_move_audit import normalise
print(normalise('## X') == normalise('X'))
"
  [ "${status}" -eq 0 ] || { echo "${output}"; false; }
  [[ "${output}" == "False" ]]

  # Scratch repo, entered the same way the three-way test below does it: the audit resolves its ref
  # against the CWD, so a subshell `cd` with an absolute path would read this repository instead.
  work="${BATS_TEST_TMPDIR}/demote"
  mkdir -p "${work}"
  cd "${work}"
  git init -q .
  git config user.email t@example.com
  git config user.name t
  printf '## section title\n\nbody line\n' > src.md
  git add -A && git commit -qm base

  printf 'section title\n\nbody line\n' > src.md
  run python3 "${AUDIT}" HEAD --from src.md --to src.md
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"lost     1 line(s)"* ]]
  [[ "${output}" == *"- # section title"* ]]
  [[ "${output}" == *"+ section title"* ]]
}

@test "clean, then red on a real loss, then clean once the lines reach a destination" {
  # The three-way. Run against a scratch git repo rather than this one, so it neither depends on
  # nor disturbs the working tree.
  work="${BATS_TEST_TMPDIR}/repo"
  mkdir -p "${work}"
  cd "${work}"
  git init -q .
  git config user.email t@example.com
  git config user.name t
  python3 -c "
import pathlib
pathlib.Path('doc.md').write_text('\n'.join(f'line {i}' for i in range(40)) + '\n')"
  git add -A && git commit -qm base

  # 1. nothing moved -> clean
  run python3 "${AUDIT}" HEAD --from doc.md --to doc.md
  [ "${status}" -eq 0 ] || { echo "${output}"; false; }
  [[ "${output}" == *"lost     0 line(s)"* ]]
  [[ "${output}" == *"added    0 line(s)"* ]]

  # 2. ten lines deleted and sent nowhere -> red, and they are named
  python3 -c "
import pathlib
p = pathlib.Path('doc.md'); l = p.read_text().split('\n'); del l[10:20]; p.write_text('\n'.join(l))"
  run python3 "${AUDIT}" HEAD --from doc.md --to doc.md
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"lost     10 line(s)"* ]]
  [[ "${output}" == *"- line 10"* ]]

  # 3. the same ten lines land in a destination -> clean again
  python3 -c "
import pathlib
pathlib.Path('moved.md').write_text('\n'.join(f'line {i}' for i in range(10, 20)) + '\n')"
  run python3 "${AUDIT}" HEAD --from doc.md --to doc.md moved.md
  [ "${status}" -eq 0 ] || { echo "${output}"; false; }
  [[ "${output}" == *"lost     0 line(s)"* ]]
}

@test "naming the source in --to as well does not double-count what stayed" {
  # `--from X --to X` is the obvious way to write "and it is also its own destination". Counting X
  # twice would put one whole copy of the surviving file into the `added` list, burying the real
  # additions.
  work="${BATS_TEST_TMPDIR}/dedupe"
  mkdir -p "${work}"
  cd "${work}"
  git init -q .
  git config user.email t@example.com
  git config user.name t
  printf 'a\nb\nc\n' > doc.md
  git add -A && git commit -qm base

  run python3 "${AUDIT}" HEAD --from doc.md --to doc.md
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"added    0 line(s)"* ]]
}

@test "a stale --deleted allowlist entry is an error, not a silent pass" {
  # An allowlist line describing a deletion that did not happen is stale, and would silence a real
  # loss later. It has to be as loud as the loss itself.
  work="${BATS_TEST_TMPDIR}/stale"
  mkdir -p "${work}"
  cd "${work}"
  git init -q .
  git config user.email t@example.com
  git config user.name t
  printf 'kept one\nkept two\n' > doc.md
  git add -A && git commit -qm base
  printf 'a line that was never here\n' > deleted.txt

  run python3 "${AUDIT}" HEAD --from doc.md --to doc.md --deleted deleted.txt
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"stale    1 allowlist line(s)"* ]]
  [[ "${output}" == *"a line that was never here"* ]]
}
