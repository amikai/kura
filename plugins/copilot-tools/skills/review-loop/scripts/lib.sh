#!/usr/bin/env bash
#
# lib.sh -- shared validation predicates for review-loop scripts.
#
# Source this; do not execute it. It defines no `fail`, prints nothing, and exits nothing: every
# helper here returns 0/1 and leaves the error token, the wording and the exit to its caller. That
# split is deliberate -- each script has its own error token (`SEED_ERROR`, `COMMITS_ERROR`,
# `CHALLENGER_ERROR`, `EXTRA_COMMIT_ERROR`, `PUSH_FAILED`, `PREFLIGHT_FAILED`) and its own account
# of what the corrupt shape would have cost, and folding those into one shared message would trade
# an accurate diagnosis for a generic one.
#
# Why these predicates and not the whole guard: each encodes a jq behaviour that is easy to
# get wrong in the same way twice.
#
#   `state_shape_ok` -- `jq empty` on a 0-byte file exits 0. That guard blesses an
#   empty temp file and installs it as this loop's own state file (see
#   references/incidents.md, rule 2). The check has to be
#   `jq -e -s 'length == 1 and ...'`: `-s` is what rejects an empty file (length 0) and two or more
#   concatenated documents (length 2+); a bare `jq -e` reflects only the LAST document's
#   truthiness, so `{} {}` would pass it.
#
#   `JQ_NONEMPTY` -- `jq -r '.f // empty'` STRINGIFIES a non-string before the shell ever sees it,
#   so an object or an array arrives at `[ -n "${v}" ]` as the two-character text `{}` or `[]` and
#   passes a "non-empty" test that was written to mean "a non-empty string". Testing the type in
#   jq, before the value is read out, is the only place the distinction still exists.
#
#   `JQ_ABSENT_NULL_OR_STRING` -- the symmetric gap `JQ_NONEMPTY` deliberately leaves open. Some
#   fields (a CONFIRMED challenger element's `failure_scenario`, either verdict's `notes`) are
#   allowed to be absent, explicit `null`, OR a string of any length, including `""` -- rejecting
#   only an object, array, number, or boolean. `record-challenger.sh` uses it for
#   `failure_scenario` on the CONFIRMED arm and `notes` on both arms: unguarded,
#   `failure_scenario:{}`
#   on a CONFIRMED element would exit 0 and store a raw JSON object in the ledger, the same exposure
#   `JQ_NONEMPTY` closes on the REFUTED arm. `JQ_NONEMPTY` itself cannot be reused here since it
#   demands non-empty, which would wrongly reject the
#   contract-legal absent/`null`/`""`.
#
# Callers resolve this file from their own location, so a checkout that moved still works:
#
#   script_dir=$(cd "$(dirname "${BASH_SOURCE[0]}")" >/dev/null 2>&1 && pwd) \
#     || fail "could not resolve this script's own directory"
#   . "${script_dir}/lib.sh" || fail "could not source lib.sh from ${script_dir}"
#
# A failed source is a hard failure at every call site, never a fall-through to an unguarded path:
# the whole point of these helpers is to be the thing that refuses, so a missing lib.sh must not
# silently drop the guard it provides.

# resolve_commit_object <repo-path> <hex object-id prefix>
#
# Sets RESOLVED_SHA on success; OBJECT_MATCHES, OBJECT_MATCH_COUNT and OBJECT_ERROR describe the
# lookup on either outcome. Call directly, not through command substitution. Honors GIT_BIN.
# Ref lookup accepted a hex-shaped branch with no matching object; peeling accepted a tag's ID
# as authorization for its target. Disambiguate across ALL objects, then check intrinsic type:
# replacement refs can make a blob report itself as a commit unless disabled for cat-file.
# shellcheck disable=SC2034  # Result variables are read by sourcing callers.
resolve_commit_object() {
  local repo="$1" candidate git_bin="${GIT_BIN:-git}" obj_type
  RESOLVED_SHA=""
  OBJECT_MATCHES=""
  OBJECT_MATCH_COUNT=0
  OBJECT_ERROR="sha must be 4-40 hex characters and nothing else"
  [[ "$2" =~ ^[0-9a-fA-F]{4,40}$ ]] || return 1
  candidate=$(printf '%s' "$2" | tr 'A-F' 'a-f')

  OBJECT_ERROR="could not look up object id prefix '${candidate}' in ${repo}"
  OBJECT_MATCHES=$("${git_bin}" -C "${repo}" rev-parse --disambiguate="${candidate}" 2>/dev/null) \
    || return 1
  OBJECT_MATCH_COUNT=$(printf '%s' "${OBJECT_MATCHES}" | grep -c . || true)
  if [ "${OBJECT_MATCH_COUNT}" -eq 0 ]; then
    OBJECT_ERROR="no object in ${repo} has the id prefix '${candidate}' -- a hex-shaped ref name is not an object id"
    return 1
  elif [ "${OBJECT_MATCH_COUNT}" -ne 1 ]; then
    OBJECT_ERROR="the id prefix '${candidate}' is ambiguous in ${repo} (${OBJECT_MATCH_COUNT} objects match) -- refusing to guess which commit was meant"
    return 1
  fi

  OBJECT_ERROR="the object '${OBJECT_MATCHES}' cannot be read in ${repo}"
  obj_type=$("${git_bin}" --no-replace-objects -C "${repo}" cat-file -t "${OBJECT_MATCHES}" 2>/dev/null) \
    || return 1
  if [ "${obj_type}" != commit ]; then
    OBJECT_ERROR="the object '${OBJECT_MATCHES}' is not a commit in ${repo} (it is a ${obj_type})"
    return 1
  fi
  RESOLVED_SHA="${OBJECT_MATCHES}"
  OBJECT_ERROR=""
}

