#!/usr/bin/env bash
#
# record-commits.sh <repo-path> <state-file>   (the round's `commits` array on stdin)
#
# Records a Step 4 fix pass into the state file: appends every new sha in the caller's
# `commits` array -- `[{sha, subject, comment_ids}]`, taken verbatim, nothing
# transformed at the call site -- onto `ledger[].commits` for every row named in that element's
# `comment_ids`. The caller is the orchestrator (SKILL.md Step 4); it was a separate `review-fixer`
# role until that role was removed, and only the caller changed -- this contract did not.
# That role's brief already told it to do this by hand: "append, never
# replace", dedupe against what's already there, using the canonical `commits` array.
# An instruction is not an interlock: it can be missed even when unambiguous, and arrays then
# get prepended instead of appended and shas abbreviated. Prepending puts the REFUTED
# commit last, so Step 4's proceed derivation reads "the rework is still in flight"; abbreviating
# breaks later normalized comparisons. `record-challenger.sh` documents the same failure mode as a
# spurious PUSH_FAILED.
# Moving the write into a script is the same remedy already applied to `phase` (see close-phase.sh)
# and to the challenger's own ledger write (record-challenger.sh): an instruction's execution rate
# depends on which layer it lives in, not on how clearly it is written.
#
# What this enforces:
#   * Keep every touched row in ancestor-before-descendant order. Arrival order is not chronology:
#     resume backfill can record an ancestor after its rework was already recorded, while Step 4's
#     proceeds derivation reads the last element as the current attempt.
#   * Every incoming sha is 4-40 hex characters and nothing else, checked against the JSON value
#     itself, and is then normalized only when it uniquely names a commit object
#     (`rev-parse --disambiguate` plus intrinsic `cat-file` type), never through a ref-resolving
#     revision expression. The text-form check is what makes the normalization
#     reliable rather than merely usual: the normalization map is keyed by newline-SPLIT text while
#     the write looks the ORIGINAL JSON value up in it, so without that check a sha carrying a
#     trailing newline would be validated and resolved in its clean form and persisted in its raw
#     one.
#     A sha that resolves to nothing is an error, not a silent skip -- these are the caller's own
#     just-made local commits, so a resolution failure means the payload names a sha that
#     was never actually committed in this checkout.
#   * Symmetric ownership: a sha already in `extra_commits` addresses no review comment and cannot
#     also be recorded on a ledger row. Historical extra shas are resolved through object IDs only,
#     never refs. A sole commit candidate normalizes; unrelated unresolved or ambiguous history
#     stays soft; ambiguity containing an incoming full sha fails before any mutation.
#   * Idempotent: a sha already present on a row -- compared AFTER normalization, so a short form
#     in the ledger counts as a duplicate of its full form in the payload -- is not appended twice,
#     and its position is not changed. Re-running the same dispatch's payload twice must be a no-op
#     the second time.
#   * A `comment_id` named in the payload that matches no ledger row is an error, not a silent
#     no-op -- same discipline as `record-challenger.sh`'s unmatched-sha rule, and for the same
#     reason: writing nothing there leaves that comment looking un-fixed forever, with no trace
#     that a commit was ever supposed to cover it.
#   * `comment_ids` is an ARRAY, checked as a container before its contents are. The
#     element-type and non-empty checks cannot cover this: jq's `all(...)` iterates an object's
#     values and `map(tostring)` turns an object into the array of its values, so `{"first": 111}`
#     would pass both and record against row 111. This is also what keeps the string/number/boolean
#     cases from leaking raw jq stderr and then misreporting themselves as "has no comment_ids".
#   * The state file's shape is guarded before it is read AND the produced temp is guarded before
#     it is installed -- both via lib.sh's `state_shape_ok`, which every script in this directory
#     shares, and never `jq empty` (which exits 0 on empty input -- the guard that lets this loop's
#     own state file get truncated to 0 bytes and then installed as valid, see
#     references/incidents.md, rule 2).
#
# This script also writes the top-level `phase = "fixed"` and refreshes `updated_at`, rather than
# leaving either to a hand-written jq at the call site. `updated_at` is the mechanical part of every
# sibling script's read-modify-write, so folding it in here costs nothing extra. `phase` is less
# obviously this script's to take -- unlike `close-phase.sh`'s mapping, "fixed" has no (mode,
# token) pair to derive from; it is the same unconditional value on every fix pass, with no gating
# by verdict mix or pass shape. That means there is no judgement this script would have to make on
# the caller's behalf -- it is exactly as mechanical as the `commits` write next to it -- and one
# fewer hand-written state write is the whole reason this script exists. So: yes, taken here.
#
# Honors GIT_BIN env override (default git) so tests can stub it.
#
# Output (one of, on stdout):
#   COMMITS_RECORDED entries=<n> rows=<n>
#   COMMITS_ERROR=<...>
#
# Exit: 0 on success, 2 on any validation or write failure.

