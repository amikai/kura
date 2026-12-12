#!/usr/bin/env bash
#
# push-round.sh <repo-path> <owner> <repo> <pr> <state-file> [confirmed-sha ...]
#
# close-round.sh runs this script (`bash push-round.sh ...`) as its push stage, under its per-PR
# close lock. sandbox.excludedCommands matches only that outer close-round.sh command.
#
# The push step of the round close: validate the checkout against the PR's head, confirm the pending
# push range matches exactly the round's pushable stack (the trailing <confirmed-sha ...> args --
# already unioned with any explicit override-marker shas by the caller), then push. Canonical ranges
# come only from intrinsic raw commit `parent` headers and ignore replacement refs and legacy grafts.
# Also covers
# both "already pushed" resume shapes: an interrupted close whose push already landed, verified
# either against this call's own non-empty confirmed list, or -- when that list is itself
# empty (the resume shape where every proceeding commit is already reachable from the remote) --
# against the durable push_base/push_stack pair this script itself wrote at the prior push. Both
# shapes check the same two directions the normal push path does, both against the range the push
# introduced (`push_base..head_sha`) and both against the same list: it holds nothing that was
# never authorized, AND it holds everything that was. Authorized is this call's confirmed list
# unioned with the `push_stack` the prior push recorded, so a commit that LEFT the range after
# being recorded as pushed -- a force-push that rewound the branch -- is as loud as one that never
# arrived. Reachability is not a substitute for either -- an unverified commit riding
# above the confirmed ones is still an ancestor of the remote head, and so is a confirmed commit
# that some EARLIER round pushed, which is why the second direction is a range membership test
# and not `merge-base --is-ancestor`.
#
# Writes its state-file fields itself, so no caller has to remember them: `push_base` and
# `push_stack` before the push (the durable resume anchor), then `head_sha` and `run_id=null` after
# a push actually lands OR after either ALREADY_PUSHED path verifies the remote already has it.
# Those fields identify the automatic current-head review without a trigger transaction. Thus an interrupt
# between a push landing and this write can never strand `head_sha` at a stale round's value with
# no writer left to backfill it on resume.
# Abbreviated shas in the confirmed list or in `push_stack` are normalized to full length before any
# set comparison, so a caller that records a short sha does not get a spurious PUSH_FAILED.
#
# Because it writes those fields, it also REFUSES TO PUSH against a state file it cannot record the
# result into: the root shape is asserted up front, and each produced temp is asserted
# again before it is installed, both through lib.sh's `state_shape_ok`. Root-object only -- this
# script never reads `ledger` or `extra_commits`, so requiring either would refuse a file that is
# perfectly readable for what it does. Refusing before the push rather than after is the point: a
# push that lands with no durable record of what it contained cannot be resumed cleanly.
#
# Honors GH_BIN / GIT_BIN env overrides (default gh / git) so tests can stub both.
#
# A retry is bounded by the durable push_base/push_stack written before the push and
# the two-direction ALREADY_PUSHED verification.
#
# Output (one of, on stdout):
#   PUSHED head_sha=<new local HEAD, now on the remote> remote=<name> stack=<comma-separated shas>
#   ALREADY_PUSHED head_sha=<remote head>          # nothing to push, verified clean resume
#   PUSH_FAILED detail=<...>
#
# Every line above is exactly one stdout line, always -- including PUSH_FAILED. `fail()` itself
# flattens any embedded newlines out of `detail` before printing, so a multi-line failure cause
# (a `git push` stderr block from a rejected hook, non-fast-forward, or auth failure -- the one
# call site that reaches the network) still prints as a single line. The individual `tr '\n' ' '`
# wraps at the other fail() call sites below are belt-and-braces, not the
# only thing enforcing the invariant.
#
# Exit 0 on PUSHED/ALREADY_PUSHED, 2 on PUSH_FAILED.

set -uo pipefail
umask 077

GH="${GH_BIN:-gh}"
GIT="${GIT_BIN:-git}"
range_pid_file=""
range_output_file=""
tmp_state=""
cleanup() {
  [ -z "${range_pid_file}" ] || rm -f -- "${range_pid_file}"
  [ -z "${range_output_file}" ] || rm -f -- "${range_output_file}"
  [ -z "${tmp_state}" ] || rm -f -- "${tmp_state}"
}
trap cleanup EXIT

