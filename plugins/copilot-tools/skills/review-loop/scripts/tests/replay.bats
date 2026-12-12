#!/usr/bin/env bats
# Replays every recorded trace under `replay/traces/` through `replay/router.py`. Some decisions
# mirror production scripts and are source-pinned to them; production-only decisions such as
# mid-loop run discovery remain covered by their own script tests instead.
# See `replay/router.py`'s header for the decision table itself and `replay/run_trace.py`'s header
# for a trace file's schema and how to record a new one.
#
# This file lives at the top level of `scripts/tests/` rather than only under `replay/` so that the
# plain, non-recursive `bats scripts/tests/` this suite is normally run with (see README.md)
# actually discovers it -- `bats` does not descend into subdirectories without `-r`.
#
# One `@test` per trace file, by basename, rather than a single loop over the directory: a loop
# would report one pass/fail for the whole directory, hiding which trace regressed. Adding a trace
# means adding both the `traces/<name>.json` file and its one-line `@test` below.

REPLAY_DIR="${BATS_TEST_DIRNAME}/replay"

run_trace() {
  run python3 "${REPLAY_DIR}/run_trace.py" "${REPLAY_DIR}/traces/$1.json"
  [ "${status}" -eq 0 ]
  [[ "${output}" == "TRACE_OK id=$1" ]]
}

@test "replay: PR #97 -- Skill-then-Agent in an agent's own report is rule 1's role substitution" {
  run_trace "pr97-role-substitution"
}

@test "replay: an ordinary leaf-role report is not flagged (negative control)" {
  run_trace "rule1-legitimate-clerk-return-accepted"
}

@test "replay: Step 3 -- any defer pauses regardless of the round's other verdicts" {
  run_trace "step3-defer-pauses-regardless-of-other-verdicts"
}

@test "replay: Step 3 -- an empty verdict array still routes through a fresh gate check" {
  run_trace "step3-empty-verdict-array-still-checks-gate"
}

@test "replay: Step 3 -- any accept/refine row dispatches Step 4" {
  run_trace "step3-accept-refine-dispatches-step4"
}

@test "replay: Step 3 -- only push-back/followup/external-fix rows skip straight to Step 5" {
  run_trace "step3-only-pushback-followup-external-fix-skips-step4"
}

@test "replay: Step 4 -- a CONFIRMED rework supersedes an earlier REFUTED (a94305d/54f19f6)" {
  run_trace "step4-rework-supersedes-refuted-a94305d-54f19f6"
}

@test "replay: Step 4 -- a first REFUTED on a row triggers rework, not a pause" {
  run_trace "step4-single-refuted-triggers-rework"
}

@test "replay: Step 4 -- a second outstanding REFUTED on the same row pauses" {
  run_trace "step4-second-refuted-same-item-pauses"
}

@test "replay: resume -- unresolved defer outranks every extra-commit action" {
  run_trace "resume-extra-defer-priority"
}

@test "replay: resume -- seeded routing rejects promise-matrix phases before union work" {
  run env TESTDIR="${BATS_TEST_DIRNAME}" SKILL="${BATS_TEST_DIRNAME}/../../SKILL.md" python3 - <<'PY'
import os, pathlib, sys
sys.path.insert(0, os.path.join(os.environ["TESTDIR"], "replay"))
import router

text = pathlib.Path(os.environ["SKILL"]).read_text()
start = text.index("### Resuming a seeded round: detect work across both stores")
end = text.index("Once the current round's `processed_reviews` entry exists", start)
entry = " ".join(text[start:end].split())
assert 'Enter this seeded-union section only when `phase` is `"review-received"` or `"fixed"`.' in entry
assert 'route directly by the promise-boundary matrix before evaluating union reconciliation' in entry

base = {
    "processed_reviews_present": True,
    "current_round_ledger_rows": 0,
    "unresolved_defer": False,
    "unrecorded_commit": False,
    "unchallenged_extra": False,
    "refuted_extra_leaf_depths": [],
    "all_extras_proceeding": True,
}
for phase in ("watching", "quiet", "error", "round-closed", "ci-failed"):
    try:
        router.resume_extra_commits(dict(base, phase=phase))
    except ValueError as error:
        assert str(error) == f"unsupported seeded resume phase: {phase!r}"
    else:
        raise AssertionError(f"promise-matrix phase reached union routing: {phase}")
print("promise-matrix phases rejected before union work")
PY
  [ "${status}" -eq 0 ] || { echo "${output}"; false; }
}

