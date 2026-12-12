#!/usr/bin/env bats
# CLI controls for leading headers versus SKILL.md.

CHECK="${BATS_TEST_DIRNAME}/lib/header_restatement_check.py"
CEILINGS="${BATS_TEST_DIRNAME}/fixtures/header_restatement.ceilings"

setup() {
  scratch="${BATS_TEST_TMPDIR}/repo"
  skill="plugins/copilot-tools/skills/review-loop"
  shell="${skill}/scripts/control.sh"
  helper="${skill}/scripts/tests/lib/control.py"
  copy='Only published review comments become findings for the current head.'
  mkdir -p "${scratch}/.claude-plugin" "${scratch}/${skill}/scripts/tests/lib"
  printf '{}\n' > "${scratch}/.claude-plugin/marketplace.json"
  cat > "${scratch}/${skill}/SKILL.md" <<EOF
---
name: review-loop
description: Review contract.
---

# Review loop

${copy}
EOF
  printf '#!/usr/bin/env bash\n# Local shell control.\ntrue\n' > "${scratch}/${shell}"
  printf '"""Local helper control."""\nimport sys\n' > "${scratch}/${helper}"
  printf '%s\t0\n' "${shell}" "${helper}" > "${scratch}/ceilings"
}

assert_copy_refused() {
  run python3 "${CHECK}" "${scratch}/ceilings"
  [ "${status}" -eq 1 ] || { echo "${output}"; false; }
  [[ "${output}" == *"${1}"* ]]
  [[ "${output}" == *"${skill}/SKILL.md"* ]]
  [[ "${output}" == *"1 distinct 10-word runs"* ]]
  [[ "${output}" == *"ceiling 0"* ]]
  [[ "${output}" == *"only published review comments become findings for the current head"* ]]
}

assert_invalid_both() {
  for mode in gate measure; do
    args=()
    [ "${mode}" = gate ] || args=(--measure)
    run python3 "${CHECK}" "${args[@]}" "${scratch}/ceilings"
    [ "${status}" -eq 1 ] || { echo "${mode}: ${output}"; false; }
    [[ "${output}" == *"${1}"* ]] || { echo "${output}"; false; }
    [[ "${output}" != *Traceback* ]]
  done
}

assert_no_slack() {
  local line seen=0
  while IFS= read -r line; do
    if [[ "${line}" =~ ^[[:space:]]*([0-9]+)[[:space:]]+\(ceiling[[:space:]]+([0-9]+)\) ]]; then
      seen=$((seen + 1))
      [ "${BASH_REMATCH[1]}" -eq "${BASH_REMATCH[2]}" ] \
        || { echo "slack in the ratchet: ${line}"; return 1; }
    fi
  done <<< "${1}"
  [ "${seen}" -gt 0 ] || { echo 'no measured ceiling rows'; return 1; }
}

assert_gate_clean() {
  run python3 "${CHECK}" "${scratch}/ceilings"
  [ "${status}" -eq 0 ] || { echo "${output}"; false; }
  [ -z "${output}" ]
}

@test "no header copies more of SKILL than its recorded ceiling" {
  run python3 "${CHECK}" "${CEILINGS}"
  [ "${status}" -eq 0 ] || { echo "${output}"; false; }
  [ -z "${output}" ]
}

@test "live header measurements equal ceilings with no slack" {
  run python3 "${CHECK}" --measure "${CEILINGS}"
  [ "${status}" -eq 0 ] || { echo "${output}"; false; }
  assert_no_slack "${output}"
}

@test "reductions pass the gate but require lowering the no-slack fixture" {
  printf '# %s\ntrue\n' "${copy}" > "${scratch}/${shell}"
  printf '%s\t1\n%s\t0\n' "${shell}" "${helper}" > "${scratch}/ceilings"
  assert_gate_clean
  run python3 "${CHECK}" --measure "${scratch}/ceilings"
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"source=${skill}/SKILL.md"* ]]
  [[ "${output}" == *"only published review comments become findings for the current head"* ]]
  assert_no_slack "${output}"

  printf '# Local contract.\ntrue\n' > "${scratch}/${shell}"
  assert_gate_clean
  run python3 "${CHECK}" --measure "${scratch}/ceilings"
  [ "${status}" -eq 0 ]
  run assert_no_slack "${output}"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *'slack in the ratchet:'*"${shell}"* ]]

  printf '%s\t0\n' "${shell}" "${helper}" > "${scratch}/ceilings"
  assert_gate_clean
  run python3 "${CHECK}" --measure "${scratch}/ceilings"
  [ "${status}" -eq 0 ]
  assert_no_slack "${output}"
}

