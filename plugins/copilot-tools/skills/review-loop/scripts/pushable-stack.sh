#!/usr/bin/env bash
#
# pushable-stack.sh <repo-path> <state-file>
#
# Emit the round's pushable stack -- the exact trailing `<confirmed-sha ...>` list `push-round.sh`
# is to be given -- derived from the ledger and from git, never composed by hand.
#
# Contract: SKILL.md's proceeds derivation and Step 5's pushable-stack definition.
# Tests: tests/pushable-stack.bats. Commit identity is resolved through lib.sh.
#
# Validate the complete supersedes graph before round filtering so malformed links cannot hide
# outside the selected round. Traverse its reverse index iteratively to avoid recursion limits.
#
# Rows are NOT filtered by round. A row's own `round` records when it was seeded, not when its
# commits landed, and the pending filter below already drops anything an earlier round pushed --
# so a row reworked across a round boundary contributes correctly instead of being dropped.
#
# Pending commits use the state's `head_sha` as base. push-round.sh instead checks the API head
# against FETCH_HEAD before its exact-set check; a remote move can make those bases disagree.
#
# Duplicates are PRESERVED. A commit addressing several comments appears once per row, exactly as
# SKILL.md's stack rule requires; `push-round.sh` sorts with `sort -u` before comparing.
#
# `OVERRIDE_MARKER` keeps risk overrides separate from confirmed work. `EXCLUDED_EXTRA_COMMITS`
# exposes pending extras omitted by the derivation so a short stack is diagnosable before push.
#
# ## Output
#
#   PUSHABLE_STACK round=<n> base=<sha> count=<n>
#   <sha>            (count lines, duplicates preserved, in flattening order)
#   OVERRIDE_MARKER count=<n>
#   <sha>            (count lines; the header prints even at count=0)
#   EXCLUDED_EXTRA_COMMITS count=<n>
#   <sha>            (count lines; the header prints even at count=0)
#
# `count=0` for the stack is a legitimate, common result -- a round of pure push-backs, or a resume
# whose push already landed. It is not an error, and the caller must not read it as one.
#
# Exit: 0 on success, 2 with `PUSHABLE_STACK_ERROR=<detail>` on any failure. Never prints a partial
# stack alongside an error: a half-built list is the one output that would be worse than none.

set -uo pipefail

GIT="${GIT_BIN:-git}"
usage="usage: pushable-stack.sh <repo-path> <state-file>"

repo_path="${1:?$usage}"
state_file="${2:?$usage}"

fail() {
  echo "PUSHABLE_STACK_ERROR=$1"
  exit 2
}

script_dir=$(cd "$(dirname "${BASH_SOURCE[0]}")" >/dev/null 2>&1 && pwd) \
  || fail "could not resolve this script's own directory to locate lib.sh"
# shellcheck source=lib.sh
. "${script_dir}/lib.sh" || fail "could not source lib.sh from ${script_dir}"

[ -d "${repo_path}" ] || fail "repo path is not a directory: ${repo_path}"
[ -f "${state_file}" ] || fail "state file not found: ${state_file}"
command -v jq >/dev/null 2>&1 || fail "jq is not on PATH"

round=$(jq -r '.round // empty' "${state_file}" 2>/dev/null) \
  || fail "could not read the state file as JSON: ${state_file}"
[ -n "${round}" ] || fail "state file has no top-level round"
case "${round}" in
  ''|*[!0-9]*) fail "state file's round is not a positive integer: '${round}'" ;;
esac
[ "${round}" -ge 1 ] || fail "state file's round is not a positive integer: '${round}'"

base=$(jq -r '.head_sha // empty' "${state_file}") \
  || fail "could not inspect head_sha"
[[ "${base}" =~ ^[0-9a-f]{40}$ ]] \
  || fail "state file has no usable head_sha, so the pending range has no reviewed base"
resolve_commit_object "${repo_path}" "${base}" \
  || fail "head_sha names '${base}': ${OBJECT_ERROR}"
