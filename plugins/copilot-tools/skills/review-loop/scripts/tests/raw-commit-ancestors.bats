#!/usr/bin/env bats

load 'test_helper'

setup() {
  HELPER="${BATS_TEST_DIRNAME}/../raw-commit-ancestors.py"
  CHECKER="${BATS_TEST_DIRNAME}/lib/raw_commit_ancestors_check.py"
  repo_dir="${BATS_TEST_TMPDIR}/repo"
  git init -q "${repo_dir}"
  git -C "${repo_dir}" config user.email test@example.com
  git -C "${repo_dir}" config user.name Test
  echo base >"${repo_dir}/f"
  git -C "${repo_dir}" add f
  git -C "${repo_dir}" commit -q -m base
  echo next >>"${repo_dir}/f"
  git -C "${repo_dir}" commit -q -am next
  HEAD_SHA=$(git -C "${repo_dir}" rev-parse HEAD)
  PARENT_SHA=$(git -C "${repo_dir}" rev-parse HEAD~1)
  pid_file="${BATS_TEST_TMPDIR}/cat-file.pid"
  ancestor_file="${BATS_TEST_TMPDIR}/ancestors"
  : >"${pid_file}"
  : >"${ancestor_file}"
  chmod 600 "${pid_file}" "${ancestor_file}"

  fake_git="${BATS_TEST_TMPDIR}/fake-git.py"
  cat >"${fake_git}" <<'PY'
#!/usr/bin/env python3
from __future__ import print_function
import os
import signal
import subprocess
import sys
import time

mode = os.environ.get("FAKE_CAT_MODE", "normal")
if "--batch" not in sys.argv:
    sys.exit(91)

def commit():
    return b"tree " + (b"a" * 40) + b"\n\nbody\n"

def ignoring_child():
    code = "import signal,time; signal.signal(signal.SIGTERM, signal.SIG_IGN); time.sleep(30)"
    return subprocess.Popen([sys.executable, "-c", code])

def record(child):
    live = os.environ.get("FAKE_LIVE_FILE")
    if live:
        with open(live, "w") as stream:
            stream.write("{} {}\n".format(os.getpid(), child.pid))

def blocked_processes():
    signal.signal(signal.SIGTERM, signal.SIG_IGN)
    child = ignoring_child()
    record(child)

def block_after(prefix):
    blocked_processes()
    sys.stdout.buffer.write(prefix)
    sys.stdout.buffer.flush()
    try:
        while True:
            sys.stdout.buffer.write(b"x" * 65536)
            sys.stdout.buffer.flush()
    except (BrokenPipeError, OSError):
        while True:
            time.sleep(1)

def block_silently():
    blocked_processes()
    while True:
        time.sleep(1)

spawned = False
while True:
    request = sys.stdin.buffer.readline()
    if not request:
        break
    oid = request.rstrip(b"\n")
    raw = commit()
    if mode == "oversized-block":
        block_after(oid + b" commit 1048577\n")
    if mode == "malformed-block":
        block_after(b"malformed response\n")
    if mode == "block":
        block_silently()
    if mode == "term-leader-child":
        child = ignoring_child()
        record(child)
        sys.stdout.buffer.write(b"malformed response\n")
        sys.stdout.buffer.flush()
        while True:
            time.sleep(1)
    if mode == "zero-leader-child" and not spawned:
        child = ignoring_child()
        record(child)
        spawned = True
    if mode == "missing":
        sys.stdout.buffer.write(oid + b" missing\n")
    elif mode == "wrong-oid":
        sys.stdout.buffer.write((b"f" * 40) + b" commit " + str(len(raw)).encode("ascii") + b"\n" + raw + b"\n")
    elif mode == "blob":
        sys.stdout.buffer.write(oid + b" blob " + str(len(raw)).encode("ascii") + b"\n" + raw + b"\n")
    elif mode == "short":
        sys.stdout.buffer.write(oid + b" commit " + str(len(raw) + 2).encode("ascii") + b"\n" + raw + b"\n")
    elif mode == "bad-framing":
        sys.stdout.buffer.write(oid + b" commit " + str(len(raw)).encode("ascii") + b"\n" + raw + b"X")
    elif mode == "extra-framing":
        sys.stdout.buffer.write(oid + b" commit " + str(len(raw)).encode("ascii") + b"\n" + raw + b"\nextra")
    else:
        sys.stdout.buffer.write(oid + b" commit " + str(len(raw)).encode("ascii") + b"\n" + raw + b"\n")
    sys.stdout.buffer.flush()
    if mode in ("short", "bad-framing", "extra-framing"):
        sys.exit(0)

if mode == "nonzero":
    sys.exit(7)
PY
  chmod +x "${fake_git}"
}

