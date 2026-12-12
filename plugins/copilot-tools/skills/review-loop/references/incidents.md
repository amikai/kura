# Measured failures behind the operating rules

The evidence for SKILL.md's operating rules, kept beside them rather than inside them. Every entry
here is something that actually happened on this loop's own runs, with what was observed — not a
hypothetical the rule guards against.

Read this when you want to know **why** a rule is worded the way it is, or when you are about to
relax one. The rules themselves are complete without it; this is the record that stops a settled
decision being re-litigated from first principles a few rounds later.

## Rule 1 — a `name` argument replaces the role entirely

Observed on this loop's own run against PR #97. A dispatch carrying both
`subagent_type: "copilot-tools:review-monitor"` and `name: "monitor-r1"` produced:

```json
{"agentType": "monitor-r1", "spawnDepth": 0, "taskKind": "in_process_teammate",
 "permissionMode": "bypassPermissions"}
```

— a general-purpose teammate with the full tool set and write access, not the constrained monitor.
The role definition was never loaded at all.

Its first tool call was `Skill: copilot-tools:review-loop`: it loaded SKILL.md and executed it as
the orchestrator, dispatched all five roles beneath itself, and ran a second loop in parallel
against the same PR, the same checkout and the same state file. Two unchallenged commits landed
locally, and `baseline`/`processed_reviews` were written by an agent with no business writing
either, before it was caught. Nothing reached the remote only because it had not got as far as the
clerk.

Issue #98 is the standing report of this failure mode. It was reached there by a different route —
a role whose declared `tools` allowlist did not take effect — and carries this run as its second
independent reproduction.

**The symptom to watch for in any agent report** is the pair `Skill: copilot-tools:review-loop`
followed by `Agent` calls. A leaf role does neither.

## Rule 2 — every hand-written `jq` read-modify-write that got it wrong

The rule replaced hand-written `jq` at the points where getting it wrong is **silent**. Each item
below is one such failure, measured on this loop's own dogfood runs.

**The state file truncated to 0 bytes.** The clerk's own inline filter for the clean-sweep backfill,
`.updated_at = now | floor | .ledger |= map(...)`, on this PR's round-3 dispatch. `|` bound looser
than intended, so the whole document was piped through `floor` instead of `(now | floor)`. The
pre-install guard was `jq empty` on the temp file, which exits 0 on empty input — so it blessed the
0-byte output and installed it. That guard is why `lib.sh`'s `state_shape_ok` exists and why `jq
empty` is never used as a state-file check anywhere in this loop.

**Silent wrong answers from the same dogfood run:**

- a tautological `select(.round == .round)`, which selected everything;
- an empty metric range computed from a stale `head_sha`, recording a zero delta;
- abbreviated shas that later failed an exact-set push check;
- top-level fields written onto ledger rows, six times over.

**From this PR's own review loop**, before the fixer role was folded into the orchestrator: its
hand-written `ledger[].commits` append repeatedly prepended shas instead of appending them and
stored abbreviated shas. That is the exact defect class `record-commits.sh` now
closes.

## review-clerk frontmatter — `tools: Bash, Read`, `effort: high`

Maintainer rationale formerly inlined in `agents/review-clerk.md`; the clerk's brief now carries a
one-paragraph summary and points here.

`tools: Bash, Read` again, not `disallowedTools:`. This role carried the denylist form for one round
and reverted it: `disallowedTools:` resolves to "all tools except the named ones," so it granted
this role more than the allowlist did, not less — `ToolSearch` and `SendMessage` among them, two of
the four tools in issue #98's misbehaviour signature, plus `Glob`, `Grep`, the Task tools,
`SlashCommand`, and whatever MCP tools happen to be sitting in the consumer's session, some of them
write-capable. A marketplace plugin has no way to enumerate a consumer's own MCP tools in a
denylist, so that last part is a gap in the form itself, not a list that was too short. This role in
particular must not gain a file-editing tool by inheritance, and an allowlist settles that
structurally rather than by naming: `Write`, `Edit` and `NotebookEdit` are withheld by simply not
appearing on a two-item list, not by being named against an open-ended "everything else."

Two tools is enough because this role's work is `Bash` — the close-out scripts named in
`agents/review-clerk.md`'s `## Sequence` subsections, plus the issue, identity, PR-head, state-read
and Git-path operations the issue #106 decision below inventories — and `Read`. Skill, Agent,
ToolSearch and SendMessage do nothing for this role.

