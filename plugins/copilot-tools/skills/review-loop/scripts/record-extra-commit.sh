#!/usr/bin/env bash
#
# record-extra-commit.sh <repo-path> <state-file>
#   ({sha, round, reason} JSON object on stdin, plus an OPTIONAL `supersedes` -- see below)
#
# Records a commit a round legitimately produced that addresses no review comment -- the
# remedy for a bump that belongs on no row. The concrete case: this repo's own CLAUDE.md mandates a
# plugin version bump whenever a round edits SKILL.md or an agent body, because the version is the
# plugin cache key. That bump is not a fix for any comment, so it belongs on no ledger row's
# `commits` array -- Step 5's pushable stack and Step 4's proceed derivation both read that array.
# Backfilling the bump onto every row a round touched writes a durable falsehood into the ledger and
# silently breaks the proceed derivation: it reads a row's *last-appended* commit, so the bump
# landing last makes every row look confirmed on the bump's own verdict rather than the real fix
# underneath. This script gives such a commit a top-level home instead: `extra_commits`, an array of
# `{sha, round, reason, challenger}` -- the same `challenger` entry shape `record-challenger.sh`
# already appends to a ledger row, appended by that same script once this entry exists (see its
# header).
#
# What this enforces:
#   * The sha names exactly one COMMIT OBJECT in this checkout -- `rev-parse --disambiguate=<sha>`
#     for the id (refs are never consulted, so a hex-shaped branch name is not an object id) and
#     `cat-file -t` for the type (never `^{commit}`, which peels an annotated tag instead of
#     refusing it) -- and is stored normalized to full 40-char form, never by hand. The state
#     file's own shas resolve the same way, softly: a value that is not exactly one commit object
#     keeps whatever it already said -- with one exception, because softness there can produce the
#     duplicate this normalization exists to prevent. A recorded abbreviation that has since become
#     AMBIGUOUS and whose candidates include the commit being recorded stops the run: kept short, it
#     would match neither the collision check nor the idempotence check, and the same commit would be
#     appended twice. Any other ambiguous prefix is unrelated to the call and stays soft.
#   * The sha is NOT listed in any `ledger[].commits`. This
#     is the rule stated in the other direction, and it is the check that stops that
#     backfill: a commit addressing a review comment belongs on that row, never here.
#   * Re-recording the same sha for the same round is a no-op that leaves the existing entry (and
#     any `challenger` entries record-challenger.sh already appended to it) untouched -- idempotent
#     resume, not a duplicate and not a clobber. The same sha recorded again under a *different*
#     round is rejected: a commit belongs to exactly one round.
#   * `round` is a POSITIVE integer that EQUALS the state file's own top-level `round`.
#     `pushable-stack.sh` and `close-round-metrics.sh` filter `extra_commits` by the current round,
#     so an entry written under another value vanishes from those reads and resurfaces as a
#     misleading PUSH_FAILED. Checked before the idempotent-resume branch below, so a same-round
#     resume still no-ops.
#   * A non-empty `reason` string is required -- there is no other record of why this commit exists.
#   * `extra_commits` and `ledger` are both validated to be an array (or, for `extra_commits`,
#     absent/null) before anything reads them with `[]?` -- that optional-iterator form silently
#     yields an empty list when the field is actually a string or an object, which would make a
#     corrupt state file look like "no entries yet" instead of failing loud.
#   * `supersedes` is OPTIONAL. Absent or `null` records no rework and is
#     stored as `supersedes: null`. When present it must be a string of 4-40 hex characters and
#     nothing else (checked on the JSON value, same as `sha`), must resolve -- via the same strict
#     object-id path `sha` resolves through, never a second hand-rolled one -- to a commit that
#     exists in this checkout, must not equal this entry's own sha, and must name an EXISTING
#     `extra_commits` entry (compared through the same abbreviated-sha normalization map the
#     idempotence check below builds, `extra_map`, since an older entry may hold a short sha) that
#     is recorded under this SAME round: a chain spanning rounds is meaningless to a stack that
#     filters by round the way Step 5's pushable stack and close-round-metrics.sh's stale-head
#     guard both do -- see the `round` check's own header below for why a mis-rounded entry
#     resurfaces as a misleading PUSH_FAILED rather than simply vanishing quietly. The idempotent
#     same-sha-same-round re-entry (step 5 below) is immutable: omitting `supersedes` or supplying
#     null remains a byte-preserving no-op, while a supplied non-null link must normalize equal to
#     the stored link. A missing or different stored link is a conflict, never a backfill or mutation.
#
# Honors GIT_BIN env override (default git) so tests can stub it.
#
# Output (one of, on stdout):
#   EXTRA_COMMIT_RECORDED sha=<sha> round=<round>
#   EXTRA_COMMIT_ERROR=<detail>
#
# Exit: 0 on success, 2 on any validation or write failure.

