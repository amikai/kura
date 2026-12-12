#!/usr/bin/env python3
"""Pin the strings SKILL.md quotes out of `record-challenger.sh` to the script itself.

    quoted_message_check.py <SKILL.md> <record-challenger.sh>

Exit 0 when every check holds, 1 with the specific mismatch otherwise.

## The drift this check prevents

SKILL.md quotes the script's failure message verbatim. When the script changes and the quote does
not, a reader grepping the quoted text gets zero hits.

Quoting is what makes that paragraph useful: it contrasts the misleading root cause a reader will
literally see on their console against the real one, so reproducing the console text is the point.
The risk is that the copy is **unpinned** -- a string duplicated into prose with nothing tying it to
its source.

## The checks, and why the second is not symmetric with the first

1. **The quoted failure message.** Whatever SKILL.md quotes right after `` `record-challenger.sh`'s ``
   must be a substring of the script's neither-match `fail` string, compared whitespace-normalised.
   Substring, not equality, and in that direction: the script's message ends in `${unmatched}`,
   which no document can reproduce, so the document quotes a prefix. Any drift in the script still
   breaks containment, and the document stays free to quote as much as its argument needs.

2. **The enforcement count.** SKILL.md's "N things it enforces" count word must equal the number of
   items the script's own "What this enforces" header block lists.

The script's OTHER failure message -- the both-match error -- is deliberately not pinned as a quote.
That sentence answers *why* the state is an error, which the script's message does not say, so
quoting it would add a second rot surface for no reader benefit. The asymmetry is a decision, not
an oversight: quote the message the argument depends on, describe the one it does not.

## Whitespace normalisation is not a convenience

SKILL.md is prose that gets re-wrapped. Once an edit wraps the quote across lines, a literal
`grep -F` for it exits 1 whether or not the quote is stale -- it would pass for the wrong reason
and keep passing through the defect it is meant to catch. Comparing whitespace-normalised text
keeps the check true across any wrap.
"""

import pathlib
import re
import sys

NUMBER_WORDS = {
    "one": 1, "two": 2, "three": 3, "four": 4, "five": 5,
    "six": 6, "seven": 7, "eight": 8, "nine": 9, "ten": 10,
}

# The script's neither-match branch: a `fail` whose message names the missing ledger row.
NEITHER_MATCH = re.compile(r'fail\s+"(?P<msg>no ledger row[^"]*)"')

# The script's own header block enumerating what it enforces, and the `*` items under it.
ENFORCES_HEADER = re.compile(r"^#\s*What this enforces\b")
ENFORCES_ITEM = re.compile(r"^#   \* ")
# A comment line whose text starts at column 3 begins a NEW paragraph and therefore ends the list.
# Items are indented (`#   * `) and their continuations more so (`#     `), so neither matches.
# Without this the count would run to the end of the whole comment block and take in the unrelated
# `*` list under the legacy `challenger` conversion heading, over-counting the guarantees -- and an
# over-count reads as doc drift that gets "fixed" by editing a correct number.
ENFORCES_END = re.compile(r"^# \S")

# What SKILL.md quotes out of the script, located by the script's own name so the check finds it
# wherever the paragraph moves.
DOC_QUOTE = re.compile(r"`record-challenger\.sh`'s \"(?P<quote>[^\"]+)\"")

# SKILL.md's count word for the same list.
DOC_COUNT = re.compile(r"\b(?P<word>[A-Za-z]+)\s+things it enforces\b", re.IGNORECASE)


def flow(text):
    """Collapse every whitespace run to one space. See the docstring: a quote that a re-wrap
    splits across lines makes a literal comparison false-green."""
    return re.sub(r"\s+", " ", text)


def script_fail_message(script_text):
    match = NEITHER_MATCH.search(script_text)
    if match is None:
        return None
    return flow(match.group("msg"))


