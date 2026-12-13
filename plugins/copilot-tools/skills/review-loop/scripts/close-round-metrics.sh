#!/usr/bin/env bash
#
# close-round-metrics.sh <repo-path> <state-file> <contract-pathspec> ...
#
# The mechanical computations SKILL.md Step 6 runs at round close. Usually that means after
# close-round.sh reports ROUND_CLOSED and before the guard poll -- Step 6's Entry A. There is one
# other arrival, Entry B2: Step 3's empty-verdict path, where the analyst returned zero comments
# and the empty-verdict close IS the round's close. That arrival reaches this script with
# `phase="review-received"` and zero ledger rows, which the phase gate below accepts on exactly
# those terms, and it must -- this is the only writer of `baseline`, and Step 6's `--deep` poll
# selects reviews with `.id > baseline`, so skipping it there leaves the round's own approving
# review sorting as new forever. It is also the arrival where nothing was pushed, so `head_sha` may
# legitimately be absent; see the guard below. Entry B1 (Step 1's evidenced quiet window) does NOT
# run this script -- that round has no `processed_reviews` entry to compute from.
#
# The computations:
#
#   1. Advance `baseline` to max(current, highest review id in THIS round's `processed_reviews`
#      entry). Never downward. Reading it from `processed_reviews` rather than from ledger rows is
#      load-bearing: an all-approving round seeds zero ledger rows but still has an entry, and
#      reading rows there would leave that round's advance never crossing it, so the guard poll
#      would re-detect the same review as new forever.
#   2. Compute `contract_line_delta` for this round -- insertions minus deletions over the given
#      contract pathspecs between this round's `session_head` and `head_sha` -- and write it onto
#      that same entry, next to the `new_comment_count` Step 2 already put there.
#   3. Derive `comments_per_review` for that same entry: `new_comment_count / (review_ids | length)`,
#      rounded to two decimals. Its VALUE is display-only -- Step 6's round note and
#      loop-summarizer's table read it, and the no-progress trigger never compares it, because a
#      rounded value could compare flat across a real decrease. The trigger re-derives
#      its own comparison from the raw `new_comment_count` and `review_ids` instead.
#
#      Its PRESENCE, however, is decision-grade, so DO NOT stop writing it. `terminate-gate.sh`'s
#      `comparable:` gate reads `has("comments_per_review")` on the PREVIOUS round's entry, and an
#      entry lacking the key is treated as "not comparable", i.e. not fired -- measured: deleting the
#      key from the previous entry and changing nothing else flips `PROGRESS fired=true streak=1` to
#      `fired=false streak=0`. Dropping this write on the grounds that the value is display-only
#      would therefore pin `comparable` false and disable the no-progress stop rule permanently.
#      The raw count counts ledger rows, and when several pushes accumulate between rounds the loop
#      processes all the waiting reviews as ONE round, with the later reviews largely restating the
#      earlier ones -- so it measures how many times the branch was pushed, not how much unresolved
#      feedback exists. The per-review figure removes the push-count multiplier: a push burst is
#      the loop working normally, not evidence of divergence that should push the next round
#      toward deferral.
#
# Both are easy to get wrong by hand: a `select(.round == .round)` filter is always true and picks
# the right entry only when there is one, and a stale `head_sha` empties the
# `session_head..head_sha` range, which records a zero delta and leaves the convergence trigger
# unable to fire. This script therefore refuses to guess:
#
#   * A missing `processed_reviews` entry for the current round is an error, not a zero.
#   * An empty commit range while this round records a commit outside session_head's history is an
#     error, not a zero delta -- that is exactly the stale-`head_sha` shape above. An empty range is
#     legitimate and yields 0 when every recorded commit is reachable from session_head (a fix
#     pushed before the session started) or when the round records no commits (a
#     push-back/followup-only round).
#   * `phase` must be one of the two values legitimate at this point. `close-phase.sh` WRITES that
#     field back in Step 5, from the (closing-path mode, terminal token) pair; this script VERIFIES it
#     here, independently, and the split is deliberate: a missed terminal write leaves the phase at
#     the fix step's "fixed" or the orchestrator's "review-received", and only this gate sees it. Do
#     not fold the check into the writer: it is the only independent check on the writer.
#     `review-received` is legal only when THIS round's ledger has zero rows -- that is Step 3's
#     empty-verdict path's defining property, and the only shape `close-phase.sh`'s `empty-verdict`
#     mode is meant for. A non-empty round left at that phase is a missed or mis-moded terminal
#     write, not a legitimate empty round, so it is rejected rather than trusted on the string alone.
#
# The contract pathspecs are required and have no default. A default naming one contract surface
# still matches tracked files while a PR changes a different one, so a forgotten argument would
# write a silent zero; a whole-tree default such as `.` instead counts every test, fixture and
# version bump as contract growth. Step 6's trigger rule needs a POSITIVE delta in two consecutive
# rounds to fire, so a silently-pinned 0 doesn't just lose precision, it makes the rule unfireable
# and takes the loop's only divergence detector offline without saying so. Zero pathspecs, or
# pathspecs matching no tracked file, are therefore METRICS_ERROR, not a zero delta.
#
# The check reads BOTH ends of the range, not just `head_sha`: a round that deletes every contract
# file leaves nothing tracked at the head end while still having a legitimate (large, negative)
# delta, and failing that round would be the same silent-degradation mistake in the other direction.
#
# Honors GIT_BIN env override (default git) so tests can stub it.
#
# Output (one of, on stdout):
#   ROUND_METRICS round=<n> baseline=<n> delta=<±n> cpr=<n[.nn]> range=<short>..<short>
#   METRICS_ERROR=<...>
#
# Exit: 0 on success, 2 on any validation, read or write failure.

