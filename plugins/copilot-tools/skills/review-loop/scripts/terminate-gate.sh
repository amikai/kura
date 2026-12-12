#!/usr/bin/env bash
#
# terminate-gate.sh [--deep] <owner> <repo> <pr> <state-file>
#
# Contract and routing: SKILL.md Step 6. Tests: tests/terminate-gate.bats.
#
# Plain mode scores persisted stop policies and polls once; that point-in-time read alone cannot
# establish convergence. --deep rechecks live-head review evidence, CI and threads. Automatic
# review appearance belongs to watch-review.sh; a no-push close needs no same-head re-review.
#
# NO CUR_JSON IN --deep: a quiet round may have no current processed_reviews entry. Deep mode
# checks processed review history without scoring the current round's no-progress streak.
# Policy fields and retry identity: references/state.schema.json.
#
# Absent policy fields may use defaults; present invalid values must fail rather than be repaired.
# Compare raw comment/review ratios by cross-multiplication: rounded display values can falsely
# look flat. Persist the scored round with the streak so retries do not increment it again.
#
# Live-head reads bracket the deep checks because CI may wait while a new push lands. Comparing
# only the first head with a review's immutable commit_id would miss that race.
#
# Sweep classification checks human ownership before incompleteness, then unresolved/foreign
# counts. Read-only recovery candidates are incomplete even though a normal-mode sweep would
# resolve them; they must not be excused from the termination decision. The unresolved-count check
# remains a defensive backstop if the sibling sweep's incomplete classification stops covering a
# case. CI and sweep errors fail the read rather than providing evidence that the PR is clean.
#
# GH_BIN / GIT_BIN reach the bundled readers; MAX_POLLS controls the point-in-time poll.
# TERMINATE_GATE_ROUND_CAP / TERMINATE_GATE_NO_PROGRESS_LIMIT supply absent policy defaults.
#
# The final stdout line is the decision; preceding lines carry its input evidence.
# Exit: 0 on TERMINATE_*, 1 on NOT_CONVERGED, 2 on GATE_ERROR, 3 on PAUSE_HUMAN_THREAD.

set -uo pipefail

usage="usage: terminate-gate.sh [--deep] <owner> <repo> <pr> <state-file>"

# Leading-only, same convention (and the same reasoning) as sweep-threads.sh's own --read-only
# parser: its callers in SKILL.md Step 6 always pass --deep first, if at all. A trailing occurrence
# is refused by the tail check below the operand binds -- the loop here only `break`s on the first
# non-option and does not reject anything after it, so without that check
# `terminate-gate.sh o r 7 <state> --deep` would run plain mode.
deep=false
while [ "$#" -gt 0 ]; do
  case "$1" in
    --deep) deep=true; shift ;;
    --*) echo "GATE_ERROR source=state detail=unknown argument '$1'"; exit 2 ;;
    *) break ;;
  esac
done

owner="${1:?${usage}}"
repo="${2:?${usage}}"
pr="${3:?${usage}}"
state_file="${4:?${usage}}"
shift 4
# The tail check the leading-only convention above needs to be true. Echoed inline rather than via
# `fail()`, which does not exist yet -- lib.sh is sourced below -- matching the unknown-argument arm
# in the parser above, and keeping the same `source=state` so the GATE_ERROR-per-source set stays
# coherent.
if [ "$#" -gt 0 ]; then
  echo "GATE_ERROR source=state detail=unexpected argument after <state-file>: '$1' -- options are leading-only, put --deep before <owner>"
  exit 2
fi

GH="${GH_BIN:-gh}"

script_dir=$(cd "$(dirname "${BASH_SOURCE[0]}")" >/dev/null 2>&1 && pwd) \
  || { echo "GATE_ERROR source=state detail=could not resolve this script's own directory to locate lib.sh"; exit 2; }
# shellcheck source=lib.sh
. "${script_dir}/lib.sh" \
  || { echo "GATE_ERROR source=state detail=could not source lib.sh from ${script_dir}"; exit 2; }

