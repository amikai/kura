#!/usr/bin/env python3
"""Validate and publish intrinsic ancestry or ranges from raw commit parent headers."""

from __future__ import print_function

import collections
import errno
import os
import re
import signal
import stat
import subprocess
import sys
import tempfile
import time


Limits = collections.namedtuple("Limits", "commits edges object_bytes")
PRODUCTION_LIMITS = Limits(10000, 50000, 1024 * 1024)
OID_RE = re.compile(br"[0-9a-f]{40}")
BATCH_RE = re.compile(br"([0-9a-f]{40}) ([a-z]+) ([0-9]+)\n")
TREE_RE = re.compile(br"tree ([0-9a-f]{40})")
PARENT_RE = re.compile(br"parent ([0-9a-f]{40})")
GROUP_GRACE_SECONDS = 1.0
GROUP_POLL_SECONDS = 0.02


class RawAncestryError(Exception):
    pass


class HelperTermination(BaseException):
    def __init__(self, signum):
        BaseException.__init__(self)
        self.signum = signum


def _signal_handler(signum, _frame):
    raise HelperTermination(signum)


def _parent_key(line):
    if not line or line.startswith(b" "):
        return False
    token = re.split(br"[ \t]", line, maxsplit=1)[0].rstrip(b"\r")
    return token.lower() == b"parent"


def parse_commit(raw):
    separator = raw.find(b"\n\n")
    if separator < 0:
        raise RawAncestryError("commit has no header separator")
    header = raw[:separator]
    if b"\x00" in header:
        raise RawAncestryError("commit header contains NUL")
    lines = header.split(b"\n")
    if not lines or TREE_RE.fullmatch(lines[0]) is None:
        raise RawAncestryError("commit has invalid tree header")

    parents = []
    index = 1
    while index < len(lines):
        match = PARENT_RE.fullmatch(lines[index])
        if match is None:
            break
        parents.append(match.group(1).decode("ascii"))
        index += 1

    for line in lines[index:]:
        if _parent_key(line):
            raise RawAncestryError("commit has late or malformed parent header")
    return parents


class RawCommitGraph(object):
    def __init__(self, reader, limits):
        self.reader = reader
        self.limits = limits
        self.parents_by_oid = {}
        self.edge_count = 0

    def parents(self, oid):
        if oid in self.parents_by_oid:
            return self.parents_by_oid[oid]
        if len(self.parents_by_oid) >= self.limits.commits:
            raise RawAncestryError("commit limit exceeded")
        try:
            raw = self.reader(oid)
        except RawAncestryError:
            raise
        except Exception as exc:
            raise RawAncestryError("object read failed: {}".format(exc))
        if len(raw) > self.limits.object_bytes:
            raise RawAncestryError("object size limit exceeded")
        parents = parse_commit(raw)
        self.edge_count += len(parents)
        if self.edge_count > self.limits.edges:
            raise RawAncestryError("parent edge limit exceeded")
        self.parents_by_oid[oid] = parents
        return parents


def _walk_closure(graph, head):
    pending = collections.deque([head])
    scheduled = set([head])
    validated = set()
    while pending:
        oid = pending.popleft()
        if oid in validated:
            continue
        parents = graph.parents(oid)
        validated.add(oid)
        for parent in parents:
            if parent not in scheduled:
                scheduled.add(parent)
                pending.append(parent)
    return validated


def walk_ancestors(reader, head, limits):
    return _walk_closure(RawCommitGraph(reader, limits), head)


def walk_range(reader, base, head, limits):
    graph = RawCommitGraph(reader, limits)
    head_closure = _walk_closure(graph, head)
    base_closure = _walk_closure(graph, base)
    if base not in head_closure:
        raise RawAncestryError("base is not an intrinsic ancestor of head")
    return head_closure - base_closure


def _write_all(descriptor, payload):
    offset = 0
    while offset < len(payload):
        written = os.write(descriptor, payload[offset:])
        if written <= 0:
            raise RawAncestryError("file write failed")
        offset += written


