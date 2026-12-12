#!/usr/bin/env python3
"""Ratchet on how much of a declared single-source fact the rest of the doc set copies out.

    doc_restatement_check.py --measure <ceilings-file>   print the live count per file
    doc_restatement_check.py <ceilings-file>             gate: exit 1 if any count EXCEEDS its
                                                         ceiling, if a ceiling has no file, or
                                                         if a covered file has no ceiling

## The fact this covers, and why only one

`SKILL.md` declares `references/state.schema.json` "the single source of truth for every field's
shape and semantics". Measured against that claim, every document in the set copies chunks of it
back out. `writer-registry.md` shares the most by a wide margin, then `review-clerk.md`, then
`SKILL.md`; the live figures are in `fixtures/schema_restatement.ceilings`, which a test holds equal
to the measurement, so they are not restated here where nothing would catch them drifting. A
technical phrase longer than the window matching word for word is not coincidence, it is paste.

This is deliberately NOT the mechanism used for the proceeds derivation. That rule is one
paragraph, and `role-boundary-contract.bats` pins it by naming the exact vocabulary a restatement
would have to use (`RESTATEMENT`, `push_condition_sites`) -- a precise test that says which words
are forbidden where. That does not scale to a fact spread over every field description in the
schema, and an n-gram overlap does not have the precision to replace it. Two facts, two
mechanisms, on purpose; folding the derivation in here would trade a sharp check for a blunt one.

## Why a ratchet and not a ceiling of zero

Some overlap is structural. `writer-registry.md` is the schema's companion table -- it exists to
say, per field, which script writes it, and it cannot do that without naming what the field is.
Setting zero would either be ignored or would push writers into paraphrase, which is the same rot
with worse prose. So the ceilings are measured counts. They may fall freely. Raising one is an
explicit act that has to say what was copied and why.

## The predicate

The longest word runs shared between a document and the schema's `description` strings, counted as
DISTINCT runs of exactly `WINDOW` words, lowercased, with identifier punctuation kept inside a
token — `round.sh` and `field's` are one word each, while `-` splits, so `push-round.sh` is the
two words `push` and `round.sh`. Only a trailing `.` or `'` is stripped.
See `runs()` for why dropping punctuation outright measured worse. Code fences are not stripped: a
field description pasted into an example is the same paste.

`WINDOW` is 10. At 6 the count is dominated by ordinary technical phrasing ("the orchestrator
writes it at"); at 12 it misses restatements that were lightly reworded. 10 was chosen by running
each candidate and reading the matches, not from a principle -- `--measure` prints them so the next
person can redo that judgement rather than inherit it.
"""

import json
import pathlib
import re
import sys

WINDOW = 10
# Repository-relative, like every path in the ceilings file -- both are resolved against the
# marketplace root that `repo_root` finds, so the two spellings have to agree.
SCHEMA = "plugins/copilot-tools/skills/review-loop/references/state.schema.json"


def descriptions(schema_path):
    """Every `description` string anywhere in the JSON Schema, at any nesting depth."""
    out = []

    def walk(node):
        if isinstance(node, dict):
            if isinstance(node.get("description"), str):
                out.append(node["description"])
            for value in node.values():
                walk(value)
        elif isinstance(node, list):
            for value in node:
                walk(value)

    walk(json.loads(pathlib.Path(schema_path).read_text()))
    if not out:
        sys.exit(
            f"RESTATEMENT_ERROR=no description strings found in {schema_path} -- with an empty "
            "source every document scores zero and this check reports success while measuring "
            "nothing"
        )
    return out


# The tokenizer, as a module constant so a test can assert against the real thing rather than
# keeping a second copy of the pattern in step with this one.
WORD = re.compile(r"[A-Za-z_][A-Za-z0-9_.']*")


def runs(text, window):
    """Distinct `window`-word runs, lowercased, with identifier punctuation kept INSIDE a token.

    `.`, `_` and `'` stay within a word, so `round.sh` and `field's` are one token each; only a
    TRAILING `.` or `'` is stripped, which is what a sentence-final period is. `-` splits, so
    `push-round.sh` is the two tokens `push` and `round.sh`.

    Dropping punctuation outright measures worse. Splitting `.sh` into two words makes a shared
    list of script filenames score as schema restatement -- it gives a covered document several
    shared runs, every one a rotation of the same filename list -- and it moves more of the
    recorded ceilings, not fewer. Precision loss, not gain.

    Stripping the trailing pair fixes a real defect: without it a sentence-final period glues a word
    to its position in a sentence, so the same clause quoted mid-paragraph and at a full stop gives
    different tokens. It recovers genuine paste and moves fewer ceilings than the wider rule above.
    """
    tokens = WORD.findall(text.lower())
    words = [w for w in (t.rstrip(".'") for t in tokens) if w]
    return {tuple(words[i:i + window]) for i in range(len(words) - window + 1)}


ROOT_MARKER = ".claude-plugin/marketplace.json"


def repo_root(start):
    """The marketplace root at or above `start`, so ceiling paths can be written repository-
    relative. The covered set contains files that share a basename, and a basename-keyed fixture
    collapsed them.

    Walks up to a directory containing the marketplace manifest rather than counting `parents[N]`
    from the fixture. A count that is off by one can land on a directory that DOES contain a
    `references/state.schema.json` -- a sibling checkout, a worktree -- and measure the wrong doc
    set while reporting green.
    """
    for candidate in [start, *start.parents]:
        if (candidate / ROOT_MARKER).is_file():
            return candidate
    sys.exit(
        f"RESTATEMENT_ERROR=no {ROOT_MARKER} at or above {start} -- cannot resolve the "
        "repository-relative paths in the ceilings file"
    )


