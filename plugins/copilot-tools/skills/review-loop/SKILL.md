---
name: review-loop
description: Run or resume the GitHub Copilot + GHAS review loop on a PR. A background script observes the review; role subagents (analyst, challenger, summarizer) adversarially verify every comment and report; a background script closes out threads and CI; the main session applies accepted fixes itself (commit, never push) and returns to the user for genuine judgment calls. Converges when Copilot has no new comments and no Copilot overview of the head mentions Previously missed, CI is green, all threads are resolved and all GHAS findings addressed; it also stops, with a summary, at its round cap, its no-progress guard, or a user interrupt. Use whenever the user asks for a Copilot review, to watch or continue a Copilot review round (中文亦可，例如「繼續觀察下一輪」), or to handle or sanity-check Copilot / code-scanning feedback on a PR.
---

<SUBAGENT-STOP>
If you were dispatched as a subagent to execute a specific task, ignore this skill.

This document belongs to the orchestrator. Every role it dispatches —
`review-analyst`, `review-challenger`, `loop-summarizer` — is a
leaf that follows its own `agents/*.md` brief and nothing else. If you have loaded this file while
holding one of those briefs, do not carry out anything below: no review requests, no seeding, no
dispatching, no state writes it assigns to the orchestrator. Do **not** return your role's normal
final message, whichever role you hold: forcing this report into that message is how a role ends
up fabricating a plausible success payload. Do instead what your own brief's opening paragraph
already tells you to do with a mis-routed task — stop and report it back: one plain line naming
your role and saying you were handed the orchestrator's SKILL.md instead of a leaf brief, and
nothing else. What the orchestrator does with that line is not yours to work out.
</SUBAGENT-STOP>

# Copilot Review Loop — agent-orchestrated

You (the main session) are the **router first, and the implementer of Step 4**. The plugin agents
under `copilot-tools/agents/` do the verification, push and reporting work; you dispatch them,
relay compact verdicts between them, apply the accepted fixes yourself, maintain nothing in your
own context beyond the current phase, and interrupt the user only at the pause points listed below.
Loop state lives in a **state file**, so a crashed or restarted session resumes instead of
restarting.

**Step 4's fixes are the orchestrator's own work: you commit them yourself.** The preflight is
`fix-preflight.sh`, the commit discipline and never-amend rule are in Step 4 below, and the
`commits` write goes through `record-commits.sh`. The leaf-agent clause "run every command in the
foreground with an explicit timeout, never detach" does not apply to you: it exists because a
leaf's long-running command gets promoted to a background task and killed seconds after that
agent returns, and you are not a leaf — you own your background tasks and collect their output.
Do not introduce a fixer role, and do not dispatch a general-purpose agent to stand in for one;
the contract test in `scripts/tests/role-boundary-contract.bats` pins that.

**`<skill-dir>`** = the directory containing this SKILL.md (its `scripts/` subdir holds the
bundled scripts). Resolve it once, to an absolute path, and pass it as `<skill-dir>=<abs path>` in
every role's dispatch prompt — never leave the placeholder literal.

## Operating rules (read first)

1. **Dispatch roles by name, never override their model, and never pass a `name`.** Invoke via the
   Agent tool with `subagent_type: "copilot-tools:<role>"` and nothing else that competes with it.
   Model/effort/tool routing is owned by each agent definition; passing a `model` argument defeats it.
   **Passing a `name` argument defeats the whole dispatch, not just the routing** — the harness
   registers a named agent under that name and the role definition is never loaded at all, so the
   dispatch becomes a general-purpose teammate with the full tool set and write access.
   `references/incidents.md`, rule 1, has the measured incident, its observed output and what it
   cost.
   **The symptom to watch for in any agent report** is the pair `Skill: copilot-tools:review-loop`
   followed by `Agent` calls — a leaf role does neither.
   `scripts/loop-guard.sh`, the plugin's PreToolUse hook, denies a dispatch that breaks this rule.
2. **Within this loop's own review surface, the bundled scripts are the only correct way to touch
   the GitHub API — or to write loop state.** That surface is this PR's reviews, the review threads
   on them and every reply and resolve posted to those threads, the sweep and CI reads this loop
   gates a round on, and the loop's own state file. The scope qualifier is not a softening — see
   what it leaves out at the end of this rule; nothing inside the surface is negotiable.
   The scripts `close-round.sh` runs write their own fields; the State file section's per-field
   writer notes name them. This rule governs what **you** reach for.
   `scripts/loop-guard.sh`, the plugin's PreToolUse hook, denies a raw push or a raw review reply
   while a loop state file exists.
   Detect reviews only via `poll-reviews.sh`; fetch a review's published inline comments only via
   `review-comments.sh`; inspect the automatic Actions run only via `check-copilot-run.sh`; and read
   the reviewed commit only via `review-head.sh`. Never request a reviewer manually, poll by
   timestamp, use the flat pull-request comments listing for ingestion, or inspect review bodies for
   findings. The one overview reader is `review-overview.sh`: by default it reports how many of
   Copilot's overviews of a head mention Previously missed, for Step 6's termination gate, and
   `--findings` emits those overview bodies in full for Step 6's `previously_missed` route.
   **The same rule covers the mechanical state writes**, for the same reason: decide round zero
   only via `init-round.sh` and create its state file only via `create-state.sh` (skill entry), seed
   a round only via `seed-round.sh` (Step 2), record the round's own fix commits only via one of the
   two recorders (Step 4), split on whether the commit has a ledger row behind it:
   `record-commits.sh` for a commit that addresses at least one
   comment, `record-extra-commit.sh` for one that addresses none — a version bump, a rule 5
   Agreed-branch commit, a rework of an `extra_commits` entry. That split is not a stylistic
   choice: `record-commits.sh` rejects an empty `comment_ids` by design, so sending a comment-less
   commit there is a hard stop, and this rule saying otherwise would be the thing that caused it.
   `record-commits.sh` is also what resume check 2's backfill recovery calls. Record a challenger
   pass only via `record-challenger.sh` (Step 4), update stale threaded reply drafts only via
   `update-reply-draft.sh` (Step 4), record a pause-point decision (a defer pick, accept the risk, an
   external-fix reference, drop the fix) only via `record-decision.sh` (Steps 3 and 4) — its `drop`
   kind writes the drop-the-fix reply draft itself — start round
   N+1 only via `advance-round.sh` (Step 6), close a round only via `close-round.sh` (Step 5) — it
   pushes, replies, resolves, backfills `resolved`, and writes the terminal `phase` through its stage
   scripts — and close a round's metrics only via `close-round-metrics.sh` (Step 6). Route followup
   create/recovery/reuse only through `ensure-followup-issue.sh`; its sole state writer is
   `record-issue-url.sh`. On these state writes an error in a hand-written `jq` filter is
   **silent** — an inline backfill filter can
   truncate the state file to 0 bytes and have that blessed by a guard that exits 0 on empty input.
   `references/incidents.md`, rule 2, lists each measured failure and what it cost. If you find
   yourself composing a `jq` filter against the state file, stop — the script exists because a
   hand-written `jq` can miss or mangle the field. A `CREATE_STATE_ERROR`, `ADVANCE_ROUND_ERROR`
   or `RECORD_DECISION_ERROR` is a hard stop with the state file unchanged: fix the cause the
   detail names and rerun the script; never hand-patch the state file.
   **What the surface leaves out, and the test that decides it.** An `external-fix` verdict exists
   precisely for a remedy that does not lie in a repo file — review-analyst.md makes that the
   defining test for the verdict — so Step 3's instruction to read the row's `external_action` and
   carry it out yourself is **outside this surface by construction, not an exception carved into
   it**: the action is as likely to be a Jira ticket or a Slack message as a `gh` call, and a
   `gh pr edit` on the PR _description_ touches no review, no thread and no loop state. **But the
   test is the surface, not the tool.** `external_action` is free text the analyst wrote, and one
   that names a call against this PR's reviews, its threads, the replies or resolves on them, or
   this loop's state file is inside the surface no matter who wrote it or which binary it names —
   do not run it by hand there. Route it to the role and the script that already own that write,
   and treat an `external_action` whose remedy can only be reached that way as a **mis-verdict to
   put back to the analyst** (`accept`/`refine` is what such a row wanted) rather than an action to
   perform. That is the shape this rule was written to stop, and it is the one shape an
   `external-fix` row can smuggle past it.
3. **`POLL_ERROR` / `RUN_CHECK_ERROR` / `CI_CHECK_ERROR` is never "quiet".** A broken poll or a
   failed CI-gate read must not feed the termination gate, and must never be read as "pending" or
   "green" either. Diagnose (gh auth, rate limit, network), re-run the watch script or `close-round.sh`, or
   surface to the user.
4. **You never push; `close-round.sh` pushes only once every item in the round proceeds.** Unverified
   commits must not reach the remote — a push triggers CI and the next Copilot round on top of
   potentially regressive code. **Every** commit goes to the challenger; there is no shortcut you
   may take on the grounds that one looked safe enough. "Proceeds" is **the proceeds derivation**,
   defined once in State file below and deliberately not restated here — read it there. The fix and
   the
   decision to push it are the same party's work, so the only thing standing between your own diff
   and the remote is the challenger, a role that did not write it.