def _open_owned_regular(path):
    nofollow = getattr(os, "O_NOFOLLOW", 0)
    nonblock = getattr(os, "O_NONBLOCK", 0)
    try:
        descriptor = os.open(path, os.O_WRONLY | nofollow | nonblock)
    except OSError:
        raise RawAncestryError("owner file open failed")
    try:
        info = os.fstat(descriptor)
        if not stat.S_ISREG(info.st_mode) or info.st_uid != os.getuid():
            raise RawAncestryError("invalid owner file")
        if stat.S_IMODE(info.st_mode) & 0o077:
            raise RawAncestryError("owner file is not owner-only")
        return descriptor
    except BaseException:
        os.close(descriptor)
        raise


def _replace_contents(path, payload):
    descriptor = _open_owned_regular(path)
    try:
        os.ftruncate(descriptor, 0)
        os.lseek(descriptor, 0, os.SEEK_SET)
        _write_all(descriptor, payload)
    finally:
        os.close(descriptor)


def _publish_ancestors(path, ancestors):
    descriptor = _open_owned_regular(path)
    os.close(descriptor)
    directory = os.path.dirname(os.path.abspath(path))
    prefix = ".{}.".format(os.path.basename(path))
    staging_descriptor, staging_path = tempfile.mkstemp(prefix=prefix, dir=directory)
    try:
        payload = "".join(oid + "\n" for oid in sorted(ancestors)).encode("ascii")
        _write_all(staging_descriptor, payload)
        os.fsync(staging_descriptor)
        os.close(staging_descriptor)
        staging_descriptor = None
        descriptor = _open_owned_regular(path)
        os.close(descriptor)
        os.replace(staging_path, path)
        staging_path = None
    finally:
        if staging_descriptor is not None:
            os.close(staging_descriptor)
        if staging_path is not None:
            try:
                os.unlink(staging_path)
            except OSError as exc:
                if exc.errno != errno.ENOENT:
                    raise


class CatFileSession(object):
    def __init__(self, repo_path, pid_file, limits):
        self.pid_file = pid_file
        self.limits = limits
        self.proc = None
        self.reaped = False
        git = os.environ.get("GIT_BIN", "git")
        try:
            self.proc = subprocess.Popen(
                [git, "--no-replace-objects", "-C", repo_path, "cat-file", "--batch"],
                stdin=subprocess.PIPE,
                stdout=subprocess.PIPE,
                stderr=subprocess.DEVNULL,
                start_new_session=True,
            )
            self._write_pid(self.proc.pid)
        except BaseException:
            self.abort()
            raise

    def _write_pid(self, pid):
        _replace_contents(self.pid_file, (str(pid) + "\n").encode("ascii"))

    def _clear_pid(self):
        _replace_contents(self.pid_file, b"")

    def _group_alive(self):
        if self.proc is None:
            return False
        try:
            os.killpg(self.proc.pid, 0)
            return True
        except OSError as exc:
            if exc.errno == errno.ESRCH:
                return False
            return True

    def _signal_group(self, signum):
        if not self._group_alive():
            return
        try:
            os.killpg(self.proc.pid, signum)
            return
        except OSError as exc:
            if exc.errno == errno.ESRCH:
                return
            if exc.errno != errno.EPERM:
                raise
        self._reap_if_exited()
        if not self._group_alive():
            return
        try:
            os.killpg(self.proc.pid, signum)
        except OSError as exc:
            if exc.errno in (errno.ESRCH, errno.EPERM):
                return
            raise

    def _reap_if_exited(self):
        if not self.reaped and self.proc.poll() is not None:
            self.proc.wait()
            self.reaped = True

    def _wait_for_extinction(self, timeout):
        deadline = time.monotonic() + timeout
        while True:
            self._reap_if_exited()
            if self.reaped and not self._group_alive():
                return True
            if time.monotonic() >= deadline:
                return False
            time.sleep(GROUP_POLL_SECONDS)

    def _terminate_group(self):
        self._reap_if_exited()
        if self.reaped and not self._group_alive():
            return True
        self._signal_group(signal.SIGTERM)
        if self._wait_for_extinction(GROUP_GRACE_SECONDS):
            return True
        self._signal_group(signal.SIGKILL)
        return self._wait_for_extinction(GROUP_GRACE_SECONDS)

    def _close_stdin(self):
        try:
            if self.proc is not None and self.proc.stdin is not None:
                self.proc.stdin.close()
        except (IOError, OSError):
            pass

    def read_object(self, oid):
        request = oid.encode("ascii") + b"\n"
        try:
            self.proc.stdin.write(request)
            self.proc.stdin.flush()
            header = self.proc.stdout.readline(256)
        except (IOError, OSError) as exc:
            raise RawAncestryError("batch I/O failed: {}".format(exc))
        if not header.endswith(b"\n") or len(header) >= 256:
            raise RawAncestryError("invalid batch response header")
        match = BATCH_RE.fullmatch(header)
        if match is None:
            raise RawAncestryError("malformed or missing batch object")
        if match.group(1).decode("ascii") != oid:
            raise RawAncestryError("batch response OID mismatch")
        if match.group(2) != b"commit":
            raise RawAncestryError("batch object is not a commit")
        size = int(match.group(3))
        if size > self.limits.object_bytes:
            raise RawAncestryError("object size limit exceeded")

        chunks = []
        remaining = size
        while remaining:
            chunk = self.proc.stdout.read(remaining)
            if not chunk:
                raise RawAncestryError("short batch object")
            chunks.append(chunk)
            remaining -= len(chunk)
        framing = self.proc.stdout.read(1)
        if framing != b"\n":
            raise RawAncestryError("invalid batch object framing")
        return b"".join(chunks)

    def finish_success(self):
        if self.proc is None:
            raise RawAncestryError("cat-file was not started")
        self._close_stdin()
        try:
            status_code = self.proc.wait(timeout=GROUP_GRACE_SECONDS)
        except subprocess.TimeoutExpired:
            raise RawAncestryError("cat-file did not exit")
        self.reaped = True
        if status_code != 0:
            raise RawAncestryError("cat-file exited nonzero")
        if self._group_alive():
            raise RawAncestryError("cat-file process group did not exit")
        remainder = self.proc.stdout.read()
        if remainder:
            raise RawAncestryError("extra batch framing")
        self._clear_pid()

    def abort(self):
        for signum in (signal.SIGHUP, signal.SIGINT, signal.SIGTERM):
            try:
                signal.signal(signum, signal.SIG_IGN)
            except (ValueError, OSError):
                pass
        if self.proc is None:
            return True
        self._close_stdin()
        try:
            extinct = self._terminate_group()
        except Exception:
            extinct = False
        if extinct:
            try:
                self._clear_pid()
            except Exception:
                pass
        return extinct