set -uo pipefail

usage="usage: record-extra-commit.sh <repo-path> <state-file>  ({sha, round, reason, supersedes?} JSON object on stdin)"
repo_path="${1:?$usage}"
state_file="${2:?$usage}"

fail() {
  echo "EXTRA_COMMIT_ERROR=$1"
  exit 2
}

script_dir=$(cd "$(dirname "${BASH_SOURCE[0]}")" >/dev/null 2>&1 && pwd) \
  || fail "could not resolve this script's own directory to locate lib.sh"
# shellcheck source=lib.sh
. "${script_dir}/lib.sh" || fail "could not source lib.sh from ${script_dir}"

[ -f "${state_file}" ] || fail "state file not found: ${state_file}"

payload=$(cat)
[ -n "${payload}" ] || fail "no JSON on stdin"

# 0. The state file must be a single JSON object with a ledger array, AND `extra_commits` (if
# present at all) must be an array. Every non-array container is refused; for what each container
# type actually does under a bare `[]` versus `[]?`, see lib.sh's `state_shape_ok` header.
state_shape_ok "${state_file}" required optional \
  || fail "state file is not a single JSON object with a ledger array and, if present, an array-valued extra_commits: ${state_file}. Refusing to rebuild a state file this script cannot read"

# 1. Shape validation on the payload itself: a single JSON object, never an array (this script
# records one commit per call, unlike record-commits.sh's batched commits array).
if ! printf '%s' "${payload}" | state_shape_ok -; then
  fail "stdin is not a single JSON object"
fi

# `jq_nonempty_field`, not `jq -r … // empty` plus a shell `-n` test. `jq -r` STRINGIFIES
# a non-string, so an object or an array reaches the shell as the two-character text `{}` or `[]` and
# passes a check written to mean "a non-empty string".
jq_nonempty_field "${payload}" sha || fail "payload's 'sha' must be a non-empty string"
sha=$(printf '%s' "${payload}" | jq -r '.sha')

# `round` must be a POSITIVE integer AND must equal the state file's own top-level `round`.
# Rounds are 1-based everywhere in the loop, and validating the type alone would let 0, -3 or any
# round other than the state file's own write straight into `extra_commits` at exit 0.
#
# Why the equality check, given it couples this script to a field it otherwise never reads:
# pushable-stack.sh and close-round-metrics.sh filter `extra_commits` by the current round, so a
# mis-rounded entry disappears from the round entirely. The commit still
# reaches the remote (`git push` cannot push selectively), and push-round.sh's `comm -23` then reports
# `unconfirmed commit(s) in push range: <sha>`: a loud PUSH_FAILED with a misleading root cause, one
# step removed from the actual mistake. Failing here names the mistake where it was made.
#
# The state file's `round` is written by advance-round.sh when round N+1 starts, so this check
# can in principle refuse a correct payload when THAT field is the stale one. That is the right
# trade: a disagreement between the two is a real inconsistency whichever side is wrong, and
# the cost of catching it is one actionable message naming both values, against a silent drop.
# It is also why the state file's own `round` is type-checked rather than assumed -- a missing or
# non-integer `.round` is refused here rather than compared against.
#
# Interaction with the idempotent-resume branch (step 4), which is the design question here:
# no interaction, because this runs BEFORE it. A resume re-recording the same sha within the same
# round still finds `.round` unchanged and still no-ops. A replay after the orchestrator has advanced
# `.round` is refused here rather than at step 4 -- step 4's "already recorded under round N,
# cannot re-record under round M" error is reached only once `.round` has itself moved to M, which is
# exactly the state in which a commit really is being claimed for two rounds.
round=$(printf '%s' "${payload}" | jq -r '.round // empty')
if ! printf '%s' "${payload}" | jq -e '(.round | type == "number") and (.round == (.round | floor)) and (.round > 0)' >/dev/null 2>&1; then
  fail "payload's 'round' must be a positive integer, got: ${round}"