# github_owner_ok / github_repo_ok <value>
#
# Canonical github.com path segments used by state, issue URLs, and round-close entry
# arguments. Repository names may be dot-prefixed (for example `.github`) but cannot consist only
# of dots.
github_owner_ok() {
  [ "${#1}" -le 39 ] && [[ "$1" =~ ^[A-Za-z0-9]([A-Za-z0-9-]{0,37}[A-Za-z0-9])?$ ]] \
    && [[ "$1" != *--* ]]
}

github_repo_ok() {
  [ "${#1}" -le 100 ] && [[ "$1" =~ ^[A-Za-z0-9_.-]+$ ]] \
    && [[ "$1" =~ [A-Za-z0-9_-] ]]
}

# The `nonempty` jq predicate, as text, for filters that need it inline rather than as a separate
# process (seed-round.sh's Validation 1 checks a dozen fields in one pass). Prefix it to the
# filter; it ends in `;` so concatenation needs no separator. `jq_nonempty_field` below is the
# one-field convenience form and uses this same text, so the two can never disagree.
#
# `(f | length) > 0` is reached only when `f` is already known to be a string, so `length` here is
# always the character count -- never an object's key count or `null`'s 0.
JQ_NONEMPTY='def nonempty(f): ((f | type) == "string") and ((f | length) > 0);'

# jq_nonempty_field <json-payload> <field-name>
#
# True when the payload's <field-name> is a string of length > 0. False for an object, an array, a
# number, a boolean, null, an absent field, an empty string -- and for a payload that is not
# exactly one JSON object: a `null` root, a scalar or array root, two concatenated documents, or
# empty input all fail the `length == 1 and (.[0] | type == "object")` guard before the field is
# even tested. The property being enforced is document COUNT, not "the mixed-type case" -- a bare
# `jq -e` takes its exit status from the LAST document alone, so `{"f":{}} {"f":"ok"}` would pass
# it, and so would two documents that are BOTH individually valid, e.g. `{"f":"ok"} {"f":"ok"}`.
#
# Takes the payload as an argument rather than on stdin: every call site already holds it in a
# shell variable, and a stdin form would make two checks on the same payload need two `printf`s.
jq_nonempty_field() {
  printf '%s' "$1" | jq -e -s --arg f "$2" \
    "${JQ_NONEMPTY} length == 1 and (.[0] | type == \"object\") and nonempty(.[0][\$f])" \
    >/dev/null 2>&1
}

# The `absent, null, or string` jq predicate, as text, for the same inline-vs-separate-process
# reason `JQ_NONEMPTY` is. `f == null` alone covers both "absent" and "explicit null" -- indexing a
# missing key with `.[$f]` already yields `null` in jq, so there is no separate "has key" test to
# get wrong here.
JQ_ABSENT_NULL_OR_STRING='def absent_null_or_string(f): (f == null) or ((f | type) == "string");'

