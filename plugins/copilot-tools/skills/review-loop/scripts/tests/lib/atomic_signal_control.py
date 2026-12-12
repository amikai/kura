"""Synchronize signals with real jq output or a real rename; reap every child."""

import json
import os
import signal
import subprocess
import sys
import time
from pathlib import Path


def operation(tool, args):
    sync = Path(os.environ["SIGNAL_SYNC"])
    stage = os.environ["SIGNAL_STAGE"]
    source = args[0] if args else ""
    selected = (
        tool == "jq"
        and stage == "jq"
        and "--arg" in args
        and os.environ.get("SIGNAL_JQ_ARG", "script") in args
    ) or (
        tool == "mv"
        and stage.startswith("mv-")
        and Path(source).name.startswith(os.environ["SIGNAL_PREFIX"])
    )
    real = os.environ[f"REAL_{tool.upper()}"]
    if not selected:
        os.execv(real, [real, *args])
    if stage == "mv-after":
        subprocess.run([real, *args], check=True)
    (sync / "ready.tmp").write_text(json.dumps({"operation": os.getpid()}))
    (sync / "ready.tmp").replace(sync / "ready")
    deadline = time.monotonic() + 10
    while not (sync / "release").exists():
        if time.monotonic() >= deadline:
            raise RuntimeError("signal controller did not release operation")
        time.sleep(0.005)
    if stage == "mv-before":
        return 1
    if stage == "mv-after":
        return 0
    os.execv(real, [real, *args])


def control(stage, target, signame, command):
    sync = Path(os.environ["SIGNAL_SYNC"])
    sync.mkdir()
    env = dict(os.environ, SIGNAL_STAGE=stage)
    # Parallel Bats workers can inherit SIGINT ignored; model a foreground caller.
    signal.signal(signal.SIGINT, signal.default_int_handler)
    process = subprocess.Popen(
        command, env=env, stdout=subprocess.PIPE, stderr=subprocess.PIPE
    )
    try:
        deadline = time.monotonic() + 10
        while not (sync / "ready").exists():
            if process.poll() is not None or time.monotonic() >= deadline:
                raise RuntimeError("writer did not reach paused operation")
            time.sleep(0.005)
        child = json.loads((sync / "ready").read_text())["operation"]
        os.kill(
            process.pid if target == "parent" else child,
            getattr(signal, f"SIG{signame}"),
        )
        (sync / "release").touch()
        stdout, stderr = process.communicate(timeout=10)
        print(
            json.dumps(
                {
                    "status": process.returncode,
                    "stdout": stdout.decode(),
                    "stderr": stderr.decode(),
                }
            )
        )
    finally:
        (sync / "release").touch()
        if process.poll() is None:
            process.kill()
        process.communicate(timeout=10)


if __name__ == "__main__":
    if sys.argv[1] == "operation":
        sys.exit(operation(sys.argv[2], sys.argv[3:]))
    control(sys.argv[2], sys.argv[3], sys.argv[4], sys.argv[5:])
