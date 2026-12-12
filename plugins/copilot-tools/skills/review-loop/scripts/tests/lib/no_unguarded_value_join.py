#!/usr/bin/env python3
r"""Assert `join(` occurs exactly once in validate-state.sh's jq program: inside `joined_values`.

The property being protected: **no CONTENT of a state file may ever produce exit 2.** Exit 2 is
reserved for "this script could not even attempt validation"; a schema-invalid value is exit 1 with
every violation listed. `join` throws on a non-string, so a value of unexpected type -- one already
reported as a violation -- can abort the collector while building the message that reports it,
discarding every other violation and inverting the two exit codes.

WHY THIS CHECK IS A TOKEN COUNT AND NOT AN ANALYSIS. Deciding per site whether a join is safe is
forgeable: excusing a line that names a literal vocabulary def lets a second join on that line
through, and excusing a join whose clause derives from `keys` lets a join placed one line under any
`($x | keys)` expression through. Each passes while aborting on real input, one of them on a file
that is entirely schema-valid. A regex over source text cannot answer a type question, so it should
not be asked one.

The invariant is structural instead, and unforgeable: every join in the program goes through the
single `joined_values` helper, which coerces at the message boundary. That makes the check "the
literal `join(` appears exactly once outside comments, on the def line" -- no heuristic, no window,
nothing to excuse. A new call site cannot be written without either using the helper or failing here.

Note the coercion belongs at the MESSAGE boundary and nowhere earlier. The `comment_id` duplicate
check coerces before its `group_by` on purpose (the schema types that field integer-or-string and
every consumer matches via `tostring`); generalising that would newly group `7` with `"7"` on fields
the schema types string-only.

Usage: no_unguarded_value_join.py <path-to-validate-state.sh>
Exit 0 = clean; exit 1 = offending lines listed on stdout.
"""
import pathlib
import re
import sys

JOIN = re.compile(r"\bjoin\(")
HELPER_DEF = re.compile(r"^def joined_values:\s*\(map\(tostring\)\s*\|\s*join\(\", \"\)\);\s*$")


def jq_program(text):
    """The heredoc body only, as (line_number, line) pairs. A `join(` in surrounding shell is not jq."""
    out, inside = [], False
    for i, line in enumerate(text.split("\n"), start=1):
        if not inside:
            if re.search(r"<<'JQ'", line):
                inside = True
            continue
        if line.strip() == "JQ":
            break
        out.append((i, line))
    if not out:
        raise SystemExit("PARSE_ERROR=could not find the JQ_PROGRAM heredoc body")
    return out


def main():
    if len(sys.argv) != 2:
        print(__doc__.strip())
        return 2
    lines = jq_program(pathlib.Path(sys.argv[1]).read_text())

    sites = [(n, l) for n, l in lines
             if JOIN.search(l) and not l.strip().startswith("#")]

    problems = []
    if len(sites) != 1:
        problems.append(
            f"expected exactly 1 non-comment `join(` in the jq program, found {len(sites)}: "
            + "; ".join(f"line {n}: {l.strip()[:80]}" for n, l in sites)
            + " -- every join must go through `joined_values`, which is the only site allowed to "
              "call join directly (see that def's comment for why this is a count and not an analysis)"
        )
    elif not HELPER_DEF.match(sites[0][1].strip()):
        problems.append(
            f"line {sites[0][0]}: the single `join(` is not `joined_values`' own definition: "
            f"{sites[0][1].strip()[:100]}"
        )

    if problems:
        print("\n".join(problems))
        return 1
    print("join( occurs exactly once in validate-state.sh's jq program, inside joined_values")
    return 0


if __name__ == "__main__":
    sys.exit(main())
