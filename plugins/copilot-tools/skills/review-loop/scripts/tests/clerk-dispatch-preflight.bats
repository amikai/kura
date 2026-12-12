#!/usr/bin/env bats

bats_require_minimum_version 1.5.0

load 'test_helper'

SCRIPT="${BATS_TEST_DIRNAME}/../clerk-dispatch-preflight.sh"
PROBE_CHECK="${BATS_TEST_DIRNAME}/lib/gh_probe_check.py"

setup() {
  setup_stub_path
  # github.com reachable by default; the gh-unreachable tests below install their own stub.
  printf '#!/usr/bin/env bash\nexit 0\n' | stub_bin gh
  state="${BATS_TEST_TMPDIR}/state.json"
  jq -n '{schema:4,owner:"o",repo:"r",pr:7,baseline:0,round:1,phase:"review-received",processed_reviews:[{round:1,review_ids:[50]}],ledger:[]}' >"${state}"
}

@test "clerk preflight is an executable four-argument gate" {
  [ -x "${SCRIPT}" ]
  run "${SCRIPT}" /missing 1 full-close no-push extra
  [ "${status}" -eq 2 ]
  [ "${output}" = "CLERK_PREFLIGHT_ERROR code=usage" ]
}

@test "the closed mode matrix is accepted and writes nothing" {
  for case in 'full-close push-required' 'full-close no-push' \
              'verification-only no-push' 'empty-verdict no-push'; do
    read -r mode flag <<<"${case}"
    cp "${state}" "${state}.before"
    run "${SCRIPT}" "${state}" 1 "${mode}" "${flag}"
    [ "${status}" -eq 0 ] || { echo "${case}: ${output}"; false; }
    [ "${output}" = "CLERK_PREFLIGHT_OK round=1 phase=review-received" ]
    cmp "${state}.before" "${state}"
  done

  for mode in verification-only empty-verdict; do
    run "${SCRIPT}" "${state}" 1 "${mode}" push-required
    [ "${status}" -eq 2 ]
    [ "${output}" = "CLERK_PREFLIGHT_ERROR code=mode" ]
  done
}

@test "preflight returns the validated phase for a CI recheck" {
  jq '.phase="ci-failed"' "${state}" >"${state}.new" && mv "${state}.new" "${state}"
  run "${SCRIPT}" "${state}" 1 verification-only no-push
  [ "${status}" -eq 0 ]
  [ "${output}" = "CLERK_PREFLIGHT_OK round=1 phase=ci-failed" ]
}

@test "final lstat rejects symlink FIFO and directory swaps without blocking" {
  for kind in symlink fifo directory; do
    rm -rf "${state}"
    jq -n '{schema:4,owner:"o",repo:"r",pr:7,baseline:0,round:1,phase:"review-received",processed_reviews:[{round:1,review_ids:[50]}],ledger:[]}' >"${state}"
    original="${state}.${kind}.original"
    stub_bin gh <<EOF
#!/usr/bin/env bash
mv "${state}" "${original}"
case "${kind}" in
  symlink) ln -s "${original}" "${state}" ;;
  fifo) mkfifo "${state}" ;;
  directory) mkdir "${state}" ;;
esac
EOF
    run python3 - "${SCRIPT}" "${state}" <<'PY'
import subprocess, sys
try:
    result = subprocess.run([sys.argv[1], sys.argv[2], "1", "full-close", "no-push"],
                            stdout=subprocess.PIPE, stderr=subprocess.PIPE, timeout=3)
except subprocess.TimeoutExpired:
    print("TIMEOUT")
    raise SystemExit(124)
sys.stdout.buffer.write(result.stdout)
raise SystemExit(result.returncode)
PY
    [ "${status}" -eq 1 ] || { echo "${kind}: ${status}: ${output}"; false; }
    [ "${output}" = 'CLERK_PREFLIGHT_FAIL=[{"code":"state-moved"}]' ]
  done
}

@test "HUP INT and TERM return exact signal status without success and remove the private snapshot" {
  marker="${BATS_TEST_TMPDIR}/blocking-gh.started"
  stub_bin gh <<EOF
#!/usr/bin/env bash
trap 'exit 129' HUP
trap 'exit 130' INT
trap 'exit 143' TERM
: >"${marker}"
while :; do sleep 1; done
EOF
  for spec in 'HUP 129' 'INT 130' 'TERM 143'; do
    read -r signal expected <<<"${spec}"
    rm -f "${marker}"
    run python3 - "${SCRIPT}" "${state}" "${marker}" "${BATS_TEST_TMPDIR}" \
      "${signal}" "${expected}" <<'PY'
import glob
import os
import signal
import subprocess
import sys
import time

script, state, marker, private_dir, signal_name, expected = sys.argv[1:]
proc = subprocess.Popen(
    [script, state, "1", "full-close", "no-push"],
    preexec_fn=lambda: signal.signal(signal.SIGINT, signal.SIG_DFL),
    stdout=subprocess.PIPE,
    stderr=subprocess.STDOUT,
    start_new_session=True,
)
deadline = time.monotonic() + 3
pattern = os.path.join(private_dir, ".clerk-preflight.*")
while time.monotonic() < deadline:
    if os.path.exists(marker) and glob.glob(pattern):
        break
    time.sleep(0.02)
else:
    os.killpg(proc.pid, signal.SIGKILL)
    proc.wait()
    raise AssertionError("preflight private snapshot was not observed")
os.killpg(proc.pid, getattr(signal, "SIG" + signal_name))
try:
    output, _ = proc.communicate(timeout=3)
except subprocess.TimeoutExpired:
    os.killpg(proc.pid, signal.SIGKILL)
    proc.wait()
    raise AssertionError("preflight did not terminate after " + signal_name)
assert proc.returncode == int(expected), (signal_name, proc.returncode, output)
assert b"CLERK_PREFLIGHT_OK" not in output, output
assert glob.glob(pattern) == [], glob.glob(pattern)
PY
    [ "${status}" -eq 0 ] || { echo "${signal}: ${output}"; false; }
  done
}