fi

state_round=$(jq -r '.round // empty' "${state_file}")
if ! jq -e '(.round | type == "number") and (.round == (.round | floor)) and (.round > 0)' "${state_file}" >/dev/null 2>&1; then
  fail "state file's own top-level 'round' is missing or not a positive integer (got: ${state_round}) -- cannot verify which round this commit belongs to"
fi
# Compared in jq, not the shell, so the two numbers are matched by VALUE rather than by their printed
# form (a payload `5.0` passes the integer test above and would not string-compare equal to `5`).
printf '%s' "${payload}" | jq -e --slurpfile st "${state_file}" '.round == $st[0].round' >/dev/null 2>&1 \
  || fail "payload's 'round' is ${round} but the state file's own 'round' is ${state_round} -- pushable-stack.sh and close-round-metrics.sh filter extra_commits by the current round, so this entry would vanish from their reads"

# A `reason` of `{}` must not be stored as the literal string "{}" at exit 0, contradicting this
# script's own header and handing review-challenger.md -- which makes an entry's `reason` the
# challenger's `claim` for that commit -- nothing to verify against.
jq_nonempty_field "${payload}" reason \
  || fail "payload missing a non-empty 'reason' string -- there is no other record of why this commit exists"
# Extracted with `jq -c`, not `jq -r`, and carried through as JSON (`--argjson` below), not text
# (`--arg`). `jq -r` prints the raw string, and the command substitution that
# collects it strips ALL trailing newlines regardless of `-r`, so a reason of "\n" would be stored
# as "" (the non-empty check above already ran on the real value, so this would defeat it after the
# fact) and "ok\n" would be truncated to "ok". `jq -c` instead emits the JSON-quoted form,
# where a real newline inside the string is already escaped to the two characters `\` `n` -- the
# only newline command substitution can strip is the one jq itself appends after the closing
# quote, which is not part of the value. `--argjson` then hands that JSON text to jq to parse
# back into the exact original string, rather than `--arg` re-quoting whatever the shell has left.
reason_json=$(printf '%s' "${payload}" | jq -c '.reason') || fail "jq extraction of 'reason' failed"

# 2. Normalize the incoming sha to full 40-char form. Strict: this is meant to be a just-made local
# commit, so a resolution failure means it was never actually committed in this checkout.
# Hex only, 4-40 characters, before git ever sees it -- the same bound record-commits.sh applies,
# and for the same reason. `rev-parse` resolves `HEAD`, a branch name or a tag just as happily as a
# sha, so a caller passing one of those would record whatever that name points at rather than the
# commit it means to name. The sibling recorders refuse anything but a sha, and so does this one.
#
# Checked against the JSON VALUE, not against the shell variable extracted from it -- the same
# anchored test record-challenger.sh and record-commits.sh already carry, and for the same reason.
# `sha=$(… | jq -r '.sha')` strips every trailing newline in the command substitution, so a payload
# of `{"sha": "<40-hex>\n"}` reaches a check on the shell variable as clean hex, and would pass a
# guard whose own message says "4-40 hex characters and nothing else".
#
# `\z`, not `$`: jq's `$` matches BEFORE a trailing newline (measured: `"deadbeef\n" |
# test("^[0-9a-fA-F]{4,40}$")` is true), so the anchor that reads as obviously correct is the one
# that would leave this open.
printf '%s' "${payload}" | jq -e '.sha | test("^[0-9a-fA-F]{4,40}\\z")' >/dev/null 2>&1 \
  || fail "sha must be 4-40 hex characters and nothing else -- no surrounding whitespace, no trailing newline, not a revision expression (got '${sha}')"

