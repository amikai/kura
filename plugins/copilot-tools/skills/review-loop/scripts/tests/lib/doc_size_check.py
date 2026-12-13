#!/usr/bin/env python3
"""Map a markdown document's headings to their body sizes, and gate the doc set against a budget.

Two uses, one implementation:

  doc_size_check.py --report <file>...   print the section map, largest section first. No gating.
  doc_size_check.py <file>...            gate every named file against BUDGETS below. Exit 1 on
                                         any breach, with the specific number that broke.

## Why a size gate exists at all

A document grows one defensible addition at a time, and it has no reader who sees the total. A
budget is the reader that does.

The numbers in BUDGETS are measured sizes plus headroom, not targets derived from
first principles. `skill-creator`'s own guidance ("keep SKILL.md under 500 lines; if you're
approaching this limit, add an additional layer of hierarchy") is where the shape of the rule comes
from, but the specific ceilings here are this doc set's own measurements -- raising one is a
reviewable act, which is the point.

## What each budget catches, and what it deliberately does not

`total` catches the document growing without anyone noticing. `section` catches a single heading
accumulating a reference document inside the skill body. `line` catches the other direction, which
a line count cannot see at all: a single bullet holding a whole schema costs nothing in line count
and is a rot surface.

None of these is a quality measure. A document can sit inside every budget and still restate the
same fact in four places -- that is `doc_restatement_check.py`'s job, not this file's. Read a green
run as "nothing here grew past where a human last looked", never as "this document is well
structured".
"""

import pathlib
import re
import sys

sys.path.insert(0, str(pathlib.Path(__file__).resolve().parent))
from no_positional_line_refs import strip_fenced_code  # noqa: E402

HEADING = re.compile(r"^(#{1,6})\s+(.*)$")

# Path suffix -> (total lines, largest single section body, longest single line in characters).
# This map IS the gated list: doc-size-contract.bats's `docs()` derives from it rather than keeping
# a second copy, after a document with a budget and no row in that copy turned out to be gated by
# nothing at all. A file not named here is therefore not gated -- but it is not thereby unnoticed
# either: the covered doc set is enumerated from disk in that file's "every doc on disk is either
# gated or explicitly named as deliberately ungated", so a document with no budget has to appear in
# that test's short deliberately-ungated list, with a reason, or the suite goes red. That list is
# the only hand-maintained companion left. --report still maps a file either way.
#
# `total` and `section` carry modest headroom over the measured sizes, because
# ordinary edits add lines and a budget that fires on every commit gets raised reflexively until it
# means nothing. `line` carries NONE: it is set at each file's worst line as it stands, so the
# longest line in a document can only ever get shorter. Pinning them exactly is what stops the debt
# growing -- and "exactly" is asserted, not just asked for: doc-size-contract.bats's "each line
# budget is exactly its file's longest line" compares every `line` entry against the live
# measurement and fails on any gap, the same no-slack control doc_restatement_check.py's ceilings
# have. Without it the gate here is one-sided (`live > ceiling`), so shortening a long line and
# leaving its budget alone would open a gap the line could grow back into, silently.
#
# Wrapping paragraphs at the 100-column convention raises `total` and `section` and lowers `line`.
# That is the trade this measure makes, and it is the right one: an
# unwrapped paragraph is unreadable in a diff, because changing one clause rewrites the whole line
# and review sees a wall of red and green instead of the edit.
#
# SKILL.md's and writer-registry.md's remaining long lines are TABLE ROWS, not paragraphs. A
# markdown table row is one line by construction and cannot be wrapped, so wrapping cannot lower
# those two; moving the prose out of the cell can, which is separate work.
# They stay pinned so they cannot grow meanwhile.
BUDGETS = {
    "skills/review-loop/SKILL.md": (2600, 320, 2579),
    "skills/review-loop/references/closeout-matrix.md": (640, 140, 234),
    "skills/review-loop/references/writer-registry.md": (200, 100, 716),
    "skills/review-loop/references/writing-style.md": (60, 30, 107),
    "agents/review-analyst.md": (316, 120, 352),
    "agents/loop-summarizer.md": (290, 150, 278),
    "agents/review-challenger.md": (160, 80, 332),
}


PREAMBLE = "(preamble)"


