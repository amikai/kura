#!/usr/bin/env bash
#
# reply-resolve.sh <owner> <repo> <pr> <state-file> <comment-id> --thread-map <file> --me <login>
#                  [--sha <sha>]... [--issue-url <url>] [--external-ref <ref>]
#
# One comment's reply and resolve, as a single call: post the reply, resolve the thread, and
# record `reply_posted`/`resolved`. A reply without a resolve is not a complete step: an
# unresolved-but-replied thread inflates the PR's unresolved counter, makes the next reviewer
# re-read settled discussions, and is exactly the state SKILL.md's resume check 5 plus
# sweep-threads.sh's did-I-forget recovery are built to clean up. `reply_posted` is written the
# moment the reply is confirmed on the thread
# (posted, or found already there by the ground-truth pre-send check) -- before the resolve is even
# attempted -- so that if the resolve mutation then fails, the row lands in exactly the recoverable
# replied-but-unresolved state those two mechanisms expect, rather than in an under-claimed
# `reply_posted=false` state that neither can see. `resolved` is the mirror of that rule: it is
# written only once the mutation's own `thread { isResolved }` comes back `true`, never on the
# strength of gh's exit code alone (see the resolve step below).
#
# The reply body is composed HERE, read out of the state file with `jq -r`, so the untrusted
# review-derived draft never travels on a command line or through a heredoc (a bare `EOF` line
# inside a body terminates a quoted heredoc early and the rest executes as shell -- confirmed). It
# is written to a mktemp file with `printf '%s'` and posted with `-F body=@file`.
# `reply_draft`'s TYPE is asserted before that read, because `jq -r` stringifies a non-string and
# would otherwise post the JSON text of an object as the reply body.
#
# Body composition, by what the row carries:
#   `--sha` given        -> `<reply_draft>\n\naddressed in <sha1>, <sha2>`, or just the citation
#                           when the draft is null/absent (legal for accept/refine)
#   `--issue-url` given  -> `<reply_draft>\n\nTracked in <url>`
#   `--external-ref` given -> `<reply_draft>\n\nAddressed outside this repo: <ref>` -- the
#                           `external-fix` case. Deliberately different wording from the followup
#                           citation above: this is not a tracking link to a followup issue, it is
#                           the orchestrator's own record of a remedy that already landed somewhere
#                           other than a commit (a PR description edit, an issue's metadata, a
#                           branch setting) -- "Tracked in" would misdescribe it as still pending.
#   neither              -> `<reply_draft>` as-is (the push-back case; never edited or softened)
#
# Idempotency, both layers the contract specifies:
#   * the ledger flag fast path -- `reply_posted` already true means skip the POST with no query;
#   * the ground-truth pre-send check -- for a row whose flag is not yet true, the thread's own
#     comments (from the thread map) are searched for one authored by `--me` whose body, after
#     normalizing both sides' line endings and trailing whitespace, is exactly equal to the body
#     about to be posted. That catches an interrupt between a successful POST and the ledger write,
#     which would otherwise duplicate the reply. Equality rather than a substring match is
#     deliberate: a substring match errs toward skipping the POST and then resolving anyway (the
#     reply is silently lost -- a short body, e.g. the citation-only `addressed in <sha>` posted
#     for a null reply_draft, can be a substring of any longer earlier comment by the same
#     identity), while an equality match errs toward a duplicate POST on a CRLF/whitespace
#     difference (noisy, but visible). The resolve mutation is itself idempotent, so it is always
#     safe to re-run.
#
# State-file shape is asserted before the first read AND on each produced temp before it is
# installed, all through lib.sh's `state_shape_ok`, so the checks cannot drift apart. This script
# rewrites the ledger twice per comment, so a shape assertion guards each end.
#
# Honors GH_BIN env override (default gh) so tests can stub it.
#
# Output (one of, on stdout):
#   REPLY_RESOLVED comment=<id> reply=<posted|already-on-thread|already-flagged> resolve=<done|already-flagged>
#   REPLY_RESOLVE_ERROR=<...>
#
# Exit: 0 on success, 2 on any validation, API or write failure.

set -uo pipefail

GH="${GH_BIN:-gh}"