set -uo pipefail

GIT="${GIT_BIN:-git}"

usage="usage: close-round-metrics.sh <repo-path> <state-file> <contract-pathspec> ..."
repo_path="${1:?$usage}"
state_file="${2:?$usage}"
shift 2

fail() {
  echo "METRICS_ERROR=$1"
  exit 2
}

[ "$#" -gt 0 ] || fail "no contract pathspec given; pass the paths whose growth the trigger rule should watch as trailing arguments ($usage)"
pathspecs=("$@")

script_dir=$(cd "$(dirname "${BASH_SOURCE[0]}")" >/dev/null 2>&1 && pwd) \
  || fail "could not resolve this script's own directory to locate lib.sh"
# shellcheck source=lib.sh
. "${script_dir}/lib.sh" || fail "could not source lib.sh from ${script_dir}"

[ -f "${state_file}" ] || fail "state file not found: ${state_file}"

# 0. The state file must be a single JSON object with a ledger array and a processed_reviews array,
# AND `extra_commits` (if present at all) must be an array. The check is the same
# CALL into lib.sh as record-extra-commit.sh's and record-challenger.sh's own step 0 -- same
# function, different arguments. All three pass modes only for the fields
# they actually read, and neither sibling reads `processed_reviews` at all (grep confirms it), so
# this script's `required` on that field, explained below, is deliberately stricter than theirs. Do
# not loosen it back to match them chasing a uniformity that was never the invariant -- what the
# three actually share is the root-shape predicate; the mode belongs to whichever script does the
# reading. The failure message stays per-script, since each carries its own error token.
# What it protects here, checked per read below rather than assumed uniform: the phase gate's
# zero-row ledger count (`.ledger[]?`) and the stale-head_sha guard's count over both `.ledger[]?`
# and `.extra_commits[]?` all carry the trailing `?`, so none of them fail loud on a non-array
# container (see lib.sh's `state_shape_ok` header for what that means per container type).
# `processed_reviews` itself is read four different ways below: the entry-count read's own
# `.processed_reviews[]?` carries the same `?`; the `review_ids` read's outer
# `.processed_reviews[]` is bare, its `?` sitting one level in on `.review_ids[]?` instead; and the
# `new_comment_count` / `comments_per_review` reads and the metrics-write rewrite at
# `.processed_reviews = [ ... ]` are bare with no `?` anywhere in the filter, so there a scalar or
# `null` container fails loud and only a populated object is silently iterated to its own VALUES,
# with the metrics write then persisting the dropped keys back to the file.
# `processed_reviews` is `required`, not `optional`: unlike seed-round.sh, this script never runs
# against a state file that could legitimately lack the field -- Step 2 always seeds it before Step
# 6 runs, so a missing one means the wrong file or a skipped seed, not a first-round path this
# script itself creates.
# The `-s` is load-bearing rather than cosmetic: `jq -e` without it evaluates the filter once per
# document and takes its exit status from the LAST one alone, so a file holding two concatenated
# documents would pass whenever the well-formed one came last.
state_shape_ok "${state_file}" required optional required \
  || fail "state file is not a single JSON object with a ledger array, a processed_reviews array, and, if present, an array-valued extra_commits: ${state_file}"