set -uo pipefail

GIT="${GIT_BIN:-git}"

usage="usage: record-commits.sh <repo-path> <state-file>  (the round's commits JSON array on stdin)"
repo_path="${1:?$usage}"
state_file="${2:?$usage}"

fail() {
  echo "COMMITS_ERROR=$1"
  exit 2
}

script_dir=$(cd "$(dirname "${BASH_SOURCE[0]}")" >/dev/null 2>&1 && pwd) \
  || fail "could not resolve this script's own directory to locate lib.sh"
# Resolved dynamically from this script's installed directory.
# shellcheck source=lib.sh
# shellcheck disable=SC1091
. "${script_dir}/lib.sh" || fail "could not source lib.sh from ${script_dir}"

[ -f "${state_file}" ] || fail "state file not found: ${state_file}"

payload=$(cat)
[ -n "${payload}" ] || fail "no commits JSON on stdin"

# 0. The state file itself must be a single JSON object with a ledger array before anything else
# is trusted -- `jq empty` on a 0-byte (or otherwise empty) file exits 0, which is the guard that
# lets this loop's own state file get truncated and then blessed as valid (see
# references/incidents.md, rule 2). Refuse to rebuild a state file this script cannot read.
state_shape_ok "${state_file}" required optional \
  || fail "state file is not a single JSON object with a ledger array and, if present, an array-valued extra_commits: ${state_file} -- an empty file, a JSON null root, a non-object root, a ledger that is not an array, a missing ledger, a non-array extra_commits, or unparseable content. Refusing to rebuild a state file this script cannot read"

# 1. Shape validation on the payload itself.
if ! elements=$(printf '%s' "${payload}" | jq -c 'if type != "array" then error("not a JSON array") else . end | .[]'); then
  fail "stdin is not a JSON array of commit elements"
fi
[ -n "${elements}" ] || fail "commits array is empty -- nothing to record"