@test "replay: resume -- seeded routing rejects a missing processed review entry" {
  run env TESTDIR="${BATS_TEST_DIRNAME}" python3 - <<'PY'
import os, sys
sys.path.insert(0, os.path.join(os.environ["TESTDIR"], "replay"))
import router

case = {
    "phase": "fixed",
    "processed_reviews_present": False,
    "current_round_ledger_rows": 0,
    "unresolved_defer": False,
    "unrecorded_commit": False,
    "unchallenged_extra": False,
    "refuted_extra_leaf_depths": [],
    "all_extras_proceeding": False,
}
try:
    router.resume_extra_commits(case)
except ValueError as error:
    assert str(error) == "processed_reviews entry must exist for seeded resume"
else:
    raise AssertionError("missing processed_reviews entry reached seeded resume routing")
print("missing processed review rejected")
PY
  [ "${status}" -eq 0 ] || { echo "${output}"; false; }
}

@test "replay: resume -- malformed REFUTED extra leaf depths are rejected" {
  run env TESTDIR="${BATS_TEST_DIRNAME}" python3 - <<'PY'
import os, sys
sys.path.insert(0, os.path.join(os.environ["TESTDIR"], "replay"))
import router

base = {
    "phase": "fixed",
    "processed_reviews_present": True,
    "current_round_ledger_rows": 0,
    "unresolved_defer": False,
    "unrecorded_commit": False,
    "unchallenged_extra": False,
    "refuted_extra_leaf_depths": [],
    "all_extras_proceeding": False,
}
for bad in ({}, [True], [0], [-1], ["1"]):
    candidate = dict(base, refuted_extra_leaf_depths=bad)
    try:
        router.resume_extra_commits(candidate)
    except ValueError:
        pass
    else:
        raise AssertionError(f"malformed depth field accepted: {bad!r}")
print("malformed REFUTED extra leaf depths rejected")
PY
  [ "${status}" -eq 0 ] || { echo "${output}"; false; }
}

@test "replay: resume -- unattributed commit outranks zero-ledger and extra routing" {
  run_trace "resume-extra-unattributed-zero-ledger-review-received"
}

@test "replay: resume -- unchallenged extra routes before the zero-ledger shortcut" {
  run_trace "resume-extra-unchallenged-zero-ledger-fixed"
}

@test "replay: resume -- unresolved REFUTED extra routes to rework" {
  run_trace "resume-extra-refuted-zero-ledger-review-received"
}

@test "replay: resume -- double-REFUTED extra lineage pauses" {
  run_trace "resume-extra-double-refuted-lineage-pauses"
}

@test "replay: resume -- independent REFUTED fork leaves rework separately" {
  run_trace "resume-extra-refuted-forks-rework"
}

@test "replay: resume -- mixed ledger and proceeding extras continue ledger resume" {
  run_trace "resume-extra-proceeding-mixed-ledger"
}

@test "replay: resume -- all proceeding extras require the full close" {
  run_trace "resume-extra-all-proceeding-zero-ledger-fixed"
}

@test "replay: resume -- genuine zero-work preserves the empty-verdict route" {
  run_trace "resume-extra-no-work-preserves-empty-verdict"
}

@test "resume promise and summary docs cover extra-only crash state" {
  run env SKILL="${BATS_TEST_DIRNAME}/../../SKILL.md" SUMMARIZER="${BATS_TEST_DIRNAME}/../../../../agents/loop-summarizer.md" python3 - <<'PY'
import os, re
skill = open(os.environ["SKILL"]).read()
summary = open(os.environ["SUMMARIZER"]).read()
checks = {
    "resume union work detection": re.search(r"ledger.{0,120}extra_commits|extra_commits.{0,120}ledger", skill, re.S),
    "unattributed commit pause": re.search(r"unrecorded|unattributed", skill, re.I),
    "extra challenge/rework/full close": all(re.search(p, skill, re.I) for p in
        (r"extra_commits.{0,300}challeng", r"extra_commits.{0,500}REFUTED", r"extra_commits.{0,500}full.{0,30}Step 5")),
    "absent loop_start_head counts extra shas": re.search(r"loop_start_head.{0,300}extra_commits", summary, re.I | re.S),
    "absent loop_start_head: no guessed range": re.search(r"loop_start_head.{0,200}absent.{0,300}do not guess a range", summary, re.I | re.S),
    "summary challenger includes extra entries": re.search(r"challenger.{0,300}extra_commits|extra_commits.{0,300}challenger", summary, re.I | re.S),
    "summary names persisted reason": re.search(r"extra_commits.{0,500}reason|reason.{0,500}extra_commits", summary, re.I | re.S),
}
missing = [name for name, ok in checks.items() if not ok]
if missing:
    print("missing contract clause(s): " + ", ".join(missing))
    raise SystemExit(1)
PY
  [ "${status}" -eq 0 ] || { echo "${output}"; false; }
}

