#!/usr/bin/env bash
#
# fix-preflight.sh <repo-path> <state-file>
#
# Check the checkout before editing; recovery belongs to SKILL.md Step 4, not this script.
# Tests: tests/fix-preflight.bats.
#
# Report the first failed check. `kind=read` makes no checkout claim: an unreadable API or git
# result cannot authorize repairing history. Only a successful negative read is `kind=checkout`.
#
# Honors GIT_BIN / GH_BIN env overrides (default git / gh) so tests can stub both.
#
# Output (one of, on stdout):
#   PREFLIGHT_OK head_ref=<ref> head_sha=<sha>
#   PREFLIGHT_FAILED kind=checkout detail=<which check failed and what was found>
#   PREFLIGHT_FAILED kind=read detail=<which read failed and what it said>
#
# Exit: 0 when every check passes, 2 on any failure.

set -uo pipefail

GIT="${GIT_BIN:-git}"
GH="${GH_BIN:-gh}"

usage="usage: fix-preflight.sh <repo-path> <state-file>"
repo_path="${1:?$usage}"
state_file="${2:?$usage}"

# The default is `read`: a new check added here is far more likely to be another read than another
# claim about the checkout, and the safe misclassification is the one that does not authorise
# rewriting history.
fail() {
  echo "PREFLIGHT_FAILED kind=read detail=$1"
  exit 2
}

fail_checkout() {
  echo "PREFLIGHT_FAILED kind=checkout detail=$1"
  exit 2
}

script_dir=$(cd "$(dirname "${BASH_SOURCE[0]}")" >/dev/null 2>&1 && pwd) \
  || fail "could not resolve this script's own directory to locate lib.sh"
# shellcheck source=lib.sh
. "${script_dir}/lib.sh" || fail "could not source lib.sh from ${script_dir}"

[ -f "${state_file}" ] || fail "state file not found: ${state_file}"
[ -d "${repo_path}" ] || fail "repo path is not a directory: ${repo_path}"

# `ledger` is `required` rather than `optional` here: this script only ever runs at Step 4, by
# which point Step 2 has seeded the round's rows, so a missing ledger means the wrong state file
# was passed -- not a file this script should tolerate and carry on against.
state_shape_ok "${state_file}" required optional \
  || fail "state file is not a single JSON object with a ledger array and, if present, an array-valued extra_commits: ${state_file}"

# 1. owner/repo/pr, from ONE read of the file -- three separate `jq <file>` calls is three chances
# to act on a file something else rewrote in between. The fields are then pulled out of that one
# JSON value rather than out of a `@tsv` line: `read` collapses runs of IFS whitespace, so a `null`
# field arriving as an empty column would shift every later field left by one and be reported as
# the wrong field's absence.
ids=$(jq -c '{owner: .owner, repo: .repo, pr: .pr}' "${state_file}") \
  || fail "could not read owner/repo/pr from ${state_file}"
owner=$(printf '%s' "${ids}" | jq -r '.owner // ""')
repo=$(printf '%s' "${ids}" | jq -r '.repo // ""')
pr=$(printf '%s' "${ids}" | jq -r '.pr // ""')
require_field() {  # <name> <value>
  [ -n "$2" ] \
    || fail "state file's top-level '$1' is missing or null -- cannot identify the PR to check the checkout against"
}
require_field owner "${owner}"
require_field repo "${repo}"
require_field pr "${pr}"

# 2. The PR's head facts, fetched once. A failed `gh` call is its own failure, never read as "the
# branch matches" -- the same rule SKILL.md rule 3 states for POLL_ERROR / CI_CHECK_ERROR.
# Two lines rather than one `@tsv` line, for the same reason step 1 stopped using `@tsv`: a `null`
# field becomes an EMPTY column there, and `read` collapses it, so a missing `head.ref` would be
# reported as a missing `head.sha`. On separate lines a `null` stays visible as the text `null`.
if ! capture_split head_facts gh_err \
    "${GH}" api --hostname github.com "repos/${owner}/${repo}/pulls/${pr}" --jq '.head.ref, .head.sha'; then
  fail "could not read the PR's head facts from the API (gh said: ${gh_err:-${head_facts}})"
fi
[ "$(printf '%s\n' "${head_facts}" | wc -l | tr -d ' ')" -eq 2 ] \
  || fail "the API returned an unreadable head for ${owner}/${repo}#${pr}, expected a ref line and a sha line, got: ${head_facts}"
