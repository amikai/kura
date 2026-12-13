#!/usr/bin/env bash
#
# close-phase.sh <state-file> <mode> <token>
#
# Writes the state file's terminal `phase` from the pair (closing-path mode, round-close token),
# run by close-round.sh as its last step. `<mode>` names which path is concluding.
#
# Why this is a script and not an instruction. The caller knows both inputs with certainty: it
# chose the closing mode, and the round close returns exactly one token from a closed vocabulary.
# `(mode, token) -> phase` is a deterministic mapping, not a judgement, so the record lives in the
# same process as the action and verification lives one level up.
#
# What this script deliberately does NOT do. It performs no semantic verification -- it does not
# count ledger rows, check that the round has commits, or judge whether the mode the caller passed
# was the right one for the round. `close-round-metrics.sh`'s phase gate keeps verifying
# independently, at Step 6, in a separate process, and it must keep doing so no matter who writes
# the field. Two scripts, one writing and one refusing to proceed on a wrong value, is the point.
#
# Idempotent: re-running with the same arguments rewrites the same value, so close-round.sh may
# be rerun after any failure.
#
# The mapping. Illegal combinations are the ones the mode cannot produce -- neither narrow mode
# carries a push go-ahead or reply drafts -- so a push/reply failure coming back from one of them
# means the close was built wrong, and guessing a phase for it would bury that:
#
#                        | ROUND_CLOSED     | CI_PENDING / CI_CHECK_ERROR / | SWEEP_    | PUSH_   | REPLY_
#                        |                  | CI_FAILING / CI_SIMPLE_FAIL / | INCOMPLETE| FAILED  | RESOLVE_ERROR
#                        |                  | CI_COMPLEX_FAIL               |           |         |
#   ---------------------+------------------+-------------------------------+-----------+---------+--------------
#   full-close           | round-closed     | ci-failed                     | unchanged | unchgd  | unchanged
#   verification-only    | round-closed     | ci-failed                     | unchanged | ILLEGAL | ILLEGAL
#   empty-verdict        | review-received  | ci-failed                     | unchanged | ILLEGAL | ILLEGAL
#
# `unchanged` is not a gap in the mapping -- those tokens abort the close before it concludes
# anything, so the round's real state is still whatever the earlier phase says, and SKILL.md's
# per-row resume checks (not the phase marker) own the recovery. Writing "error" there would be
# actively wrong: that phase's promise-boundary row routes recovery to a watch-review.sh re-run.
#
# `empty-verdict` is Step 3's empty-verdict path. It is not closing a round of its own, so it stays
# at "review-received" -- which close-round-metrics.sh accepts ONLY on a zero-ledger-row round. A
# later CI recheck reruns under `empty-verdict` too, because the concluding path has not changed.
# This mode therefore covers every close on that path.
#
# Output (one of, on stdout):
#   PHASE_WRITTEN phase=<value> mode=<mode> token=<token>
#   PHASE_UNCHANGED phase=<current value> mode=<mode> token=<token>
#   PHASE_ERROR=<...>
#
# Exit: 0 on success (written or deliberately unchanged), 2 on any validation, read or write failure.

set -uo pipefail

usage="usage: close-phase.sh <state-file> <mode> <token>"
state_file="${1:?$usage}"
mode="${2:?$usage}"
token="${3:?$usage}"

fail() {
  echo "PHASE_ERROR=$1"
  exit 2
}

script_dir=$(cd "$(dirname "${BASH_SOURCE[0]}")" >/dev/null 2>&1 && pwd) \
  || fail "could not resolve this script's own directory to locate lib.sh"
# shellcheck source=lib.sh
. "${script_dir}/lib.sh" || fail "could not source lib.sh from ${script_dir}"

[ -f "${state_file}" ] || fail "state file not found: ${state_file}"

