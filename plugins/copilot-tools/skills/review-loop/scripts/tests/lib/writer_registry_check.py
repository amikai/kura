#!/usr/bin/env python3
r"""Cross-check references/writer-registry.md against repository state writers.

The checker recognizes direct `.field = ...` mutations, excluding comparisons.

Construction-only object-literal writes remain hand-verified in the registry. The registry table has one Markdown row per field:
`| `field` | <owning-script cell> | <code path> | <carve-out> |`.
A script immediately marked `— *hand-verified*` is omitted from mechanical ownership checks.
"""
import re
import sys
from pathlib import Path

# Fields this checker holds accountable in both directions. Construction-only fields, `round`,
# and `review_id` remain outside the mechanical scan for the reasons recorded
# in references/writer-registry.md.
FIELDS = [
    "schema", "owner", "repo", "pr", "baseline", "head_sha", "phase", "error_detail",
    "loop_start_head", "session_head", "run_id", "push_base", "push_stack",
    "ledger", "extra_commits", "processed_reviews",
    "issue_url", "external_ref",
    "commits", "challenger", "reply_draft", "reply_posted", "resolved",
    "user_decision", "risk_override",
    "supersedes",
    "review_ids", "new_comment_count", "contract_line_delta", "comments_per_review", "reemit_count",
    "updated_at",
    "round_cap", "no_progress_limit", "no_progress_streak", "no_progress_scored_round",
]

SCRIPT_TOKEN_RE = re.compile(r"[\w-]+\.sh")
HAND_VERIFIED_SCRIPT_RE = re.compile(
    r"`?[\w-]+\.sh`?\s*—\s*\*hand-verified\*"
)
def non_comment_text(text):
    return "\n".join(
        line for line in text.splitlines() if not line.lstrip().startswith("#")
    )


def has_direct_mutation(text, field):
    for match in re.finditer(r"\." + re.escape(field) + r"\b(\s*)=", text):
        after = text[match.end():match.end() + 1]
        before = text[match.start() - 1:match.start()]
        if after == "=" or before in ("!", "=", "<", ">"):
            continue
        return True
    return False



def script_writes_field(script_name, text, field):
    code = non_comment_text(text)
    return has_direct_mutation(code, field)


def parse_registry(md_text):
    """Return mechanical owners and fields whose row claims no mechanical owner."""
    owners = {}
    no_owner = set()
    row_re = re.compile(r"^\|\s*`([a-zA-Z0-9_]+)`\s*\|(.*?)\|(.*?)\|(.*?)\|\s*$")
    for line in md_text.splitlines():
        match = row_re.match(line.strip())
        if not match:
            continue
        field, owner_cell = match.group(1), match.group(2)
        if field not in FIELDS:
            continue
        mechanically_checked = HAND_VERIFIED_SCRIPT_RE.sub("", owner_cell)
        scripts = set(SCRIPT_TOKEN_RE.findall(mechanically_checked))
        if scripts:
            owners[field] = scripts
        else:
            no_owner.add(field)
    return owners, no_owner


def main():
    if len(sys.argv) != 3:
        print("usage: writer_registry_check.py <writer-registry.md> <scripts-dir>", file=sys.stderr)
        return 2

    registry_path = Path(sys.argv[1])
    scripts_dir = Path(sys.argv[2])
    owners, no_owner = parse_registry(registry_path.read_text())

    missing_rows = [field for field in FIELDS if field not in owners and field not in no_owner]
    if missing_rows:
        print("registry is missing a row for: " + ", ".join(sorted(missing_rows)))
        return 1

    script_files = sorted(scripts_dir.glob("*.sh"))
    script_text = {path.name: path.read_text() for path in script_files}
    violations = []

    for field in FIELDS:
        actual_writers = {
            name
            for name, text in script_text.items()
            if script_writes_field(name, text, field)
        }
        claimed_writers = owners.get(field, set())

        for script in sorted(claimed_writers - actual_writers):
            violations.append(
                f"registry row for `{field}` names {script} as a writer, but {script} no longer "
                f"has a sanctioned write for it"
            )

        undocumented = actual_writers if field in no_owner else actual_writers - claimed_writers
        for script in sorted(undocumented):
            violations.append(
                f"{script} writes `{field}`, but the registry row for `{field}` does not name it "
                f"as a writer"
            )

    if violations:
        for violation in violations:
            print(violation)
        return 1

    print(f"writer-registry.md agrees with sanctioned writes for all {len(FIELDS)} checked fields")
    return 0


if __name__ == "__main__":
    sys.exit(main())