@test "the no-slack assertion rejects empty measurement output" {
  run assert_no_slack ''
  [ "${status}" -eq 1 ]
  [[ "${output}" == *'no measured ceiling rows'* ]]
}

@test "a copied shell header exceeds its ceiling with source and target evidence" {
  printf '#!/usr/bin/env bash\n# %s\ntrue\n' "${copy}" > "${scratch}/${shell}"
  assert_copy_refused "${shell}"
}

@test "a copied Python docstring exceeds its ceiling with source and target evidence" {
  printf '#!/usr/bin/env python3\n"""%s"""\nimport sys\n' "${copy}" > "${scratch}/${helper}"
  assert_copy_refused "${helper}"
}

@test "new shell scripts and Python helpers require ceiling rows in gate and measure" {
  for target in "${skill}/scripts/new.sh" "${skill}/scripts/tests/lib/new.py"; do
    printf '# %s\n' "${copy}" > "${scratch}/${target}"
    for mode in gate measure; do
      args=()
      [ "${mode}" = gate ] || args=(--measure)
      run python3 "${CHECK}" "${args[@]}" "${scratch}/ceilings"
      [ "${status}" -eq 1 ] || { echo "${output}"; false; }
      [[ "${output}" == *"${target}: on disk in the covered header set but named in no ceilings row"* ]]
    done
    rm "${scratch}/${target}"
  done
}

@test "plain raw and unicode triple docstrings include leading comments and blank lines" {
  for prefix in '' r R u U; do
    for quote in '"""' "'''"; do
      printf '#!/usr/bin/env python3\n# Local preface.\n\n%s%s\n%s\n%s\nimport sys\n' \
        "${prefix}" "${quote}" "${copy}" "${quote}" > "${scratch}/${helper}"
      assert_copy_refused "${helper}"
    done
  done
}

@test "single-quoted module docstrings cannot hide copied runs behind a leading comment" {
  for prefix in '' r R u U; do
    for quote in '"' "'"; do
      printf '# Local preface.\n%s%s%s%s\nimport sys\n' \
        "${prefix}" "${quote}" "${copy}" "${quote}" > "${scratch}/${helper}"
      assert_copy_refused "${helper}"
    done
  done
}

@test "parenthesized module docstrings cannot hide copied runs behind leading comments" {
  for form in '("%s")' $'(\nr"""%s"""\n)' '((u"%s"))' $'(\n# Local grouping.\n(\n"%s"\n)\n)'; do
    {
      printf '# Local preface.\n'
      printf "${form}" "${copy}"
      printf '\nimport sys\n'
    } > "${scratch}/${helper}"
    assert_copy_refused "${helper}"
    run python3 "${CHECK}" --measure "${scratch}/ceilings"
    [ "${status}" -eq 0 ] || { echo "${output}"; false; }
    [[ "${output}" == *'1  (ceiling     0)'*"${helper}"* ]]
  done
}

@test "leading line joins and form feeds preserve docstring measurement and adjacency rejection" {
  for leading in $'\\\n' $'\f' $'\\\n\\\n' $'\\\n\n' $'\\\n# Local joining.\n' $'\f\\\n\f'; do
    for form in '"%s"' '("%s")' $'(\\\n r"""%s"""\\\n)' '((u"%s"))'; do
      {
        printf '# Local preface.\n%s' "${leading}"
        printf "${form}" "${copy}"
        printf '\nimport sys\n'
      } > "${scratch}/${helper}"
      run python3 -c 'import ast, pathlib, sys; assert ast.get_docstring(ast.parse(pathlib.Path(sys.argv[1]).read_text())) == sys.argv[2]' \
        "${scratch}/${helper}" "${copy}"
      [ "${status}" -eq 0 ] || { echo "${output}"; false; }
      assert_copy_refused "${helper}"
      run python3 "${CHECK}" --measure "${scratch}/ceilings"
      [ "${status}" -eq 0 ] || { echo "${output}"; false; }
      [[ "${output}" == *'1  (ceiling     0)'*"${helper}"* ]]
    done
    printf '# Local preface.\n%s("Local preface." "%s")\n' "${leading}" "${copy}" > "${scratch}/${helper}"
    assert_invalid_both "${helper}: adjacent leading string literals are unsupported"
    printf '# Local preface.\n%sb"""unfinished\n' "${leading}" > "${scratch}/${helper}"
    assert_gate_clean
  done
}