# REPLAY_ROUTER_PIN_START step6_shared_state_and_policy
fail() {  # <source> <detail>
  # The detail is collapsed to ONE line here, in the function, rather than at each of the ~20 call
  # sites. This script's contract is that its decision is the LAST line of its output, and two call
  # sites can carry a multi-line detail: the live-head read captures `gh`'s stderr with `2>&1`, and the
  # sweep's failure is multi-line by `sweep-threads.sh`'s own contract. Measured before this collapse:
  # a three-line gh stderr left `see https://docs.github.com for help` as the last line instead of the
  # GATE_ERROR line. `tr` rather than a `${//}` expansion because gh stderr carries CR and TAB too.
  echo "GATE_ERROR source=$1 detail=$(printf '%s' "$2" | tr '\n\r\t' '   ')"
  exit 2
}

# True if $1 is a base-10 non-negative integer at least $2. Shared by every persisted-policy-field
# read below (Finding 2): the same predicate decides both "is this env override usable" and "is
# this persisted value usable", so the two never silently drift apart.
is_valid_int() {  # <value> <min>
  case "$1" in ''|*[!0-9]*) return 1 ;; esac
  [ "$1" -ge "$2" ]
}

[ -f "${state_file}" ] || fail state "state file not found: ${state_file}"

# Same root-shape guard close-round-metrics.sh uses (plain mode always runs right after it, on the
# same file): ledger/extra_commits optional (this script never creates either), processed_reviews
# required -- close-round-metrics.sh's own seed makes a missing one mean the wrong file, never a
# legitimate first-round shape this script itself would create.
state_shape_ok "${state_file}" optional optional required \
  || fail state "state file is not a single JSON object with, if present, array-valued ledger/extra_commits, and a required array-valued processed_reviews: ${state_file}"
if ! jq -e '
    all(.processed_reviews[];
      type == "object"
      and (.review_ids | type) == "array"
      and (.review_ids | length) > 0
      and all(.review_ids[]; type == "number" and . == floor and . > 0)
      and ((.review_ids | unique | length) == (.review_ids | length)))
  ' "${state_file}" >/dev/null 2>&1; then
  fail state "processed_reviews review_ids must be non-empty unique positive-integer arrays"
fi

read -r round baseline <<<"$(jq -r '[(.round // "null"), (.baseline // "null")] | @tsv' "${state_file}")" \
  || fail state "failed to read round/baseline from the state file"
case "${round}" in ''|null|*[!0-9]*) fail state "state file has no usable integer 'round' (got '${round}')" ;; esac
case "${baseline}" in ''|null|*[!0-9]*) fail state "state file has no usable integer 'baseline' (got '${baseline}')" ;; esac

# --- Round cap: read what's there, seed what's missing (plain mode persists the seed below,
# alongside the no-progress fields; --deep re-reads whatever plain mode already seeded for this
# round and never persists it itself). The trip check itself happens further down in EACH mode,
# after plain mode's persist write -- checking it here, before that write, would let a state file
# seeded and capped on the very same call report TERMINATE_ROUND_CAP without ever having written
# the cap it just reported. ---
# Initialised at the top level, not inside the already-scored branch below: the PROGRESS line
# always interpolates it and `set -u` would abort on a round that never entered that branch.
rescored=false
ROUND_CAP_DEFAULT=40
# ABSENT is asked with `has`, not with `//`. `//` is jq's alternative operator: it fires on null and
# on false as well as on a missing key, and it also cannot tell a stored literal "absent" from a
# missing one -- so a state file carrying `round_cap: null`, `round_cap: false` or
# `round_cap: "absent"` was read as absent and SILENTLY REPAIRED to the default, rewriting the
# persisted value, which is exactly what this block claims not to do. Measured on all four fields.
# So presence is read as its own boolean and no in-band sentinel is used: any sentinel string a state
# file could itself contain reopens the same hole, and a NUL one is not an option because command
# substitution strips NULs.
read -r round_cap_present round_cap_raw <<<"$(jq -r '[(has("round_cap") | tostring), (.round_cap | tostring)] | @tsv' "${state_file}")" \
  || fail state "failed to read round_cap from the state file"
if [ "${round_cap_present}" != true ]; then
  round_cap="${ROUND_CAP_DEFAULT}"
  if [ -n "${TERMINATE_GATE_ROUND_CAP:-}" ]; then
    is_valid_int "${TERMINATE_GATE_ROUND_CAP}" 1 \
      || fail state "TERMINATE_GATE_ROUND_CAP override is not a valid integer >= 1, got: '${TERMINATE_GATE_ROUND_CAP}'"
    round_cap="${TERMINATE_GATE_ROUND_CAP}"
  fi