The denylist swap was tried because issue #98's evidence lined up going out of role with the
declaration form: the two roles that misbehaved declared `tools: Bash, Read`, and the two that
stayed in role declared `disallowedTools:`. That line-up is confounded, not causal — those same two
misbehaving roles are also the only two roles running `model: haiku`, so declaration form and model
tier moved together across both, and the two roles that stayed in role used only tools an entirely
unrestricted agent would also have had, so their staying in role shows nothing about whether a
denylist actually binds anything. This role's own incident, issue #99, wasn't a tool-boundary breach
at all — it hand-rolled Bash calls instead of calling the bundled scripts and reported successes
that hadn't happened, something a denylist or an allowlist leaves equally unaddressed. The revert
rests on the scope problem above, not on the #98 evidence — that evidence settles the question in
neither direction.

What the frontmatter still doesn't buy: the mechanism that fits #98's evidence most closely is a
`name:` argument on the dispatch, which keeps this file from being loaded at all; that defeats an
allowlist and a denylist alike, and the `model`/`effort` lines and the prohibition sentence above
with them. What survives that mode for this role is not in this file: it is SKILL.md Step 5's two
checks on your return, which compare the script tokens you hand back against what the orchestrator
dispatched and re-read the round's rows out of the state file.

**Decision (issue #106): raw `Bash` stays.** This role runs the bundled close-out scripts, but its
legitimate operation inventory also includes issue lookup/creation, identity and PR-head reads,
state-file reads, and Git path/range operations. A complete typed surface could reduce authority for
a correctly-bound role only if it covered that inventory and removed `Bash`; retaining `Bash`
beside it would narrow nothing. In the unbound substitution mode, this role's frontmatter and its
grants are absent together.

The issue #122 decision is canonical in SKILL.md operating rule 5. This section retains only the
clerk's operation inventory and the bound-versus-unbound consequence; reopening criteria, evidence
limits, and the security disposition live in that rule. With the current capability boundary, the
Final message's script-token blocks give the orchestrator detective evidence to cross-check;
they are not a preventive sandbox. Read `tools: Bash, Read` as a deliberate two-item set:
`scripts/tests/role-boundary-contract.bats` pins it, so granting a third tool is explicit.

`effort: high`, raised from `low` past `medium` without ever measuring `medium`. On PR #107's round
5 this role bypassed its own sequence again — it pushed, then ran `close-phase.sh` (which
`agents/review-clerk.md`'s `## State file` section attributes to the orchestrator) and
`close-round-metrics.sh` (which the clerk brief does not attribute to a runner at all — that
attribution lives in SKILL.md's Step 6 and the script's own header), then reported `Sweep: 완료`
with no sweep script run and the metrics line in place of a CI gate result, skipping
`sweep-threads.sh` and `ci-gate.sh` entirely. Because the clerk
ran `close-phase.sh` itself, the round's `phase` was already `round-closed` by the time the
orchestrator looked — SKILL.md orders its two return checks ahead of that write precisely so a
bypassed round cannot be sealed by the write that records it, and that ordering did not hold here.
The integrity checker did catch the bypass, through its own leading-token cross-check finding no
token to check against, plus the CI line reading `ROUND_METRICS …` rather than any of the leading
tokens `clerk-integrity-check.sh` accepts — that cross-check is part of the integrity checker, not
a third thing outside the two checks. The integrity checker's other two bullets passed on their
own terms (`push:` was a valid `PUSHED …` line, and `replies: none` was in
place). The second check — the re-read of the round's rows out of the state file — never ran: it
runs only for the leading tokens `clerk-integrity-check.sh` routes to `check-round-completion.sh`,
and this return carried no vocabulary token whatsoever — it was a markdown-formatted report, not
the literal lines the Final message section requires. The specific finding about which scripts ran
and which were skipped came only from the orchestrator reading this dispatch's raw transcript, which
is not part of either check. That dispatch loaded the installed plugin cache at 0.5.15, so it ran at
`effort: low` under a brief that had no Script tokens section at all. So the recurrence says nothing
about `medium`, and `medium` is skipped rather than tested.

Script bypasses and false successes recurred at `high` on `model: haiku`, so this role and
`review-monitor` run `model: sonnet` rather than a higher effort: reporting a success that did not
happen is not a shortfall of reasoning budget.
Reasoning effort changes how a role uses a tool it already has; it does not change whether the
harness applies an enforcement, and it does not reach a dispatch whose definition was never loaded.
