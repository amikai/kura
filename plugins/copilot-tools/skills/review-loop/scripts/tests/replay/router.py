#!/usr/bin/env python3
"""router.py -- the review-loop orchestrator's routing rules, as one table of pure functions.

This is the central table for SKILL.md routing decisions covered by the replay harness. Every
trace in `../traces/*.json` names one entry of `DECISIONS` below and gets replayed through it by
`run_trace.py`; nothing in a trace file or in `replay.bats` re-implements a rule itself. Source pins
below identify decisions that also mirror production scripts. Production-owned decisions omitted
from this table are tested by their own script suites. A trace that starts failing after a genuine
rule change is telling you its `expected` block is stale, not that the harness is broken.

Each function takes a plain-data `input` dict (JSON-shaped: the trace file's own `input` object)
and returns a plain-data `dict` (JSON-shaped) that the trace's `expected` block is compared against
key-for-key. Keep both directions boring and serializable -- that is what lets a trace be a JSON
file with no code in it.

The decisions below are not the whole of SKILL.md's routing (Step 5's dispatch modes and
Step 2's seeding rules have no representation here), only the ones this program's traces exercise.
Add a function and a `DECISIONS` entry for a new rule rather than folding it into an existing one.
"""

from __future__ import annotations


# --------------------------------------------------------------------------------------------
# Rule 1 (Operating rules) -- a `name` argument replaces the role entirely.
#
# incidents.md Rule 1 / SKILL.md's operating rules: a dispatch carrying both `subagent_type` and a
# `name` argument can produce a general-purpose teammate that never loads the constrained role at
# all. The impostor calls `Skill: copilot-tools:review-loop` and then dispatches `Agent` calls of
# its own -- a leaf role does neither. This function is the
# detector SKILL.md names: "the symptom to watch for in any agent report is the pair
# `Skill: copilot-tools:review-loop` followed by `Agent` calls."
def rule1_role_substitution(inp):
    calls = inp["tool_calls"]  # chronological list of tool-call names as strings
    seen_skill_dispatch = False
    for name in calls:
        if name == "Skill: copilot-tools:review-loop":
            seen_skill_dispatch = True
        elif name == "Agent" and seen_skill_dispatch:
            return {"decision": "REJECT_RETURN", "reason": "role substitution detected (rule 1)"}
    return {"decision": "ACCEPT_RETURN", "reason": None}


# --------------------------------------------------------------------------------------------
# Step 3 -- route the analyst's verdict array.
def step3_route_verdicts(inp):
    verdicts = inp["verdicts"]  # list of verdict strings for this round's ledger rows
    if not verdicts:
        return {"decision": "EMPTY_VERDICT_PATH"}
    if "defer" in verdicts:
        return {"decision": "PAUSE_DEFER"}
    if any(v in ("accept", "refine") for v in verdicts):
        return {"decision": "DISPATCH_STEP4"}
    # Only push-back / followup / external-fix rows remain.
    if all(v in ("push-back", "followup", "external-fix") for v in verdicts):
        return {"decision": "SKIP_TO_STEP5"}
    raise ValueError(f"unrouted verdict shape: {verdicts!r}")


# --------------------------------------------------------------------------------------------
# Step 4 -- the challenger loop for one ledger row.
#
# "REFUTED (1st) -> rework; REFUTED (2nd, same item) -> PAUSE" (README's loop diagram; SKILL.md
# Step 4 pause point 3). The count is of OUTSTANDING `REFUTED` entries -- ones no later `CONFIRMED`
# commit in the same row has superseded -- not of every `REFUTED` entry ever appended, since a
# rework's whole point is that its `CONFIRMED` commit supersedes the `REFUTED` one it replaces
# without erasing it from the append-only `challenger` array. SKILL.md's sanity-check chain: a
# comment addressed by `a94305d` (`REFUTED`), reworked into `54f19f6` (`CONFIRMED`) -- outstanding
# count resets to 0 there, and the row proceeds, even though the array still holds the earlier
# `REFUTED` entry as history.
def step4_challenger_route(inp):
    history = inp["history"]  # chronological list of "CONFIRMED" / "REFUTED", one per commit
    outstanding = 0
    for verdict in history:
        if verdict == "CONFIRMED":
            outstanding = 0
        elif verdict == "REFUTED":
            outstanding += 1
        else:
            raise ValueError(f"unknown challenger verdict: {verdict!r}")
    if outstanding == 0:
        decision = "PROCEED"
    elif outstanding == 1:
        decision = "REWORK"
    else:
        decision = "PAUSE_DOUBLE_REFUTED"
    return {"decision": decision, "outstanding_refuted": outstanding}