# Strict payload fields and soft history share object discovery, not failure policy.
resolve_strict_sha() {  # <label for messages> <hex prefix> -> sets RESOLVED_SHA, or calls fail
  resolve_commit_object "${repo_path}" "$2" || fail "$1 '$2': ${OBJECT_ERROR}"
}

resolve_strict_sha "sha" "${sha}"
full_sha="${RESOLVED_SHA}"

# The ledger's and extra_commits' own shas are soft: either may carry a sha this checkout can no
# longer resolve (a rebase elsewhere, gc), and that must not block recording an unrelated commit.
normalize_soft() {  # <newline-separated shas> -> NORMALIZED_JSON (sha -> normalized form)
  local input="$1" s full entry pairs=""
  while IFS= read -r s; do
    [ -z "${s}" ] && continue
    full="${s}"
    if resolve_commit_object "${repo_path}" "${s}"; then
      full="${RESOLVED_SHA}"
    elif [ "${OBJECT_MATCH_COUNT}" -gt 1 ] && printf '%s\n' "${OBJECT_MATCHES}" | grep -Fqx "${full_sha}"; then
      # A formerly unique prefix covering this commit would bypass collision/idempotence checks
      # if kept short. Unrelated ambiguity and unresolved history remain soft.
      fail "the state file records sha '${s}', which is now an ambiguous prefix in ${repo_path} (${OBJECT_MATCH_COUNT} objects match) and one of those objects is ${full_sha}, the commit being recorded -- rewrite that entry to its full 40-character sha before re-running, or this call would record the same commit twice"
    fi
    # Each pair is JSON-ENCODED by jq, never hand-assembled as TSV. Nothing constrains what a
    # `.sha` STRING in the state file contains -- step 0 types the container, not its members --
    # and TSV would make that a map-injection: an entry recorded as
    # `"beefbe<TAB><the sha being recorded>"` gives a line with three fields, so `split("\t")`
    # reads key `beefbe` and value `<the sha being recorded>`. A SEPARATE entry legitimately holding
    # `beefbe` then normalizes onto the incoming commit, the idempotence check matches it, and the
    # script exits 0 printing `EXTRA_COMMIT_RECORDED` for a commit it never recorded. A silent no-op
    # reported as a success, which is the one outcome every guard in this file exists to prevent.
    #
    # A value carrying a NEWLINE is a different story, and left as it is: `jq -r … | .[]` splits it
    # into two lines before this function sees it, so a fragment that happens to resolve to the
    # incoming commit makes the ledger-collision check refuse the run. Wrong, but loud, and the
    # caller's own read is where that would have to be fixed.
    entry=$(jq -n -c --arg key "${s}" --arg value "${full}" '{key: $key, value: $value}') \
      || fail "could not encode the normalization entry for state sha '${s}'"
    pairs="${pairs}${entry}"$'\n'
  done <<<"${input}"
  NORMALIZED_JSON=$(printf '%s' "${pairs}" | jq -s 'from_entries') \
    || fail "could not build the sha normalization map from the state file's own shas"
}

# Every read from here to step 4 is CHECKED, and each of the four is a guard's only input. This
# script sets `-uo pipefail` and deliberately not `-e`, so an unchecked `x=$(jq …)` leaves `x`
# empty and the guard built on it then passes vacuously -- not the same thing as passing.
# For example, an `extra_commits` entry whose `.sha` is a NUMBER, a shape step 0's array check does
# not exclude, makes `$m[.sha]` raise `Cannot index object with number`; unchecked, the idempotence
# read comes back empty and the SAME commit is appended a second time, leaving the first copy's
# challenger history on an entry nothing matches any more.
ledger_shas=$(jq -r '[.ledger[]? | (.commits // [])[]?] | .[]' "${state_file}") \
  || fail "could not read the ledger's commit shas from the state file"