@test "HUP INT and TERM during success cleanup retry cleanup and suppress the commit token" {
  real_rm=$(command -v rm)
  marker="${BATS_TEST_TMPDIR}/cleanup-rm.started"
  calls="${BATS_TEST_TMPDIR}/cleanup-rm.calls"
  stub_bin rm <<EOF
#!/usr/bin/env bash
last=""
for value in "\$@"; do last="\${value}"; done
case "\${last}" in
  *.clerk-preflight.*)
    n=0
    [ ! -f "${calls}" ] || n=\$(cat "${calls}")
    n=\$((n + 1))
    printf '%s\n' "\${n}" >"${calls}"
    if [ "\${n}" -eq 1 ]; then
      trap 'exit 129' HUP
      trap 'exit 130' INT
      trap 'exit 143' TERM
      : >"${marker}"
      while :; do sleep 1; done
    fi
    ;;
esac
exec "${real_rm}" "\$@"
EOF
  for spec in 'HUP 129' 'INT 130' 'TERM 143'; do
    read -r signal expected <<<"${spec}"
    rm -f "${marker}" "${calls}"
    run python3 - "${SCRIPT}" "${state}" "${marker}" "${BATS_TEST_TMPDIR}" \
      "${signal}" "${expected}" <<'PY'
import glob
import os
import signal
import subprocess
import sys
import time

script, state, marker, private_dir, signal_name, expected = sys.argv[1:]
proc = subprocess.Popen(
    [script, state, "1", "full-close", "no-push"],
    preexec_fn=lambda: signal.signal(signal.SIGINT, signal.SIG_DFL),
    stdout=subprocess.PIPE,
    stderr=subprocess.STDOUT,
    start_new_session=True,
)
pattern = os.path.join(private_dir, ".clerk-preflight.*")
deadline = time.monotonic() + 3
while time.monotonic() < deadline:
    if os.path.exists(marker) and glob.glob(pattern):
        break
    time.sleep(0.02)
else:
    os.killpg(proc.pid, signal.SIGKILL)
    proc.wait()
    raise AssertionError("preflight success cleanup was not observed")
os.killpg(proc.pid, getattr(signal, "SIG" + signal_name))
try:
    output, _ = proc.communicate(timeout=3)
except subprocess.TimeoutExpired:
    os.killpg(proc.pid, signal.SIGKILL)
    proc.wait()
    raise AssertionError("preflight cleanup did not terminate after " + signal_name)
assert proc.returncode == int(expected), (signal_name, proc.returncode, output)
assert b"CLERK_PREFLIGHT_OK" not in output, output
assert glob.glob(pattern) == [], glob.glob(pattern)
PY
    [ "${status}" -eq 0 ] || { echo "${signal}: ${output}"; false; }
  done
}

@test "symlink state is rejected and arbitrary CWD is supported" {
  ln -s "${state}" "${BATS_TEST_TMPDIR}/link.json"
  run "${SCRIPT}" "${BATS_TEST_TMPDIR}/link.json" 1 full-close no-push
  [ "${status}" -eq 2 ]
  [ "${output}" = "CLERK_PREFLIGHT_ERROR code=state" ]

  run bash -c 'cd / && "$1" "$2" 1 full-close no-push' _ "${SCRIPT}" "${state}"
  [ "${status}" -eq 0 ]
  [ "${output}" = "CLERK_PREFLIGHT_OK round=1 phase=review-received" ]
  [ -z "$(find "${BATS_TEST_TMPDIR}" -name '.clerk-preflight.*' -print)" ]
}

# --- the environment fails here, once, before a clerk can meet a PUSH_FAILED -----------

@test "preflight fails closed when gh cannot reach github.com, and writes nothing" {
  calls="${BATS_TEST_TMPDIR}/gh-calls"
  stub_bin gh <<EOF
#!/usr/bin/env bash
printf '%s\n' "\$*" >>'${calls}'
echo 'error connecting to api.github.com: x509: certificate signed by unknown authority' >&2
exit 1
EOF
  run --separate-stderr "${SCRIPT}" "${state}" 1 full-close no-push
  [ "${status}" -eq 2 ]
  [ "${output}" = 'CLERK_PREFLIGHT_ERROR code=gh-unreachable' ]
  [[ "${stderr}" == *"x509"* ]]
  [ "$(cat "${calls}")" = "api --hostname github.com rate_limit" ]
}