5. **The analyst and challenger never edit files.**
   Capability boundaries are part of the design. **A role reporting that it needs to act outside
   its boundary is a pause point, not a call you make** — pause point 9. Put to the user what
   the role asked for, why it says it needs it, and which boundary it crosses. The report itself
   takes the shape `<SUBAGENT-STOP>` above already gives a mis-routed leaf — one plain line in
   place of the role's normal final message. **This applies to every role without exception.**
   Step 4 is run by you, so there is no fix report to strand — you hold your own commits and run
   `record-commits.sh` yourself.
   **The hatch is intercepted before either script ever sees it, not routed through
   the script's own error path.** Step 2 writes the analyst's return straight to a file and
   runs `seed-round.sh` on it, and Step 4 pipes the challenger's return straight into
   `record-challenger.sh`. **Before either of those two calls runs, check whether the return has the
   hatch's own shape: a SINGLE non-empty line that does not parse as JSON.** That is
   `<SUBAGENT-STOP>`'s shape, and matching it is what makes this discriminator narrow enough to mean
   something. **Everything else goes to the script**, including valid JSON that is not an array (a
   bare object — which the analyst's own schema forbids by name — `null`, a string, a number) and any
   multi-line non-JSON (a fenced ```json block, a prose preamble before the array). Those are ordinary
   outer-shape errors with an existing, cheaper route: `seed-round.sh` refuses all of them with
   `SEED_ERROR=verdicts file must contain exactly one JSON array`, which this rule already routes as re-askable. A
   return matching the hatch shape **is this pause point**
   — stop here, do not run `seed-round.sh`/`record-challenger.sh` on it, and do not treat the
   resulting silence as a script failure to diagnose. The check cannot be dropped in favour of the
   script alone: the script emits that identical token for a genuine one-line hatch too, so it cannot
   tell the two apart. One residual, and it is not free: a hatch written across several lines clears
   this check, reaches the script, and comes back as the outer-shape `SEED_ERROR`, whose route is a
   re-ask for the missing fields — i.e. the role is asked to conform right after saying it could not,
   which the `<SUBAGENT-STOP>` block at the top of this file names as how a role ends up fabricating a
   plausible success payload. What keeps the cost bounded is that one line is the shape that block
   asks for, so the recognised case is the documented one; it is not that the miss is harmless.

   **`SEED_ERROR` is not a diagnosis.** Read its detail before routing. Analyst-return and packet
   validation failures are re-askable; state, filesystem, dependency, and GitHub API failures are
   operational errors to diagnose without redispatching the analyst. `CHALLENGER_ERROR` remains a
   hard stop for that dispatch.
   - **Agreed** → the action may proceed, but not by widening that role: a dispatch already running
     cannot have its declared capabilities changed, and a frontmatter edit does not reach a running
     session at all. Do it yourself, or route it to the role that already holds the capability. If
     the action changes the working tree, finishing the edit does not finish the work: leave nothing
     uncommitted, since a dirty tree fails Step 4's own `fix-preflight.sh` clean-tree assertion, and
     that step's recovery branch then either
     asks the user about discarding it or pauses — treating the work just agreed to as stray debris.
     Get the commit into loop state before Step 5 builds the pushable stack, and let one question
     decide how: does this commit have a ledger row of its own?
     A row exists — a challenger-raised request arrives in Step 4, by which point Step 2 has
     already seeded this round's rows, and a `ci-check-<check_run_id>` row is seeded through that
     same Step 2 seeding despite carrying no backing GitHub comment — so the commit belongs on that
     row, recorded the way any Step 4 commit is: through `record-commits.sh`.
     No row exists — a boundary request the analyst raises has no row yet, since the Declined branch
     already notes rows are seeded from the analyst's own returned verdicts — and the commit is
     yours to record: an `extra_commits` entry via `record-extra-commit.sh` (see the State file
     section's `extra_commits` bullet for the mirror rule that governs it). Challenge it like any
     other commit, so its latest challenger entry has to be CONFIRMED before it proceeds and rule
     4's bar on an unverified commit reaching the remote still holds.
     Skip this and a commit in `head_sha..HEAD` landing in neither list fails push-round.sh's
     exact-set check as `PUSH_FAILED detail=unconfirmed commit(s) in push range: <sha>`, before any
     push happens.
   - **Declined** → **stay in the pause**. Do not route the work onward on your own initiative;
     ask the user what to do with it. **This loop has no
     mechanism for closing out, from an arbitrary point in the flow, a row whose work cannot
     happen**, and that is a real gap rather than an omission here. Every close-out path it does
     have is tied to the state of the path that produced it: Step 4's drop-the-fix reads its
     revert set from the row's outstanding `REFUTED` challenger entries and its reply from their
     `failure_scenario`, neither of which exists on this path; a `followup` re-route needs an issue
     `close-round.sh` will actually file, which it will not for a `source: "ci"` row; and every row-level
     close-out at all presumes a row, which an analyst's request predates, since rows are seeded
     from the analyst's own returned verdicts. Guessing past that is what strands a round: a fix
     commit already in local `HEAD` on a row that no longer proceeds is excluded from Step 5's
     pushable stack, and `push-round.sh`'s exact-range check then fails `PUSH_FAILED` before any thread
     is replied to or resolved.
     **`references/closeout-matrix.md` is the fuller catalog of this same shape of gap** —
     every `(source, verdict, row state)` cell this loop's ledger can reach, with one of three
     outcomes for each: a close-out path, an explicit named `PAUSE`, or neither. It closes some of
     them (an ordering contract for the
     double-`REFUTED` drop-the-fix revert; an ordering fix for `external-fix` actions
     that depend on this round's own commits) and names the remaining pause or close path for every
     supported row state.
     **Neither branch writes the decision into the ledger**, on either answer. The nearest field,
     `user_decision`, is reserved for a resolved `defer` — loop-summarizer.md reads any non-null
     value there as one, so a boundary decision recorded that way would be reported as a defer that
     never happened and would inflate the round's `Deferred` count. There is no other field for it,
     and an analyst's request has no row to write to in the first place. The decision belongs in the
     round's note to the user, which is where the pause already puts it.
     **Each role's `tools:`/`disallowedTools:` frontmatter is load-bearing, not decorative** — it is
     what is supposed to keep a leaf from dispatching, editing, or pushing outside its role. Treat
     it as necessary and not sufficient: the declared restriction can fail to bind. A `tools: Bash,
     Read` role can use `Skill` and `Agent` and not touch either granted tool, and a `name:`
     dispatch (rule 1) does not load the agent definition, so its frontmatter does not apply. A
     `disallowedTools` list that does not name `Skill` would permit loading this document, so every
     role declares an allowlist or names `Skill`. Do not infer a cause from a leaf's mis-dispatch
     report: these are the known failure modes, not a closed set. Further defences exist for that
     reason, and none is redundant with the allowlist or with another: the `<SUBAGENT-STOP>` block
     heading this file, which stops a leaf that has already loaded the orchestrator's document, and
     the single-sentence prohibition in each `agents/*.md` body, which is delivered whatever
     `tools:` resolves to. Never remove the allowlist, the `<SUBAGENT-STOP>` block or the per-agent
     prohibition on the grounds that another covers it.
     **Decision: immediate MCP implementation is NO-GO under the current architecture.**
     This also rules it out as the remedy for the observed role substitution, without
     claiming MCP is inherently ineffective. The rule 1 evidence in `references/incidents.md`
     shows that a `name:` dispatch does not load the plugin agent definition, so an MCP-named
     role allowlist is bypassed with the rest of the frontmatter. That evidence is not verified
     on the current supported version: it is evidence, not a permanent Claude Code invariant.

   No MCP server/runtime is added by this decision.

   Step 5's preflight, close checks, and rule 7's terminal re-derivation are
   detective integrity controls for selected false-success and terminal claims. They do not prevent
   arbitrary `Bash`, prove that no unsanctioned operation occurred, or roll back local, GitHub, or
   Git side effects. The substituted or prompt-diverted residual therefore remains explicit.

   Reopen on either new evidence: dispatch substitution is structurally contained, or a concrete
   finite typed MCP operation inventory demonstrates material authority reduction for
   correctly-bound roles while explicitly accepting or containing the unbound residual. Reopening
   requires updating the decision ratchet and fresh security/design review. Until then, the
   contract test rejects active Copilot MCP declarations or grants; it makes no claim about dormant
   components elsewhere.

6. **Return to the user only at the defined pause points.** Everything else proceeds
   automatically. Between rounds, post a one-line progress note so the user can interrupt.
7. **A subagent that's finished but silent still has its deliverable — collect it, never
   blind-redispatch.** When a dispatched agent goes idle without its
   final message reaching you, its result already exists in its transcript/task output; read that
   back instead of re-dispatching, which pays the whole discovery cost again for nothing — and
   never treat the silence itself as `NO_NEW_REVIEW`/quiet. Before any **terminal** decision that
   hangs on a single subagent-reported fact (the quiet-window → termination gate, a
   zero-comments → empty-verdict path, `NO_NEW_REVIEW` itself, and the clean sweep + green
   CI read that the same gate rests on), independently re-derive that fact
   yourself with the bundled scripts (`MAX_POLLS=1 poll-reviews.sh` / `check-copilot-run.sh` /
   `review-comments.sh`, plus `ci-gate.sh` and `sweep-threads.sh --read-only` at the termination
   gate — see Step 6) rather than trusting the report as-is — a watch result can falsely say that
   there are no new comments when some exist. Subagent reports are inputs, not verified outputs.
8. **Dispatch briefs carry the paid-for context, not a summary of it.** A brief that hands a leaf
   agent a compressed postcard instead of the facts already established (a ledger row's
   `rationale`/`evidence`/`fix_hint`, exact `path:line`, the relevant excerpt) forces it to
   re-read the same files at its own price — a duplicated cost, not an avoided one (measured on
   large read-dominated tasks: across ~1.81B tokens of real usage, editing was only ~9% of spend
   and a frontier-plans/cheap-executes split whose brief compressed its own exploration ran **14%
   more expensive**, because the executor re-read what the brief only summarized). **Scope note:**
   those numbers hold for large tasks where reading dominates; in this loop's typical micro-rounds
   (a handful of small fixes each), dispatch ceremony — not re-reading — is the main cost, and
   live A/B measurement showed the cost argument does not transfer to that regime. This rule's
   value here is **determinism**: a leaf agent applying carried, already-verified facts doesn't
   re-derive them differently and drift — not a dollar-savings claim. Every
   dispatch prompt below should carry these fields verbatim, not a paraphrase. **Exemption, not an
   oversight**: `review-challenger` and any verifier role deliberately re-read fresh, uncontaminated
   by **your** framing of the fix — that independence is the point of adversarial verification,
   never thin it for token savings: the challenger is the only party in the loop that did not author
   them. Don't let a
   future edit "optimize" this exemption away.
9. **Every text the loop composes is ASD-STE100 English.** `references/writing-style.md` holds the
   rules, the writers and fields they cover, your own included, and what stays as it is.

## Roles

Observation is `scripts/watch-review.sh` and round close is `scripts/close-round.sh`, each run as
a background Bash task; neither is a role. Each prints its result and exits (see Steps 1 and 5).

| Agent (`copilot-tools:…`) | Model/effort | Does                                                                                                     | Returns                                                                                                                                                        |
| ------------------------- | ------------ | -------------------------------------------------------------------------------------------------------- | -------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| `review-analyst`          | sonnet/medium | verify every comment (APIs, security, DRY, doc lenses)                                                   | JSON verdicts: `accept` \| `refine` \| `push-back` \| `defer` \| `followup` \| `external-fix` — a ledger row can also carry `ci-fix`, see below                 |
| `review-challenger`       | opus/medium  | adversarially verify the fixes (regressions, boundaries, security, doc rot) — every round, no exemptions | per-commit `CONFIRMED` \| `REFUTED`                                                                                                                            |
| `loop-summarizer`         | sonnet/low   | end-of-loop user-facing report                                                                           | markdown report                                                                                                                                                |

**A ledger row can carry every analyst verdict plus `ci-fix`**. `ci-fix` is a verdict that no
analyst returns — you manufacture it yourself for a CI-fix sub-round, and
`seed-round.sh` validates it like any other. Keep the two sets apart; merging them hides the
orchestrator-synthetic row shape: a `source: "ci"` row carrying `verdict: "ci-fix"` has its own
close-out path, its own exclusion from the summarizer's by-source counts, and its own dispatch
mode. `references/closeout-matrix.md` §1.2 is where the split is set out in full; the
`(source × verdict)` pairs it lists are machine-checked against what the scripts accept, so a new
verdict forces that matrix to grow. This sentence is the part that is not.

## The loop

```
        ┌──────────────────────────────────────────────────────────────┐
        ▼                                                              │
  watch-review.sh (background) ── NO_NEW_REVIEW ──► termination gate ──┼─► loop-summarizer ─► user
        │ NEW_REVIEWS                                                  │
        ▼                                                              │
  review-analyst ── any "defer" ──► PAUSE: user decides ──┐            │
        │ accept/refine        │ push-back                 │            │
        ▼                      │                           ▼            │
  YOU: fix + commit, no push    │        ◄────────────── user's picks   │
        │                      │                                        │
        ▼    REFUTED (1st: you rework; 2nd: PAUSE)                      │
  review-challenger ─────────────────────────────►                      │
        │ all rows proceed      │ (no commit, no challenge)             │
        ▼                       ▼                                       │
  close-round.sh (background: push → reply → resolve → sweep → CI)     │
        ├─ CI_FAILING simple ──► YOU: fix (then challenger, close)      │
        ├─ CI_FAILING complex ──► PAUSE: user decides                   │
        └─ ROUND_CLOSED ────────────────────────────────────────────────┘
```

One pass per review round, covering Copilot **and** github-advanced-security reviews alike.
After a push, observe the ruleset-triggered review. A no-push round goes directly through
reply/resolve, sweep, CI, and the termination gate.

## State file

Resolve the path once per session — never hardcode a literal `.git/…` glob, since a worktree
checkout's git-dir lives elsewhere:

```bash
state_file=$(git -C <target-repo> rev-parse --path-format=absolute --git-path copilot-review-loop-<pr>.json)
```

In a plain checkout this resolves to `<target-repo>/.git/copilot-review-loop-<pr>.json`. In a
**worktree** it resolves to `<main-repo>/.git/worktrees/<worktree-name>/copilot-review-loop-<pr>.json`
— that's desirable (each worktree gets its own state file, so parallel rounds on different
branches never collide), not a bug; don't "fix" it back to a shared path. Repo-local either way,
never committed.

```json
{
  "schema": 4,
  "owner": "…",
  "repo": "…",
  "pr": 0,
  "baseline": 0,
  "round": 1,
  "phase": "watching",
  "…": "…"
}
```

That is a shape sketch, not the schema — see below for the real one.

### Monitor phase

`phase: "watching"` means `watch-review.sh` is observing the automatic review for `head_sha`. After a
verified push, call `record-monitor-conclusion.sh <state-file> watching` before running it; round-zero
initialization installs the same state for an already-running PR-open review. A resume re-runs
the script with the same `baseline`, `head_sha`, and optional `run_id`.

### The schema is authoritative

**The schema is authoritative.** `references/state.schema.json` (JSON Schema, draft 2020-12) is
the single source of truth for every field's shape and semantics: what each field is for, which
values are legal, and what a reader/writer may assume about it lives in that field's own
`description`, not in prose here. `references/writer-registry.md` is the companion table — for
every field, which script (if any) owns writing it, the code path in that script that does the
write, and any other writer of the same field.
`scripts/validate-state.sh` checks a state file against a **hand-maintained jq reimplementation**
of the schema — not the schema itself, which nothing evaluates at runtime — plus the
cross-field invariants a JSON Schema alone cannot express: ledger/`extra_commits` sha disjointness
checked in both directions, per-round row consistency, `phase` restricted to its documented values. Read a green run as "the predicates in that script accept this file", not as "the schema
would": the two can drift, and the script's own header says which constraints it does and does not
reimplement. `scripts/tests/writer-registry-contract.bats` pins the mechanically-checkable part of
this: direct `.field = ...` mutations, the canonical reply flag write in `reply-resolve.sh`, and registry rows for properties in the top-level, `ledgerRow`,
`extraCommitEntry`, and `processedReviewsEntry` containers. Construction-only writes remain
hand-verified in the registry rather than inferred from general
shell and jq text. **Nothing machine-compares the
schema's DESCRIPTIONS, or `validate-state.sh`'s predicates, against anything.** That drift is
exactly what the paragraph above warns about, and it is caught by review, not by a test — claiming
otherwise would tell a reader not to look.

The registry names `record-issue-url.sh` as `issue_url`'s sole writer; `reply-round.sh` reaches it
through `ensure-followup-issue.sh`. It also records
that both `record-extra-commit.sh` and `record-commits.sh` enforce the ownership boundary. In
particular, `user_decision` is reserved for a resolved defer; an accepted challenger risk uses
`risk_override`, and an `extra_commits` rework records its lineage through `supersedes`.

One derivation rule stays here as prose rather than moving into the schema, because it is control
flow several other sections depend on by name, not a field's shape.

### The proceeds derivation

Comment-level status is **derived**, not stored directly, from `commits` (history-preserving, so a
superseded commit's `REFUTED` entry never disappears) together with `challenger`: a comment **proceeds** when the latest
challenger entry for the row's last, latest-descendant commit is
`CONFIRMED`. Any earlier `REFUTED` entries are superseded history, not a block. **Do not** instead
check "every distinct commit sha `CONFIRMED`" — that deadlocks forever: a rework's entire point is
that its new commit supersedes the `REFUTED` one it replaces, and in a history-preserving array that
`REFUTED` entry never goes away, so a "must all be `CONFIRMED`" rule would see it as permanently
outstanding and never let the comment proceed. Sanity check on one chain: a comment addressed by `a94305d` (`REFUTED`), reworked into `54f19f6` (`CONFIRMED`) —
`commits = [a94305d, 54f19f6]`; the most recent entry (`54f19f6`) is `CONFIRMED`, so the comment
proceeds, and `a94305d`'s `REFUTED` entry stays in the array purely as history for the summarizer.

This paragraph is **the proceeds derivation**, and it is the only place that states it. These
sites name it and stop there, none restating the predicate: `rule4` (operating rule 4), `step5`
(Step 5's push-required line) and `step5-stack` (Step 5's pushable-stack rule). Those names are
the ones role-boundary-contract.bats iterates, and it checks this list against them — a site added
or renamed on one side and not the other is the drift this whole arrangement exists to prevent,
one level up.

That is not a style preference. Sites that restate the predicate drift into the same error
together — "push only once every commit in the stack is `CONFIRMED`", which with preserved
superseded history can never be true of a reworked row. Copies are things to keep true; one
definition and its references are one. If you find yourself
explaining the predicate at a call site, the explanation belongs here instead.

What this arrangement does **not** do is stop someone adding a fresh contradicting sentence beside
a reference that stays correct. Textual checks repeatedly missed that contradiction;
`role-boundary-contract.bats` documents the failed approaches — and the thing that did catch it was
review.
Removing the copies is what shrinks the surface review has to cover.

### On skill entry: validate an existing state file

**On skill entry, check whether the state file already exists.** If it does, **validate it before
trusting anything in it**, then resume from its `phase` and `ledger` instead of starting a new round:

```bash
bash <skill-dir>/scripts/validate-state.sh <state-file> <repo-path>
```

Resume is the one moment this loop acts on a state file it did not just write itself, so it is where
a torn or hand-edited one costs the most — every later step reads `phase` and the ledger as fact.
Route on the token, and note the first two are not the same thing:

- **`STATE_VALID schema=4`** → proceed with the resume below.
- **`STATE_INCOMPATIBLE schema=<n> expected=4 action=delete-state-and-re-enter`** → PAUSE and ask
  the user to delete this PR's live state file, then re-enter the loop. No script migrates a state
  file across schema versions. Deletion loses round numbering, no-progress streak, and ledger
  reporting history; `init-round.sh` reconstructs current review and unresolved-thread work from
  GitHub. Do not classify this as corrupt JSON or repair it in place.
- **`STATE_INVALID detail=…`** (one line per violation) → **this is the promise boundary's first
  by-design-unsupported case, detected mechanically.** PAUSE with the state
  dump that section requires, quoting the violation lines as the "one-line description of what
  looked wrong". Do not repair the file and do not resume past it: a state file that violates the
  schema is outside what the resume matrix promises to recover, and guessing which field was meant
  is how a wrong `phase` gets a round sealed on it.
- **`VALIDATE_ERROR=…`** → operating rule 3's shape, applied to a read of the loop's own state: the
  validator could not tell you whether the file is good. It is never "valid" and never "invalid".
  Diagnose (`jq` present, file readable, path resolved through `git rev-parse --path-format=absolute
--git-path`) and re-run, or surface it.

Read a green run for what it is — the script's own header is explicit that its predicates are a
hand-maintained subset of `references/state.schema.json`, not an evaluation of it, so `STATE_VALID`
means "nothing this script checks is wrong", not "the schema would accept this".

### Interrupted close

`phase` changes only when `close-phase.sh` installs it, the last state write of `close-round.sh`.
A crash before that install leaves `phase` unchanged: run `close-round.sh` again with the same
mode. A crash after it leaves the terminal `phase`: `"round-closed"` skips to Step 6 (resume
check 7), and any other terminal `phase` follows its row in the resume matrix.
A rerun with the same mode is safe in both cases: every stage is idempotent, so partial GitHub or
ledger work is reused, not repeated. `CLOSE_ROUND_ERROR code=locked detail=<lock path>`
means another close holds the lock: wait for it. A lock with no running `close-round.sh` is left by
SIGKILL or a crash: remove it with `rmdir <lock path>`, then run the close again.

### The round-zero check

When no state file exists, canonicalize the repository and run:

```bash
bash <skill-dir>/scripts/canonical-repo.sh <owner> <repo>
(cd <repo-path> && bash <skill-dir>/scripts/init-round.sh \
  <canonical-owner> <canonical-repo> <PR#> <head-branch>)
```

`init-round.sh` first reads `repos/<owner>/<repo>/rules/branches/<encoded-branch>`. GitHub returns
only active effective rules that apply to that branch. At least one returned rule must have
`type="copilot_code_review"` and `parameters.review_on_push=true`. `INIT_ERROR` with
`AUTOMATIC_REVIEW_REQUIRED` is a loud pause: enable the repository or organization ruleset, grant
rules read access, and retry. Never continue in a degraded or manual-request mode.

- **`INIT_PENDING_REVIEW baseline=<n> head_sha=<sha> reviews=<ids>`** — run
  `create-state.sh <repo-path> <state-file> <canonical-owner> <canonical-repo> <PR#> pending <n> <sha>`:
  it writes round-1 state with `head_sha`/`session_head`/`loop_start_head` set to current `HEAD`,
  `run_id: null`, `phase: "review-received"`, and empty ledger/processed arrays. Hydrate exactly
  those review IDs and go directly to Step 2. This includes a current-head review, approving or
  commented, with no
  inline comments.
- **`INIT_WAITING_REVIEW baseline=<n> head_sha=<sha> run_id=<id> status=<status>`** — run
  `create-state.sh <repo-path> <state-file> <canonical-owner> <canonical-repo> <PR#> waiting <n> <sha> <id>`:
  it writes the same base state with `phase: "watching"` and that `run_id`. Then run
  `watch-review.sh`.
- **`INIT_ERROR=…`** — stop. In particular, a valid ruleset with no current-head review or run by
  the end of the appearance window is never a clean result.

For an existing unseeded state, `phase="watching"` re-runs `watch-review.sh` with persisted `baseline`,
`head_sha`, and `run_id`. `phase="review-received"` rehydrates current-head IDs with
`poll-reviews.sh ... <baseline> <head_sha>`. `phase="quiet"` enters Step 6. `phase="error"` routes
on `error_detail`: diagnose `POLL_ERROR`/`RUN_FAILED`, or ask whether to continue waiting after
`WATCH_TIMEOUT`; any continued watch remains observe-only.

### Resuming a seeded round: detect work across both stores

Enter this seeded-union section only when `phase` is `"review-received"` or `"fixed"`. For
`"round-closed"`, skip to Step 6 (check 7 below). For `"watching"`, `"quiet"`, `"error"`, or
`"ci-failed"`, route directly by the promise-boundary matrix before evaluating union
reconciliation or any ledger/extra work check.

Once the current round's `processed_reviews` entry exists, the authoritative work set is the union
of `ledger` rows and `extra_commits`, not ledger rows alone. Do not take the zero-current-round-ledger
empty-verdict shortcut yet: `record-extra-commit.sh` deliberately does not change `phase`, so a
comment-less commit may coexist with zero rows under either lagging `phase="review-received"` or
`phase="fixed"`.

Evaluate the ordered checks below against that union. An unresolved current-round `defer` remains
the first decision. Then reconcile every commit in `session_head..HEAD` against all
`ledger[].commits` and `extra_commits[].sha`. Preserve check 2's subject-based
zero/one/many attribution for a row-backed commit. After those matches are recorded, **PAUSE** on
any commit still absent from both stores, name its sha and subject, and have the user classify it:

- A ledger-backed commit missed by subject matching → collect its target current-round `comment_id`
  values, record it only through `record-commits.sh`, then resume at that row's challenger step.
- A comment-less commit produced by this round → collect its required durable `reason` and optional
  `supersedes`, record it only through `record-extra-commit.sh`, then resume at extra-entry routing.
- A commit outside this round or not safely attributable → remain **PAUSED** for checkout/history
  reconciliation. Never silently exclude it from the exact push range, invent a persisted exclusion
  marker, or hand-write loop state.

The empty-verdict recovery is legal only when all of those checks find genuinely no work:
zero current-round ledger rows, no current-round `extra_commits`, and no unattributed commit in
`session_head..HEAD`. First run `review-overview.sh <owner> <repo> <pr> <head_sha> --findings`
(`REVIEW_OVERVIEW_ERROR` is rule 3's shape) and route on the first case that applies:

1. A review in that JSON is in no `processed_reviews` entry of any round → PAUSE (pause point 10)
   with its ids before any state write, as for the gate's `previously_missed_unprocessed`.
2. A review in that JSON is in this round's `processed_reviews` entry → Step 6's
   `previously_missed` route seeded this round, and the round has no fix commit.
   Dispatch the analyst again with that JSON as `OVERVIEW_FINDINGS` and continue that route; do not
   seed again or advance the round.
3. Otherwise → re-enter Step 3's exact empty-verdict sequence with
   `evidence_mode=empty-verdict` and `closing_mode=empty-verdict`, then route through Step 5 and
   enter Step 6.

Any seeded ledger or extra work instead continues through the checks below.

Evaluate the remaining resume checks in this order — a defer left unresolved blocks the whole
round in Step 3's own flow, so resume must honor the same block before looking at any other work:

1. **Any current-round row with `verdict: "defer"`** → Step 3's PAUSE for this round was never
   resolved, whether the interrupt landed before this session ever presented it or while the
   user's picks were still pending. Re-present the pause exactly as Step 3 describes — the row's
   recorded `rationale`/options, plus a one-line status of the rest of the round — and do not
   invent a default. Do not fall through to checks 2–3 below until the user's picks land: they
   only make sense once every defer in the round has already been converted to
   accept/refine/push-back. Once picked, record it with `record-decision.sh` as Step 3's defer
   bullet says — `verdict` reads `"defer"` only while the row is still genuinely undecided, so a
   resolved defer row simply looks like its effective verdict from here on and falls straight
   through into checks 2–3 below with no separate branch needed.
2. For a current-round row whose `verdict` is `accept`/`refine`/`ci-fix` and whose `commits` array
   is still empty — Step 4 never landed a _recorded_ commit for it, but that
   covers two different situations, not one: the fix never happened or was interrupted before
   `git commit` ever ran, **or** the commit itself landed but the interrupt hit between that commit
   and the separate `record-commits.sh` call (the two are not one atomic operation — see Step 4).
   Naively redoing the fix in the second case
   would produce a second, duplicate commit for a fix that's already sitting in git history. Before
   redoing it, check for exactly this gap: `git -C <repo-path> rev-list <session_head>..HEAD`
   (this round's own `session_head`, not `loop_start_head` — see State file above) and match each
   candidate commit's subject against this row's `fix_hint` / the Conventional-Commit subject
   you'd expect it to produce.
   - **Zero matches** → nothing was ever committed for this row; resume by re-entering Step 4 for
     just that row, reconstructed entirely from the ledger's own
     `verdict`/`rationale`/`fix_hint`/`user_decision`: no need to re-run the analyst or rebuild the
     CI-fix packet from a CI log, the row already carries everything Step 4 originally received.
     `user_decision` is in that list for the one shape where the rest is not enough — a row the
     pause-point-1 pick moved out of `defer` has no `fix_hint`, and a resumed session has no
     recollection of which option the user chose.
   - **Exactly one match** → the commit landed but its ledger write never did. Backfill it through
     the same script Step 4 itself calls — never a hand-append, and build the payload with
     `jq -n --arg`, never string interpolation: a subject containing a quote, a backslash, or a `%`
     breaks or silently mangles it:

     ```bash
     jq -n --arg sha "<the matched sha>" \
           --arg subject "<its commit subject>" \
           --arg cid "<the comment_id of this row>" \
           '[{sha: $sha, subject: $subject, comment_ids: [$cid]}]' \
       | bash <skill-dir>/scripts/record-commits.sh <repo-path> <state-file>
     ```

     This buys what a hand-append would not: full-sha normalization, the state-shape guard, idempotency if this resume check fires again, and the `phase = "fixed"` write — exactly
     the value the interrupted call would have landed. `<repo-path>` is the same one
     this check's `git -C <repo-path> rev-list <session_head>..HEAD` reconciliation already used.
     On `COMMITS_ERROR`, do not hand-patch
     the state file yourself — pause per the promise boundary (see rule 2). Once recorded, proceed
     straight to Step 4's challenger dispatch for that commit instead of redoing the fix.

   - **More than one match (ambiguous)** → don't guess which commit, if any, belongs to this row —
     **PAUSE** and show the user the candidate commits, this row's `fix_hint`, and ask which (if
     any) to record before continuing. Once the user picks (or picks none), the recording goes
     through that same `record-commits.sh` call above, never a hand-append — a pause over which
     commit to record is not license to skip the script once the pick is made.
3. For a current-round row whose `verdict` is `push-back` and whose `reply_posted` flag is not yet `true` — by design a push-back row never gets a `commits` array (there is nothing to
   fix), so it never matches check 2 above, and check 2 alone would leave it resumable by neither
   path forever. A pending push-back resumes through a fresh full-close dispatch whose fixed
   `reply-round.sh` wrapper re-derives the complete current-round work from validated state; other
   rows may still contribute the pushable stack, and no row or draft input comes from the caller.

   A current-round `followup` row with no posted reply resumes through a full close, which
   creates or reuses the issue, records `issue_url`, posts the reply, and resolves the published
   thread. A replied but unresolved row falls through to check 5.

   A current-round `external-fix` row with no `external_ref` remains pending the orchestrator action.
   Once `external_ref` exists, a row without a posted reply resumes through a full close, which
   appends the external reference, posts the reply, and resolves the published thread. A replied but
   unresolved row falls through to check 5.

4. For a row with `commits`, the `challenger`
   array tells you exactly where it left off: no entries yet for any of the row's commits →
   dispatch the challenger for them; the row's last, latest-descendant commit has no entry yet → dispatch
   the challenger against just that commit; **that commit's latest entry is `SKIPPED`** (only on a
   state file old enough to predate the challenge gate's removal — see State file above) → the
   commit was never challenged, so dispatch the challenger against it exactly as for a commit with
   no entry at all, and let the returned `CONFIRMED` supersede it; that commit's latest entry is
   `REFUTED`
   and it's the row's _only_ unsuperseded `REFUTED` entry → the rework is in flight, resume by
   redoing that fix yourself (Step 4); two or more unsuperseded `REFUTED` entries → this comment
   already hit the double-`REFUTED` pause, resume by re-presenting it to the user with every
   outstanding failure scenario rather than silently retrying;
   the row's last, latest-descendant commit's latest entry is `CONFIRMED` → run the same pre-Step-5
   stale-draft comparison and `update-reply-draft.sh` write as the uninterrupted path, then proceed
   to Step 5.

   Apply the same durable routing to every current-round `extra_commits` entry before checks 5–7 or
   any phase-only advance. No challenger entry for its sha → dispatch the challenger with that sha
   and the persisted `reason`, with no comment ids. An unresolved REFUTED leaf is an entry with no
   successor whose `supersedes` points to it and whose own latest challenger verdict is `REFUTED`.
   For each such leaf independently, count consecutive REFUTED entries from the leaf backward through
   its predecessor (`supersedes`) lineage, stopping before the first `CONFIRMED` entry or at the chain
   root. Depth one → re-enter Step 4, make that leaf's rework as a separate commit from the persisted
   `failure_scenario`, record it as a new extra entry whose `supersedes` names the leaf, then
   challenge it. Depth two or more → invoke the existing double-`REFUTED` **PAUSE** and options
   instead of automatically making a third attempt. An ancestor with any successor is never routed
   separately as a leaf; fork leaves remain independent. Own latest `CONFIRMED`, or a valid
   supersedes chain reaching a latest `CONFIRMED`, proceeds. If current-round extras exist and every
   unresolved ledger/extra check has cleared, resume the **full Step 5 close** using
   `pushable-stack.sh`; never downgrade that crash state to verification-only. An already-landed
   push naturally yields an empty pending stack, and `push-round.sh` verifies durable
   `push_base`/`push_stack` as usual.

5. If every current-round row and extra entry has cleared checks 1–4 above — no unresolved defer, no
   un-recorded commit, no un-replied push-back, no outstanding challenger step — but at least one
   published-comment row shows
   `reply_posted` `true` and `resolved` not yet `true` → the push/reply pass for this round landed
   but the interrupt hit before it finished resolving every thread it replied to. Resume with a
   `verification-only` close (Step 5): there's nothing left to push or reply to, and its sweep
   carries a "did I forget one" recovery that resolves exactly a replied-but-unresolved thread
   (`reply_posted` `true`, `resolved` not yet `true`, last comment authored by this identity). Its
   clean-sweep backfill then sets `resolved` on exactly the rows this check matches, so a further
   crash and resume of the same round does not re-fire this check against threads already resolved
   on GitHub.
6. If every such row is fully replied **and** resolved, but the state file's `phase` is not yet
   `"round-closed"` → the reply/resolve pass completed but the interrupt landed before the round's
   terminal phase was written: the close never finished its sweep and CI gate, or it did but the
   interrupt hit before its `close-phase.sh` call landed. Resume with a `verification-only` close
   (Step 5) and route its result exactly as Step 5 does.
7. If the state file's `phase` is already `"round-closed"` for the current round →
   the round already closed in full. `close-phase.sh` writes `"round-closed"` only on a verified
   `ROUND_CLOSED`, which `close-round.sh` reaches only after its entire push → reply → resolve →
   sweep → CI-gate sequence, so this state already implies every row was replied, resolved, and
   gated green. What's missing is only the orchestrator-side tail: Step 6's `baseline` advance and
   guard poll. Skip straight to Step 6 — do not close this round again.

Delete the file when the loop terminates cleanly.

## Promise boundary — what resume guarantees, and what it doesn't

The resume logic above (State file, "on skill entry, check whether the state file already exists"
onward) is a real promise, not an aspiration, but it is a **bounded** one: it promises recovery for
every `phase` value this schema actually writes, from a clean crash between two of the documented
writes. It does not promise recovery from arbitrary corruption or from configurations this loop was
never built to touch. The matrix below is the promise; the boundary statement after it is the
refusal — both exist so a future review comment can't turn "the loop didn't survive an exotic
failure" into an open-ended hardening request.

| `phase`             | Authoritative on crash                                                                                                                                                                                                                         | Re-entry point                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                           |
| ------------------- | ---------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- | -------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| `"watching"`        | `baseline`, exact `head_sha`, and optional current-head `run_id`                                                                                                                                                                               | Re-run `watch-review.sh` (Step 1).                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                       |
| `"review-received"` | `baseline`, still un-advanced; once seeded, authoritative work is the union of the ledger and `extra_commits`                                                                                                                                  | With no `processed_reviews` entry, re-poll and enter Step 2 as above. Once seeded, run union commit reconciliation and the ledger/extra resume checks: `record-extra-commit.sh` does not change phase, so an extra-only crash may legitimately retain `review-received`. Only a genuine zero-ledger, zero-extra, zero-unattributed-work state takes the empty-verdict route.                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                             |
| `"quiet"`           | The script's evidenced quiet window                                                                                                                                                                                             | Go straight to Step 6's termination gate — but still via a **fresh** verification-only close, never a stale one (see Step 6).                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                   |
| `"error"`           | `error_detail`, `head_sha`, and optional `run_id`                                                                                                                                                                                              | Diagnose and resume observation; never request a review.                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                 |
| `"fixed"`           | The union of ledger `commits`/`challenger` state and top-level `extra_commits` (including each entry's challenger history and `supersedes` link), not this lagging phase marker                                                                | Run union reconciliation first. Row-backed work follows checks 2/4; an unchallenged extra is challenged from its persisted `reason`, an unresolved REFUTED extra re-enters Step 4 from its persisted `failure_scenario`, and proceeding extras require the full Step 5 close. If all work already closed before `close-phase.sh` landed, checks 5–6 still recover with a fresh verification-only close.                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                  |
| `"ci-failed"` | Ledger work. | Resume any seeded CI-fix work through Step 4. Otherwise run a verification-only close (`empty-verdict` on the empty-verdict path) and route its result through Step 5. |

**Followup durability boundary.** The recorder validates owner-only sibling snapshots and installs
`issue_url` through `lib.sh`'s atomic helpers. Pre-install interruption
preserves original bytes and removes owned temporaries; installed candidate identity determines
success even when `mv` receives a signal. Caller traps are restored. This is ordinary old-or-new
replacement, not fsync/power-loss durability, locking, hostile-directory protection, or concurrent
writer support. `FOLLOWUP_ERROR` stops the close before reply, sweep, and CI. A later close
recovers the exact final-line marker across all issue pages; malformed matches fail before creation.

**Outside this matrix is by-design unsupported.** On encountering any of the following, the loop
**PAUSES with a state dump** — the full state file plus a one-line description of what looked
wrong — rather than promising recovery:

- A state file whose `phase` is not one of the documented values above, or that fails to parse as valid
  JSON — a mid-write torn state beyond the documented fields, not a value this schema ever writes.
- A crash window narrower than one phase transition, beyond the explicit commit-before-recorder
  reconciliation and the ledger/extra resume checks above.
- Concurrent processes or orchestrators writing the same state file. This contract assumes one
  orchestrator per worktree/state file; atomic rename prevents torn files but is not a lock,
  compare-and-swap, or concurrent-writer safety claim.
- A remote or host configuration beyond github.com's standard HTTPS/SSH forms: a fork-head PR
  (already out of scope for this loop's automated push by design — see `push-round.sh`'s check
  and README.md's 相容性 section) is the precedent this
  boundary generalizes; that stance stopped generating repeat review comments once it was written
  down, which is exactly the outcome this section exists to reproduce for every other edge case
  below. The same applies to a GitLab mirror, a self-hosted GHES instance, or any push remote that
  isn't `github.com` itself (see `push-round.sh`'s remote check).
- A review thread whose comment history exceeds even `thread-map.sh`'s truncation top-up —
  reported as `SWEEP_INCOMPLETE`/`REPLY_RESOLVE_ERROR`, never
  guessed past.

**Future review comments demanding resilience beyond this matrix get analyst verdict `push-back`**
(citing this section directly) **or `followup`** (see the ledger schema above) — never silent scope
expansion of the resume contract itself. This is the same discipline the fork-PR precedent already
established; this section exists so it doesn't have to be independently re-litigated per edge case.

## Step 1 — Observe the automatic review

Run `watch-review.sh` only after PR creation or after `push-round.sh` reports `PUSHED` or
`ALREADY_PUSHED`. After either push result, run
`record-monitor-conclusion.sh <state-file> watching`; this sets `phase="watching"` and clears the
previous run ID. The state then contains the immutable review cutoff in `baseline` and the exact
pushed `head_sha`.

```
Bash(command: "bash <skill-dir>/scripts/watch-review.sh <repo-path> <owner> <repo> <pr> <state-file>",
     run_in_background: true, description: "observe PR review round")
```

Route on its output when the task exits; the header of `scripts/watch-review.sh` holds the output
and exit-code contract. It never requests a review. It discovers the
`Running Copilot Code Review` run by current `head_sha`, persists its ID, and waits for a new
review ID whose `commit_id` is that same head. Current-head Copilot review evidence is required;
GHAS reviews are preserved in the packet but do not satisfy that requirement alone. Run failure,
timeout, API errors, and a missing run/review after the appearance window all fail loudly.

- **`NEW_REVIEWS=[…]`** → Step 2.
- **`NO_NEW_REVIEW evidence=completed-current-head-run`** → Step 6.
- **`POLL_ERROR=…` / `RUN_FAILED …`** → diagnose and retry observation; never request manually.
- **`WATCH_TIMEOUT …`** → ask whether to continue waiting or abandon the round.

If Step 3/4 produces no commit to push — including push-back-only and followup-only rounds — do not
run `watch-review.sh`. Continue directly through reply/resolve, sweep, CI, and the termination gate.
A same-head automatic re-review is neither expected nor required.

## Step 2 — Analyze: dispatch the analyst

Ingest only GitHub-published Copilot inline review comments and GitHub Advanced Security findings.
Build every packet from `review-comments.sh`; do not fetch or parse review bodies for findings.
Previously missed findings, which have no inline thread, reach the analyst only through Step 6.
All entry paths—the watch script, guard poll, and resume—use this same packet contract.

Forward the packet verbatim — **append the convergence-metric directive** ("prefer `followup` for
anything that is not core-correctness/security/observed-live") to the prompt when Step 6's trigger
rule fired at the close of the previous round; omit it otherwise:

```
Agent(subagent_type: "copilot-tools:review-analyst",
      description: "verify review comments",
      prompt: "<skill-dir>=<abs path> repo-path=<abs checkout path> owner=<o> repo=<r> pr=<N>
               state-file=<abs path, resolved via git rev-parse --path-format=absolute --git-path as above>
               PACKET: <the NEW_REVIEWS json>
               [prefer `followup` for anything that is not core-correctness/security/observed-live]  # only when Step 6's trigger fired last round
               Verify every comment and return the verdict array.")
```

It returns one verdict per comment: `accept` / `refine` (valid but needs adjustment) /
`push-back` (wrong — with cited evidence and a reply draft) / `defer` (a genuine judgment call
— with options and trade-offs) / `followup` (valid and worth doing, but not critical to merging
this PR — with an `issue_draft` for Step 5 to file later; see State file above for the exact
calibration) / `external-fix` (valid, but the remedy lies outside the repo's file surface — with
an `external_action` addressed to you, the orchestrator, and no `fix_hint`; see State file above).

**Seed the round with the bundled script, which enforces this packet contract.** Write the packet and the analyst's verdict array to files (both are untrusted,
review-derived JSON — never interpolate either onto a command line), then:

```bash
bash <skill-dir>/scripts/seed-round.sh <state-file> <round> <packet-file> <verdicts-file>
```

It seeds one ledger row per verdict with `comment_id`, `review_id`, `round`, `source`, `verdict`,
`rationale`, `evidence`, `reply_draft`, `fix_hint`, `issue_draft`, `issue_reuse_url` exactly as the
analyst returned them, plus this round's `processed_reviews` entry (`round`, `review_ids` from
**every** review id in the packet, and `new_comment_count`). Both writes are **idempotent on
resume**, the same rule as before: a row already present for this round's `comment_id` is left
untouched rather than re-seeded (which would clobber fields a downstream agent may already have
filled in), an existing `processed_reviews` entry has this packet's review ids unioned into it
instead of gaining a duplicate, and `new_comment_count` is recomputed from the round's full row set
rather than added to a stale number.

`source` is derived by the script, not passed in, with one narrow exception gated by the third
(`comment_id` of the form `ci-check-<check_run_id>` with `verdict: "ci-fix"`) keeps the `"ci"` it
declared; otherwise the comment's `review_id` is joined to that review's author login read from
GitHub (`gh api .../pulls/<pr>/reviews/<id> --jq .user.login`, once per review) and canonicalized
case-insensitively against the same two patterns `poll-reviews.sh`'s own `bot_re` matches. Not the
packet's own `user`: a packet that kept a real GHAS review's id and comments while relabelling that
field seeded them as `"copilot"`, past this very check, because the field being checked was the
field being doubted. A packet `user` that disagrees with the API is refused rather than corrected. An unrecognized login is `SEED_ERROR`, deliberately — a differently-named code-scanning app
is exactly the case that would otherwise be silently mislabelled, and the pitfalls section below
says to widen the filter before trusting the loop rather than guess here.

**`seed-round.sh` enforces the packet contract before writing:**

- Required fields and types are checked per verdict.
- Verdict IDs exactly match packet comment IDs, without duplicates.
- Review IDs are unique, and each verdict names the review that carries its comment.
- Review-scoped GitHub comment reads must match the packet in both directions.
- Reviewer identity comes from GitHub and must match the packet claim; it derives `copilot` or
  `ghas`.
- `source: "ci"` and `verdict: "ci-fix"` are legal only together on `ci-check-<check-run-id>`.
- Published comment IDs are positive decimals; CI IDs use the canonical synthetic form.

On `SEED_ERROR=…` for any validation, do not hand-patch the state file: message the **same**
analyst agent for exactly the missing field(s) or the missing/spurious row(s) — it retains context,
so a targeted supplement is cheap — backfill its response into the verdicts file, and re-run the
script. It is idempotent, so re-running after a partial fix is safe.

Success prints `ROUND_SEEDED round=<n> rows_added=<n> rows_total=<n> reviews=<n>
new_comment_count=<n>`. `rows_added=0` with a non-zero `rows_total` is the normal shape on a resumed
re-entry, not a failure.

## Step 3 — Route verdicts

- **Empty verdict array** (an approving/empty review with no inline comments) → run Step 5's
  `close-round.sh` with mode `empty-verdict` and `no-push`. It runs the sweep and CI gate and skips
  push and reply-round. Route its result exactly as Step 5 does; a CI recheck uses the same mode.

  This round's review ids are already in `processed_reviews`. After a terminal outcome, Step 6's
  Entry B2 runs `close-round-metrics.sh <repo-path> <state-file> <pathspec> ...`, with the same
  contract pathspecs Step 6 names, before the deep termination gate so `baseline` advances
  past the approving review; it does not dispatch a second fresh close.

- **Any `defer`** → **PAUSE.** Present the analyst's options/trade-offs to the user along with
  a one-line status of the rest of the round. Do not invent a default. Continue only with the
  user's picks (which convert each defer into accept/refine/push-back). Record each pick with
  `record-decision.sh <state-file> <comment-id> defer <accept|refine|push-back> "<user-decision>"`.
  It writes `user_decision` and overwrites the row's `verdict` in one install. Give the pick in
  enough words to act on — the verdict word alone does not identify a pick among the options the
  `rationale` laid out, and Step 4 reads that field on such a row. **A pick of `push-back` on a
  threaded row must also carry a non-empty `reply_draft` on stdin**: a deferred row is not required
  to carry one (`seed-round.sh`'s Validation 1 has an empty arm for it) and `reply-resolve.sh` exits
  2 without one, hard-stopping the close's reply step. `references/closeout-matrix.md` §3.6 defines
  the transition set.
- **Any `followup`** → these rows never reach Step 4's fix or challenge at all, regardless of what
  other verdicts appear in the same round — there is nothing to fix and nothing to challenge. They stay
  seeded in the ledger from Step 2 and wait for Step 5, where `reply-round.sh` files the tracking
  issue, replies, and resolves. A round can mix `followup` with
  `accept`/`refine`/`push-back` freely; this bullet only says a `followup` row itself skips Step 4.
- **Any `external-fix`** → these rows also never reach Step 4's fix or challenge — there is no commit
  to produce or verify, only an action for you to perform outside the repo (see State file above).
  **Classify the action before performing it: does its content depend on this round's
  own commits?** An action citing a number, count, or stat this round's own Step 4 work might move
  (a test-suite count, a file count, a diff stat quoted in a PR description) depends on this round's
  commits; an action that names a fixed target instead (a manifest to point at, a policy statement,
  anything the round's own fix cannot move) does not. **A non-depending action still runs now, here
  in Step 3, before moving on** — the original single-point sequence, unchanged for the common case:
  read the row's `external_action`, carry it out yourself (e.g. `gh pr edit` for a PR-description
  fix), and record `external_ref` with
  `record-decision.sh <state-file> <comment-id> external "<short description and URL>"`.
  **A depending action is deferred instead: perform it
  after Step 4, before Step 5** — performing it here would write a figure this round's own fix is
  about to invalidate, and the next Copilot round would flag the same staleness right back. The
  invariant that actually matters either way, and the one to hold onto if this classification ever
  feels ambiguous: **`external_ref` must be recorded before Step 5's reply step runs**
  — the position in this step's own sequence is a default for the common case, not the rule
  itself. See `references/closeout-matrix.md` §4.2 for the full reasoning. **Running that action by
  hand
  is not a rule 2 violation, and checking that it isn't is part of this step** — rule 2 is scoped to
  this loop's own review surface and an `external-fix` remedy is outside it by construction, but
  `external_action` is free text and the test is the surface rather than the tool: before you run
  anything, read the action against rule 2's closing paragraph, and if it names a call against this
  PR's reviews, its threads, the replies or resolves on them, or this loop's state file, do **not**
  run it — that row is a mis-verdict to put back to the analyst, not an action to carry out here.
  Only once that's done do these
  rows stay seeded in the ledger from Step 2 and wait for Step 5, same as `followup`:
  `reply-round.sh` replies with the analyst's `reply_draft` plus a fixed
  `Addressed outside this repo: <external_ref>` line and resolves, once `external_ref` is recorded
  (before that, it refuses the row).
  A round can mix `external-fix` with any other verdict
  freely; this bullet only says an `external-fix` row itself skips Step 4.
- **`accept` / `refine` items exist** → Step 4 (any `followup`/`push-back`/`external-fix` rows in
  the same round still wait for Step 5 as above; Step 4 only ever dispatches the accept/refine
  elements).
- **Only `push-back`/`followup`/`external-fix` items (no `accept`/`refine`)** → skip to Step 5
  (the close files issues, replies and resolves; nothing to fix or push — unless a previous sub-round of this
  round already produced unpushed commits).

## Step 4 — Fix, then challenge

**You do this step yourself, in this session.** Do
not dispatch an agent to stand in for it, and do not treat "the orchestrator is only a router" as
covering this step: rule 1's routing prohibition is about which _role_ handles a dispatch, and this
step has no dispatch.

The inputs are the round's `accept`/`refine` verdict
elements with their `fix_hint`, `rationale`, `evidence` and exact `path:line`, read from the ledger
rows Step 2 seeded, plus `user_decision` on a row the pause-point-1 pick moved out of `defer` — that
row carries no `fix_hint` (`seed-round.sh`'s Validation 1 has an empty arm for a deferred row and
never re-runs after the pick), and `user_decision` is where the chosen option is recorded — not from
your recollection of what the analyst said.

### Preflight — before you edit a single file

```bash
bash <skill-dir>/scripts/fix-preflight.sh <repo-path> <state-file>
```

`PREFLIGHT_OK head_ref=… head_sha=…` → proceed. Run it once per Step 4 entry, including each
re-entry after a rework or a CI-fix sub-round: it is cheap, and the states it catches
(someone pushed, a stray edit, a rebase underneath the checkout) all arise _between_ entries.

`PREFLIGHT_FAILED` comes in two kinds, and the token says which — read `kind=` before anything
else, because the two call for opposite handling:

- **`kind=read`** — a read failed, and nothing about the checkout is being claimed: a missing or
  malformed state file, a repo path that is not a directory, a `gh` call that failed or answered
  unreadably (auth, rate limit, a vanished PR), a `git` read that failed. **Do not touch the
  checkout**: there is nothing to fix there and the branching below does not apply. Diagnose the
  named read, retry it if it is transient, and PAUSE with the detail if it does not clear. A stale
  or corrupt state file is a PAUSE, not a checkout repair.
- **`kind=checkout`** — a blocking checkout-state mismatch: wrong branch, detached HEAD, dirty
  tree, or diverged history. That must be resolved before any fix can land, and the rest of this
  section is about it.

**For `kind=checkout`, whether you may fix it yourself
with a checkout/fast-forward or rebase/reset depends on whether this loop has already produced any
commits** — check before touching the checkout, and check BOTH places one can exist:

1. The state file: `ledger[].commits` across every row,
   `push_stack`, and every top-level `extra_commits[].sha`.
2. The checkout itself: `git -C <repo-path> rev-list <session_head>..HEAD`. A commit lands before
   it is recorded, so this range holds anything a crash between `git commit` and the recorder left
   behind — the very window resume check 2's reconciliation exists to recover from. Reading only
   the state file here says "nothing can be lost" about exactly the commit the state file cannot
   see, and a rebase or reset then rewrites or drops it before check 2 ever runs, so the
   reconciliation that would have found it finds nothing. If this read itself fails, that is a
   `kind=read` situation and not a licence to proceed: PAUSE.

- **No loop commits anywhere yet** (every row's `commits` is empty or absent,
  `push_stack` is empty, `extra_commits` is absent or empty, AND `session_head..HEAD` is empty) —
  nothing this loop has produced can be lost by rewriting history.
  Diagnose and fix the stated cause yourself (check out the PR's head branch, confirm with the
  user before discarding anything that looks like real uncommitted work, rebase/reset onto the PR
  head if history diverged), then re-run `fix-preflight.sh`. Never treat this as a `defer`/PAUSE
  item, and never start editing without first resolving the named cause — working against the same
  broken checkout state just reproduces the same failure one phase later, at Step 5's push.
- **At least one loop commit already exists** (a non-empty `commits` array on any ledger row, a
  non-empty `push_stack`, any `extra_commits` entry at all, or any commit in `session_head..HEAD`)
  — never rebase or reset the checkout yourself. An UNRECORDED commit belongs here too, and is the
  worse case of the two: the state file names nothing to reconcile against, so a rewrite loses it
  with no record that it ever existed. Name it in the pause note along with the recorded shas. Every piece of this loop's tracking keys on immutable commit shas —
  `ledger[].commits`, `challenger` entries, `push_base`/`push_stack`, `extra_commits[].sha` — and
  the never-amend rule below exists precisely so those shas stay valid; a rebase or reset
  would silently rewrite or discard the exact shas the state file already references, orphaning
  every recorded verdict, challenger verdict, and reply against commits that no longer exist.
  Instead: **PAUSE** — present the checkout mismatch to the user with a reconciliation note (the
  shas already recorded in the ledger/`push_stack`/`extra_commits` will need to be re-challenged
  or re-attested against whatever new shas result from resolving the divergence, since the old
  ones may no longer be reachable) and let the user choose how to reconcile before anything
  touches the checkout.

### Implementing the fixes

- **Trust the row.** The ledger's `rationale`/`evidence`/`fix_hint` (and `user_decision` on a picked
  row) already passed the analyst's
  adversarial verification — start from what the row hands you and read only the files the fix
  actually touches; don't re-run the analyst's own exploration or re-verify its claims from
  scratch, that reading was already paid for once. If the evidence doesn't match what's actually in
  the file, that's a new fact, not permission to silently re-explore — **STOP** and treat it as the
  architecture fork below.
- **Keep changes minimal.** Don't refactor surrounding code "while you're there" unless that's part
  of the `fix_hint`. Where the analyst's doc/comment lens flagged drift, update the named
  doc/comment in the **same commit** as the code change — not a follow-up.
- **Smoke-test where feasible.** Bash one-liners, regex validations and parsing tweaks can be
  tested locally before committing (write a small `/tmp/test-*.sh` and run it). Catch the bugs that
  would otherwise become the next review round.
- **If the fix IS a doc snippet** — text in a skill, a runbook, a README — that snippet _is_ the
  code, and smoke-testing it before commit is **mandatory, not "where feasible"**, with one split
  by blast radius: a **read-only or idempotent** command (a `gh api` GET, `jq`/`grep` parsing, a
  query) still gets copied out of the file and run live, in the same shell a user would run it in —
  "looks plausible" is not verification: `gh api --paginate --slurp … --jq '…'` reads
  plausibly, and `gh` rejects it outright (`the --slurp option is not supported with --jq or
  --template`). An **externally-mutating** command (a deploy,
  `kubectl delete`/`apply`, a registry push, `gh issue create`, a DB write) is never executed live
  with the operator's real credentials — validate it instead without side effects: `--help`, a
  `--dry-run`/`--client`/`-o yaml` preview, or a syntax/parse check (`bash -n`, a parser
  invocation) confirming the command is well-formed.
- **If the fix edits prose describing what a script does** — not a snippet to be run, but a claim
  _about_ an existing script's behavior — every factual claim in that prose must be verified by
  **running the thing**, not re-read from the source and judged plausible. Fixes for stale
  statements can ship _new_ false ones. "close-phase.sh's identical guard" differed from the other
  guard by a
  `ledger` array clause; "every state-file cause also trips close-phase.sh" was false for a
  non-array ledger; "that shape cannot reach this point to begin with" was reproduced reaching it
  end to end. **Name the trap**: a universal quantifier in a positive factual claim — "every",
  "all", "always", "on every path", "cannot", "never" — needs its exceptions enumerated _first_; if
  you cannot enumerate them, do not write the universal. Prefer a weaker true statement ("on most
  paths", "in the cases checked") to a stronger false one.
  **The shape is not a property of who holds the pen**, which is why the challenger's independence
  matters.

### Commit rules

Conventional Commits: `<type>(<scope>): <subject>` — subject lowercase, no trailing period, body
lines ≤100 columns, explaining _why_ (the diff already shows _what_).

Split commits by semantic scope — different files with different concerns get different commits,
even within one round. For multi-hunk single-file changes that belong to distinct commits:

```bash
printf 'n\ny\nq\n' | git add -p <file>   # accept hunk 2 only; skip 1, quit after
```

Adjust the `y/n/q` sequence to match the actual hunk order, and verify with
`git diff --cached --stat` before committing.

**Commit locally, NEVER push** (rule 4), and **never resolve threads or post replies** — that is
Step 5's job, after Step 4 clears. **Never `git commit --amend`**: on a challenger-`REFUTED`
rework the superseded commit stays in history and the rework is a new commit on top of it, because
every sha this loop has already recorded must stay reachable.

### Reverting a refuted fix

The double-`REFUTED` pause's "drop the fix" option (below) lands here. A plain `git revert`
auto-commits with the subject `Revert "<original subject>"`, which violates the Conventional
Commits rule above — so stage the inverse diff and write the subject yourself:

```bash
git -C <repo-path> revert --no-commit <sha>
git -C <repo-path> commit -m 'revert(<scope>): <subject>'   # lowercase, says what is un-done and why
```

**Check the first command's exit status before running the second.** Any non-zero exit is a
stop-and-report, not something to resolve locally — see `references/closeout-matrix.md` §4.5 for the
measurements and the reporting rule, and pause point 3's bullet for the routing. A zero exit that
stages nothing is also a stop: it means that sha's change was already undone, and the `git commit`
below would have nothing to commit.

Repeat the pair per sha (or per semantic scope) when more than one sha needs reverting — in
descendant-first order, which §4.5's own ordering contract derives, since oldest-first reliably
conflicts. Never
`git commit --amend`, never `git reset` the refuted commit away: the refuted commit stays in
history, the revert is a new commit on top, and **both** get recorded on the row's `commits` array
so both ride the pushable stack together once the revert is challenged.

Two rules follow from commits being many-to-many with comments:

1. **Append each revert sha only to the `comment_ids` of the original sha that revert un-does**,
   not to every comment in play. A double-`REFUTED` row's `commits` can hold a shared original plus
   an unshared rework. Recording a revert on a row that never carried the sha it un-does corrupts
   that row's most-recent-commit derivation and its `addressed in <sha>` citation; recording it on
   too few rows leaves the others citing a fix no longer in the tree. On the modal single-row case
   this never bites: with exactly one `comment_id` in play every reverted sha belongs to that row
   by construction.
2. **Never revert a sha another row also lists.** Read the ledger first; the shared-sha check in
   the "drop the fix" bullet below already stops before offering a revert in that case, and this is
   the second line of defence on the same rule, not a substitute for it.

### Recording what you committed

Once you are done committing for this pass, record it — this is the write rule 2 names, and the
same script:

```bash
printf '%s' "${commits_json}" | bash <skill-dir>/scripts/record-commits.sh <repo-path> <state-file>
```

`commits_json` is `[{sha, subject, comment_ids}]`, one element per commit you just made, each
naming **every** comment it addresses. The script adds each sha to `ledger[].commits` for each
`comment_id` it names, orders touched rows ancestor-before-descendant, normalizes shas to full
40-char form, and writes `phase = "fixed"` and `updated_at` in the same pass. Get the `comment_ids`
mapping right: `commits` is many-to-many with comments, and the script trusts that mapping
verbatim.

**That call is for commits that have a ledger row. A commit with no comment behind it goes
somewhere else, and sending it here is a hard stop rather than a mistake you find later**:
`record-commits.sh` rejects an element whose `comment_ids` is empty, by design — a recorded commit
that names no comment would be invisible to the proceed derivation. Three kinds of commit reach
Step 4 without a row: a required plugin version bump, a commit from rule 5's Agreed branch where
no row exists yet, and a rework of a commit already sitting in `extra_commits`. Each goes through
`record-extra-commit.sh` instead, one commit per call:

```bash
jq -n --arg sha "<sha>" --argjson round <n> --arg reason "<why this commit exists>" \
      '{sha: $sha, round: $round, reason: $reason}' \
  | bash <skill-dir>/scripts/record-extra-commit.sh <repo-path> <state-file>
```

**A rework of an entry already in `extra_commits` — the third of those three kinds — must carry
`supersedes` naming the entry it replaces.** That link is what Step 5's stack derivation follows
to carry the superseded sha along with the rework; recorded without it the rework proceeds alone
and the superseded sha, which git will push as its ancestor regardless, is not in the confirmed
set, so `push-round.sh` refuses the round:

```bash
jq -n --arg sha "<sha>" --argjson round <n> --arg reason "<why this commit exists>" \
      --arg supersedes "<the superseded sha>" \
      '{sha: $sha, round: $round, reason: $reason, supersedes: $supersedes}' \
  | bash <skill-dir>/scripts/record-extra-commit.sh <repo-path> <state-file>
```

Build that payload with `jq -n --arg`, never string interpolation, for the same reason resume
check 2's backfill example gives: a `reason` containing a quote, a backslash or a newline produces
invalid JSON — and here it does so _after_ the commit has landed, so the failure arrives as
`EXTRA_COMMIT_ERROR` against work that is already in history.

`round` must equal the state file's own top-level `round` or the script refuses the entry — see the
`references/state.schema.json`'s `extraCommitEntry.round` description for that rule, and its
`extraCommitEntry.challenger` description for how such an entry proceeds
to the challenger and through Step 5 on the same terms as a ledger row. Split a mixed pass
accordingly:
row-backed commits in one `record-commits.sh` payload, each comment-less commit in its own
`record-extra-commit.sh` call.

`COMMITS_RECORDED entries=<n> rows=<n>` is success, and `EXTRA_COMMIT_RECORDED sha=<sha>
round=<n>` is the other recorder's. `COMMITS_ERROR=…` and `EXTRA_COMMIT_ERROR=…` are both **hard
stops**, for the same reason and with the same disposition: the write is known-failed, rule 2
forbids hand-patching it, and a commit recorded in neither `ledger[].commits` nor `extra_commits`
is a commit Step 5's pushable stack cannot see and `push-round.sh` will later refuse as an
unconfirmed sha in the push range. Resolve the error and re-run that script before going any
further — in particular before dispatching the challenger, or the failure resurfaces as
`record-challenger.sh`'s "no ledger row or extra_commits entry lists these challenged sha(s)",
which is a true statement pointing at the wrong place.

### Architecture forks

On a genuine architecture fork — two approaches with codebase-wide consequences, or a `fix_hint`
that conflicts with something the verdict didn't anticipate — stop on that item, leave the working
tree clean for it (stash or revert the partial work, and say which), and treat the item as a
`defer` → **PAUSE** (pause point 1). Do not guess your way past a fork the analyst didn't resolve.
Other items in the same pass that are not blocked by the fork still get committed and recorded
normally; only the forked item waits for the user.

### Every commit goes to the challenger

There is no exemption to apply and no gate to consult. Dispatch `review-challenger` for every
commit this pass produced, every time.

**No script decides this.** "Is this a mechanical change?" and "is this mechanical change correct?"
are different questions, and only the first is cheap. A pre-check that answers the second
reimplements the challenger's job and fails in ways that stay invisible until something is pushed
unverified. **Here the documentation is the behavioural contract, so a docs-only diff is not low
risk**, and neither is a delete-only one: a commit whose entire content is the removal of a `MUST`
line changes behaviour. A wider cheap criterion fails here too: a
"no universal quantifier in the added lines" rule would skip commits that fix false claims earlier
prose introduced, which is the class the challenger exists to catch.

Then dispatch `review-challenger` with the commit list and each commit's claim (review comment

- fix_hint). It tries to refute each commit: unintended behavior change, boundary changes,
  security regressions, stale comments/docs, commit-message mismatch. On a re-challenge after a
  rework, add that commit's `supersedes` (see the `REFUTED` bullet below) so the challenger judges the
  cumulative landing state, not just the newest diff. An `extra_commits` entry (see State file
  above) has no review comment behind it, so its element carries no `comment_ids` at all: the
  element's `sha` is the entry's own `sha` rather than one drawn from a row's `commits` array, and
  its `claim` is the entry's `reason`.

When the challenger returns its `[{sha, verdict, failure_scenario, notes}]` array, record it
**before routing** — without this, resume cannot distinguish "not yet challenged" from "challenged
and confirmed". Hand the array straight to the bundled script on stdin:

```bash
printf '%s' "<the challenger's JSON array>" \
  | bash <skill-dir>/scripts/record-challenger.sh <repo-path> <state-file>
```

It appends `{commit, verdict, failure_scenario, notes}` to `ledger[].challenger` on **every** row
whose `commits` array contains that sha (a commit can address more than one comment), or -- when
the sha instead matches a top-level `extra_commits` entry (see State file above) -- to that entry's
own `challenger` array, converts a legacy `challenger` value to a one-entry array first when it is
a STRING on a LEDGER row — the qualifier is load-bearing: absent and `null` start from `[]`, which
is the normal case, and every OTHER non-array type on a row — a number, a boolean, an object —
passes through untouched so the append errors and the whole write is a loud `CHALLENGER_ERROR` with
the file unchanged. An `extra_commits` entry gets no conversion at all --
only absent and `null` default to `[]` there, so any other non-array value, `false` included, is a
loud `CHALLENGER_ERROR` rather than a silent migration — and
never overwrites an existing entry — a re-challenge appends alongside the superseded commit's
`REFUTED` one, which stays as history — and never appends an entry structurally identical to one already
there, which is the resume-idempotence rule stated in the State file section above, not a
weakening of append-only. Four things it enforces that hand-written `jq` here did not:
every sha is normalized to full 40-char form before it is written or compared (abbreviated ledger
shas produce a spurious `PUSH_FAILED` — see push-round.sh);
two elements naming the **same** normalized commit are `CHALLENGER_ERROR` rather than silently
collapsing to the last one (a `CONFIRMED` and a `REFUTED` for one sha would otherwise lose a verdict
while the success line still reported both, and a short sha counts as a duplicate of its full form);
a sha that matches **neither** a ledger row nor an `extra_commits` entry is `CHALLENGER_ERROR`, not a
silent no-op, since writing nothing there would leave the round looking un-challenged forever; and a
sha that matches **both** is `CHALLENGER_ERROR` too, because `record-extra-commit.sh` refuses a sha
already listed on a ledger row, so a sha in both places means that guard was bypassed and the state
file already disagrees with itself about what the commit is. It also rejects a `REFUTED` element
with no `failure_scenario`, which the rework below would otherwise have nothing to work from
— and a `CONFIRMED` element whose `failure_scenario` is not absent, `null`, or a string, and
either verdict's `notes` in that same non-string shape (an object or array there would otherwise be
stored verbatim in the ledger).

Success prints `CHALLENGER_RECORDED entries=<n> rows=<n>`. Treat `CHALLENGER_ERROR=…` as a hard stop:
a malformed challenger return is a protocol failure of that dispatch, not something to record half
of.

Derive each comment's status from the row's `challenger` array, not from anything you're holding
in your own context: check the latest entry for the row's **last, latest-descendant commit** — see
State file above for why this, not "every distinct commit
`CONFIRMED`," is the right check (the latter deadlocks forever against preserved superseded history).

An `extra_commits` entry (a commit addressing no comment, see State file
above) proceeds on the identical rule, just against its own single `sha` rather than a row's
`commits` array: its latest `challenger` entry `CONFIRMED` proceeds it to Step 5,
`REFUTED` sends it back to your own rework, and a `REFUTED` rework rides the same never-amend logic
already spelled out below for a ledger row — both the superseded and reworked commit stay in
`extra_commits` (record-extra-commit.sh appends the rework as a fresh entry, it never rewrites one
away) — the reworked one because it proceeds, the superseded one because git cannot push the
rework without it. Both are derivations: record the rework with `supersedes` naming the entry
it replaces (see the payload above) and `pushable-stack.sh` carries the superseded sha along with
it. Step 5's stack rule is where that derivation is stated.

**Rework an `extra_commits` entry in a commit of its own.** A ledger row can absorb a rework
alongside other work because `commits` is an array and the row's own lineage is what the derivation
reads. `extra_commits` has no such array: each entry is one sha with its own `challenger` history,
linked to its predecessor only by the `supersedes` field the rework itself records. A single
commit that reworks BOTH a
refuted `extra_commits` entry and a refuted ledger row can only be recorded in one of the two
places — `record-extra-commit.sh` refuses a sha already on any row's `commits`, by the rule above —
so the entry that loses is left with a `REFUTED` verdict and no successor recorded anywhere near
it. Split the commit and both halves are separately
recordable and separately challengeable, which is what CLAUDE.md's commit-per-logical-change rule
asks for anyway.

**Splitting alone does not link the two entries — `supersedes` does.** With the rework in its own
entry the old one is still `latest: REFUTED` and the new one proceeds on its own; what makes the
old sha reachable is the rework entry naming it, which is why `record-extra-commit.sh` takes it on
the same payload that records the rework. Splitting is still required, because it is what keeps
the rework recordable and challengeable at all.

- **Most-recent-commit's latest entry `SKIPPED`** → not a verdict, and only reachable on a state
  file predating the gate's removal (see State file above): re-dispatch the challenger for that
  commit and route its real verdict here. Never read it as clearing the row.
- **Most-recent-commit's latest entry `CONFIRMED`** → Step 5.
- **Most-recent-commit's latest entry `REFUTED`** → rework the fix yourself against that failure
  scenario (once). Re-challenge only the reworked commit — its new entry, once `CONFIRMED`,
  supersedes this one (which stays in the array as history, not a future blocker) — but pass the
  superseded sha(s) as `supersedes` in that dispatch. The verdict is still about the reworked commit
  alone; `supersedes` exists because the never-amend rule keeps the superseded commit in the pushable
  stack, so both ride the same push and what actually lands is the two diffs stacked. A rework is
  always challenged, like every other commit. Without it the
  challenger only ever sees the newest diff and the cumulative state — reworked hunks plus whatever
  the superseded commit changed and the rework didn't touch — is never inspected as a whole. Count
  `REFUTED` entries in the row's `challenger` array that no later `CONFIRMED` commit has
  superseded (not per-session memory of "this is the second time" — that doesn't survive a
  resume, only the persisted array does): a second one for the same comment → **PAUSE**, and a
  further one after **Rework differently** pauses again: show the user the claim, every
  outstanding failure scenario (read straight from the outstanding `REFUTED` entries'
  `failure_scenario` fields), and these three executable options:
  - **Rework differently** — same mechanics as the normal rework path: apply the user's fresh
    guidance yourself, re-challenge the new commit.
  - **Drop the fix** — not offered on a `source: "ci"` row: a reverted CI fix leaves the check
    failing and a ci row has no legal verdict but `ci-fix`, so that row gets only the other two
    options, and a user who wants the CI fix removed decides outside the loop, as at pause point 2.
    On any other row, **first build the full set of shas this drop will revert, then check every
    one of them for sharing.** That set is the shas of the row's **outstanding `REFUTED`
    `challenger` entries** — every one of them, since the never-amend rule leaves each superseded
    commit and its rework live in the pushable stack (see the `REFUTED` bullet above), which is why
    the revert below says `commit(s)`. Read it from the persisted
    `challenger` array, not from the whole `commits` array (which may also hold CI-fix or
    already-`CONFIRMED` shas this drop is not reverting) and not from session memory. Commits are
    many-to-many with comments (Step 4's own commit rules and State file above: `commits` is
    array-valued and one commit may cover several comments), so for **each** sha in that set, read
    every ledger row's `commits` array and collect the rows
    other than the refuted one that list that sha. If **every** sha in the set comes back with an
    empty such set, the challenge-and-confirm flow below applies with no extra bookkeeping (this is
    the only revert path this bullet has). If **any** sha in the set comes back non-empty, a
    whole-file revert would silently un-do fixes for comments the challenger `CONFIRMED`, and
    appending the revert sha to only the refuted row would leave the other rows claiming a fix that
    no longer exists in the tree — so do **not** offer or take a whole revert, and do not revert
    anything. Surface the conflict in the same pause you are already in: name **each shared sha in
    the set**, every other affected `comment_id` for each of them, and each affected row's full
    `commits` array, so the user can see everything a drop would take with it, and offer only
    **Rework differently** and **Accept the risk** — the same two options either way, no
    coverage-dependent third option. If the user wants the shared fix dropped anyway, that is a
    decision made outside this loop, with the conflict already in hand from the pause: this loop
    never reverts a shared sha, never overwrites another row's `verdict`/`reply_draft`, and never
    resolves another row's thread on the strength of a revert it didn't run. Reverting a shared sha
    safely would need a coverage check, a per-sha `comment_id` mapping for the revert, a
    challenger pass per revert commit, and a per-row draft source. Repeated review rounds found
    defects in those mechanisms on a path that only ever runs after this same pause, with the user
    already present to make the call directly. That cost is why the shared-sha case
    stops here instead of automating a revert.

    Otherwise (no sha in the set is shared) — produce a REVERT commit of the refuted commit(s)
    yourself, per Step 4's _Reverting a refuted fix_ rules above (never-amend preserved: the revert
    is a new commit on top, it never rewrites the refuted commit away), then challenge the revert
    itself like any other commit. Once every revert commit is `CONFIRMED`, compose the replacement
    `reply_draft` — the analyst's original draft predates the attempted fix and no longer describes
    what will land — from what the row already holds: the original suggestion was attempted, what
    the challenger's `failure_scenario` found (read straight from the row's outstanding `REFUTED`
    entries), and that the attempted fix was reverted. Pipe it on stdin to
    `record-decision.sh <state-file> <comment-id> drop`: it checks the challenger entries and, in
    one install, sets the row's `verdict` to `push-back` (nothing beneficial is landing) and writes
    that draft. Then proceed to Step 5 — both the original
    refuted commit and its revert ride Step 5's pushable stack together, same never-amend logic as
    a rework's superseded/reworked pair (see Step 5), and `reply-round.sh`'s existing push-back
    reply rule posts your overwritten draft as-is — no new branch needed.

  - **Accept the risk** — run `record-decision.sh <state-file> <comment-id> risk`. It records in
    `ledger[].risk_override` the shas of **every** commit in the row's `commits` whose latest
    `challenger` entry is `REFUTED`, superseded ones included — a set that contains the drop-the-fix
    set above, since the never-amend rule leaves every one of those commits unpushed and `git push`
    cannot send one without the others, and Step 5 removes the ones already pushed. Naming
    only the later sha is the failure to avoid: this row does not proceed, so its commits
    contribute nothing to Step 5's pushable stack and the override marker is the _only_ thing
    authorizing them — `push-round.sh`'s exact-set check then reports the
    earlier one as `unconfirmed commit(s) in push range`. Step 5 filters this set to shas not yet
    reachable from the remote before building the marker, exactly as it filters the pushable stack;
    on a CI-fix sub-round the overridden shas are already pushed, and re-naming them fails the
    _other_ direction of the same gate with `confirmed commit(s) missing from push range`.
    The field is a **non-empty, deduplicated** array of shas — `null`/absent is how a row says
    "no override", never `[]`, because an empty
    array names no shas for Step 5's marker and matches none of `loop-summarizer.md`'s branches, so
    the accepted risk would be reported nowhere at all. `pushable-stack.sh` prints exactly those
    shas as `OVERRIDE_MARKER`; `push-round.sh` accepts only them beyond the normal pushable stack
    and still fails loud on any other sha it can't account for. **Never record this as a defer pick:**
    the script leaves `user_decision` and the row's `verdict` alone. `user_decision`
    is reserved for a genuinely resolved `defer`, and it is the only marker
    `loop-summarizer.md` has left for one (a resolved defer's `verdict` has been overwritten to the
    picked value by then, so the summarizer cannot use `verdict` to spot it). Recording an
    accept-the-risk override there made every such round report a defer that never happened and
    inflated its `Deferred` count. A risk override is not a defer: nothing was put to
    the user as a trade-off pick, the user was asked to accept a specific challenger objection
    against specific shas.

**Before Step 5, compare every threaded current-round row's `reply_draft` with what this round will actually land.**
If this round's own fix or challenger evidence contradicts the seeded draft, replace only that row's draft
before dispatch. The replacement must truthfully state what changed and the final landing outcome,
using persisted ledger, challenger, and commit evidence, never session recollection. Pass one
`{round, comment_id, reply_draft}` JSON object on stdin to
`bash <skill-dir>/scripts/update-reply-draft.sh <state-file>` for each replacement. A
`REPLY_DRAFT_ERROR` is a hard stop; do not hand-patch the state file. Leave an accurate draft
unchanged. The updater refuses another round or threadless `ci` rows. The double-`REFUTED`
drop-the-fix replacement above is the specific-content case of this rule;
`record-decision.sh drop` writes it instead of `update-reply-draft.sh`.

## Step 5 — Close the round: run close-round.sh

Close every round with one script. Run it as a background Bash task: it waits on CI, so it can run
longer than a foreground timeout.

```bash
bash <skill-dir>/scripts/close-round.sh <repo-path> <owner> <repo> <pr> <state-file> \
  <full-close|verification-only|empty-verdict> <push-required|no-push>
```

Only `full-close` takes `push-required`, and only after every item proceeds under **the proceeds
derivation**. A round with commits still pending, or a resume whose push already landed, is
`push-required`; a round of pure push-back, followup or external-fix rows is `no-push`. The script
reads the round from state, uses the local `HEAD` as the expected head, takes the push stack from
`pushable-stack.sh`, runs the stage scripts, and writes the phase. Its header
has the stage order, the output and the exit codes.
Do not send row ids, reply maps, citation values, login, or temporary paths: `reply-round.sh`
derives the complete current-round reply work and citations from validated state.
The state file remains authoritative for current drafts, followup issue data, external
references, commit history, and challenger evidence.

**`CLOSE_ROUND_ERROR code=<code>`** is the last line when the script could not close the round.
Before `code=preflight` it wrote nothing: `locked` means another close holds the lock (see
Interrupted close), `excluded-extra-commits` names an unconfirmed `extra_commits` entry to take
back to Step 4, `pushable-stack` means the ledger and the checkout disagree, and `state` with no
return above it means the state file failed the entry checks in `close-round.sh`. A
`preflight` or `push-round` error prints no return. A close-check error (`state`, `incomplete`,
`head-moved`, `state-moved`) prints the return above it, and the return shows how far the close
got. Diagnose under operating rule 3 and run the script again with the same mode. A close-check
error is pause point 8. A `close-phase` error also reruns `close-round.sh`.

### The pushable stack

`pushable-stack.sh` implements this definition. It stays here because several rules cite it.

The pushable stack is every sha in the `commits` array of every ledger row that proceeds this
round per **the proceeds derivation** (State file above) — **superseded `REFUTED` shas included**
— **filtered to shas not yet reachable from the PR's current remote head** (i.e., still pending
push). This is _not_ the same list Step 4 just handed the challenger: on a rework, Step 4's
re-challenge dispatch covers only the _reworked_ commit (its fresh `CONFIRMED` entry is what makes
the row proceed), never the superseded commit underneath it — but the never-amend rule (Step 4)
leaves that superseded commit in place, so as long as neither has reached the remote yet, both are
still "not yet reachable" and both land in the stack together; `git push` cannot push one without
the other, and `push-round.sh`'s exact-range check sees it in the pushed range regardless of whether
anyone re-challenged it. Concretely: a comment addressed by `a94305d` (`REFUTED`), reworked into
`54f19f6` (`CONFIRMED`) — `commits = [a94305d, 54f19f6]` — contributes **both** shas to the pushable
stack on this round's first close, even though only `54f19f6` appeared in Step 4's second,
re-challenge dispatch.

**Union in this round's proceeding `extra_commits` shas** (a commit this round produced that
addresses no comment, see State file above): every `extra_commits` entry whose `round` is this
round and that proceeds — its own latest `challenger` entry is `CONFIRMED`, or a later entry
supersedes it, through as many reworks as the `supersedes` links carry, and the newest entry in
that chain is `CONFIRMED`. Same not-yet-reachable-from-remote filter as everything else in this
stack.

**A superseded `extra_commits` sha is derived from that same chain, not named by hand.** A ledger
row keeps its superseded sha inside its own `commits` array, so "the row proceeds" already carries
it; an `extra_commits` entry is one sha, and `supersedes` is the field that gives it the same
lineage. Record the link when you record the rework — `record-extra-commit.sh` takes it on the same
payload (Step 4) — and the union above carries the superseded sha along with its rework. A rework
recorded without it leaves the old sha outside the confirmed set while git pushes it as an ancestor
anyway, which is a `PUSH_FAILED` on a round that did nothing wrong except omit one field.

Ancestry is the obvious substitute and it is wrong. In a linear history every earlier commit is an
ancestor of every later one, so "this round's `REFUTED` entries that are ancestors of a sha in the
stack" collects **every** refuted extra commit of the round, superseded or not — including one
still genuinely unresolved, with no rework and no override. That removes the exact-set gate that
operating rule 4 depends on, for the one category of commit whose verdict says it must not ship. Do
not use it. (A `REFUTED` entry that is a _descendant_ of a proceeding sha lands in the pushed range,
is not in the confirmed list, and `PUSH_FAILED` is the correct answer.)

A commit addressing no comment is never recorded against a ledger row, because `commits` is also
what Step 4's proceed derivation reads — `extra_commits` is its only legitimate home, and it still
has to reach the remote, so the stack carries it too.

**On a `CI_FAILING` sub-round** (see below), the round's earlier commits already reached the remote,
so the stack is **just the fresh CI-fix commit(s)**, which matches `push-round.sh`'s own range
`head_sha..HEAD` against the advanced remote head.

**A double-`REFUTED` "drop the fix" resolution (Step 4) feeds this stack the same way a rework
does.** Once the revert commit is `CONFIRMED`, the original refuted commit and its revert are still
both unreachable from the remote (never-amend keeps both), so both come from the row's `commits`
array (now `[original, …, revert]`) exactly like any other proceeding row — the row's `verdict` is
`push-back` by then, but its commits still need to reach the remote because they exist in git
history and cannot be pushed selectively.

**A double-`REFUTED` "accept the risk" resolution (Step 4) is an explicit exception, not silent
inclusion in the stack.** `pushable-stack.sh` prints it as `OVERRIDE_MARKER`, built from
`ledger[].risk_override` and **filtered to the shas not yet reachable from the remote, exactly as
the pushable stack is filtered**. On a later CI-fix sub-round against the same row those shas are
already on the remote; an unfiltered marker would fail the other direction of `push-round.sh`'s
exact-set check, `confirmed commit(s) missing from push range`.

### Route the result

Route on the first line of the output, the leading token:

- **`ROUND_CLOSED unresolved=<n> foreign=<n> foreign_human=<n> ci=green head=<sha>`** → Step 6.
  `head=<sha>` is the commit the CI gate judged; Step 6's termination gate re-runs `ci-gate.sh`
  against **that** sha rather than a fresh read of the PR head, so the gate asks the same question.
  `unresolved` may be non-zero as long as every one of those threads is `foreign` (owned by a review
  that landed after this round started and has not been processed yet). **This relaxation applies
  only to closing this round, never to the termination gate** — see Step 6, whose "zero unresolved
  review threads" precondition stays absolute. Route each `SWEEP_FOREIGN_THREAD` line in the
  `sweep:` block by its `owner_kind`:
  - **`owner_kind=bot`** → read the owning review id as the **next round's** input. That review
    already exists and already has unresolved threads, so there is no reason to run
    `watch-review.sh` to detect it; treat it the same way Step 6's own guard-poll `NEW_REVIEWS` path
    does (hydrate it, and go straight to Step 2 as round N+1 once this round finishes closing).
  - **`owner_kind=human`** (the `foreign_human` count) → **never hydrate it into a round.**
    `seed-round.sh` rejects an unrecognized reviewer login outright, and `poll-reviews.sh` filters
    to bot logins, so no poll will ever surface it either. Carry it forward untouched and expect it
    at Step 6's gate as pause point 7.
- **`CI_PENDING checks=<compact-json-array> head=<sha>`** → the checks are still running after the
  gate's own bounded poll. Wait briefly, then run the close again with no push: `verification-only`
  after a full close, `empty-verdict` on the empty-verdict path. The sweep runs again, which is
  idempotent. Repeat until you get a terminal outcome — never trigger the next round or evaluate the
  termination gate on a pending state.
- **`CI_CHECK_ERROR detail=…`** → **not quiet, same as `POLL_ERROR`** (rule 3): a CI-gate read
  failed. It is never "pending" and never "green", and it must never feed the termination gate.
  Diagnose (`gh auth`, rate limit, network), then run the same recheck as `CI_PENDING`, or surface
  it to the user if it does not clear.

  **`detail=head moved: expected <sha>, PR head is <sha>` does not route here**: the PR head is no
  longer the local `HEAD` this round measures, so the gate did not run. A recheck would produce the
  same mismatch forever. Treat it exactly as Step 6 treats a head move (`advance-round.sh`, then
  `sync-pr-head.sh`, then Step 1), so the commit that arrived gets reviewed rather than measured.
- **`CI_FAILING head=<sha>`** → something failed, and you classify it. Run `ci-gate.sh` again for
  the failing entries and their log excerpts:

  ```bash
  gate=$(<skill-dir>/scripts/ci-gate.sh <owner> <repo> <head>); rc=$?
  case "${rc}" in
    3) jq -Rc 'capture("^CI_FAILING failing_checks=(?<f>.*) legacy_failing=\\[\\] bad_workflow_runs=\\[\\] head=[0-9a-f]{40}$").f
         | fromjson | map({name, run_id, check_run_id, log_excerpt})' <<<"${gate}" ;;
    *) printf '%s\n' "${gate}" ;;
  esac
  ```

  A JSON array is the failing entries. No output means a failing legacy status or a bad workflow
  run, and both are always complex. Any other line is a `CI_GREEN`, `CI_PENDING` or
  `CI_CHECK_ERROR` token: the gate result changed after the close. Route `CI_CHECK_ERROR` by its
  rule above, and run the `CI_PENDING` recheck for the other two.
  Classify **every** entry independently. **The simple list is exhaustive — anything not literally
  on it is complex**, and one complex entry makes the whole round complex:
  - **Simple**: linter or formatter complaints (gofmt, goimports, eslint, prettier, ruff format); a
    missing or unused import or variable the toolchain flagged; a single-line type fix where the
    compiler points exactly at the offending token; an obvious typo in a config file, env var or
    fixture; a test assertion that needs updating because this round's intentional change shifted
    its expected value; a workflow YAML field the runner warns about, with a documented successor.
  - **Complex**, for example: a build failure that needs a non-trivial refactor or cross-file
    signature changes; an integration or e2e failure with ambiguous expected behaviour; a new
    dependency or a version conflict; a flaky check whose root cause is not obvious from the logs;
    a SAST or code-scanning finding that needs a suppress/refactor/accept call (a Zizmor
    disposition `file:line` offset can be mechanical: use the checkout's documented symptom and the
    log to establish the match, not the scanner name alone); an infra failure; a root cause outside
    this PR; a `stale` conclusion on the current head.

  **All simple** → build **one CI-fix packet per entry** and re-enter Step 4 with all of them
  together — preflight, fix, record — then the challenger, then a push-required full close again.
  A CI-fix packet is a verdict element shaped like an accept/refine one but with no backing GitHub
  comment: a synthetic `comment_id` of the form `ci-check-<check_run_id>` — **always this form,
  never `ci-<run-id>`**: two failing check-runs from separate jobs of the _same_ workflow run share
  one `run_id`, so a `run_id`-keyed id would collide and Step 2's idempotent seeding would silently
  skip the second failure's row. Carry the entry's `run_id` in the `fix_hint` — it is what
  `gh run view <run_id> --log-failed` needs for a fuller log; when `run_id` is JSON `null` (a
  third-party app's check-run with no Actions run behind it), note in the `fix_hint` that the
  classification came from the check-run's own output instead. Set `"source": "ci"`,
  `"verdict": "ci-fix"`, the failing check name, and a `fix_hint` you derive from the entry's
  `log_excerpt`. Seed one ledger row per entry, exactly like any other verdict — including the
  `fix_hint` on the row itself (Step 2's seeding rule; do it yourself, since there is no analyst
  pass for a CI fix). Pass the challenger a claim of "fixes CI check `<name>`" per commit.
  `reply-round.sh` skips every `source: "ci"` row: there is no GitHub thread to reply to.

  **Any complex** → **PAUSE** (pause point 2): relay the failing check names, a one-line diagnosis,
  and the log URL.
- **`SWEEP_INCOMPLETE` / `PUSH_FAILED`** → read the detail; usually run the close again after fixing
  the stated cause (auth; a non-fast-forward is a diverged checkout — take it through Step 4's
  `fix-preflight.sh` recovery branch, which decides whether you may rebase at all).
- **`REPLY_RESOLVE_ERROR`** → read the detail. The `replies:` block carries the exact wrapper form
  `REPLY_ROUND_ERROR code=<usage|operation|state|round|row|identity>
  comment=<id|none>` or a child form:
  `FOLLOWUP_ERROR code=<...> comment=<id|invalid>`, `THREAD_MAP_ERROR=<detail>`, or
  `REPLY_RESOLVE_ERROR=<detail>`.
  - **`REPLY_ROUND_ERROR ...`** → a wrapper-level hard stop. Diagnose
    `state`/`round`/`row` as state or contract faults and `identity`/`operation`
    as environment or runtime failures. Do not apply the child `reply_posted` flag routing. After
    correction, run a fresh full close.
  - **`FOLLOWUP_ERROR ...`** → the close stopped before thread-map, reply, sweep, and CI. The state
    remains byte-identical on recorder failure. Diagnose the named
    create/recovery/reuse/record failure. Discriminate `THREAD_MAP_ERROR` and `REPLY_RESOLVE_ERROR`
    on their literal prefixes, not on whether the detail names a comment id — `reply-resolve.sh`
    has failure paths that print no comment id at all.
  - **`THREAD_MAP_ERROR=<detail>`** → the map never got built, so no per-comment work began. After
    correcting the cause, run a fresh full close; `reply-round.sh` re-derives the complete
    current-round work from validated state.
  - **`REPLY_RESOLVE_ERROR=<detail>`** → **route on each row's own `reply_posted` flag rather than
    on the token**, because the script emits this from both sides of the POST. Check every
    current-round row, not only one the detail names. Read the flag from the state file.
    - **Flag `true`** (the reply landed, the resolve failed) → run a `verification-only` close; the
      sweep's did-I-forget recovery resolves the thread and no reply is re-sent.
    - **Flag `false`/absent** (the POST failed or the wrapper stopped before it) → fix the cause,
      then run a fresh full close; the wrapper's ground-truth pre-send check prevents a duplicate
      after a lost flag.

## Step 6 — Next round, or terminate

After a closed content round, run `close-round-metrics.sh` and then
`scripts/terminate-gate.sh`. Pass the PR's contract surface as trailing pathspecs — the paths whose
growth the trigger rule should watch, usually the ones the PR changes:
`close-round-metrics.sh <repo-path> <state-file> <pathspec> ...`. The pathspecs are required; the
script refuses a call without them with `METRICS_ERROR`, and its header says why. The gate
polls for review IDs, reads the live head, checks CI, sweeps threads, checks that some processed
review was made against the live head, and re-reads the live head before convergence.

Every advance route below starts round N+1 with `advance-round.sh <repo-path> <state-file>`, landed
before the step it hands off to; the routes that say `phase = "review-received"` pass
`review-received` as the third argument. It sets `round` = round + 1 and `session_head` = current
repo `HEAD`, and never touches `baseline`: `close-round-metrics.sh` above is its only writer, off the
`processed_reviews` entry Step 2 seeds. Skipping the advance seeds the next packet into the old round
(`seed-round.sh` seeds rows and the `processed_reviews` entry under the `<round>` you pass it, read
off the state file) and makes `session_head..HEAD` re-count the previous round's commits.

- `NOT_CONVERGED reason=new_review` → hydrate those IDs into a packet with `review-comments.sh`
  (`watch-review.sh`'s packet shape), then run `advance-round.sh` with `review-received` and
  enter Step 2 as round N+1. `watch-review.sh` does not run on this path.
- `NOT_CONVERGED reason=await_monitor` → run `advance-round.sh`, then re-enter Step 1
  (`record-monitor-conclusion.sh <state-file> watching`, then `watch-review.sh`) — only when the
  close actually pushed. A no-push round does not wait for a same-head re-review; run
  reply/resolve, sweep, CI, then `terminate-gate.sh --deep` directly.
- `NOT_CONVERGED reason=head_unreviewed` or `head_moved_during_gate` → a new push exists. Run
  `advance-round.sh`, then `sync-pr-head.sh` with the same arguments as `watch-review.sh`, then
  `watch-review.sh` (Step 1). `sync-pr-head.sh` fast-forwards the checkout to the live PR head and
  sets `head_sha` and the watching state; its `SYNC_PR_HEAD_ERROR` (a dirty tree, local commits,
  diverged history) is a stop for the user, with the state file unchanged.
- `NOT_CONVERGED reason=previously_missed head=<sha> count=<n> reviews=<ids>` → a Copilot overview
  of the live head mentions Previously missed, a section whose items have no inline thread. First,
  run `review-overview.sh <owner> <repo> <pr> <head> --findings`; `REVIEW_OVERVIEW_ERROR` or `[]`
  goes to pause point 10, before any state write. Then run `advance-round.sh` with
  `review-received` and seed round N+1 with an empty verdict array and the packet
  `jq '[.[] | {id: .review_id, user, commit_id, comments: []}]'` builds from that JSON, never from
  `reviews=<ids>` or an earlier packet; the reviews' inline comments already have rows. Dispatch the
  analyst with the same JSON as `OVERVIEW_FINDINGS`: one object per matching review, with its `id`
  and the review's full body. The analyst returns one verdict per Previously missed item it finds in
  a body; these verdicts are not seeded, because an item has no comment to reply to or resolve.
  Write that JSON and the analyst's array to files and run
  `check-overview-verdicts.sh <findings-file> <verdicts-file>` before you act on a verdict.
  When every `OVERVIEW_VERDICTS_ERROR` detail names a verdict (`<comment_id>: ...`) or the
  verdicts file shape, ask the same analyst to correct the named items and run it again; any other
  detail is an operational error to diagnose under operating rule 3, not a re-ask. Fix every
  `accept`/`refine` item as a comment-less commit whose `reason` names the `id` and the item's
  location (Step 4's `record-extra-commit.sh` path, challenged like any other), then run Step 5's
  push-required full close; the push gets a fresh review. When no item is accepted, PAUSE (pause
  point 10): the gate refuses until no Copilot overview of a later head mentions Previously missed.
- `NOT_CONVERGED reason=previously_missed_unprocessed head=<sha> reviews=<ids>` → the overview comes
  from a review that is not in `processed_reviews`, so its inline comments have no rows and the
  route above cannot seed it. PAUSE (pause point 10) before any state write.
- CI, sweep, and human-thread outcomes retain their existing Step 5 and pause-point routing.
- `TERMINATE_CONVERGED`, `TERMINATE_ROUND_CAP`, and `TERMINATE_NO_PROGRESS` enter the termination
  handoff.

The deep gate deliberately has no current-round run requirement. Run/review appearance belongs to
Step 1 after a push; requiring it again here would deadlock followup-only and push-back-only rounds.
Convergence still requires a successful fresh poll, green CI, no unresolved owned threads, and some
processed review's `commit_id` equal to the stable live head — walked newest-first, so a late review
of an older commit cannot pin the gate on `head_unreviewed`.

**Termination handoff.** On termination, dispatch `loop-summarizer`, archive with
`archive-state.sh`, and delete the live state only after `STATE_ARCHIVED` succeeds.

## Pause points (the only returns to the user)

1. Analyst `defer` verdict (trade-off ambiguity, deployment defaults, public-surface changes,
   architecture picks, GHAS suppress/refactor/accept calls).
2. A `CI_FAILING` round with a complex entry (Step 5).
3. Challenger double-`REFUTED` on the same comment (options: rework differently / drop the fix
   via a challenged revert commit / accept the risk via a recorded, named override — see Step 4;
   a `source: "ci"` row gets no drop option).
   **When "drop the fix" reverts more than one sha** (the row's outstanding `REFUTED` entries are
   a superseded commit plus its rework, the common shape at this pause), **order the reverts
   newest-first / descendant-first** — oldest-first reliably conflicts, since it applies the older
   commit's inverse against a tree its own rework already changed (oldest-first leaves the tree
   mid-revert with conflict markers, newest-first lands clean). **Any
   non-zero exit from `git revert --no-commit` is a stop-and-report**, never a hand-resolve — the
   condition is the exit status, not a conflict you recognise: measured, `AA`/`DU`/`UD` are conflict
   shapes as much as `UU`, and a dirty-tree refusal (exit 128) is a stop without being a conflict at
   all. A zero exit that stages nothing is its own stop too — the paired `git commit` would have
   nothing to commit. See `references/closeout-matrix.md` §4.5 for the exact ordering contract, the
   measurements, and the reporting rule.
4. `watch-review.sh` reports `WATCH_TIMEOUT` (review run still executing at 15 min).
5. A push-back posted to a real review thread recurs across two or more rounds, or `POLL_ERROR`
   remains undiagnosable.
6. The user interrupts (honour immediately; summarize via `loop-summarizer`).
7. `foreign_human > 0` at the termination gate (Step 6) — an unresolved thread owned by a **human**
   review. It blocks termination like any unresolved thread, but unlike a bot-owned one it can never
   clear itself: the guard poll filters to bot logins and `seed-round.sh` rejects a non-bot reviewer,
   so the loop can neither process that review nor watch for it. Name the specific threads, say that
   only a human can resolve them, and stop — running `watch-review.sh` cannot help, and looping here
   just burns rounds against a condition no agent in this loop can change.
8. A close-time check failed: a close-check error (`state`, `incomplete`, `head-moved`,
   `state-moved`) from `close-round.sh`, or a `ROUND_CLOSED` whose current-round rows
   are not all flagged `reply_posted` and `resolved` (both in Step 5). Each of these means a state
   or GitHub write that should have gone through a bundled script either failed or never happened,
   so the round's real state is not what the return reported. Name the check that failed and what
   the evidence was; don't hand-patch the state file, and don't run the close again until the
   cause is understood.
9. A role reports it needs to act outside its capability boundary (rule 5). Present what it asked
   for, why it says it needs it, and which boundary it crosses. The user's answer decides whether
   the action happens at all. On an agreement rule 5 says who may carry it out and the round goes
   on; on a decline the pause continues, because closing out a row whose work cannot happen is not
   something this loop currently knows how to do from here — the user directs what follows.
10. Step 6's gate reports `previously_missed` and the analyst accepts no item in the bodies
   `review-overview.sh --findings` prints, or finds none, or that read fails; or the gate reports
   `previously_missed_unprocessed`, or the resume of a seeded round with no work finds a review in
   that JSON that is in no `processed_reviews` entry. Present each item with the analyst's
   rationale, the read error, or the unprocessed review ids; the user decides whether to fix, push,
   or stop.

`references/closeout-matrix.md` is the full supported `(source × verdict × row state)`
catalog. It records the close path or named pause for every reachable row state.
This authority is an internal Step 4 write, not a user-facing pause.

While paused: don't re-run `watch-review.sh`; nothing else keeps firing (no cron in the primary
path). Resume from the state file after the user decides.

## Why these parameters (measured, one GitHub organization, 3,321 review runs)

| Metric                      | Value                          |
| --------------------------- | ------------------------------ |
| duration min / median / avg | 25s / 3m02s / 3m23s            |
| p90 / p95 / p99 / max       | 5m29s / 6m23s / 8m54s / 42m11s |
| share finishing < 1 min     | 1.6%                           |
| share exceeding 5 min       | 14.8%                          |

- The Actions run `Running Copilot Code Review` (actor `Copilot`, event `dynamic`) appears
  **~10 s** after a push → the appearance check detects a missing automatic review promptly.
- Review submission ≈ run completion, **but** run `updated_at` has been observed lagging the
  actual review by 4 minutes → the reviews API stays the sole authority; the run is only a
  liveness/phase signal.
- A 5-minute quiet window would misread **~15%** of rounds as quiet; 10
  minutes ≈ p99. The in-progress extension to 15 min covers the tail without waiting 42 m.
- Dynamic Copilot runs carry an empty `pull_requests` array. Discovery filters by both PR head branch and exact head SHA, so stale-head runs cannot block or authorize a round.

## Fallbacks

**Degraded mode — plugin agents unavailable** (older Claude Code, or the Agent tool can't see
`copilot-tools:*` roles): execute the same flow inline in the main session. Each agent's `.md`
under `copilot-tools/agents/` doubles as the step-by-step contract — read it and follow it
yourself, phase by phase, same pause points, same state file.
Monitoring needs no role agent: run `watch-review.sh` as in Step 1.

**Last resort — cron** (no subagents at all): `CronCreate(cron: "* * * * *", recurring: true,
prompt: "check for new copilot/ghas review on <owner>/<repo>#<N> after baseline <ID> at head
<head_sha>")`. Each firing runs one `poll-reviews.sh <owner> <repo> <pr> <baseline> <head_sha>`
pass with `MAX_POLLS=1` plus one `check-copilot-run.sh` in the same head-scoped form as above.
Include `<owner>/<repo>#<N>`, the baseline and the head sha in the prompt (crons fire in arbitrary
session context); tell the user the job ID and the 7-day expiry; `CronDelete` the moment a review
appears or the loop pauses/ends — unlike the agents, cron never self-exits.

## Pitfalls (orchestrator-level)

- **Bot logins differ between REST and GraphQL.** REST `.user.login` carries a literal `[bot]`
  suffix (`copilot-pull-request-reviewer[bot]`, `github-advanced-security[bot]`); GraphQL
  `author.login` is bare. The scripts and agent bodies embed the correct forms — don't
  "normalize" one to match the other when reading their reports.
- **Verify the `github-advanced-security` login on first use against a repo**:
  `gh api --paginate 'repos/<o>/<r>/pulls/<N>/reviews?per_page=100' --jq '[.[].user.login] | unique'`.
  A differently-named code-scanning app means GHAS findings are silently never picked up —
  widen the filter in the scripts before trusting the loop.
- **Review IDs are globally monotonic; timestamps are not safe.** One combined baseline covers
  both bots. Never switch the scripts to `submitted_at` cutoffs.
- **`isOutdated == true` threads still count as unresolved** in GitHub's UI. `sweep-threads.sh` resolves
  them; never let a report that filters them out pass the termination gate.
- **The Actions-run signal is an undocumented surface.** A missing current-head run and review after
  the bounded appearance window is a loud configuration/runtime failure, never quiet.
- **MCP github tools may 403** on fine-grained PATs; the agents use `gh api` throughout.
- **Tirith blocks mixed-language inline strings** piped to interpreters; `reply-resolve.sh`'s file-based
  `-F body=@file` reply pattern exists for that reason — don't "simplify" it.
- Copilot occasionally flags things that are simply true of the platform: GitHub Actions `run:`
  already defaults to `-eo pipefail` on Linux/macOS runners; `docker compose down [SERVICES]`
  is valid; `xargs -r` is GNU-only; bash `(( ))` reads leading-zero numbers as octal;
  `${#var}` counts bytes in the C/POSIX locale, characters in a UTF-8 locale. The analyst
  verifies before agreeing — expect push-backs on these.