run_fake_case() {
  local mode live_file helper_stdout
  mode="$1"
  live_file="${BATS_TEST_TMPDIR}/live-${mode}"
  helper_stdout="${BATS_TEST_TMPDIR}/stdout-${mode}"
  : >"${pid_file}"
  : >"${ancestor_file}"
  python3 - "${HELPER}" "${fake_git}" "${repo_dir}" "${HEAD_SHA}" "${pid_file}" \
    "${ancestor_file}" "${mode}" "${helper_stdout}" "${live_file}" <<'PY'
import os, signal, subprocess, sys, time
helper, fake, repo, head, pid_file, ancestors, mode, stdout_path, live = sys.argv[1:]
env = dict(os.environ, GIT_BIN=fake, FAKE_CAT_MODE=mode, FAKE_LIVE_FILE=live)
with open(stdout_path, "wb") as stdout:
    proc = subprocess.Popen([helper, repo, head, pid_file, ancestors],
                            stdout=stdout, stderr=subprocess.PIPE, env=env)
    try:
        _, stderr = proc.communicate(timeout=5)
    except subprocess.TimeoutExpired:
        if os.path.exists(live):
            values = [int(value) for value in open(live).read().split()]
            if values:
                try:
                    os.killpg(values[0], signal.SIGKILL)
                except ProcessLookupError:
                    pass
        proc.kill()
        proc.wait()
        raise AssertionError("helper exceeded five seconds in {}".format(mode))
assert proc.returncode != 0, (mode, proc.returncode)
assert os.path.getsize(stdout_path) == 0, (mode, open(stdout_path, "rb").read())
assert os.path.getsize(ancestors) == 0, (mode, open(ancestors, "rb").read())
assert open(pid_file).read() == "", (mode, open(pid_file).read())
assert len(stderr) <= 512, (mode, len(stderr))
if mode in ("oversized-block", "malformed-block", "term-leader-child", "zero-leader-child"):
    assert os.path.exists(live), "{} never started the fake process group".format(mode)
alive = []
if os.path.exists(live):
    deadline = time.monotonic() + 1
    values = [int(value) for value in open(live).read().split()]
    while time.monotonic() < deadline:
        alive = []
        for pid in values:
            try:
                os.kill(pid, 0)
            except ProcessLookupError:
                continue
            alive.append(pid)
        if not alive:
            break
        time.sleep(0.02)
    for pid in alive:
        try:
            os.kill(pid, signal.SIGKILL)
        except ProcessLookupError:
            pass
assert not alive, "{} left processes alive: {}".format(mode, alive)
PY
}

@test "pure ancestry-header parsing traversal de-duplication and fixed-limit controls pass" {
  run python3 "${CHECKER}"
  [ "${status}" -eq 0 ] || { echo "${output}"; false; }
  [ "${output}" = "raw ancestry-header checks: ok" ]
}

