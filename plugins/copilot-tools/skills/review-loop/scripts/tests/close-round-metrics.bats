#!/usr/bin/env bats
# Tests for close-round-metrics.sh -- the orchestrator's Step 6 baseline advance and contract-delta
# computation. Uses a real git repo, no stubs. The contract pathspec is a required argument, so the
# fixtures don't have to mirror this plugin's own directory layout.

load 'test_helper'

SCRIPT="${BATS_TEST_DIRNAME}/../close-round-metrics.sh"

setup() {
  repo_dir="${BATS_TEST_TMPDIR}/checkout"
  state_file="${BATS_TEST_TMPDIR}/state.json"

  git init -q "${repo_dir}"
  git -C "${repo_dir}" config user.email test@example.com
  git -C "${repo_dir}" config user.name "Test"

  mkdir -p "${repo_dir}/contract"
  printf 'line1\nline2\nline3\n' > "${repo_dir}/contract/spec.md"
  echo "untracked-by-the-pathspec" > "${repo_dir}/other.txt"
  git -C "${repo_dir}" add .
  git -C "${repo_dir}" commit -q -m "base commit"
  round_start=$(git -C "${repo_dir}" rev-parse HEAD)

  # +2 contract lines, -1 contract line, plus a change outside the measured pathspec.
  printf 'line1\nline2\nline3\nadded4\nadded5\n' > "${repo_dir}/contract/spec.md"
  printf 'a\nb\nc\nd\ne\nf\n' > "${repo_dir}/other.txt"
  git -C "${repo_dir}" commit -q -am "round commit"
  round_end=$(git -C "${repo_dir}" rev-parse HEAD)

  jq -n --arg sh "${round_start}" --arg hs "${round_end}" \
    '{schema: 4, round: 3, baseline: 100, phase: "round-closed",
      session_head: $sh, head_sha: $hs,
      processed_reviews: [
        {round: 2, review_ids: [90, 95], new_comment_count: 1, contract_line_delta: -4},
        {round: 3, review_ids: [110, 105], new_comment_count: 2, contract_line_delta: null}
      ],
      ledger: [{comment_id: 1, round: 3, commits: [$hs]}]}' > "${state_file}"
}

@test "advances baseline to this round's highest review id and writes the delta onto its entry" {
  run "${SCRIPT}" "${repo_dir}" "${state_file}" contract
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"round=3"* ]]
  [[ "${output}" == *"baseline=110"* ]]
  # spec.md gained 2 lines; other.txt is outside the pathspec so its 5 additions don't count.
  [[ "${output}" == *"delta=2"* ]]

  [ "$(jq -r '.baseline' "${state_file}")" = "110" ]
  [ "$(jq -r '.processed_reviews[] | select(.round==3) | .contract_line_delta' "${state_file}")" = "2" ]
  # The previous round's recorded delta must not be touched.
  [ "$(jq -r '.processed_reviews[] | select(.round==2) | .contract_line_delta' "${state_file}")" = "-4" ]
}

@test "baseline is never written downward" {
  jq '.baseline = 999' "${state_file}" > "${state_file}.t" && mv "${state_file}.t" "${state_file}"
  run "${SCRIPT}" "${repo_dir}" "${state_file}" contract
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"baseline=999"* ]]
  [ "$(jq -r '.baseline' "${state_file}")" = "999" ]
}

@test "a net shrink is recorded as a negative delta" {
  # Remove two contract lines relative to round_start, net -1.
  printf 'line1\nline2\n' > "${repo_dir}/contract/spec.md"
  git -C "${repo_dir}" commit -q -am "shrink the contract"
  new_end=$(git -C "${repo_dir}" rev-parse HEAD)
  jq --arg hs "${new_end}" '.head_sha = $hs | .ledger[0].commits = [$hs]' "${state_file}" > "${state_file}.t" \
    && mv "${state_file}.t" "${state_file}"

  run "${SCRIPT}" "${repo_dir}" "${state_file}" contract
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"delta=-1"* ]]
  [ "$(jq -r '.processed_reviews[] | select(.round==3) | .contract_line_delta' "${state_file}")" = "-1" ]
}

