#!/usr/bin/env bats
# Contract: a current round may correct only its own stale threaded reply drafts
# before Step 5, and Step 5's reply-round.sh consumes the durable state-file value without
# reconstructing it.

SKILL="${BATS_TEST_DIRNAME}/../../SKILL.md"
REGISTRY="${BATS_TEST_DIRNAME}/../../references/writer-registry.md"
MATRIX="${BATS_TEST_DIRNAME}/../../references/closeout-matrix.md"
SCHEMA="${BATS_TEST_DIRNAME}/../../references/state.schema.json"
UPDATER="${BATS_TEST_DIRNAME}/../update-reply-draft.sh"
CLOSE="${BATS_TEST_DIRNAME}/../close-phase.sh"

section() {
  python3 - "$1" "$2" "$3" <<'PY'
import pathlib, sys
path, start, end = sys.argv[1:]
text = pathlib.Path(path).read_text()
a = text.index(start)
b = text.index(end, a + len(start)) if end else len(text)
print(" ".join(text[a:b].split()))
PY
}

check_registry() {
  local file="$1" text
  [ -x "${UPDATER}" ] || return 1
  text="$(section "${file}" 'The orchestrator writes no state field by hand.' '`ledger[].issue_url`')"
  [[ "${text}" == *'`record-decision.sh` records a pause-point decision'* ]] || return 1
  [[ "${text}" == *'`update-reply-draft.sh` replaces a stale threaded reply draft'* ]] || return 1
  text="$(section "${file}" '| `reply_draft` |' '| `fix_hint` |')"
  [[ "${text}" == *'`update-reply-draft.sh`'* ]] || return 1
  [[ "${text}" == *"threaded current-round row whose seeded draft is invalidated by this round's Step 4 fix or challenger result"* ]] || return 1
  [[ "${text}" == *'only that affected row'* ]] || return 1
  [[ "${text}" == *'before Step 5'* ]] || return 1
  [[ "${text}" == *'another round or a threadless `ci` row'* ]] || return 1
}

check_rule2() {
  local file="$1" text
  text="$(section "${file}" '2. **Within this loop' '3. **`POLL_ERROR`')"
  [[ "${text}" == *'`record-decision.sh`'* ]] || return 1
  [[ "${text}" != *'hand-write carve-out'* ]] || return 1
  [[ "${text}" == *'update stale threaded reply drafts only via `update-reply-draft.sh`'* ]] || return 1
  [[ "${text}" != *'including its bounded `ledger[].reply_draft` authorities'* ]] || return 1
  [[ "${text}" != *'the two `reply_draft` writes'* ]] || return 1
}

check_step4() {
  local file="$1" text
  text="$(section "${file}" '### Every commit goes to the challenger' '## Step 5 — Close the round: run close-round.sh')"
  [[ "${text}" == *"Before Step 5, compare every threaded current-round row's \`reply_draft\` with what this round will actually land."* ]] || return 1
  [[ "${text}" == *"If this round's own fix or challenger evidence contradicts the seeded draft, replace only that row's draft"* ]] || return 1
  [[ "${text}" == *'`update-reply-draft.sh`'* ]] || return 1
  [[ "${text}" == *'{round, comment_id, reply_draft}'* ]] || return 1
  [[ "${text}" == *'`REPLY_DRAFT_ERROR`'* ]] || return 1
  [[ "${text}" == *'Leave an accurate draft unchanged.'* ]] || return 1
  [[ "${text}" == *'persisted ledger, challenger, and commit evidence, never session recollection'* ]] || return 1
  [[ "${text}" == *'truthfully state what changed and the final landing outcome'* ]] || return 1
  [[ "${text}" == *'threadless `ci` rows'* ]] || return 1
}