usage="usage: push-round.sh <repo-path> <owner> <repo> <pr> <state-file> [confirmed-sha ...]"
repo_path="${1:?$usage}"
owner="${2:?$usage}"
repo="${3:?$usage}"
pr="${4:?$usage}"
state_file="${5:?$usage}"
shift 5

fail() {
  # Flatten embedded newlines here, once, for every call site -- not just the ones that already
  # wrap their own interpolated value in `tr '\n' ' '` below. `git push`'s stderr (the call site
  # that reaches the network, at the bottom of this script) is the one value here that can span
  # several lines (remote hook rejection, non-fast-forward, auth failure all print multi-line
  # blocks), and the header above promises PUSH_FAILED as ONE stdout line. Newlines only -- not
  # `\r` -- git push suppresses progress output when stderr is not a tty, so no carriage returns
  # reach this path in practice, and collapsing them would be a different, unneeded change.
  local line
  line="PUSH_FAILED detail=$(printf '%s' "$1" | tr '\n' ' ')"
  echo "${line}"
  exit 2
}

script_dir=$(cd "$(dirname "${BASH_SOURCE[0]}")" >/dev/null 2>&1 && pwd) \
  || fail "could not resolve this script's own directory to locate lib.sh"
# shellcheck source=lib.sh
. "${script_dir}/lib.sh" || fail "could not source lib.sh from ${script_dir}"
range_helper="${script_dir}/raw-commit-ancestors.py"
[ -x "${range_helper}" ] || fail "raw commit range helper is not executable: ${range_helper}"

RAW_RANGE=""
raw_range() {  # <base-full-sha> <head-full-sha>
  local base="$1" head="$2" helper_status
  RAW_RANGE=""
  [ -z "${range_pid_file}" ] || rm -f -- "${range_pid_file}"
  [ -z "${range_output_file}" ] || rm -f -- "${range_output_file}"
  range_pid_file=$(mktemp "${TMPDIR:-/tmp}/copilot-range-cat-file.XXXXXX") || return 1
  range_output_file=$(mktemp "${TMPDIR:-/tmp}/copilot-range-output.XXXXXX") || return 1
  chmod 600 "${range_pid_file}" "${range_output_file}" 2>/dev/null || return 1
  "${range_helper}" --range "${repo_path}" "${base}" "${head}" "${range_pid_file}" \
    "${range_output_file}" >/dev/null 2>&1
  helper_status=$?
  [ "${helper_status}" -eq 0 ] || return 1
  [ ! -s "${range_pid_file}" ] || return 1
  LC_ALL=C awk '
    length($0) != 40 || $0 !~ /^[0-9a-f]+$/ || seen[$0]++ { exit 1 }
    previous != "" && $0 < previous { exit 1 }
    { previous=$0 }
  ' "${range_output_file}" || return 1
  RAW_RANGE=$(cat -- "${range_output_file}") || return 1
  rm -f -- "${range_pid_file}" "${range_output_file}"
  range_pid_file=""
  range_output_file=""
}

[ -f "${state_file}" ] || fail "state file not found: ${state_file}"

# The state file must be a single JSON object before any write: the bare `jq … > tmp && mv tmp`
# shape asserts nothing, and unlike its siblings this script reaches
# `write_head_sha` on the main post-push path without first READING a required field -- the reads it
# does have are on the ALREADY_PUSHED resume branch only. `close-round-metrics.sh` and
# record-challenger.sh are protected incidentally by such a read; this script has no such read.
# Verified against a real checkout with `gh` stubbed, without this guard:
#
#   null root:    PUSHED head_sha=… exit 0, and the state file left as exactly
#                 {push_base, push_stack, head_sha} -- `.field = value` constructs a fresh object out
#                 of a null root, so `baseline`, `round`, `phase`, `session_head` and the entire
#                 ledger were gone.
#   empty file:   PUSHED head_sha=… exit 0, and the state file still 0 bytes -- jq exits 0 with no
#                 output, the redirect leaves an empty temp, and `mv` installs it.
#
# Both happen AFTER `git push` has already landed, which is what makes this the most consequential of
# the three sibling issues: the commits are on the remote, but `head_sha`, `push_base` and
# `push_stack` -- the durable record of what that push contained -- are gone, so the cross-resume
# push-range check has nothing left to verify against.
#
# Root-object only: no field mode. This script never touches `ledger` or `extra_commits`, and
# requiring either would refuse a state file that is perfectly readable for what this script does.
state_shape_ok "${state_file}" \
  || fail "state file is not a single JSON object: ${state_file} -- an empty file, a JSON null root, a non-object root (array/string/number/bool), two or more concatenated JSON documents, or unparseable content. Refusing to push against a state file this script cannot record the result into"