else
  is_valid_int "${round_cap_raw}" 1 \
    || fail state "state file's round_cap is not a valid integer >= 1, found: '${round_cap_raw}' -- refusing to substitute a default over a persisted value"
  round_cap="${round_cap_raw}"
fi

# REPLAY_ROUTER_PIN_END step6_shared_state_and_policy
# REPLAY_ROUTER_PIN_START step6_plain_mode_stop_rules
if [ "${deep}" != true ]; then
  # ============================== PLAIN MODE ==============================
  NO_PROGRESS_LIMIT_DEFAULT=3

  # Presence as its own boolean per field, for the reason the round_cap read above records.
  read -r np_limit_present no_progress_limit_raw np_streak_present no_progress_streak_raw \
          np_scored_present no_progress_scored_round_raw <<<"$(jq -r '
    [(has("no_progress_limit") | tostring), (.no_progress_limit | tostring),
     (has("no_progress_streak") | tostring), (.no_progress_streak | tostring),
     (has("no_progress_scored_round") | tostring), (.no_progress_scored_round | tostring)]
    | @tsv' "${state_file}")" \
    || fail state "failed to read no_progress_limit/no_progress_streak/no_progress_scored_round from the state file"

  if [ "${np_limit_present}" != true ]; then
    no_progress_limit="${NO_PROGRESS_LIMIT_DEFAULT}"
    if [ -n "${TERMINATE_GATE_NO_PROGRESS_LIMIT:-}" ]; then
      is_valid_int "${TERMINATE_GATE_NO_PROGRESS_LIMIT}" 1 \
        || fail state "TERMINATE_GATE_NO_PROGRESS_LIMIT override is not a valid integer >= 1, got: '${TERMINATE_GATE_NO_PROGRESS_LIMIT}'"
      no_progress_limit="${TERMINATE_GATE_NO_PROGRESS_LIMIT}"
    fi
  else
    is_valid_int "${no_progress_limit_raw}" 1 \
      || fail state "state file's no_progress_limit is not a valid integer >= 1, found: '${no_progress_limit_raw}' -- refusing to substitute a default over a persisted value"
    no_progress_limit="${no_progress_limit_raw}"
  fi

  if [ "${np_streak_present}" != true ]; then
    no_progress_streak=0
  else
    is_valid_int "${no_progress_streak_raw}" 0 \
      || fail state "state file's no_progress_streak is not a valid non-negative integer, found: '${no_progress_streak_raw}' -- refusing to substitute a default over a persisted value"
    no_progress_streak="${no_progress_streak_raw}"
  fi

  # A resumed session re-running Step 6 from the top for a round already scored -- never a normal
  # forward step. Reuse the persisted streak verbatim rather than recompute it a second time.
  already_scored=false
  if [ "${np_scored_present}" = true ]; then
    is_valid_int "${no_progress_scored_round_raw}" 0 \
      || fail state "state file's no_progress_scored_round is not a valid non-negative integer, found: '${no_progress_scored_round_raw}' -- refusing to substitute a default over a persisted value"
    [ "${no_progress_scored_round_raw}" = "${round}" ] && already_scored=true
  fi

  cur_json=$(jq -c --argjson r "${round}" '[.processed_reviews[]? | select(.round == $r)]' "${state_file}") \
    || fail state "failed to read this round's processed_reviews entry"
  [ "$(printf '%s' "${cur_json}" | jq 'length')" = "1" ] \
    || fail state "expected exactly 1 processed_reviews entry for round ${round}, found $(printf '%s' "${cur_json}" | jq 'length') -- close-round-metrics.sh must run, and succeed, before this gate"

  cur_delta=$(printf '%s' "${cur_json}" | jq -r '.[0].contract_line_delta // "null"')
  [ "${cur_delta}" != "null" ] \
    || fail state "round ${round}'s processed_reviews entry has no contract_line_delta -- close-round-metrics.sh must run before this gate"

  if [ "${already_scored}" = true ]; then
    # SKILL.md documents this line as `PROGRESS fired=<bool> …` and Step 6 reads it to decide
    # whether to add the followup directive, so `fired` must stay a bare bool and the line must
    # stay whitespace-parseable. It emitted `fired=unknown (already scored this round)`, which is
    # neither. The value is not unknown, it is recoverable: reaching here means
    # `no_progress_scored_round == round`, and the streak is bumped only on the else arm below, so
    # a non-zero persisted streak IS this round's own verdict.
    if [ "${no_progress_streak}" -gt 0 ]; then fired=true; else fired=false; fi
    rescored=true
  else
    prev_round=$(( round - 1 ))
    prev_json=$(jq -c --argjson r "${prev_round}" '[.processed_reviews[]? | select(.round == $r)]' "${state_file}") \
      || fail state "failed to read round ${prev_round}'s processed_reviews entry"

    progress=$(jq -n --argjson cur "${cur_json}" --argjson prev "${prev_json}" '
      ($cur[0]) as $c
      | (if ($prev | length) == 1 then $prev[0] else null end) as $p
      | ($c.new_comment_count) as $cncc
      | ($c.review_ids | length) as $clen
      | ($c.contract_line_delta) as $cdelta
      | {
          comparable: ($p != null and ($p | has("comments_per_review"))),
          cur_ncc: $cncc, cur_len: $clen, cur_delta: $cdelta,
          prev_ncc: (if $p == null then null else $p.new_comment_count end),
          prev_len: (if $p == null then null else ($p.review_ids | length) end),
          prev_delta: (if $p == null then null else $p.contract_line_delta end)
        }
      | . + {
          flat_or_up: (if .comparable then (.cur_ncc * .prev_len >= .prev_ncc * .cur_len) else false end),
          both_growing: (if .comparable then (.cur_delta > 0 and .prev_delta > 0) else false end)
        }
      | . + { fired: (.comparable and .flat_or_up and .both_growing) }
    ') || fail state "failed to compute the round-over-round progress comparison"

    fired=$(printf '%s' "${progress}" | jq -r '.fired')

    if [ "${fired}" = "true" ]; then
      no_progress_streak=$(( no_progress_streak + 1 ))
    else
      no_progress_streak=0
    fi
  fi

  # Persist round_cap/no_progress_limit/no_progress_streak/no_progress_scored_round now, before the
  # no-progress stop rule is evaluated, so the audit trail (and a resumed session) reflects this
  # round's streak regardless of what this gate decides next. Same mktemp-validate-install idiom
  # close-round-metrics.sh uses.
  tmp_state=$(mktemp "$(dirname "${state_file}")/.terminate-gate.XXXXXX") \
    || fail state "failed to create a temp file next to the state file"
  trap 'rm -f "${tmp_state}"' EXIT
  if ! jq --argjson cap "${round_cap}" --argjson lim "${no_progress_limit}" --argjson streak "${no_progress_streak}" \
       --argjson r "${round}" --arg now "$(date -u +%Y-%m-%dT%H:%M:%SZ)" '
         .round_cap = $cap | .no_progress_limit = $lim | .no_progress_streak = $streak
         | .no_progress_scored_round = $r | .updated_at = $now
       ' "${state_file}" > "${tmp_state}"; then
    fail state "failed to write round_cap/no_progress_limit/no_progress_streak to the state file"
  fi
  state_shape_ok "${tmp_state}" optional optional required \
    || fail state "the stop-rule write produced an invalid state file -- refusing to install it (original left untouched)"
  mv "${tmp_state}" "${state_file}" || fail state "failed to move updated state file into place"
  trap - EXIT

  if [ "${round}" -ge "${round_cap}" ]; then
    echo "TERMINATE_ROUND_CAP round=${round} cap=${round_cap}"
    exit 0
  fi

  if [ "${no_progress_streak}" -ge "${no_progress_limit}" ]; then
    echo "TERMINATE_NO_PROGRESS round=${round} streak=${no_progress_streak} limit=${no_progress_limit}"
    exit 0
  fi

  echo "PROGRESS fired=${fired} streak=${no_progress_streak} cap=${round_cap} limit=${no_progress_limit} rescored=${rescored}"

  # --- The weak, single-shot read. NOT a quiet-window claim -- see the header. ---
  poll_out=$(MAX_POLLS="${MAX_POLLS:-1}" bash "${script_dir}/poll-reviews.sh" "${owner}" "${repo}" "${pr}" "${baseline}")
  poll_status=$?
  echo "POLL ${poll_out}"
  case "${poll_status}" in
    0)
      case "${poll_out}" in
        NEW_REVIEWS=*)
          payload="${poll_out#NEW_REVIEWS=}"
          echo "NOT_CONVERGED reason=new_review payload=${payload}"
          exit 1
          ;;
        NO_NEW_REVIEW)
          echo "NOT_CONVERGED reason=await_monitor"
          exit 1
          ;;
        *) fail poll "unrecognized poll-reviews.sh output on a zero exit: ${poll_out}" ;;
      esac
      ;;
    *) fail poll "${poll_out}" ;;
  esac