if [ -n "${ledger_shas}" ]; then
  normalize_soft "${ledger_shas}"
  ledger_map="${NORMALIZED_JSON}"
else
  ledger_map="{}"
fi

# 3. The sha must not be listed against any ledger row -- the rule stated in the other
# direction. A commit addressing a review comment belongs on that row's `commits`, never here.
collision=$(printf '%s\n' "${ledger_shas}" | jq -R -s --arg s "${full_sha}" --argjson m "${ledger_map}" \
  'split("\n") | map(select(length > 0)) | map($m[.] // .) | index($s) != null') \
  || fail "the ledger-collision check could not be evaluated against the state file"
if [ "${collision}" = "true" ]; then
  fail "sha ${full_sha} is already listed on a ledger row's commits -- a commit addressing a review comment belongs there, never in extra_commits"
fi

# 4. Build the extra_commits normalization map -- needed by both the `supersedes` check right
# below and the idempotent re-entry check after it, so it is built once, here, rather than twice.
# Normalized the same way the ledger collision check normalizes `ledger_shas` above: an existing
# extra_commits entry may hold an abbreviated sha, and `supersedes` must be able to name it.
extra_shas=$(jq -r '[(.extra_commits // [])[] | .sha] | .[]' "${state_file}") \
  || fail "could not read the recorded extra_commits shas from the state file"
if [ -n "${extra_shas}" ]; then
  normalize_soft "${extra_shas}"
  extra_map="${NORMALIZED_JSON}"
else
  extra_map="{}"
fi

# `supersedes` : OPTIONAL. Absent or `null` records no rework and stays
# `supersedes_json="null"`, which step 6 below writes verbatim. Checked against the JSON VALUE
# throughout, never a `jq -r` extraction, for the same reason `sha` is above: a `jq -r`-then-shell
# round trip silently drops the trailing separator this check exists to refuse.
supersedes_json="null"
if ! printf '%s' "${payload}" | jq -e '(has("supersedes") | not) or (.supersedes == null)' >/dev/null 2>&1; then
  # Present and non-null. Same hex-shape bound as `sha`, checked the same way -- `\z`, not `$`, for
  # the same reason `sha`'s own check above uses it (jq's `$` matches BEFORE a trailing newline).
  printf '%s' "${payload}" | jq -e '.supersedes | type == "string" and test("^[0-9a-fA-F]{4,40}\\z")' \
    >/dev/null 2>&1 \
    || fail "payload's 'supersedes', when present, must be a string of 4-40 hex characters and nothing else (got $(printf '%s' "${payload}" | jq -c '.supersedes'))"
  supersedes_in=$(printf '%s' "${payload}" | jq -r '.supersedes')

  # Resolved the STRICT way `full_sha` is resolved above, through the same `resolve_strict_sha` --
  # `supersedes` names a commit that must exist in this checkout, exactly like the entry's own sha.
  resolve_strict_sha "supersedes" "${supersedes_in}"
  supersedes_full="${RESOLVED_SHA}"

  [ "${supersedes_full}" != "${full_sha}" ] \
    || fail "supersedes names ${supersedes_full}, which is this entry's own sha -- an entry cannot supersede itself"

  # Must name an EXISTING extra_commits entry -- compared through the same normalization map
  # (`extra_map`, just built above) the idempotence check below uses, because an older entry may
  # hold an abbreviated sha this call's full form would otherwise not match.
  supersedes_hit=$(jq -c --arg s "${supersedes_full}" --argjson m "${extra_map}" \
    '[(.extra_commits // [])[] | select(($m[.sha] // .sha) == $s)]' "${state_file}") \
    || fail "the supersedes lookup could not be evaluated against the state file"
  supersedes_hit_n=$(printf '%s' "${supersedes_hit}" | jq 'length') \
    || fail "the supersedes lookup produced a result that could not be counted"
  [ "${supersedes_hit_n}" -ge 1 ] \
    || fail "supersedes names ${supersedes_full}, which is not recorded in this state file's extra_commits -- an entry can only supersede an EXISTING extra_commits entry"
  [ "${supersedes_hit_n}" -gt 1 ] \
    && fail "supersedes names ${supersedes_full}, which matches ${supersedes_hit_n} entries in extra_commits (${supersedes_hit}) -- rewrite those entries to one before re-running; this call cannot tell which one is being superseded"

  # That entry must be in the SAME round -- a chain spanning rounds is meaningless to the
  # round-filtered reads named in the `round` check's header. Accepting one reproduces that
  # mis-rounded-entry failure inside a `supersedes` chain instead of a bare entry.
  printf '%s' "${supersedes_hit}" | jq -e '.[0].round | type == "number" and . == floor and . > 0' \
    >/dev/null 2>&1 \
    || fail "supersedes names ${supersedes_full}, whose recorded round is not a positive integer (got $(printf '%s' "${supersedes_hit}" | jq -c '.[0].round')) -- cannot verify it belongs to this round"
  supersedes_round=$(printf '%s' "${supersedes_hit}" | jq -r '.[0].round') \
    || fail "the supersedes round check could not be read"
  [ "${supersedes_round}" = "${round}" ] \
    || fail "supersedes names ${supersedes_full}, recorded under round ${supersedes_round}, but this entry is being recorded under round ${round} -- a chain spanning rounds is meaningless to a stack that filters by round"

  supersedes_json="\"${supersedes_full}\""
