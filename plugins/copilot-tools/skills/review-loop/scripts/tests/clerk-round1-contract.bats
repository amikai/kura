#!/usr/bin/env bats

load 'test_helper'

SKILL="${BATS_TEST_DIRNAME}/../../SKILL.md"

SUMMARIZER="${BATS_TEST_DIRNAME}/../../../../agents/loop-summarizer.md"

section() {
  python3 - "$1" "$2" "$3" <<'PY'
import pathlib, sys
path, start, end = sys.argv[1:]
text = pathlib.Path(path).read_text()
a = text.index(start)
b = text.index(end, a + len(start))
print(text[a:b])
PY
}

@test "reply wrapper keeps four argv and is invoked from the canonical checkout root" {
  closer=$(cat "${BATS_TEST_DIRNAME}/../close-round.sh")
  grep -q 'cd -P -- "${repo_path}" && bash "${script_dir}/reply-round.sh" "${owner}" "${repo}"' <<<"${closer}"
  grep -q 'reply-round.sh <owner> <repo> <pr> <state-file>' "${BATS_TEST_DIRNAME}/../reply-round.sh"
}

@test "summarizer derives CI-fix attribution from ledger row rounds rather than the final round" {
  query=$(section "${SUMMARIZER}" '<!-- ledger-round-attribution -->' '<!-- /ledger-round-attribution -->' \
    | sed -n "s/^[[:space:]]*jq '\\(.*\\)' <state-file>$/\\1/p")
  [ -n "${query}" ]
  run jq -c "${query}" <<'JSON'
{"round":2,"ledger":[
  {"round":1,"comment_id":102,"source":"ci","verdict":"ci-fix"},
  {"round":1,"comment_id":101,"source":"copilot","verdict":"fix"},
  {"round":2,"comment_id":103,"source":"ghas","verdict":"push-back"}
]}
JSON
  [ "${status}" -eq 0 ]
  [ "${output}" = '[{"round":1,"comment_id":101,"source":"copilot","verdict":"fix"},{"round":1,"comment_id":102,"source":"ci","verdict":"ci-fix"},{"round":2,"comment_id":103,"source":"ghas","verdict":"push-back"}]' ]
}

# The CI-fix packet's excerpt selector, extracted from SKILL.md and run with ci-gate.sh replaced by
# a file holding its stdout.
run_excerpt_selector() {
  local doc="$1" gate_output="$2" rc="${3:-3}" snippet
  snippet=$(python3 - "${doc}" <<'PY'
import pathlib, re, sys
text = pathlib.Path(sys.argv[1]).read_text()
blocks = [b for b in re.findall(r"```bash\n(.*?)```", text, re.S)
          if 'capture("^CI_FAILING failing_checks=' in b]
if len(blocks) != 1:
    raise SystemExit("expected one CI_FAILING excerpt selector, found %d" % len(blocks))
print("\n".join(line[2:] if line.startswith("  ") else line for line in blocks[0].splitlines()))
PY
  ) || return 1
  # Pattern and replacement go through variables: bash 3.2 mishandles quoted words inside ${//}.
  local pat="<skill-dir>/scripts/ci-gate.sh <owner> <repo> <head>"
  local rep="{ cat '${gate_output}'; exit ${rc}; }"
  snippet=${snippet//"${pat}"/${rep}}
  bash -c "${snippet}"
}

@test "CI-fix excerpt selector passes a non-failing gate token through for re-routing" {
  head=0123456789abcdef0123456789abcdef01234567
  gate_output="${BATS_TEST_TMPDIR}/ci-gate.out"
  printf 'CI_PENDING checks=["build"] head=%s\n' "${head}" >"${gate_output}"
  run run_excerpt_selector "${SKILL}" "${gate_output}" 1
  [ "${status}" -eq 0 ]
  [ "${output}" = "CI_PENDING checks=[\"build\"] head=${head}" ] || { echo "${output}"; false; }
}

@test "CI-fix excerpt selector pairs each failing check_run_id with its own log excerpt" {
  head=0123456789abcdef0123456789abcdef01234567
  gate_output="${BATS_TEST_TMPDIR}/ci-gate.out"
  python3 - "${gate_output}" "${head}" <<'PY'
import json, sys
path, head = sys.argv[1:]
current = [
    {"name": "build", "conclusion": "failure", "run_id": 9, "check_run_id": 10, "html_url": "u1",
     "log_excerpt": "\ufeff##[group]lint\nfirst\n##[endgroup]"},
    {"name": "build", "conclusion": "failure", "run_id": 9, "check_run_id": 11, "html_url": "u2",
     "log_excerpt": "second log_excerpt=10"},
]
encoded = json.dumps(current, ensure_ascii=False, separators=(",", ":"))
open(path, "w").write("CI_FAILING failing_checks=" + encoded
                      + " legacy_failing=[] bad_workflow_runs=[] head=" + head + "\n")
PY
  expected=$(jq -c . <<<'[
    {"name":"build","run_id":9,"check_run_id":10,"log_excerpt":"\ufeff##[group]lint\nfirst\n##[endgroup]"},
    {"name":"build","run_id":9,"check_run_id":11,"log_excerpt":"second log_excerpt=10"}]')

  run run_excerpt_selector "${SKILL}" "${gate_output}"
  [ "${status}" -eq 0 ] || { echo "${output}"; false; }
  [ "${output}" = "${expected}" ] || { echo "${output}"; false; }

  # Dropping the check_run_id projection breaks the per-check pairing.
  sed 's/map({name, run_id, check_run_id, log_excerpt})/map({name, run_id, log_excerpt})/' "${SKILL}" >"${BATS_TEST_TMPDIR}/skill.md"
  run run_excerpt_selector "${BATS_TEST_TMPDIR}/skill.md" "${gate_output}"
  [ "${output}" != "${expected}" ]
}
