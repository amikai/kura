#!/usr/bin/env bash
#
# record-challenger.sh <repo-path> <state-file>   (challenger JSON array on stdin)
#
# Record challenger results; see SKILL.md Step 4 for the recording and rework contract.
#
# What this enforces (tested in tests/record-challenger.bats):
#   * `resolve_commit_object` normalizes commit IDs without accepting refs or tag objects.
#     Unresolved historical values stay raw.
#   * Neither-owner and both-owner matches fail: a verdict needs an unambiguous recorded owner.
#   * Duplicate normalized IDs fail before `from_entries` can discard an earlier verdict.
#   * `state_shape_ok` guards both input and installation. jq can iterate object values or
#     produce empty output successfully, so a successful jq exit alone cannot authorize a write.
#
# Legacy conversion is deliberately narrow:
#   * Only ledger strings become singleton arrays; absent/null values start empty.
#     Other scalar/object values must fail rather than discard existing evidence.
#   * `extra_commits` has no legacy scalar shape. Its null-only default must not use `//`,
#     which would silently replace false with an empty array.
# Honors GIT_BIN env override (default git) so tests can stub it.
#
# Output (one of, on stdout):
#   CHALLENGER_RECORDED entries=<n> rows=<n>
#   CHALLENGER_ERROR=<...>
#
# Exit: 0 on success, 2 on any validation or write failure.

set -uo pipefail

usage="usage: record-challenger.sh <repo-path> <state-file>  (challenger JSON array on stdin)"
repo_path="${1:?$usage}"
state_file="${2:?$usage}"

fail() {
  echo "CHALLENGER_ERROR=$1"
  exit 2
}

script_dir=$(cd "$(dirname "${BASH_SOURCE[0]}")" >/dev/null 2>&1 && pwd) \
  || fail "could not resolve this script's own directory to locate lib.sh"
# shellcheck source=lib.sh
. "${script_dir}/lib.sh" || fail "could not source lib.sh from ${script_dir}"

[ -f "${state_file}" ] || fail "state file not found: ${state_file}"

payload=$(cat)
[ -n "${payload}" ] || fail "no challenger JSON on stdin"

# 0. The state file must be a single JSON object with a ledger array, AND `extra_commits` (if
# present at all) must be an array. This script's own `.extra_commits[]` below is bare (no `?`)
# and only skips a `null` explicitly: a scalar still reaches it and fails loud ("jq append of
# challenger entries failed"), but a populated object is silently iterated to its own VALUES,
# dropping the keys -- that silent case is what this guard turns into a loud, accurate failure
# up front (see lib.sh's `state_shape_ok` header for the general two-axis behavior).
state_shape_ok "${state_file}" required optional \
  || fail "state file is not a single JSON object with a ledger array and, if present, an array-valued extra_commits: ${state_file}"

# 1. Shape validation. A malformed verdict is a protocol failure of the challenger dispatch, not
# something to record half of -- REFUTED without a failure_scenario is the case that matters, since
# the orchestrator's own rework has nothing to work from without it.
if ! elements=$(printf '%s' "${payload}" | jq -c 'if type != "array" then error("not a JSON array") else . end | .[]'); then
  fail "stdin is not a JSON array of challenger elements"
fi
[ -n "${elements}" ] || fail "challenger array is empty -- nothing to record"