@test "helper and checker parse with the Python 3.6 grammar and reject newer syntax and selected API controls" {
  run python3 - "${HELPER}" "${CHECKER}" <<'PY'
import ast, pathlib, sys
for path in sys.argv[1:]:
    source = pathlib.Path(path).read_text()
    ast.parse(source, filename=path, feature_version=(3, 6))
    forbidden = ("dataclasses", ".is_relative_to(", "zoneinfo", "removeprefix(", "removesuffix(")
    assert not any(token in source for token in forbidden), path
try:
    ast.parse("if (value := 1):\n    pass\n", feature_version=(3, 6))
except SyntaxError:
    pass
else:
    raise AssertionError("the Python 3.6 syntax control did not fail")
PY
  [ "${status}" -eq 0 ] || { echo "${output}"; false; }

  py36=$(command -v python3.6 || true)
  if [ -n "${py36}" ]; then
    run "${py36}" -m py_compile "${HELPER}" "${CHECKER}"
    [ "${status}" -eq 0 ] || { echo "${output}"; false; }
  fi
}

@test "real Git root and linear traversal atomically publish sorted complete ancestry" {
  run "${HELPER}" "${repo_dir}" "${HEAD_SHA}" "${pid_file}" "${ancestor_file}"
  [ "${status}" -eq 0 ] || { echo "${output}"; false; }
  [ -z "${output}" ]
  expected=$(printf '%s\n%s\n' "${HEAD_SHA}" "${PARENT_SHA}" | sort)
  [ "$(cat "${ancestor_file}")" = "${expected}" ]
  [ ! -s "${pid_file}" ]
}

@test "publication requires a zero cat-file exit; an otherwise valid nonzero exit publishes nothing" {
  run env GIT_BIN="${fake_git}" FAKE_CAT_MODE=normal \
    "${HELPER}" "${repo_dir}" "${HEAD_SHA}" "${pid_file}" "${ancestor_file}"
  [ "${status}" -eq 0 ] || { echo "${output}"; false; }
  [ -z "${output}" ]
  [ "$(cat "${ancestor_file}")" = "${HEAD_SHA}" ]
  [ ! -s "${pid_file}" ]

  run run_fake_case nonzero
  [ "${status}" -eq 0 ] || { echo "${output}"; false; }
}

@test "missing type OID size and framing failures publish no ancestors" {
  for mode in missing wrong-oid blob short bad-framing extra-framing; do
    run run_fake_case "${mode}"
    [ "${status}" -eq 0 ] || { echo "${mode}: ${output}"; false; }
  done
}

@test "oversized and malformed blocked producers are killed reaped and bounded" {
  for mode in oversized-block malformed-block; do
    run run_fake_case "${mode}"
    [ "${status}" -eq 0 ] || { echo "${mode}: ${output}"; false; }
  done
}

@test "cleanup follows the whole group after leader TERM exit and zero exit with a pipe holder" {
  for mode in term-leader-child zero-leader-child; do
    run run_fake_case "${mode}"
    [ "${status}" -eq 0 ] || { echo "${mode}: ${output}"; false; }
  done
}

@test "invalid PID files are rejected without truncating their content" {
  printf 'retain-mode\n' >"${pid_file}"
  chmod 640 "${pid_file}"
  run env GIT_BIN="${fake_git}" FAKE_CAT_MODE=normal \
    "${HELPER}" "${repo_dir}" "${HEAD_SHA}" "${pid_file}" "${ancestor_file}"
  [ "${status}" -ne 0 ]
  [[ "${output}" != *usage* ]]
  [ "$(cat "${pid_file}")" = retain-mode ]
  [ ! -s "${ancestor_file}" ]

  target="${BATS_TEST_TMPDIR}/pid-target"
  printf 'retain-link\n' >"${target}"
  chmod 600 "${target}"
  rm "${pid_file}"
  ln -s "${target}" "${pid_file}"
  run env GIT_BIN="${fake_git}" FAKE_CAT_MODE=normal \
    "${HELPER}" "${repo_dir}" "${HEAD_SHA}" "${pid_file}" "${ancestor_file}"
  [ "${status}" -ne 0 ]
  [[ "${output}" != *usage* ]]
  [ "$(cat "${target}")" = retain-link ]
  [ ! -s "${ancestor_file}" ]
}

