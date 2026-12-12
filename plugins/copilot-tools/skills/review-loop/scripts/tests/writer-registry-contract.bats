#!/usr/bin/env bats
# Static contract check pinning references/writer-registry.md against the real scripts/*.sh writes
# it claims to describe -- modeled on role-boundary-contract.bats and line-xref-contract.bats,
# which pin this loop's other prose-vs-code contracts the same way: read the artifact as text,
# don't trust it by construction.
#
# The check itself lives in lib/writer_registry_check.py (see its own module docstring for exactly
# which write shapes it detects, which it deliberately does not, and why -- most notably, why jq
# object-literal row/entry construction is NOT one of the detected shapes, and which fields are
# therefore mechanically unchecked as a result). This file only drives that script against the real
# registry/scripts pair, and against doctored copies that prove the script actually catches drift
# rather than being vacuously green.

CHECK="${BATS_TEST_DIRNAME}/lib/writer_registry_check.py"
REGISTRY="${BATS_TEST_DIRNAME}/../../references/writer-registry.md"
SKILL="${BATS_TEST_DIRNAME}/../../SKILL.md"
SCRIPTS_DIR="${BATS_TEST_DIRNAME}/.."

check_script_field() {
  run python3 -c "
import pathlib, sys
sys.path.insert(0, '${BATS_TEST_DIRNAME}/lib')
import writer_registry_check as w
p=pathlib.Path(sys.argv[1])
print('yes' if w.script_writes_field(p.name, p.read_text(), sys.argv[2]) else 'no')
" "$1" "$2"
}

@test "writer-registry.md agrees with scripts/*.sh for every mechanically-checkable field" {
  run python3 "${CHECK}" "${REGISTRY}" "${SCRIPTS_DIR}"
  [ "${status}" -eq 0 ] || { echo "${output}"; false; }
  [[ "${output}" == *"agrees with sanctioned writes"* ]]
}

@test "retired ledger aliases are absent from schema writers and consumers" {
  run jq -e '
    (."$defs".ledgerRow.properties | has("commit") | not)
    and (."$defs".ledgerRow.properties | has("replied") | not)
  ' "${BATS_TEST_DIRNAME}/../../references/state.schema.json"
  [ "${status}" -eq 0 ]

  run grep -R -E --include='*.sh' --exclude-dir=tests \
    '\.commit\? // empty|\.replied|has\("replied"\)' "${SCRIPTS_DIR}"
  [ "${status}" -eq 1 ]
}

@test "a direct field mutation remains detectable" {
  fixture="${BATS_TEST_TMPDIR}/direct-state-write.sh"
  cat > "${fixture}" <<'EOF'
jq '.phase = "fixed"' "${state_file}" > "${tmp_state}"
mv "${tmp_state}" "${state_file}"
EOF

  check_script_field "${fixture}" phase
  [ "${status}" -eq 0 ]
  [ "${output}" = "yes" ]
}

@test "the checker catches a registry row naming a script that no longer writes that field" {
  # Negative control: doctor a copy of the registry claiming seed-round.sh is a writer of `phase`
  # (it is not -- close-phase.sh and record-commits.sh are). Proves direction 1 (stale row) is
  # actually exercised, not just direction 2.
  tmp="${BATS_TEST_TMPDIR}/registry-stale-owner.md"
  python3 - "${REGISTRY}" "${tmp}" <<'PY'
import sys
src = open(sys.argv[1]).read()
old = '| `phase` | `advance-round.sh`, `close-phase.sh`, `record-commits.sh`, `record-monitor-conclusion.sh`, `sync-pr-head.sh` |'
assert old in src
open(sys.argv[2], 'w').write(src.replace(old, old[:-2] + ', `seed-round.sh` |', 1))
PY
  # Sanity: the substitution actually landed, or this test would pass vacuously against an
  # unmodified copy.
  grep -qF 'seed-round.sh' <(grep '| `phase` |' "${tmp}")

  run python3 "${CHECK}" "${tmp}" "${SCRIPTS_DIR}"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"names seed-round.sh as a writer"* ]]
  [[ "${output}" == *"no longer has a sanctioned write"* ]]
}

@test "the checker catches a registry row missing a script that actually writes that field" {
  # Negative control: doctor a copy of the registry that drops record-commits.sh from `commits`'
  # own row, leaving only a script that still legitimately writes SOME field but not this one.
  # Proves direction 2 (undocumented writer) fires on a real, present-day write.
  tmp="${BATS_TEST_TMPDIR}/registry-missing-owner.md"
  sed "s/| \`commits\` | \`record-commits.sh\` |/| \`commits\` | *(none)* |/" "${REGISTRY}" > "${tmp}"
  grep -qF '| `commits` | *(none)* |' "${tmp}"

  run python3 "${CHECK}" "${tmp}" "${SCRIPTS_DIR}"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"record-commits.sh writes \`commits\`"*"does not name it as a writer"* ]]
}