@test "an empty range with no recorded commits is a legitimate zero delta" {
  # A push-back / followup-only round: nothing was committed, so session_head == head_sha.
  jq --arg sh "${round_start}" '.head_sha = $sh | .ledger = [{comment_id: 1, round: 3, verdict: "push-back"}]' \
    "${state_file}" > "${state_file}.t" && mv "${state_file}.t" "${state_file}"

  run "${SCRIPT}" "${repo_dir}" "${state_file}" contract
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"delta=0"* ]]
  [ "$(jq -r '.processed_reviews[] | select(.round==3) | .contract_line_delta' "${state_file}")" = "0" ]
}

@test "METRICS_ERROR: an empty range while the round records commits is the stale-head_sha shape" {
  # The stale-head_sha shape: the clerk leaves head_sha at the previous round's value, so
  # session_head..head_sha is empty and the delta would be a false 0.
  jq --arg sh "${round_start}" '.head_sha = $sh' "${state_file}" > "${state_file}.t" \
    && mv "${state_file}.t" "${state_file}"

  run "${SCRIPT}" "${repo_dir}" "${state_file}" contract
  [ "${status}" -eq 2 ]
  [[ "${output}" == *"head_sha is stale"* ]]
  [[ "${output}" == *"records 1 commit"* ]]
  # Nothing was written.
  [ "$(jq -r '.processed_reviews[] | select(.round==3) | .contract_line_delta' "${state_file}")" = "null" ]
  [ "$(jq -r '.baseline' "${state_file}")" = "100" ]
}

@test "METRICS_ERROR: an extra_commits-only round (issue #84) also trips the stale-head_sha guard" {
  # A round whose only commit is an extra one (e.g. a required plugin version bump addressing no
  # comment) has no ledger row at all -- the guard must still see it, not read a false 0 commits.
  jq --arg sh "${round_start}" --arg x "${round_end}" '.head_sha = $sh | .ledger = [] |
      .extra_commits = [{sha: $x, round: 3, reason: "plugin version bump"}]' \
    "${state_file}" > "${state_file}.t" && mv "${state_file}.t" "${state_file}"

  run "${SCRIPT}" "${repo_dir}" "${state_file}" contract
  [ "${status}" -eq 2 ]
  [[ "${output}" == *"head_sha is stale"* ]]
  [[ "${output}" == *"records 1 commit"* ]]
  [ "$(jq -r '.processed_reviews[] | select(.round==3) | .contract_line_delta' "${state_file}")" = "null" ]
}

@test "a recorded commit already in session_head's history is a zero delta, not a stale head_sha" {
  # The comment was fixed by a commit pushed before the session started: round_end is a strict
  # ancestor of session_head.
  echo later >> "${repo_dir}/other.txt"
  git -C "${repo_dir}" commit -q -am "baseline commit"
  baseline=$(git -C "${repo_dir}" rev-parse HEAD)
  jq --arg sh "${baseline}" '.session_head = $sh | .head_sha = $sh' \
    "${state_file}" > "${state_file}.t" && mv "${state_file}.t" "${state_file}"

  run "${SCRIPT}" "${repo_dir}" "${state_file}" contract
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"baseline=110"* ]]
  [[ "${output}" == *"delta=0"* ]]
  [ "$(jq -r '.processed_reviews[] | select(.round==3) | .comments_per_review' "${state_file}")" = "1" ]
}

@test "an extra_commits entry from a DIFFERENT round does not trip the stale-head_sha guard" {
  jq --arg sh "${round_start}" '.head_sha = $sh | .ledger = [] |
      .extra_commits = [{sha: $sh, round: 2, reason: "an earlier round entirely"}]' \
    "${state_file}" > "${state_file}.t" && mv "${state_file}.t" "${state_file}"

  run "${SCRIPT}" "${repo_dir}" "${state_file}" contract
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"delta=0"* ]]
}

