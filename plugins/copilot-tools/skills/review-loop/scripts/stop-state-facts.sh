#!/usr/bin/env bash
#
# stop-state-facts.sh <state-file>
#
# Prints the stop-time facts loop-summarizer.md needs to decide whether `phase` is inconsistent and
# whether `extra_commits` is present, so the role reads them instead of deriving them with jq: a jq
# read of an absent key yields null, which looks like a stored null. Read-only. The state file must
# pass validate-state.sh first; any file it does not accept is STOP_STATE_ERROR with its detail, so
# the role gets exactly one STOP_STATE line about a schema-valid state, or an error.
#
# Output (one of, on stdout):
#   STOP_STATE phase=<phase> last_round=<n> last_round_rows=<n> extra_commits=<absent|array>
#   STOP_STATE_ERROR=<detail>
#
# Exit: 0 on success, 2 on failure.

set -uo pipefail

fail() {
  echo "STOP_STATE_ERROR=$1"
  exit 2
}

[ "$#" -eq 1 ] || fail "usage: stop-state-facts.sh <state-file>"
[ -f "$1" ] || fail "state file not found: $1"
script_dir=$(cd "$(dirname "${BASH_SOURCE[0]}")" >/dev/null 2>&1 && pwd) \
  || fail "could not resolve this script's own directory to locate validate-state.sh"
out=$(bash "${script_dir}/validate-state.sh" "$1" 2>&1) && [ "${out}" = "STATE_VALID schema=4" ] \
  || fail "the state file is not schema-valid: ${out//$'\n'/; }"
jq -r '
  "STOP_STATE phase=\(.phase) last_round=\(.round)"
  + " last_round_rows=\(.round as $r | [.ledger[]? | select(.round == $r)] | length)"
  + " extra_commits=\(if has("extra_commits") then "array" else "absent" end)"
' "$1" 2>/dev/null || fail "could not read $1"