@test "replay: Step 6 -- a clean quiet round whose live and reviewed heads agree terminates" {
  run_trace "step6-clean-quiet-round-terminates"
}

@test "replay: Step 6 -- an unresolved human thread is pause point 7, not a block" {
  run_trace "step6-foreign-human-thread-pauses"
}

@test "replay: Step 6 -- a third party's push whose commit was already reviewed still terminates" {
  run_trace "step6-third-party-push-already-reviewed-terminates"
}

@test "replay: Step 6 -- a push during the gate's own work blocks termination" {
  # The case construction cannot reach: `head_reviewed` is the review's
  # own historical `commit_id`, so a push landing after the gate's first live-head read leaves BOTH
  # sides of the reviewed-vs-live comparison at their pre-push values. They match, and without the
  # re-read the round would terminate against a sha that is no longer the head.
  run_trace "step6-push-during-the-gate-blocks-termination"
}

@test "replay: Step 6 -- Previously missed findings on the live head block termination" {
  run_trace "step6-previously-missed-blocks-termination"
}

@test "replay: resume -- an interrupted previously_missed round dispatches the analyst again" {
  run_trace "resume-previously-missed-round-redispatches-analyst"
}

@test "replay: resume -- an unprocessed review in the resumed overview pauses" {
  run_trace "resume-previously-missed-mixed-reviews-pauses"
}

@test "replay: Step 6 -- a Previously missed overview from an unprocessed review pauses" {
  run_trace "step6-previously-missed-unprocessed-pauses"
}

@test "replay: Step 6 -- a failed review-overview read is a gate error, never a zero count" {
  run_trace "step6-review-overview-read-error-never-converges"
}

@test "replay: Step 6 -- a push during the gate beats a Previously missed count for the old head" {
  run_trace "step6-head-moved-beats-previously-missed"
}

@test "replay: Step 6 -- a third party's push nothing has reviewed advances the round" {
  run_trace "step6-third-party-push-unreviewed-advances"
}

@test "replay: Step 6 -- the round cap terminates a round that is otherwise still converging" {
  run_trace "step6-round-cap-terminates-a-clean-round"
}

@test "replay: Step 6 -- a failed read is GATE_ERROR even when every other input is clean" {
  run_trace "step6-gate-error-never-reads-as-quiet"
}

@test "replay: Step 6 -- a read the script would never have reached does not beat the round cap" {
  run_trace "step6-round-cap-beats-a-later-read-failure"
}

@test "replay: Step 6 plain mode -- the no-progress streak terminates the loop" {
  run_trace "step6-plain-no-progress-streak-terminates"
}

@test "replay: Step 6 plain mode -- a quiet poll awaits the monitor instead of falling through" {
  run_trace "step6-plain-quiet-poll-awaits-the-monitor"
}

@test "replay: Step 6 plain mode -- a streak one below the limit does not terminate" {
  run_trace "step6-plain-streak-below-limit-does-not-terminate"
}

@test "replay: Step 6 -- a SWEEP_INCOMPLETE line outranks the unresolved count it is inside" {
  run_trace "step6-sweep-incomplete-beats-the-counts"
}

@test "replay: Step 6 -- late processed_reviews state failure occurs at its real stage" {
  run_trace "step6-late-state-read-failure"
}

@test "replay: Step 6 -- late live-head reread failure occurs at convergence reread" {
  run_trace "step6-late-live-head-reread-failure"
}

@test "replay: Step 6 -- round cap wins before a late state read and invalid poll" {
  run_trace "step6-round-cap-beats-late-state-read-failure"
}

@test "replay: Step 6 -- CI decision wins before a late live-head reread" {
  run_trace "step6-ci-decision-beats-live-head-reread-failure"
}