# Step 0 rejects it on every path, not only on the stale-range branch where the second `[]?` read
# lives -- an ordinary round would otherwise reach a metrics write with a corrupt extra_commits
# untouched.
@test "METRICS_ERROR: a non-array extra_commits is rejected, stale range or not" {
  # The ordinary path first: setup leaves session_head != head_sha, so the stale-head_sha branch
  # that holds the only extra_commits read is never entered.
  jq '.extra_commits = "oops"' "${state_file}" > "${state_file}.t" && mv "${state_file}.t" "${state_file}"
  run "${SCRIPT}" "${repo_dir}" "${state_file}" contract
  [ "${status}" -eq 2 ]
  [[ "${output}" == *"array-valued extra_commits"* ]]
  [ "$(jq -r '.baseline' "${state_file}")" = "100" ]

  # And on the stale-range branch.
  jq --arg sh "${round_start}" '.head_sha = $sh | .ledger = [] | .extra_commits = {"sha": "x"}' \
    "${state_file}" > "${state_file}.t" && mv "${state_file}.t" "${state_file}"
  run "${SCRIPT}" "${repo_dir}" "${state_file}" contract
  [ "${status}" -eq 2 ]
  [[ "${output}" == *"array-valued extra_commits"* ]]
}

@test "METRICS_ERROR: a string ledger is rejected rather than silently reading as zero rows" {
  # Reproduces the hole in the guard the comment above describes: a string ledger makes every
  # untyped `.ledger[]?` read below (the phase gate's zero-row count and the stale-head_sha guard's
  # commit count) silently read as empty rather than fail loud.
  jq '.ledger = "oops"' "${state_file}" > "${state_file}.t" && mv "${state_file}.t" "${state_file}"

  run "${SCRIPT}" "${repo_dir}" "${state_file}" contract
  [ "${status}" -eq 2 ]
  [[ "${output}" == *"not a single JSON object with a ledger array"* ]]
  [ "$(jq -r '.baseline' "${state_file}")" = "100" ]
  [ "$(jq -r '.processed_reviews[] | select(.round==3) | .contract_line_delta' "${state_file}")" = "null" ]
}

@test "METRICS_ERROR: an object ledger is rejected rather than iterated into its VALUES" {
  jq '.ledger = {"round": 3}' "${state_file}" > "${state_file}.t" && mv "${state_file}.t" "${state_file}"

  run "${SCRIPT}" "${repo_dir}" "${state_file}" contract
  [ "${status}" -eq 2 ]
  [[ "${output}" == *"not a single JSON object with a ledger array"* ]]
  [ "$(jq -r '.baseline' "${state_file}")" = "100" ]
  [ "$(jq -r '.processed_reviews[] | select(.round==3) | .contract_line_delta' "${state_file}")" = "null" ]
}

# Both orderings, because `jq -e` WITHOUT `-s` takes its exit status from the last document alone:
# a concatenated file whose well-formed document came last passed the guard entirely. The `-s` in
# the step-0 predicate is what closes that, so a test for only one ordering would not pin it.
@test "METRICS_ERROR: two concatenated JSON documents are rejected, whichever one is malformed" {
  good=$(cat "${state_file}")
  bad=$(jq -c '.ledger = "oops"' "${state_file}")

  printf '%s\n%s\n' "${bad}" "${good}" > "${state_file}"
  run "${SCRIPT}" "${repo_dir}" "${state_file}" contract
  [ "${status}" -eq 2 ]
  [[ "${output}" == *"not a single JSON object with a ledger array"* ]]

  printf '%s\n%s\n' "${good}" "${bad}" > "${state_file}"
  run "${SCRIPT}" "${repo_dir}" "${state_file}" contract
  [ "${status}" -eq 2 ]
  [[ "${output}" == *"not a single JSON object with a ledger array"* ]]

  # Two well-formed documents are still two documents, and must not reach a metrics write.
  printf '%s\n%s\n' "${good}" "${good}" > "${state_file}"
  run "${SCRIPT}" "${repo_dir}" "${state_file}" contract
  [ "${status}" -eq 2 ]
  [[ "${output}" == *"not a single JSON object with a ledger array"* ]]
}

@test "METRICS_ERROR: no processed_reviews entry for the current round" {
  # Step 2 seeds it. Advancing baseline off a missing entry would silently skip the round's reviews.
  jq '.processed_reviews = [.processed_reviews[] | select(.round != 3)]' "${state_file}" > "${state_file}.t" \
    && mv "${state_file}.t" "${state_file}"

  run "${SCRIPT}" "${repo_dir}" "${state_file}" contract
  [ "${status}" -eq 2 ]
  [[ "${output}" == *"expected exactly 1 processed_reviews entry for round 3, found 0"* ]]
  [ "$(jq -r '.baseline' "${state_file}")" = "100" ]
}