fi
# REPLAY_ROUTER_PIN_END step6_plain_mode_stop_rules

# REPLAY_ROUTER_PIN_START step6_termination_gate
# ============================== --deep MODE ==============================
# Only reached once Step 6 already holds a genuine quiet signal (Step 1's evidenced quiet window,
# or Step 3's empty-verdict-array terminal outcome) -- see the header for why plain mode's own weak
# poll must never reach here on its own.

# Re-check the round cap here too (cheap, no network): plain mode already checked and persisted it
# for this exact round before handing off to Step 1/Step 3, so this is a repeat of a decision
# already made, not a second seeding -- deep mode never writes `round_cap` itself.
if [ "${round}" -ge "${round_cap}" ]; then
  echo "TERMINATE_ROUND_CAP round=${round} cap=${round_cap}"
  exit 0
fi

# --- One more reviews-API read before the convergence work. Same single-shot call as plain mode's;
# --- not a lag-spanning confirmation -- see the --deep note above. Right before it feeds
# a terminal decision (rule 7). Never treat a broken poll as quiet. ---
poll_out=$(MAX_POLLS="${MAX_POLLS:-1}" bash "${script_dir}/poll-reviews.sh" "${owner}" "${repo}" "${pr}" "${baseline}")
poll_status=$?
echo "POLL ${poll_out}"
case "${poll_status}" in
  0)
    case "${poll_out}" in
      NEW_REVIEWS=*)
        payload="${poll_out#NEW_REVIEWS=}"
        echo "NOT_CONVERGED reason=new_review payload=${payload}"
        exit 1
        ;;
      NO_NEW_REVIEW) : ;;
      *) fail poll "unrecognized poll-reviews.sh output on a zero exit: ${poll_out}" ;;
    esac
    ;;
  *) fail poll "${poll_out}" ;;