read -r round baseline session_head head_sha phase <<<"$(jq -r '[(.round // "null"), (.baseline // "null"), (.session_head // "null"), (.head_sha // "null"), (.phase // "null")] | @tsv' "${state_file}")" \
  || fail "failed to read round/baseline/session_head/head_sha/phase from the state file"

# `round`/`baseline` must be validated as integers BEFORE the phase gate below, not after: the
# phase gate's `review-received` branch counts this round's ledger rows with
# `jq --argjson r "${round}"`, and a non-numeric/null `round` would make that count vacuously 0
# (jq compares `.round == null` against nothing and finds nothing), passing the new zero-row check
# for entirely the wrong reason.
case "${round}" in ''|null|*[!0-9]*) fail "state file has no usable integer 'round' (got '${round}')" ;; esac
case "${baseline}" in ''|null|*[!0-9]*) fail "state file has no usable integer 'baseline' (got '${baseline}')" ;; esac
[ "${session_head}" != "null" ] && [ -n "${session_head}" ] || fail "state file has no 'session_head' -- round-zero creation and next-round routing must write it"
# `head_sha` is required on a `round-closed` arrival and OPTIONAL on a `review-received` one. The
# second is Step 3's empty-verdict path -- Step 6's Entry B2 -- where the analyst returned zero
# comments, so nothing was fixed and nothing was pushed, and `push-round.sh` (the only writer of this
# field) never ran. Demanding it there hard-stops the terminating round of a loop that never had a
# push to make, which is exactly the shape an all-approving first round takes. The zero-row property
# that makes this arrival legitimate is still verified, by the phase gate immediately below, so a
# `review-received` round that DOES have rows still fails loud -- just there rather than here. The
# delta on this arrival is 0 by construction (no commits), which the range computation below relies
# on rather than assumes.
if [ "${phase}" = "round-closed" ]; then
  [ "${head_sha}" != "null" ] && [ -n "${head_sha}" ] || fail "state file has no 'head_sha' -- push-round.sh writes it after a validated push"
elif [ "${head_sha}" = "null" ] || [ -z "${head_sha}" ]; then
  # Nothing was pushed, so the round's contract range is empty. Say that by making both ends the same
  # commit rather than by special-casing the diff below: every downstream step then runs unchanged and
  # reports `range=<sh>..<sh>` with `delta=0`, which is the truth rather than a substituted default.
  # The stale-head_sha guard further down passes this with a zero delta when the round records no
  # commit or only commits reachable from session_head; a recorded commit outside that history fails
  # it, because then something was fixed and never pushed.
  head_sha="${session_head}"
fi

