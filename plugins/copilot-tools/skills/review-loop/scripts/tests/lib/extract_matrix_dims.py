#!/usr/bin/env python3
"""Extract a closeout-matrix.md table's first column, for the contract test.

Usage: extract_matrix_dims.py <matrix.md> <start-heading> <end-heading> <exclude-value>

Reads lines strictly between the line matching <start-heading> and the line matching
<end-heading> (both matched as exact-text substring, not regex, so a heading containing markdown
special characters needs no escaping by the caller), and for every line of the form
`| `<value>` | ... |` (a markdown table row whose first cell is a single backtick-quoted token)
prints <value> once. <exclude-value> is dropped if seen (it is the table's own header row, whose
first cell literally repeats the dimension name being extracted -- e.g. the `source` table's
header row is itself `| `source` | ... |`).

One value per line on stdout, in file order, duplicates collapsed keeping the first occurrence.
Exit 0 always; an empty result (start/end heading not found, or no matching rows) is a legitimate
"nothing here", left for the caller to judge -- this script's job is extraction, not validation.
"""
import re
import sys


def main(argv):
    if len(argv) != 5:
        print("usage: extract_matrix_dims.py <matrix.md> <start-heading> <end-heading> "
              "<exclude-value>", file=sys.stderr)
        return 2

    path, start_heading, end_heading, exclude_value = argv[1:]
    with open(path, encoding="utf-8") as f:
        lines = f.read().splitlines()

    start_idx = None
    end_idx = len(lines)
    for i, line in enumerate(lines):
        if start_idx is None and start_heading in line:
            start_idx = i
            continue
        if start_idx is not None and end_heading in line:
            end_idx = i
            break

    if start_idx is None:
        # No matching start heading at all -- nothing to extract, not an error the caller couldn't
        # already see from an empty result.
        return 0

    row_re = re.compile(r"^\|\s*`([A-Za-z0-9_-]+)`\s*\|")
    seen = []
    for line in lines[start_idx + 1:end_idx]:
        m = row_re.match(line)
        if not m:
            continue
        value = m.group(1)
        if value == exclude_value:
            continue
        if value not in seen:
            seen.append(value)

    for value in seen:
        print(value)
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