# --------------------------------------------------------------------------------------------
# Skill-entry resume -- union ledger/extra_commits work routing.
#
# This models the bounded decision region between state/seeding-gap validation and the older
# zero-ledger empty-verdict shortcut. Inputs are facts already derived from durable state and
# session_head..HEAD reconciliation; this table pins their priority, not the Git implementation.
def resume_extra_commits(inp):
    if inp["phase"] not in ("review-received", "fixed"):
        raise ValueError(f"unsupported seeded resume phase: {inp['phase']!r}")
    if not isinstance(inp["processed_reviews_present"], bool):
        raise ValueError("processed_reviews_present must be boolean")
    if not inp["processed_reviews_present"]:
        raise ValueError("processed_reviews entry must exist for seeded resume")
    rows = inp["current_round_ledger_rows"]
    if not isinstance(rows, int) or isinstance(rows, bool) or rows < 0:
        raise ValueError("current_round_ledger_rows must be a non-negative integer")
    flags = ("unresolved_defer", "unrecorded_commit", "unchallenged_extra",
             "all_extras_proceeding")
    if any(not isinstance(inp[name], bool) for name in flags):
        raise ValueError("resume work flags must be boolean")
    if any(not isinstance(inp.get(name, False), bool)
           for name in ("overview_of_unprocessed_review", "overview_of_round_review")):
        raise ValueError("resume work flags must be boolean")
    depths = inp["refuted_extra_leaf_depths"]
    if (not isinstance(depths, list)
            or any(not isinstance(depth, int) or isinstance(depth, bool) or depth < 1
                   for depth in depths)):
        raise ValueError(
            "refuted_extra_leaf_depths must be a list of positive non-boolean integers"
        )

    if inp["unresolved_defer"]:
        return {"decision": "PAUSE_DEFER"}
    if inp["unrecorded_commit"]:
        return {"decision": "PAUSE_UNATTRIBUTED_COMMIT"}
    if inp["unchallenged_extra"]:
        return {"decision": "CHALLENGE_EXTRA"}
    if any(depth >= 2 for depth in depths):
        return {"decision": "PAUSE_DOUBLE_REFUTED"}
    if depths:
        return {"decision": "REWORK_EXTRA"}
    if rows > 0:
        return {"decision": "CONTINUE_LEDGER_RESUME"}
    if inp["all_extras_proceeding"]:
        return {"decision": "FULL_CLOSE"}
    # A round that Step 6's previously_missed route seeded has no rows and no extras until its
    # first fix commit, so it looks like no work; the live overview of a review in this round's
    # processed_reviews entry tells the two apart; a review in that overview JSON that no round
    # processed pauses, as the gate's previously_missed_unprocessed does.
    if inp.get("overview_of_unprocessed_review", False):
        return {"decision": "PAUSE_PREVIOUSLY_MISSED_UNPROCESSED"}
    if inp.get("overview_of_round_review", False):
        return {"decision": "REDISPATCH_OVERVIEW_ANALYST"}
    return {"decision": "EMPTY_VERDICT_PATH"}


# --------------------------------------------------------------------------------------------
# Step 6 -- shared replay input vocabulary.