@test "no-reader PID and output FIFOs fail promptly without publication or path disclosure" {
  fifo_git="${BATS_TEST_TMPDIR}/fifo-git.py"
  cat >"${fifo_git}" <<'PY'
#!/usr/bin/env python3
from __future__ import print_function
import os
import sys
marker = os.environ["FIFO_CHILD_MARKER"]
with open(marker, "w") as stream:
    stream.write(str(os.getpid()) + "\n")
for request in sys.stdin.buffer:
    oid = request.rstrip(b"\n")
    raw = b"tree " + (b"a" * 40) + b"\n\nbody\n"
    sys.stdout.buffer.write(oid + b" commit " + str(len(raw)).encode("ascii") + b"\n")
    sys.stdout.buffer.write(raw + b"\n")
    sys.stdout.buffer.flush()
PY
  chmod +x "${fifo_git}"

  runner="${BATS_TEST_TMPDIR}/fifo-runner.py"
  cat >"${runner}" <<'PY'
from __future__ import print_function
import importlib.util
import os
import sys
import time
helper, repo, head, pid_file, output_file, marker = sys.argv[1:]
spec = importlib.util.spec_from_file_location("raw_commit_ancestors", helper)
module = importlib.util.module_from_spec(spec)
spec.loader.exec_module(module)
real_popen = module.subprocess.Popen
def observed_popen(*args, **kwargs):
    proc = real_popen(*args, **kwargs)
    deadline = time.monotonic() + 2
    while time.monotonic() < deadline and not os.path.exists(marker):
        time.sleep(0.01)
    if not os.path.exists(marker):
        proc.kill()
        proc.wait()
        raise AssertionError("cat-file child did not publish its startup marker")
    return proc
module.subprocess.Popen = observed_popen
raise SystemExit(module.main([helper, repo, head, pid_file, output_file]))
PY

  for kind in pid output; do
    pid_owner="${BATS_TEST_TMPDIR}/${kind}.pid"
    output_owner="${BATS_TEST_TMPDIR}/${kind}.ancestors"
    marker="${BATS_TEST_TMPDIR}/${kind}.child"
    stderr_file="${BATS_TEST_TMPDIR}/${kind}.stderr"
    rm -f "${pid_owner}" "${output_owner}" "${marker}" "${stderr_file}"
    if [ "${kind}" = pid ]; then
      mkfifo "${pid_owner}"
      printf 'retain-output\n' >"${output_owner}"
      chmod 600 "${output_owner}"
    else
      : >"${pid_owner}"
      chmod 600 "${pid_owner}"
      mkfifo "${output_owner}"
    fi

    run python3 - "${runner}" "${HELPER}" "${fifo_git}" "${repo_dir}" "${HEAD_SHA}" \
      "${pid_owner}" "${output_owner}" "${marker}" "${stderr_file}" "${kind}" <<'PY'
import os
import signal
import stat
import subprocess
import sys
runner, helper, fake, repo, head, pid_file, output_file, marker, stderr_file, kind = sys.argv[1:]
env = dict(os.environ, GIT_BIN=fake, FIFO_CHILD_MARKER=marker)
with open(stderr_file, "wb") as stderr:
    proc = subprocess.Popen(
        [sys.executable, runner, helper, repo, head, pid_file, output_file, marker],
        stdout=subprocess.PIPE,
        stderr=stderr,
        env=env,
        start_new_session=True,
    )
    try:
        stdout, _ = proc.communicate(timeout=3)
    except subprocess.TimeoutExpired:
        if os.path.exists(marker):
            child = int(open(marker).read())
            try:
                os.killpg(child, signal.SIGKILL)
            except ProcessLookupError:
                pass
        os.killpg(proc.pid, signal.SIGKILL)
        proc.wait()
        raise AssertionError(kind + " FIFO open blocked")
assert proc.returncode != 0, (kind, proc.returncode)
assert stdout == b"", (kind, stdout)
stderr = open(stderr_file, "rb").read()
assert 0 < len(stderr) <= 512, (kind, len(stderr))
assert os.fsencode(pid_file) not in stderr and os.fsencode(output_file) not in stderr, stderr
assert b"raw ancestry error:" in stderr, stderr
if kind == "pid":
    assert open(output_file, "rb").read() == b"retain-output\n"
    assert stat.S_ISFIFO(os.stat(pid_file).st_mode)
    child = int(open(marker).read())
    try:
        os.kill(child, 0)
    except ProcessLookupError:
        pass
    else:
        os.killpg(child, signal.SIGKILL)
        raise AssertionError("PID FIFO failure left cat-file alive")
else:
    assert open(pid_file, "rb").read() == b""
    assert stat.S_ISFIFO(os.stat(output_file).st_mode)
    hidden = [name for name in os.listdir(os.path.dirname(output_file))
              if name.startswith("." + os.path.basename(output_file) + ".")]
    assert hidden == [], hidden
PY
    [ "${status}" -eq 0 ] || { echo "${kind}: ${output}"; false; }
  done
}

