#!/usr/bin/env bash
#
# poll-reviews.sh <owner> <repo> <pr> <baseline> [head-sha]
#
# Detect new Copilot / github-advanced-security reviews by review ID. When head-sha is supplied,
# only reviews whose commit_id equals that exact head are returned; there is no stale-head fallback.
# Broken reads fail loudly and are never mistaken for quiet.
# watch-review.sh runs exactly this — it does not hand-roll its own loop.
#
# Output (one of):
#   NEW_REVIEWS=[{id,user,state,commit_id,submitted_at}, ...]   # feed each id to review-comments.sh
#   NO_NEW_REVIEW                                                # one empty window = "quiet"; the FINAL poll must have
#                                                                 # succeeded (still gate on CI/threads/GHAS)
#   POLL_ERROR=...                                              # broken poll — NOT quiet; diagnose + re-dispatch

set -uo pipefail

owner="${1:?usage: poll-reviews.sh <owner> <repo> <pr> <baseline>}"
repo="${2:?usage: poll-reviews.sh <owner> <repo> <pr> <baseline>}"
pr="${3:?usage: poll-reviews.sh <owner> <repo> <pr> <baseline>}"
baseline="${4:?usage: poll-reviews.sh <owner> <repo> <pr> <baseline> [head-sha]}"
expected_head="${5:-}"
[ "$#" -le 5 ] || { echo "POLL_ERROR=usage: poll-reviews.sh <owner> <repo> <pr> <baseline> [head-sha]"; exit 2; }
if [ -n "${expected_head}" ] && ! [[ "${expected_head}" =~ ^[0-9a-f]{40}$ ]]; then
  echo "POLL_ERROR=head sha must be 40 lowercase hexadecimal characters"
  exit 2
fi

max_polls="${MAX_POLLS:-38}"   # 38 x 8s ~= 5 min. Copilot usually returns in 1-3 min.
poll_interval="${POLL_INTERVAL:-8}"   # seconds between passes; no sleep follows the last pass
bot_re='^(copilot(-pull-request-reviewer)?|github-advanced-security)(\\[bot\\])?$'

# Validate numeric inputs up front — a non-integer baseline/MAX_POLLS would otherwise fail
# deep inside seq/jq in ambiguous ways (or be miscounted as a transient blip and retried).
# baseline is passed to jq via --argjson (below), never string-interpolated, so it can't inject.
case "${baseline}" in ''|*[!0-9]*) echo "POLL_ERROR=baseline must be a non-negative integer, got '${baseline}'"; exit 2;; esac
case "${max_polls}" in ''|*[!0-9]*) echo "POLL_ERROR=MAX_POLLS must be a positive integer, got '${max_polls}'"; exit 2;; esac
case "${poll_interval}" in ''|*[!0-9]*) echo "POLL_ERROR=POLL_INTERVAL must be a non-negative integer, got '${poll_interval}'"; exit 2;; esac
# Normalize base-10 so "00"/"038" aren't read as octal or slipped through as arithmetic 0.
# baseline also MUST be normalized before --argjson: JSON numbers disallow leading zeros, so a
# raw "038" would fail --argjson and be miscounted as a transient blip. max_polls must be > 0.
baseline=$((10#${baseline}))
max_polls=$((10#${max_polls}))
poll_interval=$((10#${poll_interval}))
[ "${max_polls}" -gt 0 ] || { echo "POLL_ERROR=MAX_POLLS must be > 0, got '${max_polls}'"; exit 2; }

fails=0
last_failed=0
# Bash arithmetic loop, not `seq` — a missing/failed `seq` would expand to nothing, skip all
# polling, and print NO_NEW_REVIEW, i.e. misread a broken environment as "quiet".
for (( i=1; i<=max_polls; i++ )); do
  # Fetch and parse in separate, checked steps. jq on EMPTY input exits 0 with no output, so
  # exit codes alone aren't enough — require n to be a real integer.
  if raw=$(gh api --hostname github.com --paginate --slurp "repos/${owner}/${repo}/pulls/${pr}/reviews?per_page=100") \
     && hits=$(printf '%s' "${raw}" | jq -c --argjson baseline "${baseline}" \
          --arg head "${expected_head}" 'add | [.[]
          | select(.user.login | test("'"${bot_re}"'"; "i"))
          | select(.id > $baseline)
          | select(($head == "") or (.commit_id == $head))
          | {id, user: .user.login, state, commit_id, submitted_at}]') \
     && n=$(printf '%s' "${hits}" | jq 'length') \
     && [ "${n}" -eq "${n}" ] 2>/dev/null; then
    fails=0
    last_failed=0
    if [ "${n}" -gt 0 ]; then echo "NEW_REVIEWS=${hits}"; exit 0; fi
  else
    fails=$((fails + 1))
    last_failed=1
    # These are EARLY exits, not the only line of defense against reporting a broken poll as
    # quiet -- that guarantee is the post-loop `last_failed` check below. Two ways to bail out
    # of the loop early rather than blipping: three consecutive failures, OR every attempt this
    # run had failed. The second clause matters because callers use MAX_POLLS=1 for a
    # point-in-time read (the orchestrator's Step 6 guard poll, init-round.sh's round-zero
    # check) -- it lets that single-attempt case fail fast with a POLL_ERROR here instead of
    # falling through to the post-loop guard. Either way, SKILL.md's rule 3 ("POLL_ERROR is
    # never quiet") is enforced: a failed guard poll can't walk into the termination gate as a
    # false convergence.
    if [ "${fails}" -ge 3 ] || [ "${fails}" -ge "${max_polls}" ]; then
      echo "POLL_ERROR=reviews fetch/parse failed ${fails}x of ${max_polls} attempt(s) (last at poll ${i})"
      exit 2
    fi
  fi
  [ "${i}" -lt "${max_polls}" ] && sleep "${poll_interval}"
done
# The loop can exit its window with fails=1 (an earlier success reset the consecutive counter)
# even though the LAST attempt failed -- neither in-loop threshold above can see that, since both
# only measure a consecutive run. Gate quiet on the final attempt's own outcome, not on the
# consecutive-failure counter.
if [ "${last_failed}" -eq 1 ]; then
  echo "POLL_ERROR=reviews fetch/parse failed on the final attempt (poll ${max_polls}; ${fails} consecutive)"
  exit 2
fi
echo "NO_NEW_REVIEW"
exit 0