check_resume() {
  local file="$1" text
  text="$(section "${file}" '### Resuming a seeded round: detect work across both stores' 'Delete the file when the loop terminates cleanly.')"
  [[ "${text}" == *"the row's last, latest-descendant commit's latest entry is \`CONFIRMED\` → run the same pre-Step-5 stale-draft comparison and \`update-reply-draft.sh\` write as the uninterrupted path, then proceed to Step 5"* ]] || return 1
  [[ "${text}" != *"the row's last, latest-descendant commit's latest entry is \`CONFIRMED\` → proceed to Step 5."* ]] || return 1
  [[ "${text}" == *'A pending push-back resumes through a fresh full-close dispatch whose fixed `reply-round.sh` wrapper re-derives the complete current-round work from validated state'* ]] || return 1
  [[ "${text}" != *'reply-draft-only path'* ]] || return 1
}

check_step5() {
  local file="$1" text
  text="$(section "${file}" '## Step 5 — Close the round: run close-round.sh' '## Step 6 — Next round, or terminate')"
  [[ "${text}" == *'Do not send row ids, reply maps, citation values, login, or temporary paths'* ]] || return 1
  [[ "${text}" == *'`reply-round.sh` derives the complete current-round reply work and citations from validated state'* ]] || return 1
  [[ "${text}" == *'The state file remains authoritative for current drafts'* ]] || return 1
  [[ "${text}" != *'reply drafts + `comment_id → [shas]` map'* ]] || return 1
  [[ "${text}" != *'analyst return'* ]] || return 1
}

check_close() {
  local file="$1" text
  text=$(cat "${file}")
  [[ "${text}" == *'only a full round-close runs the state-derived reply-round stage'* ]] || return 1
  [[ "${text}" != *'only a full round-close carries reply drafts'* ]] || return 1
}

check_no_gap() {
  local skill="$1" registry="$2" matrix="$3" schema="$4" text
  text="$(section "${registry}" '| `reply_draft` |' '| `fix_hint` |')"
  [[ "${text}" != *'has **no** currently-sanctioned hand-write path'* ]] || return 1
  text="$(section "${matrix}" '### 4.3 Issue #83' '### 4.4 Issue #114')"
  [[ "${text}" == *"when this round's Step 4 fix or challenger result invalidates a threaded current-round row's seeded draft"* ]] || return 1
  [[ "${text}" == *'`update-reply-draft.sh`'* ]] || return 1
  [[ "${text}" == *'a resumed dispatch reruns the same comparison and updater before trusting the durable draft'* ]] || return 1
  [[ "${text}" == *'delivered through Step 5'* ]] || return 1
  [[ "${text}" != *'documented, not a wired'* ]] || return 1
  text="$(jq -r '.["$defs"].ledgerRow.properties.reply_draft.description' "${schema}")" || return 1
  [[ "${text}" == *"When this round's Step 4 fix or challenger evidence invalidates a threaded current-round row's seeded draft"* ]] || return 1
  [[ "${text}" == *'`update-reply-draft.sh` replaces only that affected row before Step 5'* ]] || return 1
  [[ "${text}" != *'two documented situations'* ]] || return 1
  [[ "${text}" != *'no currently-sanctioned overwrite path'* ]] || return 1
  text="$(section "${skill}" '## Pause points' 'While paused:')"
  [[ "${text}" != *'records the intended rule for whoever next'* ]] || return 1
  [[ "${text}" != *'still needs to wire up'* ]] || return 1
  [[ "${text}" != *'intended-but-unwired'* ]] || return 1
}

mutate_and_reject() {
  local source="$1" old="$2" new="$3" checker="$4" target="$5"
  local tmp="${BATS_TEST_TMPDIR}/$(basename "${source}").${RANDOM}"
  python3 - "${source}" "${tmp}" "${old}" "${new}" <<'PY'
import pathlib, sys
src, dst, old, new = sys.argv[1:]
text = pathlib.Path(src).read_text()
assert text.count(old) == 1, f"mutation anchor count is {text.count(old)}, expected 1: {old!r}"
pathlib.Path(dst).write_text(text.replace(old, new, 1))
PY
  run cmp -s "${source}" "${tmp}"
  [ "${status}" -ne 0 ]
  if "${checker}" "${tmp}"; then
    echo "mutant unexpectedly satisfied ${checker}: ${old}"
    return 1
  fi
}