@test "parenthesized tuples and noninitial strings are implementation rather than docstrings" {
  for form in '("%s",)' '(("%s",))' '(42, "%s")' '("%s" "suffix",)' \
    $'import sys\n("%s")' $'("Local preface."); ("%s")'; do
    {
      printf '# Local preface.\n'
      printf "${form}" "${copy}"
      printf '\n'
    } > "${scratch}/${helper}"
    assert_gate_clean
  done
}

@test "parenthesized docstrings preserve adjacency rejection and fail on unclosed grouping" {
  printf '# Local preface.\n("Local preface."\n"%s")\n' "${copy}" > "${scratch}/${helper}"
  assert_invalid_both "${helper}: adjacent leading string literals are unsupported"
  printf '# Local preface.\n("%s"\n' "${copy}" > "${scratch}/${helper}"
  assert_invalid_both "${helper}: malformed leading docstring"
}

@test "unterminated supported single-quoted strings fail with and without grouping" {
  for prefix in '' r R u U; do
    for quote in '"' "'"; do
      for grouping in '' '(' '(('; do
        for ending in '' $'\n'; do
          printf '# Local preface.\n%s%s%s%s%s' \
            "${grouping}" "${prefix}" "${quote}" "${copy}" "${ending}" > "${scratch}/${helper}"
          assert_invalid_both "${helper}: malformed leading docstring"
        done
      done
    done
  done
}

@test "mismatched and extra docstring closing delimiters fail rather than score zero" {
  for form in '("%s"]' '("%s"))' '"%s"]' '(("%s"})'; do
    {
      printf '# Local preface.\n'
      printf "${form}" "${copy}"
      printf '\n'
    } > "${scratch}/${helper}"
    assert_invalid_both "${helper}: malformed leading docstring"
  done
}

@test "unsupported incomplete bytes and formatted strings remain implementation" {
  for prefix in b B rb br f F rf fr; do
    for grouping in '' '(' $'(\n# Local grouping.\n('; do
      printf '# Local preface.\n%s%s"""unfinished\n' \
        "${grouping}" "${prefix}" > "${scratch}/${helper}"
      assert_gate_clean
    done
  done
}

@test "adjacent leading Python strings fail loudly in gate and measure" {
  for continuation in \
    '"""Only published review comments become findings for the current head."""' \
    "r'Only published review comments become findings for the current head.'" \
    $'\\\n"""Only published review comments become findings for the current head."""'; do
    printf '"""Local preface. """ %s\nimport sys\n' "${continuation}" > "${scratch}/${helper}"
    assert_invalid_both "${helper}: adjacent leading string literals are unsupported"
  done
}

@test "separate Python expressions after a docstring remain outside the header" {
  for separator in $'\n' '; '; do
    printf '"""Local preface."""%s"""%s"""\nimport sys\n' \
      "${separator}" "${copy}" > "${scratch}/${helper}"
    assert_gate_clean
  done
  printf '"""Local preface."""\nvalue = (\n' > "${scratch}/${helper}"
  assert_gate_clean
}

@test "Python comments before and after the initial docstring are in the header" {
  printf '# %s\n\n"""Local docstring."""\nimport sys\n' "${copy}" > "${scratch}/${helper}"
  assert_copy_refused "${helper}"
  printf '"""Local docstring."""\n\n# %s\nimport sys\n' "${copy}" > "${scratch}/${helper}"
  assert_copy_refused "${helper}"
}

@test "comments can carry a copied run across the comment to docstring boundary" {
  cat > "${scratch}/${helper}" <<'PY'
# Only published review comments become

r"""findings for the current head."""
import sys
PY
  assert_copy_refused "${helper}"
}

@test "only the initial shebang is excluded and later hash-bang lines remain comments" {
  for target in "${shell}" "${helper}"; do
    cp "${scratch}/${target}" "${scratch}/saved-header"
    printf '#!/usr/bin/env ignored %s\n# Local contract.\n' "${copy}" > "${scratch}/${target}"
    assert_gate_clean
    printf '# Local preface.\n#! %s\n' "${copy}" > "${scratch}/${target}"
    assert_copy_refused "${target}"
    cp "${scratch}/saved-header" "${scratch}/${target}"
  done
}