@test "METRICS_ERROR: duplicated processed_reviews entries for one round" {
  jq '.processed_reviews += [{round: 3, review_ids: [200], new_comment_count: 0, contract_line_delta: null}]' \
    "${state_file}" > "${state_file}.t" && mv "${state_file}.t" "${state_file}"

  run "${SCRIPT}" "${repo_dir}" "${state_file}" contract
  [ "${status}" -eq 2 ]
  [[ "${output}" == *"found 2"* ]]
}

@test "METRICS_ERROR: an object-valued processed_reviews is refused, not silently coerced to an array" {
  # `.processed_reviews[]?` iterates an object's values, so without a type check the object's own
  # VALUE matches `round: 3`, passes the "exactly 1 entry" check, and the write turns the field into
  # an array with the object's own key ("saved") silently dropped.
  jq '.processed_reviews = {"saved": {"round": 3, "review_ids": [110, 105],
        "new_comment_count": 2, "contract_line_delta": null}}' "${state_file}" \
    > "${state_file}.t" && mv "${state_file}.t" "${state_file}"
  before=$(cat "${state_file}")

  run "${SCRIPT}" "${repo_dir}" "${state_file}" contract
  [ "${status}" -eq 2 ]
  [[ "${output}" == *"METRICS_ERROR"* ]]
  [[ "${output}" != *"ROUND_METRICS"* ]]
  [ "$(cat "${state_file}")" = "${before}" ]
}

@test "METRICS_ERROR: this round's entry has no review_ids" {
  jq '.processed_reviews = [.processed_reviews[] | if .round == 3 then .review_ids = [] else . end]' \
    "${state_file}" > "${state_file}.t" && mv "${state_file}.t" "${state_file}"

  run "${SCRIPT}" "${repo_dir}" "${state_file}" contract
  [ "${status}" -eq 2 ]
  [[ "${output}" == *"no review_ids"* ]]
}

@test "METRICS_ERROR: session_head or head_sha missing, or unresolvable" {
  jq 'del(.session_head)' "${state_file}" > "${state_file}.t" && mv "${state_file}.t" "${state_file}"
  run "${SCRIPT}" "${repo_dir}" "${state_file}" contract
  [ "${status}" -eq 2 ]
  [[ "${output}" == *"no 'session_head'"* ]]

  jq --arg sh "${round_start}" '.session_head = $sh | .head_sha = "deadbeefdeadbeefdeadbeefdeadbeefdeadbeef"' \
    "${state_file}" > "${state_file}.t" && mv "${state_file}.t" "${state_file}"
  run "${SCRIPT}" "${repo_dir}" "${state_file}" contract
  [ "${status}" -eq 2 ]
  [[ "${output}" == *"cannot resolve head_sha"* ]]
}

@test "METRICS_ERROR: no contract pathspec is refused, even where this plugin's own files exist" {
  # The silent-zero shape: this loop's own files are tracked at both ends while the round only
  # changes something else, so a default naming this loop's own surface would match and measure
  # delta=0.
  mkdir -p "${repo_dir}/copilot-tools/skills/review-loop/scripts" "${repo_dir}/copilot-tools/agents"
  printf 'a\nb\n' > "${repo_dir}/copilot-tools/skills/review-loop/SKILL.md"
  printf 'x\n' > "${repo_dir}/copilot-tools/agents/review-clerk.md"
  git -C "${repo_dir}" add .
  git -C "${repo_dir}" commit -q -m "add the real contract layout"
  base=$(git -C "${repo_dir}" rev-parse HEAD)

  echo "a change to another surface" >> "${repo_dir}/other.txt"
  git -C "${repo_dir}" commit -q -am "change another surface"
  tip=$(git -C "${repo_dir}" rev-parse HEAD)

  jq --arg sh "${base}" --arg hs "${tip}" '.session_head = $sh | .head_sha = $hs | .ledger[0].commits = [$hs]' \
    "${state_file}" > "${state_file}.t" && mv "${state_file}.t" "${state_file}"

  run "${SCRIPT}" "${repo_dir}" "${state_file}"
  [ "${status}" -eq 2 ]
  [[ "${output}" == *"METRICS_ERROR=no contract pathspec given"* ]]
  [ "$(jq -r '.baseline' "${state_file}")" = "100" ]
  [ "$(jq -r '.processed_reviews[] | select(.round==3) | .contract_line_delta' "${state_file}")" = "null" ]
}