@test "writer registry routes bounded same-round replacements through the updater" {
  check_registry "${REGISTRY}"
  mutate_and_reject "${REGISTRY}" \
    "threaded current-round row whose seeded draft is invalidated by this round's Step 4 fix or challenger result" \
    'replace every current-round row whose draft might be stale' check_registry registry
}

@test "Step 4 owns the invalidation predicate, evidence, row bound, updater, and ordering" {
  check_step4 "${SKILL}"
  mutate_and_reject "${SKILL}" \
    "If this round's own fix or challenger evidence contradicts the seeded draft, replace only that row's draft" \
    "If any evidence contradicts a draft, replace drafts" check_step4 skill
}

@test "resume reruns the stale-draft update after a confirmed challenger result" {
  check_resume "${SKILL}"
  mutate_and_reject "${SKILL}" \
    'stale-draft comparison and `update-reply-draft.sh` write as the uninterrupted path' \
    'direct route that skips the stale-draft update' check_resume skill-resume
}

@test "operating rule 2 names the updater without a fixed write count" {
  check_rule2 "${SKILL}"
  mutate_and_reject "${SKILL}" \
    'update stale threaded reply drafts only via' \
    'write stale threaded reply drafts directly and never' check_rule2 skill-rule2
}

@test "Step 5 sends no mutable reply authority outside durable state" {
  check_step5 "${SKILL}"
  mutate_and_reject "${SKILL}" \
    'The state file remains authoritative for current drafts' \
    'Session recollection is authoritative for current drafts' check_step5 skill-step5
}

@test "close-phase diagnostics name the state-derived reply-round stage" {
  check_close "${CLOSE}"
  mutate_and_reject "${CLOSE}" \
    'only a full round-close runs the state-derived reply-round stage' \
    'only a full round-close carries reply drafts' check_close close-phase
}

@test "registry, matrix, schema, and pause tail no longer call issue 83 unwired" {
  check_no_gap "${SKILL}" "${REGISTRY}" "${MATRIX}" "${SCHEMA}"
  tmp="${BATS_TEST_TMPDIR}/SKILL.pause-mutant.md"
  python3 - "${SKILL}" "${tmp}" <<'PY'
import pathlib, sys
src, dst = map(pathlib.Path, sys.argv[1:])
old = 'This authority is an internal Step 4 write, not a user-facing pause.'
new = 'The matrix records the intended-but-unwired authority for a future change.'
text = src.read_text()
assert text.count(old) == 1, f"mutation anchor count is {text.count(old)}, expected 1"
dst.write_text(text.replace(old, new, 1))
PY
  run cmp -s "${SKILL}" "${tmp}"
  [ "${status}" -ne 0 ]
  run check_no_gap "${tmp}" "${REGISTRY}" "${MATRIX}" "${SCHEMA}"
  [ "${status}" -ne 0 ]

  schema_tmp="${BATS_TEST_TMPDIR}/state.schema.json"
  python3 - "${SCHEMA}" "${schema_tmp}" <<'PY'
import json, pathlib, sys
src, dst = map(pathlib.Path, sys.argv[1:])
data = json.loads(src.read_text())
data["$defs"]["ledgerRow"]["properties"]["reply_draft"]["description"] = (
    "The orchestrator writes it in two documented situations today. A round whose own fix work "
    "discovers the draft is wrong has no currently-sanctioned overwrite path."
)
dst.write_text(json.dumps(data, indent=2) + "\n")
PY
  run check_no_gap "${SKILL}" "${REGISTRY}" "${MATRIX}" "${schema_tmp}"
  [ "${status}" -ne 0 ]
}