# Normalize newline-separated hexadecimal object ids in $1 to full 40-char form; result lands in
# NORMALIZED_SHAS. Every set comparison below pits a supplied list against full ids from the raw
# range helper, so an ABBREVIATED sha that names exactly the right commit must normalize first.
# Without it, a ledger sha recorded as `f87344f` passes through into the pushable stack, and
# this script reports a spurious PUSH_FAILED for a commit that was in fact confirmed. Nothing in the
# contract requires a canonical length, so normalize here rather than trusting every caller to.
#
# `$2` picks the policy for a sha this checkout cannot resolve:
#   strict (default) -- fail loud. Right for the caller's own confirmed list: an unresolvable sha
#     there means this call was handed a commit that does not exist here, and a set check that
#     silently dropped it would be vacuous.
#   soft            -- keep the value as-is and let the set comparison report it. Right for
#     `push_stack`, which is a HISTORICAL record of a past push: its shas can legitimately stop
#     resolving (a rebase elsewhere, gc, a different worktree), and failing on that would replace
#     the real diagnostic ("recorded as pushed but never reached the remote" / "unverified commit in
#     the range") with a less useful one about resolvability.
#
# **Call this in the caller's shell, never inside `$( )`** -- fail() exits, and in a subshell that
# would only end the subshell, capturing the diagnostic into the variable while the script carried
# on with a half-built list.
RESOLVED_COMMIT=""
resolve_commit_ref() {
  local ref="$1" matches match_n obj_type
  RESOLVED_COMMIT=""
  [[ "${ref}" =~ ^[0-9a-f]{4,40}$ ]] || return 1
  matches=$("${GIT}" -C "${repo_path}" rev-parse --disambiguate="${ref}" 2>/dev/null) \
    || return 1
  match_n=$(printf '%s' "${matches}" | grep -c . || true)
  [ "${match_n}" -eq 1 ] || return 1
  [[ "${matches}" =~ ^[0-9a-f]{40}$ ]] || return 1
  obj_type=$("${GIT}" --no-replace-objects -C "${repo_path}" cat-file -t "${matches}" 2>/dev/null) \
    || return 1
  [ "${obj_type}" = commit ] || return 1
  RESOLVED_COMMIT="${matches}"
}

NORMALIZED_SHAS=""
normalize_shas() {
  local input="$1" policy="${2:-strict}" s out=""
  while IFS= read -r s; do
    [ -z "${s}" ] && continue
    if resolve_commit_ref "${s}"; then
      out="${out}${RESOLVED_COMMIT}"$'\n'
    elif [ "${policy}" = "soft" ]; then
      out="${out}${s}"$'\n'
    else
      fail "cannot resolve '${s}' to a commit in ${repo_path} (every sha passed to this script must be an unambiguous hexadecimal commit object id in this checkout)"
    fi
  done <<<"${input}"
  NORMALIZED_SHAS="${out}"
}

# Write head_sha to the state file, idempotently -- shared by each confirming path: both verified
# ALREADY_PUSHED resume paths and the post-push write. Uses its
# own local temp file rather than the file-level `tmp_state` the EXIT trap tracks: that trap only
# ever sees whatever `${tmp_state}` currently names, so a helper using a different local name must
# clean up after itself on every exit path rather than relying on the trap.
write_head_sha() {
  local sha="$1" tmp
  tmp=$(mktemp "$(dirname "${state_file}")/.push-round-head.XXXXXX")
  if jq --arg head "${sha}" '
      .head_sha = $head | .run_id = null
    ' "${state_file}" > "${tmp}"; then
    # Validate the PRODUCED temp before installing it. `if jq ...` is not this check: jq exits 0 on
    # empty input having written nothing, so an empty producer takes the success branch and the `mv`
    # installs a 0-byte file over the state file. That is how this loop's own state file can reach 0
    # bytes, and here it would land immediately after a successful `git push`.
    if ! state_shape_ok "${tmp}"; then
      rm -f "${tmp}"
      fail "the head_sha write produced an invalid or empty state file -- refusing to install it (original left untouched)"
    fi
    mv "${tmp}" "${state_file}" || { rm -f "${tmp}"; fail "failed to move updated state file into place"; }
  else
    rm -f "${tmp}"
    fail "failed to write head_sha to state file"
  fi
}

