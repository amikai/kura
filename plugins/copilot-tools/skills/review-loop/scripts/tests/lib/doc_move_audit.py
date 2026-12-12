#!/usr/bin/env python3
"""Prove a documentation move lost nothing, by comparing line multisets against a git ref.

    doc_move_audit.py <git-ref> --from <path> --to <path>... [--deleted <file>]

Reads `<path>` as it stood at `<git-ref>`, reads the current `<path>` plus every `--to` file, and
compares what prose is present on each side. Exit 0 when every line that left the source turns up
in a destination. Exit 1 with the specific lines otherwise.

## Why this exists rather than a careful reading

Moving an 825-line section by hand is a mechanical operation whose failure mode is silent: a
paragraph dropped between two cut-and-pastes reads exactly like a paragraph that was never there.
"I read it through and nothing is missing" is the claim this repository has the worst record on --
the doc set accumulated a dozen commits correcting statements a careful reading had already
approved. A multiset comparison cannot be persuaded.

## What counts as "the same line"

Trailing whitespace is stripped and blank lines are dropped, since neither carries prose.

A heading **starting at column 0** has its leading `#` run normalised to a single `#`, so `###
Two checks…` and `## Two checks…` compare equal: promoting a section to a file of its own re-levels
its heading, that is the ordinary shape of this move, and flagging it would train the reader to
ignore the output. A heading whose title changes is still reported.

The run is collapsed rather than removed, and that distinction is the whole of it. Removing it put
headings and prose in one namespace, so a heading demoted to bare prose -- `## X` becoming `X` --
compared equal to itself and the audit reported zero lost, from the one tool here whose failure
mode is a false pass. Level is ignored; heading-ness is not.

The column-0 qualifier is load-bearing, not pedantry. Matching a stripped line made `    # text`
and `# text` compare equal, so a line could gain or lose its indentation and the audit would still
report zero lost -- from a tool whose only job is to not report a false pass.

Nothing else is normalised. In particular indentation is significant: a bullet that loses its
nesting has changed what it says about its parent, and this tool will say so.

**One gap, stated rather than fixed:** this tool does not strip fenced code blocks, so a column-0
`# comment` inside a ```` ```bash ```` fence is read as a heading and compared by title. Neither
document audited so far contains one. Stripping fences here would mean the audit stopped seeing
code-block changes at all, which is worse; the alternative is a fence-aware scanner that keeps the
lines, and that is not written.

## The --deleted allowlist

A de-bloat deletes as well as moves. `--deleted <file>` names a file whose lines are the ones
deliberately removed -- paste them in verbatim, one per line, same normalisation as above. A line
in that file that the audit did NOT find missing is itself an error: it means the allowlist is
describing a deletion that did not happen, so it is stale and would silence a future real one.
"""

import pathlib
import re
import subprocess
import sys
from collections import Counter

HEADING = re.compile(r"^#{1,6}\s+(.*)$")


def normalise(text):
    """Counter of comparable lines. See the module docstring for what is and is not normalised."""
    out = Counter()
    for raw in text.split("\n"):
        line = raw.rstrip()
        if not line.strip():
            continue
        # Matched against the RAW line, not a stripped copy. Stripping first made `    # text` and
        # `# text` normalise to the same key, so a line that gained or lost indentation while
        # starting with `#` compared equal -- a false zero-lost in a tool whose whole job is to not
        # report one, and a direct contradiction of this module's own "indentation is significant".
        # Column 0 only, matching `doc_size_check.py`'s scanner rather than becoming a third opinion
        # about what a heading is.
        #
        # The `#` run collapses to a SINGLE `#` rather than being stripped away. Stripping it put
        # headings and prose in one namespace, so deleting a heading's hashes and leaving the text
        # -- `## X` becoming a bare `X` -- produced the same key on both sides and the audit
        # reported zero lost, missing a structural change outright. Collapsing keeps the level
        # ignored (`### X` still equals `## X`, the re-levelling case this rule exists for) while
        # keeping heading-ness significant, and the key still prints readably in LOST/ADDED.
        m = HEADING.match(line)
        out[f"# {m.group(1).strip()}" if m else line] += 1
    return out


def read_at_ref(ref, path):
    """`path`'s content at `ref`. Exits non-zero rather than returning empty: a failed `git show`
    that read as "the file was empty then" would make every line look newly added and the audit
    would pass by knowing nothing.

    The `:./` spelling is what makes `path` mean the same thing here as it does in the `--to`
    arguments -- git resolves a bare `<ref>:<path>` from the repository root, so invoking this
    from inside `skills/review-loop/` with `--from SKILL.md` would otherwise fail while the
    identically-spelled `--to SKILL.md` read the file that is right there.
    """
    spec = f"{ref}:{path}" if path.startswith(("./", "../", "/")) else f"{ref}:./{path}"
    proc = subprocess.run(["git", "show", spec], capture_output=True, text=True)
    if proc.returncode != 0:
        sys.exit(f"DOC_MOVE_ERROR=git show {spec} failed: {proc.stderr.strip()}")
    return proc.stdout


def read_now(path):
    try:
        return pathlib.Path(path).read_text()
    except OSError as exc:
        sys.exit(f"DOC_MOVE_ERROR=could not read {path}: {exc}")


def audit(ref, source, destinations, deleted_path=None):
    """(lost, unexpected_new, stale_allowlist) as sorted lists of lines."""
    before = normalise(read_at_ref(ref, source))

    # The source's CURRENT content is always part of the after side -- what stayed put did not go
    # missing. Deduplicated by resolved path, because naming the source in `--to` as well is the
    # obvious way to write "and it is also its own destination", and counting it twice doubled
    # every surviving line into the `added` list, drowning the real additions in the whole file.
    after = Counter()
    seen = set()
    for path in [source, *destinations]:
        key = pathlib.Path(path).resolve()
        if key in seen:
            continue
        seen.add(key)
        after += normalise(read_now(path))

    allowed = normalise(read_now(deleted_path)) if deleted_path else Counter()

    lost = before - after
    stale = allowed - lost
    unaccounted = lost - allowed
    return (
        sorted(unaccounted.elements()),
        sorted((after - before).elements()),
        sorted(stale.elements()),
    )


def main(argv):
    if len(argv) < 2 or "--from" not in argv or "--to" not in argv:
        print(__doc__.strip())
        return 2

    ref = argv[1]
    args = argv[2:]
    source = args[args.index("--from") + 1]
    destinations = []
    i = args.index("--to") + 1
    while i < len(args) and not args[i].startswith("--"):
        destinations.append(args[i])
        i += 1
    deleted_path = args[args.index("--deleted") + 1] if "--deleted" in args else None

    lost, added, stale = audit(ref, source, destinations, deleted_path)

    print(f"source   {source} @ {ref}")
    for d in destinations:
        print(f"dest     {d}")
    print(f"lost     {len(lost)} line(s) unaccounted for")
    print(f"added    {len(added)} line(s) not present at {ref}")
    print(f"stale    {len(stale)} allowlist line(s) that were not actually removed")

    if added:
        print("\n--- ADDED (informational; a move should add few, a rewrite many) ---")
        for line in added:
            print(f"  + {line[:160]}")

    if lost:
        print("\n--- LOST (each of these left the source and reached no destination) ---")
        for line in lost:
            print(f"  - {line[:160]}")
    if stale:
        print("\n--- STALE ALLOWLIST (listed as deleted, but still present) ---")
        for line in stale:
            print(f"  ? {line[:160]}")

    return 1 if (lost or stale) else 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
