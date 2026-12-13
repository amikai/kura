#!/usr/bin/env bash
# clerk-dispatch-preflight.sh <state-file> <round> <mode> <push-required|no-push>
#
# Checks that one round close can start: the state file validates, names the round, and has its
# ledger and processed_reviews shape. Probes `gh api --hostname github.com rate_limit` (10s budget)
# as the last snapshot-derived check: an environment that cannot reach GitHub fails here, once, as
# `CLERK_PREFLIGHT_ERROR code=gh-unreachable`. Writes nothing. Honors GH_BIN for tests.
#
# stdout: `CLERK_PREFLIGHT_OK round=<n> phase=<p>` (exit 0), `CLERK_PREFLIGHT_FAIL=[{"code":
# "state-moved"}]` (exit 1) or `CLERK_PREFLIGHT_ERROR code=<code>` (exit 2).

set -uo pipefail
umask 077

GH="${GH_BIN:-gh}"

tmp=""
cleaned=false
# shellcheck disable=SC2329  # invoked by trap
cleanup() {
  [ "${cleaned}" = false ] || return 0
  [ -z "${tmp}" ] || rm -f -- "${tmp}" || return 1
  cleaned=true
}
# shellcheck disable=SC2329  # invoked by trap
terminate() {
  local status="$1"
  trap - EXIT HUP INT TERM
  cleanup
  exit "${status}"
}
trap cleanup EXIT
trap 'terminate 129' HUP
trap 'terminate 130' INT
trap 'terminate 143' TERM

error() {
  echo "CLERK_PREFLIGHT_ERROR code=$1"
  exit 2
}

# gh_reachable: exit 0 when `gh api rate_limit` completes against github.com within 10s; the first
# stderr line of the failure goes to stderr so the operator sees the cause (TLS, auth, sandbox).
gh_reachable() {
  python3 - "${GH}" <<'PY'
import subprocess, sys
cmd = [sys.argv[1], "api", "--hostname", "github.com", "rate_limit"]
try:
    r = subprocess.run(cmd, capture_output=True, text=True, timeout=10)
except subprocess.TimeoutExpired:
    print("gh probe: no answer from github.com within 10s", file=sys.stderr); sys.exit(1)
except OSError as e:
    print(f"gh probe: {e}", file=sys.stderr); sys.exit(1)
if r.returncode != 0:
    first = (r.stderr.strip().splitlines() or [f"exit {r.returncode}"])[0]
    print(f"gh probe: {first}", file=sys.stderr); sys.exit(1)
PY
}

[ "$#" -eq 4 ] || error usage
state_file="$1"
round_arg="$2"
mode="$3"
push_flag="$4"
[[ "${round_arg}" =~ ^[1-9][0-9]*$ ]] || error round

case "${mode}:${push_flag}" in
  full-close:push-required|full-close:no-push|verification-only:no-push|empty-verdict:no-push) ;;
  *) error mode ;;
esac

script_dir=$(cd -P -- "$(dirname -- "${BASH_SOURCE[0]}")" 2>/dev/null && pwd -P) || error operation
# shellcheck source=lib.sh
. "${script_dir}/lib.sh" >/dev/null 2>&1 || error operation
validator="${script_dir}/validate-state.sh"
[ -x "${validator}" ] || error operation
[ -f "${state_file}" ] && [ -r "${state_file}" ] && [ ! -L "${state_file}" ] || error state
state_shape_ok "${state_file}" required false required || error state

tmp=$(mktemp "$(dirname -- "${state_file}")/.clerk-preflight.XXXXXX") || error operation
cp -- "${state_file}" "${tmp}" 2>/dev/null || error operation
chmod 600 "${tmp}" 2>/dev/null || error operation
validation=$(bash "${validator}" "${tmp}" 2>/dev/null)
validation_status=$?
[ "${validation_status}:${validation}" = "0:STATE_VALID schema=4" ] || error state

state_round=$(jq -er '.round | select(type=="number" and .==floor and .>0) | tostring' "${tmp}" 2>/dev/null) || error state
state_phase=$(jq -er '.phase | select(type=="string" and length>0)' "${tmp}" 2>/dev/null) || error state
[ "${state_round}" = "${round_arg}" ] || error round
processed=$(jq -er --argjson r "${round_arg}" '[.processed_reviews[] | select(.round==$r and (.review_ids|type)=="array" and (.review_ids|length)>0)] | length' "${tmp}" 2>/dev/null) || error operation
[ "${processed}" -eq 1 ] || error state

# Last among the snapshot-derived checks, so none of the outcomes above is masked by an unreachable
# environment; the only FAIL left is the `cmp` below.
gh_reachable || error gh-unreachable

if [ -L "${state_file}" ] || [ ! -f "${state_file}" ] || ! cmp -s -- "${tmp}" "${state_file}"; then
  echo 'CLERK_PREFLIGHT_FAIL=[{"code":"state-moved"}]'
  exit 1
fi
cleanup || error operation
trap - EXIT HUP INT TERM
echo "CLERK_PREFLIGHT_OK round=${round_arg} phase=${state_phase}"
exit 0