# Gate on `phase` before computing anything. This script runs at exactly one point -- Step 6, right
# after close-round.sh reported ROUND_CLOSED -- so only round-closed and review-received are
# legal here, and the rest each name a specific upstream failure. `close-phase.sh` wrote this
# field back in Step 5; this is the independent re-check of that write, deliberately in a
# different process (see the header).
case "${phase}" in
  round-closed)
    # The normal full round-close path: close-phase.sh mapped a full-close/
    # verification-only dispatch's ROUND_CLOSED onto this value.
    ;;
  review-received)
    # Step 3's empty-verdict-array path -- and ONLY legitimate there: an approving review with no
    # comments, closed out by a close that ran close-phase.sh in `empty-verdict`
    # mode, which holds the phase here because that dispatch is not closing a round of its own. That
    # path's defining property is that Step 2 seeded ZERO ledger rows for this round, so verify that
    # directly rather than trusting the string alone -- a non-empty round left at "review-received"
    # is a missed or mis-moded terminal write (the failure this gate exists to catch), not a
    # legitimate empty round, and must not let baseline advance past it.
    # An empty round that later takes a CI-fix sub-round seeds `source: "ci"` ledger rows for THIS
    # round and runs a push-required full close -- not the no-rows close `empty-verdict` mode is
    # for. If that close's terminal write is still made in `empty-verdict` mode, phase stays
    # "review-received" on a round that now has rows, and this guard catches it -- loud, with the
    # fix named below, never a silent baseline advance past a round whose close never happened.
    round_rows=$(jq --argjson r "${round}" '[.ledger[]? | select(.round == $r)] | length' "${state_file}") \
      || fail "failed to count this round's ledger rows"
    [ "${round_rows}" = "0" ] \
      || fail "phase is \"review-received\" but round ${round} has ${round_rows} ledger row(s) -- that phase is only legal on Step 3's empty-verdict path, which seeds zero rows; a non-empty round must reach \"round-closed\", so the terminal write is missing or was made with the wrong close-phase.sh mode. Most likely cause: a CI-fix sub-round (Step 5's CI_FAILING simple handling) seeded \`source: \"ci\"\` rows for this round and its terminal close-phase.sh call was still made in mode \`empty-verdict\` instead of \`full-close\` -- rerun that terminal write with mode \`full-close\` (close-phase.sh is idempotent) rather than guessing at any other cause"
    ;;
  *)
    fail "phase is \"${phase}\" at round close, expected \"round-closed\" (a full close) or \"review-received\" (Step 3's empty-verdict path). \"fixed\" means close-phase.sh never ran after close-round.sh returned; \"watching\"/\"quiet\"/\"error\" mean the watch-review.sh conclusion was never replaced; \"ci-failed\" means this should not have reached Step 6 at all"
    ;;
esac

# 1. This round's own processed_reviews entry must exist. Step 2 seeds it; if it is missing, the
# round was never recorded and advancing baseline off nothing would silently skip its reviews.
entry_count=$(jq --argjson r "${round}" '[.processed_reviews[]? | select(.round == $r)] | length' "${state_file}") \
  || fail "failed to read processed_reviews from the state file"
[ "${entry_count}" = "1" ] \
  || fail "expected exactly 1 processed_reviews entry for round ${round}, found ${entry_count} (Step 2 seeds it; baseline must not advance off a missing or duplicated entry)"

# Typed before `max` ever sees them. jq orders across types rather than erroring, so a single
# string among the numbers wins every comparison -- `[200,"9"] | max` is `"9"`, the shell then
# accepts it as digits, and the baseline stays where it was. A review that never advances the
# baseline is re-detected as new on every round, forever.
# The EXISTENCE test is on the array, not on its rendered text. `join` serialises `null` to the
# empty string, so `review_ids: [200, null]` produced an empty `bad_ids` and passed a guard written
# to mean "there are no non-numeric values" -- and `max` then picked 200 and the metrics were
# written against a state file this check exists to refuse. The text is still built, but only to
# name the offenders in the message.
#
# The CONTAINER is typed first, and separately. `.review_ids[]?` iterates an OBJECT's values just as
# happily as an array's, so `review_ids: {"x": 200}` produced an empty offender list, `max` picked
# 200 out of it, and the baseline advanced off a shape no seed writes -- the same silent coercion
# the object-valued `processed_reviews` guard above exists to refuse, one level down. `length` is
# read from it too, as `comments_per_review`'s divisor, and an object's length is not its id count.
ids_type=$(jq -r --argjson r "${round}" \
  '[.processed_reviews[] | select(.round == $r) | (.review_ids | type)] | .[0] // "missing"' \
  "${state_file}") || fail "could not read this round's review_ids"
[ "${ids_type}" = "array" ] \
  || fail "round ${round}'s review_ids is ${ids_type}, not an array -- refusing to derive a baseline from it"

# And then the MEMBERS, against what a review id is rather than merely against jq's `number`:
# seed-round.sh writes positive integers, and `1.5` or `-1` passed a bare type test while still
# being no review that exists. `max` ignores the bad one whenever a real id outranks it, so the
# baseline looked right and `comments_per_review` was divided by a count including it. The `or`
# chain short-circuits left to right, which is what keeps `floor` off a non-number.
bad_ids_json=$(jq -c --argjson r "${round}" \
  '[.processed_reviews[] | select(.round == $r) | .review_ids[]?
    | select((type != "number") or (. != floor) or (. <= 0))]' \
  "${state_file}") || fail "could not read this round's review_ids"