while IFS= read -r el; do
  [ -z "${el}" ] && continue
  # `jq_nonempty_field`, not `jq -r … // empty` plus a shell `-n` test. `jq -r`
  # STRINGIFIES a non-string, so an object or an array reaches the shell as the two-character text
  # `{}` or `[]` and passes a check written to mean "a non-empty string". Not a live corruption here
  # (`git rev-parse` refuses `{}` further down either way); the check makes the failure say the
  # type is wrong instead of reporting an unresolvable sha.
  jq_nonempty_field "${el}" sha || fail "commit element's 'sha' must be a non-empty string: ${el}"

  # The sha's TEXT form, anchored. The check above proves the value is a non-empty
  # string; it does not make the value that is CHECKED the same value that is WRITTEN. Step 2 below
  # extracts every sha with one `jq -r '.[].sha'` and splits the result on newlines, so a sha
  # carrying a trailing newline is resolved and mapped as its clean first line, while the write's
  # `$inmap[.sha]` lookup uses the ORIGINAL value, misses, and falls back to persisting the
  # newline-bearing string: a payload sha of `<40-hex>\n` would leave `commits` as
  # `["<40-hex>\n"]`, which no `git rev-list` output can ever match again.
  #
  # `\z`, not `$`: jq's `$` matches BEFORE a trailing newline, so `^[0-9a-fA-F]{4,40}$` returns true
  # for `"<40-hex>\n"` and would leave this defect in place. `\z` is end-of-string with no such
  # allowance.
  #
  # 4..40 hex is the widest bound that still rejects every form the newline split cannot carry:
  # `git rev-parse --verify --quiet` resolves a 4-character abbreviation and uppercase hex, and
  # refuses a 3-character one, so every form `git rev-parse --verify` resolves from
  # hex is accepted. A revision EXPRESSION (`HEAD`, a branch name) is refused -- the payload is
  # the caller's own just-made commit shas, per this script's own header, and never carries one.
  printf '%s' "${el}" | jq -e '.sha | test("^[0-9a-fA-F]{4,40}\\z")' >/dev/null 2>&1 \
    || fail "commit element's 'sha' must be 4-40 hex characters and nothing else -- no surrounding whitespace, no trailing newline, no revision expression: ${el}"

  sha=$(printf '%s' "${el}" | jq -r '.sha')

  # The CONTAINER type, asserted before the non-empty and element-type checks below.
  # Neither of those can stand in for it: jq's `all(...)` iterates an OBJECT's values and
  # `map(tostring)` converts an object to the array of its values, so `{"first": 111}` would pass
  # both gates and record the sha against row 111 with the keys silently dropped. The reachable
  # damage is narrow (step 3 below rejects any id that matches no ledger row, so the outcomes are a
  # loud error or a write identical to the array form of the same values) but not nil:
  # `{"111": 222}` would record the sha on row 222 and leave 111 looking un-fixed, which is a
  # durable falsehood in the ledger.
  #
  # String, number and boolean would fail without this check too, but badly --
  # `[.comment_ids // [] | .[]]` raises "Cannot iterate over string" onto the terminal, the shell
  # then reports `[: : integer expected` because `cids_n` is empty, and the error finally printed is
  # "has no comment_ids", a misdiagnosis: the payload HAS comment_ids, of the wrong type. Checking
  # the type first gives every non-array container one accurate message with no jq stderr leaking
  # out.
  #
  # An ABSENT comment_ids keeps its own existing message rather than being folded in here: "you named
  # no comment" and "you named comments in the wrong container" are different mistakes to make.
  cids_type=$(printf '%s' "${el}" | jq -r '.comment_ids | type') \
    || fail "commit element for ${sha} has an unreadable comment_ids: ${el}"
  if [ "${cids_type}" = "null" ]; then
    fail "commit element for ${sha} has no comment_ids -- every recorded commit must name at least one comment"
  fi
  if [ "${cids_type}" != "array" ]; then
    fail "commit element for ${sha} has a comment_ids of type ${cids_type}, expected an array of comment ids: ${el}"
  fi

  cids_n=$(printf '%s' "${el}" | jq '.comment_ids | length')
  [ "${cids_n}" -gt 0 ] || fail "commit element for ${sha} has no comment_ids -- every recorded commit must name at least one comment"
  if ! printf '%s' "${el}" | jq -e '(.comment_ids | all(type == "string" or type == "number"))' >/dev/null 2>&1; then
    fail "commit element for ${sha} has a non-scalar entry in comment_ids: ${el}"
  fi
done <<<"${elements}"

# 2. Normalize every incoming sha to full 40-char form. Strict: these are the caller's own
# just-made local commits, so a resolution failure means the dispatch handed back a sha that was
# never actually committed in this checkout -- an error, not a silent skip.
# Runs in this shell, not a subshell: fail() exits, and inside $( ) that would only end the
# subshell while the caller carried on with a half-built map.
NORMALIZED_JSON="{}"