@test "direct helper HUP INT and TERM clean the blocked process group" {
  for spec in 'HUP 129' 'INT 130' 'TERM 143'; do
    read -r signal expected <<<"${spec}"
    live="${BATS_TEST_TMPDIR}/signal-${signal}.live"
    : >"${pid_file}"
    : >"${ancestor_file}"
    env GIT_BIN="${fake_git}" FAKE_CAT_MODE=block FAKE_LIVE_FILE="${live}" \
      "${HELPER}" "${repo_dir}" "${HEAD_SHA}" "${pid_file}" "${ancestor_file}" \
      >"${BATS_TEST_TMPDIR}/signal-${signal}.stdout" 2>/dev/null &
    helper_pid=$!
    for _ in $(seq 1 40); do [ -s "${live}" ] && break; sleep 0.05; done
    [ -s "${live}" ]
    kill -s "${signal}" "${helper_pid}"
    wait "${helper_pid}" && actual=0 || actual=$?
    [ "${actual}" -eq "${expected}" ] || { echo "${signal}: ${actual}"; false; }
    [ ! -s "${BATS_TEST_TMPDIR}/signal-${signal}.stdout" ]
    [ ! -s "${ancestor_file}" ]
    [ ! -s "${pid_file}" ]
    for pid in $(cat "${live}"); do
      run kill -0 "${pid}"
      [ "${status}" -ne 0 ] || { echo "${signal} left ${pid} alive"; false; }
    done
  done
}

@test "range mode publishes intrinsic root linear merge and second-parent sets in one cat-file session" {
  tree=$(git -C "${repo_dir}" rev-parse 'HEAD^{tree}')
  side=$(printf 'side\n' | git -C "${repo_dir}" commit-tree "${tree}" -p "${PARENT_SHA}")
  merge=$(printf 'merge\n' | git -C "${repo_dir}" commit-tree "${tree}" -p "${HEAD_SHA}" -p "${side}")
  git_log="${BATS_TEST_TMPDIR}/range-git.log"
  real_git=$(command -v git)
  logging_git="${BATS_TEST_TMPDIR}/logging-git"
  cat >"${logging_git}" <<EOF
#!/usr/bin/env bash
printf '%s\\n' "\$*" >>"${git_log}"
exec "${real_git}" "\$@"
EOF
  chmod +x "${logging_git}"

  run env GIT_BIN="${logging_git}" "${HELPER}" --range "${repo_dir}" "${PARENT_SHA}" \
    "${merge}" "${pid_file}" "${ancestor_file}"
  [ "${status}" -eq 0 ] || { echo "${output}"; false; }
  expected=$(printf '%s\n%s\n%s\n' "${HEAD_SHA}" "${side}" "${merge}" | sort)
  [ "$(cat "${ancestor_file}")" = "${expected}" ]
  [ "$(grep -c 'cat-file --batch' "${git_log}")" -eq 1 ]
  [ ! -s "${pid_file}" ]
}

