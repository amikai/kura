#!/usr/bin/env python3
"""Re-wrap over-long markdown prose lines, and prove the re-wrap changed no words.

    wrap_prose.py --check [--over N] <file>...   list offending lines. Exit 1 if any. Writes nothing.
    wrap_prose.py --write [--over N] <file>...   re-wrap them in place, verify, report what moved.

`--over N` reports and re-wraps only lines longer than N, still wrapping them TO the 100-column
convention -- so N below 100 is refused, being a threshold the wrap cannot satisfy. Without it the threshold is the convention itself, which across this doc set reports
hundreds of lines -- too many to act on in one pass. Use the default to audit, `--over` to act.

`--write` refuses when the flowed text -- every paragraph joined back to one line, with
trailing-space hard breaks made visible -- is not identical before and after. A candidate that
would create a backslash hard break is also refused.

Not wrapped: scanner-classified fenced or indented code, YAML frontmatter, raw HTML blocks and
comments, blank lines, tables, blockquotes, and ATX headings; any source line whose stripped text
starts with `#`, `|`, or `>`; lines ending in a trailing-space hard break; and a line the wrap cannot
shorten -- one whose length is a single token, a long URL being the usual case. That last case keeps
`--write` from reporting a re-wrap it did not perform. A blockquote, unlike a table row, could be
wrapped, but `wrap_line` does not carry the `>` onto continuations, so excluding it is deliberate
under-coverage.
The shared block scanner and second-pass preflight make accepted writes convergent.

Why each exclusion exists is in this file's git history rather than here:
`git log -- <this file>`.
"""

import pathlib
import re
import sys
import textwrap

sys.path.insert(0, str(pathlib.Path(__file__).resolve().parent))
import markdown_blocks as blocks

LIMIT = 100
LIST_MARKER = re.compile(r"^(\s*)([-*+]\s+|\d+\.\s+)?(.*)$")
# Input trailing-space hard breaks; generated backslash breaks are checked in safe_wrap_line.
HARD_BREAK = re.compile(r"  +$")


def _scan_document(text):
    """Scan body Markdown with YAML frontmatter isolated from scanner state."""
    lines = text.split("\n")
    if not lines or lines[0].strip() != "---":
        return blocks.scan(text)

    closing = next(
        (index for index, line in enumerate(lines[1:], start=1) if line.strip() == "---"),
        len(lines) - 1,
    )
    frontmatter = blocks.scan("\n".join(lines[:closing + 1]))
    for item in frontmatter:
        item.kind = "frontmatter"
        item.inline_active = False
        item.wrappable = False

    body_lines = lines[closing + 1:]
    if not body_lines:
        return frontmatter
    body = blocks.scan("\n".join(body_lines))
    body_offset = sum(len(line) + 1 for line in lines[:closing + 1])
    for item in body:
        item.offset += body_offset
    return frontmatter + body


def classify(lines, scanned=None):
    """[(line, wrappable)] using the shared container-aware block scanner."""
    out = []
    scanned = _scan_document("\n".join(lines)) if scanned is None else scanned
    for item in scanned:
        line = item.text
        stripped = line.strip()
        if (not item.wrappable or blocks.ATX.match(item.content)
                or stripped.startswith(("|", "#", ">"))):
            out.append((line, False))
            continue
        if HARD_BREAK.search(line):
            out.append((line, False))
            continue
        out.append((line, True))
    return out


def wrap_line(line, limit=LIMIT):
    """[line, ...] -- a candidate re-wrap, without deciding whether it is safe."""
    indent, marker, body = LIST_MARKER.match(line).groups()
    marker = marker or ""
    first = indent + marker
    rest = indent + " " * len(marker)
    wrapped = textwrap.wrap(
        body,
        width=limit,
        initial_indent=first,
        subsequent_indent=rest,
        break_long_words=False,
        break_on_hyphens=False,
    )
    return wrapped or [line]


def safe_wrap_line(line, limit=LIMIT, container_column=0):
    """Return the candidate only when it preserves block and hard-break semantics."""
    candidate = wrap_line(line, limit)
    if any((len(part) - len(part.rstrip("\\"))) % 2 for part in candidate[:-1]):
        return [line]
    if any(blocks.continuation_opener(part, container_column=container_column)
           for part in candidate[1:]):
        return [line]
    return candidate


def flowed(text):
    """Paragraphs joined into single lines, for the before/after equality check.

    Blank-line-separated blocks joined on single spaces, trailing hard breaks kept visible.
    """
    blocks, current = [], []
    for line in text.split("\n"):
        if line.strip():
            current.append(HARD_BREAK.sub(" <hard-break>", line).strip())
        elif current:
            blocks.append(" ".join(current))
            current = []
    if current:
        blocks.append(" ".join(current))
    return "\n".join(blocks)


