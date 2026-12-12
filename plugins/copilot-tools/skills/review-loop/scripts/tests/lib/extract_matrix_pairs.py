#!/usr/bin/env python3
"""Extract closeout-matrix.md's legal `(source, verdict)` pairs, from either of the two places the
file states them, so the contract test can compare the two against each other.

Usage: extract_matrix_pairs.py <matrix.md> grid|column

The file says the same thing twice, in two shapes, and nothing but this comparison stops them from
drifting apart:

  `grid`   -- §2's tick grid. The header row supplies the verdicts in column order; each body row's
              first cell supplies the source; every cell holding U+2713 (✓) is one legal pair. A cell
              holding anything else (the file uses an em dash) is not.
  `column` -- §1.2's "Legal `source`s" column. Each row's first cell is a verdict, and every
              backtick-quoted token in its last cell is a legal source for it. Prose around those
              tokens is ignored, which is what lets the `ci-fix` row read "`ci` only" and still
              parse as the single-element set it describes.

Both modes print `<source><TAB><verdict>` lines, sorted, deduplicated -- so a caller can diff the
two outputs directly and see any disagreement as added/removed lines.

A cardinality check cannot do this job: counting ✓ marks passes unchanged when a tick MOVES between
cells, which is exactly the drift that would license a (source, verdict) combination §1.2 forbids.

Exit 0 with empty output if the requested section is not found; extraction is this script's job and
judging emptiness is the caller's.
"""
import re
import sys

TICK = "✓"
BACKTICKED = re.compile(r"`([A-Za-z0-9_-]+)`")


def section(lines, start_heading, end_prefix):
    """The lines strictly between a heading containing start_heading and the next line starting with
    end_prefix. Returns [] when the start heading is absent."""
    start = None
    for i, line in enumerate(lines):
        if start is None:
            if start_heading in line:
                start = i
            continue
        if line.startswith(end_prefix):
            return lines[start + 1:i]
    return [] if start is None else lines[start + 1:]


def cells(line):
    """A markdown table row's cells, without the leading/trailing pipe's empty edges."""
    if not line.startswith("|"):
        return None
    parts = [c.strip() for c in line.strip().strip("|").split("|")]
    return parts


def from_grid(lines):
    body = section(lines, "## 2. Legal", "## 3.")
    verdicts = None
    pairs = set()
    for line in body:
        row = cells(line)
        if row is None or not row:
            continue
        if set("".join(row)) <= set("-: "):
            continue  # the |---|---| separator row
        if verdicts is None:
            # The header row: an empty first cell, then one verdict per column.
            heads = [BACKTICKED.search(c) for c in row[1:]]
            if not all(heads):
                continue
            verdicts = [h.group(1) for h in heads]
            continue
        head = BACKTICKED.search(row[0])
        if not head:
            continue
        source = head.group(1)
        for verdict, cell in zip(verdicts, row[1:]):
            if TICK in cell:
                pairs.add((source, verdict))
    return pairs


def from_column(lines):
    body = section(lines, "### 1.2", "### 1.3")
    pairs = set()
    for line in body:
        row = cells(line)
        if row is None or len(row) < 2:
            continue
        head = BACKTICKED.search(row[0])
        if not head:
            continue
        verdict = head.group(1)
        if verdict == "verdict":
            continue  # the table's own header row repeats the dimension name
        for source in BACKTICKED.findall(row[-1]):
            pairs.add((source, verdict))
    return pairs


def main(argv):
    if len(argv) != 3 or argv[2] not in ("grid", "column"):
        print("usage: extract_matrix_pairs.py <matrix.md> grid|column", file=sys.stderr)
        return 2
    with open(argv[1], encoding="utf-8") as f:
        lines = f.read().splitlines()
    pairs = from_grid(lines) if argv[2] == "grid" else from_column(lines)
    for source, verdict in sorted(pairs):
        print(f"{source}\t{verdict}")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