@test "range mode distinguishes successful empty output from invalid endpoints and non-ancestry" {
  printf 'sentinel\n' >"${ancestor_file}"
  run "${HELPER}" --range "${repo_dir}" "${HEAD_SHA}" "${HEAD_SHA}" \
    "${pid_file}" "${ancestor_file}"
  [ "${status}" -eq 0 ] || { echo "${output}"; false; }
  [ ! -s "${ancestor_file}" ]
  [ ! -s "${pid_file}" ]

  tree=$(git -C "${repo_dir}" rev-parse 'HEAD^{tree}')
  unrelated=$(printf 'root\n' | git -C "${repo_dir}" commit-tree "${tree}")
  blob=$(printf 'blob\n' | git -C "${repo_dir}" hash-object -w --stdin)
  git -C "${repo_dir}" tag -a range-tag -m tag "${HEAD_SHA}"
  tag=$(git -C "${repo_dir}" rev-parse refs/tags/range-tag)
  for spec in \
    "${unrelated} ${HEAD_SHA}" \
    "ffffffffffffffffffffffffffffffffffffffff ${HEAD_SHA}" \
    "${blob} ${HEAD_SHA}" \
    "${tag} ${HEAD_SHA}" \
    "${PARENT_SHA} FFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFF" \
    "${PARENT_SHA} not-a-sha"; do
    read -r base head <<<"${spec}"
    : >"${pid_file}"
    : >"${ancestor_file}"
    run "${HELPER}" --range "${repo_dir}" "${base}" "${head}" \
      "${pid_file}" "${ancestor_file}"
    [ "${status}" -ne 0 ] || { echo "unexpected success: ${spec}"; false; }
    [ ! -s "${ancestor_file}" ]
    [ ! -s "${pid_file}" ]
  done
}

@test "range mode ignores replacement refs and regular FIFO symlink directory graft paths" {
  tree=$(git -C "${repo_dir}" rev-parse 'HEAD^{tree}')
  side=$(printf 'side\n' | git -C "${repo_dir}" commit-tree "${tree}" -p "${PARENT_SHA}")
  forged=$(printf 'forged merge\n' | git -C "${repo_dir}" commit-tree "${tree}" \
    -p "${PARENT_SHA}" -p "${side}")
  git -C "${repo_dir}" replace "${HEAD_SHA}" "${forged}"

  run "${HELPER}" --range "${repo_dir}" "${PARENT_SHA}" "${HEAD_SHA}" \
    "${pid_file}" "${ancestor_file}"
  [ "${status}" -eq 0 ] || { echo "replace: ${output}"; false; }
  [ "$(cat "${ancestor_file}")" = "${HEAD_SHA}" ]
  git -C "${repo_dir}" replace -d "${HEAD_SHA}"

  graft="${repo_dir}/.git/info/grafts"
  target="${BATS_TEST_TMPDIR}/graft-target"
  for kind in regular fifo symlink directory; do
    rm -rf "${graft}" "${target}"
    case "${kind}" in
      regular) printf '%s %s %s\n' "${HEAD_SHA}" "${PARENT_SHA}" "${side}" >"${graft}" ;;
      fifo) mkfifo "${graft}" ;;
      symlink)
        printf '%s %s %s\n' "${HEAD_SHA}" "${PARENT_SHA}" "${side}" >"${target}"
        ln -s "${target}" "${graft}"
        ;;
      directory) mkdir "${graft}" ;;
    esac
    : >"${pid_file}"
    : >"${ancestor_file}"
    run "${HELPER}" --range "${repo_dir}" "${PARENT_SHA}" "${HEAD_SHA}" \
      "${pid_file}" "${ancestor_file}"
    [ "${status}" -eq 0 ] || { echo "${kind}: ${output}"; false; }
    [ "$(cat "${ancestor_file}")" = "${HEAD_SHA}" ]
    [ ! -s "${pid_file}" ]
  done
  rm -rf "${graft}" "${target}"
}

