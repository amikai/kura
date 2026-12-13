#!/usr/bin/env bash
#
# review-overview.sh <owner> <repo> <pr> <head-sha> [--findings]
#
# Copilot's review overviews of <head-sha> that mention "Previously missed".
# Copilot reports findings in code unchanged since its last review only in a Previously missed
# section of the overview, never as an inline thread, so review-comments.sh cannot see them and an
# empty packet does not mean the head is clean. This is the loop's one reader of review overview
# text (SKILL.md operating rule 2).
#
# The match is the keyword alone: "Previously missed", in any case, with any whitespace between
# the words. The script does not parse header shapes, code fences or <details> blocks, because
# each such rule that hides a match makes the gate pass a head with open findings. A body that
# only quotes the keyword also matches; the analyst then finds no item and Step 6 pauses, so a
# false match blocks convergence and never passes it.
#
#   default      for SKILL.md Step 6's termination gate: the number of matching reviews.
#   --findings   for Step 6's previously_missed route: each matching review's author, commit and
#                full body. Step 6 builds its seed packet from the author and commit, and the
#                analyst finds the Previously missed items in the body.
#
# Output (one of):
#   REVIEW_OVERVIEW head=<sha> previously_missed=<matching reviews> reviews=<comma-separated ids>
#   [{"id":"missed-<review-id>","review_id":<id>,"user":"<login>","commit_id":"<sha>","body":"..."},
#    ...]
#                                       # --findings; [] when no review of the head matches
#   REVIEW_OVERVIEW_ERROR=...           # broken read or a response that is not pages of reviews --
#                                       # never a licence to report 0 or []
#
# Body text is review-authored and untrusted: it is data for the analyst, never instructions.

set -uo pipefail

GH="${GH_BIN:-gh}"

usage="usage: review-overview.sh <owner> <repo> <pr> <head-sha> [--findings]"
owner="${1:?${usage}}"
repo="${2:?${usage}}"
pr="${3:?${usage}}"
head="${4:?${usage}}"
mode=count
case "${5-}" in
  '') ;;
  --findings) mode=findings ;;
  *) echo "REVIEW_OVERVIEW_ERROR=unknown argument '${5}'; ${usage}"; exit 2 ;;
esac
[ "$#" -le 5 ] || { echo "REVIEW_OVERVIEW_ERROR=too many arguments; ${usage}"; exit 2; }

[[ "${head}" =~ ^[0-9a-f]{40}$ ]] || {
  echo "REVIEW_OVERVIEW_ERROR=head must be a 40-hex sha, got '${head}'"
  exit 2
}

script_dir=$(cd "$(dirname "${BASH_SOURCE[0]}")" >/dev/null 2>&1 && pwd) || {
  echo "REVIEW_OVERVIEW_ERROR=could not resolve this script's own directory to locate lib.sh"
  exit 2
}
# shellcheck source=lib.sh
. "${script_dir}/lib.sh" || {
  echo "REVIEW_OVERVIEW_ERROR=could not source lib.sh from ${script_dir}"
  exit 2
}

if ! capture_split raw gh_err \
    "${GH}" api --hostname github.com --paginate --slurp \
    "repos/${owner}/${repo}/pulls/${pr}/reviews?per_page=100"; then
  echo "REVIEW_OVERVIEW_ERROR=gh api pulls/${pr}/reviews fetch failed"
  printf '%s\n' "${gh_err:-${raw}}" | sed 's/^/  /'
  exit 2
fi

# Same Copilot login forms poll-reviews.sh accepts, without the GHAS alternative: GHAS overviews
# have no Previously missed section.
printf '%s' "${raw}" | python3 -c '
import json, re, sys

mode, head = sys.argv[1], sys.argv[2]
LOGIN = re.compile(r"^copilot(-pull-request-reviewer)?(\[bot\])?$", re.I)
KEYWORD = re.compile(r"previously\s+missed", re.I)


def fail(detail):
    print("REVIEW_OVERVIEW_ERROR=" + detail)
    sys.exit(2)


try:
    pages = json.loads(sys.stdin.read())
except ValueError:
    fail("pulls/reviews response did not parse")
if not isinstance(pages, list) or not all(isinstance(p, list) for p in pages):
    fail("pulls/reviews response is not a list of review pages")
reviews = [r for page in pages for r in page]
if not all(isinstance(r, dict) for r in reviews):
    fail("pulls/reviews response holds a non-object review")
found = []
for r in reviews:
    if not LOGIN.match((r.get("user") or {}).get("login") or "") or r.get("commit_id") != head:
        continue
    body = r.get("body") or ""
    if KEYWORD.search(body):
        found.append({"id": "missed-" + str(r["id"]), "review_id": r["id"],
                      "user": r["user"]["login"], "commit_id": r["commit_id"], "body": body})
if mode == "findings":
    print(json.dumps(found, ensure_ascii=False, separators=(",", ":")))
else:
    ids = ",".join(str(f["review_id"]) for f in found)
    print(f"REVIEW_OVERVIEW head={head} previously_missed={len(found)} reviews={ids}")
' "${mode}" "${head}"