usage="usage: reply-resolve.sh <owner> <repo> <pr> <state-file> <comment-id> --thread-map <file> --me <login> [--sha <sha>]... [--issue-url <url>] [--external-ref <ref>]"
owner="${1:?$usage}"
repo="${2:?$usage}"
pr="${3:?$usage}"
state_file="${4:?$usage}"
comment_id="${5:?$usage}"
shift 5

thread_map_file=""
me=""
issue_url=""
external_ref=""
shas=()
while [ "$#" -gt 0 ]; do
  case "$1" in
    --thread-map)   thread_map_file="${2:?--thread-map needs a path}"; shift 2 ;;
    --me)           me="${2:?--me needs a login}"; shift 2 ;;
    --sha)          shas+=("${2:?--sha needs a value}"); shift 2 ;;
    --issue-url)    issue_url="${2:?--issue-url needs a value}"; shift 2 ;;
    --external-ref) external_ref="${2:?--external-ref needs a value}"; shift 2 ;;
    *) echo "REPLY_RESOLVE_ERROR=unknown argument '$1'"; exit 2 ;;
  esac
done

fail() {
  local line="REPLY_RESOLVE_ERROR=$1"
  echo "${line}"
  exit 2
}

script_dir=$(cd "$(dirname "${BASH_SOURCE[0]}")" >/dev/null 2>&1 && pwd) \
  || fail "could not resolve this script's own directory to locate lib.sh"
# shellcheck source=lib.sh
. "${script_dir}/lib.sh" || fail "could not source lib.sh from ${script_dir}"

[ -f "${state_file}" ] || fail "state file not found: ${state_file}"
[ -n "${thread_map_file}" ] || fail "--thread-map is required (build it once per close with thread-map.sh)"
[ -f "${thread_map_file}" ] || fail "thread map file not found: ${thread_map_file}"
[ -n "${me}" ] || fail "--me is required (gh api user --jq .login, fetched once per close)"

# The state file's shape, before the first read. The script rewrites the ledger twice per
# comment on every round, and its own rewrite filter
# (`.ledger = [ .ledger[] | … ]`, no trailing `?`) is loud on most corrupt shapes but not on all of
# them. On that filter: a string, number, boolean or `null` ledger exits 5 ("Cannot
# iterate over …") so the `if` takes its failure branch and nothing is installed; an OBJECT ledger
# exits 0 and is silently coerced to an array with its keys dropped; and an EMPTY root exits 0
# having written NOTHING, so the success branch runs and `mv` installs a 0-byte state file. That
# last one is the `jq empty`-class "no output yet success" mechanism every guard in this directory
# exists for (see references/incidents.md, rule 2).
#
# `required`, not `optional`: this script only ever runs mid-round against a state file the seed
# already gave a ledger, so a missing one means it was pointed at the wrong file. Fabricating `[]`
# there would be the rebuild-what-you-cannot-read behaviour SKILL.md's promise boundary forbids.
state_shape_ok "${state_file}" required \
  || fail "state file is not a single JSON object with a ledger array: ${state_file} -- an empty file, a JSON null root, a non-object root, a ledger that is not an array, a missing ledger, two or more concatenated JSON documents, or unparseable content. Refusing to read or rewrite a state file this script cannot read; pause and dump it (SKILL.md's promise boundary)"

# The row must exist -- the orchestrator seeds it at Step 2, and inventing one here would hide a
# real upstream bug.
row_count=$(jq --arg cid "${comment_id}" '[.ledger[]? | select((.comment_id|tostring) == $cid)] | length' "${state_file}") \
  || fail "failed to read the ledger from ${state_file}"
[ "${row_count}" = "1" ] || fail "expected exactly 1 ledger row for comment ${comment_id}, found ${row_count}"

source_val=$(jq -r --arg cid "${comment_id}" '.ledger[] | select((.comment_id|tostring) == $cid) | (.source // "")' "${state_file}")
case "${source_val}" in
  ci)
    fail "comment ${comment_id} has source 'ci', which has no GitHub thread"
    ;;
esac

# Read the canonical reply flag.
reply_done=$(jq -r --arg cid "${comment_id}" '.ledger[] | select((.comment_id|tostring) == $cid) | ((.reply_posted // false) | tostring)' "${state_file}")
resolve_done=$(jq -r --arg cid "${comment_id}" '.ledger[] | select((.comment_id|tostring) == $cid) | ((.resolved // false) | tostring)' "${state_file}")

