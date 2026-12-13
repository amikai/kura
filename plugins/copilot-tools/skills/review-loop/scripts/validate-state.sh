#!/usr/bin/env bash
#
# validate-state.sh <state-file> [repo-path]
#
# Validates a review-loop state file against references/state.schema.json's shape AND against the
# cross-field invariants a JSON Schema cannot express on its own -- ledger/extra_commits sha
# disjointness in BOTH directions, the extra_commits supersedes graph's exact-one,
# distinct, same-round, earlier-target contract, per-round row consistency, and `phase` being one
# of the documented values. Read-only: this script never writes the state file.
#
# Why the schema checks are hand-rolled in jq rather than run through a JSON Schema validator.
# This repo's four required external commands are `gh`, `git`, `jq`, `python3` (see the plugin
# README's compatibility section) -- none of them is a JSON Schema evaluator, and this loop's other
# scripts already commit to "no dependency beyond jq and bash" for their own validation (lib.sh's
# state_shape_ok, seed-round.sh's Validation 1, etc.). Adding an `ajv`/`jsonschema`-shaped
# dependency here would make this the one script in the set that cannot run in the same environment
# as the other nineteen. So this script reimplements the schema's required/type/enum/pattern
# constraints as jq predicates -- kept in the two files by hand, the same trade every other
# hand-maintained contract in this loop already makes (see role-boundary-contract.bats' own header
# on prose-vs-code drift) -- rather than parsing state.schema.json generically at runtime.
#
# READ THAT AS A HAND-MAINTAINED SUBSET, NOT AN EVALUATOR. The two artifacts can drift, and a green
# run here is not proof that state.schema.json would accept the file: it is proof that the
# predicates written below accept it. A field added to the schema with no matching predicate added
# here is silently unchecked. What IS covered, as of this writing: the schema's
# `additionalProperties: false` containers, each with its own key whitelist -- the top level
# (TOP_KEYS), ledger rows (LEDGER_KEYS), extra_commits entries (EXTRA_COMMIT_KEYS), processed_reviews entries (PROC_KEYS), and challenger entries in both containers (CHALLENGER_KEYS) -- plus
# `ledgerRow.issue_draft`, checked inline where that field is validated. Then
# the enum fields, the sha patterns, the integer bounds, the per-verdict exclusivity rules, the
# cross-field invariants listed below, and the type of every field whose wrong type would otherwise
# abort the jq program. What is NOT covered is listed under "What this does NOT check".
#
# ONE PROPERTY AT EVERY NESTING LEVEL, AND WHY THERE IS A TEST RATHER THAN A PARAGRAPH. No CONTENT
# of a state file may ever produce exit 2 -- a schema-invalid value is exit 1 with every violation
# listed. The guard is per level: the safe per-array locals cover a wrong-typed CONTAINER,
# `as_array` a wrong-typed NESTED ARRAY, `is_object` a non-object ITEM, and `joined_values` a value
# reaching a violation MESSAGE. A point patch at the known sites does not hold the class, so the
# guarantee is enumerated mechanically instead of maintained by memory:
# `scripts/tests/lib/no_unguarded_value_join.py` reads this heredoc and rejects any `join(` on a
# state-derived value that does not route through `joined_values`, and the bats suite plants each
# hostile value TWICE per container -- the multiplicity axis that a (container x value-shape)
# enumeration alone misses, and the `join` sites sit on it. If you find another nested level, add
# it to those tests, not to this comment.
#
# When you add a closed container to the schema, add its whitelist here in the same change. This
# list covers only the containers named in it; compare against the schema's
# `additionalProperties: false` containers rather than trusting it to be exhaustive.
#
# What this checks, roughly in the schema's own field order:
#   * Root shape: exactly one JSON document, and it is an object (lib.sh's state_shape_ok -- the
#     same guard every other bundled writer uses, so a state file this script accepts is one every
#     other script in the set can at least open too).
#   * Required top-level fields present with the right type: schema (== 4), canonical github.com
#     owner/repo path segments, pr (positive integer), baseline (non-negative integer -- close-round-metrics.sh
#     hard-fails without it), round (positive integer), phase (one of the documented values --
#     watching, review-received, quiet, error, fixed, round-closed, ci-failed; the retired
#     ledger-challenger value SKIPPED is deliberately not a legal `phase` value at all and is never
#     confused with it here).
#   * Every array-valued top-level field, when present, actually is an array (ledger, extra_commits,
#     processed_reviews, push_stack) -- a scalar/object/null under
#     any of these silently reads as zero items under a bare `[]?` everywhere else in this loop, so
#     failing loud here is the whole point.
#   * Every ledger row: required comment_id/round/source/verdict, `source`/`verdict` enums, the
#     followup exactly-one-of(issue_draft, issue_reuse_url) rule, commits/challenger sha shape,
#     challenger verdict in {CONFIRMED, REFUTED} (SKIPPED refused, same reasoning as `phase`).
#   * Every extra_commits entry: required sha/round/reason, sha is a full 40-char hex sha, round is
#     a positive integer.
#   * Cross-field invariants no single field's type can express:
#       - ledger/extra_commits sha disjointness, checked as one set-intersection test that catches
#         a collision from EITHER direction (record-extra-commit.sh refuses only the
#         extra-commits-written-second order; a state file that reaches the collision by having
#         record-commits.sh write the ledger side second is caught only because this test is
#         symmetric by construction).
#       - every non-null extra_commits.supersedes prefix-matches exactly one distinct target in the
#         same round, and that target appears earlier in the array. This checkout-free ordering
#         rejects reverse links and makes self/multi-node cycles impossible while allowing forks.
#       - resolved ledger commit sequences are ancestor-before-descendant, so their last element is
#         the current attempt even when an earlier commit was recorded later by resume backfill.
#       - per-round row consistency: no ledger row, extra_commits entry, or processed_reviews entry
#         names a round greater than the state file's own current `round` (a row cannot belong to a
#         round that has not started yet), no duplicate `round` value across processed_reviews
#         entries, and no duplicate comment_id across ledger rows.
#       - `phase` is one of the documented values -- restated here as a cross-field-style
#         invariant check (not merely a type/enum check) because it is verified independently of
#         where the state file came from, the same "two scripts, one writing and one refusing to
#         proceed on a wrong value" split close-phase.sh's own header describes for its writer/
#         reader pair.
#
# What this does NOT check: timestamp FORMAT validity for `updated_at` -- it is
# checked to BE a string, which the earlier wording presupposed without implementing; `run_id`'s
# integer-or-string union, deliberately tolerated because record-monitor-conclusion.sh writes an
# integer; the string-vs-integer union on `comment_id` (both are legal, and the duplicate check
# below deliberately compares them as strings); `rationale`/`fix_hint`/`reply_draft`/
# `external_action` beyond their presence rules -- their CONTENT is analyst-authored prose this
# script has no way to judge. Commit ordering is checked only when the optional repo path is passed;
# a checkout-free call never inherits the caller's cwd. A row containing any unresolvable sha keeps
# only its checkout-free validations because this script cannot establish that row's ancestry.
#
# Output (one of, on stdout):
#   STATE_VALID schema=<n>
#   STATE_INVALID detail=<violation 1>      (CR/LF inside a violation is collapsed to a space,
#                                          so a state value cannot split one violation across lines)
#   STATE_INVALID detail=<violation 2>
#   ...                                  (one line per violation, all printed before exiting)
#   STATE_INCOMPATIBLE schema=<other integer> expected=4 action=delete-state-and-re-enter
#   VALIDATE_ERROR=<detail>
#
# Exit: 0 on STATE_VALID. 1 on STATE_INVALID (the file parses and is a single JSON object, but
# violates schema 4 or a cross-field invariant -- a DATA problem). 2 on VALIDATE_ERROR (this
# script could not even attempt validation -- an OPERATIONAL problem: missing file, missing jq, a
# file that is not parseable as a single JSON object at all, no <state-file> argument or an empty one). The two non-zero codes are kept
# distinct on purpose: 1 says "here is what is wrong with your state file", 2 says "I could not read
# your state file well enough to tell you that" -- collapsing them would make a caller's retry logic
# (re-run vs. fix-the-data) guess which case it hit from prose alone. Never exit 0 on an empty,
# missing, or unreadable file -- the shape that lets a 0-byte temp file install as this loop's own
# real state file (see references/incidents.md, rule 2). Exit 3 is reserved for readable state
# with any other integer schema, whose supported recovery is deleting the live state and re-entering
# the loop.