# 1. Branch and repo match the PR head.
head_facts=$("${GH}" api --hostname github.com "repos/${owner}/${repo}/pulls/${pr}" \
  --jq '[.head.ref, .head.sha, .head.repo.full_name] | @tsv') \
  || fail "failed to fetch PR head facts"
IFS=$'\t' read -r head_ref head_sha head_repo <<<"${head_facts}"
[ -n "${head_ref}" ] && [ -n "${head_sha}" ] && [ -n "${head_repo}" ] \
  || fail "PR head facts incomplete: ref='${head_ref}' sha='${head_sha}' repo='${head_repo}'"

current_branch=$("${GIT}" -C "${repo_path}" branch --show-current) \
  || fail "could not read current branch in ${repo_path}"
[ "${current_branch}" = "${head_ref}" ] \
  || fail "checkout branch '${current_branch}' does not match PR head ref '${head_ref}'"
[ "${head_repo}" = "${owner}/${repo}" ] \
  || fail "PR head lives in ${head_repo}, not ${owner}/${repo} (fork head is out of scope by design)"

# 2. Resolve which local remote points at head_repo on github.com -- host AND normalized
# owner/repo path must both match; a same-path mirror on a non-github.com host must never match.
remote_name=""
remote_list=""
while read -r name url; do
  # Redact userinfo before it ever reaches remote_list -- this diagnostic string flows straight
  # into PUSH_FAILED (see below), which close-round.sh echoes verbatim into the transcript and state
  # file, so a token embedded as the password in a remote URL's userinfo must never appear
  # here. Only the host/path matter for diagnosis; the matching logic below still uses the
  # unredacted ${url}.
  redacted_url=$(printf '%s' "${url}" | sed -E 's#(://)[^/@]+@#\1#')
  remote_list="${remote_list}${name}=${redacted_url}, "
  # Host: scheme://[user@]host[:port]/... captures the host between the scheme and the first
  # '/' or ':'; scp-style git@host:owner/repo captures the host between '@' and ':'. `t` skips
  # the second substitution once the first one already matched. Separate `-e` flags, not a
  # single `;`-joined script: BSD sed (macOS) reads a bare `t`'s optional label through to
  # end-of-line, so a semicolon after it is swallowed as part of the label instead of ending the
  # command -- GNU sed accepts either form, so `-e` per command is the portable one.
  host=$(printf '%s' "${url}" \
    | sed -E -e 's#^[a-z][a-z0-9+.-]*://([^/@]*@)?([^/:]+).*#\2#' -e t \
          -e 's#^git@([^:]+):.*#\1#' \
    | tr '[:upper:]' '[:lower:]')
  normalized=$(printf '%s' "${url}" \
    | sed -E 's#\.git$##; s#^[a-z][a-z0-9+.-]*://[^/]+/##; s#^git@[^:]+:##; s#^https?://[^/]+/##' \
    | tr '[:upper:]' '[:lower:]')
  if [ "${host}" = "github.com" ] \
     && [ "${normalized}" = "$(printf '%s' "${head_repo}" | tr '[:upper:]' '[:lower:]')" ]; then
    remote_name="${name}"
    break
  fi
done < <("${GIT}" -C "${repo_path}" remote -v | awk '/\(push\)$/ {print $1, $2}')

[ -n "${remote_name}" ] \
  || fail "no github.com remote matches head_repo ${head_repo}; remotes found: ${remote_list%, }"

# 3. The fetched PR head and observed local HEAD become the intrinsic range endpoints below.
# Local HEAD is normally ahead because this round's own fix commits sit on top of the remote.