@test "range mode ignores transient and linked-worktree legacy graft metadata" {
  raw_base="${PARENT_SHA}"
  expected="${HEAD_SHA}"$'\n'
  for n in $(seq 1 30); do
    printf '%s\n' "${n}" >>"${repo_dir}/f"
    git -C "${repo_dir}" commit -q -am "range ${n}"
    expected="${expected}$(git -C "${repo_dir}" rev-parse HEAD)"$'\n'
  done
  raw_head=$(git -C "${repo_dir}" rev-parse HEAD)
  expected=$(printf '%s' "${expected}" | sed '/^$/d' | sort -u)
  tree=$(git -C "${repo_dir}" rev-parse 'HEAD^{tree}')
  side=$(printf 'side\n' | git -C "${repo_dir}" commit-tree "${tree}" -p "${raw_base}")
  graft="${repo_dir}/.git/info/grafts"
  stop="${BATS_TEST_TMPDIR}/stop-graft-flip"
  (
    while [ ! -e "${stop}" ]; do
      printf '%s %s %s\n' "${raw_head}" "${raw_base}" "${side}" >"${graft}.new"
      mv "${graft}.new" "${graft}"
      rm -f "${graft}"
    done
  ) &
  flipper=$!
  run "${HELPER}" --range "${repo_dir}" "${raw_base}" "${raw_head}" \
    "${pid_file}" "${ancestor_file}"
  : >"${stop}"
  wait "${flipper}"
  [ "${status}" -eq 0 ] || { echo "transient: ${output}"; false; }
  [ "$(cat "${ancestor_file}")" = "${expected}" ]
  rm -f "${graft}" "${graft}.new"

  linked="${BATS_TEST_TMPDIR}/linked"
  git -C "${repo_dir}" worktree add -q -b range-linked "${linked}" "${raw_head}"
  printf '%s %s %s\n' "${raw_head}" "${raw_base}" "${side}" >"${graft}"
  : >"${pid_file}"
  : >"${ancestor_file}"
  run "${HELPER}" --range "${linked}" "${raw_base}" "${raw_head}" \
    "${pid_file}" "${ancestor_file}"
  [ "${status}" -eq 0 ] || { echo "linked: ${output}"; false; }
  [ "$(cat "${ancestor_file}")" = "${expected}" ]
  [ ! -s "${pid_file}" ]
}

@test "HUP INT and TERM during transactional publication leave the target unchanged and remove hidden staging files" {
  runner="${BATS_TEST_TMPDIR}/output-signal.py"
  cat >"${runner}" <<'PY'
from __future__ import print_function
import importlib.util
import os
import signal
import sys
helper, repo, head, pid_file, output_file, signal_name = sys.argv[1:]
spec = importlib.util.spec_from_file_location("raw_commit_ancestors", helper)
module = importlib.util.module_from_spec(spec)
spec.loader.exec_module(module)
class Session(object):
    def __init__(self, repo_path, pid_path, limits):
        self.read_object = lambda oid: b""
    def finish_success(self):
        pass
    def abort(self):
        pass
module.CatFileSession = Session
module.walk_ancestors = lambda reader, requested, limits: set([requested, "1" * 40])
def interrupted_write(descriptor, payload):
    os.write(descriptor, payload[:7])
    os.kill(os.getpid(), getattr(signal, "SIG" + signal_name))
module._write_all = interrupted_write
sys.exit(module.main([helper, repo, head, pid_file, output_file]))
PY
  for spec in 'HUP 129' 'INT 130' 'TERM 143'; do
    read -r signal expected <<<"${spec}"
    : >"${pid_file}"
    : >"${ancestor_file}"
    run python3 "${runner}" "${HELPER}" "${repo_dir}" "${HEAD_SHA}" "${pid_file}" \
      "${ancestor_file}" "${signal}"
    [ "${status}" -eq "${expected}" ] || { echo "${signal}: ${status} ${output}"; false; }
    [ ! -s "${ancestor_file}" ]
    assert_matching_files "${BATS_TEST_TMPDIR}" '.ancestors.*' ""
  done

  staging_sentinel="${BATS_TEST_TMPDIR}/.ancestors.control"
  : >"${staging_sentinel}"
  assert_matching_files "${BATS_TEST_TMPDIR}" '.ancestors.*' "${staging_sentinel}"
  rm "${staging_sentinel}"
  assert_matching_files "${BATS_TEST_TMPDIR}" '.ancestors.*' ""
}