@test "shell headers span blank lines but stop before implementation comments and heredocs" {
  printf '#!/usr/bin/env bash\n\n# Only published review comments become\n\n# findings for the current head.\ntrue\n' \
    > "${scratch}/${shell}"
  assert_copy_refused "${shell}"
  printf '#!/usr/bin/env bash\n# Local contract.\ntrue # %s\n# %s\ncat <<EOF\n%s\nEOF\n' \
    "${copy}" "${copy}" "${copy}" > "${scratch}/${shell}"
  assert_gate_clean
}

@test "Python implementation comments and noninitial strings are outside the header" {
  for implementation in \
    "import sys # ${copy}" \
    "value = \"\"\"${copy}\"\"\"" \
    "f\"\"\"${copy}\"\"\"" \
    "b\"\"\"${copy}\"\"\""; do
    printf '# Local contract.\n%s\n# %s\n"""%s"""\n' \
      "${implementation}" "${copy}" "${copy}" > "${scratch}/${helper}"
    assert_gate_clean
  done
}

@test "a closing docstring line excludes trailing implementation and its inline comment" {
  printf '"""Local contract."""; value = 1 # %s\n# %s\n' \
    "${copy}" "${copy}" > "${scratch}/${helper}"
  assert_gate_clean
  printf '"""Local contract.""" # %s\nimport sys\n' "${copy}" > "${scratch}/${helper}"
  assert_gate_clean
}

@test "escaped triple quotes do not prematurely terminate the leading docstring" {
  cat > "${scratch}/${helper}" <<'PY'
"""Local escaped delimiter: \"""
Only published review comments become findings for the current head.
"""
import sys
PY
  assert_copy_refused "${helper}"
}

@test "missing files and existing files outside the population are stale coverage" {
  printf '%s\t0\n' "${skill}/scripts/missing.sh" >> "${scratch}/ceilings"
  assert_invalid_both "${skill}/scripts/missing.sh: named in the ceilings file but not on disk"
  printf '%s\t0\n' "${shell}" "${helper}" > "${scratch}/ceilings"
  printf '# %s\n' "${copy}" > "${scratch}/${skill}/scripts/tests/outside.sh"
  printf '%s\t0\n' "${skill}/scripts/tests/outside.sh" >> "${scratch}/ceilings"
  assert_invalid_both "${skill}/scripts/tests/outside.sh: named in the ceilings file but outside the covered header set"
}

@test "only direct runtime shell scripts and direct Python test helpers are covered" {
  mkdir -p "${scratch}/${skill}/scripts/nested" "${scratch}/${skill}/scripts/tests/lib/nested"
  for target in scripts/runtime.py scripts/tests/outside.sh scripts/tests/control.bats \
    scripts/nested/control.sh scripts/tests/lib/outside.sh scripts/tests/lib/nested/control.py; do
    printf '# %s\n' "${copy}" > "${scratch}/${skill}/${target}"
  done
  mkdir "${scratch}/${skill}/scripts/directory.sh"
  assert_gate_clean
}

@test "empty comments-only and malformed fixtures fail in gate and measure" {
  : > "${scratch}/ceilings"
  assert_invalid_both 'no ceilings found'
  printf '# Fixture comment.\n\n' > "${scratch}/ceilings"
  assert_invalid_both 'no ceilings found'
  for row in "${shell} 0" $'\t0' "${shell}"$'\tnope' "${shell}"$'\t-1' "${shell}"$'\t0\textra'; do
    printf '%s\n' "${row}" > "${scratch}/ceilings"
    assert_invalid_both 'invalid ceiling row'
  done
  printf '%s\t0\n' "${shell}" "${shell}" > "${scratch}/ceilings"
  assert_invalid_both "duplicate ceiling for ${shell}"
}

@test "missing empty and malformed SKILL sources fail in gate and measure" {
  for content in '' "${copy}" \
    $'---\nname: review-loop\ndescription: Missing terminator.' \
    $'---\nname: other\ndescription: Wrong skill.\n---\n# Review loop\nBody.' \
    $'---\nname: review-loop\ndescription:\n---\n# Review loop\nBody.' \
    $'---\nname: review-loop\ndescription: [unterminated\n---\n# Review loop\nBody.' \
    $'---\nname: review-loop\ndescription: Review contract.\n---\n' \
    $'---\nname: review-loop\ndescription: Review contract.\n---\n# Heading only\n'; do
    printf '%s\n' "${content}" > "${scratch}/${skill}/SKILL.md"
    assert_invalid_both "${skill}/SKILL.md: malformed or empty source"
  done
  rm "${scratch}/${skill}/SKILL.md"
  assert_invalid_both "${skill}/SKILL.md"
}