fi

# 5. Idempotent re-entry: the same sha already recorded for the same round is a no-op that
# preserves any challenger entries already appended to it -- and, per `supersedes`'s own contract
# above, leaves that entry's `supersedes` untouched too: that write only happens in step 6's
# append, which this branch exits before ever reaching. The same sha recorded under a different
# round is rejected -- a commit belongs to exactly one round.
# Normalized on both sides, like the ledger collision check above. Comparing raw values would not
# match an entry carrying an abbreviated sha against the full one resolved here, so the same commit
# would be appended a second time -- not the no-op this step promises, and the new entry would carry
# none of the challenger history the existing one has.
#
# EVERY matching entry, not `.[0]`. Normalization means two entries can name the same commit -- a
# short sha alongside a full one -- and taking the first match would make the answer depend on ARRAY
# ORDER: one order reports the commit as already recorded under an earlier round, the other reports
# a clean idempotent no-op while the file records the same commit twice and the other entry's
# challenger history goes unmentioned. A duplicate is not a state this script can resolve by
# picking one, so it says so.
matching=$(jq -c --arg s "${full_sha}" --argjson m "${extra_map}" \
  '[(.extra_commits // [])[] | select(($m[.sha] // .sha) == $s) | {sha, round, supersedes}]' \
  "${state_file}") \
  || fail "the extra_commits idempotence check could not be evaluated against the state file"
match_count=$(printf '%s' "${matching}" | jq 'length') \
  || fail "the extra_commits idempotence check produced a result that could not be counted"
[ "${match_count}" -gt 1 ] \
  && fail "sha ${full_sha} is recorded ${match_count} times in extra_commits (${matching}) -- rewrite those entries to one before re-running; whichever this call treated as the record would leave the others, and any challenger history on them, unaccounted for"