def script_enforces_count(script_text):
    """How many `*` items the script's own "What this enforces" header block lists.

    The list ends at the first comment line whose text starts at column 3, which is a new
    paragraph, or at the first non-comment line. It does NOT run to the end of the comment block:
    the script's header carries another `*` list further down, under the legacy `challenger`
    conversion heading, and counting through to it would over-count the guarantees.

    Returns None if the header is gone -- a hard error at the call site, never "nothing to check".
    """
    lines = script_text.split("\n")
    start = next((i for i, l in enumerate(lines) if ENFORCES_HEADER.match(l)), None)
    if start is None:
        return None
    count = 0
    for line in lines[start + 1:]:
        if not line.startswith("#"):
            break
        if ENFORCES_ITEM.match(line):
            count += 1
        elif ENFORCES_END.match(line):
            break
    return count


def check(doc_text, script_text, doc_name, script_name):
    problems = []
    flowed_doc = flow(doc_text)

    message = script_fail_message(script_text)
    quoted = DOC_QUOTE.search(flowed_doc)
    if message is None:
        problems.append(
            f"{script_name}: no `fail \"no ledger row…\"` branch found. Either the neither-match "
            f"error was renamed -- in which case {doc_name}'s quote of it is now stale and this "
            f"check cannot tell you so -- or this checker's pattern needs updating. Do not delete "
            f"the check to make this go away."
        )
    elif quoted is None:
        problems.append(
            f"{doc_name} no longer quotes {script_name}'s failure message at all. The quote is what "
            f"lets a reader who greps their console output land on the paragraph explaining it; "
            f"describing the error instead is the change that made this rot invisible twice."
        )
    elif quoted.group("quote") not in message:
        # The doc quotes a PREFIX of the message, not the whole thing -- the script's text ends in
        # `${unmatched}`, which no document can reproduce. So the direction of the test is
        # substring-of-script, not equality: the document may quote as much or as little as its
        # argument needs, and any drift in the script still breaks containment.
        problems.append(
            f"{doc_name} quotes a string {script_name} does not contain.\n"
            f"  document quotes: {quoted.group('quote')!r}\n"
            f"  script says:     {message!r}\n"
            f"  Update the quote to a substring of the script's current message. Editing the "
            f"script's message instead is fine -- this check will then hold the quote to the new "
            f"text, which is the whole point."
        )

    script_count = script_enforces_count(script_text)
    doc_match = DOC_COUNT.search(flowed_doc)
    if script_count is None:
        problems.append(
            f"{script_name}: the \"What this enforces\" header block is gone, so the count in "
            f"{doc_name} has nothing to be checked against."
        )
    elif doc_match is None:
        problems.append(
            f"{doc_name}: no \"N things it enforces\" count found, so nothing states how many "
            f"guarantees {script_name} makes. The script lists {script_count}."
        )
    else:
        word = doc_match.group("word").lower()
        doc_count = NUMBER_WORDS.get(word)
        if doc_count is None:
            problems.append(
                f"{doc_name}: \"{doc_match.group(0)}\" -- {word!r} is not a number word this check "
                f"recognises. Spell it as a word ({', '.join(sorted(NUMBER_WORDS))}), so the count "
                f"stays comparable."
            )
        elif doc_count != script_count:
            problems.append(
                f"{doc_name} says \"{word} things it enforces\" but {script_name}'s own header "
                f"lists {script_count}. Round 9 of PR #75 found exactly this, three against four, "
                f"with the both-match error undocumented. Read the script's list and write the "
                f"missing one up, rather than editing the number."
            )
    return problems


def main(argv):
    if len(argv) != 3:
        print(__doc__.strip())
        return 2
    doc, script = pathlib.Path(argv[1]), pathlib.Path(argv[2])
    try:
        problems = check(doc.read_text(), script.read_text(), doc.name, script.name)
    except OSError as exc:
        print(f"QUOTED_MESSAGE_ERROR=could not read an input: {exc}")
        return 2
    if problems:
        print("\n".join(problems))
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