@test "replay: Step 6 -- sweep decision wins before a late live-head reread" {
  run_trace "step6-sweep-decision-beats-live-head-reread-failure"
}

@test "replay: Step 6 poll vocabulary is closed in both modes and validated only when reached" {
  run env TESTDIR="${BATS_TEST_DIRNAME}" python3 - <<'PY'
import os, sys
sys.path.insert(0, os.path.join(os.environ["TESTDIR"], "replay"))
import router

deep = dict(round=1, round_cap=40, ci="green", unresolved=0, foreign=0,
            foreign_human=0, sweep_incomplete=False, head_live="h", head_reviewed="h")
plain = dict(round=1, round_cap=40, no_progress_streak=0, no_progress_limit=3)
for fn, base in ((router.step6_termination_gate, deep),
                 (router.step6_plain_mode_stop_rules, plain)):
    for bad in ("typo", 1, None):
        candidate = dict(base)
        candidate["poll"] = bad
        try:
            fn(candidate)
        except ValueError:
            pass
        else:
            raise AssertionError((fn.__name__, bad))
    try:
        fn(dict(base))
    except ValueError:
        pass
    else:
        raise AssertionError((fn.__name__, "missing poll"))

assert router.step6_termination_gate(dict(deep, poll="new_reviews"))["reason"] == "new_review"
assert router.step6_termination_gate(dict(deep, poll="quiet"))["decision"] == "TERMINATE_CONVERGED"
assert router.step6_plain_mode_stop_rules(dict(plain, poll="new_reviews"))["reason"] == "new_review"
assert router.step6_plain_mode_stop_rules(dict(plain, poll="quiet"))["reason"] == "await_monitor"
assert router.step6_termination_gate(dict(round=40, round_cap=40, poll="typo"))["decision"] == "TERMINATE_ROUND_CAP"
assert router.step6_plain_mode_stop_rules(dict(plain, no_progress_streak=3, poll="typo"))["decision"] == "TERMINATE_NO_PROGRESS"
print("closed vocabulary and short circuits verified")
PY
  [ "${status}" -eq 0 ] || { echo "${output}"; false; }
}

@test "replay: staged read_error schema rejects malformed values and plain deep-only stages" {
  run env TESTDIR="${BATS_TEST_DIRNAME}" python3 - <<'PY'
import os, sys
sys.path.insert(0, os.path.join(os.environ["TESTDIR"], "replay"))
import router

deep = dict(round=1, round_cap=40, poll="quiet", ci="green", unresolved=0, foreign=0,
            foreign_human=0, sweep_incomplete=False, head_live="h", head_reviewed="h")
for bad in ({}, {"stage": "poll", "source": "poll"}, {"stage": "unknown"}, 1, ["poll"], "unknown"):
    try:
        router.step6_termination_gate(dict(deep, read_error=bad))
    except ValueError:
        pass
    else:
        raise AssertionError(bad)
plain = dict(round=1, round_cap=40, no_progress_streak=0, no_progress_limit=3,
             poll="quiet", read_error={"stage": "sweep"})
for candidate in (
    plain,
    dict(plain, round=40),
    dict(plain, no_progress_streak=3),
):
    try:
        router.step6_plain_mode_stop_rules(candidate)
    except ValueError:
        pass
    else:
        raise AssertionError("plain mode accepted deep-only stage before an early stop")
state_error = dict(plain, read_error={"stage": "state@cap"})
assert router.step6_plain_mode_stop_rules(state_error) == {
    "decision": "GATE_ERROR", "source": "state"
}
print("staged read errors verified")
PY
  [ "${status}" -eq 0 ] || { echo "${output}"; false; }
}

@test "replay: every trace file under replay/traces/ has a corresponding @test above" {
  # Drift guard: a trace dropped into the directory without a matching @test would otherwise sit
  # there silently unexercised.
  #
  # Compares NAMES, not counts. Two integers agree after any edit that keeps the total fixed --
  # duplicate one `run_trace` line and delete another and one trace goes unexercised while one
  # @test replays a trace twice. A name comparison catches a duplicate too, since it appears twice
  # on one side and once on the other.
  #
  # The grep stays anchored to an actual call (`  run_trace "<name>"` alone on its line), not to
  # this test's own description of the pattern -- an unanchored `run_trace "` also matches the line
  # that greps for it, off by one against itself.
  files=$(find "${REPLAY_DIR}/traces" -name '*.json' -exec basename {} .json \; | sort)
  invoked=$(grep -oE '^  run_trace "[a-z0-9-]+"$' "${BATS_TEST_FILENAME}" \
              | sed -E 's/.*"(.*)"/\1/' | sort)
  if [ "${files}" != "${invoked}" ]; then
    echo "trace files (<) vs run_trace invocations (>):"
    diff <(printf '%s\n' "${files}") <(printf '%s\n' "${invoked}")
    false
  fi
}