# 4. The pushed commit range must match exactly the round's pushable stack -- or the push already
# landed via an earlier, interrupted close. Fetch the head_ref from the resolved remote (never a
# hardcoded origin) to refresh the local view of the remote branch before the range check and push.
# This is not stale-checkout recovery -- non-standard or torn checkouts are outside SKILL.md's
# promise boundary. The fetch provides the remote endpoint and makes its object available locally;
# its result is compared against the API head immediately below.
"${GIT}" -C "${repo_path}" fetch "${remote_name}" "${head_ref}" \
  || fail "git fetch ${remote_name} ${head_ref} failed"

# What the fetch actually found has to be the head the API described, or every range below is
# computed against a commit the remote has already moved past. The window is real: the head facts
# are read from the API at the top of this script and the fetch happens here, so a push landing
# between them leaves `head_sha` naming A while the remote holds B. The set checks would then
# verify `push_base..A`, report ALREADY_PUSHED, and write A back as the head -- blessing a resume
# against a remote carrying commits nobody confirmed. Fail closed instead: this is a race, not a
# state the caller can fix by trying harder, and the next call reads fresh head facts.
fetched_head=$("${GIT}" -C "${repo_path}" rev-parse FETCH_HEAD 2>/dev/null) \
  || fail "could not read FETCH_HEAD after fetching ${head_ref} from ${remote_name}"
[ "${fetched_head}" = "${head_sha}" ] \
  || fail "the PR head read from the API is ${head_sha}, but fetching ${head_ref} from ${remote_name} found ${fetched_head} -- the remote moved between the two reads, so nothing here describes what is actually on the branch"
local_head=$("${GIT}" -C "${repo_path}" rev-parse HEAD 2>/dev/null) \
  || fail "could not read local HEAD in ${repo_path}"
[[ "${local_head}" =~ ^[0-9a-f]{40}$ ]] \
  || fail "local HEAD is not a full commit object id: ${local_head}"
raw_range "${head_sha}" "${local_head}" \
  || fail "could not derive an intrinsic raw commit range from PR head ${head_sha} to local HEAD ${local_head}"
pushed_range="${RAW_RANGE}"
# -u, not plain sort: a duplicate SHA can appear more than once when one commit addresses several
# comments. The intrinsic range is already unique; normalize supplied ids before sorting so an
# abbreviated id compares equal to the helper's full-length output. LC_ALL=C keeps normalized lists
# in the helper's bytewise order; on PUSHED, that order reaches stdout.
normalize_shas "$(printf '%s\n' "$@" | sed '/^$/d')"
confirmed=$(printf '%s' "${NORMALIZED_SHAS}" | sed '/^$/d' | LC_ALL=C sort -u)