while IFS= read -r el; do
  [ -z "${el}" ] && continue
  # `jq_nonempty_field`, not `jq -r … // empty` plus a shell `-n` test. `jq -r`
  # STRINGIFIES a non-string, so an object or an array reaches the shell as the two-character text
  # `{}` or `[]` and passes a check written to mean "a non-empty string".
  jq_nonempty_field "${el}" sha || fail "challenger element's 'sha' must be a non-empty string: ${el}"

  # The sha's TEXT form, anchored, the same check record-commits.sh carries and for
  # the same reason: this script's normalization map is keyed by newline-SPLIT text while
  # `norm_in(.sha)` looks the ORIGINAL JSON value up in it. What differs here is WHEN that gap
  # persists anything, and without this check:
  #   * ledger carries the clean sha, payload carries `<40-hex>\n` -- the lookup misses, the
  #     unmatched-sha check in step 3 fires, `CHALLENGER_ERROR`, state file untouched. Loud already.
  #   * ledger ALREADY carries `<40-hex>\n` (a damaged or hand-edited ledger)
  #     -- the two raw values match each other, so `CHALLENGER_RECORDED` is reported and
  #     `challenger[].commit` is persisted with the newline intact.
  # So this line is not closing a fresh corruption path; it is refusing to spread one that a
  # damaged ledger already has, which is the same job every other guard in this directory does.
  # `\z`, not `$`: jq's `$` matches before a trailing newline (measured), so the anchor that reads
  # as obviously correct is the one that would leave the defect in place.
  printf '%s' "${el}" | jq -e '.sha | test("^[0-9a-fA-F]{4,40}\\z")' >/dev/null 2>&1 \
    || fail "challenger element's 'sha' must be 4-40 hex characters and nothing else -- no surrounding whitespace, no trailing newline, no revision expression: ${el}"

  sha=$(printf '%s' "${el}" | jq -r '.sha')

  # `verdict` is matched in jq against the JSON value itself, not via a shell `case` on a `jq -r`
  # extraction. A `case` on the extraction is not a type/non-empty check: `jq -r` prints the raw
  # string and the command substitution that collects it strips ALL trailing newlines, so a verdict
  # of "CONFIRMED\n" arrives in the shell variable as plain "CONFIRMED" and matches the `case`'s
  # first arm -- while `--argjson payload` further down persists the verdict from the ORIGINAL
  # JSON, newline intact, so the ledger would end up with a `"CONFIRMED\n"` verdict the case had
  # supposedly ruled out. Comparing the JSON
  # value directly (`jq -e '.verdict == "CONFIRMED"'`) closes that gap: a trailing newline makes the
  # equality fail, so the element is rejected here instead of being silently persisted malformed.
  verdict_json=$(printf '%s' "${el}" | jq -c '.verdict // null') || fail "jq extraction of 'verdict' failed"
  if printf '%s' "${el}" | jq -e '.verdict == "CONFIRMED"' >/dev/null 2>&1; then
    verdict=CONFIRMED
  elif printf '%s' "${el}" | jq -e '.verdict == "REFUTED"' >/dev/null 2>&1; then
    verdict=REFUTED
  else
    fail "challenger element for ${sha} has verdict ${verdict_json}, expected CONFIRMED or REFUTED"
  fi
  case "${verdict}" in
    CONFIRMED)
      # Without a guard, `failure_scenario:{}` (or any other non-string) would exit 0 and be stored
      # verbatim -- byte-for-byte the same exposure the REFUTED arm below closes.
      # review-challenger.md's Final message contract says to omit `failure_scenario` or leave it
      # empty on CONFIRMED, so the legal set here is absent, `null`, or any string (including `""`),
      # not "non-empty" -- `jq_nonempty_field` would wrongly reject the contract-legal `""` and
      # absence.
      jq_absent_null_or_string_field "${el}" failure_scenario \
        || fail "CONFIRMED element for ${sha} has a non-string failure_scenario (review-challenger.md's Final message contract says to omit it or leave it empty on CONFIRMED)"
      ;;
    REFUTED)
      # `--argjson payload` below hands the append the RAW value, so an unguarded object here would
      # not merely be stringified into the ledger -- it would be stored as an actual JSON object.
      # SKILL.md Step 4's double-`REFUTED` pause reads every outstanding `failure_scenario` string
      # straight out of that persisted array to show the user, so an object there degrades the one
      # display that pause exists for.
      jq_nonempty_field "${el}" failure_scenario \
        || fail "REFUTED element for ${sha} has no failure_scenario, or one that is not a non-empty string (the rework would have nothing to work from, and Step 4's double-REFUTED pause nothing to show)"
      ;;
  esac

  # `notes` has the identical raw-persist exposure as CONFIRMED's `failure_scenario` above, on BOTH
  # verdicts, and is arguably the worse instance: unlike `failure_scenario` on CONFIRMED, `notes`
  # has a live reader -- loop-summarizer.md reads it as prose to assess behavior change. Same legal
  # set as above: absent, `null`, or a string of any length.
  jq_absent_null_or_string_field "${el}" notes \
    || fail "element for ${sha} has a non-string notes (must be omitted, null, or a string)"
