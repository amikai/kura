#!/usr/bin/env python3
"""Append <suffix> to the first line of <src> that already mentions a fixer; write to <dst>.

The mutation that a line-keyed count could not see. role-boundary-contract.bats uses it as a
negative control: with the count keyed on matches, appending a second mention to a line that
already has one must move the number.
"""

import re
import sys

src, dst, suffix = sys.argv[1], sys.argv[2], sys.argv[3]
lines = open(src, encoding="utf-8").read().splitlines(keepends=True)
for i, line in enumerate(lines):
    if re.search(r"(?:review-)?fixer", line, re.IGNORECASE):
        lines[i] = line.rstrip("\n") + suffix + "\n"
        break
else:
    raise SystemExit("no existing mention to append to")
open(dst, "w", encoding="utf-8").write("".join(lines))
