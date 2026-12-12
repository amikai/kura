#!/usr/bin/env bash
#
# seed-round.sh <state-file> <round> <packet-file> <verdicts-file>
#
# Seed one ledger row per published inline review comment or synthetic CI finding and record every
# review in the round. The packet and verdict sets must agree exactly, each published comment must
# belong to the packet review GitHub reports, and reviewer identity is read from GitHub to derive
# `source: "copilot"` or `source: "ghas"`. CI rows remain threadless and declare `source: "ci"`.
#
# Output:
#   ROUND_SEEDED round=<n> rows_added=<n> rows_total=<n> reviews=<n> new_comment_count=<n>
#   SEED_ERROR=<...>

set -uo pipefail

GH="${GH_BIN:-gh}"

usage="usage: seed-round.sh <state-file> <round> <packet-file> <verdicts-file>"
state_file="${1:?$usage}"
round="${2:?$usage}"
packet_file="${3:?$usage}"
verdicts_file="${4:?$usage}"

fail() {
  echo "SEED_ERROR=$1"
  exit 2
}

script_dir=$(cd "$(dirname "${BASH_SOURCE[0]}")" >/dev/null 2>&1 && pwd) \
  || fail "could not resolve this script's own directory to locate its sibling scripts"
# shellcheck source=lib.sh
. "${script_dir}/lib.sh" || fail "could not source lib.sh from ${script_dir}"