def load_ceilings(path):
    """{relative path: int}.

    `#` comments and blank lines ignored, same shape as the fixer golden.
    """
    out = {}
    for line in pathlib.Path(path).read_text().split("\n"):
        line = line.strip()
        if not line or line.startswith("#"):
            continue
        name, _, count = line.rpartition("\t")
        out[name.strip()] = int(count)
    if not out:
        # Same treatment as an empty schema, for the same reason. With nothing to measure, the gate
        # and `--measure` both printed nothing and exited 0, and the bats "no slack" control passed
        # vacuously -- its loop body only runs on lines carrying a ceiling, and there were none. A
        # truncated or accidentally-emptied fixture is how that happens in practice, and it reports
        # as a clean ratchet.
        sys.exit(
            f"RESTATEMENT_ERROR=no ceilings found in {path} -- with no files to measure this check "
            "reports success having measured nothing"
        )
    return out


# The doc set this ratchet is supposed to cover, DERIVED FROM DISK rather than read off the
# ceilings file. Iterating the ceilings rows alone catches a ceiling naming a file that is gone and
# misses the reverse -- a document that exists, pastes the schema, and has no row, so the gate
# would exit 0 printing nothing for want of a line in the fixture.
#
# Same globs as `role-boundary-contract.bats`'s `fixer_doc_set`, and for the same stated reasons:
# a slash command is a loaded entry point rather than commentary, a README is what a maintainer
# reads before editing the rest, and a `*.CLAUDE.md` sidecar is auxiliary context for one agent
# rather than a document of its own. The two checks ask different questions over the same
# population, which is why their sets coincide. `doc_size_check.py`'s `BUDGETS` set is NOT this
# one -- it is a deliberate subset, and its own coverage assertion carries an explicit
# deliberately-ungated list instead.
DOC_SET_GLOBS = (
    "plugins/copilot-tools/skills/review-loop/SKILL.md",
    "plugins/copilot-tools/skills/review-loop/references/*.md",
    "plugins/copilot-tools/agents/*.md",
    "plugins/copilot-tools/commands/*.md",
    "plugins/copilot-tools/README.md",
    "README.md",
)


def doc_set(root):
    """Every document this ratchet expects a ceilings row for, as root-relative posix paths."""
    out = set()
    for pattern in DOC_SET_GLOBS:
        for path in sorted(root.glob(pattern)):
            if path.name.endswith(".CLAUDE.md") or not path.is_file():
                continue
            out.add(path.relative_to(root).as_posix())
    return out


def measure(root, ceilings):
    """{path: (live count, ceiling, [sample matches])}."""
    source = set()
    for description in descriptions(root / SCHEMA):
        source |= runs(description, WINDOW)
    # The third empty-input door, and the one the descriptions() guard above does not reach: the
    # schema can have descriptions and still yield no runs, if every one of them is shorter than
    # the window. Every document then scores zero against an empty source and the gate reports
    # success having measured nothing -- the same worst-possible-green the other two empty cases
    # are refused for.
    if not source:
        sys.exit(
            f"RESTATEMENT_ERROR=no {WINDOW}-word runs in any description of {SCHEMA} -- every "
            "description is shorter than the window, so every document scores zero and this "
            "check reports success while measuring nothing"
        )

    result = {}
    for rel, ceiling in ceilings.items():
        path = root / rel
        if not path.is_file():
            result[rel] = (None, ceiling, [])
            continue
        hits = runs(path.read_text(), WINDOW) & source
        samples = [" ".join(h) for h in sorted(hits)[:3]]
        result[rel] = (len(hits), ceiling, samples)
    return result


def main(argv):
    args = [a for a in argv[1:] if a != "--measure"]
    measuring = "--measure" in argv[1:]
    if len(args) != 1:
        print(__doc__.strip())
        return 2

    ceilings_path = pathlib.Path(args[0]).resolve()
    root = repo_root(ceilings_path)
    ceilings = load_ceilings(ceilings_path)
    result = measure(root, ceilings)

    problems = []
    for rel in sorted(doc_set(root) - set(ceilings)):
        problems.append(
            f"{rel}: on disk in the covered doc set but named in no ceilings row. An unlisted file "
            f"is never opened, so it can paste the whole schema and the ratchet still reports "
            f"green; add a row measured with --measure. If it genuinely belongs outside this "
            f"ratchet, narrow DOC_SET_GLOBS and say why in the same change."
        )

    for rel in sorted(result):
        live, ceiling, samples = result[rel]
        if live is None:
            problems.append(
                f"{rel}: named in the ceilings file but not on disk. A ceiling for a file that "
                f"does not exist measures nothing and reports green; remove the row, or fix the "
                f"path if the file moved."
            )
            continue
        if measuring:
            print(f"{live:5d}  (ceiling {ceiling:5d})  {rel}")
            for s in samples:
                print(f"           {s!r}")
        elif live > ceiling:
            problems.append(
                f"{rel}: {live} distinct {WINDOW}-word runs shared with {SCHEMA}, ceiling "
                f"{ceiling}. Something was copied out of the schema rather than pointed at. "
                f"Example: {samples[0]!r}. Lower it by replacing the copy with a pointer, or raise "
                f"the ceiling in the same change and say what was copied and why."
            )

    if problems:
        print("\n".join(problems))
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
