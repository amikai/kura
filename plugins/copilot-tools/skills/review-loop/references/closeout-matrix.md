# The closeout matrix — every `(source × verdict × row state)` cell, and how it closes

This is the loop's state machine made explicit. `SKILL.md` describes the flow as prose across six
steps; this file is the same flow read the other way — as a set of `(source, verdict, row state)`
cells. Operating rule 5's Declined branch names the general shape of the gap this file exists to
close: *"this loop has no mechanism for closing out, from an arbitrary point in the flow, a row whose
work cannot happen."*

A cell has one of **three** outcomes here, and the third one is not a rounding error on the first two:

1. **one close-out path** — the row reaches a terminal state with its work done;
2. **an explicit `PAUSE`** — the correct terminus is a user decision, and the cell names which pause
   point fires;
3. **neither** — the row terminates without closing and without asking anyone. Exactly one cell is in
   this state today, §3.5, and it is written as such rather than filed under (2): calling a silent
   terminus a pause would claim a user is told something they are not.

**Derivation, and where prose and code disagreed.** Every cell here is read off the scripts that
actually enforce it (`seed-round.sh`'s Validations 1–3, `reply-round.sh`'s complete enumeration,
`reply-resolve.sh`'s per-thread write, `record-commits.sh`/`record-challenger.sh`/
`record-extra-commit.sh`, `init-round.sh`) and the agent
docs (`review-analyst.md`'s schema), not from SKILL.md's
own narrative summaries of them — where the two disagreed, the code won and the disagreement is
recorded in the section at the bottom of this file, not silently reconciled. `close-round.sh` additionally checks its own close before it writes the phase.

## 1. The three dimensions

### 1.1 `source` (ledger schema, three values)

Derived by `seed-round.sh` at seed time (its `source` field, built by the ternary right beside the
rest of the seeded row), never passed through verbatim —
a verdict's own claimed `source` is honored only for `"ci"`, and only after Validation 3 checks it:

| `source` | How a row gets it | Has a GitHub thread? |
|---|---|---|
| `copilot` | comment's `review_id` joins to a review authored by `copilot(-pull-request-reviewer)?(\[bot\])?` | yes |
| `ghas` | comment's `review_id` joins to a review authored by `github-advanced-security(\[bot\])?` | yes |
| `ci` | verdict declares `source: "ci"` **and** `comment_id` matches `^ci-check-[0-9]+$` **and** `verdict: "ci-fix"` (Validation 3) — anything else claiming `source: "ci"` is a hard `SEED_ERROR` | no — synthetic, no backing comment |

### 1.2 `verdict` (seven values recognized by the write path, not six)

`review-analyst.md`'s own schema (`"verdict": "accept" | "refine" | "push-back" | "defer" |
"followup" | "external-fix"`) is the analyst's **returnable** vocabulary — six values, and this is
where "the analyst's six verdicts" (this matrix's own commissioning brief included) comes from.
**`seed-round.sh`'s actual accepted vocabulary is seven**: its Validation 1 switch (the per-verdict
required-fields check) has a seventh arm, `ci-fix`, and anything not in that switch is a hard
`SEED_ERROR=unknown verdict …`. This is not a code/prose bug to reconcile — `ci-fix` is a verdict
**the orchestrator manufactures itself**, never one the analyst returns: SKILL.md Step 5's
`CI_FAILING` simple handling builds a synthetic verdict element per failing check
(`"source": "ci", "verdict": "ci-fix"`) and seeds it exactly like any analyst verdict, "since
there's no analyst pass for a CI fix" (SKILL.md, Step 5). So the seven values split cleanly: six are
analyst output, one (`ci-fix`) is an orchestrator-only synthetic verdict paired exclusively with
`source: "ci"`. **Recorded disagreement**: this task's own brief describes "the analyst's six
verdicts" as the dimension; the closed vocabulary the code actually enforces is seven, and the
contract test below pins the wider, correct count so a future eighth value (analyst- or
orchestrator-sourced) still has to grow this file.

| `verdict` | Who returns it | Reaches Step 4 (fix+challenge)? | Legal `source`s |
|---|---|---|---|
| `accept` | analyst | yes | `copilot`, `ghas` |
| `refine` | analyst | yes | `copilot`, `ghas` |
| `push-back` | analyst | no | `copilot`, `ghas` |
| `defer` | analyst | no (PAUSE first) | `copilot`, `ghas` |
| `followup` | analyst | no | `copilot`, `ghas` |
| `external-fix` | analyst | no | `copilot`, `ghas` |
| `ci-fix` | **orchestrator** (Step 5, `CI_FAILING` simple) | yes | `ci` only |

`ci-fix` paired with any source other than `ci`, or `source: "ci"` paired with any verdict other
than `ci-fix` on a non-`ci-check-*` id, is a `SEED_ERROR` — there is no row for that cell, ever, by
construction. Each direction has its own validation, and the second one was added because this table
asserted it before the code did: Validation 3 rejects a non-CI-fix row claiming `source: "ci"`,
Validation 3b rejects a `ci-fix` row declaring any other source or none.

### 1.3 Row state (the lifecycle, plus the failure states)

A row's state is **derived**, never stored as a single field (State file section, "the proceeds
derivation") — this is a reading of the same fields the derivation already names, organized as a
sequence:

1. **seeded** — `seed-round.sh` created the row at Step 2 (or Step 5, for `ci-fix`). `commits`
   is absent, `challenger` is empty/absent, and `reply_posted`/`resolved` are false/absent.
2. **fixed** — `record-commits.sh` appended at least one sha to `commits` (Step 4). Only reachable
   for `accept`/`refine`/`ci-fix` — every other verdict skips Step 4 entirely (Step 3) and can never
   be in this state.
3. **challenged** — `record-challenger.sh` appended an entry for the row's last, latest-descendant
   commit. Splits by that entry's verdict:
   - **challenged/CONFIRMED** — proceeds (the proceeds derivation) to Step 5.
   - **challenged/REFUTED (1st, outstanding)** — routes back to rework, not a pause.
   - **challenged/REFUTED (2nd or later, outstanding, same comment)** — pause point 3.
4. **replied** — `reply-resolve.sh` (via `close-round.sh`) set `reply_posted: true`. Only
   reachable for a row with a real thread (`source: "copilot"`/`"ghas"`) — never for `"ci"` or
5. **resolved** — `reply-resolve.sh` (or `backfill-resolved.sh` on a clean sweep) set
   `resolved: true`. Terminal for a threaded row.

Non-thread terminal states, which never pass through 4/5 at all:
- **issue-filed** — `ensure-followup-issue.sh` routes create, marker recovery, or reuse through
  `record-issue-url.sh`, atomically installing `issue_url`. A
  `FOLLOWUP_ERROR` hard-stops before reply, sweep, and CI while preserving state bytes. Terminal for a
  `followup` row still goes on to states 4/5 after this.
- **external-ref-recorded** — an `external-fix` row's `external_ref` is recorded (Step 3, the
  orchestrator's own write). For `copilot`/`ghas` this is followed by states 4/5; for
  `external-fix`).
- **defer-pending** / **defer-resolved** — a `defer` row waits at pause point 1 until the user picks
  an outcome, which overwrites `verdict` to the picked value and records `user_decision`; the row
  then re-enters this table under its new verdict.
- **push-back terminal** — a `push-back` row's only possible terminal states are 4/5 (threaded) or

## 2. Legal `(source, verdict)` pairs

13 legal pairs (2 published-comment sources × 6 analyst verdicts, plus 1 synthetic pair):

| | `accept` | `refine` | `push-back` | `defer` | `followup` | `external-fix` | `ci-fix` |
|---|---|---|---|---|---|---|---|
| `copilot` | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | — |
| `ghas` | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | — |
| `ci` | — | — | — | — | — | — | ✓ |

## 3. The matrix — close-out path per legal cell, `row state` progression

Grouped by verdict, since the close-out path is mostly a function of verdict × source, with row
state as the progression within it.

### 3.1 `accept` / `refine` — `copilot` / `ghas`

seeded → fixed (Step 4) → challenged →
  - CONFIRMED → Step 5 → replied → resolved. **Closed.**
  - REFUTED (1st) → rework (Step 4, once) → re-challenge → CONFIRMED (above) or REFUTED (2nd).
  - REFUTED (2nd or later, outstanding) → **PAUSE point 3** — "rework differently / drop the fix /
    accept the risk", the three options Step 4 already gives; a rework that is REFUTED again
    returns here. See §4.5 for the ordering contract this
    matrix adds to the "drop the fix" option's multi-sha revert (issue #69).

### 3.3 `ci-fix` — `ci`

seeded (Step 5's `CI_FAILING` simple handling, orchestrator-built, no analyst pass) → fixed → challenged →
  - CONFIRMED → Step 5's push-required full close, pushable stack = just the CI-fix commit(s). No
    reply/resolve ever (`reply-round.sh` skips `ci` rows, no thread). **Closed.**
  - REFUTED → rework, same as 3.1, including the double-REFUTED pause (an `extra_commits`-shaped
    entry has its own no-mechanical-supersession caveat — State file section, `extra_commits`
    bullet). At that pause a ci row gets only "rework differently" and "accept the risk":
    `record-decision.sh` refuses `drop` on it, because a reverted CI fix leaves the check failing
    and a ci row has no legal verdict but `ci-fix`.

### 3.4 `push-back` — `copilot` / `ghas`

seeded → Step 5 (skips Step 4 entirely, Step 3's `push-back` bullet) → replied (posts
`reply_draft` as-is) → resolved. **Closed.**

### 3.6 `defer` — any source

seeded → **PAUSE point 1** immediately (Step 3, "any defer"). The user's pick converts `verdict` to
**`accept`, `refine` or `push-back`** — those three and no others — and the row re-enters this table at
§3.1/§3.2 (accept, refine) or §3.4/§3.5 (push-back) under that verdict, same source. **Closed** — the
pause itself is the correct terminus for this state, not a gap. What the pick has to carry for the
re-entered row to close is stated below, under **The pick writes**, and it is not nothing.

The three-value set is stated, not inferred: Step 3's `defer` bullet says the picks "convert each
defer into accept/refine/push-back", the resume rule says the same words again, and `state.schema.json`
and `loop-summarizer.md` state the same set. `record-decision.sh` enforces the
conversion target: its `defer` kind accepts `accept`, `refine` and `push-back` and refuses every other
value. `validate-state.sh` catches two of the wider picks downstream and not
the third, measured: a row converted to `followup` fails ("carries neither `issue_draft` nor
`issue_reuse_url`") and one converted to `external-fix` fails ("missing a non-empty `external_action`"),
while one converted to `ci-fix` validates clean — and not because some requirement happens to be
satisfied: `validate-state.sh` has no per-verdict arm for `ci-fix` at all, so a converted row passes even
carrying no `fix_hint` (measured). The per-verdict field requirements live in `seed-round.sh`, which a
pause-point-1 conversion never re-enters. An
earlier revision of this cell claimed a wider set and named the `followup` and `external-fix` cells as
reachable from this pause, which nothing in the loop accepts. §5's contract now pins this set, because
nothing mechanical caught that — and the pin is deliberately blunt, forbidding the wider wording and
those cell references anywhere in this cell, which is why the correction above describes the old claim
instead of quoting it.

**The pick writes `verdict`, `user_decision`, and — when the picked verdict is `push-back` on a
threaded row — that row's `reply_draft`, and nothing else** (`record-decision.sh`'s `defer` kind,
which SKILL.md's Step 3 defer bullet calls). It is not free: `seed-round.sh`'s Validation 1 has an empty arm for a deferred row, so a
converted row inherits neither a `fix_hint` nor a `reply_draft` from seeding. `validate-state.sh`
checks neither field: it returns `STATE_VALID` for a converted `accept`, `refine` or `push-back` row
missing its field (measured). `record-decision.sh` checks the one field a close needs: it refuses a
threaded `push-back` pick without a `reply_draft`, as stated below. For `accept` and `refine`
that is a degradation and not a missing edge: no script refuses the row (measured) and resume
check 2 falls back to the Conventional-Commit subject it would expect. The row's `rationale` does
not stand in for the absent `fix_hint`, and an earlier revision of
this cell implied it did: on a deferred row that field is the analyst's statement of the *options*
(`review-analyst.md` — for a `defer`, `rationale` "must lay out the options and trade-offs for the
user"), never a remedy. What records which option won is `user_decision`, written by the same pick, so
that is what Step 4 reads on such a row; SKILL.md's Step 4 input list names it for exactly this case.
For `push-back` on a threaded source the `reply_draft` is required. `reply-resolve.sh` exits 2 with
`REPLY_RESOLVE_ERROR=comment <id> has no reply_draft and no --sha/--issue-url, so there is nothing to
post` (measured), and `reply-round.sh` hard-stops on that error — so the round loses the
rest of that dispatch's replies too, not just this row. §3.4's **Closed** holds for a converted row only
with a `reply_draft`, so `record-decision.sh` refuses a threaded `push-back` pick that has no
`reply_draft` on stdin.

This is a loud failure, not a silent one, so it is not the third outcome this file's header describes —
the header's count of cells in that state is unchanged.

### 3.7 `followup` — `copilot` / `ghas`

seeded → Step 5: issue-filed (new `gh issue create` or `issue_reuse_url` copy) → replied (draft +
`Tracked in <url>`) → resolved. **Closed.**

### 3.9 `external-fix` — `copilot` / `ghas`

seeded → Step 3: orchestrator performs `external_action`, records `external_ref` → Step 5: replied
(draft + `Addressed outside this repo: <ref>`) → resolved. **Closed.** See §4.2 for the ordering
gap this matrix closes (issue #82): `external_ref` must be recorded before Step 5, not necessarily
"in Step 3" when the action's own content depends on this round's commits.

## 4. Issue dispositions, cell by cell

### 4.2 Issue #82 — `external-fix` ordering (row state: seeded → external-ref-recorded → Step 5)

**The gap.** §3.9's "seeded → Step 3 → Step 5" ordering breaks when the action's own content depends
on this round's commits (a PR-description test count, a file count, a diff stat) — performing it
literally "in Step 3, before moving on" writes a number the round's own Step 4 work is about to
invalidate.

**The edge.** Step 3's `external-fix` bullet no longer mandates "now, in Step 3" unconditionally.
The row's `external_action` is now classified before it is performed: an action whose content is
independent of this round's commits (a pointer to a manifest, a policy statement, anything not
citing a number/count/stat this round's own fix might move) is still performed in Step 3, same as
before. An action whose content **depends on this round's own commits** is deferred: performed
**after Step 4, before Step 5** — the one invariant that actually matters is unchanged and is now
stated as the invariant rather than as a step number: **`external_ref` must be recorded before
Step 5's reply step runs.** Nothing about the Declined/Agreed rule-5 pause changes; this is purely a
same-round ordering fix inside Step 3's own text. `review-analyst.md`'s `external_action` field is
free text either way — the classification is the orchestrator's own read of it (does this action's
content cite a number, count, or stat this round's own commits might move?), not a new required
field on the analyst's return, since widening the analyst's schema is out of this file's scope
(`agents/*.md`).

### 4.3 Issue #83 — `reply_draft` overwrite authority (row state: fixed → challenged, draft now stale)

This authority is wired through Step 4 and operating rule 2: when this round's Step 4 fix or
challenger result invalidates a threaded current-round row's seeded draft, Step 4 sends only that
affected row to `update-reply-draft.sh` before Step 5, using persisted evidence to describe the
final landing outcome; the double-`REFUTED` drop-the-fix row gets its draft from
`record-decision.sh drop` instead. It is delivered through Step 5 as the current state-file draft.
An uninterrupted dispatch also identifies overwritten comment ids; a resumed dispatch reruns the
same comparison and updater before trusting the durable draft, then truthfully omits overwrite
metadata that was never persisted.

### 4.4 Issue #114 — analyst/challenger boundary-report hatch (row state: n/a — a dispatch-return
routing gap, not a ledger-row state)

**The gap.** Rule 5's plain-line hatch ("one plain line in place of the role's normal final message")
is unreachable for the analyst and the challenger: their returns are piped straight into
`seed-round.sh` / `record-challenger.sh` before anything checks whether the return is the hatch
rather than a malformed schema. Both scripts reject a non-array with their own error token
(`SEED_ERROR` / `CHALLENGER_ERROR`), and rule 5 itself already documented — accurately — that
neither error is evidence for pause point 9, without saying what *should* happen instead. A second,
smaller defect rides along: rule 5 attributed one shared routing rule ("message the same role, re-
run") to both error tokens, when `CHALLENGER_ERROR` is actually a hard stop (SKILL.md's Step 4 text),
not a re-ask.

**The edge, closed in rule 5 itself** (this is the one issue among the six whose fix lands entirely
inside this file's editable rule-5 text, no other section needed): before either return is ever
handed to its script, check whether it has **the hatch's own shape — a single non-empty line that
does not parse as JSON**, which is what `<SUBAGENT-STOP>` produces. Everything else goes to the
script.

**The discriminator that stood here first was "does it parse as a JSON array", and it was unsound.**
The argument for it was that both role schemas are always JSON arrays — `review-analyst.md`'s
verdicts array, `review-challenger.md`'s `[{sha, verdict, failure_scenario, notes}]` array — so any
non-array must be the hatch. That is a non-sequitur: the discriminator runs on every return but can
only FIRE on a non-conforming one, and among those, "not an array" describes the hatch *and* every ordinary
outer-shape error an LLM produces — a bare object (which the analyst brief forbids by name), `null`,
a fenced ```json block, a prose preamble before the array. Measured against `seed-round.sh`'s own
outer-shape gate, all four already produced `SEED_ERROR=verdicts file must contain exactly one JSON array`, which
rule 5 routes as re-askable. So the wide test took the commonest failure shapes off a path that
handled them correctly and cheaply, and sent them to a pause point whose required content (what the
role asked for, why it needs it, which boundary it crosses) a code fence cannot supply.

The narrow test keeps what the interception is actually for. It cannot be dropped in favour of the
script: `seed-round.sh` emits that same token for a genuine one-line hatch, so it cannot discriminate
either — that is issue #114's real content, and it survives.

The one residual is **not** in the safe direction, and an earlier revision of this paragraph said it
was. A hatch written across several lines clears the check, reaches the script, and returns the
outer-shape `SEED_ERROR`, whose route is a re-ask for the missing fields — so the role is asked to
conform right after saying it could not, which SKILL.md's own `<SUBAGENT-STOP>` block names as how a
role ends up fabricating a plausible success payload. That is worse than the pause it replaces, not
safer: a fabricated conforming array seeds silently. Nor is it self-limiting — Step 2's re-ask carries
no attempt cap, so a role that returns a multi-line hatch again is re-asked again. What bounds the cost
is only that one line is the shape `<SUBAGENT-STOP>` asks for, so the recognised case is the documented
one.

Rule 5's own text now states this check ahead of both scripts, and separately restates
each script's own actual routing on the failure it can still legitimately produce once real hatches
are intercepted first: `SEED_ERROR` → message the analyst for what's missing, re-run;
`CHALLENGER_ERROR` → hard stop, per Step 4's own text, never "record half of it."

### 4.5 Issue #69 — multi-sha "drop the fix" revert ordering (row state: challenged/REFUTED ×2 →
pause point 3 → drop-the-fix's revert)

**The gap.** Step 4's "drop the fix" option builds the shas to revert as an **unordered set** — the
row's outstanding `REFUTED` `challenger` entries — and reverts them with no ordering contract. At
this pause the set is typically a superseded commit A plus its rework B (a descendant editing the same
text) — typically, not always: the pause counts outstanding `REFUTED` entries, not rounds, so two
same-round fix commits both refuted reach it as a set too, which is the shape the committer-date note
below turns on. Either way oldest-first reverting hits `git revert`'s own merge-conflict path
reliably: reverting A
first tries to apply A's inverse against a tree B has already changed, which conflicts whenever B
touched overlapping lines — exactly the shape "rework of the same claim" describes. Reproduced
end-to-end (scratch repo, base→A→B all touching one line): oldest-first leaves the tree `UU` mid-
revert; newest-first (`revert B`, then `revert A`) lands clean, both commits, byte-identical to
pre-A content.

**The ordering contract this file adds** (Pause point 3's own text now names it, since the mechanics
of "drop the fix" are owned by Step 4's text, out of this file's editing scope, and Pause point 3's
bullet is the one place in the pause-point list that already names this option by name):

> When "drop the fix" reverts more than one sha, order them **newest-first / descendant-first**
> before dispatching any revert — topologically, and **bounded to the set you are reverting**. Two
> steps: normalize each outstanding `REFUTED` sha to full form with `git rev-parse --verify --quiet
> '<sha>^{commit}'`, then, with that newline-separated set in `set`, read the order off
> `git rev-list --topo-order ${set} | grep -Fx -f <(printf '%s\n' "${set}")`.
>
> `git rev-list --topo-order <shas>` **alone is not that order**: rev-list walks ancestors, so it
> also
> emits every commit reachable from those shas. Measured on a scratch `base→A→B→C` asking for
> `{A, C}`: four shas out, including `B` (not in the set) and `base` (not even in the range) — feed
> that to a revert loop and it reverts commits nobody refuted. The `grep -Fx` keeps only the input
> set
> while preserving rev-list's relative order, and the normalization is what makes it match at all:
> rev-list prints 40 chars, so an abbreviated input sha would silently drop out of the output.
>
> **Do not reach for `--no-walk` / `--no-walk=sorted` instead.** It bounds the output correctly and
> then orders by *committer date*, which is not ancestry. Two measured failure modes:
>
> - Commits sharing a committer **second** fall back to **argument order**, so the ordering silently
>   becomes whatever the caller happened to pass — ledger order included. Measured in both argument
>   orders on a pair stamped with one identical second: `sorted` returned each order it was given,
>   while the filtered `--topo-order` returned descendant-first both times.
> - A descendant whose committer date is *older* than its ancestor's is emitted **ancestor first**,
>   regardless of argument order — exactly the oldest-first order §4.5 proves conflicts.
>
> The reason not to use it is that whether the first mode bites is a **race**, not a property of the
> input — and the losing side of that race is the ordinary one. This contract's input set is the
> row's
> outstanding `REFUTED` *fix* shas, not the revert commits it is about to produce, and two commits
> scripted back-to-back land in the same second unless something slow happens between them.
> Repeated `git rebase` runs that each rewrote one ancestor and one descendant stamped both with a
> single committer second, and `sorted` emitted the **ancestor first** for the argument order
> `(ancestor, descendant)`. Interleaving other commands separated the timestamps and happened to
> order them correctly. The filtered `--topo-order` remained descendant-first.
>
> One construction note, since the obvious way to force the second mode does not work: it needs
> `GIT_COMMITTER_DATE` set explicitly. `git commit --amend --date=<older>` moves only the AUTHOR
> date
> and resets the committer date to now, so that recipe orders correctly and proves nothing.
>
> Revert one `--no-commit` +
> `git commit` pair per sha, in that order, per Step 4's existing revert-commit rules (never-amend,
> Conventional Commits subject). **Any non-zero exit from `git revert --no-commit` is a
> stop-and-report, not something to resolve locally** — the tree is left mid-revert; do not attempt
> to hand-resolve the conflict markers and commit through them.
>
> The condition is the **exit status**, not a porcelain code. An earlier revision said "`git status
> --porcelain` shows `UU`", and `UU` is only one of the shapes a revert conflict takes: measured,
> `AA`
> (add/add — reverting a delete a later commit re-added), and `DU` and `UD` (modify/delete, both
> orientations), all at exit 1, all with `.git/REVERT_HEAD` present. An executor grepping for `UU`
> misses those and hand-resolves through a conflict this contract exists to forbid. Porcelain v1
> also
> carries no in-progress-revert marker to key on — measured, `git status --short --branch` prints a
> bare `## main` mid-revert — which is the second reason the exit status is the condition and the
> porcelain is only the report. So report **every** unmerged path: `git diff --name-only
> --diff-filter=U` plus the full `git status --porcelain`.
>
> Two measured boundaries. A revert whose change is already undone exits **0** with an empty
> porcelain
> and nothing staged, so treat "zero exit, nothing staged" as its own stop rather than proceeding
> into
> a `git commit` with nothing to commit. And a dirty-tree refusal exits **128**; that over-triggers
> this rule, harmlessly, because the routing below is already where a dirty tree belongs.
>
> Report the conflict, the shas
> involved, and `git status --porcelain`'s own output, and treat it the same as any other Step 4
> checkout-state PAUSE (fix-preflight's `kind=checkout` branch: this loop has already produced
> commits on this row, so a rebase/reset out of the conflict is never the answer — see Step 4's
> preflight rules). This applies whenever the set has more than one member; the modal single-sha
> case (only one outstanding `REFUTED` entry to drop) has no ordering question at all.

Since review-fixer's role was removed and Step 4 is now the orchestrator's own work (not a dispatch
whose brief this matrix would need to shape), there is no separate agent doc to update for this
edge — the ordering rule above is binding on whoever executes Step 4's revert, i.e. the orchestrator
itself, the same party this whole document addresses.

## 5. Contract

`scripts/tests/closeout-matrix-contract.bats` pins this file against the scripts, and against itself,
so it cannot silently drift the way SKILL.md's own restated predicates did (State file section, "the
proceeds derivation" — five prior restatements, five drifts):

- every `source` value `seed-round.sh` derives (its seeding-time `source` ternary) has a row in
  compared — measured: a source added to that skip arm alone leaves the pin green, while the same
  literal added to the ternary fails it. That arm cannot hold a vocabulary of its own in practice,
  since the ternary is the only place a row's `source` is assigned and a value has to come from
  there first, which is why the pin reads one side; `extract_code_sources`'s own comment in the test
  file says the same;
- every `verdict` value `seed-round.sh`'s Validation 1 switch accepts has
  a row in §1.2's table here — this is the direction that makes adding an eighth verdict, analyst-
  or orchestrator-sourced, force this file to grow with it, per this task's own commissioning intent;
- §2's tick grid and §1.2's "Legal `source`s" column state the same pair set, compared cell by cell.
  This file says the same thing twice in two shapes, and that is the drift nothing else here catches.
  It replaced a count of ✓ marks, which was blind to the case that matters: *moving* a tick keeps the
  count at 13 while licensing a pair §1.2 forbids. Both negative controls in that file demonstrate
  exactly that — the count reads 19 before and after, and the comparison fails.

- §3.6's `defer` transition set agrees with SKILL.md's own statements of it. This is the only pin here
  that is not a vocabulary comparison: it pins a TRANSITION, and it exists because round 4 of this PR's
  own review loop found §3.6 offering a wider set than the loop accepts and the existing pins could
  not see it. It asserts the ABSENCE of other verdicts from each conversion statement rather than
  an exact string for the permitted set; earlier string comparisons passed widened rules. Its own
  bound is stated in
  `lib/extract_defer_set.py`, in three measured groups — a non-verdict token, a real verdict spelled so
  the token match misses it, and a verdict outside the tail window. Only the first is refused downstream,
  by `validate-state.sh`'s `VERDICTS` enum; the others have no backstop when the smuggled verdict is
  `ci-fix`.

A value on one side with no matching row on the other — or, for the transition pin, a set that differs
between its sites or from what §3.6 says — is the drift this file exists to prevent. See that test
file's own header for exactly how each direction is extracted and compared, and its negative controls
for the mutants each pin is known to catch.