#
# WHETHER it matched is `match_count`, not whether a round could be read off the match. `// empty`
# would conflate the two: an entry whose `round` is absent or `null` -- neither of which step 0
# excludes, since it types the container and not its members -- gives an empty `existing_round`, the
# branch below would read that as "no entry for this sha", and the script would append a SECOND
# entry for a commit already recorded: the duplicate the check directly above refuses.
if [ "${match_count}" = "1" ]; then
  # The round is typed in JQ, on the JSON value, before the shell ever sees it -- the same rule the
  # payload's own `round` and `sha` checks follow, and for the same reason. `jq -r` STRINGIFIES:
  # an entry recorded as `round: "1"` reached a shell character test as `1`, passed it, compared
  # equal to the payload's numeric `1`, and this call reported a successful no-op. The named
  # round-filtered reads use `.round == $r`, which a string never satisfies, so the entry stays
  # invisible to the round it claims to belong to.
  printf '%s' "${matching}" | jq -e '.[0].round | type == "number" and . == floor and . > 0' >/dev/null 2>&1 \
    || fail "sha ${full_sha} is already recorded in extra_commits under a round that is not a positive integer number (got $(printf '%s' "${matching}" | jq -c '.[0].round')) -- rewrite that entry before re-running; this call cannot tell whether it is a resume of the same round or a different one"
  existing_round=$(printf '%s' "${matching}" | jq -r '.[0].round') \
    || fail "the extra_commits idempotence check could not be read"
  if [ "${existing_round}" = "${round}" ]; then
    # A non-null requested link has already passed strict resolution, exact-one target lookup,
    # same-round, and non-self validation above. Re-entry may confirm that immutable value, but may
    # never add or replace it. Compare normalized target identities so historical short/full forms
    # of the same link remain idempotent.
    if [ "${supersedes_json}" != "null" ]; then
      stored_supersedes=$(printf '%s' "${matching}" | jq -c '.[0].supersedes // null') \
        || fail "the stored supersedes value for sha ${full_sha} could not be read"
      normalized_stored=$(printf '%s' "${matching}" | jq -r --argjson m "${extra_map}" \
        '.[0].supersedes as $stored | if $stored == null then "null" else ($m[$stored] // $stored) end') \
        || fail "the stored supersedes value for sha ${full_sha} could not be normalized"
      if [ "${normalized_stored}" != "${supersedes_full}" ]; then
        fail "sha ${full_sha} is already recorded with stored supersedes ${stored_supersedes}, but re-entry requested ${supersedes_full} -- extra_commits entries are immutable; refusing to backfill or replace the link"
      fi
    fi
    echo "EXTRA_COMMIT_RECORDED sha=${full_sha} round=${round}"
    exit 0
  fi
  fail "sha ${full_sha} is already recorded in extra_commits under round ${existing_round}, cannot re-record under round ${round}"
fi

# 6. Append the new entry. `challenger` starts absent -- record-challenger.sh is the one that
# appends to it, same as it does for a ledger row. `supersedes` is assigned in a SECOND pipeline
# stage (`.extra_commits[-1].supersedes = $supersedes`) rather than folded into the object literal
# above, deliberately: an object-literal field is construction-only and mechanically unchecked (see
# references/writer-registry.md's header and scripts/tests/lib/writer_registry_check.py's module
# docstring), and `supersedes` is one of the fields that check DOES hold both directions
# accountable for -- so this write has to be the `.supersedes = ` shape the checker actually looks
# for, or a correct registry row naming this script as its writer would read as stale.
if ! updated=$(jq \
      --arg s "${full_sha}" --argjson r "${round}" --argjson reason "${reason_json}" \
      --argjson supersedes "${supersedes_json}" \
      --arg now "$(date -u +%Y-%m-%dT%H:%M:%SZ)" '
    .extra_commits = ((.extra_commits // []) + [{sha: $s, round: $r, reason: $reason}])
    | .extra_commits[-1].supersedes = $supersedes
    | .updated_at = $now' "${state_file}"); then
  fail "jq append of extra_commits entry failed"
fi

# 7. Validate the PRODUCED output before installing it -- same guard as step 0, run again on what
# this script is about to write. An errored or empty producer must never reach the destination.
printf '%s' "${updated}" | state_shape_ok - required optional \
  || fail "the update produced an invalid or empty state file -- refusing to install it (original left untouched)"

# 8. Atomic write, temp file alongside the state file.
tmp_state=$(mktemp "$(dirname "${state_file}")/.record-extra-commit.XXXXXX") || fail "failed to create a temp file next to the state file"
trap 'rm -f "${tmp_state}"' EXIT
printf '%s\n' "${updated}" > "${tmp_state}" || fail "failed to write the updated state file to the temp file"
mv "${tmp_state}" "${state_file}" || fail "failed to move updated state file into place"

echo "EXTRA_COMMIT_RECORDED sha=${full_sha} round=${round}"