@test "derives comments_per_review onto this round's entry and reports it" {
  run "${SCRIPT}" "${repo_dir}" "${state_file}" contract
  [ "${status}" -eq 0 ]
  # setup: the `round: 3` entry has 2 comments across 2 reviews.
  [[ "${output}" == *"cpr=1"* ]]
  [ "$(jq -r '.processed_reviews[] | select(.round==3) | .comments_per_review' "${state_file}")" = "1" ]
  # The raw count it is derived from is Step 2's and must survive untouched.
  [ "$(jq -r '.processed_reviews[] | select(.round==3) | .new_comment_count' "${state_file}")" = "2" ]
  # The previous round's entry is not backfilled -- each round's own close writes its own.
  [ "$(jq '.processed_reviews[] | select(.round==2) | has("comments_per_review")' "${state_file}")" = "false" ]
}

@test "a multi-review round of restatements fires the trigger under either figure" {
  # Four accumulated pushes produce
  # four reviews and 21 comments that the analyst collapsed to ~11 distinct findings. The raw count
  # went 10 -> 21 (non-decreasing) and the per-review figure went 5 -> 5.25 (also non-decreasing) --
  # this pair fires the trigger rule either way, by design: flat volume against a growing contract
  # is precisely the signal the pairing exists to catch, not a case either figure un-fires.
  jq '.processed_reviews = [
        {round: 2, review_ids: [90, 95], new_comment_count: 10, comments_per_review: 5, contract_line_delta: 4},
        {round: 3, review_ids: [101, 102, 103, 104], new_comment_count: 21, contract_line_delta: null}
      ]' "${state_file}" > "${state_file}.t" && mv "${state_file}.t" "${state_file}"

  run "${SCRIPT}" "${repo_dir}" "${state_file}" contract
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"cpr=5.25"* ]]
  [ "$(jq -r '.processed_reviews[] | select(.round==3) | .comments_per_review' "${state_file}")" = "5.25" ]
  # The rule's own comparison, computed on the per-review figure: this pair is non-decreasing.
  [ "$(jq '(.processed_reviews[] | select(.round==3) | .comments_per_review) >= (.processed_reviews[] | select(.round==2) | .comments_per_review)' "${state_file}")" = "true" ]
}

@test "a push-burst round is exactly the pair the per-review figure un-fires" {
  # The pair on which the two rules disagree: the first round (1 review, 6 comments) into the
  # second (2 reviews, 10 comments after a push burst). Raw counts rise (10 > 6), so a raw-count
  # rule would fire going into the third -- but the per-review figure drops (10/2=5 < 6), so the
  # per-review rule does not fire. This is the push-count multiplier the per-review figure removes.
  jq '.round = 2 | .processed_reviews = [
        {round: 1, review_ids: [80], new_comment_count: 6, comments_per_review: 6, contract_line_delta: 4},
        {round: 2, review_ids: [90, 95], new_comment_count: 10, contract_line_delta: null}
      ]' "${state_file}" > "${state_file}.t" && mv "${state_file}.t" "${state_file}"

  run "${SCRIPT}" "${repo_dir}" "${state_file}" contract
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"cpr=5"* ]]
  [ "$(jq -r '.processed_reviews[] | select(.round==2) | .comments_per_review' "${state_file}")" = "5" ]
  # Raw counts rise (a raw-count rule would fire)...
  [ "$(jq '(.processed_reviews[] | select(.round==2) | .new_comment_count) > (.processed_reviews[] | select(.round==1) | .new_comment_count)' "${state_file}")" = "true" ]
  # ...but the per-review figure drops, so the per-review rule does not fire.
  [ "$(jq '(.processed_reviews[] | select(.round==2) | .comments_per_review) >= (.processed_reviews[] | select(.round==1) | .comments_per_review)' "${state_file}")" = "false" ]
}