make_hanging_probe() {
  export GH_PROBE_PID_FILE="${BATS_TEST_TMPDIR}/probe.pid"
  export GH_PROBE_ARGS_FILE="${BATS_TEST_TMPDIR}/probe.args"
  stub_bin gh <<'EOF'
#!/usr/bin/env python3
import json
import os
import sys
import time
from pathlib import Path
Path(os.environ["GH_PROBE_PID_FILE"]).write_text(str(os.getpid()) + "\n")
Path(os.environ["GH_PROBE_ARGS_FILE"]).write_text(json.dumps(sys.argv[1:]))
time.sleep(3600)
EOF
}

copy_probe_control() {
  local mode="$1"
  control_dir="${BATS_TEST_TMPDIR}/control-${mode}"
  mkdir "${control_dir}"
  cp "${SCRIPT}" "${BATS_TEST_DIRNAME}/../validate-state.sh" \
    "${BATS_TEST_DIRNAME}/../lib.sh" "${control_dir}/"
  control_script="${control_dir}/clerk-dispatch-preflight.sh"
  python3 - "${control_script}" "${mode}" <<'PY'
import ast
import sys
from pathlib import Path

path = Path(sys.argv[1])
text = path.read_text()
if sys.argv[2] == "oserror":
    old = 'except OSError as e:\n    print(f"gh probe: {e}", file=sys.stderr); sys.exit(1)\n'
else:
    old = ", timeout=10"
assert text.count(old) == 1, "mutation target changed"
changed = text.replace(old, "", 1)
ast.parse(changed.split("<<'PY'\n", 1)[1].split("\nPY", 1)[0])
path.write_text(changed)
PY
}

@test "missing GH_BIN reports one clean OSError diagnostic and writes nothing" {
  run python3 "${PROBE_CHECK}" "${SCRIPT}" "${state}" "${BATS_TEST_TMPDIR}/missing-gh" oserror ""
  [ "${status}" -eq 0 ] || { echo "${output}"; false; }
  [ "${output}" = "gh probe contract: ok" ]
}

@test "OSError control fails the diagnostic contract even when the public failure token survives" {
  copy_probe_control oserror
  missing="${BATS_TEST_TMPDIR}/missing-gh"
  run --separate-stderr env GH_BIN="${missing}" "${control_script}" "${state}" 1 full-close no-push
  [ "${status}" -eq 2 ]
  [ "${output}" = "CLERK_PREFLIGHT_ERROR code=gh-unreachable" ]
  [[ "${stderr}" == *Traceback* ]]

  run python3 "${PROBE_CHECK}" "${control_script}" "${state}" "${missing}" oserror ""
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"unexpected probe diagnostic"* ]]
}

@test "hanging gh probe respects the real ten-second budget and reaps the probe" {
  make_hanging_probe
  run python3 "${PROBE_CHECK}" "${SCRIPT}" "${state}" "${STUB_BIN}/gh" timeout "${GH_PROBE_PID_FILE}"
  [ "${status}" -eq 0 ] || { echo "${output}"; false; }
  [ "${output}" = "gh probe contract: ok" ]
}

@test "timeout control fails under the outer watchdog instead of hanging the suite" {
  make_hanging_probe
  copy_probe_control timeout
  run python3 "${PROBE_CHECK}" "${control_script}" "${state}" "${STUB_BIN}/gh" timeout "${GH_PROBE_PID_FILE}"
  [ "${status}" -eq 1 ] || { echo "${output}"; false; }
  [[ "${output}" == *"outer watchdog expired"* ]] || { echo "${output}"; false; }
  read -r pid <"${GH_PROBE_PID_FILE}"
  refute kill -0 "${pid}" 2>/dev/null
}

@test "the gh probe honors GH_BIN and a reachable gh passes" {
  # PATH gh is poisoned, not removed: a GH_BIN regression must fail here rather than fall through
  # to whatever real, logged-in gh the developer has on PATH (README's no-real-network contract).
  stub_bin gh <<'EOF'
#!/usr/bin/env bash
echo 'PATH gh must not be consulted when GH_BIN is set' >&2
exit 1
EOF
  calls="${BATS_TEST_TMPDIR}/probe-calls"
  probe="${BATS_TEST_TMPDIR}/gh-probe"
  cat > "${probe}" <<EOF
#!/usr/bin/env bash
printf '%s\n' "\$*" >>'${calls}'
exit 0
EOF
  chmod +x "${probe}"
  run env GH_BIN="${probe}" "${SCRIPT}" "${state}" 1 full-close no-push
  [ "${status}" -eq 0 ]
  [ "${output}" = "CLERK_PREFLIGHT_OK round=1 phase=review-received" ]
  [ "$(cat "${calls}")" = "api --hostname github.com rate_limit" ]
}
