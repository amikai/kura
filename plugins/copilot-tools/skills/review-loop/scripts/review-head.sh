#!/usr/bin/env bash
#
# review-head.sh <owner> <repo> <pr> <review-id>
#
# The sha a REVIEW was made against -- GitHub's `commit_id` on the review object. SKILL.md Step 6's
# termination gate compares it against the PR's live head to answer "has anything reviewed the
# commit that is there now", which is a different question from the two comparisons that gate
# already made:
#
#   * the live read answers "is the measured commit still the head" -- freshness, nothing more;
#   * the `head_sha` comparison answers "is the measured commit the one this round PUSHED", and it
#     is conditional on the round having pushed, because `push-round.sh` is the only writer of that
#     field and a round that pushed nothing would otherwise compare against a value rounds old.
#
# Every round that can terminate is a round that pushed nothing -- a round with fixes to push has
# comments to review, so it advances instead. So on exactly the rounds where termination is decided,
# the second comparison did not apply and the first cannot tell a reviewed commit from an unreviewed
# one: a third party pushing between the review landing and the round close's own head read makes
# the close token, the live read and the state file agree on a commit no review has ever seen, and
# the loop terminates through it. This read is what closes that.
#
# Output (one of):
#   REVIEW_HEAD review=<id> sha=<40-hex>   # the commit this review was submitted against
#   REVIEW_HEAD_ERROR=...                  # broken read -- NEVER a licence to skip the comparison
#
# It is a bundled script rather than an inline `gh api` because a review is inside this loop's own
# review surface (SKILL.md operating rule 2), and because the one failure that matters here is
# silent: `gh api --jq .commit_id` exits 0 and prints the four characters `null` on a JSON null, and
# a caller comparing that against a real head sees a difference it would read as "the head moved".

set -uo pipefail

# Honors GH_BIN, like the other siblings that reach the network on a caller's behalf -- so a caller
# pointing it at a wrapper does not end up with the wrapper for some reads and the real `gh` here.
GH="${GH_BIN:-gh}"

usage="usage: review-head.sh <owner> <repo> <pr> <review-id>"
owner="${1:?${usage}}"
repo="${2:?${usage}}"
pr="${3:?${usage}}"
review_id="${4:?${usage}}"

# Numeric, base-10 normalized: a review id is what this reads by, and a non-numeric one would reach
# the API as a path segment and come back as a 404 that reads like a deleted review.
case "${review_id}" in
  ''|*[!0-9]*) echo "REVIEW_HEAD_ERROR=review id must be a positive integer, got '${review_id}'"; exit 2 ;;
esac
[ "$((10#${review_id}))" -gt 0 ] || {
  echo "REVIEW_HEAD_ERROR=review id must be a positive integer, got '${review_id}'"
  exit 2
}

script_dir=$(cd "$(dirname "${BASH_SOURCE[0]}")" >/dev/null 2>&1 && pwd) || {
  echo "REVIEW_HEAD_ERROR=could not resolve this script's own directory to locate lib.sh"
  exit 2
}
# shellcheck source=lib.sh
. "${script_dir}/lib.sh" || {
  echo "REVIEW_HEAD_ERROR=could not source lib.sh from ${script_dir}"
  exit 2
}

# Keep the API diagnosis with this script's error token.
if ! capture_split sha gh_err \
    "${GH}" api --hostname github.com "repos/${owner}/${repo}/pulls/${pr}/reviews/${review_id}" \
    --jq '.commit_id'; then
  echo "REVIEW_HEAD_ERROR=gh api reviews/${review_id} fetch failed"
  printf '%s\n' "${gh_err:-${sha}}" | sed 's/^/  /'
  exit 2
fi

# Shape, not emptiness. `null` (a review with no commit_id), an empty string, an abbreviated sha and
# a stray line of gh output are all things this must refuse rather than hand on: the caller's whole
# use of the value is an equality test against a 40-hex head, and every one of those loses that test
# in a way that looks like "the head moved" instead of "the read failed".
case "${sha}" in
  *[!0-9a-f]* | "") echo "REVIEW_HEAD_ERROR=review ${review_id} returned no 40-hex commit_id: '${sha}'"; exit 2 ;;
esac
[ "${#sha}" -eq 40 ] || {
  echo "REVIEW_HEAD_ERROR=review ${review_id} returned no 40-hex commit_id: '${sha}'"
  exit 2
}

echo "REVIEW_HEAD review=${review_id} sha=${sha}"