@test "comments_per_review is rounded to two decimals rather than carrying a repeating fraction" {
  jq '.processed_reviews = [.processed_reviews[]
        | if .round == 3 then .review_ids = [101, 102, 103] | .new_comment_count = 10 else . end]' \
    "${state_file}" > "${state_file}.t" && mv "${state_file}.t" "${state_file}"

  run "${SCRIPT}" "${repo_dir}" "${state_file}" contract
  [ "${status}" -eq 0 ]
  [ "$(jq -r '.processed_reviews[] | select(.round==3) | .comments_per_review' "${state_file}")" = "3.33" ]
}

@test "METRICS_ERROR: an entry with no new_comment_count is refused rather than counted as zero" {
  # The numerator's half of the same silent-degradation risk as the vacuous pathspec: defaulting a
  # missing count to 0 would hand the trigger rule a permanent 0 and disable it just as quietly.
  jq '.processed_reviews = [.processed_reviews[] | if .round == 3 then del(.new_comment_count) else . end]' \
    "${state_file}" > "${state_file}.t" && mv "${state_file}.t" "${state_file}"

  run "${SCRIPT}" "${repo_dir}" "${state_file}" contract
  [ "${status}" -eq 2 ]
  [[ "${output}" == *"no integer 'new_comment_count'"* ]]
  [ "$(jq -r '.baseline' "${state_file}")" = "100" ]
  [ "$(jq -r '.processed_reviews[] | select(.round==3) | .contract_line_delta' "${state_file}")" = "null" ]
}

@test "METRICS_ERROR: a pathspec matching no tracked file is refused, not measured as zero" {
  # A zero here is not a rounding loss -- Step 6's trigger rule requires a POSITIVE delta
  # in two consecutive rounds, so a pinned 0 makes the rule unfireable and silently removes the
  # loop's only divergence detector. Without this check the script exits 0 with delta=0.
  run "${SCRIPT}" "${repo_dir}" "${state_file}" no/such/dir
  [ "${status}" -eq 2 ]
  [[ "${output}" == *"matches no tracked file at either end"* ]]
  [[ "${output}" == *"no/such/dir"* ]]
  # Nothing computed: an unadvanced baseline is the point -- a refusal must not half-close the round.
  [ "$(jq -r '.baseline' "${state_file}")" = "100" ]
  [ "$(jq -r '.processed_reviews[] | select(.round==3) | .contract_line_delta' "${state_file}")" = "null" ]
}

@test "a round that deletes the whole contract surface still measures, rather than reading as vacuous" {
  # Why the check reads BOTH ends. Nothing matches at head_sha here, but the round has a real
  # (large, negative) delta; failing it would be the same silent-degradation mistake inverted.
  git -C "${repo_dir}" rm -q -r contract
  git -C "${repo_dir}" commit -q -m "delete the contract surface"
  gone=$(git -C "${repo_dir}" rev-parse HEAD)
  jq --arg hs "${gone}" '.head_sha = $hs | .ledger[0].commits = [$hs]' "${state_file}" > "${state_file}.t" \
    && mv "${state_file}.t" "${state_file}"

  run "${SCRIPT}" "${repo_dir}" "${state_file}" contract
  [ "${status}" -eq 0 ]
  # 3 lines existed at session_head and none at head_sha.
  [[ "${output}" == *"delta=-3"* ]]
}

@test "refreshes top-level updated_at and never writes it onto a ledger row" {
  run "${SCRIPT}" "${repo_dir}" "${state_file}" contract
  [ "${status}" -eq 0 ]
  [ "$(jq -r '.updated_at' "${state_file}")" != "null" ]
  [ "$(jq '[.ledger[] | select(has("updated_at") or has("phase"))] | length' "${state_file}")" -eq 0 ]
}

@test "METRICS_ERROR: phase left at the fix step's \"fixed\" means the terminal write never landed" {
  # The clerk pushes, replies, sweeps and gates green, but
  # the terminal phase is never written, so the fix step's value is still sitting there. The write
  # belongs to close-phase.sh (Step 5), and this gate is the independent check that it ran -- which
  # is why it stays here, in a different process from the writer.
  jq '.phase = "fixed"' "${state_file}" > "${state_file}.t" && mv "${state_file}.t" "${state_file}"

  run "${SCRIPT}" "${repo_dir}" "${state_file}" contract
  [ "${status}" -eq 2 ]
  [[ "${output}" == *'phase is "fixed"'* ]]
  [[ "${output}" == *"close-phase.sh never ran"* ]]
  # Nothing computed: baseline unadvanced, delta unwritten.
  [ "$(jq -r '.baseline' "${state_file}")" = "100" ]
  [ "$(jq -r '.processed_reviews[] | select(.round==3) | .contract_line_delta' "${state_file}")" = "null" ]
}