raw_thread_id=$(jq -c --arg cid "${comment_id}" '.[$cid].id // null' "${thread_map_file}") \
  || fail "failed to read thread node id for comment ${comment_id} from the thread map"
[ "${raw_thread_id}" != null ] \
  || fail "comment ${comment_id} has no thread node id in the thread map (thread-map.sh must cover every comment this close replies to)"
decode_json_string "${raw_thread_id}" thread_id \
  || fail "comment ${comment_id} has an invalid or unrepresentable thread node id in the thread map"
[ -n "${thread_id}" ] || fail "comment ${comment_id} has no thread node id in the thread map (thread-map.sh must cover every comment this close replies to)"

# --- Compose the exact body, from the state file, before deciding whether to send it -------------
# The TYPE of `reply_draft` is checked before the value is read out. `jq -r` stringifies a
# non-string, so an object or array reaches the shell as JSON text, passes the
# `[ -n "${draft}" ]` tests below (which mean "a non-empty string"), and is posted as the reply
# body: JSON on a public thread where prose belongs.
#
# seed-round.sh refuses such a row at Validation 1. This script checks the type again because the
# ledger has other writers (backfill-resolved.sh, a resumed orchestrator's own hand edit), and this
# script is where reply_draft leaves the repository. The type name comes from a closed vocabulary,
# so it is safe to print.
# Exactly one row matched the count check above, so this reads exactly one value.
draft_type=$(jq -r --arg cid "${comment_id}" '.ledger[] | select((.comment_id|tostring) == $cid) | (.reply_draft | type)' "${state_file}") \
  || fail "failed to read reply_draft's type for comment ${comment_id} from ${state_file}"
case "${draft_type}" in
  null|string) ;;
  *) fail "comment ${comment_id} has a reply_draft of type ${draft_type}, expected a string or null -- jq -r would stringify it into the reply body and post that to the thread" ;;
esac

draft=$(jq -r --arg cid "${comment_id}" '.ledger[] | select((.comment_id|tostring) == $cid) | (.reply_draft // empty)' "${state_file}")

# The three citation modes are mutually exclusive by construction -- a row is addressed by commits,
# OR tracked in an issue, OR remedied outside the repo, never two at once. Nothing enforced that
# before, so passing two flags silently took the first branch and posted the wrong citation: a
# followup row handed a stray --sha would claim "addressed in <sha>" and never mention its issue.
# Adding a third flag widened that surface, so it is closed here rather than left as precedence
# trivia only this file knows.
mode_count=0
[ "${#shas[@]}" -gt 0 ] && mode_count=$((mode_count + 1))
[ -n "${issue_url}" ] && mode_count=$((mode_count + 1))
[ -n "${external_ref}" ] && mode_count=$((mode_count + 1))
if [ "${mode_count}" -gt 1 ]; then
  fail "comment ${comment_id} was given more than one citation mode (--sha / --issue-url / --external-ref); these are mutually exclusive and silently picking one would post the wrong citation"
fi

if [ "${#shas[@]}" -gt 0 ]; then
  citation="addressed in $(printf '%s, ' "${shas[@]}" | sed 's/, $//')"
  if [ -z "${draft}" ]; then
    reply_body="${citation}"
  else
    reply_body="${draft}"$'\n\n'"${citation}"
  fi
elif [ -n "${issue_url}" ]; then
  [ -n "${draft}" ] || fail "comment ${comment_id} is a followup with no reply_draft -- seed-round.sh rejects that shape, so the row was written by something else"
  reply_body="${draft}"$'\n\n'"Tracked in ${issue_url}"
elif [ -n "${external_ref}" ]; then
  [ -n "${draft}" ] || fail "comment ${comment_id} is an external-fix with no reply_draft -- seed-round.sh rejects that shape, so the row was written by something else"
  reply_body="${draft}"$'\n\n'"Addressed outside this repo: ${external_ref}"
else
  [ -n "${draft}" ] || fail "comment ${comment_id} has no reply_draft and no --sha/--issue-url, so there is nothing to post"
  reply_body="${draft}"
