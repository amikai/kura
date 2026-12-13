#!/usr/bin/env python3
"""Detect positional cross-references to a numeric line, or a line DISTANCE, in prose.

The doc set cross-references stable anchors, never line positions. A hand-run
`rg -n 'line [0-9]{2,4}'` misses the prose form, because that pattern only looks for digits after
the literal word "line". This detector covers both shapes:

  - numeric: `line 123`, `lines 123-456`, and `file.md:123` used as a prose cross-reference.
  - distance prose: a COUNT plus a DIRECTION -- `two lines up`, `3 lines below`, `a few lines
    down`, `several lines above`. Digit and word-number counts both count.

It deliberately does NOT flag a bare directional reference with no distance attached -- "see rule 2
and the bullet below", "per the paragraph above", "the issue_reuse_url branch just below", "the
who-writes-what table's rows below" -- naming a durable anchor and saying which way to look is
fine; naming a DISTANCE is not, because distance rots on every edit above it. Nor does it flag
semantic id-ordering prose like "it sits just below the oldest unprocessed review" -- there is no
"lines" token there at all, which is exactly the signal this detector keys on.

Usage: no_positional_line_refs.py <dir-of-markdown-files>
Exit 0 = clean; exit 1 = offending sites listed on stdout, one message.
"""

import pathlib
import re
import sys

import markdown_blocks as blocks


NUMERIC_LINE = re.compile(r"\blines?\s+\d+(?:\s*-\s*\d+)?\b", re.IGNORECASE)
FILE_COLON_LINE = re.compile(r"\b[\w./-]+\.md:\d+\b")
COUNT = (
    r"(?:\d+|one|two|three|four|five|six|seven|eight|nine|ten|a\s+few|"
    r"a\s+couple(?:\s+of)?|several)"
)
DIRECTION = r"(?:further\s+up|further\s+down|up|down|above|below|earlier|back)"
DISTANCE = re.compile(rf"\b{COUNT}\s+lines?\s+{DIRECTION}\b", re.IGNORECASE)
def strip_fenced_code(text):
    """Blank fenced code using the shared bounded Markdown block scanner."""
    return "\n".join("" if line.kind == "fence" else line.text for line in blocks.scan(text))


def offenders(root):
    found = []
    for path in sorted(pathlib.Path(root).glob("**/*.md")):
        raw = path.read_text()
        text = strip_fenced_code(raw)
        for pattern, label in (
            (NUMERIC_LINE, "numeric line ref"),
            (FILE_COLON_LINE, "file.md:line ref"),
            (DISTANCE, "line-distance ref"),
        ):
            for match in pattern.finditer(text):
                line_no = text.count("\n", 0, match.start()) + 1
                found.append(f'{path.name}:{line_no} ({label}: "{match.group(0)}")')
    return found


def main():
    if len(sys.argv) != 2:
        print(__doc__.strip())
        return 2
    found = offenders(sys.argv[1])
    if found:
        print(
            "positional line cross-reference found (name a durable anchor instead): "
            + "; ".join(found)
        )
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