[ -f "${state_file}" ]    || fail "state file not found: ${state_file}"
[ -f "${packet_file}" ]   || fail "packet file not found: ${packet_file}"
[ -f "${verdicts_file}" ] || fail "verdicts file not found: ${verdicts_file}"
case "${round}" in ''|*[!0-9]*) fail "round must be a positive integer (got '${round}')" ;; esac
round=$((10#${round}))
[ "${round}" -gt 0 ] || fail "round must be a positive integer (got '0')"

# The state file must be a single JSON object before anything reads it. Without this,
# `.ledger = ((.ledger // []) + $new_rows)` below CONSTRUCTS a fresh state object out of an
# unreadable root and reports ROUND_SEEDED, discarding `baseline`, `round`, `phase`, `session_head`,
# `head_sha`, `push_base`/`push_stack` and every prior round's rows. SKILL.md's promise boundary
# says a state file that fails to parse makes the loop PAUSE with a state dump, not get rebuilt, and
# this script runs at Step 2 of EVERY round, so the exposure is per-round.
#
# Without this guard, these shapes would reach that write even though Validation 4's
# `owner`/`repo`/`pr` read further down happens to refuse a bare `null`/empty root:
#   * CONCATENATED DOCUMENTS -- the seed runs, both documents are written, and the script then
#     dies at the `rows_added` arithmetic with a raw bash "unbound variable" error and exit 1, with
#     no `SEED_ERROR=` token at all. Callers route on that token, so this is a modified state file
#     reported through a channel nothing reads.
#   * A NON-ARRAY `ledger` -- raw jq stderr leaks to the terminal ("string and array cannot be
#     added") before the SEED_ERROR line.
# Relying on Validation 4's read would leave these shapes open, and would tie this guard to a field
# that exists for an unrelated reason.
#
# `ledger` and `processed_reviews` are both `optional`, not `required` as in backfill-resolved.sh
# and record-commits.sh: this script legitimately CREATES the ledger when it seeds a first round,
# and CREATES the first `processed_reviews` entry the same way, so refusing either absent field
# would refuse the path the script exists for. Verified against a state file carrying
# `owner`/`repo`/`pr` and neither field at all: seeding succeeds and writes both. `optional` relaxes
# only PRESENCE -- a field that is present but not an array is still refused here, which is what
# keeps the raw jq stderr above from reaching the terminal.
state_shape_ok "${state_file}" optional false optional \
  || fail "state file is not a single JSON object with absent or array-valued ledger and processed_reviews fields: ${state_file}"

jq -s -e 'if length != 1 then false else (.[0] | type == "array" and length > 0) end' \
  "${packet_file}" >/dev/null 2>&1 \
  || fail "packet file must contain exactly one non-empty JSON array of reviews"
jq -s -e 'if length != 1 then false else (.[0] | type == "array") end' \
  "${verdicts_file}" >/dev/null 2>&1 \
  || fail "verdicts file must contain exactly one JSON array"

read -r zr_owner zr_repo zr_pr <<<"$(jq -r '[.owner // "", .repo // "", .pr // ""] | @tsv' "${state_file}")"
if [ -z "${zr_owner}" ] || [ -z "${zr_repo}" ] || [ -z "${zr_pr}" ]; then
  fail "state file is missing owner/repo/pr -- needed to validate issue URLs and check comment ownership against the API"
fi
if ! github_owner_ok "${zr_owner}" || ! github_repo_ok "${zr_repo}"; then
  fail "state owner/repo must be canonical GitHub path segments"
fi
# Every packet-authority API read below is explicitly bound to github.com.

# --- Validation 1: required fields per verdict, non-empty STRINGS -------------------------------
# The jq program below is a DOUBLE-quoted prefix (expanding the lib.sh predicates it names)
# concatenated with a single-quoted string that carries the rest of the program, including every
# inline `#` comment below -- inside that single-quoted part, an apostrophe would still close the
# string, so possessives there are reworded instead.
if ! problems=$(jq -r --arg owner "${zr_owner}" --arg repo "${zr_repo}" "${JQ_NONEMPTY}${JQ_ABSENT_NULL_OR_STRING}${JQ_ENGLISH}"'
    def draft_ok(f): (f | type) == "object"
      and ((f.title? | type) == "string") and ((f.title | length) > 0)
      and ((f.body? | type) == "string") and ((f.body | length) > 0);
    def url_ok(f):
      ("https://github.com/" + $owner + "/" + $repo + "/issues/") as $prefix
      | (f | type) == "string" and (f | startswith($prefix))
      and (f | ltrimstr($prefix) | test("^[1-9][0-9]*\\z"));
    def evidence_ok(f): (f | type) == "array" and ((f | length) > 0)
      and (f | all(type == "string" and (length > 0)));
    def reply_required: true;
    [ .[] | . as $v | (.comment_id // "<no comment_id>" | tostring) as $id |
      # reply_draft TYPE, checked on every arm before the per-verdict switch. The
      # switch below demands a non-empty string on three arms and says nothing about the field on
      # the others, so an accept/refine/ci-fix/defer row could legally carry `reply_draft: {...}`.
      # reply-resolve.sh reads that field with `jq -r`, which STRINGIFIES a non-string, so the
      # object arrives as JSON text (measured: a populated one comes through as jq pretty-printed
      # form, several lines; an empty one as the two characters `{}`), passes a `[ -n ]` test
      # written to mean "a non-empty string", and is POSTED to the public PR thread -- the
      # stringified-object shape at the one call site with an outward side effect. The waiver a
      # threadless row gets below is about the REQUIREMENT to carry a draft, never about its type,
      # so this clause is unconditional.
      ( if absent_null_or_string(.reply_draft) | not
        then "\($id): reply_draft must be absent, null, or a string -- it is posted verbatim to a public PR thread"
        else empty end ),
      # Published text is English per references/writing-style.md, with no CJK character anywhere.
      ( if (english(.reply_draft) and english(.issue_draft.title?) and english(.issue_draft.body?)) | not
        then "\($id): reply_draft and issue_draft must have no CJK characters (references/writing-style.md)"
        else empty end ),
      if (.verdict // "") == "" then "\($id): missing verdict"
      elif .verdict == "followup" then
        ( if reply_required and (nonempty(.reply_draft) | not) then "\($id): followup needs a non-empty string reply_draft" else empty end,
          ( if (.issue_draft != null) and (draft_ok(.issue_draft) | not)
            then "\($id): followup issue_draft must be an object with non-empty string title and body"
            else empty end ),
          ( if (.issue_reuse_url != null) and (url_ok(.issue_reuse_url) | not)
            then "\($id): followup issue_reuse_url must be an exact canonical same-repository issue URL"
            else empty end ),
          ( [ (if draft_ok(.issue_draft) then 1 else empty end),
              (if url_ok(.issue_reuse_url) then 1 else empty end) ] | length ) as $n
          | if $n == 0 then "\($id): followup needs exactly one of issue_draft / issue_reuse_url, has neither"
            elif $n == 2 then "\($id): followup needs exactly one of issue_draft / issue_reuse_url, has both"
            else empty end )
      elif .verdict == "push-back" then
        ( if reply_required and (nonempty(.reply_draft) | not) then "\($id): push-back needs a non-empty string reply_draft" else empty end )
      elif (.verdict == "accept" or .verdict == "refine" or .verdict == "ci-fix") then
        ( if nonempty(.fix_hint) | not then "\($id): \(.verdict) needs a non-empty string fix_hint" else empty end )
      elif .verdict == "external-fix" then
        ( if reply_required and (nonempty(.reply_draft) | not) then "\($id): external-fix needs a non-empty string reply_draft" else empty end,
          if nonempty(.external_action) | not then "\($id): external-fix needs a non-empty string external_action" else empty end,
          if evidence_ok(.evidence) | not then "\($id): external-fix needs a non-empty array of non-empty-string evidence substantiating why no repo file can carry the fix" else empty end,
          if (.fix_hint != null) then "\($id): external-fix must not carry a fix_hint" else empty end,
          if (.issue_draft != null) then "\($id): external-fix must not carry an issue_draft" else empty end,
          if (.issue_reuse_url != null) then "\($id): external-fix must not carry an issue_reuse_url" else empty end )
      elif .verdict == "defer" then empty
      else "\($id): unknown verdict \(.verdict)"
      end ] | join("; ")' "${verdicts_file}"); then
  fail "jq validation of verdict fields failed"
fi
[ -z "${problems}" ] || fail "verdict field validation failed -- ${problems}"

if ! bad_comment_ids=$(jq -r '
    def real_id: ((type=="number") and (.==floor) and (.>0))
      or ((type=="string") and test("^[1-9][0-9]*\\z"));
    def ci_id: (type=="string") and test("^ci-check-[1-9][0-9]*\\z");
    [.[] | select(((.comment_id|real_id) or (.comment_id|ci_id))|not)
      | (.comment_id|tostring)] | join(", ")' "${verdicts_file}"); then
  fail "jq validation of canonical comment ids failed"
fi
[ -z "${bad_comment_ids}" ] \
  || fail "canonical comment_id contract requires a positive decimal or ci-check-<positive-check-run-id> -- got: ${bad_comment_ids}"

# --- Validation 2: the comment_id set must equal the packet's -----------------------------------
if ! setdiff=$(jq -r -n --slurpfile p "${packet_file}" --slurpfile v "${verdicts_file}" '
    ([ $p[0][] | .comments[]? | (.id | tostring) ] | sort) as $packet
    | ([ $v[0][] | (.comment_id | tostring) ] | sort) as $verdicts
    | ( $verdicts | group_by(.) | map(select(length > 1) | .[0]) ) as $dupes
    | [ (if ($packet - $verdicts | length) > 0 then "missing from verdicts: \(($packet - $verdicts) | join(","))" else empty end),
        (if ($verdicts - $packet | length) > 0 then "not in packet: \(($verdicts - $packet) | join(","))" else empty end),
        (if ($dupes | length) > 0 then "duplicated in verdicts: \($dupes | join(","))" else empty end) ]
      | join("; ")'); then
  fail "jq comparison of the comment_id sets failed"
fi
[ -z "${setdiff}" ] || fail "comment_id set mismatch between packet and verdicts -- ${setdiff}"

# --- Validation 2b: each verdict's review_id must name the review that actually carries it -------
# Validation 2 above proves the two id SETS agree; it says nothing about which review each comment
# came from, and `review_id` is copied into the ledger row verbatim from the verdict. Two things
# go wrong on a wrong value, silently: the row records a review it does not belong to (the id the
# round close's replies, `processed_reviews` accounting and `backfill-resolved.sh`'s non-null check
# all read), and `source` is derived by looking that same id up in the packet's login map further
# down -- so a comment from a GHAS review, relabelled with a Copilot review's id, is seeded as
# `source: "copilot"` and the unrecognized-login check it should have faced never runs. The packet
# is the authority here: it carries each comment under exactly one review element.
#
# Three shapes are reported, one per verdict: a comment the packet carries under more than one
# review (ambiguous, and Validation 2's set subtraction cannot see it -- `-` removes every
# embedded review id is not the review it sits under. That last one is invisible to Validation 4,
# absent from the packet is skipped -- Validation 2 already named it.
# A duplicate review id in the packet is refused before any of that, because it makes "the review
# this comment came from" ambiguous in a way the ownership map cannot express. `unique` would
# collapse the two elements to one owner, so a comment under either would pass 2b -- while the
# `$users` map built by `from_entries` further down keeps the LAST element's login, so a GHAS
# element and a Copilot element both carrying `id: 555` would seed the GHAS comment as
# `source: "copilot"`, past the very check 2b exists to be. There is no correct reading to recover
# here: two review elements
# with one id is a packet defect, and the login that would be believed is decided by array order.
if ! dup_reviews=$(jq -r '[ .[] | (.id | tostring) ] | group_by(.) | map(select(length > 1) | .[0]) | join(", ")' \
    "${packet_file}"); then
  fail "jq check for duplicate packet review ids failed"
fi
[ -z "${dup_reviews}" ] \
  || fail "the packet carries more than one review element with the same id (${dup_reviews}) -- comment ownership and the source-deriving login map would disagree about which element is meant, and the login believed would be whichever came last in the array"

# Review ids are POSITIVE INTEGERS on both sides, checked before the ownership comparison below
# rather than inside it. That comparison stringifies each side, so a packet element with `id: null`
# and a verdict with no `review_id` would both become the string "null" and MATCH -- ownership
# would pass, and the row would be written with `review_id: null` while
# `processed_reviews.review_ids` gained a `null`. Neither is a shape the rest of the loop accepts:
# close-round-metrics.sh refuses a non-numeric review id outright and sweep-threads.sh degrades to
# SWEEP_INCOMPLETE, both one step
# removed from the packet that caused it. Stringified comparison stays -- ids arrive as numbers or
# as their decimal text depending on who built the packet -- but it compares two values that are
# already known to be ids.
if ! bad_ids=$(jq -r -n --slurpfile p "${packet_file}" --slurpfile v "${verdicts_file}" '
    # A positive integer, as a JSON number OR as its decimal text. Both reach this script: the
    # comparison below is deliberately stringified because different packet builders supply one form
    # or the other, so a type check accepting only numbers would reject `id: "555"` -- a legal
    # packet,
    # refused by the guard meant to catch `null`. No leading zeros: `"0555"` stays refused, since it
    # stringifies to a value the other side of that comparison never matches.
    def posint: ((type == "number") and (. == floor) and (. > 0))
      or ((type == "string") and test("^[1-9][0-9]*$"));
    ([ $p[0][] | select((.id | posint) | not)
       | "packet review element id \((.id // null) | tostring)" ]
     + [ $v[0][] | select(((.review_id // null) | posint) | not)
       | "verdict \((.comment_id // "<no comment_id>") | tostring) review_id \((.review_id // null) | tostring)" ])
    | join("; ")'); then
  fail "jq validation of review id types failed"
fi
[ -z "${bad_ids}" ] \
  || fail "every packet review id and verdict review_id must be a positive integer -- ${bad_ids}"

if ! ownership=$(jq -r -n --slurpfile p "${packet_file}" --slurpfile v "${verdicts_file}" '
    ([ $p[0][] | (.id | tostring) as $rid | (.comments[]? | {key: (.id | tostring), value: $rid}) ]
     | group_by(.key) | map({key: .[0].key, value: (map(.value) | unique)}) | from_entries) as $owner
    | [ $v[0][]
        | (.comment_id | tostring) as $id
        | ((.review_id // null) | tostring) as $vrid
        | ($owner[$id] // []) as $rids
        | if ($rids | length) == 0 then empty
          elif ($rids | length) > 1
            then "\($id): the packet carries it under more than one review (\($rids | join(",")))"
          else $rids[0] as $rid
            | if $vrid != $rid
                then "\($id): verdict says review_id \($vrid), packet carries it under review \($rid)"
              else empty end
          end ] | join("; ")'); then
  fail "jq validation of verdict review_id ownership failed"
fi
[ -z "${ownership}" ] || fail "verdict review_id does not match the review the packet carries the comment under -- ${ownership}"

# --- Validation 2c: comment ownership against GITHUB, not against the packet's own nesting -------
# 2b proves the verdicts agree with the packet about which review each comment sits under. That is a
# consistency check on one document, and a packet that MOVES a real comment is internally consistent
# by construction: take a GHAS review's comment, nest it under the Copilot review element, point the
# verdict at that review, and 2b passes while the comment is seeded as `source: "copilot"`. The
# review author being read from the API does not help -- the author read is per REVIEW, and the lie
# is about which review the COMMENT belongs to.
#
# Read per review, through the REVIEW-SCOPED endpoint. The flat `/pulls/<pr>/comments` index would
# answer the same question in one call and must not be used: it is eventually consistent and returns
# ZERO comments for a review whose own endpoint already lists them all (review-comments.sh's header
# says so, and this loop builds its packet from that endpoint moments before seeding). Reading the
# flat index here would fail a legitimate round intermittently, naming real comments as nonexistent.
#
# Synthetic CI ids are exempt when their verdict declares `source: "ci"`.
api_pairs=""
while IFS= read -r oc_rid; do
  [ -n "${oc_rid}" ] || continue
  if ! oc_ids=$("${GH}" api --hostname github.com --paginate "repos/${zr_owner}/${zr_repo}/pulls/${zr_pr}/reviews/${oc_rid}/comments?per_page=100" \
        --jq '.[].id'); then
    fail "could not read review ${oc_rid}'s comments from GitHub (gh api repos/${zr_owner}/${zr_repo}/pulls/${zr_pr}/reviews/${oc_rid}/comments) -- comment ownership cannot be checked against the packet"
  fi
  while IFS= read -r oc_cid; do
    [ -n "${oc_cid}" ] || continue
    api_pairs="${api_pairs}${oc_cid}"$'\t'"${oc_rid}"$'\n'
  done <<<"${oc_ids}"
done <<<"$(jq -r '.[] | .id' "${packet_file}")"

api_owner_json=$(printf '%s' "${api_pairs}" | jq -R -s '
    split("\n") | map(select(length > 0) | split("\t") | {key: .[0], value: .[1]}) | from_entries') \
  || fail "failed to build the comment-to-review map read from GitHub"

if ! foreign=$(jq -r -n --argjson api "${api_owner_json}" --slurpfile p "${packet_file}" --slurpfile v "${verdicts_file}" '
    # Exempt an id only when its own verdict DECLARES `source: "ci"`. The prefix alone is not the
    # exemption: Validation 3 constrains the shape of ids that declare that source, and says nothing
    # about an id merely SPELLED `ci-check-<n>`. So a `ci-check-42` carrying `verdict: "refine"` and
    # no `source` skipped this check on its prefix, skipped Validation 3 for want of the
    # declaration, and -- in a packet that also carries ordinary comments, so the ci-only carve-out
    # does not apply either -- seeded as an ordinary reviewer row with no GitHub thread behind it.
    # Declared here, checked there.
    ([ $v[0][] | select((.source // "") == "ci") | (.comment_id | tostring) ]) as $declared_ci
    | [ $p[0][]
      | (.id | tostring) as $rid
      | .comments[]?
      | (.id | tostring) as $cid
      | select(($declared_ci | index($cid)) == null)
      | ($api[$cid] // null) as $real
      | if $real == null then "\($cid): belongs to no review this packet carries"
        elif $real != $rid then "\($cid): the packet carries it under review \($rid), GitHub says review \($real)"
        else empty end ] | join("; ")'); then
  fail "jq validation of comment ownership against the API failed"
fi
[ -z "${foreign}" ] \
  || fail "the packet carries comment(s) under a review they do not belong to -- ${foreign}"

# The other direction. The comparison above walks the PACKET, so a comment GitHub HAS and the packet
# simply left out is never looked at: an emptied `comments` array can still agree with its verdicts
# and advance the baseline
# past findings nothing in this round ever read. So each review the packet carries must account for
# every comment the review actually has.
#
# The ci-check carrier is exempt, and only it: a CI sub-round hangs a synthetic element off a real
# review and legitimately carries none of that review comments. Its licence is the completed
# verification the carve-out below already requires, not this omission.
#
# A comment that an earlier round's ledger row holds is not missing: that round read it. Step 6's
# previously_missed route re-seeds an already-seeded review into the next round with no comments,
# and a Copilot review with both inline comments and a Previously missed section is the normal case.
if ! omitted=$(jq -r -n --argjson api "${api_owner_json}" --slurpfile p "${packet_file}" \
      --slurpfile s "${state_file}" --argjson r "${round}" '
    ([ $s[0].ledger[]? | select(.round < $r) | (.comment_id | tostring) ]) as $seeded
    | [ $p[0][]
      | (.id | tostring) as $rid
      | ([ .comments[]? | (.id | tostring) ]) as $packet_ids
      | select(($packet_ids | length) == 0
               or ($packet_ids | any((startswith("ci-check-")) | not)))
      | ([ $api | to_entries[] | select(.value == $rid) | .key ]) as $real_ids
      | ($real_ids - $packet_ids - $seeded) as $missing
      | select(($missing | length) > 0)
      | "review \($rid) is missing comment(s) GitHub carries under it: \($missing | join(","))" ]
    | join("; ")'); then
  fail "jq validation of omitted comments against the API failed"
fi
[ -z "${omitted}" ] \
  || fail "the packet drops comment(s) the review actually has, so this round would never read them -- ${omitted}"

# --- Validation 3: source "ci" is legal only on a synthetic CI-fix element ----------------------
# comment_id must be of the form ci-check-<check_run_id> AND verdict must be ci-fix -- anything
# else claiming source "ci" would bypass the unrecognized-login check below and be excluded from
# new_comment_count, silently mislabelling a real reviewer comment as CI-derived.
if ! bad_ci=$(jq -r '
    [ .[] | select((.source // "") == "ci")
      | (.comment_id | tostring) as $id
      | select((($id | test("^ci-check-[0-9]+$")) and (.verdict == "ci-fix")) | not)
      | "\($id) (verdict \(.verdict // "null"))" ] | join("; ")' "${verdicts_file}"); then
  fail "jq validation of ci-sourced rows failed"
fi
[ -z "${bad_ci}" ] || fail "source \"ci\" is only legal on a synthetic CI-fix element (comment_id ci-check-<check_run_id> with verdict ci-fix) -- got: ${bad_ci}"

# --- Validation 3b: the reverse -- verdict "ci-fix" is legal only when it declared source "ci" ----
# Validation 3 is one-directional: it constrains what may claim `source: "ci"` and says nothing about
# a `ci-fix` verdict that claims some OTHER source, or none. The gap is not cosmetic, because
# `source` is derived below rather than taken from the packet: a declared `"ci"` is special-cased,
# so a `ci-fix` verdict on an ordinary comment id has its source derived
# from that review's author login and lands as `copilot`/`ghas`. Every consumer of the resulting row
# then reads a cell the matrix says cannot exist (closeout-matrix.md 1.2) -- most concretely
# `new_comment_count`, which excludes `source == "ci"` rows precisely because a synthetic CI element
# is not a reviewer comment, so this row inflates the denominator the termination gate divides by,
# and the reply/resolve skip for `source: "ci"` rows does not fire, so the row is
# handed to `reply-resolve.sh`, whose own guard tests that same derived field and therefore does not
# refuse it either -- while Validation 1's `ci-fix` arm requires only a `fix_hint`, never a
# `reply_draft`.
#
# The check is on the DECLARED source, which is what makes it decidable here, before the derivation:
# a declared `"ci"` is the one value the derivation passes through unchanged, so requiring it also
# guarantees the effective source. The id shape is deliberately NOT re-checked -- a row that declares
# `"ci"` has already been through Validation 3 for exactly that, and repeating it would report the
# same row twice under two names. SKILL.md's `CI_SIMPLE_FAIL` step sets both fields together in one
# sentence, so no round this loop produces, fresh or resumed, is refused by this.
if ! bad_ci_fix=$(jq -r '
    [ .[] | select((.verdict // "") == "ci-fix")
      | select((.source // "") != "ci")
      | "\(.comment_id | tostring) (source \(if (.source // "") == "" then "absent" else "\"\(.source)\"" end))" ]
    | join("; ")' "${verdicts_file}"); then
  fail "jq validation of ci-fix rows failed"
fi
[ -z "${bad_ci_fix}" ] || fail "verdict \"ci-fix\" is only legal on a synthetic CI-fix element declaring source \"ci\" -- got: ${bad_ci_fix}"

# --- Validation 3c: no followup in a repo that adopts IMP ----------------------------------------
# A repo whose PR base branch carries `.imp.toml` settles every finding inside the PR, so a
# followup row stops here, before reply-round.sh can open an issue for it. Only a 404 for that file
# means "not IMP"; any other read failure stops too.
if ! has_followup=$(jq -r 'any(.[]; (.verdict // "") == "followup")' "${verdicts_file}"); then
  fail "jq read of followup verdicts failed"
fi
if [ "${has_followup}" = "true" ]; then
  zr_base=$("${GH}" api --hostname github.com "repos/${zr_owner}/${zr_repo}/pulls/${zr_pr}" --jq '.base.ref' 2>/dev/null) \
    && [ -n "${zr_base}" ] || fail "could not read PR ${zr_pr}'s base branch from GitHub"
  zr_ref=$(jq -rn --arg r "${zr_base}" '$r | @uri') || fail "could not encode the base branch name"
  zr_imp="" zr_imp_err=""
  if capture_split zr_imp zr_imp_err \
      "${GH}" api --hostname github.com "repos/${zr_owner}/${zr_repo}/contents/.imp.toml?ref=${zr_ref}" --jq '.path'; then
    fail "followup is not allowed: ${zr_owner}/${zr_repo} adopts IMP (.imp.toml on ${zr_base}); route each followup row to a fix, push-back or defer"
  fi
  case "${zr_imp_err}"$'\n'"${zr_imp}" in
    *"HTTP 404"*) ;;
    *) fail "could not read .imp.toml on ${zr_base} from GitHub" ;;
  esac
fi

# --- Read authoritative reviewer identities ----------------------------------------------------
review_logins=""
while IFS= read -r zr_review_id; do
  [ -n "${zr_review_id}" ] || continue
  zr_login=$("${GH}" api --hostname github.com     "repos/${zr_owner}/${zr_repo}/pulls/${zr_pr}/reviews/${zr_review_id}" --jq '.user.login' 2>/dev/null)     || fail "could not read review ${zr_review_id}'s author from GitHub"
  [ -n "${zr_login}" ] && [ "${zr_login}" != "null" ]     || fail "review ${zr_review_id}'s author read back as '${zr_login}'"
  review_logins="${review_logins}${zr_review_id}"$'\t'"${zr_login}"$'\n'
  zr_claimed=$(jq -r --arg rid "${zr_review_id}"     '[.[] | select((.id|tostring) == $rid) | (.user // "")] | .[0] // ""' "${packet_file}")     || fail "failed to read the packet's claimed login for review ${zr_review_id}"
  if [ "$(printf '%s' "${zr_claimed}" | tr '[:upper:]' '[:lower:]')" !=        "$(printf '%s' "${zr_login}" | tr '[:upper:]' '[:lower:]')" ]; then
    fail "the packet says review ${zr_review_id} was written by '${zr_claimed}' but GitHub says '${zr_login}'"
  fi
done <<<"$(jq -r '.[] | .id' "${packet_file}")"

# --- Derive source per comment, failing loud on an unrecognized reviewer login ------------------
logins_json=$(printf '%s' "${review_logins}" | jq -R -s '
    split("\n") | map(select(length > 0) | split("\t") | {key: .[0], value: .[1]}) | from_entries') \
  || fail "failed to build the review-author map read from GitHub"

if ! unknown=$(jq -r -n --argjson users "${logins_json}" --slurpfile p "${packet_file}" --slurpfile v "${verdicts_file}" '
    $users as $users
    | [ $v[0][]
        | (.comment_id | tostring) as $id
        | (.source // "") as $explicit
        | select($explicit != "ci")
        | ($users[(.review_id | tostring)] // "" | ascii_downcase) as $login
        | select(($login | test("^copilot(-pull-request-reviewer)?(\\[bot\\])?$")
                  or test("^github-advanced-security(\\[bot\\])?$")) | not)
        | "\($id) (review \(.review_id), login \"\($login)\")" ] | join("; ")'); then
  fail "jq derivation of source failed"
fi
[ -z "${unknown}" ] || fail "cannot derive source for comment(s) -- unrecognized reviewer login, widen the pattern before trusting the loop: ${unknown}"

# --- Seed (idempotent) --------------------------------------------------------------------------
rows_before=$(jq --argjson r "${round}" '[.ledger[]? | select(.round == $r)] | length' "${state_file}") \
  || fail "failed to count this round's existing ledger rows"

tmp_state=$(mktemp "$(dirname "${state_file}")/.seed-round.XXXXXX")
trap 'rm -f "${tmp_state}"' EXIT

# The jq program below is one single-quoted shell string, so a `#` comment inside it cannot
# contain an apostrophe (it would close the string) -- possessives there are reworded instead.
if ! jq --argjson r "${round}" --arg now "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
      --argjson logins "${logins_json}" \
      --slurpfile p "${packet_file}" --slurpfile v "${verdicts_file}" '
    $logins as $users
    # Written as NUMBERS, whichever form the packet used. The validation above accepts a decimal
    # STRING because different packet builders supply one or the other, but what lands in the state
    # file has to be one shape: close-round-metrics.sh refuses a non-numeric review id outright, so
    # a seeded `"556"` would seed fine and then block the round from closing, one step removed from
    # the packet that caused it.
    | ([ $p[0][] | .id | if type == "string" then tonumber else . end ]) as $review_ids
    # Existing ids for THIS round -- anything already there is left exactly as it is.
    | ([ .ledger[]? | select(.round == $r) | (.comment_id | tostring) ]) as $existing
    | ([ $v[0][]
         | (.comment_id | tostring) as $id
         | select(($existing | index($id)) == null)
         | { comment_id: .comment_id,
             review_id: (.review_id | if type == "string" then tonumber else . end),
             round: $r,
             source: ( if (.source // "") == "ci" then "ci"
                       elif (($users[(.review_id | tostring)] // "" | ascii_downcase)
                             | test("^github-advanced-security(\\[bot\\])?$")) then "ghas"
                       else "copilot" end ),
             verdict: .verdict,
             rationale: (.rationale // null),
             evidence: (.evidence // null),
             reply_draft: (.reply_draft // null),
             fix_hint: (.fix_hint // null),
             issue_draft: (.issue_draft // null),
             issue_reuse_url: (.issue_reuse_url // null),
             external_action: (.external_action // null) } ]) as $new_rows
    | .ledger = ((.ledger // []) + $new_rows)
    # processed_reviews: union into an existing entry for the round, else append one.
    | (if ([.processed_reviews[]? | select(.round == $r)] | length) > 0
       then .processed_reviews = [ .processed_reviews[]
              | if .round == $r
                then .review_ids = ((.review_ids // []) + $review_ids | unique)
                else . end ]
       else .processed_reviews = ((.processed_reviews // [])
              + [{round: $r, review_ids: ($review_ids | unique),
                  new_comment_count: 0, contract_line_delta: null}])
       end)
    # Recompute new_comment_count from all rows in this round (never add to a stale number),
    # counting only reviewer comments: ci-sourced rows are not reviewer comments.
    | ([ .ledger[] | select(.round == $r) | select((.source // "") != "ci") ] | length) as $ncc
    | .processed_reviews = [ .processed_reviews[]
        | if .round == $r then .new_comment_count = $ncc else . end ]
    | .updated_at = $now' "${state_file}" > "${tmp_state}"; then
  fail "jq seeding of ledger rows / processed_reviews failed"
fi

# Validate the PRODUCED temp before installing it. `ledger` and `processed_reviews` are both
# `required` here, not `optional` as on the input: whatever the input had, this write's whole job is
# to leave an array behind for each, so a temp missing either is a failed write regardless of where
# it started. This check is not redundant with the `if !` above -- that only sees a non-zero jq
# exit, and what this guards against is a jq invocation that exits 0 having written nothing (see
# references/incidents.md, rule 2). An errored or empty producer must never reach the
# destination.
state_shape_ok "${tmp_state}" required false required \
  || fail "the seed produced an invalid or empty state file -- refusing to install it (original left untouched)"

mv "${tmp_state}" "${state_file}" || fail "failed to move updated state file into place"

rows_total=$(jq --argjson r "${round}" '[.ledger[] | select(.round == $r)] | length' "${state_file}")
rows_added=$(( rows_total - rows_before ))
reviews_n=$(jq --argjson r "${round}" '[.processed_reviews[] | select(.round == $r) | .review_ids[]] | length' "${state_file}")
ncc=$(jq --argjson r "${round}" '.processed_reviews[] | select(.round == $r) | .new_comment_count' "${state_file}")

echo "ROUND_SEEDED round=${round} rows_added=${rows_added} rows_total=${rows_total} reviews=${reviews_n} new_comment_count=${ncc}"