@test "issue_url has one sanctioned writer and risk_override has one sanctioned writer" {
  run python3 "${CHECK}" "${REGISTRY}" "${SCRIPTS_DIR}"
  [ "${status}" -eq 0 ] || { echo "${output}"; false; }
  grep -qE '^\| `issue_url` \| `record-issue-url.sh` \|' "${REGISTRY}"
  grep -qE '^\| `risk_override` \| `record-decision.sh` \|' "${REGISTRY}"
  run python3 -c "
import pathlib,sys; sys.path.insert(0, '${BATS_TEST_DIRNAME}/lib')
import writer_registry_check as w
owners,_=w.parse_registry(pathlib.Path('${REGISTRY}').read_text())
print(','.join(sorted(owners['issue_url'])))
"
  [ "${status}" -eq 0 ]
  [ "${output}" = "record-issue-url.sh" ]
}

@test "every field the schema's top-level/ledger/extra_commits/processed_reviews containers name has a registry row" {
  # Cheaper structural check than the full mechanical one above: every property key in
  # state.schema.json's top-level object, ledgerRow, extraCommitEntry, and processedReviewsEntry
  # defs appears as a `field` in some writer-registry.md table row (mechanically checked or not --
  # this is a coverage floor, not the drift check itself, which is the test above).
  schema="${BATS_TEST_DIRNAME}/../../references/state.schema.json"
  [ -f "${schema}" ]

  fields=()
  while IFS= read -r _l; do fields+=("${_l}"); done < <(jq -r '
    (.properties | keys[]),
    (.["$defs"].ledgerRow.properties | keys[]),
    (.["$defs"].extraCommitEntry.properties | keys[]),
    (.["$defs"].processedReviewsEntry.properties | keys[])
  ' "${schema}" | sort -u)
  [ "${#fields[@]}" -ge 30 ]

  missing=()
  for f in "${fields[@]}"; do
    grep -qE "^\| \`${f}\` \|" "${REGISTRY}" || missing+=("${f}")
  done
  [ "${#missing[@]}" -eq 0 ] || { echo "no writer-registry.md row for: ${missing[*]}"; false; }
}

@test "reply_draft becomes mechanically checked once the updater mutates it" {
  run python3 -c "
import sys; sys.path.insert(0, '${BATS_TEST_DIRNAME}/lib')
import writer_registry_check as w
print('yes' if 'reply_draft' in w.FIELDS else 'no')
"
  [ "${status}" -eq 0 ]
  [ "${output}" = "yes" ] || {
    echo "reply_draft is still excluded even though update-reply-draft.sh mutates it"
    false
  }
  grep -qE '^\| `reply_draft` \|.*`update-reply-draft.sh`' "${REGISTRY}"
  run python3 -c "
import pathlib, sys; sys.path.insert(0, '${BATS_TEST_DIRNAME}/lib')
import writer_registry_check as w
owners, _ = w.parse_registry(pathlib.Path('${REGISTRY}').read_text())
print(','.join(sorted(owners['reply_draft'])))
"
  [ "${status}" -eq 0 ]
  [ "${output}" = "record-decision.sh,update-reply-draft.sh" ] || {
    echo "hand-verified creation writers leaked into the mechanically checked owner set: ${output}"
    false
  }
}

@test "SKILL.md describes cross-container ownership as two-sided" {
  text="$(tr '\n' ' ' < "${SKILL}")"
  [[ "${text}" != *'an invariant enforced in one direction only'* ]]
  [[ "${text}" == *'both `record-extra-commit.sh` and `record-commits.sh` enforce the ownership boundary'* ]]
}

@test "updated_at stays mechanically checked, and no row claims it is hand-verified" {
  # Its owner set is not every writer script in the table -- push-round.sh writes state twice and
  # deliberately never touches the field -- so naming its writers is not redundant. Unlike
  # `round`/`review_id` (the same bare token in several containers) this
  # one lives in a single container and is written by the literal `.updated_at =` shape the checker
  # already matches, so there is no detection excuse for excluding it again.
  run python3 -c "
import sys; sys.path.insert(0, '${BATS_TEST_DIRNAME}/lib')
import writer_registry_check as w
print('yes' if 'updated_at' in w.FIELDS else 'no')
"
  [ "${status}" -eq 0 ]
  [ "${output}" = "yes" ] || { echo "updated_at was removed from FIELDS -- see this test's comment before re-excluding it"; false; }

  # And the row must not carry the hand-verified marker any more, since the test now covers it.
  run grep -c '^| `updated_at`.*hand-verified' "${REGISTRY}"
  [ "${output}" = "0" ] || { echo "the updated_at row still claims hand-verified while being mechanically checked"; false; }
}

@test "registry states that record-issue-url.sh is the only issue_url writer" {
  text=$(tr '\n' ' ' < "${REGISTRY}")
  [[ "${text}" == *'ensure-followup-issue.sh'*'never writes this field itself'* ]]
}