done <<<"${elements}"

# 2. Normalize every incoming sha, and build the same mapping for the shas already in the ledger so
# the match below compares like with like regardless of how either side was recorded.
# Runs in this shell, not a subshell: fail() exits, and inside $( ) that would only end the
# subshell while the caller carried on with a half-built map.
NORMALIZED_JSON="{}"
normalize_into_map() {  # <newline-separated shas> <strict|soft>
  local input="$1" policy="${2:-strict}" s full entry pairs=""
  while IFS= read -r s; do
    [ -z "${s}" ] && continue
    if resolve_commit_object "${repo_path}" "${s}"; then
      full="${RESOLVED_SHA}"
    elif [ "${policy}" = "soft" ]; then
      full="${s}"
    else
      fail "cannot resolve sha '${s}' to a commit in ${repo_path}: ${OBJECT_ERROR}"
    fi
    # Each pair is JSON-ENCODED by jq, never hand-assembled as TSV. Nothing constrains what a
    # `.sha` string in the state file holds -- `state_shape_ok` types the containers, not the
    # fields on their entries -- so the TSV version made that a map injection: an entry recorded as
    # `"beefbe<TAB><the sha being challenged>"` produced a three-field line, `split("\t")` read it
    # as the mapping `beefbe -> <that sha>`, and a SEPARATE entry holding `beefbe` then normalized
    # onto the challenged commit -- one entry away from where the verdict belongs, reported as a
    # success. record-extra-commit.sh had the same defect and the same fix; this is its sibling.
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

# Reject duplicates after normalization: `from_entries` below keys the entries map on the
# normalized sha, so two payload elements for the same commit (whether given as identical shas or
# as a short/full-sha pair that normalize to the same 40-char value) would silently collapse to
# whichever one is last, while `entries_n` below still reports the pre-collapse count -- a
# CONFIRMED/REFUTED pair on one commit would then lose one verdict and still print success.
dupes=$(printf '%s' "${payload}" | jq -r --argjson inmap "${incoming_map}" '[ .[] | ($inmap[.sha] // .sha) ] | group_by(.) | map(select(length > 1) | .[0]) | join(" ")')
[ -z "${dupes}" ] || fail "challenger returned more than one element for the same commit (normalized): ${dupes} -- from_entries would keep only the last verdict while entries= still reported the original count"

# The ledger's own shas, and extra_commits' own shas, are soft: either may reference a commit this
# checkout can no longer resolve (a rebase elsewhere, gc), and that must not block recording an
# unrelated sha's verdict.
ledger_shas=$(jq -r '[.ledger[]? | (.commits // [])[]?] | .[]' "${state_file}")
if [ -n "${ledger_shas}" ]; then
  normalize_into_map "${ledger_shas}" soft || exit 2
  ledger_map="${NORMALIZED_JSON}"
else
  ledger_map="{}"
fi

extra_shas=$(jq -r '[(.extra_commits // [])[]? | .sha] | .[]' "${state_file}")
if [ -n "${extra_shas}" ]; then
  normalize_into_map "${extra_shas}" soft || exit 2
  extra_map="${NORMALIZED_JSON}"
else
  extra_map="{}"
fi

# 3. Every incoming sha must match a ledger row's commits, or an extra_commits entry, but never
# both -- record-extra-commit.sh refuses to record a sha already listed on a ledger row (the same
# rule stated in the other direction), so a sha matching both here means that guard was
# bypassed and the state file already disagrees with itself about what the commit is.
if ! match_info=$(printf '%s' "${payload}" | jq -c --argjson inmap "${incoming_map}" --argjson ledmap "${ledger_map}" \
      --argjson extramap "${extra_map}" --slurpfile st "${state_file}" '
    def norm_in(s): ($inmap[s] // s);
    def norm_led(s): ($ledmap[s] // s);
    def norm_extra(s): ($extramap[s] // s);
    ( [ $st[0].ledger[]? | [ (.commits // [])[]? ] | map(norm_led(.)) ] | add // [] ) as $ledger_all
    | ( [ ($st[0].extra_commits // [])[]? | norm_extra(.sha) ] ) as $extra_all
    # Bind the sha before the pipe: inside `$arr | index(.)` the `.` would already be $arr itself,
    # so the test would compare the array against itself and never report anything.
    | [ .[] | (norm_in(.sha)) as $s
        | { sha: $s,
            in_ledger: (($ledger_all | index($s)) != null),
            in_extra: (($extra_all | index($s)) != null),
            extra_count: ([ $extra_all[] | select(. == $s) ] | length) } ]'); then
  fail "jq check for matched shas failed"
fi

both=$(printf '%s' "${match_info}" | jq -r '[.[] | select(.in_ledger and .in_extra) | .sha] | unique | join(" ")')
[ -z "${both}" ] || fail "these sha(s) match both a ledger row's commits and an extra_commits entry, which must never happen: ${both}"

unmatched=$(printf '%s' "${match_info}" | jq -r '[.[] | select((.in_ledger or .in_extra) | not) | .sha] | unique | join(" ")')
[ -z "${unmatched}" ] || fail "no ledger row or extra_commits entry lists these challenged sha(s), so nothing would be recorded: ${unmatched}"

# ...and it must match at most ONE `extra_commits` entry. Normalization is what makes two entries
# able to name one commit -- a short sha recorded before record-extra-commit.sh normalized them,
# alongside a later full one -- and the append below walks every entry, so one challenger verdict
# would be written onto both, each carrying its own round and reason. A challenger verified one
# claim, not two; record-extra-commit.sh refuses to READ such a state file for the same reason, and
# this refuses to write into it rather than spreading a verdict across entries nobody challenged.
dup_extra=$(printf '%s' "${match_info}" | jq -r '[.[] | select(.extra_count > 1) | .sha] | unique | join(" ")')
[ -z "${dup_extra}" ] || fail "these challenged sha(s) match more than one extra_commits entry, so a single verdict would be recorded against several: ${dup_extra} -- rewrite those entries to one before re-running"

# 4. Append. Matching is on normalized values; the entry itself always records the normalized sha.
if ! updated=$(jq \
      --argjson payload "$(printf '%s' "${payload}")" \
      --argjson inmap "${incoming_map}" \
      --argjson ledmap "${ledger_map}" \
      --argjson extramap "${extra_map}" '
    def norm_in(s): ($inmap[s] // s);
    def norm_led(s): ($ledmap[s] // s);
    def norm_extra(s): ($extramap[s] // s);
    # normalized sha -> the entry to append for it
    ($payload | map({key: norm_in(.sha),
                     value: {commit: norm_in(.sha), verdict: .verdict,
                             failure_scenario: (.failure_scenario // null),
                             notes: (.notes // null)}}) | from_entries) as $entries
    | .ledger = [ .ledger[]? |
        ( [ (.commits // [])[]? ] | map(norm_led(.)) ) as $rowshas
        | ( [ $entries | to_entries[] | select(.key as $k | $rowshas | index($k)) | .value ] ) as $add
        | if ($add | length) == 0 then .
          else
            # A legacy STRING challenger value becomes a one-entry array before appending. Absent
            # and `null` start from `[]`, which is the normal case. EVERYTHING ELSE -- a number, a
            # boolean, an object -- passes through untouched, so `index` errors on it and the write
            # fails loud, exactly as the `extra_commits` branch below already behaves.
            #
            # Defaulting those three to `[]` as well would be an argument about who WROTE the value,
            # not about what happens when one is there: `state_shape_ok` types the
            # ledger container and never the fields on a row, so the value reaches here and is
            # replaced at exit 0 with the success line still printed. Silent loss, in the writer
            # whose siblings all refuse to rebuild what they cannot read.
            ( if (.challenger | type) == "string"
              then [{commit: null, verdict: .challenger, failure_scenario: null, notes: null}]
              elif .challenger == null then []
              else .challenger end ) as $have
            # An entry already recorded is not appended again -- identity is STRUCTURAL, not
            # textual: `index` compares values, so key order is irrelevant, and each optional field
            # was filled with `null` above, so absent and explicit `null` are the same entry. This
            # script
            # is re-run on resume like every other writer here, and appending on each run would turn
            # one REFUTED into two, which is what the double-REFUTED pause in Step 4 counts.
            # Identity is the WHOLE entry, so a different verdict, failure scenario or note for the
            # same commit still appends and history is preserved. Two independent passes producing
            # the same values are indistinguishable from a resume and are treated as one; that
            # is the trade, and it favours the failure that actually happens.
            # Compared against a NORMALIZED view of what is already there, not the raw array. The
            # entries being added always carry `failure_scenario` and `notes`, filled with `null`
            # when absent; an entry that lacks those keys would match nothing under a raw `index`,
            # and a second copy of the same verdict would be appended. On a REFUTED that is a false
            # double-REFUTED, which is precisely the pause this dedup exists to keep honest. The
            # normalized view is for the COMPARISON only;
            # `$have` itself is what gets written, so an old entry is never silently rewritten.
            | ( $have | map(if type == "object"
                            then {commit: (.commit // null), verdict: .verdict,
                                  failure_scenario: (.failure_scenario // null),
                                  notes: (.notes // null)}
                            else . end) ) as $have_norm
            | .challenger = ( $have + [ $add[] | select( . as $a | $have_norm | index($a) | not ) ] )
          end ]
    | if .extra_commits == null then .
      else
        .extra_commits = [ .extra_commits[] |
          ( norm_extra(.sha) ) as $esha
          | ( $entries[$esha] ) as $one
          # `if .challenger == null` -- NOT `// []`, which also swallows `false`: jq treats false
          # and null alike there, so `challenger: false` would be replaced with a fresh array and
          # the write would succeed at exit 0, discarding it. Silent loss inside the branch whose
          # whole justification is being loud. Absent and null default to `[]` (the normal case);
          # every other value passes through untouched so `index` errors on it.
          | (if .challenger == null then [] else .challenger end) as $have
          # Same normalization as the ledger branch above, and for the same reason: an entry that
          # lacks the optional keys does not equal the one being added, so an idempotent re-run
          # would append a duplicate here too.
          | ( $have | map(if type == "object"
                          then {commit: (.commit // null), verdict: .verdict,
                                failure_scenario: (.failure_scenario // null),
                                notes: (.notes // null)}
                          else . end) ) as $have_norm
          | if ($one == null) or ($have_norm | index($one)) then .
            else . + {challenger: ($have + [$one])} end ]
      end' "${state_file}"); then
  fail "jq append of challenger entries failed"
fi

# 5. Atomic write, temp file alongside the state file (mv is only an atomic rename within one
# filesystem, and TMPDIR is often a separate mount).
entries_n=$(printf '%s' "${payload}" | jq 'length')
rows_n=$(printf '%s' "${updated}" | jq --argjson inmap "${incoming_map}" --argjson ledmap "${ledger_map}" '
    def norm_led(s): ($ledmap[s] // s);
    [ .ledger[]? | select( [ (.commits // [])[]? ] | map(norm_led(.)) as $rs
        | ($inmap | to_entries | any(.value as $v | $rs | index($v))) ) ] | length')

tmp_state=$(mktemp "$(dirname "${state_file}")/.record-challenger.XXXXXX")
trap 'rm -f "${tmp_state}"' EXIT
if printf '%s\n' "${updated}" | jq --arg now "$(date -u +%Y-%m-%dT%H:%M:%SZ)" '.updated_at = $now' > "${tmp_state}"; then
  # Validate the PRODUCED temp before installing it -- the same predicate step 0 ran on the original,
  # so the pair cannot drift. The `if` above is not this check: jq exits 0 on EMPTY input and writes
  # nothing, so an `updated` that arrived here empty would take the success branch and `mv` a 0-byte
  # file over the state file. That is the mechanism which truncates this loop's own state file
  # (see references/incidents.md, rule 2). Nothing produces an empty `updated`
  # -- step 4's jq is itself guarded and cannot emit nothing from a valid object -- so this is
  # defense in depth on the last unguarded install in the script, not a reachable bug being closed.
  state_shape_ok "${tmp_state}" required optional \
    || fail "the update produced an invalid or empty state file -- refusing to install it (original left untouched)"
  mv "${tmp_state}" "${state_file}" || fail "failed to move updated state file into place"
else
  fail "failed to write updated state file"
fi

echo "CHALLENGER_RECORDED entries=${entries_n} rows=${rows_n}"