if [ "${bad_ids_json}" != "[]" ]; then
  bad_ids=$(printf '%s' "${bad_ids_json}" | jq -r 'map(tojson) | join(", ")')
  fail "this round's review_ids contains a value that is not a positive integer (${bad_ids}) -- refusing to derive a baseline from it"
fi
if ! jq -e --argjson r "${round}" '
    [.processed_reviews[] | select(.round == $r) | .review_ids]
    | .[0] as $ids | ($ids | unique | length) == ($ids | length)
  ' "${state_file}" >/dev/null 2>&1; then
  fail "round ${round}'s review_ids contains duplicates -- refusing to derive metrics from a non-canonical review set"
fi

highest=$(jq -r --argjson r "${round}" '[.processed_reviews[] | select(.round == $r) | .review_ids[]?] | if length == 0 then "none" else (max | tostring) end' "${state_file}") \
  || fail "failed to read this round's review_ids"
[ "${highest}" != "none" ] || fail "round ${round}'s processed_reviews entry has no review_ids -- nothing to advance baseline to"
case "${highest}" in ''|*[!0-9]*) fail "round ${round}'s highest review id is not an integer (got '${highest}')" ;; esac

if [ "${highest}" -gt "${baseline}" ]; then
  new_baseline="${highest}"
else
  new_baseline="${baseline}"
fi

# `new_comment_count` is the numerator of comments_per_review, and Step 2 writes it when it seeds the
# entry. Defaulting a missing one to 0 would hand the trigger rule a permanent 0 -- the same silent
# degradation the vacuous-pathspec refusal above exists to prevent, from the other half of the rule.
ncc=$(jq -r --argjson r "${round}" '[.processed_reviews[] | select(.round == $r) | (.new_comment_count // "missing")] | .[0]' "${state_file}") \
  || fail "failed to read this round's new_comment_count"
case "${ncc}" in ''|missing|null|*[!0-9]*) fail "round ${round}'s processed_reviews entry has no integer 'new_comment_count' (got '${ncc}') -- Step 2 writes it when it seeds the entry, and comments_per_review cannot be derived without it" ;; esac

# Rounded to two decimals so the value stays readable in the state file and in the round's one-line
# note. Nothing compares it: the trigger rule works off the raw counts in `terminate-gate.sh`, so the
# precision here only has to stay readable, not decision-grade.
# `review_ids` is guaranteed non-empty here -- the `highest` check above already refused an entry
# without any, so this cannot divide by zero. The numerator is `ncc`, the shell value already
# validated above, rather than a second read of `.new_comment_count` -- so a bad value can only ever
# fail at its own check, not resurface here.
cpr=$(jq -r --argjson r "${round}" --argjson n "${ncc}" '[.processed_reviews[] | select(.round == $r) | (($n * 100 / (.review_ids | length) | round) / 100)] | .[0]' "${state_file}") \
  || fail "failed to derive comments_per_review"

# 2. Contract delta. Resolve both ends first so a bad sha fails here rather than producing an empty
# diff that reads as "no changes".
sh_full=$("${GIT}" -C "${repo_path}" rev-parse --verify --quiet "${session_head}^{commit}") \
  || fail "cannot resolve session_head '${session_head}' to a commit in ${repo_path}"
hs_full=$("${GIT}" -C "${repo_path}" rev-parse --verify --quiet "${head_sha}^{commit}") \
  || fail "cannot resolve head_sha '${head_sha}' to a commit in ${repo_path}"

# Refuse a vacuous pathspec (see the header). Checked against both ends so a round that deleted the
# whole contract surface still measures; `git ls-tree` exits 0 with empty output when nothing
# matches, so emptiness -- not the exit code -- is the signal, and a real command failure is caught
# separately.
if ! tracked_head=$("${GIT}" -C "${repo_path}" ls-tree -r --name-only "${hs_full}" -- "${pathspecs[@]}"); then
  fail "git ls-tree at head_sha failed while checking the contract pathspec"