esac

# --- Live PR head, read here and now -- never a sha handed in by a caller. Every
# later read in this script is keyed off this value. ---
if ! capture_split live_head gh_err \
    "${GH}" api --hostname github.com "repos/${owner}/${repo}/pulls/${pr}" --jq '.head.sha'; then
  fail live-head "gh api pulls/${pr} --jq .head.sha failed: ${gh_err:-${live_head}}"
fi
case "${live_head}" in
  *[!0-9a-f]* | "")
    fail live-head "pulls/${pr}.head.sha did not return a 40-hex sha: '${live_head}' -- gh exits 0 on a JSON null and prints the four characters 'null', which must never be read as a comparable sha"
    ;;
esac
[ "${#live_head}" -eq 40 ] \
  || fail live-head "pulls/${pr}.head.sha did not return a 40-hex sha: '${live_head}'"
echo "LIVE_HEAD ${live_head}"

# Automatic review is awaited only after PR creation or a round-close push. A no-push round reaches
# this gate directly and must not manufacture a same-head re-review requirement. The fresh poll,
# reviewed-head comparison, CI, and thread sweep below are the complete convergence evidence.

# --- CI, fresh, at the live head. ci-gate.sh's own four-way exit contract IS the classification --
# no agreement test needed, see the header. ---
ci_out=$(bash "${script_dir}/ci-gate.sh" "${owner}" "${repo}" "${live_head}")
ci_status=$?
echo "CI ${ci_out}"
case "${ci_status}" in
  0) : ;; # CI_GREEN
  1) echo "NOT_CONVERGED reason=ci_pending detail=${ci_out}"; exit 1 ;;
  2) fail ci-gate "${ci_out}" ;;
  3) echo "NOT_CONVERGED reason=ci_failing detail=${ci_out}"; exit 1 ;;
  *) fail ci-gate "unrecognized ci-gate.sh exit ${ci_status}: ${ci_out}" ;;
esac

