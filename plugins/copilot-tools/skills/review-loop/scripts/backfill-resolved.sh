#!/usr/bin/env bash
#
# backfill-resolved.sh <state-file> <round>
#
# Backfills `resolved` on this round's ledger rows after a clean sweep. The write is a script
# rather than a hand-written jq filter because an errored or empty PRODUCER must never reach the
# destination, and the VERIFIER must reject empty input rather than bless it (`jq empty` on a
# 0-byte file exits 0). This script validates its own output before install.
#
# What "clean sweep" means, and why this script does NOT check it: a clean sweep is zero
# `SWEEP_INCOMPLETE` lines AND zero non-foreign unresolved threads (`unresolved - foreign == 0`) --
# a judgement over the sweep script's live output, not over anything durable in the state file.
# That judgement stays the caller's (close-round.sh): if the sweep was not certainly clean, do not
# backfill. This script trusts that it is only ever invoked after that judgement was made, and does
# the mechanical write only.
#
# Rows touched: current-round published-comment rows with `reply_posted` true and `resolved` not
# yet true get `resolved: true`. No row is ever created, and a row already `resolved: true` is left alone
# (also true after this write, since the filter only flips `false`/absent to `true`).
#
# `updated_at` is a top-level field, refreshed once in the same read-modify-write, as the ISO-8601
# `%Y-%m-%dT%H:%M:%SZ` string every other script in this directory writes -- never a row field, and
# never the Unix-number `now`.
#
# Honors GIT_BIN-style env overrides: none needed here (no gh/git calls), this script touches only
# the state file and jq/date.
#
# Output (one of, on stdout):
#   BACKFILL_RESOLVED round=<n> updated=<count>
#   BACKFILL_ERROR=<...>
#
# Exit: 0 on success, 2 on any validation, read or write failure.

set -uo pipefail

usage="usage: backfill-resolved.sh <state-file> <round>"
state_file="${1:?$usage}"
round="${2:?$usage}"

fail() {
  echo "BACKFILL_ERROR=$1"
  exit 2
}

script_dir=$(cd "$(dirname "${BASH_SOURCE[0]}")" >/dev/null 2>&1 && pwd) \
  || fail "could not resolve this script's own directory to locate lib.sh"
# shellcheck source=lib.sh
. "${script_dir}/lib.sh" || fail "could not source lib.sh from ${script_dir}"

[ -f "${state_file}" ] || fail "state file not found: ${state_file}"