fi
if ! tracked_base=$("${GIT}" -C "${repo_path}" ls-tree -r --name-only "${sh_full}" -- "${pathspecs[@]}"); then
  fail "git ls-tree at session_head failed while checking the contract pathspec"
fi
[ -n "${tracked_head}${tracked_base}" ] \
  || fail "contract pathspec matches no tracked file at either end of ${session_head:0:7}..${head_sha:0:7}: ${pathspecs[*]} -- the delta would be a silent 0 and Step 6's trigger rule needs a positive one to fire, so it would never fire. Pass the paths of the contract surface this PR changes"

if ! shortstat=$("${GIT}" -C "${repo_path}" diff --shortstat "${sh_full}..${hs_full}" -- "${pathspecs[@]}"); then
  fail "git diff --shortstat ${session_head}..${head_sha} failed"
fi

ins=$(printf '%s' "${shortstat}" | sed -n 's/.*[^0-9]\([0-9][0-9]*\) insertion.*/\1/p')
del=$(printf '%s' "${shortstat}" | sed -n 's/.*[^0-9]\([0-9][0-9]*\) deletion.*/\1/p')
[ -n "${ins}" ] || ins=0
[ -n "${del}" ] || del=0
delta=$(( ins - del ))

# The stale-head_sha guard: when session_head equals head_sha the range is empty, and a 0 delta is
# legitimate only when every commit this round records is reachable from session_head. The guard
# reads the commits on this round's ledger rows and its `extra_commits` entries, since a round whose
# only commit addresses no review comment (e.g. a required plugin version bump) holds no ledger row.
# Both `[]?` reads here are safe because step 0 already rejected a non-array `ledger` and a
# non-array `extra_commits`, on every path rather than only on this branch. A recorded commit that is
# already reachable from session_head was pushed before the session started and adds no delta; a
# recorded commit outside session_head's history shows a stale head_sha.
if [ "${sh_full}" = "${hs_full}" ]; then
  round_shas=$(jq -r --argjson r "${round}" '
      (.ledger[]? | select(.round == $r) | (.commits // [])[]?),
      ((.extra_commits // [])[]? | select(.round == $r) | .sha)' "${state_file}") \
    || fail "failed to read this round's recorded commits"
  round_commits=0
  unpushed=0
  while IFS= read -r sha; do
    [ -n "${sha}" ] || continue
    round_commits=$((round_commits + 1))
    "${GIT}" --no-replace-objects -C "${repo_path}" merge-base --is-ancestor "${sha}" "${sh_full}" 2>/dev/null \
      || unpushed=$((unpushed + 1))
  done <<<"${round_shas}"
  if [ "${unpushed}" != "0" ]; then
    fail "session_head equals head_sha (${session_head:0:7}) yet round ${round} records ${round_commits} commit(s), ${unpushed} outside session_head's history -- head_sha is stale, so the delta would be a false 0 (push-round.sh writes head_sha after a validated push)"
  fi
fi

tmp_state=$(mktemp "$(dirname "${state_file}")/.close-round-metrics.XXXXXX")
trap 'rm -f "${tmp_state}"' EXIT
if jq --argjson r "${round}" --argjson base "${new_baseline}" --argjson d "${delta}" --argjson cpr "${cpr}" \
     --arg now "$(date -u +%Y-%m-%dT%H:%M:%SZ)" '
      .baseline = $base
      | .processed_reviews = [ .processed_reviews[]
          | if .round == $r then .contract_line_delta = $d | .comments_per_review = $cpr else . end ]
      | .updated_at = $now' "${state_file}" > "${tmp_state}"; then
  # Validate the PRODUCED temp before installing it. Same modes as
  # the input check above: whatever the input had, this write's whole job is to leave both arrays
  # intact, so a temp failing this is a failed write regardless of where it started.
  state_shape_ok "${tmp_state}" required optional required \
    || fail "the metrics write produced an invalid state file -- refusing to install it (original left untouched)"
  mv "${tmp_state}" "${state_file}" || fail "failed to move updated state file into place"
else
  fail "failed to write baseline/contract_line_delta/comments_per_review to the state file"
fi

echo "ROUND_METRICS round=${round} baseline=${new_baseline} delta=${delta} cpr=${cpr} range=${sh_full:0:7}..${hs_full:0:7}"