normalize_into_map() {  # <newline-separated shas> <strict|soft|soft-object> [incoming full shas]
  local input="$1" policy="${2:-strict}" incoming="${3:-}" s full entry pairs="" candidate
  while IFS= read -r s; do
    [ -z "${s}" ] && continue
    full="${s}"
    if resolve_commit_object "${repo_path}" "${s}"; then
      full="${RESOLVED_SHA}"
    elif [ "${policy}" = "strict" ]; then
      fail "cannot resolve sha '${s}' to a unique commit object in ${repo_path}: ${OBJECT_ERROR}"
    elif [ "${policy}" = "soft-object" ] && [ "${OBJECT_MATCH_COUNT}" -gt 1 ]; then
      while IFS= read -r candidate; do
        if [ -n "${candidate}" ] && printf '%s\n' "${incoming}" | grep -Fqx "${candidate}"; then
          fail "the extra_commits sha '${s}' is now an ambiguous prefix in ${repo_path} (${OBJECT_MATCH_COUNT} objects match) and includes incoming commit ${candidate} -- refusing to record one commit in both containers"
        fi
      done <<<"${OBJECT_MATCHES}"
    fi
    # Each pair is JSON-ENCODED, not written as a TSV line. A map built with `split("\t")` lets a
    # ledger value containing that delimiter choose the map's keys: an entry recorded as
    # `"beefbe<TAB><the sha being recorded>"` gives a line with three fields, so `split("\t")` reads
    # key `beefbe` and value `<the sha being recorded>`. A
    # SEPARATE row legitimately holding `beefbe` then normalizes onto the incoming commit, the
    # already-present check matches it, and this script would exit 0 printing
    # `COMMITS_RECORDED entries=1 rows=1` for a row whose `commits` never gained the sha. A silent
    # no-op reported as a success, which is the one outcome every guard in this file exists to
    # prevent. record-challenger.sh and record-extra-commit.sh encode their pairs the same way.
    #
    # A value carrying a NEWLINE is a different story, and left as it is, exactly as in
    # `record-extra-commit.sh`: the caller's `jq -r … | .[]` read splits it into two lines before
    # this function sees it, so the fragment is already gone by here and the caller's own read is
    # where that would have to be fixed.
    entry=$(jq -n -c --arg key "${s}" --arg value "${full}" '{key: $key, value: $value}') \
      || fail "could not encode the normalization entry for sha '${s}'"
    pairs="${pairs}${entry}"$'\n'
  done <<<"${input}"
  NORMALIZED_JSON=$(printf '%s' "${pairs}" | jq -s 'from_entries') \
    || fail "could not build the sha normalization map"
}

incoming_shas=$(printf '%s' "${payload}" | jq -r '.[].sha')
normalize_into_map "${incoming_shas}" strict || exit 2
incoming_map="${NORMALIZED_JSON}"

# Normalized payload: each element's sha resolved to full length, each comment_id stringified so
# comparisons against the ledger's own (possibly-numeric) comment_id are apples-to-apples.
payload_norm=$(printf '%s' "${payload}" | jq -c --argjson inmap "${incoming_map}" \
  '[ .[] | {sha: ($inmap[.sha] // .sha), comment_ids: (.comment_ids | map(tostring))} ]')
incoming_full_shas=$(printf '%s' "${payload_norm}" | jq -r '.[].sha') \
  || fail "could not read normalized incoming shas"

# Reject two payload elements for the same commit (normalized): a payload reporting the
# same commit twice is a malformed report, not something to silently collapse -- each commit the
# fix pass made should appear as exactly one entry, naming every comment it addresses.
dupes=$(printf '%s' "${payload_norm}" | jq -r 'map(.sha) | group_by(.) | map(select(length > 1) | .[0]) | join(" ")')
[ -z "${dupes}" ] || fail "commits payload has more than one element for the same commit (normalized): ${dupes} -- one entry per commit, naming every comment_id it addresses"