# jq_absent_null_or_string_field <json-payload> <field-name>
#
# True when the payload's <field-name> is absent, `null`, or a string of ANY length (including
# ""). False for an object, an array, a number, or a boolean field -- and for a payload that is
# not exactly one JSON object: a `null` root, a scalar or array root, two concatenated documents,
# or empty input all fail the `length == 1 and (.[0] | type == "object")` guard before the field
# is even tested.
#
# This is not `jq_nonempty_field` with the emptiness check dropped: it exists because some fields
# (a CONFIRMED challenger element's `failure_scenario`, either verdict's `notes`) are contractually
# allowed to be absent or empty, so `jq_nonempty_field` would reject legal input.
jq_absent_null_or_string_field() {
  printf '%s' "$1" | jq -e -s --arg f "$2" \
    "${JQ_ABSENT_NULL_OR_STRING} length == 1 and (.[0] | type == \"object\") and absent_null_or_string(.[0][\$f])" \
    >/dev/null 2>&1
}

# The `english` jq predicate, as text, for the published-text check in references/writing-style.md.
# True for a non-string, and for a string with no CJK character or CJK punctuation anywhere. It has
# no code-span exemption: a wrong markdown parse lets CJK through, so the check reads no markdown.
JQ_ENGLISH='def english(f): ((f | type) != "string")
  or (f | test("[\\p{Han}\\p{Hiragana}\\p{Katakana}\\p{Hangul}\\x{2E80}-\\x{33FF}\\x{FE10}-\\x{FE1F}\\x{FE30}-\\x{FE6F}\\x{FF00}-\\x{FFEF}]") | not);'

# decode_json_string <JSON-encoded string> <destination variable>
#
# Decodes one JSON string without losing trailing newlines to command substitution. JSON NUL is
# refused because Bash variables and argv cannot represent it without truncation.
decode_json_string() {
  local value marker=$'\x1e'
  printf '%s' "$1" | jq -e 'type == "string" and (contains("\u0000") | not)' \
    >/dev/null 2>&1 || return 1
  value=$(printf '%s' "$1" | jq -r --arg marker "${marker}" \
    'if type == "string" then . + $marker else error("not a string") end') || return 1
  value=${value%"${marker}"}
  printf -v "$2" '%s' "${value}"
}

# json_stream_parseable <json-payload>
#
# True when jq can parse the complete input stream. This deliberately does not require a document
# count or root type; callers use it only to distinguish syntax failures from contract failures.
json_stream_parseable() {
  printf '%s' "$1" | jq -e -s '.' >/dev/null 2>&1
}

# json_string_array_ok <json-payload>
#
# True only for exactly one JSON document that is an array of strings. Slurping makes empty input
# and two concatenated arrays fail the same document-count guard.
json_string_array_ok() {
  printf '%s' "$1" \
    | jq -e -s 'length == 1 and (.[0] | type == "array" and all(.[]; type == "string"))' >/dev/null 2>&1
}

# resolve_response_ok <json-payload>
#
# True only for one JSON object with no `errors` member and a literal true
# data.resolveReviewThread.thread.isResolved. Slurping makes empty input and concatenated JSON
# documents fail the same document-count guard.
resolve_response_ok() {
  printf '%s' "$1" | jq -e -s '
    length == 1 and
    (.[0] | if type == "object"
           then (has("errors") | not) and
                (.data.resolveReviewThread.thread.isResolved == true)
           else false
           end)
  ' >/dev/null 2>&1
}

# resolve_response_observed_state <json-payload>
#
# Prints a diagnostic rendering of isResolved for one object, or a stream-shape marker. Call only
# after json_stream_parseable so parse errors stay owned by the caller's existing diagnostic.
resolve_response_observed_state() {
  printf '%s' "$1" | jq -r -s '
    if length == 1 and (.[0] | type) == "object"
    then (.[0].data.resolveReviewThread.thread.isResolved |
          if . == null then "null" else tostring end)
    else "invalid-response-stream"
    end'
}