# --- Sweep, fresh, read-only. Classified on the read's own facts alone -- see the header for why
# this order (foreign_human, then incomplete, then non-foreign unresolved, then foreign) is
# exhaustive and mutually exclusive. ---
sweep_out=$(bash "${script_dir}/sweep-threads.sh" --read-only "${owner}" "${repo}" "${pr}" "${state_file}")
sweep_status=$?
echo "SWEEP_LINES_START"
printf '%s\n' "${sweep_out}"
echo "SWEEP_LINES_END"
if [ "${sweep_status}" = 2 ]; then
  fail sweep "${sweep_out}"
fi

result_line=$(printf '%s\n' "${sweep_out}" | grep '^SWEEP_RESULT ' | tail -n 1) \
  || fail sweep "no SWEEP_RESULT line in sweep-threads.sh's output"
incomplete=false
printf '%s\n' "${sweep_out}" | grep -q '^SWEEP_INCOMPLETE ' && incomplete=true

unresolved=$(printf '%s' "${result_line}" | sed -n 's/.*unresolved=\([0-9][0-9]*\).*/\1/p')
foreign=$(printf '%s' "${result_line}" | sed -n 's/.*foreign=\([0-9][0-9]*\).*/\1/p')
foreign_human=$(printf '%s' "${result_line}" | sed -n 's/.*foreign_human=\([0-9][0-9]*\).*/\1/p')
[ -n "${unresolved}" ] && [ -n "${foreign}" ] && [ -n "${foreign_human}" ] \
  || fail sweep "could not parse unresolved/foreign/foreign_human from SWEEP_RESULT line: ${result_line}"

if [ "${foreign_human}" -gt 0 ]; then
  echo "PAUSE_HUMAN_THREAD threads=${foreign_human}"
  exit 3
fi

# Checked BEFORE the unresolved/foreign counts, not after: `--read-only` never mutates, so a
# thread a normal-mode sweep would have auto-resolved (bot-authored throughout, ledger evidence)
# still reads as unresolved here -- it is IN the counts below, not separate from them. Checking
# `incomplete` first is what keeps that case labelled as the drift it is rather than
# falling through to the harsher "unresolved_threads"/"foreign_bot_thread" labels, which are for
# a read that has no such explanation at all.
if [ "${incomplete}" = true ]; then
  echo "NOT_CONVERGED reason=sweep_incomplete"
  exit 1
fi

non_foreign_unresolved=$(( unresolved - foreign ))
if [ "${non_foreign_unresolved}" -gt 0 ]; then
  echo "NOT_CONVERGED reason=unresolved_threads count=${non_foreign_unresolved}"
  exit 1
fi

if [ "${foreign}" -gt 0 ]; then
  echo "NOT_CONVERGED reason=foreign_bot_thread count=${foreign}"
  exit 1
fi

# --- Has ANY review this loop has processed been made against the live head? Walk the processed
# review ids newest-first, across every processed_reviews entry (not just this round's -- see NO
# CUR_JSON IN --deep in the header), and stop at the first whose commit_id equals the live head;
# newest-first keeps the common case at one read. This is deliberately NOT "the newest processed
# review was made against the live head": a late-arriving review of an OLDER commit --
# ingested by a poll, or by the sweep's foreign_bot_thread route, which is head-agnostic -- would pin
# the highest id to a historical sha, and a no-push round can never produce a higher-id current-head
# review to displace it, so that predicate livelocks on head_unreviewed against round_cap. If no
# processed review matches, something has been pushed that no review has ever seen; the reported
# reviewed_head is then the newest review's, the one a fresh current-head review would supersede. ---
processed_ids=$(jq -r '[.processed_reviews[]?.review_ids[]?] | unique | reverse | .[]' "${state_file}") \
  || fail state "failed to read the processed review ids from the state file"
[ -n "${processed_ids}" ] \
  || fail state "state file has no processed review to check freshness against -- seed-round.sh must have run at least once"

reviewed_head=""
newest_reviewed_head=""
for review_id in ${processed_ids}; do
  case "${review_id}" in *[!0-9]* | "") fail state "processed review id is not an integer: '${review_id}'" ;; esac
  review_head_out=$(bash "${script_dir}/review-head.sh" "${owner}" "${repo}" "${pr}" "${review_id}")
  review_head_status=$?
  echo "REVIEW_HEAD_CHECK ${review_head_out}"
  [ "${review_head_status}" -eq 0 ] || fail review-head "${review_head_out}"
  candidate=$(printf '%s' "${review_head_out}" | sed -n 's/^REVIEW_HEAD review=[0-9]* sha=\([0-9a-f]\{40\}\)$/\1/p')
  [ -n "${candidate}" ] || fail review-head "could not parse sha from review-head.sh's output: ${review_head_out}"
  [ -n "${newest_reviewed_head}" ] || newest_reviewed_head="${candidate}"
  if [ "${candidate}" = "${live_head}" ]; then
    reviewed_head="${candidate}"
    break
  fi