@test "plain descriptions reject colon delimiters but preserve URLs and inline colons" {
  for description in 'Review: broken mapping.' $'Review:\tbroken mapping.' 'Review:'; do
    cat > "${scratch}/${skill}/SKILL.md" <<EOF
---
name: review-loop
description: ${description}
---
# Review loop

${copy}
EOF
    assert_invalid_both "${skill}/SKILL.md: malformed or empty source"
  done
  for description in 'Review https://example.test:443/docs.' 'Review key:value.' \
    'Review # comment: ignored.' $'Review\t# comment: ignored.'; do
    cat > "${scratch}/${skill}/SKILL.md" <<EOF
---
name: review-loop
description: ${description}
---
# Review loop

${copy}
EOF
    assert_gate_clean
    run python3 "${CHECK}" --measure "${scratch}/ceilings"
    [ "${status}" -eq 0 ] || { echo "${output}"; false; }
    assert_no_slack "${output}"
  done
}

@test "short body cannot borrow frontmatter words to manufacture source runs" {
  cat > "${scratch}/${skill}/SKILL.md" <<EOF
---
name: review-loop
description: ${copy}
---
# Short

Tiny body.
EOF
  assert_invalid_both "no 10-word runs in ${skill}/SKILL.md body"
}

@test "missing textual headers never silently score zero" {
  for target in "${shell}" "${helper}"; do
    cp "${scratch}/${target}" "${scratch}/saved-header"
    for content in '' $'\n#\n# !!!\n' '#!/usr/bin/env bash' 'import sys # implementation' 'true # implementation'; do
      printf '%s\n' "${content}" > "${scratch}/${target}"
      assert_invalid_both "${target}: no extracted textual header"
    done
    cp "${scratch}/saved-header" "${scratch}/${target}"
  done
  printf '"""   """\nimport sys\n' > "${scratch}/${helper}"
  assert_invalid_both "${helper}: no extracted textual header"
}

@test "an unterminated initial Python docstring is a loud header error" {
  printf '# Local preface.\nr"""%s\n' "${copy}" > "${scratch}/${helper}"
  assert_invalid_both "${helper}: malformed leading docstring"
}

@test "short runs and intact filenames do not become copied ten-word runs" {
  printf '# Only published review comments become findings for the current\ntrue\n' > "${scratch}/${shell}"
  assert_gate_clean
  names='alpha.sh beta.sh gamma.sh delta.sh epsilon.sh'
  printf '\n%s\n' "${names}" >> "${scratch}/${skill}/SKILL.md"
  printf '# %s\ntrue\n' "${names}" > "${scratch}/${shell}"
  assert_gate_clean
}

@test "fixture location uses the marketplace marker and a missing marker fails both modes" {
  mkdir -p "${scratch}/arbitrary/depth"
  cp "${scratch}/ceilings" "${scratch}/arbitrary/depth/ceilings"
  run python3 "${CHECK}" "${scratch}/arbitrary/depth/ceilings"
  [ "${status}" -eq 0 ] || { echo "${output}"; false; }
  [ -z "${output}" ]
  rm "${scratch}/.claude-plugin/marketplace.json"
  assert_invalid_both 'no .claude-plugin/marketplace.json'
}

@test "the CLI rejects missing extra and unsupported arguments" {
  run python3 "${CHECK}"
  [ "${status}" -eq 2 ]
  [[ "${output}" == *'[--measure] <ceilings-file>'* ]]
  run python3 "${CHECK}" --unknown "${scratch}/ceilings"
  [ "${status}" -eq 2 ]
  run python3 "${CHECK}" "${scratch}/ceilings" extra
  [ "${status}" -eq 2 ]
}

@test "repeated wrapped and case changed copies count distinct runs with trailing punctuation ignored" {
  cat > "${scratch}/${helper}" <<'PY'
"""ONLY published review comments become
findings for the current head'

Only published review comments become findings for the current head.
"""
import sys
PY
  assert_copy_refused "${helper}"
}
