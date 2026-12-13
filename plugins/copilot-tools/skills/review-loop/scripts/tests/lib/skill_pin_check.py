#!/usr/bin/env python3
"""Check every replay routing rule against all recorded source-region pins.

Usage: skill_pin_check.py <path-to-SKILL.md>
Exit 0 when every pin matches; exit 1 for schema, anchor, source, or digest problems; exit 2 when
SKILL.md itself cannot be read. A mismatch requires rereading the named source region against the
router rule before updating its digest.
"""

import hashlib
import pathlib
import sys

sys.path.insert(0, str(pathlib.Path(__file__).resolve().parent.parent / "replay"))
import router  # noqa: E402

REQUIRED_FIELDS = {"source", "start", "end", "sha256"}
MARKER_PREFIX = "# REPLAY_ROUTER_PIN_"


def find_line(lines, marker, source="source"):
    hits = [i for i, line in enumerate(lines) if line.rstrip() == marker]
    if not hits:
        return None, f"not found in {source}: {marker!r}"
    if len(hits) > 1:
        where = ", ".join(str(i + 1) for i in hits)
        return None, (
            f"is ambiguous in {source}: {marker!r} occurs {len(hits)} times (lines {where})"
        )
    return hits[0], None


def extract_region(lines, start_marker, end_marker, source="source"):
    start_idx, error = find_line(lines, start_marker, source)
    if error:
        return None, f"start anchor {error}"
    end_idx, error = find_line(lines, end_marker, source)
    if error:
        return None, f"end anchor {error}"
    if end_idx <= start_idx:
        return None, (
            f"end anchor {end_marker!r} appears at or before start anchor {start_marker!r} "
            f"in {source}"
        )
    first = start_idx + 1 if start_marker.startswith(MARKER_PREFIX) else start_idx
    return "\n".join(lines[first:end_idx]), None


def key_set_problems():
    problems = []
    for rule_name in sorted(set(router.DECISIONS) - set(router.ROUTER_PINS)):
        problems.append(
            f"router rule '{rule_name}' is in DECISIONS but has no ROUTER_PINS entry; re-read "
            "the source region against the rule before recording a digest"
        )
    for rule_name in sorted(set(router.ROUTER_PINS) - set(router.DECISIONS)):
        problems.append(
            f"ROUTER_PINS carries '{rule_name}' but DECISIONS does not; the pin outlived the "
            "routing rule"
        )
    return problems


def pin_schema_problems():
    problems = []
    for rule_name, pins in router.ROUTER_PINS.items():
        if not isinstance(pins, list) or not pins:
            problems.append(f"router rule '{rule_name}' must have a non-empty ROUTER_PINS list")
            continue
        seen = set()
        for index, pin in enumerate(pins):
            label = f"router rule '{rule_name}' pin {index}"
            if not isinstance(pin, dict) or set(pin) != REQUIRED_FIELDS:
                problems.append(f"{label} must have exactly fields {sorted(REQUIRED_FIELDS)}")
                continue
            if any(not isinstance(pin[key], str) or not pin[key] for key in REQUIRED_FIELDS):
                problems.append(f"{label} fields must all be non-empty strings")
                continue
            source = pathlib.PurePosixPath(pin["source"])
            if source.is_absolute() or ".." in source.parts:
                problems.append(f"{label} source is absolute, traversing, or out of root: {pin['source']!r}")
            identity = (pin["source"], pin["start"], pin["end"])
            if identity in seen:
                problems.append(f"{label} duplicates source/start/end tuple {identity!r}")
            seen.add(identity)
    return problems


def main():
    if len(sys.argv) != 2:
        print(__doc__.strip())
        return 2

    skill_path = pathlib.Path(sys.argv[1])
    try:
        skill_path = skill_path.resolve()
        root_resolved = skill_path.parent.resolve(strict=True)
        skill_path.read_text()
    except (OSError, RuntimeError, UnicodeError) as exc:
        print(f"SKILL_PIN_ERROR=could not read {skill_path}: {exc}")
        return 2

    problems = key_set_problems() + pin_schema_problems()
    cache = {}
    if not problems:
        for rule_name, pins in router.ROUTER_PINS.items():
            for pin in pins:
                source = pin["source"]
                try:
                    source_path = (
                        skill_path if source == "SKILL.md" else (root_resolved / source).resolve()
                    )
                except (OSError, RuntimeError, ValueError) as exc:
                    problems.append(
                        f"router rule '{rule_name}' source {source!r} cannot be resolved: {exc}"
                    )
                    continue
                try:
                    source_path.relative_to(root_resolved)
                except ValueError:
                    problems.append(
                        f"router rule '{rule_name}' source {source!r} resolves out of review-loop root"
                    )
                    continue
                if source not in cache:
                    try:
                        cache[source] = source_path.read_text().split("\n")
                    except (OSError, UnicodeError) as exc:
                        problems.append(f"router rule '{rule_name}' source {source!r} cannot be read: {exc}")
                        continue
                region, error = extract_region(cache[source], pin["start"], pin["end"], source)
                if error:
                    problems.append(
                        f"router rule '{rule_name}' source {source!r}: {error} -- re-read the rule "
                        "against the current source before changing anchors or digest"
                    )
                    continue
                actual = hashlib.sha256(region.encode()).hexdigest()
                if actual != pin["sha256"]:
                    problems.append(
                        f"router rule '{rule_name}' source {source!r} region {pin['start']!r} to "
                        f"{pin['end']!r} has changed since this rule was last verified "
                        f"(recorded sha256={pin['sha256']}, live sha256={actual}). Re-read that "
                        "source region against the router function and traces, THEN update the digest."
                    )

    if problems:
        print("\n".join(problems))
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