@test "review-received with no head_sha advances baseline: nothing was pushed, so the range is empty" {
  # Step 6's Entry B2 -- Step 3's empty-verdict arrival. The analyst returned zero comments, so nothing
  # was fixed and nothing was pushed, and `push-round.sh` (this field's only writer) never ran. Before
  # this branch existed the script hard-failed here, which stopped the terminating round of a loop that
  # never had a push to make -- an all-approving first round. `baseline` MUST still advance, because it
  # is the only thing that stops --deep's own poll from re-reading this round's approving review as
  # round N+1's new one, forever, up to the round cap.
  jq '.phase = "review-received" | .ledger = [] | del(.head_sha)' "${state_file}" > "${state_file}.t" \
    && mv "${state_file}.t" "${state_file}"
  run "${SCRIPT}" "${repo_dir}" "${state_file}" contract
  [ "${status}" -eq 0 ] || { echo "${output}"; false; }
  [[ "${output}" == *"delta=0"* ]]
  # the range is stated as empty rather than defaulted away -- both ends the same commit.
  # Compared by extracting the two ends, not with a backreference: bash's `[[ =~ ]]` has no \1.
  range="$(printf '%s\n' "${output}" | sed -n 's/.*range=\([0-9a-f]*\)\.\.\([0-9a-f]*\).*/\1 \2/p')"
  [ -n "${range}" ] || { echo "no range= in: ${output}"; false; }
  [ "${range% *}" = "${range#* }" ] || { echo "range ends differ: ${range}"; false; }
  # and the advance actually landed
  [ "$(jq -r '.baseline' "${state_file}")" != "100" ]
  [ "$(jq -r '.processed_reviews[] | select(.round==3) | .contract_line_delta' "${state_file}")" = "0" ]
}

@test "round-closed with no head_sha still fails: the relaxation is scoped to the one arrival that earns it" {
  # Negative control for the test above. A closed content round pushed something by definition, so a
  # missing head_sha there is the stale/failed-push shape this guard exists for and must stay fatal.
  jq 'del(.head_sha)' "${state_file}" > "${state_file}.t" && mv "${state_file}.t" "${state_file}"
  run "${SCRIPT}" "${repo_dir}" "${state_file}" contract
  [ "${status}" -eq 2 ]
  [[ "${output}" == *"state file has no 'head_sha'"* ]]
  [ "$(jq -r '.baseline' "${state_file}")" = "100" ]
}

@test "review-received is accepted: Step 3's empty-verdict path has no terminal phase to write" {
  # An approving review with zero comments is closed out by a clerk dispatch that close-phase.sh is
  # called on in `empty-verdict` mode, which holds the phase here because that dispatch is not
  # closing a round of its own. That path's
  # defining property is that Step 2 seeded ZERO ledger rows for the round -- model that for real
  # rather than merely asserting the string, or this test would pin the exact loophole it exists to
  # catch (see the negative case below).
  jq '.phase = "review-received" | .ledger = []' "${state_file}" > "${state_file}.t" && mv "${state_file}.t" "${state_file}"

  run "${SCRIPT}" "${repo_dir}" "${state_file}" contract
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"baseline=110"* ]]
}

@test "METRICS_ERROR: review-received on a non-empty round means the terminal write is missing" {
  # This round's ledger still has its `round: 3` row (from setup), so review-received here is not a
  # legitimate empty round -- either the terminal write never landed, or close-phase.sh was called
  # with `empty-verdict` for a round that had real feedback in it.
  jq '.phase = "review-received"' "${state_file}" > "${state_file}.t" && mv "${state_file}.t" "${state_file}"

  run "${SCRIPT}" "${repo_dir}" "${state_file}" contract
  [ "${status}" -eq 2 ]
  [[ "${output}" == *'phase is "review-received"'* ]]
  [[ "${output}" == *"terminal write is missing"* ]]
  [ "$(jq -r '.baseline' "${state_file}")" = "100" ]
  [ "$(jq -r '.processed_reviews[] | select(.round==3) | .contract_line_delta' "${state_file}")" = "null" ]
}

