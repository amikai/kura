#!/usr/bin/env bash
#
# archive-state.sh <repo-path> <state-file>
#
# Copies a review-loop state file into the target checkout's durable, per-round archive before the
# live one is deleted.
# That deletion is deliberate -- SKILL.md's termination handoff removes the state file once the
# round-summary report is handed to the user, so a resumed loop never mistakes a finished PR's
# leftovers for an in-flight one. The ORCHESTRATOR does it, not `loop-summarizer`: that role is
# strictly read-only, and SKILL.md says so where it gives the instruction. But it also means
# every real run's ONLY ground-truth trace of what the orchestrator actually did is thrown away
# with it. This script gives that trace a home outside the loop's own churn. Archives are audit
# records only; initialization and ingestion never read them.
#
# Destination: `$(git -C <repo-path> rev-parse --path-format=absolute --git-path
# copilot-review-loop-archive)`, creating that directory if it does not yet exist --
# `.../pr<PR>-round<N>-<utc-ts>.json`, where
# `<PR>` and `<N>` are read from the state file's own top-level `pr` and `round` fields (never from
# a caller-supplied argument: the file is the only source of truth for which PR and round it is),
# and `<utc-ts>` is `date -u +%Y%m%dT%H%M%SZ` at archive time. That timestamp alone does NOT keep
# repeated archives of the same round (e.g. one per resume) apart -- it has second granularity, and
# two archives inside one second build the same name. What keeps them apart is the no-clobber
# install below: a taken name falls back to `...-<utc-ts>-<n>.json` for n=2..99.
#
# The explicit repo path selects ownership. Git resolves a main checkout under its `.git/` and a
# linked worktree under the main repo's `.git/worktrees/<name>/`, so each worktree gets its own
# untracked local archive regardless of the caller's current directory.
#
# Never `exit 0` on a missing or unparseable input file. A guard that treats an empty file as valid
# lets a truncated state file be installed (see references/incidents.md, rule 2). This script is
# a READER, not a writer, but the same failure shape applies in reverse: an archiver that shrugs at
# a file it cannot parse and reports success anyway would let a corrupt or
# truncated state file get archived as though it were a clean one, and the caller would have no
# reason to look closer. Every failure path below is loud and non-zero.
#
# Output (one of, on stdout):
#   STATE_ARCHIVED path=<abs>
#   ARCHIVE_ERROR=<detail>
#
# Exit: 0 on success, 2 on any validation, read, or write failure.

set -uo pipefail

usage="usage: archive-state.sh <repo_path> <state_file>"

fail() {
  echo "ARCHIVE_ERROR=$1"
  exit 2
}

[ "$#" -eq 2 ] || fail "${usage} -- expected exactly 2 arguments, got $#"
repo_path="$1"
state_file="$2"

[ -d "${repo_path}" ] || fail "repo path is not a directory: ${repo_path}"
inside_worktree=$(git -C "${repo_path}" rev-parse --is-inside-work-tree 2>/dev/null) \
  || fail "repo path is not a Git worktree: ${repo_path}"
[ "${inside_worktree}" = "true" ] || fail "repo path is not a Git worktree: ${repo_path}"

script_dir=$(cd "$(dirname "${BASH_SOURCE[0]}")" >/dev/null 2>&1 && pwd) \
  || fail "could not resolve this script's own directory to locate lib.sh"
# shellcheck source=lib.sh
. "${script_dir}/lib.sh" || fail "could not source lib.sh from ${script_dir}"

[ -f "${state_file}" ] || fail "state file not found: ${state_file}"

# `jq empty` exits 0 on a 0-byte file -- the exact guard that blesses an empty temp file as this
# loop's own state file (references/incidents.md, rule 2). `state_shape_ok` is
# the predicate everywhere else in this directory reads a state file, and this script follows
# suit: refuse anything that is not a single JSON object outright, rather than archive a byte-for-
# byte copy of whatever is there and call that success.
state_shape_ok "${state_file}" \
  || fail "state file is not a single JSON object: ${state_file} -- an empty file, a JSON null root, a non-object root (array/string/number/bool), two or more concatenated JSON documents, or unparseable content. Refusing to archive a file this script cannot read"