head_ref=$(printf '%s\n' "${head_facts}" | head -n 1)
head_sha=$(printf '%s\n' "${head_facts}" | tail -n 1)
[ -n "${head_ref}" ] && [ "${head_ref}" != "null" ] \
  || fail "the API returned no head.ref for ${owner}/${repo}#${pr}"
[ -n "${head_sha}" ] && [ "${head_sha}" != "null" ] \
  || fail "the API returned no head.sha for ${owner}/${repo}#${pr}"

# 3. On the PR's head branch. Three outcomes, not two: git failing to answer is its own case. An
# empty `--show-current` on a SUCCESSFUL call means a detached HEAD, which is a different thing
# from being on the wrong branch and is worth saying so the fix is obvious -- but an empty string
# from a FAILED call means nothing at all, and reporting it as "detached HEAD" would send whoever
# reads it looking for a checkout state that may not exist.
if ! current_branch=$("${GIT}" -C "${repo_path}" branch --show-current 2>&1); then
  fail "could not read the current branch of ${repo_path} (git said: ${current_branch})"
fi
if [ -z "${current_branch}" ]; then
  fail_checkout "the checkout at ${repo_path} is in detached HEAD state, not on the PR's head branch '${head_ref}'"
fi
[ "${current_branch}" = "${head_ref}" ] \
  || fail_checkout "the checkout at ${repo_path} is on branch '${current_branch}', not the PR's head branch '${head_ref}'"

# 4. Clean tree. Dirty state here is an earlier interrupted dispatch, a stray local edit, or work
# from a capability-boundary action that was never committed (SKILL.md rule 5's Agreed branch).
#
# The exit code is checked, not just the output. `status --porcelain` prints nothing on several
# failures -- a corrupt index, an unreadable object store, a lock held by another process -- so
# discarding the code and testing only for empty output reads "git could not tell me" as "the tree
# is clean", and the run continues to `merge-base`, which can still succeed, and reports
# PREFLIGHT_OK. This is the only clean-tree guard between the orchestrator and its first write to
# the working tree; it has to fail closed.
if ! dirty=$("${GIT}" -C "${repo_path}" status --porcelain 2>&1); then
  fail "could not read the working tree state of ${repo_path} -- git status failed (git said: ${dirty}); refusing to treat an unreadable tree as a clean one"
fi
if [ -n "${dirty}" ]; then
  dirty_n=$(printf '%s\n' "${dirty}" | wc -l | tr -d ' ')
  dirty_first=$(printf '%s\n' "${dirty}" | head -n 3 | tr '\n' ';')
  fail_checkout "the working tree at ${repo_path} is not clean (${dirty_n} entry/entries, first: ${dirty_first})"
fi

# 5. Not diverged. `merge-base --is-ancestor` is the check, not a sha equality: local HEAD is
# expected to be AHEAD of the remote head during a round (this round's own commits sit on top of
# it), and only a history that no longer contains the PR's head is a divergence.
# The exit STATUS is read, not just its non-zeroness. `--is-ancestor` answers "no" with exit 1 and
# reports a failure to answer -- an unreadable object, a corrupt database, a sha it cannot resolve
# -- with something else. Both becoming `kind=checkout` would invite Step 4 to rebase or
# reset a repository whose history it could not read in the first place; the only safe reading of
# "git could not tell me" is that nothing about the checkout is known.
mb_err=$("${GIT}" -C "${repo_path}" merge-base --is-ancestor "${head_sha}" HEAD 2>&1)
mb_status=$?
if [ "${mb_status}" -eq 1 ]; then
  local_head=$("${GIT}" -C "${repo_path}" rev-parse HEAD 2>/dev/null || echo "unreadable")
  fail_checkout "the PR's head ${head_sha} is not an ancestor of local HEAD ${local_head} -- history diverged (someone pushed, or a rebase happened underneath this checkout)"
elif [ "${mb_status}" -ne 0 ]; then
  fail "could not determine whether ${head_sha} is an ancestor of local HEAD in ${repo_path} -- git merge-base --is-ancestor exited ${mb_status} (git said: ${mb_err}); refusing to read an unanswerable ancestry as a divergence"
fi

echo "PREFLIGHT_OK head_ref=${head_ref} head_sha=${head_sha}"
