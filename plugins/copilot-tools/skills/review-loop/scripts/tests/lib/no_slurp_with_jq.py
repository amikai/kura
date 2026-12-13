#!/usr/bin/env python3
"""Detect `gh` invocations that combine --slurp with --jq/--template.

Real gh refuses that pair outright ("the --slurp option is not supported with --jq or --template"),
but every test in this suite stubs gh, and a stub answers whatever call shape it is handed -- it
never enforces gh's own argument rules. So the offending shape can pass the whole stubbed suite and
still fail on the first live call, which is exactly what init-round.sh did.

Usage: no_slurp_with_jq.py <dir-of-shell-scripts>
Exit 0 = clean; exit 1 = offending call sites listed on stdout, one message.
"""

import pathlib
import re
import sys

# --slurp, but not jq's own --slurpfile.
SLURP = re.compile(r"--slurp(?![-\w])")


def on_comment_line(text, at):
    """True when offset `at` sits on a line whose first non-whitespace character is `#`.

    A comment explaining this very rule necessarily names both flags, so scanning comments would
    make the detector flag its own documentation. The test is deliberately whole-line-only, NOT
    "any `#` earlier on the line": a `#` can appear inside a quoted argument
    (`-f body="see # here"`, a jq filter, a graphql body), and
    treating that as a comment opener would disarm the check for the rest of a real code line --
    a false negative, which for a detector is the fatal direction. Recognizing whole-line comments
    alone cannot hide anything, because a line that starts with `#` executes nothing.

    The cost is a possible false positive: a trailing comment that names `--jq` after a legitimate
    `--slurp` call on the same line would be read as part of the invocation. That direction is safe
    -- it fails loud and a human reads the line -- so it is accepted rather than papered over with
    quote tracking this check does not need.
    """
    line_start = text.rfind("\n", 0, at) + 1
    return text[line_start:at].lstrip()[:1] == "#"


def enclosing_invocation(text, at):
    """Return the source span of the command substitution containing offset `at`.

    Walks back to the opening `$(`, tracking depth so a nested `$( ... )` inside the same
    invocation does not stop the scan early, then forward to its matching `)`. Falls back to the
    logical line when the match is not inside a command substitution at all.
    """
    depth = 0
    start = None
    i = at
    while i > 0:
        if text[i] == ")":
            depth += 1
        elif text[i] == "(":
            if depth == 0:
                if text[i - 1] == "$":
                    start = i + 1
                break
            depth -= 1
        i -= 1

    if start is None:
        # Not inside a command substitution -- e.g. a bare `gh api ... --slurp` statement, or a call
        # sitting after a `case` block whose unbalanced pattern `)` defeats the walk above. Fall back
        # to the whole LOGICAL line, following backslash continuations in BOTH directions, so a
        # `--jq`/`--slurp` on either an earlier or a later physical line of the same continued
        # command is still seen.
        line_start = text.rfind("\n", 0, at) + 1
        while line_start > 0:
            prev_start = text.rfind("\n", 0, line_start - 1) + 1
            if text[prev_start : line_start - 1].rstrip().endswith("\\"):
                line_start = prev_start
            else:
                break
        end = text.find("\n", at)
        # `find` from end + 1 either moves forward or returns -1, so this always terminates.
        while end != -1 and text[line_start:end].rstrip().endswith("\\"):
            end = text.find("\n", end + 1)
        return text[line_start : end if end != -1 else len(text)]

    depth = 0
    j = start
    while j < len(text):
        if text[j] == "(":
            depth += 1
        elif text[j] == ")":
            if depth == 0:
                break
            depth -= 1
        j += 1
    return text[start:j]


def offenders(root):
    found = []
    for path in sorted(pathlib.Path(root).glob("*.sh")):
        text = path.read_text()
        for m in SLURP.finditer(text):
            if on_comment_line(text, m.start()):
                continue
            span = enclosing_invocation(text, m.start())
            if "--jq" in span or "--template" in span:
                found.append(f"{path.name}:{text.count(chr(10), 0, m.start()) + 1}")
    return found


def main():
    if len(sys.argv) != 2:
        print(__doc__.strip())
        return 2
    found = offenders(sys.argv[1])
    if found:
        print(
            "gh rejects --slurp together with --jq/--template; offending call sites: "
            + ", ".join(found)
        )
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
