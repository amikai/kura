#!/usr/bin/env bats
# The agent docs, SKILL.md, the comment lines of the scripts, bats files, test helper and Python
# helpers, and the Python docstrings state what the code does now. This suite scans them for what
# rots there: pointers to an issue, a PR, a plan task or a past run, and before/after narrative.
# History lives in references/incidents.md, which is not scanned. Code files are scanned on
# full-line comments only, with a narrower reference pattern: `round N` and `task N` also name
# runtime fixtures there, and trailing comments mix with string literals. `now` stays free because
# it also describes present runtime state. The markers that ambiguous_lines matches can also name a
# present thing, and a regex cannot tell that use from history, so their line count is capped
# instead of banned.
# Copilot's `Previously missed` heading is the one allowed use of that word, and other markers on
# the same line still match. In the docs a hyphenated round number stays free because it names
# runtime state. In the full-line comments of the scripts, bats files, test helper and Python
# helpers, and in the Python docstrings, `round N` and `round-N` plus every reference the code
# pattern names -- `PR #N`, `pull request #N`, `issue #N`, a bare `#N` and a repo-prefixed `repo#N`
# -- are capped at a ceiling, so a fixture's round is written as `round: N` or "the first round".
# Other Python string literals stay outside that count.

DOCS=("${BATS_TEST_DIRNAME}"/../../../../agents/*.md "${BATS_TEST_DIRNAME}"/../../SKILL.md)

REFS='(issue|PR|pull request) ?#[0-9]+|(^|[^[:alnum:]_])round ?#?[0-9]+|[A-Za-z0-9_.-]+#[0-9]+|(^|[^[:alnum:]_])task ?#?[0-9]+|(^|[^[:alnum:]<&/])#[0-9]+|github\.com/charliie-dev/[[:alnum:]_.-]+/(issues|pull)/[0-9]+'
CODE_REFS='(issue|PR|pull request) ?#[0-9]+|[A-Za-z0-9_.-]+#[0-9]+|(^|[^[:alnum:]<&/])#[0-9]+|github\.com/charliie-dev/[[:alnum:]_.-]+/(issues|pull)/[0-9]+'
CODE=("${BATS_TEST_DIRNAME}"/../*.sh "${BATS_TEST_DIRNAME}"/*.bats)
AMBIGUOUS_CEILING=10
ROUND_REFS='(^|[^[:alnum:]_])round[- ][0-9]+([^[:alnum:]_]|$)|'"${CODE_REFS}"
ROUND_REF_CODE=("${CODE[@]}" "${BATS_TEST_DIRNAME}"/../*.py "${BATS_TEST_DIRNAME}"/test_helper.bash
  "${BATS_TEST_DIRNAME}"/lib/*.py "${BATS_TEST_DIRNAME}"/replay/*.py)
ROUND_REF_CEILING=0
CODE_AMBIGUOUS_CEILING=13
AMBIGUOUS='no longer|(^|[^[:alnum:]_])the old([^[:alnum:]_]|$)'
NARRATIVE='(^|[^[:alnum:]_])used to([^[:alnum:]_]|$)|(^|[^[:alnum:]_])(is|are) now([^[:alnum:]_]|$)|since-removed|dogfood|missed twice|replaces an instruction|earlier revision|was tried|replaced hand-written|was getting|(^|[^[:alnum:]_])previously([^[:alnum:]_]|$)|(before the fix|this change)([^[:alnum:]_]|$)|(^|[^[:alnum:]_])historic([^[:alnum:]_]|$)|(^|[^[:alnum:]_])went from([^[:alnum:]_]|$)'

# KEEP_DOCSTRINGS <source.py> <comments-copy> -- copy each docstring's lines from the source into
# the comment-only copy, at the same line numbers.
KEEP_DOCSTRINGS='import ast, sys
src, out = sys.argv[1], sys.argv[2]
lines = open(src).read().split("\n")
kept = open(out).read().split("\n")
for node in ast.walk(ast.parse("\n".join(lines))):
    body = getattr(node, "body", None)
    if (isinstance(node, (ast.Module, ast.ClassDef, ast.FunctionDef, ast.AsyncFunctionDef)) and body
            and isinstance(body[0], ast.Expr) and isinstance(body[0].value, ast.Constant)
            and isinstance(body[0].value.value, str)):
        for i in range(body[0].lineno - 1, body[0].end_lineno):
            kept[i] = lines[i]
open(out, "w").write("\n".join(kept))'

# scan <regex> <file>... -- matching lines, and adjacent line pairs that match only when joined
# with a space, so a marker that a wrap splits still matches. The allowed `Previously missed`
# heading text is removed before the match.
scan() {
  RE="$1" awk '
    function hit(s) { gsub(/Previously missed/, "", s); return tolower(s) ~ tolower(ENVIRON["RE"]) }
    FNR == 1 { prev = ""; pm = 1 }
    { m = hit($0)
      if (m) print FILENAME ":" FNR ": " $0
      else if (!pm && hit(prev " " $0)) print FILENAME ":" FNR - 1 "-" FNR ": " prev " " $0
      prev = $0; pm = m }' "${@:2}"
}

# code_scan <regex> <file>... -- scan over the full-line comments of each file, minus the shebang.
# Each file is copied with its comment text kept and every other line blank, so line numbers stay
# true, a wrapped phrase inside one comment block still joins, and code lines and file starts break
# the join. Only a marker run followed by a space or the line end is stripped, so a comment that
# opens with a bare issue reference keeps its hash. Trailing comments stay out because they mix
# with string literals. A Python file also keeps its module, class and function docstring lines,
# read with ast (end_lineno needs Python 3.8), because docstrings are comments; its other string
# literals stay out.
code_scan() {
  local dir file
  dir=$(mktemp -d "${BATS_TEST_TMPDIR}/comments.XXXXXX")
  for file in "${@:2}"; do
    awk '/^[[:space:]]*#/ && !(FNR == 1 && /^#!/) { sub(/^[[:space:]]*#+([[:space:]]|$)/, ""); print; next }
         { print "" }' "${file}" > "${dir}/$(basename "${file}")"
    case "${file}" in
      *.py) python3 -I -c "${KEEP_DOCSTRINGS}" "${file}" "${dir}/$(basename "${file}")" ;;
    esac
  done
  (cd "${dir}" && scan "$1" *)
}

# ambiguous_lines <file>... -- how many lines or wrapped line pairs match the
# ambiguous-marker regex.
ambiguous_lines() {
  scan "${AMBIGUOUS}" "$@" | wc -l
}

# bites <regex> <planted-line> -- the scan finds exactly the planted line in a copy of SKILL.md.
bites() {
  local copy="${BATS_TEST_TMPDIR}/copy.md"
  cp "${BATS_TEST_DIRNAME}/../../SKILL.md" "${copy}"
  printf '%s\n' "$2" >> "${copy}"
  [ "$(scan "$1" "${copy}" | wc -l)" -eq 1 ]
}

@test "no issue or PR reference in the agent docs or SKILL.md" {
  hits=$(scan "${REFS}" "${DOCS[@]}")
  [ -z "${hits}" ] || { echo "${hits}"; false; }
  bites "${REFS}" 'The hatch is intercepted (issue #114) before a script sees it.'
  bites "${REFS}" 'The clerk missed this thread in round 3.'
  bites "${REFS}" 'The hatch is intercepted (`#114`) before a script sees it.'
  bites "${REFS}" 'The clerk missed this thread in Task 4.'
  bites "${REFS}" 'Previously missed: issue #114 fired here.'
  bites "${REFS}" 'The hatch is intercepted (meta#533) before a script sees it.'
  bites "${REFS}" 'The rule comes from https://github.com/charliie-dev/meta/pull/309#discussion_r4180690944.'
}

@test "no before/after narrative in the agent docs or SKILL.md" {
  hits=$(scan "${NARRATIVE}" "${DOCS[@]}")
  [ -z "${hits}" ] || { echo "${hits}"; false; }
  bites "${NARRATIVE}" 'This replaces an instruction that the clerk used to follow.'
  bites "${NARRATIVE}" 'Previously missed: the clerk used to skip it.'
  bites "${NARRATIVE}" 'This script replaced hand-written `jq` that was getting the field wrong.'
  bites "${NARRATIVE}" 'This change moves the reply before the fix lands.'
  bites "${NARRATIVE}" 'The step behaves the way the clerk used to'
  bites "${NARRATIVE}" 'In the historic local reproduction, the dispatch skipped the role.'
  bites "${NARRATIVE}" $'The clerk used\nto skip the thread.'
  bites "${NARRATIVE}" 'A covered document went from no shared runs to several.'
  n=$(ambiguous_lines "${DOCS[@]}")
  [ "${n}" -le "${AMBIGUOUS_CEILING}" ] \
    || { echo "no longer / the old: ${n} lines, ceiling ${AMBIGUOUS_CEILING}"; false; }
  local planted="${BATS_TEST_TMPDIR}/planted.md"
  for line in 'The clerk no longer posts a summary.' 'The old recovery remains legal.'; do
    printf '%s\n' "${line}" > "${planted}"
    [ "$(ambiguous_lines "${DOCS[@]}" "${planted}")" -gt "${AMBIGUOUS_CEILING}" ]
  done
}

@test "no issue or PR reference or before/after narrative in script, bats and helper comments" {
  hits=$(code_scan "${CODE_REFS}" "${CODE[@]}")
  [ -z "${hits}" ] || { echo "${hits}"; false; }
  hits=$(code_scan "${NARRATIVE}" "${ROUND_REF_CODE[@]}")
  [ -z "${hits}" ] || { echo "${hits}"; false; }
  # The scan bites on a planted comment line and on a phrase a wrap splits across two comment
  # lines, and leaves string literals and trailing comments alone.
  local copy="${BATS_TEST_TMPDIR}/copy.sh"
  cp "${BATS_TEST_DIRNAME}/../close-phase.sh" "${copy}"
  printf '%s\n' '# fixed in issue #123' 'true' '#123 guard here' 'true' '# this used to fail' 'true' \
    '# this used' '# to fail' \
    'echo "fixed in issue #123, this used to fail"' 'true # fixed in issue #123, used to fail' >> "${copy}"
  [ "$(code_scan "${CODE_REFS}" "${copy}" | wc -l)" -eq 2 ]
  [ "$(code_scan "${NARRATIVE}" "${copy}" | wc -l)" -eq 2 ]
  # The narrative scan also bites on a Python comment and a docstring, and leaves a Python string
  # literal alone.
  local planted_py="${BATS_TEST_TMPDIR}/narrative.py"
  printf '%s\n' '# this used to fail' 'x = 1' 'def f():' '    """The helper used to fail."""' \
    'y = "this used to fail"' > "${planted_py}"
  [ "$(code_scan "${NARRATIVE}" "${planted_py}" | wc -l)" -eq 2 ]
  n=$(code_scan "${AMBIGUOUS}" "${ROUND_REF_CODE[@]}" | wc -l)
  [ "${n}" -le "${CODE_AMBIGUOUS_CEILING}" ] \
    || { echo "no longer / the old in comments: ${n} lines, ceiling ${CODE_AMBIGUOUS_CEILING}"; false; }
  printf '%s\n' 'true' '# the old guard returned green' > "${BATS_TEST_TMPDIR}/planted.sh"
  [ "$(code_scan "${AMBIGUOUS}" "${ROUND_REF_CODE[@]}" "${BATS_TEST_TMPDIR}/planted.sh" | wc -l)" \
    -gt "${CODE_AMBIGUOUS_CEILING}" ]
}

@test "review-round, PR and issue references in script, bats and helper comments stay at the ceiling" {
  hits=$(code_scan "${ROUND_REFS}" "${ROUND_REF_CODE[@]}")
  n=$(code_scan "${ROUND_REFS}" "${ROUND_REF_CODE[@]}" | wc -l)
  [ "${n}" -le "${ROUND_REF_CEILING}" ] \
    || { echo "${hits}"; echo "round/PR/issue refs: ${n} lines, ceiling ${ROUND_REF_CEILING}"; false; }
  # The scan bites on a docstring, on a planted comment line, on a reference a wrap splits across
  # two comment lines, on a spelled-out pull request, and on a bare and a repo-prefixed number in a
  # comment and in a docstring; it leaves other string literals alone and lifts the count over the
  # ceiling.
  local planted="${BATS_TEST_TMPDIR}/planted.py"
  printf '%s\n' '"""Fixed in PR #12."""' 'x = 1' '# the analyst found this in round 3' 'x = 2' \
    '# fixed in round' '# 3 here' 'x = 3' '# fixed in pull request #12' 'x = 4' '#123 guard' \
    'x = 5' '# see meta#533' 'def f():' '    """Bare #123 here."""' 'def g():' \
    '    """See meta#533."""' 'y = "fixed in round 3 for PR #12"' 'z = "#123 meta#533"' \
    > "${planted}"
  [ "$(code_scan "${ROUND_REFS}" "${planted}" | wc -l)" -eq 8 ]
  n=$(code_scan "${ROUND_REFS}" "${ROUND_REF_CODE[@]}" "${planted}" | wc -l)
  [ "${n}" -gt "${ROUND_REF_CEILING}" ]
}