pr=$(jq -r '.pr // empty' "${state_file}") || fail "failed to read '.pr' from the state file"
[ -n "${pr}" ] || fail "state file has no top-level 'pr' field: ${state_file}"
# Type-check the JSON value, not just the string `jq -r` printed. `.pr` is declared
# `{"type": "integer", "minimum": 1}` in references/state.schema.json, but `jq -r` stringifies
# before the shell sees it, so the `case`/`-gt` pair below can only judge the printed form and a
# JSON string would sail through: `{"pr": "42", "round": "0042"}` would archive as
# `pr42-round0042-<ts>.json`, exit 0. The leading-zero case is a real divergence rather than a
# pedantic one -- the correctly-typed 42 archives as `round42`, so two archives of one logical
# round land under different names.
#
# Spelled inline rather than shared, because that is what every other integer check in this
# directory does -- `lib.sh` exports jq predicate text for other shapes but none for integers, so
# there is nothing to call. A shared helper would have to replace every inline site.
#
# No single search string finds every site: the predicate is spelled several ways, for example
# `type == "number"`, `(.field | type) == "number"`, without spaces, or negated, and the
# whole-number test as `floor` or `% 1`. Whoever extracts the helper has to check each spelling.
jq -e '(.pr | type == "number") and (.pr == (.pr | floor)) and (.pr > 0)' "${state_file}" >/dev/null 2>&1 \
  || fail "state file's 'pr' is not a positive integer: got '${pr}'"
# The two checks below are NOT redundant with the one above: they judge the printed form, which is
# what gets interpolated into the destination filename.
case "${pr}" in
  *[!0-9]*) fail "state file's 'pr' is not a positive integer: got '${pr}'" ;;
esac
[ "${pr}" -gt 0 ] 2>/dev/null || fail "state file's 'pr' is not a positive integer: got '${pr}'"

round=$(jq -r '.round // empty' "${state_file}") || fail "failed to read '.round' from the state file"
[ -n "${round}" ] || fail "state file has no top-level 'round' field: ${state_file}"
jq -e '(.round | type == "number") and (.round == (.round | floor)) and (.round > 0)' "${state_file}" >/dev/null 2>&1 \
  || fail "state file's 'round' is not a positive integer: got '${round}'"
case "${round}" in
  *[!0-9]*) fail "state file's 'round' is not a positive integer: got '${round}'" ;;
esac
[ "${round}" -gt 0 ] 2>/dev/null || fail "state file's 'round' is not a positive integer: got '${round}'"

# Archives are consumed by init-round.sh as durable processed-review evidence, so success requires
# the complete state contract, including checkout-aware commit ancestry checks—not only filename
# fields. Validate before creating the archive directory or copying any bytes.
if ! validation=$(bash "${script_dir}/validate-state.sh" "${state_file}" "${repo_path}" 2>&1); then
  validation=$(printf '%s' "${validation}" | tr '\n' ';')
  fail "state validation failed: ${validation}"
fi

archive_dir=$(git -C "${repo_path}" rev-parse --path-format=absolute --git-path copilot-review-loop-archive 2>&1) \
  || fail "could not resolve the archive directory for ${repo_path}: ${archive_dir}"
mkdir -p "${archive_dir}" || fail "could not create archive directory: ${archive_dir}"

ts=$(date -u +%Y%m%dT%H%M%SZ) || fail "could not compute the archive timestamp"
dest="${archive_dir}/pr${pr}-round${round}-${ts}.json"

# Copy, not move: the caller still owns deleting the live state file, on its own schedule, and this
# script only ever adds a record -- it never removes the input. That caller is the ORCHESTRATOR, at
# SKILL.md's termination handoff; `loop-summarizer` is strictly read-only and SKILL.md says outright
# that it cannot perform the deletion. Write to a temp name in the destination directory first and
# install from there, so a reader that lists the archive directory mid-copy never sees a partial
# file.
#
# The install is `ln`, not the `mv` every other writer in this directory uses, and the difference is
# data loss. `${ts}` has second granularity, so two archives of the same round inside one second
# build the SAME `dest`; `mv` then overwrites the earlier archive and this script prints
# STATE_ARCHIVED for both, which is exactly what it exists to prevent. One second APART does not
# show it -- distinct timestamps, distinct names -- so a test must archive twice inside one second.
# `ln` fails when the destination exists, atomically and
# without a TOCTOU window -- unlike an `[ -e "${dest}" ]` test before a move, which two concurrent
# resumes can both pass. `mv -n` is NOT the alternative: on darwin it exits 0 and silently declines
# to move, so the script would report success while archiving nothing.
tmp_dest=$(mktemp "${archive_dir}/.archive-state.XXXXXX") || fail "failed to create a temp file in ${archive_dir}"
trap 'rm -f "${tmp_dest}"' EXIT
cp "${state_file}" "${tmp_dest}" || fail "failed to copy ${state_file} to a temp file in ${archive_dir}"
if ! ln "${tmp_dest}" "${dest}" 2>/dev/null; then
  installed=""
  n=2
  while [ "${n}" -le 99 ]; do
    candidate="${archive_dir}/pr${pr}-round${round}-${ts}-${n}.json"
    if ln "${tmp_dest}" "${candidate}" 2>/dev/null; then
      dest="${candidate}"
      installed=yes
      break
    fi
    n=$(( n + 1 ))
  done
  [ -n "${installed}" ] \
    || fail "an archive already exists at ${dest} and every -2..-99 suffix for this second is taken"
fi
rm -f "${tmp_dest}"

echo "STATE_ARCHIVED path=${dest}"
