#!/usr/bin/env python3
"""Print operating rule 5's live prose from a SKILL.md, one paragraph per line.

role-boundary-contract.bats pins one sentence of that rule verbatim. A fixture only means something
if the space it is searched in is the space a reader reads: searching the whole `## Operating rules`
block lets the sentence satisfy the check from another rule or from inside an HTML comment, and a
fence detector that looks only at column 0 misses fences inside rule 5, a list item indented three
spaces.

So this reuses a parser this directory owns and pins: `fixer_mentions`'s fence and indented-code
spans, whose rules `fence_rules_check.py` checks against CommonMark v0.31.2 section 4.5.

## What this check is for, and what it is not

It catches an ACCIDENTAL rewrite: the sentence deleted, reworded, or a defence dropped from its
list, which the mention-greps do not see.

It does not catch a DELIBERATE evasion: closing one markup bypass opens another. A maintainer who
wants the rule gone can delete it in one honest line, and what stops that is review.

So: green here means the document says this, in rule 5, in prose. It does not mean the document
means it -- rule 5 can keep the sentence and take it back in the next paragraph, and no fixture
reaches that.
"""

import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))

from fixer_mentions import _fence_spans, _indent_code_spans, strip_markup  # noqa: E402

RULE_START = "5. **"
RULE_END = "6. **"


def blank_block_code(text):
    """`text` with fenced and indented code blocks emptied, line structure preserved.

    Whole document, before any slicing, and that ordering is the point: spans computed on a slice
    cannot see a fence opened above rule 5 and closed below rule 6, which renders the whole rule as
    a code block while the extractor still reads the pinned sentence out of it.

    Only the two span kinds `fixer_mentions` actually emits. An HTML block is NOT one of them --
    `_fence_spans` uses its type-1/type-6 detection to suppress fence scanning and returns no span
    for it -- so `<pre>`, `<script>` and `<div>` content survives here. That is a known gap, not
    something to infer from this function's name.
    """
    fenced = list(_fence_spans(text))
    spans = sorted(fenced + _indent_code_spans(text, fenced))
    out, at = [], 0
    for start, end in spans:
        if start < at:
            continue
        out.append(text[at:start])
        out.append("\n" * text[start:end].count("\n"))
        at = end
    out.append(text[at:])
    return "".join(out)


def rule5_lines(text):
    """The lines of operating rule 5, from its own opener up to rule 6's.

    Fails loud when either boundary is missing. The line-anchored predecessor ran to EOF when rule 6
    merely lost its bold, silently widening the search space to the whole file -- wider than the
    whole-block version it replaced.
    """
    lines = text.split("\n")
    starts = [i for i, line in enumerate(lines) if line.startswith(RULE_START)]
    ends = [i for i, line in enumerate(lines) if line.startswith(RULE_END)]
    if len(starts) != 1 or len(ends) != 1 or ends[0] <= starts[0]:
        raise SystemExit(
            "rule5_prose: expected exactly one line starting %r and exactly one later line "
            "starting %r, found %d and %d. The operating-rules list changed shape; fix this "
            "boundary rather than letting the range run to the end of the file."
            % (RULE_START, RULE_END, len(starts), len(ends))
        )
    return lines[starts[0]:ends[0]]


def paragraphs(lines):
    """`lines` as visible paragraphs, HTML stripped, each paragraph joined onto one line.

    INLINE code spans survive: one is prose a reader sees, and the pinned sentence contains one, so
    dropping them with the blocks made the fixture unmatchable against a document that still said
    it. `strip_markup` keeps them and strips HTML around them.

    A `>`-marked line is something the rule reports rather than something it says. Its lazy
    continuation -- an unmarked line that CommonMark still folds into the quote -- is not excluded;
    see the module header.
    """
    out, para = [], []
    for line in strip_markup("\n".join(lines)).split("\n"):
        stripped = line.strip()
        if stripped.startswith(">"):
            stripped = ""
        if stripped:
            para.append(stripped)
        elif para:
            out.append(" ".join(para))
            para = []
    if para:
        out.append(" ".join(para))
    return out


def main(argv):
    if len(argv) != 2:
        raise SystemExit("usage: rule5_prose.py <skill.md>")
    text = blank_block_code(Path(argv[1]).read_text())
    for paragraph in paragraphs(rule5_lines(text)):
        print(paragraph)
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
