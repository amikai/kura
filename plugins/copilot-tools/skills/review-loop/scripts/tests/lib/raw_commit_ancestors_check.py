#!/usr/bin/env python3
"""Pure parser and traversal checks for raw-commit-ancestors.py."""

from __future__ import print_function

import errno
import importlib.util
import pathlib
import signal
import sys
from collections import Counter


HELPER = pathlib.Path(__file__).resolve().parents[2] / "raw-commit-ancestors.py"
SPEC = importlib.util.spec_from_file_location("raw_commit_ancestors", str(HELPER))
MODULE = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(MODULE)

TREE = b"a" * 40
P1 = "1" * 40
P2 = "2" * 40
P3 = "3" * 40
P4 = "4" * 40
P5 = "5" * 40
P6 = "6" * 40


def raw_commit(parents=(), extra=(), body=b"message\n"):
    lines = [b"tree " + TREE]
    lines.extend(b"parent " + parent.encode("ascii") for parent in parents)
    lines.extend(extra)
    return b"\n".join(lines) + b"\n\n" + body


def reject(raw):
    try:
        MODULE.parse_commit(raw)
    except MODULE.RawAncestryError:
        return
    raise AssertionError("malformed commit was accepted: {!r}".format(raw[:120]))


def parser_checks():
    assert MODULE.parse_commit(raw_commit()) == []
    assert MODULE.parse_commit(raw_commit((P1,))) == [P1]
    assert MODULE.parse_commit(raw_commit((P1, P2))) == [P1, P2]
    signed = raw_commit(
        (P1,),
        (
            b"author Test <test@example.com> 0 +0000",
            b"gpgsig -----BEGIN PGP SIGNATURE-----",
            b" continuation",
            b" -----END PGP SIGNATURE-----",
            b"committer Test <test@example.com> 0 +0000",
        ),
    )
    assert MODULE.parse_commit(signed) == [P1]

    malformed = [
        b"",
        b"tree " + TREE + b"\nmessage",
        b"Tree " + TREE + b"\n\n",
        b"tree " + TREE[:-1] + b"\n\n",
        raw_commit(extra=(b"parent",)),
        raw_commit(extra=(b"parent xyz",)),
        raw_commit(extra=(b"Parent " + P1.encode("ascii"),)),
        raw_commit(extra=(b"PARENT " + P1.encode("ascii"),)),
        raw_commit(extra=(b"parent\t" + P1.encode("ascii"),)),
        raw_commit(extra=(b"parent\r " + P1.encode("ascii"),)),
        raw_commit(extra=(b"parent " + P1.encode("ascii") + b"\r",)),
        raw_commit(extra=(b"author x", b"parent " + P1.encode("ascii"))),
        raw_commit(extra=(b"author x", b"Parent " + P1.encode("ascii"))),
        raw_commit(extra=(b"author x", b"parent bad")),
        raw_commit(extra=(b"author x\x00",)),
        raw_commit(extra=(b"author x", b"parent\x00 " + P1.encode("ascii"))),
    ]
    for raw in malformed:
        reject(raw)


def walker_checks():
    objects = {
        P1: raw_commit((P2, P3, P2)),
        P2: raw_commit((P4,)),
        P3: raw_commit((P4,)),
        P4: raw_commit(),
    }
    calls = Counter()

    def read(oid):
        calls[oid] += 1
        return objects[oid]

    got = MODULE.walk_ancestors(read, P1, MODULE.Limits(10, 20, 1024))
    assert got == set(objects)
    assert calls == Counter({P1: 1, P2: 1, P3: 1, P4: 1})

    def expect_walk_error(reader, head, limits):
        try:
            MODULE.walk_ancestors(reader, head, limits)
        except MODULE.RawAncestryError:
            return
        raise AssertionError("walk unexpectedly succeeded")

    expect_walk_error(read, P1, MODULE.Limits(3, 20, 1024))
    expect_walk_error(read, P1, MODULE.Limits(10, 2, 1024))
    expect_walk_error(lambda oid: raw_commit(body=b"x" * 100), P1, MODULE.Limits(10, 20, 64))
    expect_walk_error(lambda oid: (_ for _ in ()).throw(IOError("missing")), P1,
                      MODULE.Limits(10, 20, 1024))
    expect_walk_error(lambda oid: b"tree " + TREE + b"\nparent bad\n\n", P1,
                      MODULE.Limits(10, 20, 1024))


def range_checks():
    objects = {
        P1: raw_commit((P2, P3)),
        P2: raw_commit((P4,)),
        P3: raw_commit((P4,)),
        P4: raw_commit(),
        P5: raw_commit((P6,)),
        P6: raw_commit(),
    }
    calls = Counter()

    def read(oid):
        calls[oid] += 1
        return objects[oid]

    got = MODULE.walk_range(read, P2, P1, MODULE.Limits(10, 20, 1024))
    assert got == set([P1, P3])
    assert calls == Counter({P1: 1, P2: 1, P3: 1, P4: 1})

    calls.clear()
    try:
        MODULE.walk_range(read, P5, P1, MODULE.Limits(10, 20, 1024))
    except MODULE.RawAncestryError:
        pass
    else:
        raise AssertionError("non-ancestor range unexpectedly succeeded")
    assert calls == Counter({oid: 1 for oid in objects})

    for limits in (MODULE.Limits(5, 20, 1024), MODULE.Limits(10, 4, 1024)):
        calls.clear()
        try:
            MODULE.walk_range(read, P5, P1, limits)
        except MODULE.RawAncestryError:
            pass
        else:
            raise AssertionError("shared range budget unexpectedly reset between closures")


def signal_race_checks():
    session = object.__new__(MODULE.CatFileSession)
    session.proc = type("Proc", (), {"pid": 12345})()
    session._group_alive = lambda: True
    session._reap_if_exited = lambda: None
    calls = []
    original_killpg = MODULE.os.killpg

    def raced_killpg(pid, signum):
        calls.append((pid, signum))
        error = errno.EPERM if len(calls) == 1 else errno.ESRCH
        raise OSError(error, "simulated process-group exit race")

    MODULE.os.killpg = raced_killpg
    try:
        session._signal_group(signal.SIGTERM)
    finally:
        MODULE.os.killpg = original_killpg
    assert calls == [(12345, signal.SIGTERM), (12345, signal.SIGTERM)]


def production_limit_checks():
    assert MODULE.PRODUCTION_LIMITS == MODULE.Limits(10000, 50000, 1024 * 1024)
    names = MODULE.CatFileSession.__init__.__code__.co_varnames[:4]
    assert names == ("self", "repo_path", "pid_file", "limits"), names


def main():
    parser_checks()
    walker_checks()
    range_checks()
    signal_race_checks()
    production_limit_checks()
    print("raw ancestry-header checks: ok")


if __name__ == "__main__":
    main()