base="${RESOLVED_SHA}"

# Shas are compared by PREFIX, not by string equality, and both sides are candidates for being the
# short one. `ledgerRow.commits` accepts ^[0-9a-f]{4,40}$ per the schema, while
# record-challenger.sh normalises every sha it writes into `challenger[].commit` (and `supersedes`
# targets it names) to full length -- so a row recorded with an abbreviated sha string-compared
# unequal to its own CONFIRMED verdict, did not proceed, and came out of here as a silent count=0
# in a script whose whole contract is that a sha it cannot account for is a hard error. Object
# resolution below would have handled the short form; the row never reached it.
#
# `graph_targets` validates the COMPLETE extra_commits graph before round filtering. Each non-null
# link must prefix-match exactly one distinct, same-round entry at an earlier array index. That
# writer ordering makes the graph a DAG by construction: reverse links, self-links and every cycle
# fail structurally rather than relying on traversal to discover them.
#
# Proceeds derivation is iterative and memoized. `graph_targets` records each entry's predecessor
# index once; then one reverse-index pass starts from each entry's own latest verdict and propagates
# a true value over each supersedes edge exactly once. Derivation is O(V+E) after the graph guard;
# the guard's prefix-compatible exact-one lookup is O(V^2) time and O(V) memory for state-file-sized
# input. No call-stack depth or repeated subtree expansion depends on graph shape.
GRAPH_DEFS='
def same($a; $b):
  (($a | type) == "string") and (($b | type) == "string")
  and (($a | startswith($b)) or ($b | startswith($a)));