@test "METRICS_ERROR: a monitor phase or a missing phase is rejected" {
  for bad in watching quiet error ci-failed; do
    jq --arg p "$bad" '.phase = $p' "${state_file}" > "${state_file}.t" && mv "${state_file}.t" "${state_file}"
    run "${SCRIPT}" "${repo_dir}" "${state_file}" contract
    [ "${status}" -eq 2 ]
    [[ "${output}" == *"phase is \"$bad\""* ]]
  done

  jq 'del(.phase)' "${state_file}" > "${state_file}.t" && mv "${state_file}.t" "${state_file}"
  run "${SCRIPT}" "${repo_dir}" "${state_file}" contract
  [ "${status}" -eq 2 ]
  [[ "${output}" == *'phase is "null"'* ]]
}

@test "a review_id that is not a positive integer is refused rather than silently leaving the baseline behind" {
  # jq orders across types instead of erroring, so one string among the numbers wins every
  # comparison: `[200,"9"] | max` is `"9"`, the shell accepts it as digits, and the baseline stays
  # where it was. A review that never advances the baseline is re-detected as new every round,
  # forever -- the loop cannot converge and nothing says why.
  # `null` is in the list because it is the value a weaker guard misses: the existence test ran on
  # `join`ed TEXT, and `null` serialises to the empty string, so `[200, null]` read as "no
  # non-numeric values" and `max` then picked 200 and wrote the metrics.
  # `1.5`, `-1` and `0` are the values a bare `type == "number"` test accepted while being no review
  # that exists. They are not caught by `max` either -- a real id outranks them, so the baseline
  # looked right while `comments_per_review` was divided by a count that included them.
  for ids in '[200, "9"]' '[200, null]' '[200, true]' '[200, []]' '[200, 1.5]' '[200, -1]' '[200, 0]'; do
    jq --argjson ids "${ids}" \
      '.processed_reviews = [{round: 3, review_ids: $ids, new_comment_count: 1}] | .baseline = 100' \
      "${state_file}" > "${state_file}.tmp" && mv "${state_file}.tmp" "${state_file}"

    run "${SCRIPT}" "${repo_dir}" "${state_file}" contract
    [ "${status}" -eq 2 ] || { echo "accepted ${ids}: ${output}"; false; }
    [[ "${output}" == *"not a positive integer"* ]] || { echo "${ids}: ${output}"; false; }
    [ "$(jq -r '.baseline' "${state_file}")" = "100" ]
  done
}

@test "duplicate review_ids are refused before metrics can be deflated" {
  jq '.processed_reviews[] |= if .round == 3 then .review_ids = [105, 105] else . end' \
    "${state_file}" > "${state_file}.t" && mv "${state_file}.t" "${state_file}"

  run "${SCRIPT}" "${repo_dir}" "${state_file}" contract
  [ "${status}" -eq 2 ]
  [[ "${output}" == *"review_ids contains duplicates"* ]]
}

@test "an object-valued review_ids is refused, not iterated as if it were an array" {
  # `.review_ids[]?` iterates an OBJECT's values as happily as an array's, so `{"x": 200}` produced
  # an empty offender list, passed the member check, and `max` advanced the baseline off a shape no
  # seed writes -- the same silent coercion the object-valued `processed_reviews` case above
  # refuses, one level down. `length` reads it too, as `comments_per_review`'s divisor, and an
  # object's length is not its id count.
  for ids in '{"x": 200}' '"200"' '200'; do
    jq --argjson ids "${ids}" \
      '.processed_reviews = [{round: 3, review_ids: $ids, new_comment_count: 1}] | .baseline = 100' \
      "${state_file}" > "${state_file}.tmp" && mv "${state_file}.tmp" "${state_file}"
    before=$(cat "${state_file}")

    run "${SCRIPT}" "${repo_dir}" "${state_file}" contract
    [ "${status}" -eq 2 ] || { echo "accepted ${ids}: ${output}"; false; }
    [[ "${output}" == *"not an array"* ]] || { echo "${ids}: ${output}"; false; }
    [[ "${output}" != *"ROUND_METRICS"* ]]
    [ "$(cat "${state_file}")" = "${before}" ]
  done
}