POLL_STATES = frozenset({"new_reviews", "quiet"})
READ_ERROR_STAGES = frozenset({
    "state@cap",
    "state@processed-reviews",
    "poll",
    "live-head@first",
    "ci-gate",
    "sweep",
    "review-head",
    "review-overview",
    "live-head@reread",
})
READ_ERROR_BARE_ALIASES = {
    "state": "state@cap",
    "poll": "poll",
    "live-head": "live-head@first",
    "ci-gate": "ci-gate",
    "sweep": "sweep",
    "review-head": "review-head",
    "review-overview": "review-overview",
}
READ_ERROR_SOURCES = {
    "state@cap": "state",
    "state@processed-reviews": "state",
    "poll": "poll",
    "live-head@first": "live-head",
    "ci-gate": "ci-gate",
    "sweep": "sweep",
    "review-head": "review-head",
    "review-overview": "review-overview",
    "live-head@reread": "live-head",
}


def _poll_state(inp):
    if "poll" not in inp:
        raise ValueError("missing poll state")
    poll = inp["poll"]
    if not isinstance(poll, str) or poll not in POLL_STATES:
        raise ValueError(f"unknown poll state: {poll!r}")
    return poll


def _read_error_stage(inp):
    if "read_error" not in inp:
        return None
    value = inp["read_error"]
    if isinstance(value, str):
        try:
            return READ_ERROR_BARE_ALIASES[value]
        except KeyError:
            raise ValueError(f"unknown read_error stage: {value!r}") from None
    if not isinstance(value, dict) or set(value) != {"stage"}:
        raise ValueError("read_error must be a known bare string or exact {'stage': <value>} object")
    stage = value["stage"]
    if not isinstance(stage, str) or stage not in READ_ERROR_STAGES:
        raise ValueError(f"unknown read_error stage: {stage!r}")
    return stage