case "${round}" in ''|*[!0-9]*) fail "round must be a positive integer (got '${round}')" ;; esac
# Decimal-normalize before comparing so a zero-padded round (e.g. `08`) doesn't echo back with its
# leading zero in the success line below -- `jq --argjson r 08` already parses it as 8 today, so
# this line is output-consistency only, not a bugfix. Comparing with `[ ]`, not `[[ ]]`, matters:
# `[[ 08 -gt 0 ]]` aborts ("value too great for base") and evaluates false, wrongly rejecting a
# zero-padded round; `[ 08 -gt 0 ]` is true. seed-round.sh's own round-argument validation trio
# (the `case` / `round=$((10#${round}))` / `[ "${round}" -gt 0 ]` block) uses this same shape.
round=$((10#${round}))
[ "${round}" -gt 0 ] || fail "round must be a positive integer (got '0')"

# `jq empty` on a 0-byte file exits 0 -- the guard that blesses an empty temp file (see
# references/incidents.md, rule 2). `state_shape_ok` (lib.sh, which owns the predicate)
# rejects an empty file, a JSON `null` root, a non-object root (array/string/number/bool), and two
# or more concatenated JSON documents (whose truthiness under a bare `jq -e` reflects only the LAST
# document) -- refusing to rebuild a state file this script cannot read, rather than guessing.
#
# The `required` ledger mode also asserts `.ledger` is present AND an array. Both the count and
# the write below use `.ledger[]?` -- the trailing `?` swallows a container-level type error. A
# non-array scalar, `null`, an absent field, or an empty object would otherwise sail through
# `.ledger[]?` as producing zero items, and the write's `.ledger = [ … ]` would then silently
# REPLACE whatever was actually there with `[]`; a populated object instead iterates to its own
# VALUES, so the write keeps a plausible-looking count while dropping the keys -- exactly the
# truncate-and-report-success failure mode this script exists to prevent, just scoped to one field
# instead of the whole document. An absent `ledger` is refused rather than treated as an empty
# one: this script only ever runs mid-round against a state file that provably
# already has a ledger (the orchestrator seeds one row per comment before any fix or round close
# ever runs), so a missing `ledger` means the file this script was pointed at is not the one it
# thinks it is -- fabricating `[]` would be the same rebuild-what-you-cannot-read behavior the
# guard exists to prevent, just one field narrower.
state_shape_ok "${state_file}" required \
  || fail "state file is not a single JSON object with a ledger array: ${state_file} -- an empty file, a JSON null root, a non-object root (array/string/number/bool), two or more concatenated JSON documents, a ledger that is not an array (string/number/object), a missing ledger, or unparseable content. Refusing to rebuild a state file this script cannot read"

# The round argument must be the round the state file is actually on. The header says this script
# acts on the current round's ledger rows; trusting the argument would let a mistyped or stale one
# mark a PREVIOUS round's rows resolved -- rows whose threads nobody re-checked, in a round already
# closed. record-extra-commit.sh carries the same cross-check for the same reason.
#
# The comparison happens in jq, on the JSON value, never in Bash arithmetic on whatever `jq -r`
# stringified. `$((10#${state_round}))` on a value that is not a numeral is not merely a bad
# comparison, it is a SKIPPED one: with `.round: "abc"`, bash prints
# `10#abc: value too great for base` and execution carries on to the write, exit 0 -- the guard
# this block exists to be, silently absent. A string `"3"` would pass as a legal round for the same
# reason: the arithmetic sees a numeral. jq compares types, so both are refused here, as in
# record-extra-commit.sh's cross-check.
state_round=$(jq -r 'if (.round | type) == "number" and (.round == (.round | floor)) and .round > 0
                     then (.round | tostring) else "" end' "${state_file}") \
  || fail "could not read the state file's own round"
[ -n "${state_round}" ] \
  || fail "the state file's top-level round is missing or is not a positive integer, so the round argument cannot be checked against it -- refusing to backfill against a state file whose own round is unreadable"
[ "${state_round}" = "${round}" ] \
  || fail "round ${round} is not the round this state file is on (${state_round}) -- refusing to backfill a round the loop has moved past"

# jq filter fragment shared by the count and the write, kept as a single source of truth so the
# reported count and the rows actually touched can never drift apart.
read -r -d '' backfillable_select <<'JQ' || true
  (.round == $r)
  and ((.source // "") != "ci")
  and (.comment_id != null)
  and (.review_id != null)
  and (.reply_posted == true)
  and (.resolved != true)
JQ

count=$(jq --argjson r "${round}" "[ .ledger[]? | select(${backfillable_select}) ] | length" "${state_file}") \
  || fail "failed to count backfillable ledger rows for round ${round}"

tmp_state=$(mktemp "$(dirname "${state_file}")/.backfill-resolved.XXXXXX") || fail "failed to create a temp file next to the state file"
trap 'rm -f "${tmp_state}"' EXIT

if ! jq --argjson r "${round}" --arg now "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "
    .ledger = [ .ledger[]?
        | if (${backfillable_select}) then .resolved = true else . end ]
    | .updated_at = \$now
  " "${state_file}" > "${tmp_state}"; then
  fail "failed to write the resolved backfill to the state file"
fi

# Validate the PRODUCED temp before installing it -- non-empty AND a single JSON object. An
# errored or empty producer must never reach the destination, no matter how the guard on the
# ORIGINAL file above already behaved.
state_shape_ok "${tmp_state}" \
  || fail "the backfill produced an invalid or empty state file -- refusing to install it (original left untouched)"

mv "${tmp_state}" "${state_file}" || fail "failed to move updated state file into place"

echo "BACKFILL_RESOLVED round=${round} updated=${count}"
