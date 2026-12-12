---
description: Run / resume the GitHub Copilot + GHAS PR review loop on a PR through role subagents plus the orchestrator's own fix step — watch-review.sh (observe automatic ruleset review) → analyst (verify) → YOU (fix + commit) → challenger (verify fixes, every round) → clerk (push → reply → resolve → sweep → CI) → summarizer
---

Invoke the `review-loop` skill from `copilot-tools` and follow it strictly for the PR indicated below.

User arguments: $ARGUMENTS

Notes for choosing the PR:

- If the arguments name a PR (`#123`, `owner/repo#123`, or a GitHub PR URL), use that.
- If no PR is given but the current branch has an open PR on its remote, use that PR.
- Otherwise, ask the user which PR before doing anything else.

Do not skip Step 5.0 (verify cited APIs via context7 / WebSearch) — it is the whole point of running the loop instead of just accepting every Copilot suggestion.