done

if [ -z "${reviewed_head}" ]; then
  echo "NOT_CONVERGED reason=head_unreviewed live_head=${live_head} reviewed_head=${newest_reviewed_head}"
  exit 1
fi

# Copilot lists findings in unchanged code only in its overview's Previously missed section, with no
# inline thread, so a reviewed head with an empty packet can still carry open findings.
overview_out=$(bash "${script_dir}/review-overview.sh" "${owner}" "${repo}" "${pr}" "${live_head}")
overview_status=$?
[ "${overview_status}" -eq 0 ] || fail review-overview "${overview_out}"
overview_re='^REVIEW_OVERVIEW head=[0-9a-f]\{40\} previously_missed=\([0-9]*\) reviews=\([0-9,]*\)$'
missed=$(printf '%s' "${overview_out}" | sed -n "s/${overview_re}/\1 \2/p")
[ -n "${missed}" ] \
  || fail review-overview "could not parse review-overview.sh's output: ${overview_out}"
read -r missed_count missed_reviews <<<"${missed}"

# Re-read the head and require it not to have moved. Construction removes ONE hazard -- a sha handed
# in by a caller -- and it cannot remove this one: `reviewed_head` comes from the review's own
# `commit_id`, a historical value no later push can move, and `live_head` was read minutes ago at the
# top of --deep mode. Between the two reads this script runs `ci-gate.sh` (up to its full poll
# budget), the sweep, `review-head.sh` and `review-overview.sh`. The Previously missed count is
# branched on only after this re-read, so a push in that window never routes a count or review ids
# read for the old head. A push landing in that window leaves BOTH sides of the
# comparison above at their pre-push values, so they compare equal and the round is declared
# converged against a sha that is no longer the head -- the exact stale-sha outcome, reached without
# any caller-supplied sha being involved. Only a second read can see it.
if ! capture_split live_head_now gh_err \
    "${GH}" api --hostname github.com "repos/${owner}/${repo}/pulls/${pr}" --jq '.head.sha'; then
  fail live-head "gh api pulls/${pr} --jq .head.sha failed on the convergence re-read: ${gh_err:-${live_head_now}}"
fi
case "${live_head_now}" in
  *[!0-9a-f]* | "") fail live-head "convergence re-read returned a non-sha: '${live_head_now}'" ;;
esac
# Same length check the first read makes. Without it a hex-but-wrong-length value could only ever be
# reported as head_moved_during_gate (equality with the already-validated 40-hex first read being
# impossible) -- fail-closed, but under a label that names the wrong cause.
[ "${#live_head_now}" -eq 40 ] \
  || fail live-head "convergence re-read returned a ${#live_head_now}-char value, not a 40-char sha: '${live_head_now}'"
if [ "${live_head_now}" != "${live_head}" ]; then
  echo "NOT_CONVERGED reason=head_moved_during_gate live_head=${live_head} live_head_now=${live_head_now} reviewed_head=${reviewed_head}"
  exit 1
fi

if [ "${missed_count}" -gt 0 ]; then
  # Step 6 seeds these reviews with no comments, on the premise that their inline comments already
  # have ledger rows. A review absent from processed_reviews breaks that premise, so it gets its
  # own reason and pauses instead of seeding.
  unprocessed=""
  for missed_id in ${missed_reviews//,/ }; do
    printf '%s\n' "${processed_ids}" | grep -qx "${missed_id}" \
      || unprocessed="${unprocessed:+${unprocessed},}${missed_id}"
  done
  if [ -n "${unprocessed}" ]; then
    echo "NOT_CONVERGED reason=previously_missed_unprocessed head=${live_head} reviews=${unprocessed}"
    exit 1
  fi
  echo "NOT_CONVERGED reason=previously_missed head=${live_head} count=${missed_count}" \
       "reviews=${missed_reviews}"
  exit 1
fi

echo "TERMINATE_CONVERGED head=${live_head} round=${round}"
exit 0
# REPLAY_ROUTER_PIN_END step6_termination_gate