# state_shape_ok <state-file|-> [ledger-mode] [extra-commits-mode] [processed-reviews-mode]
#
# True when the input is exactly ONE JSON document and that document is an object. Pass `-` to read
# the candidate from stdin instead of a file -- that covers both the produced-temp check, run on
# what a script is about to install, and an incoming-payload check, run on what a script is about
# to read (record-extra-commit.sh's stdin), and it has to be the same predicate as the one run on
# the original state file or the pair can drift.
#
# Rejects, in one test: an empty/0-byte file, a JSON `null` root, a non-object root (array, string,
# number, boolean), two or more concatenated JSON documents, and unparseable content.
#
# Each field mode is one of:
#   false (or omitted)  do not look at the field at all
#   required            the field must be PRESENT and an array
#   optional            the field must be absent/null, OR an array -- never another type
#
# Why any field check belongs in a ROOT-shape guard, stated as a fact about jq itself rather than
# about any one reader's filter: a string, number, boolean, `null`, or an absent field errors loud
# ("Cannot iterate over ...") under a bare `[]` and reads as zero items under `[]?`; an EMPTY
# object reads as zero items either way; a POPULATED object reads as its own VALUES either way (jq
# iterates an object's values, not its entries), so a later rewrite that writes the result back
# drops the keys silently. Depending on which form a given downstream read happens to use, the
# same corrupt container is therefore either a loud failure whose message names the wrong problem
# (an arithmetic or count error, not "this field is the wrong type") or a silent destructive one
# -- this guard exists to make it uniformly loud and accurate up front, regardless of which form
# any individual reader below uses.
#
# `required` vs `optional` is not a strictness dial; it is whether the script may CREATE the field.
# `required` is for a script that only ever runs against a state file which provably already has the
# field, where a missing one means it was pointed at the wrong file -- fabricating `[]` there would
# be the same rebuild-what-you-cannot-read behaviour, one field narrower. `optional` is for a field
# the script legitimately creates: seed-round.sh writes the first round's `ledger` and its first
# `processed_reviews` entry, and an `extra_commits` key only ever appears on a state file that
# needed one. Both modes still refuse every wrong TYPE, which is the half that destroys data.
#
# An unrecognized mode is a programming error in the caller, not something to interpret: it returns
# non-zero without testing anything, so a typo fails the guard closed rather than disabling it.
state_shape_ok() {
  [ "$#" -ge 1 ] && [ "$#" -le 4 ] || return 2
  local file="$1" ledger_mode="${2:-false}" extra_mode="${3:-false}" pr_mode="${4:-false}"
  local field mode
  local filter='length == 1 and (.[0] | type == "object")'

  for field in ledger:"${ledger_mode}" extra_commits:"${extra_mode}" processed_reviews:"${pr_mode}"; do
    mode="${field#*:}"
    field="${field%%:*}"
    case "${mode}" in
      false) ;;
      required) filter="${filter} and (.[0].${field} | type == \"array\")" ;;
      optional) filter="${filter} and ((.[0].${field} == null) or (.[0].${field} | type == \"array\"))" ;;
      *) return 2 ;;
    esac
  done

  if [ "${file}" = "-" ]; then
    jq -e -s "${filter}" >/dev/null 2>&1
  else
    jq -e -s "${filter}" "${file}" >/dev/null 2>&1
  fi
}

# canonical_utc_value_ok <timestamp>
#
# Validates the closed UTC-seconds syntax and Gregorian day/month relationship with shell
# arithmetic only. This avoids the platform-dependent pre-1900 limits of jq/libc epoch parsers.
canonical_utc_value_ok() {
  local ts="$1" year month day max_day
  [[ "${ts}" =~ ^([0-9]{4})-(0[1-9]|1[0-2])-([0-2][0-9]|3[01])T([01][0-9]|2[0-3]):[0-5][0-9]:[0-5][0-9]Z$ ]] \
    || return 1
  year=$((10#${BASH_REMATCH[1]}))
  month=$((10#${BASH_REMATCH[2]}))
  day=$((10#${BASH_REMATCH[3]}))
  case "${month}" in
    1|3|5|7|8|10|12) max_day=31 ;;
    4|6|9|11) max_day=30 ;;
    2)
      max_day=28
      if (( year % 4 == 0 && (year % 100 != 0 || year % 400 == 0) )); then max_day=29; fi
      ;;
    *) return 1 ;;
  esac
  (( day >= 1 && day <= max_day ))
}

# canonical_utc_now
#
# Prints one calendar-valid UTC timestamp at whole-second precision. Prints nothing and returns 1
# on any clock, shape, or calendar failure.
canonical_utc_now() {
  local ts
  ts=$(date -u +%Y-%m-%dT%H:%M:%SZ) || return 1
  canonical_utc_value_ok "${ts}" || return 1
  printf '%s\n' "${ts}"
}

# terminal_token_ok <token> -- the token is one word of the closed terminal vocabulary that
# close-phase.sh maps to a phase.
terminal_token_ok() {
  case "$1" in
    ROUND_CLOSED|CI_PENDING|CI_CHECK_ERROR|CI_FAILING|CI_SIMPLE_FAIL|CI_COMPLEX_FAIL) return 0 ;;
    SWEEP_INCOMPLETE|PUSH_FAILED|REPLY_RESOLVE_ERROR) return 0 ;;
    *) return 1 ;;
  esac
}