# --------------------------------------------------------------------------------------------
# Step 6 -- the termination gate.
#
# Step 6 runs `scripts/terminate-gate.sh` and routes on that script's single decision line. This
# function models the script's decision order, and the Step 6 pin below covers that routing. A
# `read_error` is checked where its corresponding script read occurs, so a later failed read never
# outranks an earlier decision.
#
# Rules this function encodes:
#
#   * A Step 3 empty-verdict entry reads the live head, then checks Actions-run liveness for that
#     head after the quiet poll. An active run or a completed run still inside its grace period
#     returns NOT_CONVERGED before CI or sweep reads. A Step 1 quiet entry has no current-round
#     processed review and skips this check because watch-review.sh already enforced its review
#     grace.
#   * The state file's own `head_sha` is not compared. The values compared are the live head and
#     the sha a PROCESSED review was made against (the first, newest-first, that equals the live
#     head, else the newest's). `head_reviewed` is the head of a review in `processed_reviews`,
#     i.e. one this loop has already handled. For it to equal a third party's commit, the loop must
#     have processed a review OF that commit, so the content has been reviewed and its comments
#     closed out; `head_sha` recording an earlier push adds nothing. When the third-party commit
#     has NOT been reviewed, `head_reviewed != head_live` fires on its own
#     (`traces/step6-third-party-push-*.json` is the case where `head_sha` and the live head
#     disagree).
#   * The gate takes no claim from anyone (it re-derives every input itself), so it has no branch
#     for a fresh read that contradicts a claim.
def step6_termination_gate(inp):
    # A read error is raised WHERE THE SCRIPT PERFORMS THAT READ, not up front: terminate-gate.sh's
    # `step6_termination_gate` pinned region performs the cap check immediately after the initial
    # `state@cap` reads and only then polls, reads the live head, runs ci-gate, sweeps and reads the
    # review head. So a run AT the cap whose later sweep read fails exits TERMINATE_ROUND_CAP without
    # ever attempting that read, and this function must answer the same. Only `state@cap`
    # precedes the cap. `state@processed-reviews` is the later state read after the sweep decisions.
    read_error = _read_error_stage(inp)

    def gate_error(stage):
        return {"decision": "GATE_ERROR", "source": READ_ERROR_SOURCES[stage]}

    if read_error == "state@cap":
        return gate_error(read_error)

    round_n = inp.get("round")
    round_cap = inp.get("round_cap")
    if round_n is not None and round_cap is not None and round_n >= round_cap:
        return {"decision": "TERMINATE_ROUND_CAP", "round": round_n, "cap": round_cap}

    if read_error == "poll":
        return gate_error(read_error)
    if _poll_state(inp) == "new_reviews":
        return {"decision": "NOT_CONVERGED", "reason": "new_review"}

    if read_error == "live-head@first":
        return gate_error(read_error)
    if read_error == "ci-gate":
        return gate_error(read_error)
    ci = inp["ci"]  # "green" | "pending" | "failing"
    if ci == "pending":
        return {"decision": "NOT_CONVERGED", "reason": "ci_pending"}
    if ci == "failing":
        return {"decision": "NOT_CONVERGED", "reason": "ci_failing"}
    if ci != "green":
        raise ValueError(f"unknown ci state: {ci!r}")

    if read_error == "sweep":
        return gate_error(read_error)
    unresolved = inp["unresolved"]
    foreign = inp["foreign"]
    foreign_human = inp["foreign_human"]

    if foreign_human > 0:
        return {"decision": "PAUSE_HUMAN_THREAD", "threads": foreign_human}
    if inp.get("sweep_incomplete"):
        return {"decision": "NOT_CONVERGED", "reason": "sweep_incomplete"}
    if unresolved - foreign > 0:
        return {"decision": "NOT_CONVERGED", "reason": "unresolved_threads",
                "count": unresolved - foreign}
    if foreign > 0:
        return {"decision": "NOT_CONVERGED", "reason": "foreign_bot_thread", "count": foreign}

    if read_error == "state@processed-reviews":
        return gate_error(read_error)
    if read_error == "review-head":
        return gate_error(read_error)
    # `head_reviewed` is the commit_id the script settles on after walking processed review ids
    # newest-first: the first one equal to `head_live`, else the newest's. Taking only the newest
    # review would livelock when a late review of an older commit is the newest. The model takes
    # that settled value as its input; the walk itself is the script's, not routing.
    if inp["head_reviewed"] != inp["head_live"]:
        return {"decision": "NOT_CONVERGED", "reason": "head_unreviewed"}

    # Copilot lists findings in unchanged code only under its overview's Previously missed section,
    # with no inline thread, so a reviewed head can still carry open findings. `previously_missed`
    # is review-overview.sh's count for the live head; absent means 0. The read happens here, but
    # the count is branched on only after the head re-read below, so a push during the gate is
    # reported as a head move rather than routed with the count read for the earlier head.
    if read_error == "review-overview":
        return gate_error(read_error)

    # The head is re-read here, immediately before the decision, and must not have moved. The
    # comparison above does not cover this: `head_reviewed` is the review's own `commit_id`, a
    # historical value no later push moves, and `head_live` was read at the top of --deep mode --
    # minutes earlier, since ci-gate's poll budget, the sweep and review-head all run in between. A
    # push landing in that window leaves BOTH sides of the comparison above at their pre-push
    # values, so they match and the gate would report convergence against a sha that is not the
    # head any more. Only a second read sees it, so the model needs a second input.
    #
    # `head_live_now` defaults to `head_live`. A trace that omits the re-read field replays as "the
    # head did not move" and does not raise.
    if read_error == "live-head@reread":
        return gate_error(read_error)
    head_live_now = inp.get("head_live_now", inp["head_live"])
    if head_live_now != inp["head_live"]:
        return {"decision": "NOT_CONVERGED", "reason": "head_moved_during_gate"}

    # An overview from a review absent from processed_reviews has inline comments with no ledger
    # rows, so Step 6 cannot seed it with no comments; it pauses instead.
    if inp.get("previously_missed", 0) > 0:
        if inp.get("previously_missed_unprocessed", False):
            return {"decision": "NOT_CONVERGED", "reason": "previously_missed_unprocessed"}
        return {"decision": "NOT_CONVERGED", "reason": "previously_missed"}

    return {"decision": "TERMINATE_CONVERGED"}