if [ -z "${pushed_range}" ]; then
  # Local HEAD already equals head_sha -- nothing left to push. This may be a resume of an
  # earlier close whose push already landed before an interrupt hit later in the round.
  if [ -z "${confirmed}" ]; then
    # This call's own pushable stack is itself empty (every proceeding commit is already
    # reachable from the remote) -- verify against the durable pair recorded at push time
    # instead of vacuously accepting "nothing to check".
    push_base=$(jq -r '.push_base // empty' "${state_file}")
    normalize_shas "$(jq -r 'if (.push_stack | type) == "array" then .push_stack[] else empty end' "${state_file}")" soft
    push_stack=$(printf '%s' "${NORMALIZED_SHAS}" | sed '/^$/d' | LC_ALL=C sort -u)
    if [ -z "${push_base}" ] || [ -z "${push_stack}" ]; then
      fail "push_base or push_stack missing from state file; cannot verify an already-landed push with no confirmed list"
    fi
    resolve_commit_ref "${push_base}" \
      || fail "push_base '${push_base}' does not resolve to an unambiguous hexadecimal commit object id in ${repo_path}, so the landed range cannot be recomputed"
    push_base="${RESOLVED_COMMIT}"
    raw_range "${push_base}" "${head_sha}" \
      || fail "could not derive the intrinsic raw commit range from push_base '${push_base}' to PR head ${head_sha}"
    actual_range="${RAW_RANGE}"
    extra=$(LC_ALL=C comm -23 <(LC_ALL=C printf '%s\n' "${actual_range}") <(LC_ALL=C printf '%s\n' "${push_stack}"))
    missing=$(LC_ALL=C comm -13 <(LC_ALL=C printf '%s\n' "${actual_range}") <(LC_ALL=C printf '%s\n' "${push_stack}"))
    if [ -n "${extra}" ]; then
      fail "push_base..head_sha contains unverified commit(s): $(printf '%s' "${extra}" | tr '\n' ' ')"
    fi
    if [ -n "${missing}" ]; then
      fail "push_stack sha(s) recorded as pushed never reached the remote: $(printf '%s' "${missing}" | tr '\n' ' ')"
    fi
    write_head_sha "${head_sha}"
    already_line="ALREADY_PUSHED head_sha=${head_sha}"
    echo "${already_line}"
    exit 0
  fi

  # The current intrinsic pending range is empty. Verify the historical landed range against the
  # complete durable and confirmed authorization set.

  # An empty current range proves nothing remains pending, but it does not identify what the prior
  # push introduced. Recompute the historical intrinsic range from the durable anchor and compare
  # the complete set, just as the empty-confirmed branch does.
  push_base=$(jq -r '.push_base // empty' "${state_file}")
  [ -n "${push_base}" ] \
    || fail "the confirmed commit(s) are already on the remote but the state file has no push_base, so the range they landed in cannot be checked for unverified commits; this script writes push_base immediately before every push it makes, so its absence means this push did not come from here"
  resolve_commit_ref "${push_base}" \
    || fail "push_base '${push_base}' does not resolve to an unambiguous hexadecimal commit object id in ${repo_path}, so the landed range cannot be recomputed"
  push_base="${RESOLVED_COMMIT}"

  # `soft`, as in the empty-confirmed branch: push_stack is a historical record whose shas can stop
  # resolving. It joins `confirmed` rather than replacing it because a resumed close may hand
  # over a narrower list than the one actually pushed; a commit authorized at push time stays
  # authorized. What neither list contains was never confirmed by anyone.
  normalize_shas "$(jq -r 'if (.push_stack | type) == "array" then .push_stack[] else empty end' "${state_file}")" soft
  authorized=$(printf '%s\n%s\n' "${confirmed}" "${NORMALIZED_SHAS}" | sed '/^$/d' | LC_ALL=C sort -u)
  raw_range "${push_base}" "${head_sha}" \
    || fail "could not derive the intrinsic raw commit range from push_base '${push_base}' to PR head ${head_sha}"
  landed_range="${RAW_RANGE}"
  extra=$(LC_ALL=C comm -23 <(LC_ALL=C printf '%s\n' "${landed_range}") <(LC_ALL=C printf '%s\n' "${authorized}"))
  if [ -n "${extra}" ]; then
    fail "push_base..head_sha contains unverified commit(s): $(printf '%s' "${extra}" | tr '\n' ' ')"
  fi

  # The other direction, which ancestry alone cannot prove: being an ancestor of
  # head_sha only says a commit is somewhere in remote history, not that THIS round's push put it
  # there. With `push_base == head_sha` the range is empty, so the extra check above passes
  # vacuously while every confirmed sha still satisfies `--is-ancestor` from an earlier round --
  # ALREADY_PUSHED on a round whose commits demonstrably never landed. The exact-set gate the
  # header promises is two-directional.
  #
  # Against `authorized`, not `confirmed`: comparing only `confirmed` in this direction would make
  # the gate two-directional on one of its two lists. A commit THIS script recorded as pushed can
  # leave `push_base..head_sha` -- a force-push that rewound the branch -- and with the current
  # call's own confirmed sha still in range, both comparisons would come up empty and the round
  # would read as a clean resume with a commit that is no longer on the remote. It also makes this
  # branch agree with the empty-confirmed branch above, which compares push_stack in both
  # directions.
  #
  # The `soft` normalization above means an unresolvable push_stack sha is compared verbatim and so
  # counts as missing here. That is the same answer the empty-confirmed branch gives, and it is the
  # right one for a durable record of what was pushed: unreadable is not verified.
  missing=$(LC_ALL=C comm -13 <(LC_ALL=C printf '%s\n' "${landed_range}") <(LC_ALL=C printf '%s\n' "${authorized}"))
  if [ -n "${missing}" ]; then
    fail "authorized commit(s) are not in the range this push introduced (push_base..head_sha): $(printf '%s' "${missing}" | tr '\n' ' ')"
  fi

  write_head_sha "${head_sha}"
  already_line="ALREADY_PUSHED head_sha=${head_sha}"
  echo "${already_line}"
  exit 0