fi

# --- Reply -------------------------------------------------------------------------------------
reply_state=""
if [ "${reply_done}" = "true" ]; then
  reply_state="already-flagged"
else
  # Ground-truth pre-send check: has this identity already posted this exact text (after
  # normalizing CRLF and trailing whitespace on both sides) on the thread? Equality, not a
  # substring match -- a substring match errs toward skipping the POST and then resolving anyway
  # (the reply is silently lost), while an equality match errs toward a duplicate POST on a
  # round-trip whitespace difference (noisy, but visible) -- and the safe direction is the one
  # where the failure is visible.
  already=$(jq -r --arg cid "${comment_id}" --arg me "${me}" --arg needle "${reply_body}" \
    'def norm: gsub("\r\n"; "\n") | sub("[[:space:]]+$"; "");
     (.[$cid].comments // []) | any(.author.login == $me and (((.body // "") | norm) == ($needle | norm))) | tostring' \
    "${thread_map_file}") || fail "failed to run the ground-truth pre-send check against the thread map"

  if [ "${already}" = "true" ]; then
    reply_state="already-on-thread"
  else
    # Published text is English (references/writing-style.md). The check reads the composed body,
    # so a hand-written reply_draft or external_ref that no seed or update check saw stops here.
    printf '%s' "${reply_body}" | jq -Rse "${JQ_ENGLISH} english(.)" >/dev/null 2>&1 \
      || fail "comment ${comment_id} has a reply with CJK characters (references/writing-style.md) -- refusing to post it"
    # Subshell scopes the trap to this send, so the temp file is removed whether the write, the API
    # call, or an interrupt ends it. Positional mktemp template: BSD mktemp treats -t as a static
    # prefix and would bake a literal XXXXXX into the name.
    if ! (
      reply_file=$(mktemp "${TMPDIR:-/tmp}/copilot-reply.XXXXXX") || exit 1
      trap 'rm -f "${reply_file}"' EXIT
      printf '%s' "${reply_body}" > "${reply_file}" || exit 1
      "${GH}" api --hostname github.com "repos/${owner}/${repo}/pulls/${pr}/comments/${comment_id}/replies" -F body=@"${reply_file}" >/dev/null
    ); then
      fail "posting the reply to comment ${comment_id} failed"
    fi
    reply_state="posted"
  fi
fi

# --- Persist the reply flag as soon as the reply is confirmed on the thread ----------------------
# Written before the resolve is attempted: if the resolve mutation below fails, this is the flag
# that lets sweep-threads.sh's did-I-forget recovery (and SKILL.md's resume check 5) find a row
# that was replied-but-not-resolved and finish the resolve. Recording it here is also the more
# honest write -- the reply is already on the thread by this point either way (freshly posted, or
# found by the ground-truth pre-send check), so leaving the flag false would under-claim reality.
if [ "${reply_state}" = "posted" ] || [ "${reply_state}" = "already-on-thread" ]; then
  tmp_reply_state=$(mktemp "$(dirname "${state_file}")/.reply-resolve.XXXXXX")
  trap 'rm -f "${tmp_reply_state}"' EXIT
  if jq --arg cid "${comment_id}" --arg now "$(date -u +%Y-%m-%dT%H:%M:%SZ)" '
      .ledger = [ .ledger[] | if ((.comment_id|tostring) == $cid)
                              then .reply_posted = true else . end ]
      | .updated_at = $now' "${state_file}" > "${tmp_reply_state}"; then
    # The PRODUCED temp, before it is installed. Not redundant with the `if` above:
    # that only sees a non-zero jq exit, and the shape this catches is a jq run that exited 0
    # having written nothing. Same predicate, same modes as the input check, so the pair cannot
    # drift.
    state_shape_ok "${tmp_reply_state}" required \
      || fail "the reply_posted write produced an invalid or empty state file -- refusing to install it (original left untouched); the reply IS already on the thread, so this row is replied-but-unflagged and needs the sweep's recovery"
    mv "${tmp_reply_state}" "${state_file}" || fail "failed to persist reply_posted after the reply landed for comment ${comment_id}"
  else
    fail "failed to persist reply_posted after the reply landed for comment ${comment_id}"
  fi
fi

# --- Resolve, in the same call, before any state write ------------------------------------------
resolve_state=""
if [ "${resolve_done}" = "true" ]; then
  resolve_state="already-flagged"
else
  # The mutation asks for `thread { isResolved }`, and `resolved: true` is written only once that
  # answer says the thread is resolved -- never on the strength of gh's exit code alone, which is a
  # weaker check than the one SKILL.md's Step 6 promises. GitHub answers a mutation it refused
  # (a thread that vanished, a permission it will not grant) with HTTP 200 carrying `errors` and a
  # null payload, and gh documents no exit code for that shape -- `gh help exit-codes` (2.96.0)
  # lists 0/1/2/4 with no GraphQL-error case and says to check the individual command's docs,
  # which `gh api` does not spell out. Rather than depend on an external tool's error
  # classification for a durable claim, assert the field the mutation returns for exactly this
  # purpose: nothing but a literal `true` is read as resolved. The mutation is idempotent, so a
  # thread that was already resolved answers `true` too.
  if ! resolve_raw=$("${GH}" api --hostname github.com graphql \
      -f query='mutation($id: ID!) { resolveReviewThread(input: {threadId: $id}) { thread { isResolved } } }' \
      -f id="${thread_id}"); then
    # The reply flag was already persisted above the moment the reply landed, so this row is
    # exactly the replied-but-unresolved state the sweep's did-I-forget recovery and SKILL.md's
    # resume check 5 are built to find and finish.
    fail "resolveReviewThread failed for comment ${comment_id} (thread ${thread_id}); the reply is ${reply_state} and reply_posted=true is already persisted, so this thread is now replied-but-unresolved and needs the sweep's recovery"
  fi

  # Durable success requires one GraphQL response object, no `errors` member, and a literal
  # isResolved=true. The shared predicate slurps the payload so empty or concatenated JSON cannot
  # inherit success from a final valid document.
  json_stream_parseable "${resolve_raw}" \
    || fail "resolveReviewThread's response for comment ${comment_id} (thread ${thread_id}) could not be parsed, so the resolve is unconfirmed; the reply is ${reply_state} and reply_posted=true is already persisted, so this thread is now replied-but-unresolved and needs the sweep's recovery"
  is_resolved=$(resolve_response_observed_state "${resolve_raw}") \
    || fail "resolveReviewThread's response for comment ${comment_id} (thread ${thread_id}) could not be parsed, so the resolve is unconfirmed; the reply is ${reply_state} and reply_posted=true is already persisted, so this thread is now replied-but-unresolved and needs the sweep's recovery"
  resolve_response_ok "${resolve_raw}" \
    || fail "resolveReviewThread returned exit 0 for comment ${comment_id} (thread ${thread_id}) but did not report the thread as resolved in one errors-absent response object (isResolved=${is_resolved}), so reply_posted=true is persisted and resolved stays unwritten -- this thread is replied-but-unresolved and needs the sweep's recovery"
  resolve_state="done"
fi

# --- Final state write: reply flag (idempotent re-write if already persisted above) + resolved ---
tmp_state=$(mktemp "$(dirname "${state_file}")/.reply-resolve.XXXXXX")
trap 'rm -f "${tmp_state}"' EXIT
if jq --arg cid "${comment_id}" --arg now "$(date -u +%Y-%m-%dT%H:%M:%SZ)" '
    .ledger = [ .ledger[] | if ((.comment_id|tostring) == $cid)
                            then .reply_posted = true | .resolved = true else . end ]
    | .updated_at = $now' "${state_file}" > "${tmp_state}"; then
  # Second install site, same guard as the first.
  state_shape_ok "${tmp_state}" required \
    || fail "the reply_posted/resolved write produced an invalid or empty state file -- refusing to install it (original left untouched); the reply is ${reply_state} and the thread resolve is ${resolve_state}, so recovery is the sweep's did-I-forget pass"
  mv "${tmp_state}" "${state_file}" || fail "failed to move updated state file into place"
else
  fail "failed to write reply_posted/resolved for comment ${comment_id}"
fi

resolved_line="REPLY_RESOLVED comment=${comment_id} reply=${reply_state} resolve=${resolve_state}"
echo "${resolved_line}"
