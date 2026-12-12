#!/usr/bin/env bats
# Every role that composes loop text points at references/writing-style.md, the one owner of the
# ASD-STE100 rule. The writers are the rows of that document's table, so a new writer is checked
# as soon as it is listed there.

SKILL_DIR="${BATS_TEST_DIRNAME}/../.."
AGENTS_DIR="${SKILL_DIR}/../../agents"
STYLE="${SKILL_DIR}/references/writing-style.md"

# writers -- the role names in the first column of the style document's writer table.
writers() {
  awk -F'|' '/^\| Writer \|/{f=1; next} f && /^\|---/{next} f && /^\|/{print $2; next} f{exit}' \
    "${STYLE}" | sed -e 's/[` ]//g'
}

# points_at_style <file> -- the file names the style document.
points_at_style() {
  grep -q 'references/writing-style\.md' "$1"
}

@test "the style document lists the writing roles" {
  [ -f "${STYLE}" ]
  run writers
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"review-analyst"* ]] || { echo "${output}"; false; }
  [[ "${output}" == *"orchestrator"* ]]
}

@test "every writer in the style document points at it" {
  local w missing=""
  while IFS= read -r w; do
    [ -n "${w}" ] || continue
    if [ "${w}" = orchestrator ]; then
      points_at_style "${SKILL_DIR}/SKILL.md" || missing="${missing} SKILL.md"
    else
      [ -f "${AGENTS_DIR}/${w}.md" ] || { missing="${missing} ${w}.md(absent)"; continue; }
      points_at_style "${AGENTS_DIR}/${w}.md" || missing="${missing} ${w}.md"
    fi
  done < <(writers)
  [ -z "${missing}" ] || { echo "no pointer to references/writing-style.md in:${missing}"; false; }
}

@test "the pointer check bites: a role doc without the pointer fails" {
  local copy="${BATS_TEST_TMPDIR}/review-analyst.md"
  grep -v 'references/writing-style\.md' "${AGENTS_DIR}/review-analyst.md" > "${copy}"
  run points_at_style "${copy}"
  [ "${status}" -ne 0 ]
}
