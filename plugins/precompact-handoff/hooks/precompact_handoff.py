"""PreCompact hook: stdout is appended to the compaction prompt under "Additional Instructions:".

Exit 0 always (exit 2 would block compaction). Registered with matcher "*", so it applies to both
manual /compact and auto-compact. Moved from charliie-dev/dot.nix conf.d/claude-hooks/
precompact-handoff.sh; rewritten in Python so the runner prints it in-process (no bash start, and
no heredoc temp file, which the macOS sandbox refuses).

kura plugin precompact-handoff: install and enable it from the kura marketplace; changes go
through a kura PR and a plugin update; to turn it off, disable the plugin.
"""

import sys

INSTRUCTIONS = """\
After all standard summary sections, add a final section named
"Handoff Context". If the standard template already contains
"Context for Continuing Work", apply these requirements there instead
of adding a duplicate section.

Capture only resume-critical state that would otherwise be lost during
compaction and is not already covered in the preceding sections:

- the accepted plan and exact checkpoint; identify rejected or
  superseded alternatives so they are not resumed as pending work
- unfinished work, blockers and owners, and the next executable action
- unresolved decisions or discussions, including what input is awaited
- decisions, rationale, constraints, and assumptions not yet persisted
  in code or documentation
- transient execution state needed to resume, such as the current
  worktree, branch and HEAD, uncommitted changes, running jobs or agents
  and their identifiers/status, and relevant PR, issue, review, or CI IDs
- verification already completed and verification still required
- completed results that have not yet been reported to the user

Write for a fresh session that cannot ask follow-up questions. Do not
repeat preceding sections or persistent system/project instructions.
For facts available in durable, accessible artifacts, cite
`path:line-range` together with a symbol or heading, and include a
commit, PR, or issue ID where useful. Quote content only when it cannot
be recovered from such an artifact. Write `None` when there is no
additional handoff context.
"""

sys.stdout.write(INSTRUCTIONS)