# --------------------------------------------------------------------------------------------
# Step 6 -- terminate-gate.sh's PLAIN mode, the other half.
#
# `step6_termination_gate` above models `--deep` only. This function models the mode Step 6 calls
# on the ordinary path (Entry A: a content round close-round.sh closed). It returns outcomes the
# deep model cannot: `TERMINATE_NO_PROGRESS`, which the termination handoff treats like the other
# terminate outcomes, and `NOT_CONVERGED reason=await_monitor`, which sends the reader back to
# Step 1.
#
# Plain-mode order, as terminate-gate.sh's own block runs it (its stop-rule write, then):
#
#   0. state read fails                       -> GATE_ERROR source=state
#   1. round >= round_cap                     -> TERMINATE_ROUND_CAP
#   2. no_progress_streak >= no_progress_limit -> TERMINATE_NO_PROGRESS
#   3. poll read fails                        -> GATE_ERROR source=poll
#   4. poll says NEW_REVIEWS                  -> NOT_CONVERGED reason=new_review
#   5. poll says NO_NEW_REVIEW                -> NOT_CONVERGED reason=await_monitor
#
# The `PROGRESS fired=...` line the script prints between steps 2 and 3 is an audit line, not a
# decision -- SKILL.md reads it to decide whether to add the followup directive to the next analyst
# dispatch. It is deliberately not modelled here: this function answers which DECISION line comes
# back, and `fired` changes none of them.
#
# Plain mode never reads the live head, never runs ci-gate and never sweeps. That is not an
# omission in this model; it is why Entry B exists at all, and why `NO_NEW_REVIEW` means something
# different in each mode -- here it ends the call with `await_monitor`, while in deep mode it is a
# deliberate fall-through (`NO_NEW_REVIEW) : ;;`) to the live-head, CI and sweep checks.
def step6_plain_mode_stop_rules(inp):
    read_error = _read_error_stage(inp)
    if read_error not in (None, "state@cap", "poll"):
        raise ValueError(f"read_error stage {read_error!r} is not reachable in plain mode")
    if read_error == "state@cap":
        return {"decision": "GATE_ERROR", "source": "state"}

    round_n = inp["round"]
    round_cap = inp["round_cap"]
    if round_n >= round_cap:
        return {"decision": "TERMINATE_ROUND_CAP", "round": round_n, "cap": round_cap}

    streak = inp["no_progress_streak"]
    limit = inp["no_progress_limit"]
    if streak >= limit:
        return {"decision": "TERMINATE_NO_PROGRESS", "round": round_n,
                "streak": streak, "limit": limit}

    if read_error == "poll":
        return {"decision": "GATE_ERROR", "source": "poll"}
    poll = _poll_state(inp)
    if poll == "new_reviews":
        return {"decision": "NOT_CONVERGED", "reason": "new_review"}
    return {"decision": "NOT_CONVERGED", "reason": "await_monitor"}


DECISIONS = {
    "rule1_role_substitution": rule1_role_substitution,
    "step3_route_verdicts": step3_route_verdicts,
    "step4_challenger_route": step4_challenger_route,
    "resume_extra_commits": resume_extra_commits,
    "step6_termination_gate": step6_termination_gate,
    "step6_plain_mode_stop_rules": step6_plain_mode_stop_rules,
}