fi

# pushed_range is non-empty (the normal case) -- assert the two sets are exactly equal.
extra=$(LC_ALL=C comm -23 <(LC_ALL=C printf '%s\n' "${pushed_range}") <(LC_ALL=C printf '%s\n' "${confirmed}"))
missing=$(LC_ALL=C comm -13 <(LC_ALL=C printf '%s\n' "${pushed_range}") <(LC_ALL=C printf '%s\n' "${confirmed}"))
if [ -n "${extra}" ]; then
  fail "unconfirmed commit(s) in push range: $(printf '%s' "${extra}" | tr '\n' ' ')"
fi
if [ -n "${missing}" ]; then
  fail "confirmed commit(s) missing from push range: $(printf '%s' "${missing}" | tr '\n' ' ')"
fi

# 5. Record the pre-push base and this push's exact stack, THEN push -- this durable pair is the
# anchor a later resume uses to recompute exactly what this push introduced (see the
# empty-confirmed branch above). The temp file is created in the state file's own directory, not
# TMPDIR -- mv is only an atomic rename when source and destination share a filesystem, and TMPDIR
# is often a separate tmpfs (e.g. on Linux deploy hosts) from wherever the repo/state file lives.
tmp_state=$(mktemp "$(dirname "${state_file}")/.push-round-state.XXXXXX")
pushed_json=$(printf '%s\n' "${pushed_range}" | jq -R -s 'split("\n") | map(select(length > 0))')
if jq --arg base "${head_sha}" --argjson stack "${pushed_json}" \
  '.push_base = $base | .push_stack = $stack' "${state_file}" > "${tmp_state}"; then
  # Same install-time check as write_head_sha's, and for the same reason: an empty producer exits 0,
  # so the `if` above cannot distinguish "wrote the update" from "wrote nothing". Losing this pair is
  # worse than losing head_sha alone -- it is the anchor a later resume uses to recompute exactly what
  # the push introduced, and this write happens just BEFORE the push, so an install here would leave
  # nothing to recover from once the push lands.
  state_shape_ok "${tmp_state}" \
    || fail "the push_base/push_stack write produced an invalid or empty state file -- refusing to install it (original left untouched)"
  mv "${tmp_state}" "${state_file}" || fail "failed to move updated state file into place"
else
  fail "failed to write push_base/push_stack to state file"
fi

# push_err carries no credential to redact (unlike remote_list at :65): the push targets a
# resolved remote NAME, not an inline-credential URL, and git anonymizes transport-layer userinfo
# (transport_anonymize_url) before it reaches stderr -- verified on git 2.50.1 that a
# user:token@host remote's push error prints the host/path without the token. Credential helpers
# also return secrets over the git-credential key-value protocol, not stderr. So this fail
# "${push_err}" introduces no leak vector and needs no redaction by design.
if ! push_err=$("${GIT}" -C "${repo_path}" push "${remote_name}" "HEAD:${head_ref}" 2>&1); then
  fail "${push_err}"
fi

new_head=$("${GIT}" -C "${repo_path}" rev-parse HEAD)

# 6. Record head_sha here rather than leaving it to the caller. It is the head this push just
# landed -- the same value `push_base..head_sha` must recompute to `push_stack` for the resume
# check above, and the end of the `session_head..head_sha` range the orchestrator's convergence
# metric measures. A stale value makes that metric range empty and silently produces a zero
# delta. It is written after the push has actually
# succeeded (writing it earlier would claim a remote head that may never exist). The two verified
# ALREADY_PUSHED paths above call the same helper for the same reason: an interrupt between a push
# landing and this write must not strand the round with no writer left to backfill it on resume.
write_head_sha "${new_head}"

pushed_line="PUSHED head_sha=${new_head} remote=${remote_name} stack=$(printf '%s' "${confirmed}" | tr '\n' ',' | sed 's/,$//')"
echo "${pushed_line}"
