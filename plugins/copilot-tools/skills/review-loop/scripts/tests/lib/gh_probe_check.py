"""Check probe failures against a script copy; bound and reap the entire test process group."""

import json
import os
import signal
import subprocess
import sys
import time
from pathlib import Path


def alive(pid):
    try:
        os.kill(pid, 0)
    except ProcessLookupError:
        return False
    return True


def check(script, state_path, probe, mode, pid_path):
    state = Path(state_path)
    before = state.read_bytes()
    started = time.monotonic()
    process = subprocess.Popen(
        [script, state_path, "1", "full-close", "no-push"],
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        universal_newlines=True,
        env=dict(os.environ, GH_BIN=probe, LC_ALL="C"),
        start_new_session=True,
    )
    timed_out = False
    try:
        try:
            stdout, stderr = process.communicate(timeout=15)
        except subprocess.TimeoutExpired:
            timed_out = True
            os.killpg(process.pid, signal.SIGKILL)
            stdout, stderr = process.communicate(timeout=3)
        elapsed = time.monotonic() - started
        leaked = False
        try:
            os.killpg(process.pid, 0)
            leaked = True
        except ProcessLookupError:
            pass
    finally:
        try:
            os.killpg(process.pid, signal.SIGKILL)
        except ProcessLookupError:
            pass
        process.wait(timeout=3)

    if pid_path:
        marker = Path(pid_path)
        assert marker.is_file(), "hanging probe never started"
        pid = int(marker.read_text())
        # Reaping a killed probe can lag under parallel test load; this wait is not the bound
        # under test.
        deadline = time.monotonic() + 5
        while alive(pid) and time.monotonic() < deadline:
            time.sleep(0.02)
        assert not alive(pid), "probe process remains alive"
    assert not timed_out, "outer watchdog expired without a bounded gh probe"
    assert not leaked, "preflight left its process group alive"
    assert process.returncode == 2, (
        "unexpected probe status",
        process.returncode,
        stdout,
        stderr,
    )
    assert stdout == "CLERK_PREFLIGHT_ERROR code=gh-unreachable\n", (
        "unexpected probe stdout",
        stdout,
    )
    if mode == "oserror":
        lines = stderr.splitlines()
        assert (
            len(lines) == 1
            and lines[0].startswith("gh probe: [Errno 2]")
            and repr(probe) in lines[0]
            and "Traceback" not in stderr
        ), ("unexpected probe diagnostic", stderr)
    elif mode == "timeout":
        assert stderr == "gh probe: no answer from github.com within 10s\n", (
            "unexpected probe diagnostic",
            stderr,
        )
        assert 9 <= elapsed < 15, ("unexpected probe duration", elapsed)
        args = json.loads(Path(os.environ["GH_PROBE_ARGS_FILE"]).read_text())
        assert args == ["api", "--hostname", "github.com", "rate_limit"], args
    else:
        raise AssertionError("unknown probe test mode")
    assert state.read_bytes() == before, "preflight changed state on probe failure"
    assert not list(state.parent.glob(".clerk-preflight.*")), "private snapshot remains"
    print("gh probe contract: ok")


if __name__ == "__main__":
    check(*sys.argv[1:])