def section_map(text):
    """[(start_line, level, title, body_lines)] in document order, 1-indexed start_line.

    `body_lines` counts every line from the heading up to the next heading of ANY level, the
    heading itself included, and everything before the FIRST heading is its own row at level 0 --
    so the sizes really do sum to the file's line count.

    That leading row is not tidiness. Without it the map returned nothing at all for a document
    with no headings, so a gated unsegmented file skipped the section dimension entirely and only
    `total` could ever fire; and a document could hold any amount of prose above its first heading
    with nothing measuring it. The docstring claimed the sum property while neither held -- on a
    53-line file with a 50-line preamble the sizes summed to 3.

    Headings are read off the fence-stripped text, reusing `no_positional_line_refs`'s scanner
    rather than a second one: a `#` inside a fenced bash block is a comment, and this file having
    its own opinion about that is how two scanners drift apart.
    """
    lines = strip_fenced_code(text).split("\n")
    heads = []
    for i, line in enumerate(lines, start=1):
        m = HEADING.match(line)
        if m:
            heads.append((i, len(m.group(1)), m.group(2).strip()))

    out = []
    first = heads[0][0] if heads else len(lines) + 1
    if first > 1:
        out.append((1, 0, PREAMBLE, first - 1))
    for k, (start, level, title) in enumerate(heads):
        end = heads[k + 1][0] if k + 1 < len(heads) else len(lines) + 1
        out.append((start, level, title, end - start))
    return out


def section_label(level, title):
    """How a section is named in a message. Level 0 is the synthetic preamble row, whose hash run
    would render as the empty string and leave `section  '(preamble)' has …` with a hole in it."""
    return title if level == 0 else f"{'#' * level} {title}"


def longest_line(text):
    """(character count, 1-indexed line number) of the longest line. (0, 0) for an empty file.

    Measured on the RAW text, not the fence-stripped copy: a 3000-character line inside a fenced
    block is still a line no reviewer reads, and blanking it would hide exactly the case worth
    catching.
    """
    best = (0, 0)
    for i, line in enumerate(text.split("\n"), start=1):
        if len(line) > best[0]:
            best = (len(line), i)
    return best


def budget_for(path):
    """The BUDGETS entry whose key is a suffix of `path`, or None. Longest key wins, so a more
    specific path is never shadowed by a shorter one that happens to also match."""
    posix = pathlib.PurePath(path).as_posix()
    hits = [k for k in BUDGETS if posix.endswith(k)]
    return BUDGETS[max(hits, key=len)] if hits else None


def check(path, text):
    """[problem strings] for one file. Empty means it fits, or is not gated."""
    budget = budget_for(path)
    if budget is None:
        return []
    max_total, max_section, max_line = budget
    problems = []

    total = len(text.split("\n"))
    if total > max_total:
        problems.append(
            f"{path}: {total} lines, budget {max_total}. Move a section into references/ and leave "
            f"a pointer, or make the case for a higher budget in the same change that raises it."
        )

    for start, level, title, size in section_map(text):
        if size > max_section:
            problems.append(
                f"{path}:{start}: section {section_label(level, title)} has {size} lines, budget "
                f"{max_section}. A section this size is a reference document; give it a file."
            )

    length, line_no = longest_line(text)
    if length > max_line:
        problems.append(
            f"{path}:{line_no}: single line of {length} characters, budget {max_line}. A line this "
            f"long is a paragraph that lost its paragraph breaks, or a fact restated inline that "
            f"belongs behind a pointer."
        )
    return problems


def report(path, text):
    print(f"== {path} -- {len(text.split(chr(10)))} lines")
    length, line_no = longest_line(text)
    print(f"   longest line: {length} chars at :{line_no}")
    rows = sorted(section_map(text), key=lambda r: -r[3])
    for start, level, title, size in rows:
        print(f"   {size:5d}  :{start:<5d} {section_label(level, title)[:80]}")
    print()


def main(argv):
    args = [a for a in argv[1:] if a != "--report"]
    reporting = "--report" in argv[1:]
    if not args:
        print(__doc__.strip())
        return 2

    problems = []
    for path in args:
        try:
            text = pathlib.Path(path).read_text()
        except OSError as exc:
            print(f"DOC_SIZE_ERROR=could not read {path}: {exc}")
            return 2
        if reporting:
            report(path, text)
        else:
            problems.extend(check(path, text))

    if problems:
        print("\n".join(problems))
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
