#!/usr/bin/env python3
"""Reject a captured gh call whose stderr is merged into the captured value.

gh writes advisory `hint:` lines to stderr on a successful call when it detects an agent
environment. A capture such as `out=$("${GH}" api ... 2>&1)` folds those lines into the value the
script then parses, so a read that succeeded reports a malformed answer. The value of a gh read
comes from stdout alone; `capture_split` in lib.sh keeps stderr for the failure message.
"""

from __future__ import print_function

import os
import re
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))

from no_hostless_gh_api import (  # noqa: E402
    extract_dollar_substitution,
    iter_files,
    split_substitutions,
    strip_comments,
    strip_heredocs,
)

GH_COMMAND = re.compile(r'(?:^|[\s;&|({!])(?:"\$\{GH\}"|"\$GH"|\$\{GH\}|\$GH|gh)\s')
MERGED_STDERR = re.compile(r"(?:^|\s)2>&1(?:\s|$)")


def substitution_failures(text):
    # Every `$(` is read on its own rather than through one quote-tracking pass over the file: a
    # single construct that pass misreads (an apostrophe inside `$'...'`, a case pattern) would
    # otherwise hide every substitution after it.
    failures = []
    text = text.replace("\\\n", " ")
    start = text.find("$(")
    while start >= 0:
        body, _ = extract_dollar_substitution(text, start)
        outer, _ = split_substitutions(body)
        if GH_COMMAND.search(outer) and MERGED_STDERR.search(outer):
            failures.append(" ".join(outer.split())[:120])
        start = text.find("$(", start + 2)
    return failures


def main():
    failures = []
    for path in iter_files(sys.argv[1:]):
        if not path.endswith(".sh"):
            continue
        with open(path, encoding="utf-8") as handle:
            text = strip_comments(strip_heredocs(handle.read()))
        for snippet in substitution_failures(text):
            failures.append("{}: gh capture merges stderr: {}".format(path, snippet))
    if failures:
        print("\n".join(failures))
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