# --------------------------------------------------------------------------------------------
# SKILL.md pin table. Every function above is a hand reimplementation of a SKILL.md rule, and
# without a pin nothing detects the two drifting apart once SKILL.md's own wording of that rule
# changes.
#
# For each router rule this names the SKILL.md region it derives from, delimited by `start`/`end`
# TEXT -- an exact, whole-line anchor, never a line number (`no_positional_line_refs.py` exists in
# this suite to forbid exactly that shape in prose, and this table would violate it if it named a
# line instead) -- plus a `sha256` of the region text the router rule is verified against.
# `scripts/tests/lib/skill_pin_check.py` recomputes the digest of the live region and compares;
# `router-skill-pin-contract.bats` is what fails the suite on a mismatch.
#
# What changing this table means, and what it does not: a hash mismatch means SKILL.md's wording
# of the pinned rule has moved since a human last read it against the router function above. THE
# FIX IS TO RE-READ THE RULE, NOT TO RE-HASH IT -- update the corresponding `DECISIONS` function
# (and its traces) to match what SKILL.md now says, THEN paste in the new digest. A digest updated
# without that reading is a false attestation that the router still agrees with the doc, and is
# the exact failure mode this table exists to make impossible to do by accident: the checker's own
# failure message says so.
#
# `end` is the first line NOT included in the region (typically the next heading at the same or a
# shallower level); `start` is the first line included. Both must match a SKILL.md line exactly
# (after trailing-whitespace stripping) or the checker treats that as a hard error in its own
# right -- an anchor that cannot be found is at least as informative a failure as a hash mismatch,
# and must never be read as "region absent, nothing to check."
_SKILL_REGIONS = {
    # The router models only the priority of the seeded-resume outcomes; the prose stays
    # authoritative for Git reconciliation, recorder invocation and clerk dispatch. Its inputs are
    # facts already derived from durable state and session_head..HEAD reconciliation, so how the
    # region derives them does not move this table. Resume check 4 sends a ledger row with two or
    # more unsuperseded REFUTED entries back to the pause; this function hands ledger rows to
    # CONTINUE_LEDGER_RESUME, and step4_challenger_route applies the same outstanding >= 2
    # threshold.
    "resume_extra_commits": {
        "start": "### Resuming a seeded round: detect work across both stores",
        "end": "5. If every current-round row and extra entry has cleared checks 1–4 above — no unresolved defer, no",
        "sha256": "c0a8111b5a3285f9cd289f4ecff4301e900bfd57d1c9657bdee89555731519e3",
    },
    # The region names the symptom pair `Skill: copilot-tools:review-loop` then `Agent`, which is
    # the sequence this function detects.
    "rule1_role_substitution": {
        "start": "1. **Dispatch roles by name, never override their model, and never pass a `name`.** Invoke via the",
        "end": "2. **Within this loop's own review surface, the bundled scripts are the only correct way to touch",
        "sha256": "ebf1859e466a2c5d49611f2c3c35fcfd2f9c4581b9adffaf4cfd1305134f546d",
    },
    # The router answers WHICH STEP IS NEXT for a verdict set. The region's rules about what happens
    # within a row already bound for a step do not route: the external-fix ordering rule (an action
    # whose content depends on this round's own commits runs after Step 4) and what a defer pick
    # records (`user_decision`, and a `reply_draft` for a `push-back` pick on a threaded row).
    # `defer` pauses, and the user's picks convert each defer into accept/refine/push-back.
    "step3_route_verdicts": {
        "start": "## Step 3 — Route verdicts",
        "end": "## Step 4 — Fix, then challenge",
        # The empty path runs close-round.sh in empty-verdict mode and then close-round-metrics.sh
        # with its contract pathspecs. Both decide how the close runs after the empty path's
        # outcome, not which step follows a verdict set.
        "sha256": "6b35f381e084db4cc2b092bd0e2a20aa9185a2326c32ab1455b8a170a19b1f2e",
    },
    # PROCEED / REWORK / PAUSE_DOUBLE_REFUTED partition on the count of outstanding REFUTED entries,
    # read from the chronological challenger verdicts alone. The pause starts at the second
    # outstanding entry and any further one after a rework pauses again, which is the outstanding
    # >= 2 threshold this function encodes. The rest of the region does not bear on that count:
    # where an accept-the-risk override is recorded (`risk_override`), how a rework links a
    # superseded `extra_commits` sha (`supersedes`), the reply-draft correction through
    # update-reply-draft.sh, and close-round.sh as the actor for push and reply. Which options the
    # pause offers (no drop on a ci row) is the user's pick after PAUSE_DOUBLE_REFUTED, not routing,
    # and so is the replacement reply_draft that record-decision.sh drop writes with the push-back
    # verdict.
    "step4_challenger_route": {
        "start": "### Every commit goes to the challenger",
        "end": "## Step 5 — Close the round: run close-round.sh",
        "sha256": "bce22958573f5705ced990a2ce994c581c019021900af0e528e8a2230abc9d2b",
    },
    # `step6_termination_gate` models `--deep` mode against terminate-gate.sh's control flow (the
    # script pins below), and `step6_plain_mode_stop_rules` models plain mode, where the no-progress
    # streak stop lives. Both pins point at this region because Step 6 routes the tokens either mode
    # returns. The script's freshness read settles `head_reviewed` before the model sees it; see the
    # comment at that comparison.
    #
    # The termination handoff (summarizer, archive-state.sh, then the delete) runs after a
    # TERMINATE_* token, and the advance routes' advance-round.sh state write runs after a
    # NOT_CONVERGED token, so neither routes anything here.
    #
    # Step 6's opening paragraph also says which contract pathspecs to pass to
    # close-round-metrics.sh. That script runs before the gate and writes the round's
    # contract_line_delta, comments_per_review and baseline; terminate-gate.sh's plain mode derives
    # no_progress_streak from them and polls from that baseline. step6_plain_mode_stop_rules takes
    # that streak and the poll result as inputs, so the pathspec choice changes the values it
    # receives, not the order of its checks or the tokens it can return.
    #
    # The await_monitor route re-enters Step 1, whose watching write runs after the token and
    # routes nothing here. The head_unreviewed and head_moved_during_gate routes run
    # sync-pr-head.sh between advance-round.sh and Step 1; it moves the checkout and head_sha after
    # the token, so it routes nothing here either.
    "step6_termination_gate": {
        "start": "## Step 6 — Next round, or terminate",
        "end": "## Pause points (the only returns to the user)",
        "sha256": "2f640b155f0fb918016666936da8ef47798cc7e23cd7c9effafe61e0df0dfdd6",
    },
    # Same region as the entry above, deliberately: Step 6 is where the tokens of both modes are
    # routed, and this rule derives from the same text plus terminate-gate.sh's plain-mode block.
    # Each rule keeps its own pin, so an edit to the region fails every rule that shares it and
    # each of them must be re-read against the new text. Pins that share a region hash the same
    # text, so their digests are identical; `router-skill-pin-contract.bats` checks each digest.
    "step6_plain_mode_stop_rules": {
        "start": "## Step 6 — Next round, or terminate",
        "end": "## Pause points (the only returns to the user)",
        "sha256": "2f640b155f0fb918016666936da8ef47798cc7e23cd7c9effafe61e0df0dfdd6",
    },
}