# A commit belongs either to a ledger row or to `extra_commits`, never both. Read every historical
# extra sha in one checked command: an unreadable member cannot become an empty set and let the
# append proceed. Eligible historical values use object-ID-only lookup. A sole commit candidate
# normalizes; unresolved values and unrelated ambiguity remain soft; ambiguity containing an
# incoming commit fails before the write.
if ! extra_shas=$(jq -r '
    .extra_commits // []
    | if all(.[]; (.sha | type) == "string")
      then .[].sha
      else error("every extra_commits member must have a string sha")
      end
  ' "${state_file}" 2>/dev/null); then
  fail "could not read string sha values from every extra_commits member"
fi
if [ -n "${extra_shas}" ]; then
  normalize_into_map "${extra_shas}" soft-object "${incoming_full_shas}" || exit 2
  extra_map="${NORMALIZED_JSON}"
else
  extra_map="{}"
fi
collisions=$(jq -nr --argjson payload "${payload_norm}" --argjson extras "${extra_map}" '
    [$payload[].sha] as $incoming
    | [$extras | to_entries[] | .value as $sha
       | select($incoming | index($sha) != null) | $sha]
    | unique | join(" ")
  ') || fail "could not compare normalized incoming and extra_commits shas"
[ -z "${collisions}" ] \
  || fail "commit(s) already in extra_commits address no review comment and must not also be recorded on a ledger row: ${collisions}"

# The ledger's own shas are soft: a row may carry a sha this checkout can no longer resolve (a
# rebase elsewhere, gc) and that must not block recording an unrelated commit.
ledger_shas=$(jq -r '[.ledger[]? | (.commits // [])[]?] | .[]' "${state_file}")
if [ -n "${ledger_shas}" ]; then
  normalize_into_map "${ledger_shas}" soft || exit 2
  ledger_map="${NORMALIZED_JSON}"
else
  ledger_map="{}"
fi

# 3. Every comment_id named in the payload must match a real ledger row -- an error, not a
# no-op, since writing nothing there would leave that comment looking un-fixed forever.
all_ids=$(jq -c '[.ledger[]? | (.comment_id | tostring)]' "${state_file}")

# And exactly one row per comment_id. The write below matches by comment_id and would append the
# sha to EVERY row sharing one, while the reported row count came from a different expression and
# said 1 -- a sha recorded against a row it does not belong to, reported as if it were not.
# Nothing legitimately creates a duplicate (seed-round is idempotent per comment_id), so a state
# file holding one is already corrupt and this writer refuses it rather than picking a row.
dupes=$(printf '%s' "${all_ids}" | jq -r 'group_by(.) | map(select(length > 1) | .[0]) | join(" ")') \
  || fail "jq check for duplicate ledger comment_ids failed"
[ -z "${dupes}" ] \
  || fail "the ledger has more than one row for comment_id(s): ${dupes} -- refusing to write, since a sha would land on every one of them and the reported count would name only one"
# Bind the comment_id before the pipe into $all: inside `$all | index(.)` the `.` would already be
# $all itself (the value the preceding pipe just produced), so the test would compare the array
# against itself and never report anything -- record-challenger.sh's own header names this same
# jq gotcha for its unmatched-sha check.
unmatched=$(printf '%s' "${payload_norm}" | jq -r --argjson all "${all_ids}" \
  '[ .[] | .comment_ids[] as $cid | select(($all | index($cid)) == null) | $cid ] | unique | join(" ")')
[ -z "${unmatched}" ] || fail "no ledger row has these comment_id(s), so nothing would be recorded: ${unmatched}"

# 4. Append. For each ledger row NAMED IN THE PAYLOAD, append each matching, not-yet-present
# normalized sha before ordering the complete touched row ancestor-first below. A row the payload
# does not name is returned untouched -- no `commits: []` is created (see loop-summarizer.md's
# ledger-field-list line documenting that a
# `followup`/`external-fix` row never carries a `commits` array, and SKILL.md's followup-verdict and
# external-fix-verdict rules stating the same for each of those rows respectively).
if ! updated=$(jq \
      --argjson payload "${payload_norm}" \
      --argjson ledmap "${ledger_map}" '
    def norm_led(s): ($ledmap[s] // s);
    .ledger = [ .ledger[]? as $orig
      | ($orig.comment_id | tostring) as $rowid
      | [ $payload[] | select((.comment_ids | index($rowid)) != null) ] as $matching
      | if ($matching | length) == 0 then $orig
        else
          $orig as $row
          | ($row.commits // []) as $existing
          | (reduce $matching[] as $el
               ( {out: $existing, seen: ([ $existing[] | norm_led(.) ])};
                 if ((.seen | index($el.sha)) == null)
                 then {out: (.out + [$el.sha]), seen: (.seen + [$el.sha])}
                 else . end
               )) as $result
          | $row | .commits = $result.out
        end
    ]' "${state_file}"); then
  fail "jq append of commit entries failed"
fi

# Preserve the existing producer-guard failure boundary before reading the candidate further.
printf '%s' "${updated}" | state_shape_ok - required optional \
  || fail "the update produced an invalid or empty state file -- refusing to install it (original left untouched)"

# Arrival order is not history order during resume backfill. For each touched row whose complete
# history resolves, stably insert ancestors before descendants while preserving the order of
# unrelated commits.
touched_ids=$(printf '%s' "${payload_norm}" | jq -r '[.[].comment_ids[]] | unique[]') \
  || fail "could not read touched ledger row ids"
while IFS= read -r row_id; do
  [ -n "${row_id}" ] || continue
  touched_shas=$(printf '%s' "${updated}" | jq -r --arg id "${row_id}" '
    .ledger[] | select((.comment_id | tostring) == $id) | .commits[]
  ') || fail "could not read commits from touched ledger row ${row_id}"
  all_resolve=true
  while IFS= read -r sha; do
    [ -n "${sha}" ] || continue
    resolve_commit_object "${repo_path}" "${sha}" || { all_resolve=false; break; }
  done <<<"${touched_shas}"
  [ "${all_resolve}" = true ] || continue

  normalize_into_map "${touched_shas}" strict || exit 2
  touched_map="${NORMALIZED_JSON}"
  ordered=()
  ordered_full=()
  while IFS= read -r sha; do
    [ -n "${sha}" ] || continue
    full=$(printf '%s' "${touched_map}" | jq -r --arg sha "${sha}" '.[$sha]') \
      || fail "could not read normalized commit ${sha} from ledger row ${row_id}"
    insert_at=${#ordered[@]}
    for ((i = 0; i < ${#ordered_full[@]}; i++)); do
      "${GIT}" --no-replace-objects -C "${repo_path}" merge-base --is-ancestor \
        "${full}" "${ordered_full[$i]}" >/dev/null 2>&1
      ancestry_status=$?
      if [ "${full}" = "${ordered_full[$i]}" ]; then
        continue
      elif [ "${ancestry_status}" -eq 0 ]; then
        insert_at=${i}
        break
      elif [ "${ancestry_status}" -ne 1 ]; then
        fail "git could not compare commits while ordering ledger row ${row_id}"
      fi
    done
    ordered=("${ordered[@]:0:${insert_at}}" "${sha}" "${ordered[@]:${insert_at}}")
    ordered_full=("${ordered_full[@]:0:${insert_at}}" "${full}" "${ordered_full[@]:${insert_at}}")
  done <<<"${touched_shas}"
  ordered_json=$(printf '%s\n' "${ordered[@]}" | jq -Rsc 'split("\n") | map(select(length > 0))') \
    || fail "could not encode ordered commits for ledger row ${row_id}"
  updated=$(printf '%s' "${updated}" | jq --arg id "${row_id}" --argjson ordered "${ordered_json}" '
    .ledger = [.ledger[]
      | if (.comment_id | tostring) != $id then . else .commits = $ordered end]
  ') || fail "could not order ledger row ${row_id} ancestor-before-descendant"
done <<<"${touched_ids}"

# 5. Fold in the two top-level writes this script also takes on the caller's behalf (see header):
# `phase = "fixed"` unconditionally (the fix step's own instruction carries no gating by verdict mix
# or dispatch shape) and `updated_at`, in the same read-modify-write.
if ! updated=$(printf '%s' "${updated}" | jq --arg now "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
      '.phase = "fixed" | .updated_at = $now'); then
  fail "jq write of phase/updated_at failed"
fi

# 6. Validate the PRODUCED output before installing it -- non-empty AND a single JSON object with
# a ledger array, the same guard step 0 ran on the ORIGINAL file. An errored or empty producer must
# never reach the destination.
printf '%s' "${updated}" | state_shape_ok - required optional \
  || fail "the update produced an invalid or empty state file -- refusing to install it (original left untouched)"

# 7. Atomic write, temp file alongside the state file.
tmp_state=$(mktemp "$(dirname "${state_file}")/.record-commits.XXXXXX") || fail "failed to create a temp file next to the state file"
trap 'rm -f "${tmp_state}"' EXIT
printf '%s\n' "${updated}" > "${tmp_state}" || fail "failed to write the updated state file to the temp file"
mv "${tmp_state}" "${state_file}" || fail "failed to move updated state file into place"

entries_n=$(printf '%s' "${payload}" | jq 'length')
rows_n=$(printf '%s' "${payload_norm}" | jq --argjson all "${all_ids}" '[ .[] | .comment_ids[] ] | unique | length')

echo "COMMITS_RECORDED entries=${entries_n} rows=${rows_n}"