def _valid_oid(value):
    try:
        encoded = value.encode("ascii")
    except UnicodeEncodeError:
        return False
    return OID_RE.fullmatch(encoded) is not None


def main(argv):
    range_mode = len(argv) == 7 and argv[1] == "--range"
    ancestry_mode = len(argv) == 5
    if range_mode:
        repo_path, base, head, pid_file, output_file = argv[2:]
        valid_request = _valid_oid(base) and _valid_oid(head)
    elif ancestry_mode:
        repo_path, head, pid_file, output_file = argv[1:]
        base = None
        valid_request = _valid_oid(head)
    else:
        valid_request = False
    if not valid_request:
        print("raw ancestry error: usage", file=sys.stderr)
        return 2

    for signum in (signal.SIGHUP, signal.SIGINT, signal.SIGTERM):
        signal.signal(signum, _signal_handler)

    session = None
    succeeded = False
    status_code = 1
    try:
        limits = PRODUCTION_LIMITS
        session = CatFileSession(repo_path, pid_file, limits)
        if range_mode:
            ancestors = walk_range(session.read_object, base, head, limits)
        else:
            ancestors = walk_ancestors(session.read_object, head, limits)
        session.finish_success()
        _publish_ancestors(output_file, ancestors)
        succeeded = True
        status_code = 0
    except HelperTermination as exc:
        status_code = 128 + exc.signum
    except RawAncestryError as exc:
        print("raw ancestry error: {}".format(str(exc)[:240]), file=sys.stderr)
    except BaseException as exc:
        print("raw ancestry error: {}".format(type(exc).__name__), file=sys.stderr)
    finally:
        if session is not None and not succeeded:
            session.abort()
    return status_code


if __name__ == "__main__":
    sys.exit(main(sys.argv))