ROUTER_PINS = {
    name: [{"source": "SKILL.md", **region}]
    for name, region in _SKILL_REGIONS.items()
}
ROUTER_PINS["step6_termination_gate"].extend([
    {
        "source": "scripts/terminate-gate.sh",
        "start": "# REPLAY_ROUTER_PIN_START step6_shared_state_and_policy",
        "end": "# REPLAY_ROUTER_PIN_END step6_shared_state_and_policy",
        "sha256": "c7fd588db771fc7011a397d8d1526c721eb3a50317f8d426e2208c948fe6c355",
    },
    {
        # The region is the --deep path: round cap, poll, live head, CI, sweep, reviewed head,
        # head re-read and the Previously missed overview check, in the order this function models.
        # The digest covers the region's comments too.
        "source": "scripts/terminate-gate.sh",
        "start": "# REPLAY_ROUTER_PIN_START step6_termination_gate",
        "end": "# REPLAY_ROUTER_PIN_END step6_termination_gate",
        "sha256": "71a1b1e321807821428261edf835f486224452672f9f4dfb22c24e98263bfb7b",
    },
])
ROUTER_PINS["step6_plain_mode_stop_rules"].extend([
    {
        "source": "scripts/terminate-gate.sh",
        "start": "# REPLAY_ROUTER_PIN_START step6_shared_state_and_policy",
        "end": "# REPLAY_ROUTER_PIN_END step6_shared_state_and_policy",
        "sha256": "c7fd588db771fc7011a397d8d1526c721eb3a50317f8d426e2208c948fe6c355",
    },
    {
        "source": "scripts/terminate-gate.sh",
        "start": "# REPLAY_ROUTER_PIN_START step6_plain_mode_stop_rules",
        "end": "# REPLAY_ROUTER_PIN_END step6_plain_mode_stop_rules",
        "sha256": "cf8ab96fedbd1e6bfba00baa83863374e31ce3fab5874448be23038a8de587e7",
    },
])