# atomic_install <candidate> <state-file>
# Hold same-directory candidate identity across mv, whose process can die after renaming. Scoped
# descriptors are restored on return; equal original bytes cannot impersonate the installed candidate.
# Callers defer signal handling until the install outcome is known.
atomic_install() {
  mv "$1" "$2" || :
  # Compare descriptor paths on both sides for macOS fdescfs device identity.
  [ ! -e "$1" ] && [ /dev/fd/4 -ef /dev/fd/3 ] 4< "$2"
} 3< "$1"

# atomic_state_update <state-file> <temp-template> <producer> [args...]
# Owns the producer's sibling temp and restores caller signal traps. A signal observed before
# install prevents publication; installed candidate identity wins. ATOMIC_WRITE_INTERRUPTED records signals
# even on success, so a caller staging an intermediate candidate can still cancel its outer write.
atomic_state_update() {
  local state_file="$1" template="$2" tmp="" saved_traps sig action result=1
  shift 2
  saved_traps=$(
    for sig in HUP INT TERM; do
      action=$(trap -p "${sig}")
      printf '%s\n' "${action:-trap - ${sig}}"
    done
  )
  ATOMIC_WRITE_INTERRUPTED=0
  trap 'ATOMIC_WRITE_INTERRUPTED=1' HUP INT TERM
  if tmp=$(mktemp "${template}") \
      && [ "${ATOMIC_WRITE_INTERRUPTED}" -eq 0 ] \
      && "$@" > "${tmp}" \
      && state_shape_ok "${tmp}" \
      && [ "${ATOMIC_WRITE_INTERRUPTED}" -eq 0 ]; then
    if atomic_install "${tmp}" "${state_file}"; then result=0; fi
  fi
  [ -z "${tmp}" ] || rm -f -- "${tmp}"
  eval "${saved_traps}"
  return "${result}"
}

# state_write_validated <state-file> <jq-arg>...
# Runs jq with the given arguments (filter and input included) into a candidate, requires
# validate-state.sh to accept the candidate, then installs it through atomic_state_update. Any
# failure leaves the state file bytes unchanged. Returns 0 only after the install; on failure it
# sets STATE_WRITE_ERROR to the reason (the validator output on a refusal) and returns 1.
state_write_validated() {
  local state_file="$1" dir cand lib_dir out
  shift
  STATE_WRITE_ERROR=""
  dir=$(dirname -- "${state_file}")
  lib_dir=$(cd -P -- "$(dirname -- "${BASH_SOURCE[0]}")" 2>/dev/null && pwd -P) \
    || { STATE_WRITE_ERROR="could not resolve lib.sh directory"; return 1; }
  cand=$(mktemp "${dir}/.state-candidate.XXXXXX") \
    || { STATE_WRITE_ERROR="could not create a candidate file in ${dir}"; return 1; }
  if ! jq "$@" > "${cand}" 2>/dev/null; then
    STATE_WRITE_ERROR="jq filter failed"
  elif out=$(bash "${lib_dir}/validate-state.sh" "${cand}" 2>&1); [ "${out}" != "STATE_VALID schema=4" ]; then
    STATE_WRITE_ERROR="candidate failed validation: ${out//$'\n'/; }"
  elif ! atomic_state_update "${state_file}" "${dir}/.state-write.XXXXXX" cat "${cand}"; then
    STATE_WRITE_ERROR="atomic install failed"
  else
    rm -f -- "${cand}"
    return 0
  fi
  rm -f -- "${cand}"
  return 1
}

# capture_split <out_var> <err_var> <command> [args...]
#
# Runs the command once and stores its stdout in <out_var> and its stderr in <err_var>, each with
# trailing newlines stripped as `$(...)` does; returns the command's exit status. A read whose
# stdout is parsed must never fold stderr into that value: gh writes advisory `hint:` lines to
# stderr on a successful call when it detects an agent environment, and a merged capture turns
# that advice into extra lines of the value. Returns 125 with both variables empty when the
# stderr temp file cannot be created. Call directly, not through command substitution.
capture_split() {
  local _cs_out_var="$1" _cs_err_var="$2" _cs_err_file _cs_out _cs_rc
  shift 2
  printf -v "${_cs_out_var}" '%s' ""
  printf -v "${_cs_err_var}" '%s' ""
  _cs_err_file=$(mktemp "${TMPDIR:-/tmp}/capture-split.XXXXXX") || return 125
  if _cs_out=$("$@" 2>"${_cs_err_file}"); then _cs_rc=0; else _cs_rc=$?; fi
  printf -v "${_cs_out_var}" '%s' "${_cs_out}"
  printf -v "${_cs_err_var}" '%s' "$(cat -- "${_cs_err_file}")"
  rm -f -- "${_cs_err_file}"
  return "${_cs_rc}"
}