@test "replay: a trace whose root is not a JSON object is TRACE_ERROR, not a traceback" {
  # Unguarded, `null` raises TypeError at `field not in trace` and exits 1 -- the code this contract
  # reserves for TRACE_MISMATCH -- so a malformed trace reads as a failing one. A list whose
  # elements are the required field names gets past the membership loop and crashes on
  # `trace["decision"]`, which is why the guard is a positive isinstance check rather than an
  # exclusion of known types.
  #
  # Deliberately does NOT call run_trace: the drift guard above compares trace basenames against
  # `run_trace` arguments name-for-name, and this test has no trace file behind it.
  bad="${BATS_TEST_TMPDIR}/bad.json"
  for root in 'null' '1' 'true' '["id","source","decision","input","expected"]'; do
    printf '%s' "${root}" > "${bad}"
    run python3 "${REPLAY_DIR}/run_trace.py" "${bad}"
    [ "${status}" -eq 2 ] || { echo "root ${root}: status ${status}, output ${output}"; false; }
    [[ "${output}" == TRACE_ERROR=* ]]
    [[ "${output}" != *Traceback* ]]
  done
}

@test "replay: a trace field of the wrong type is TRACE_ERROR, not a traceback or a mismatch" {
  # The root guard above stops a non-object ROOT. One level in, a list in `decision` would reach
  # `DECISIONS.get()` and traceback out at exit 1 -- the code this contract reserves for
  # TRACE_MISMATCH -- and a non-object `expected` would read as a value disagreement rather than a
  # malformed trace.
  #
  # `input` is deliberately not in this list's expectations beyond the shared assertion: the try
  # around the router call already makes it exit 2, so it is checked in the script only to name the
  # field instead of an exception.
  #
  # Like the root-guard test above, this does NOT call run_trace -- the drift guard compares trace
  # basenames against `run_trace` arguments name-for-name, and there is no trace file behind it.
  bad="${BATS_TEST_TMPDIR}/badfield.json"
  for body in \
    '{"id":"x","source":"s","decision":[],"input":{},"expected":{}}' \
    '{"id":"x","source":"s","decision":"step3_route_verdicts","input":{"verdicts":["accept"]},"expected":[]}' \
    '{"id":[],"source":"s","decision":"step3_route_verdicts","input":{},"expected":{}}' \
    '{"id":"x","source":"s","decision":"resume_extra_commits","input":{"phase":"fixed","processed_reviews_present":true,"current_round_ledger_rows":0,"unresolved_defer":false,"unrecorded_commit":false,"unchallenged_extra":false,"refuted_extra_leaf_depths":[],"all_extras_proceeding":false,"overview_of_unprocessed_review":"false"},"expected":{"decision":"EMPTY_VERDICT_PATH"}}'
  do
    printf '%s' "${body}" > "${bad}"
    run python3 "${REPLAY_DIR}/run_trace.py" "${bad}"
    [ "${status}" -eq 2 ] || { echo "${body} -> status ${status}: ${output}"; false; }
    [[ "${output}" == TRACE_ERROR=* ]]
    [[ "${output}" != *Traceback* ]]
    [[ "${output}" != *TRACE_MISMATCH* ]]
  done

  # A trace file that is not valid UTF-8 walks through the same door: UnicodeDecodeError subclasses
  # neither OSError nor json.JSONDecodeError, so it escaped the read guard's except, printed a
  # traceback and exited 1 -- the code this contract reserves for TRACE_MISMATCH. Measured.
  printf '\xff\xfe not utf8 {' > "${bad}"
  run python3 "${REPLAY_DIR}/run_trace.py" "${bad}"
  [ "${status}" -eq 2 ]
  [[ "${output}" == TRACE_ERROR=* ]]
  [[ "${output}" != *Traceback* ]]
}