# `jq` alone does not prove the file is a readable state file: on an empty file it exits 0 with no
# output, and on a JSON `null` root the later `.field = value | ...` write below happily builds a
# brand-new object out of nothing, silently discarding round/baseline/ledger/processed_reviews. An
# array or string root, or truncated JSON, already fail via the write branch's own `if jq ...; then
# ... else fail`, but only with a misleading "failed to write phase" -- this check exists to name
# the real cause before that branch ever runs, not to newly guard those shapes. Two or more
# concatenated JSON documents are a newly guarded shape: `jq -e` on a multi-document input reflects
# only the LAST document's truthiness, so `{} {}` (or worse, `[1] {}`) would otherwise pass this
# check, and the write below would then emit one rewritten document per input document, silently
# doubling (or worse) the state file while still reporting PHASE_WRITTEN. This script refuses to
# rebuild a state file it cannot read; SKILL.md's promise boundary is to pause and dump the file,
# not reconstruct it.
state_shape_ok "${state_file}" \
  || fail "state file is not a single JSON object: ${state_file} -- an empty file, a JSON null root, a non-object root (array/string/number/bool), two or more concatenated JSON documents, or unparseable content. This script refuses to rebuild a state file it cannot read; pause and dump it (SKILL.md's promise boundary)"

case "${mode}" in
  full-close|verification-only|empty-verdict) ;;
  *) fail "unknown closing mode '${mode}' -- expected one of full-close, verification-only, empty-verdict" ;;
esac

# The bare leading word of close-round.sh's token line (the first line of its return), not the
# whole line. Rejected rather than trimmed: silently accepting `ROUND_CLOSED unresolved=0 …` would
# also silently accept a line whose leading word is not a token at all.
case "${token}" in
  *[[:space:]]*) fail "token '${token}' contains whitespace -- pass only the bare leading token word of close-round.sh's token line, not the whole line" ;;
esac

terminal_token_ok "${token}" \
  || fail "unknown terminal token '${token}' -- the closed vocabulary is ROUND_CLOSED, CI_PENDING, CI_CHECK_ERROR, CI_FAILING, CI_SIMPLE_FAIL, CI_COMPLEX_FAIL, SWEEP_INCOMPLETE, PUSH_FAILED, REPLY_RESOLVE_ERROR"

illegal() {
  fail "token '${token}' is not reachable from a '${mode}' close ($1) -- the close was built wrong, and inventing a phase for it would bury that. Fix the close rather than the phase"
}

new_phase=""
case "${token}" in
  ROUND_CLOSED)
    if [ "${mode}" = "empty-verdict" ]; then
      new_phase="review-received"
    else
      new_phase="round-closed"
    fi
    ;;
  CI_PENDING|CI_CHECK_ERROR|CI_FAILING|CI_SIMPLE_FAIL|CI_COMPLEX_FAIL)
    new_phase="ci-failed"
    ;;
  SWEEP_INCOMPLETE) ;;
  PUSH_FAILED)
    [ "${mode}" = "full-close" ] || illegal "only a full round-close carries a push go-ahead"
    ;;
  REPLY_RESOLVE_ERROR)
    [ "${mode}" = "full-close" ] || illegal "only a full round-close runs the state-derived reply-round stage"
    ;;
esac

if [ -z "${new_phase}" ]; then
  current=$(jq -r '.phase // "null"' "${state_file}") || fail "failed to read phase from the state file"
  echo "PHASE_UNCHANGED phase=${current} mode=${mode} token=${token}"
  exit 0
fi

tmp_state=$(mktemp "$(dirname "${state_file}")/.close-phase.XXXXXX") || fail "failed to create a temp file next to the state file"
trap 'rm -f "${tmp_state}"' EXIT
if jq --arg p "${new_phase}" --arg now "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
     '.phase = $p | .updated_at = $now' "${state_file}" > "${tmp_state}"; then
  # The PRODUCED temp, before it is installed. The input check above ran on the
  # ORIGINAL file; this one runs on what is about to replace it, and the two are the same predicate
  # with the same modes so they cannot drift. Not redundant with the `if`: that only sees a
  # non-zero jq exit, while the shape this catches is a jq run that exits 0 having written nothing
  # (the mechanism that installs a 0-byte state file -- see
  # references/incidents.md, rule 2). No field mode here, matching the input check: this script
  # writes two top-level scalars and makes no claim about `ledger`.
  state_shape_ok "${tmp_state}" \
    || fail "the phase write produced an invalid or empty state file -- refusing to install it (original left untouched)"
  mv "${tmp_state}" "${state_file}" || fail "failed to move updated state file into place"
else
  fail "failed to write phase to the state file"
fi

echo "PHASE_WRITTEN phase=${new_phase} mode=${mode} token=${token}"