set -uo pipefail

usage="usage: validate-state.sh <state-file> [repo-path]"
GIT="${GIT_BIN:-git}"

# `fail` is defined BEFORE the argument check, deliberately, and the ordering is the whole point.
# `state_file="${1:?$usage}"` ahead of it exits 1 with a raw bash diagnostic on stderr -- none of
# this script's four documented output shapes, and worse, 1 is this script's own STATE_INVALID
# code, so a caller following the documented retry split reads "you gave me no file" as "your file
# has a data problem" and goes off to fix a file it was never handed. `${1:?}` fires on an empty
# string too, which is the realistic trigger: a caller expanding an unset state-file variable.
fail() {
  echo "VALIDATE_ERROR=$1"
  exit 2
}

[ "$#" -ge 1 ] && [ "$#" -le 2 ] || fail "${usage}"
state_file="$1"
repo_path="${2:-}"
[ -n "${state_file}" ] || fail "${usage} -- the state-file argument is empty"

command -v jq >/dev/null 2>&1 || fail "jq is not installed or not on PATH -- this script has no fallback path without it"
if [ -n "${repo_path}" ]; then
  [ -d "${repo_path}" ] || fail "repo path is not a directory: ${repo_path}"
  repo_path=$(cd -P -- "${repo_path}" 2>/dev/null && pwd -P) \
    || fail "could not resolve repo path: ${repo_path}"
  "${GIT}" -C "${repo_path}" rev-parse --git-dir >/dev/null 2>&1 \
    || fail "repo path is not a git checkout: ${repo_path}"
fi

script_dir=$(cd "$(dirname "${BASH_SOURCE[0]}")" >/dev/null 2>&1 && pwd) \
  || fail "could not resolve this script's own directory to locate lib.sh"
# shellcheck source=lib.sh
. "${script_dir}/lib.sh" || fail "could not source lib.sh from ${script_dir}"

[ -f "${state_file}" ] || fail "state file not found: ${state_file}"
[ -r "${state_file}" ] || fail "state file not readable: ${state_file}"

# Root shape only, here -- lib.sh's own field-mode checks are `required`/`optional`/`false`, but
# this script's whole job is to say WHICH array-typed field (if any) is wrong, not merely to refuse
# the file outright the way a writer legitimately does. So every array-typed field below is instead
# asserted individually in the main jq program, each producing its OWN STATE_INVALID line -- a
# non-array `ledger` and a non-array `extra_commits` on the same file are two separate lines here,
# not one refusal that reports only the first.
state_shape_ok "${state_file}" \
  || fail "state file is not a single JSON object: ${state_file} -- an empty file, a JSON null root, a non-object root (array/string/number/bool), two or more concatenated JSON documents, or unparseable content. This script cannot attempt schema validation against a file it cannot read as one object; pause and dump it (SKILL.md's promise boundary)"

if jq -e '.schema | (type == "number" and . != 4 and . == floor)' "${state_file}" >/dev/null 2>&1; then
  echo "STATE_INCOMPATIBLE schema=$(jq -r '.schema' "${state_file}") expected=4 action=delete-state-and-re-enter"
  exit 3
fi

# The whole validation program in one jq pass, so every violation is collected and reported
# together rather than stopping at the first (matching this script's own "print every violation"
# output contract). Emits a JSON array of violation-message strings; an empty array means valid.
#
# `def` helpers mirror lib.sh's own style (nonempty/absent_null_or_string) -- local to this filter,
# not shared via lib.sh, since lib.sh's helpers are payload-shape predicates for the WRITER scripts'
# own narrow inputs, not a general schema-walking toolkit.
read -r -d '' JQ_PROGRAM <<'JQ' || true
# `\z`, never `$`. In jq's Oniguruma `$` matches before a trailing newline, so `<40hex>\n` passed
# every one of these as valid and was never reported -- the same value class the output boundary
# below sanitizes, one level earlier and with worse consequences. record-challenger.sh:135 already
# uses `\z` for exactly this reason, because a newline-bearing sha causes a spurious PUSH_FAILED
# with `$`. Do not "simplify" these back to `$`.
def is_sha40: (type == "string") and test("^[0-9a-f]{40}\\z");
def is_sha_short: (type == "string") and test("^[0-9a-f]{4,40}\\z");
def is_nonempty_string: (type == "string") and (length > 0);
def is_pos_int: (type == "number") and (. == floor) and (. > 0);
def is_nonneg_int: (type == "number") and (. == floor) and (. >= 0);
def is_canonical_real_id: is_pos_int or ((type == "string") and test("^[1-9][0-9]*\\z"));
def is_ci_id: (type == "string") and test("^ci-check-[1-9][0-9]*\\z");
def is_github_owner: (type == "string") and (length <= 39)
  and test("^[A-Za-z0-9]([A-Za-z0-9-]{0,37}[A-Za-z0-9])?\\z") and (contains("--") | not);