def own_confirmed($e):
  ([ (($e.challenger) // [])[] | select(same(.commit; $e.sha)) ] | last | .verdict?) == "CONFIRMED";

def graph_targets($entries):
  # Sanctioned writes are full shas, so the common path indexes exact values in O(1). If any
  # historical abbreviation exists, fall back to the either-side prefix scan for the whole graph;
  # mixing the two would miss a short target that also matches a full link.
  ([$entries[] | .sha] | any(((type == "string") and (length == 40)) | not)) as $has_short
  | (reduce range(0; $entries|length) as $i
       ({}; $entries[$i].sha as $sha
        | if ($sha|type) == "string" then .[$sha] = ((.[$sha] // []) + [$i]) else . end)) as $exact
  | [ range(0; $entries | length) as $source_i
      | $entries[$source_i] as $source
      | if $source.supersedes == null then -1
        elif (($source.sha | type) != "string")
             or (($source.supersedes | type) != "string")
             or (($source.sha | length) == 0)
             or (($source.supersedes | length) == 0) then
          error("pushable-stack: source index " + ($source_i|tostring)
                + " has an unusable sha or supersedes value")
        else
          (if ($has_short or (($source.supersedes|length) != 40)) then
             [ range(0; $entries | length) as $target_i
               | select((($entries[$target_i].sha|type) == "string")
                        and (($entries[$target_i].sha|length) > 0)
                        and same($entries[$target_i].sha; $source.supersedes))
               | $target_i ]
           else ($exact[$source.supersedes] // []) end) as $matches
          | if ($matches | length) == 0 then
              error("pushable-stack: source " + $source.sha + " supersedes "
                    + $source.supersedes + " but the target is dangling")
            elif ($matches | length) > 1 then
              error("pushable-stack: source " + $source.sha + " supersedes "
                    + $source.supersedes + " but it matches " + (($matches|length)|tostring)
                    + " target entries")
            else $matches[0] as $target_i
            | if $target_i == $source_i then
                error("pushable-stack: source " + $source.sha + " supersedes itself (cycle)")
              elif $entries[$target_i].round != $source.round then
                error("pushable-stack: source " + $source.sha + " supersedes "
                      + $source.supersedes + " across rounds")
              elif $target_i >= $source_i then
                error("pushable-stack: source " + $source.sha + " supersedes "
                      + $source.supersedes + " whose target is not earlier (reverse link or cycle)")
              else $target_i end
            end
        end ];
'

# One jq pass validates the graph and computes both this round's pushable candidates AND, tagged
# separately on the same stream, the extra_commits entries that do NOT proceed. `L:`/`E:` are
# candidates (ledger, extra); `X:` is excluded. Ledger rows first
# then extra_commits -- the flattening order SKILL.md's stack rule describes -- duplicates
# preserved, exactly as before.
#
# stderr is captured, not discarded: a `chain_confirmed` cycle raises a jq `error(...)`, and that
# message is the one place the operator learns which entry the cycle involves rather than getting
# this script's own generic "could not derive" text alone.
err_file=$(mktemp) || fail "could not create a temp file for jq diagnostics"
trap 'rm -f "${err_file}"' EXIT
combined=$(jq -r --argjson round "${round}" "${GRAPH_DEFS}"'
  def row_commits: (.commits // []);

  def proceeds_row:
    row_commits as $c
    | ($c | length) > 0
    and ([ (.challenger // [])[] | select(same(.commit; $c[-1])) ] | last | .verdict?) == "CONFIRMED";

  (.extra_commits // []) as $all_entries
  | graph_targets($all_entries) as $targets
  | [ $all_entries[] | own_confirmed(.) ] as $own
  | (reduce range(($all_entries|length) - 1; -1; -1) as $i
       ($own;
        if .[$i] and ($targets[$i] >= 0)
        then .[$targets[$i]] = true
        else . end)) as $proceeds
  | ( [ (.ledger // [])[] | select(proceeds_row) | row_commits[] | "L:" + . ] )
  + ( [ range(0; $all_entries|length) as $i
        | $all_entries[$i]
        | select(.round == $round)
        | if $proceeds[$i] then "E:" + .sha else "X:" + .sha end ] )
  | .[]
' "${state_file}" 2>"${err_file}")
combined_rc=$?
[ "${combined_rc}" -eq 0 ] \
  || fail "could not derive the proceeding set from the ledger: $(cat "${err_file}")"

candidates=""
candidates_n=0
excluded_extra=""
excluded_extra_n=0
if [ -n "${combined}" ]; then
while IFS= read -r line; do
  case "${line}" in
    L:*|E:*) candidates="${candidates}${line#[LE]:}"$'\n'; candidates_n=$((candidates_n + 1)) ;;
    X:*)     excluded_extra="${excluded_extra}${line#X:}"$'\n'; excluded_extra_n=$((excluded_extra_n + 1)) ;;
  esac
done <<EOF
${combined}
EOF
fi
# Strip the one trailing newline the loop above always adds -- unlike a bare `$(jq ...)` command
# substitution (which strips every trailing newline), so without this a real, no-trailing-newline
# `candidates`/`excluded_extra` (matching what the consumption loops below and their own tests
# expect) would carry one extra blank final line into the heredocs below, which the empty-sha
# guard in each loop would then refuse as a schema-invalid entry -- that guard's own error on
# perfectly valid input.
candidates="${candidates%$'\n'}"
excluded_extra="${excluded_extra%$'\n'}"

# Prefixed and counted for the same reason `combined` is: the element count has to survive the
# command substitution. `$(jq -r ...)` strips every trailing newline, so a lone empty-string
# element and an empty array both arrive as "" -- and a `-n` guard at the head of each consumption
# loop would skip the whole loop, putting its own empty-sha hard stop out of reach. The prefix keeps
# every line non-empty so the count is what decides whether the loop runs.
overrides_lines=$(jq -r '
  [ (.ledger // [])[] | (.risk_override // [])[] ] | .[] | "O:" + (. | tostring)
' "${state_file}" 2>/dev/null) || fail "could not read risk_override from the ledger"

overrides=""
overrides_n=0
if [ -n "${overrides_lines}" ]; then
while IFS= read -r line; do
  overrides="${overrides}${line#O:}"$'\n'
  overrides_n=$((overrides_n + 1))
done <<EOF
${overrides_lines}
EOF
fi
overrides="${overrides%$'\n'}"

pending=$("${GIT}" -C "${repo_path}" rev-list "${base}..HEAD" 2>/dev/null) \
  || fail "git rev-list ${base}..HEAD failed in ${repo_path} -- head_sha may not be reachable"

is_pending() {
  printf '%s\n' "${pending}" | grep -qxF "$1"
}

stack=""
stack_n=0
if [ "${candidates_n}" -gt 0 ]; then
while IFS= read -r sha; do
  # An empty entry is a hard stop, not a skip. A blank sha in a PROCEEDING row's `commits` dropped
  # by a `[ -n ]` guard would leave the row counted as proceeding and contributing nothing: the
  # stack comes out short, exit 0, no diagnostic -- the exact shape this script refuses everywhere
  # else. It is schema-invalid (`^[0-9a-f]{4,40}$`), so reaching this line at all means the state
  # file is wrong and the answer is to say so.
  [ -n "${sha}" ] \
    || fail "a proceeding row or extra_commits entry carries an empty sha. That is schema-invalid, and skipping it would hand the clerk a short stack with no sign anything was missing; fix the state file"
  resolve_commit_object "${repo_path}" "${sha}" \
    || fail "the ledger names '${sha}': ${OBJECT_ERROR}. The state file and the checkout disagree; do NOT hand a dispatch a corrected value, fix the state file or the checkout first"
  full="${RESOLVED_SHA}"
  is_pending "${full}" || continue
  stack="${stack}${full}
"
  stack_n=$((stack_n + 1))
done <<EOF
${candidates}
EOF
fi

marker=""
marker_n=0
if [ "${overrides_n}" -gt 0 ]; then
while IFS= read -r sha; do
  # Same hard-stop-on-empty stance as the other two loops, and for a sharper reason: `risk_override`
  # is written mid-round, long after validate-state.sh ran at skill entry, so this loop is the
  # last check between a bad entry and a short OVERRIDE_MARKER.
  [ -n "${sha}" ] \
    || fail "a risk_override entry carries an empty sha. That is schema-invalid, and skipping it would print a short OVERRIDE_MARKER with no sign anything was missing; fix the state file"
  resolve_commit_object "${repo_path}" "${sha}" \
    || fail "risk_override names '${sha}': ${OBJECT_ERROR}"
  full="${RESOLVED_SHA}"
  is_pending "${full}" || continue
  marker="${marker}${full}
"
  marker_n=$((marker_n + 1))
done <<EOF
${overrides}
EOF
fi

excluded=""
excluded_n=0
if [ "${excluded_extra_n}" -gt 0 ]; then
while IFS= read -r sha; do
  # Same hard-stop-on-empty stance as the stack loop above, for the same reason: silently skipping
  # a schema-invalid entry here would hide it from this diagnostic too.
  [ -n "${sha}" ] \
    || fail "an extra_commits entry excluded from the stack carries an empty sha. That is schema-invalid; fix the state file"
  resolve_commit_object "${repo_path}" "${sha}" \
    || fail "an excluded extra_commits entry names '${sha}': ${OBJECT_ERROR}. The state file and the checkout disagree; fix the state file or the checkout first"
  full="${RESOLVED_SHA}"
  is_pending "${full}" || continue
  excluded="${excluded}${full}
"
  excluded_n=$((excluded_n + 1))
done <<EOF
${excluded_extra}
EOF
fi

echo "PUSHABLE_STACK round=${round} base=${base} count=${stack_n}"
[ "${stack_n}" -eq 0 ] || printf '%s' "${stack}"
echo "OVERRIDE_MARKER count=${marker_n}"
[ "${marker_n}" -eq 0 ] || printf '%s' "${marker}"
echo "EXCLUDED_EXTRA_COMMITS count=${excluded_n}"
[ "${excluded_n}" -eq 0 ] || printf '%s' "${excluded}"