def rewrap(text, limit=LIMIT, threshold=None):
    """Re-wrap every wrappable line longer than `threshold` to `limit` columns."""
    threshold = limit if threshold is None else threshold
    out = []
    lines = text.split("\n")
    scanned = _scan_document(text)
    for index, (line, wrappable) in enumerate(classify(lines, scanned)):
        if wrappable and len(line) > threshold:
            containers = scanned[index].container_columns
            column = containers[-1] if containers else 0
            out.extend(safe_wrap_line(line, limit, column))
        else:
            out.append(line)
    return "\n".join(out)


def protected_regions(text):
    """Block kinds and bytes whose interpretation a prose-only re-wrap must preserve."""
    protected = ("fence", "comment", "html", "indented")
    return [(line.kind, line.text) for line in _scan_document(text) if line.kind in protected]


def block_structure(text):
    """Normalized block sequence, collapsing line splits within one prose or table block."""
    scanned = _scan_document(text)
    table_lines = blocks.table_line_indexes(scanned)
    structure = []
    for index, item in enumerate(scanned):
        container = (item.quote_depth, item.container_columns, item.container_ids)
        if item.kind == "prose":
            if index in table_lines:
                block = "table"
            elif blocks.ATX.match(item.content):
                block = "atx"
            elif blocks.THEMATIC.match(item.content):
                block = "thematic"
            elif blocks.SETEXT.match(item.content):
                block = "setext"
            else:
                block = "prose"
        else:
            block = item.kind
        entry = (block, container)
        if block in ("prose", "table") and structure and structure[-1] == entry:
            continue
        structure.append(entry)
    return structure


def preflight(text, threshold):
    """Return ``(candidate, error)`` without mutating a file."""
    candidate = rewrap(text, LIMIT, threshold)
    if flowed(candidate) != flowed(text):
        return None, "re-wrapping changed the flowed text, so it did not just move line breaks"
    if protected_regions(candidate) != protected_regions(text):
        return None, "re-wrapping changed a protected Markdown region"
    if block_structure(candidate) != block_structure(text):
        return None, "re-wrapping changed Markdown block structure"
    second = rewrap(candidate, LIMIT, threshold)
    if second != candidate:
        return None, "re-wrapping did not converge on its second pass"
    unresolved = over_limit(candidate, threshold)
    if unresolved:
        return None, "re-wrapping left an unsafe or unresolved prose offender"
    return candidate, None


def over_limit(text, limit=LIMIT):
    """[(line_no, length)] for lines past the limit that the wrap can actually shorten."""
    return [
        (i, len(line))
        for i, (line, wrappable) in enumerate(classify(text.split("\n")), start=1)
        if wrappable and len(line) > limit and wrap_line(line, limit) != [line]
    ]


def main(argv):
    args = argv[1:]
    mode = args[0] if args and args[0] in ("--check", "--write") else None
    args = args[1:] if mode else args
    threshold = LIMIT
    if args and args[0] == "--over":
        try:
            threshold = int(args[1])
        except (IndexError, ValueError):
            print(f"--over needs a number; got {args[1:2] or ['nothing']}")
            return 2
        if threshold < LIMIT:
            print(
                f"--over {threshold} is below the {LIMIT}-column convention. Offenders are wrapped "
                f"TO {LIMIT}, so a lower threshold selects lines the wrap cannot shorten: --write "
                f"would report a re-wrap it did not perform and --check would keep failing on it."
            )
            return 2
        args = args[2:]
    files = args
    if not mode or not files:
        print(__doc__.strip())
        return 2

    problems = []
    pending = []
    for name in files:
        path = pathlib.Path(name)
        text = path.read_text()
        offenders = over_limit(text, threshold)

        if mode == "--check":
            for line_no, length in offenders:
                problems.append(f"{name}:{line_no}: prose line of {length} characters, limit {threshold}")
            continue

        if not offenders:
            pending.append((name, path, text, text, offenders))
            continue

        new, error = preflight(text, threshold)
        if error:
            problems.append(f"{name}: REFUSED -- {error}. Nothing was written.")
            continue
        pending.append((name, path, text, new, offenders))

    if problems:
        print("\n".join(problems))
        return 1
    if mode == "--write":
        # Installation happens only after every path has passed preflight.
        for name, path, old, new, offenders in pending:
            if not offenders:
                print(f"{name}: already wrapped")
                continue
            path.write_text(new)
            print(
                f"{name}: re-wrapped {len(offenders)} line(s) "
                f"(longest {max(l for _, l in offenders)}), flowed text unchanged"
            )
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