def is_github_repo: (type == "string") and (length <= 100)
  and test("^[A-Za-z0-9_.-]+\\z") and test("[A-Za-z0-9_-]");
def is_leap_year($y): (($y % 4) == 0) and ((($y % 100) != 0) or (($y % 400) == 0));
def days_in_month($y; $m):
  if ([1,3,5,7,8,10,12] | index($m)) != null then 31
  elif ([4,6,9,11] | index($m)) != null then 30
  elif $m == 2 then (if is_leap_year($y) then 29 else 28 end)
  else 0 end;
def is_canonical_utc:
  if type != "string" then false else
    ((try capture("^(?<year>[0-9]{4})-(?<month>0[1-9]|1[0-2])-(?<day>[0-2][0-9]|3[01])T(?:[01][0-9]|2[0-3]):[0-5][0-9]:[0-5][0-9]Z\\z") catch null) // null) as $p
    | if ($p | type) != "object" then false else
        ($p.year | tonumber) as $year
        | ($p.month | tonumber) as $month
        | ($p.day | tonumber) as $day
        | ($day >= 1 and $day <= days_in_month($year; $month))
      end
  end;
def is_canonical_issue_url($state):
  if ($state.owner? | is_github_owner) and ($state.repo? | is_github_repo) and (type == "string")
  then ("https://github.com/" + $state.owner + "/" + $state.repo + "/issues/") as $prefix
    | startswith($prefix) and (ltrimstr($prefix) | test("^[1-9][0-9]*\\z"))
  else false end;
def is_bool: (type == "boolean");
# The nested-array twin of the safe per-array locals below. Same hazard, one level down: a ledger
# row whose `commits` is a STRING makes `to_entries[]` error jq out with "has no keys", which
# replaces every other violation in the file with a bare VALIDATE_ERROR -- and, worse, reports a
# pure DATA problem under the exit code this script reserves for "could not attempt validation".
# Every nested iteration reads through this, and pairs it with an explicit wrong-type violation so
# the bad value is still named rather than silently skipped.
def as_array: if type == "array" then . else [] end;
# Two predicates, deliberately, because the row fields do NOT agree on whether null is legal.
# `commits` and `challenger` are bare `array` in the schema and no writer ever writes null to
# them, so an explicit null there is a real violation. `evidence` is written as an explicit null
# by seed-round.sh on every row that has none, so it stays null-tolerant -- tightening it would
# make every state file this loop actually produces STATE_INVALID.
def is_array_when_present: (type == "array");
# The item-level twin of `as_array`, one level further out. A container being an array does not make
# its ITEMS objects: `[1]`, `["x"]`, `[null]` and `[[]]` all reach the per-item blocks below, where
# `$e | keys` or `$e.field` errors jq out entirely -- reporting a pure schema violation under exit 2
# VALIDATE_ERROR (the code reserved for "could not attempt validation") and discarding every other
# violation in the file. Same hazard `as_array` closes for nested arrays; every item loop emits a
# type violation for a non-object and gates its field access behind `select(is_object)`.
def is_object: (type == "object");
# The FOURTH level of the hazard the three paragraphs above document, and the one they kept missing.
# `as_array` and `is_object` stop a bad value reaching an ITERATION; this stops one reaching a
# MESSAGE. `join` throws on a non-string, so a state value of unexpected type that has already been
# reported as a violation aborts the collector while building the text that reports it -- turning a
# DATA problem into exit 2 and discarding every other violation, which is the same inversion the
# other three guards exist to prevent. Every violation message that interpolates state-derived
# values routes through this, including the sites that were already individually correct: the point
# is that no site needs its own reasoning about whether its values happen to be strings.
# Deliberately applied at the MESSAGE boundary, never earlier -- see the `comment_id` duplicate
# check, whose pre-`group_by` coercion is a semantic decision about an integer-or-string union and
# must not be generalised to fields the schema types as string-only.
# The one place the literal `join(` appears in this whole program, which is what makes the static
# check a token count rather than a heuristic. Deciding per site whether a join is safe is forgeable
# (a second join on a vocabulary line, a join under a `($x | keys)` line), and a regex over source
# text cannot answer a type question. So the invariant is structural: `join(` occurs exactly once,
# here, and every call site goes through this name.
def joined_values: (map(tostring) | join(", "));
# challengerEntry.commit: null is legal only on a migrated legacy scalar; otherwise 4-40 hex.
def is_commit_ref: (. == null) or ((type == "string") and test("^[0-9a-f]{4,40}\\z"));
def is_array_or_null: (. == null) or (type == "array");
# Prefix-aware identity used only for cross-entry graph checks. No Git lookup is available here;
# either side may be a historical abbreviation, so exact-one textual prefix matching is the
# fail-loud boundary.
def same_ref($a; $b):
  ($a | type) == "string" and ($b | type) == "string"
  and ($a | length) > 0 and ($b | length) > 0
  and (($a | startswith($b)) or ($b | startswith($a)));

def PHASES: ["watching", "review-received", "quiet", "error", "fixed", "round-closed", "ci-failed"];
def SOURCES: ["copilot", "ghas", "ci"];
def VERDICTS: ["accept", "refine", "push-back", "defer", "followup", "external-fix", "ci-fix"];
def CHALLENGER_VERDICTS: ["CONFIRMED", "REFUTED"];
def TOP_KEYS: ["schema","owner","repo","pr","baseline","round","processed_reviews","head_sha",
               "phase","error_detail","loop_start_head","session_head","run_id",
               "push_base","push_stack","ledger","extra_commits",
               "round_cap","no_progress_limit","no_progress_streak","no_progress_scored_round",
               "updated_at"];
def ISSUE_DRAFT_KEYS: ["title","body"];
# Mirrors `$defs.ledgerRow.properties` / `$defs.extraCommitEntry.properties` in
# references/state.schema.json, both of which are `additionalProperties: false`.
def LEDGER_KEYS: ["challenger","comment_id","commits","evidence","external_action",
                  "external_ref","fix_hint","issue_draft","issue_reuse_url","issue_url",
                  "rationale","reply_draft","reply_posted","resolved","review_id",
                  "risk_override","round","source","user_decision","verdict"];
def EXTRA_COMMIT_KEYS: ["challenger","reason","round","sha","supersedes"];
def PROC_KEYS: ["comments_per_review","contract_line_delta","new_comment_count","reemit_count","review_ids","round"];
def CHALLENGER_KEYS: ["commit","failure_scenario","notes","verdict"];

. as $s
# Safe per-array locals: the actual value when it is genuinely an array, otherwise `[]`. Every
# item-level check below (ledger rows, extra_commits entries, etc.) reads through one of these
# rather than through `($s.<field> // [])` directly -- a state file whose `ledger` is a STRING or
# OBJECT still has its wrong-type violation reported once, by the top-level type check above/below,
# but must not also crash this whole jq program: `("not-an-array" | to_entries)` and
# `({} | to_entries)`'s sibling operations error jq out entirely ("has no keys" / "Cannot iterate"),
# which would replace every other violation this file has with none at all -- the single worst
# outcome a multi-violation collector can produce, silently downgrading a loud STATE_INVALID list to
# a bare VALIDATE_ERROR that names only the first thing jq tripped over.
| (if ($s.ledger? | type) == "array" then $s.ledger else [] end) as $ledger
| (if ($s.extra_commits? | type) == "array" then $s.extra_commits else [] end) as $extra
| (if ($s.processed_reviews? | type) == "array" then $s.processed_reviews else [] end) as $proc
| (if ($s.push_stack? | type) == "array" then $s.push_stack else [] end) as $pushstack
| ([

    # -- unknown top-level keys --------------------------------------------------------------
    ( ($s | keys) - TOP_KEYS
      | if length > 0 then "unknown top-level field(s): " + joined_values else empty end ),

    # -- required top-level fields ------------------------------------------------------------
    (if ($s.schema? // null) != 4 then "top-level `schema` must be exactly 4, got: " + ($s.schema? | tostring) else empty end),
    (if (($s.owner? // null) | is_github_owner) then empty else "top-level `owner` must be a canonical GitHub path segment" end),
    (if (($s.repo? // null) | is_github_repo) then empty else "top-level `repo` must be a canonical GitHub path segment" end),
    (if (($s.pr? // null) | is_pos_int) then empty else "top-level `pr` must be a positive integer" end),
    (if (($s.baseline? // null) | is_nonneg_int) then empty else "top-level `baseline` must be a non-negative integer -- close-round-metrics.sh hard-fails without it and all three round-zero paths write it, so the schema listing it as optional authorised a state no path produces and no round can close" end),
    (if (($s.round? // null) | is_pos_int) then empty else "top-level `round` must be a positive integer" end),
    (if (($s.phase? // null) as $p | ($p | type) == "string" and (PHASES | index($p)) != null)
      then empty
      else "top-level `phase` must be one of " + (PHASES | joined_values) + ", got: " + ($s.phase? | tostring) end),
    # -- optional top-level scalars, when present -------------------------------------------
    # `head_sha` and `push_base` keep their `!= null` skip because the schema really does type them
    # `["string","null"]` -- absent before this loop's first push. The two below them do NOT: the
    # schema types them non-nullable, so an explicit null there is a violation, and skipping it was
    # how `loop_start_head: null` read as STATE_VALID.
    (if ($s | has("head_sha")) and ($s.head_sha != null) and (($s.head_sha | is_sha40) | not)
      then "top-level `head_sha`, when present and non-null, must be a 40-char hex sha" else empty end),
    (if ($s | has("loop_start_head")) and (($s.loop_start_head | is_sha40) | not)
      then "top-level `loop_start_head`, when present, must be a 40-char hex sha" else empty end),
    (if ($s | has("session_head")) and (($s.session_head | is_sha40) | not)
      then "top-level `session_head`, when present, must be a 40-char hex sha" else empty end),
    (if ($s | has("push_base")) and ($s.push_base != null) and (($s.push_base | is_sha40) | not)
      then "top-level `push_base`, when present and non-null, must be a 40-char hex sha" else empty end),
    # The four that had no type check at all, so `updated_at: 7` read as STATE_VALID while the
    # header claimed timestamps get at least an is-this-a-string check. `run_id` tolerates an
    # integer as well as a string because record-monitor-conclusion.sh writes it as an integer --
    # a live state file carries `run_id: 30754319423` as a JSON number while the fixtures
    # use the string form. The schema declares both to match the writer; enforcing a string-only
    # declaration here would make this validator reject the state of the very loop running it.
    (if ($s | has("error_detail")) and ($s.error_detail != null) and (($s.error_detail | type) != "string")
      then "top-level `error_detail`, when present and non-null, must be a string (got " + ($s.error_detail | type) + ")" else empty end),
    (if ($s | has("run_id")) and ($s.run_id != null) and ((($s.run_id | type) == "string") or ($s.run_id | is_pos_int) | not)
      then "top-level `run_id`, when present and non-null, must be a string or a positive integer (got " + ($s.run_id | type) + ")" else empty end),
    (if ($s | has("updated_at")) and (($s.updated_at | type) != "string")
      then "top-level `updated_at`, when present, must be a string (got " + ($s.updated_at | type) + ")" else empty end),

    # terminate-gate.sh's four persisted-policy fields (plain mode only writes them; --deep never
    # does -- see references/writer-registry.md). Accepting the KEY without checking the VALUE
    # would let a corrupt persisted value pass silently, which is the failure class this whole
    # script exists to catch.
    (if ($s | has("round_cap")) and (($s.round_cap | is_pos_int) | not)
      then "top-level `round_cap`, when present, must be a positive integer, got: " + ($s.round_cap | tostring) else empty end),
    (if ($s | has("no_progress_limit")) and (($s.no_progress_limit | is_pos_int) | not)
      then "top-level `no_progress_limit`, when present, must be a positive integer, got: " + ($s.no_progress_limit | tostring) else empty end),
    (if ($s | has("no_progress_streak")) and (($s.no_progress_streak | is_nonneg_int) | not)
      then "top-level `no_progress_streak`, when present, must be a non-negative integer, got: " + ($s.no_progress_streak | tostring) else empty end),
    (if ($s | has("no_progress_scored_round")) and (($s.no_progress_scored_round | is_nonneg_int) | not)
      then "top-level `no_progress_scored_round`, when present, must be a non-negative integer, got: " + ($s.no_progress_scored_round | tostring) else empty end),

    # -- array-typed top-level fields, each its own violation line ---------------------------
    (if ($s | has("ledger")) and (($s.ledger | type) != "array")
      then "top-level `ledger`, when present, must be an array (got " + ($s.ledger | type) + ")" else empty end),
    (if ($s | has("extra_commits")) and (($s.extra_commits | type) != "array")
      then "top-level `extra_commits`, when present, must be an array (got " + ($s.extra_commits | type) + ")" else empty end),
    (if ($s | has("processed_reviews")) and (($s.processed_reviews | type) != "array")
      then "top-level `processed_reviews`, when present, must be an array (got " + ($s.processed_reviews | type) + ")" else empty end),
    (if ($s | has("push_stack")) and (($s.push_stack | type) != "array")
      then "top-level `push_stack`, when present, must be an array (got " + ($s.push_stack | type) + ")" else empty end),
    ( $pushstack
      | to_entries[]
      | select((.value | is_sha40) | not)
      | "push_stack[" + (.key | tostring) + "] must be a 40-char hex sha, got: " + (.value | tostring) ),

    # -- processed_reviews entries ------------------------------------------------------------
    ( $proc
      | to_entries[]
      | .key as $i | .value as $e
      | ( if ($e | is_object) then empty else "processed_reviews[" + ($i|tostring) + "] must be an object (got " + ($e|type) + ")" end ),
        ( select($e | is_object)
        | ( if ($e.round? | is_pos_int) then empty
          else "processed_reviews[" + ($i|tostring) + "].round must be a positive integer" end ),
        ( if ($e.round? | is_pos_int) and ($e.round > ($s.round // 0))
          then "processed_reviews[" + ($i|tostring) + "].round (" + ($e.round|tostring) + ") is greater than the state file's current round (" + (($s.round // 0)|tostring) + ")"
          else empty end ),
        ( if ($e.review_ids? | type) == "array"
               and ($e.review_ids | length) > 0
               and all($e.review_ids[]; is_pos_int)
               and (($e.review_ids | unique | length) == ($e.review_ids | length))
          then empty
          else "processed_reviews[" + ($i|tostring) + "].review_ids must be a non-empty array of unique positive integers" end ),
        ( if ($e | has("new_comment_count") | not) or ($e.new_comment_count | is_nonneg_int)
          then empty else "processed_reviews[" + ($i|tostring) + "].new_comment_count must be a non-negative integer" end ),
        ( if ($e | has("contract_line_delta") | not) or ($e.contract_line_delta == null) or (($e.contract_line_delta | type) == "number" and ($e.contract_line_delta == ($e.contract_line_delta | floor)))
          then empty else "processed_reviews[" + ($i|tostring) + "].contract_line_delta must be an integer or null" end ),
        ( if ($e | has("comments_per_review") | not) or ($e.comments_per_review == null) or (($e.comments_per_review | type) == "number")
          then empty else "processed_reviews[" + ($i|tostring) + "].comments_per_review must be a number or null" end ),
        ( if ($e | has("reemit_count") | not) or ($e.reemit_count | is_nonneg_int)
          then empty else "processed_reviews[" + ($i|tostring) + "].reemit_count must be a non-negative integer" end ),
        ( ($e | keys) - PROC_KEYS
          | if length > 0 then "processed_reviews[" + ($i|tostring) + "] carries unknown field(s): " + joined_values else empty end ) ) ),
    ( $proc | map(select(is_object)) | map(.round) | group_by(.) | map(select(length > 1)) | map(.[0])
      | if length > 0 then "duplicate processed_reviews round value(s): " + joined_values else empty end ),

    # -- ledger rows --------------------------------------------------------------------------
    ( $ledger
      | to_entries[]
      | .key as $i | .value as $row
      | ( if ($row | is_object) then empty else "ledger[" + ($i|tostring) + "] must be an object (got " + ($row|type) + ")" end ),
        ( select($row | is_object)
        | ( if ($row.comment_id? // null) == null then "ledger[" + ($i|tostring) + "] is missing comment_id" else empty end ),
        ( if ($row.source? == "copilot" or $row.source? == "ghas") and (($row.comment_id? | is_canonical_real_id) | not)
          then "ledger[" + ($i|tostring) + "].comment_id must be a canonical positive decimal for a threaded row"
          elif ($row.source? == "ci") and (($row.comment_id? | is_ci_id) | not)
          then "ledger[" + ($i|tostring) + "].comment_id must match ci-check-<positive-check-run-id> for a CI row"
          else empty end ),
        ( if ($row.round? | is_pos_int) then empty else "ledger[" + ($i|tostring) + "].round must be a positive integer" end ),
        ( if ($row.round? | is_pos_int) and ($row.round > ($s.round // 0))
          then "ledger[" + ($i|tostring) + "].round (" + ($row.round|tostring) + ") is greater than the state file's current round (" + (($s.round // 0)|tostring) + ")"
          else empty end ),
        ( if (($row.source? // null) as $v | ($v|type) == "string" and (SOURCES | index($v)) != null)
          then empty else "ledger[" + ($i|tostring) + "].source must be one of " + (SOURCES | joined_values) + ", got: " + ($row.source? | tostring) end ),
        ( if (($row.verdict? // null) as $v | ($v|type) == "string" and (VERDICTS | index($v)) != null)
          then empty else "ledger[" + ($i|tostring) + "].verdict must be one of " + (VERDICTS | joined_values) + ", got: " + ($row.verdict? | tostring) end ),
        ( if $row.source? == "ci" and $row.verdict? != "ci-fix"
          then "ledger[" + ($i|tostring) + "] source ci is legal only with verdict ci-fix"
          elif $row.source? != "ci" and $row.verdict? == "ci-fix"
          then "ledger[" + ($i|tostring) + "] verdict ci-fix is legal only with source ci"
          else empty end ),
        ( if ($row.verdict? // null) == "followup"
          then ( ( ($row | has("issue_draft") and (.issue_draft != null)) as $hd
                 | ($row | has("issue_reuse_url") and (.issue_reuse_url != null)) as $hu
                 | if ($hd and $hu) then "ledger[" + ($i|tostring) + "] (followup) carries both issue_draft and issue_reuse_url -- exactly one is legal"
                   elif (($hd or $hu) | not) then "ledger[" + ($i|tostring) + "] (followup) carries neither issue_draft nor issue_reuse_url -- exactly one is required"
                   else empty end ) )
          else empty end ),
        ( if ($row.issue_reuse_url? // null) == null then empty
          elif (($row.issue_reuse_url | is_canonical_issue_url($s)) | not)
          then "ledger[" + ($i|tostring) + "].issue_reuse_url must be an exact canonical same-repository issue URL"
          else empty end ),
        ( if ($row.issue_url? // null) == null then empty
          elif (($row.issue_url | is_canonical_issue_url($s)) | not)
          then "ledger[" + ($i|tostring) + "].issue_url must be an exact canonical same-repository issue URL"
          elif ($row.verdict? // null) != "followup"
          then "ledger[" + ($i|tostring) + "].issue_url is legal only on a followup row"
          else empty end ),
        ( if ($row.verdict? // null) == "external-fix" and (($row.external_action? // null) | is_nonempty_string | not)
          then "ledger[" + ($i|tostring) + "] (external-fix) is missing a non-empty external_action" else empty end ),
        ( ($row | keys) - LEDGER_KEYS
          | if length > 0 then "ledger[" + ($i|tostring) + "] carries unknown field(s): " + joined_values else empty end ),
        ( if (($row.reply_posted? // null) == null) or ($row.reply_posted | is_bool) then empty
          else "ledger[" + ($i|tostring) + "].reply_posted must be a boolean, got: " + ($row.reply_posted | type) end ),
        ( if (($row.resolved? // null) == null) or ($row.resolved | is_bool) then empty
          else "ledger[" + ($i|tostring) + "].resolved must be a boolean, got: " + ($row.resolved | type) end ),
        ( if ($row.evidence? // null) == null then empty
          elif ($row.evidence | is_array_or_null | not) then "ledger[" + ($i|tostring) + "].evidence, when present, must be an array (got " + ($row.evidence | type) + ")"
          elif (($row.evidence | map(select(is_nonempty_string | not)) | length) > 0) then "ledger[" + ($i|tostring) + "].evidence must contain only non-empty strings"
          else empty end ),
        # issue_draft's shape mirrors seed-round.sh's own draft_ok predicate rather than inventing a
        # second one: exactly `title` and `body`, both non-empty strings.
        ( if ($row.issue_draft? // null) == null then empty
          elif (($row.issue_draft | type) != "object") then "ledger[" + ($i|tostring) + "].issue_draft, when present, must be an object (got " + ($row.issue_draft | type) + ")"
          elif ((($row.issue_draft | keys) - ISSUE_DRAFT_KEYS) | length) > 0 then "ledger[" + ($i|tostring) + "].issue_draft carries unknown field(s): " + ((($row.issue_draft | keys) - ISSUE_DRAFT_KEYS) | joined_values)
          elif (($row.issue_draft.title? | is_nonempty_string | not) or ($row.issue_draft.body? | is_nonempty_string | not)) then "ledger[" + ($i|tostring) + "].issue_draft requires non-empty string title and body"
          else empty end ),
        # risk_override: an empty array is NOT a legal way to say "no override" --
        # null/absent is. An empty one satisfies neither loop-summarizer.md's accepted-risk branch
        # nor either of its defer branches, so the accepted risk is reported nowhere at all, and
        # Step 5 hands the round close an override marker naming no shas.
        ( if ($row.risk_override? // null) == null then empty
          elif (($row.risk_override | type) != "array") then "ledger[" + ($i|tostring) + "].risk_override, when present, must be an array (got " + ($row.risk_override | type) + ")"
          elif (($row.risk_override | length) == 0) then "ledger[" + ($i|tostring) + "].risk_override is an empty array -- use null/absent for no override"
          elif (($row.risk_override | map(select(is_sha_short | not)) | length) > 0) then "ledger[" + ($i|tostring) + "].risk_override must contain only 4-40 hex shas"
          elif (($row.risk_override | unique | length) != ($row.risk_override | length)) then "ledger[" + ($i|tostring) + "].risk_override contains duplicate shas"
          else empty end ),
        ( if ($row | has("commits") | not) then empty
          elif (($row.commits | type) != "array") then "ledger[" + ($i|tostring) + "].commits, when present, must be an array (got " + ($row.commits | type) + ")"
          elif ($row.commits | length) == 0 then "ledger[" + ($i|tostring) + "].commits must be non-empty when present"
          else empty end ),
        ( ($row.commits? | as_array)
          | to_entries[]
          | select((.value | is_sha_short) | not)
          | "ledger[" + ($i|tostring) + "].commits[" + (.key|tostring) + "] is not 4-40 hex characters: " + (.value | tostring) ),
        ( if ($row | has("challenger") | not) or ($row.challenger | is_array_when_present) then empty
          else "ledger[" + ($i|tostring) + "].challenger, when present, must be an array (got " + ($row.challenger | type) + ")" end ),
        ( ($row.challenger? | as_array)
          | to_entries[]
          | .key as $j | .value as $c
          | ( if ($c | is_object) then empty else "ledger[" + ($i|tostring) + "].challenger[" + ($j|tostring) + "] must be an object (got " + ($c|type) + ")" end ),
            ( select($c | is_object)
            | ( if (($c.verdict? // null) as $v | ($v|type) == "string" and (CHALLENGER_VERDICTS | index($v)) != null)
              then empty
              else "ledger[" + ($i|tostring) + "].challenger[" + ($j|tostring) + "].verdict must be CONFIRMED or REFUTED, got: " + ($c.verdict? | tostring) end ),
            # challengerEntry.commit is schema-REQUIRED and load-bearing: the proceeds derivation
            # matches the latest challenger entry against `commits`' last element, so a row whose
            # entries carry a missing or garbage commit silently never proceeds.
            ( if ($c | has("commit")) then empty
              else "ledger[" + ($i|tostring) + "].challenger[" + ($j|tostring) + "] is missing commit" end ),
            ( if ($c | has("commit") | not) or ($c.commit | is_commit_ref) then empty
              else "ledger[" + ($i|tostring) + "].challenger[" + ($j|tostring) + "].commit must be null or 4-40 hex, got: " + ($c.commit | tostring) end ),
            ( ($c | keys) - CHALLENGER_KEYS
              | if length > 0 then "ledger[" + ($i|tostring) + "].challenger[" + ($j|tostring) + "] carries unknown field(s): " + joined_values else empty end ) ) ) ) ),
    # Compared as strings: the schema types comment_id as integer-OR-string on purpose, and every
    # consumer (reply-resolve.sh's row lookup, seed-round.sh's dedupe) matches via `tostring`. A
    # type-sensitive group_by would let `1` and `"1"` coexist here and then hard-stop the round close
    # mid-round when reply-resolve.sh's lookup matched two rows for one comment.
    ( $ledger | map(select(is_object)) | map(.comment_id | tostring) | group_by(.) | map(select(length > 1)) | map(.[0])
      | if length > 0 then "duplicate ledger comment_id value(s): " + joined_values else empty end ),

    # -- extra_commits entries -----------------------------------------------------------------
    ( $extra
      | to_entries[]
      | .key as $i | .value as $e
      | ( if ($e | is_object) then empty else "extra_commits[" + ($i|tostring) + "] must be an object (got " + ($e|type) + ")" end ),
        ( select($e | is_object)
        | ( if ($e.sha? | is_sha40) then empty else "extra_commits[" + ($i|tostring) + "].sha must be a 40-char hex sha, got: " + ($e.sha? | tostring) end ),
        ( if ($e.round? | is_pos_int) then empty else "extra_commits[" + ($i|tostring) + "].round must be a positive integer" end ),
        ( if ($e.round? | is_pos_int) and ($e.round > ($s.round // 0))
          then "extra_commits[" + ($i|tostring) + "].round (" + ($e.round|tostring) + ") is greater than the state file's current round (" + (($s.round // 0)|tostring) + ")"
          else empty end ),
        ( if ($e.reason? | is_nonempty_string) then empty else "extra_commits[" + ($i|tostring) + "].reason must be a non-empty string" end ),
        ( if ($e | has("supersedes") | not) or ($e.supersedes == null) or (($e.supersedes | type) == "string" and ($e.supersedes | test("^[0-9a-f]{40}\\z"))) then empty
          else "extra_commits[" + ($i|tostring) + "].supersedes must be null or a 40-char hex sha, got: " + ($e.supersedes | tostring) end ),
        ( ($e | keys) - EXTRA_COMMIT_KEYS
          | if length > 0 then "extra_commits[" + ($i|tostring) + "] carries unknown field(s): " + joined_values else empty end ),
        ( if ($e | has("challenger") | not) or ($e.challenger | is_array_when_present) then empty
          else "extra_commits[" + ($i|tostring) + "].challenger, when present, must be an array (got " + ($e.challenger | type) + ")" end ),
        ( ($e.challenger? | as_array)
          | to_entries[]
          | .key as $j | .value as $c
          | ( if ($c | is_object) then empty else "extra_commits[" + ($i|tostring) + "].challenger[" + ($j|tostring) + "] must be an object (got " + ($c|type) + ")" end ),
            ( select($c | is_object)
            | ( if (($c.verdict? // null) as $v | ($v|type) == "string" and (CHALLENGER_VERDICTS | index($v)) != null)
              then empty
              else "extra_commits[" + ($i|tostring) + "].challenger[" + ($j|tostring) + "].verdict must be CONFIRMED or REFUTED, got: " + ($c.verdict? | tostring) end ),
            # challengerEntry.commit is schema-REQUIRED and load-bearing: the proceeds derivation
            # matches the latest challenger entry against `commits`' last element, so a row whose
            # entries carry a missing or garbage commit silently never proceeds.
            ( if ($c | has("commit")) then empty
              else "extra_commits[" + ($i|tostring) + "].challenger[" + ($j|tostring) + "] is missing commit" end ),
            ( if ($c | has("commit") | not) or ($c.commit | is_commit_ref) then empty
              else "extra_commits[" + ($i|tostring) + "].challenger[" + ($j|tostring) + "].commit must be null or 4-40 hex, got: " + ($c.commit | tostring) end ),
            ( ($c | keys) - CHALLENGER_KEYS
              | if length > 0 then "extra_commits[" + ($i|tostring) + "].challenger[" + ($j|tostring) + "] carries unknown field(s): " + joined_values else empty end ) ) ) ) ),
    ( $extra | map(select(is_object)) | map(select(.sha != null) | .sha) | group_by(.) | map(select(length > 1)) | map(.[0])
      | if length > 0 then "duplicate extra_commits sha value(s): " + joined_values else empty end ),

    # -- extra_commits supersedes graph ---------------------------------------------------------
    # Cross-entry semantics JSON Schema cannot express. Gate sources on usable scalar shapes so a
    # malformed member gets its field-level violation above without a cascade or jq abort here.
    # Target matching remains prefix-aware and exact-one, but resolves nothing against a checkout.
    ( $extra
      | to_entries[]
      | .key as $source_i | .value as $source
      | select(($source | is_object)
               and ($source.sha? | is_sha40)
               and ($source.round? | is_pos_int)
               and ($source.supersedes? | is_sha_short))
      | [ $extra
          | to_entries[]
          | select((.value | is_object) and (.value.sha? | is_sha40))
          | select(same_ref(.value.sha; $source.supersedes)) ] as $targets
      | if ($targets | length) == 0 then
          "extra_commits[" + ($source_i|tostring) + "] sha " + $source.sha
          + " has dangling supersedes " + $source.supersedes + " (no target entry matches)"
        elif ($targets | length) > 1 then
          "extra_commits[" + ($source_i|tostring) + "] sha " + $source.sha
          + " supersedes " + $source.supersedes + " matches " + (($targets|length)|tostring)
          + " target entries; exactly one is required"
        else
          $targets[0] as $target
          | (if $target.key == $source_i then
               "extra_commits[" + ($source_i|tostring) + "] sha " + $source.sha
               + " cannot supersede itself"
             else empty end),
            (if (($target.value.round? | is_pos_int) and ($target.value.round != $source.round)) then
               "extra_commits[" + ($source_i|tostring) + "] sha " + $source.sha
               + " supersedes " + $target.value.sha + " across rounds "
               + ($source.round|tostring) + " and " + ($target.value.round|tostring)
             else empty end),
            (if $target.key >= $source_i then
               "extra_commits[" + ($source_i|tostring) + "] sha " + $source.sha
               + " supersedes target " + $target.value.sha
               + " at index " + ($target.key|tostring) + "; target must appear earlier"
             else empty end)
        end ),

    # -- cross-field: ledger/extra_commits sha disjointness, BOTH directions -------
    ( ( [ $ledger[] | select(is_object) | ((.commits // []) | as_array | .[]) ] ) as $ledger_shas
      | ( [ $extra[] | select(is_object) | .sha ] ) as $extra_shas
      | ( $ledger_shas - ($ledger_shas - $extra_shas) ) as $exact
      # A ledger sha may legally be an ABBREVIATION (schema: 4-40) while the extra_commits side is
      # always full 40 (schema, and record-extra-commit.sh resolves before writing). So exact string
      # equality misses `abcd` vs `abcdef...` naming one commit. Matched by prefix, textually: this
      # script resolves nothing against a checkout (it takes no <repo-path> by design), so an
      # abbreviation that is ambiguous in the real repo is neither resolved nor disambiguated here.
      # Safe direction: a false positive is a loud STATE_INVALID, never a silent pass.
      # Both sides are type-guarded before `startswith`, which throws on a non-string. An unguarded
      # call on a `commits` item aborts the whole collector, the same abort this script's item
      # guards exist to stop. A `commits` item is not known to be a string here: the clause above
      # reports a bad one as a violation and leaves it in the list.
      # The empty string is excluded too: `startswith("")` is true of everything, so `commits:[""]`
      # would otherwise be reported as colliding with every extra_commits sha.
      | ( [ $ledger_shas[]
            | select((type == "string") and (length > 0) and (length < 40)) as $l
            | $extra_shas[]
            | select((type == "string") and startswith($l))
            | $l ] ) as $prefixed
      | ( ($exact + $prefixed) | unique ) as $collisions
      | if ($collisions | length) > 0
        then "sha(s) present in BOTH a ledger row's commits and extra_commits (disjointness invariant, issue #90), checked in both directions: " + ($collisions | joined_values)
        else empty end )

  ] | flatten | map(select(. != null and . != "")))
JQ

jq_err=$(mktemp "${TMPDIR:-/tmp}/.validate-state-jq-err.XXXXXX") || fail "failed to create a temp file for jq's stderr"
trap 'rm -f "${jq_err}"' EXIT
violations=$(jq -c "${JQ_PROGRAM}" "${state_file}" 2>"${jq_err}") \
  || fail "the validation jq program failed against the state file -- $(cat "${jq_err}" 2>/dev/null)"

# A state-only check cannot infer ancestry from hex strings. Resolve object-id prefixes without
# consulting refs; when every member of a row uniquely names a commit object in the available
# checkout, reject any pair where a descendant appears before its ancestor.
RESOLVED_SHA=""
resolve_commit_object() {  # <hex object-id prefix> -> RESOLVED_SHA, or returns 1
  local candidate matches match_n
  candidate=$(printf '%s' "$1" | tr 'A-F' 'a-f')
  RESOLVED_SHA=""
  matches=$("${GIT}" -C "${repo_path}" rev-parse --disambiguate="${candidate}" 2>/dev/null) \
    || return 1
  match_n=$(printf '%s' "${matches}" | grep -c . || true)
  [ "${match_n}" = "1" ] || return 1
  [ "$("${GIT}" --no-replace-objects -C "${repo_path}" cat-file -t "${matches}" 2>/dev/null || true)" = "commit" ] \
    || return 1
  RESOLVED_SHA="${matches}"
}

if [ -n "${repo_path}" ]; then
  while IFS= read -r row; do
    row_index=$(printf '%s' "${row}" | jq -r '.key') \
      || fail "could not read a ledger row index for commit-order validation"
    shas=()
    resolved=()
    while IFS= read -r sha; do
      shas+=("${sha}")
      resolve_commit_object "${sha}" || {
        resolved=()
        break
      }
      resolved+=("${RESOLVED_SHA}")
    done < <(printf '%s' "${row}" | jq -r '.value.commits[]')
    [ "${#resolved[@]}" -eq "${#shas[@]}" ] || continue

    inverted=false
    for ((i = 0; i < ${#resolved[@]}; i++)); do
      for ((j = i + 1; j < ${#resolved[@]}; j++)); do
        "${GIT}" --no-replace-objects -C "${repo_path}" merge-base --is-ancestor \
          "${resolved[$j]}" "${resolved[$i]}" >/dev/null 2>&1
        ancestry_status=$?
        if [ "${resolved[$j]}" = "${resolved[$i]}" ]; then
          continue
        elif [ "${ancestry_status}" -eq 0 ]; then
          inverted=true
          break 2
        elif [ "${ancestry_status}" -ne 1 ]; then
          fail "git could not compare ledger[${row_index}].commits ancestry"
        fi
      done
    done
    if [ "${inverted}" = true ]; then
      detail="ledger[${row_index}].commits must be ancestor-before-descendant when all entries resolve"
      violations=$(printf '%s' "${violations}" | jq -c --arg detail "${detail}" '. + [$detail]') \
        || fail "could not append a commit-order violation"
    fi
  done < <(jq -c '
    if (.ledger | type) == "array" then
      .ledger | to_entries[]
      | select((.value | type) == "object")
      | select((.value.commits | type) == "array" and (.value.commits | length) > 1)
      | select(all(.value.commits[]; type == "string" and test("^[0-9a-f]{4,40}\\z")))
    else empty end
  ' "${state_file}" 2>/dev/null)
fi

count=$(printf '%s' "${violations}" | jq 'length') || fail "could not count the violations array the validation program produced"

if [ "${count}" -gt 0 ]; then
  # One line per violation, which the header promises and a state value could otherwise break: a
  # `phase` of `"bad\nSTATE_VALID schema=4"` is one violation whose message carries a newline, and
  # `jq -r` emits it verbatim, so the `while` loop below saw two lines and printed the prefix twice.
  # A caller counting violations then got 2 for 1. The prefix means the extra line can never begin
  # with `STATE_VALID`, so an anchored success grep was never fooled -- but the count contract was
  # broken, and this is the same newline class the `\z` anchors above close one level earlier.
  # Collapsed inside the existing jq call rather than in a new shell pass, so there is one place a
  # violation's text is normalised. CR is stripped too: a lone CR would overwrite the line's prefix
  # on a terminal, which is the same one-line-per-violation guarantee in a different disguise.
  while IFS= read -r line; do
    echo "STATE_INVALID detail=${line}"
  done < <(printf '%s' "${violations}" | jq -r '.[] | gsub("[\r\n]+"; " ")')
  exit 1
fi

schema_val=$(jq -r '.schema' "${state_file}") || fail "could not re-read schema after validation passed"
echo "STATE_VALID schema=${schema_val}"
