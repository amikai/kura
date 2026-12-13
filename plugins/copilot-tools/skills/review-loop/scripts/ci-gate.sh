#!/usr/bin/env bash
#
# ci-gate.sh <owner> <repo> <head_sha>
#
# The CI gate: bounded poll for check-runs / legacy-status /
# workflow-runs completeness (with the own-Copilot-run exclusion -- applied symmetrically to BOTH
# the "Running Copilot Code Review" workflow run itself AND the copilot-pull-request-reviewer
# check-run that run's job produces, everywhere either is counted or judged -- and the legacy
# total_count==0 / zero-workflow-runs grace-period "not applicable" handling), then a single fetch
# of every failing/blocking signal with log excerpts already pulled. Does NOT classify simple vs complex --
# the orchestrator does that (SKILL.md Step 5). This
# script's job stops at: is CI even readable, is it still running, and if it's done, exactly what
# failed.
#
# OBSERVED SIGNALS ONLY -- what CI_GREEN does and does not mean. Every read below starts from
# <head_sha>: the check-runs posted for that commit, the legacy commit statuses posted for it, and
# the workflow runs whose head_sha it is. TWO reads are keyed one step further out, both on ids that
# same commit-scoped response returned: a failing check-run's own output, by `check_run_id`, and its
# Actions log (`gh run view`), by `run_id`. Neither reaches anything the head sha did not already
# name. The distinction is written down because the contract test enumerates every `gh` call and
# requires each to carry one of those keys -- earlier wording and tests named
# `check_run_id` alone and left the `run_id` read undescribed and unchecked. This script never
# reads the branch's protection rules,
# its required status checks, or any ruleset, and never asks the PR whether it is mergeable. So
# CI_GREEN means "every APPLICABLE signal that posted for this commit is clean" -- NOT "this PR is
# ready to merge", and not "everything that posted" either. Two different things fall outside it,
# and a caller reading `green` more widely than this is reading something the gate never checked.
#
# NOT REQUIRED-BUT-ABSENT: a check that has never reported for this commit at all (a workflow whose
# trigger did not match, a required context whose integration is disconnected, a check deleted from
# the repo but still required) is invisible here and does not hold the gate.
#
# NOT THIS LOOP'S OWN REVIEW MACHINERY: the `copilot-pull-request-reviewer` check-run and the
# "Running Copilot Code Review" workflow run are excluded by name above, so they can post -- and can
# post a failure -- without holding the gate. That is deliberate: this gate answers "did this
# round's commits break something", and the review job's own outcome is the loop's business rather
# than the branch's. But it means "every signal that posted" was always wider than the truth.
#
# That is deliberate, not an omission awaiting a fix. Three reasons, in the order they matter:
# reading protection rules needs an admin-scoped token on many repos, and this loop is designed to
# run with whatever `gh auth` the maintainer already has; a required-but-absent check is a repo
# configuration fault that GitHub's own merge button reports far better than a review loop can, and
# it does not become true or false because of anything this loop pushed; and the loop's own
# termination gate is about "did this round's commits break something", which is exactly the
# observed-signal question. Callers that need mergeability must ask GitHub for it -- do not read
# this script's CI_GREEN as an answer to a question it never asked.
#
# This header is where that boundary is STATED, and the only place. SKILL.md's termination gate
# points here for it and keeps only the consequence it owns.
#
# Honors GH_BIN env override (default gh) so tests can stub it.
# Honors POLL_MAX / POLL_INTERVAL / GRACE_ITERATIONS (defaults 20 / 15 / 4) and SETTLE_ITERATIONS
# (default 2, positive decimal up to 9 digits). Applicable workflow/check ID sets must match across
# consecutive complete cadence polls before green; pending or changed IDs reset stability. This adds
# one default 15s interval to a stable nonempty green path, within the existing POLL_MAX budget.
# Empty sets retain the registration grace alone. Final-fetch identity changes return CI_PENDING;
# failures/errors still classify even if settling expires. This cannot cover signals that never post.
#
# Output (one of, on stdout):
#   CI_GREEN head=<sha>
#   CI_PENDING checks=<compact JSON array of names/labels still not settled> head=<sha>
#   CI_CHECK_ERROR detail=<...>
#   CI_FAILING failing_checks=<json array of {name,conclusion,run_id,check_run_id,html_url,log_excerpt}> legacy_failing=<json array of {context,description,target_url}> bad_workflow_runs=<json array of {name,id,conclusion,html_url}> head=<sha>
#
# `head=<sha>` is the commit this run actually measured -- the argument, echoed back on all three
# MEASURING tokens so a caller can bind the verdict to a commit instead of to its own memory of
# which sha it passed in. CI_CHECK_ERROR carries no `head=`: it reports a gate that could not be
# read at all, including exits taken before any read against that sha happened.
#
# What this does NOT establish is that the commit is the PR's head. This script measures whatever
# it is handed and never asks GitHub what the head is, so a caller that passes a stale sha gets a
# green for a stale sha, correctly labelled. That sentence is the whole of this boundary, and it is
# the only part of it this header owns.
#
# Its callers close the gap, and NEITHER rule is restated here: close-round.sh binds this `head=`
# to its own live PR-head read, and SKILL.md Step 6's termination gate
# settles freshness -- whether the commit is still the head, whether anything has reviewed it, and
# whether it is the one the round pushed. Read them there.
#
# This header is a pointer to that rule, not a copy of it.
#
# Exit: 0 CI_GREEN, 1 CI_PENDING, 2 CI_CHECK_ERROR, 3 CI_FAILING (the orchestrator classifies it).
#
# Read-only: it writes nothing and takes no state file.

set -uo pipefail

GH="${GH_BIN:-gh}"

# Reject malformed calls before any value can reach GitHub.
[ "$#" -eq 3 ] || { echo "CI_CHECK_ERROR detail=usage"; exit 2; }

owner="$1"
repo="$2"
head_sha="$3"

script_dir=$(cd "$(dirname "${BASH_SOURCE[0]}")" >/dev/null 2>&1 && pwd) \
  || { echo "CI_CHECK_ERROR detail=could not resolve this script's own directory to locate lib.sh"; exit 2; }
# shellcheck source=lib.sh
. "${script_dir}/lib.sh" \
  || { echo "CI_CHECK_ERROR detail=could not source lib.sh from ${script_dir}"; exit 2; }

if ! github_owner_ok "${owner}" || ! github_repo_ok "${repo}" \
   || ! [[ "${head_sha}" =~ ^[0-9a-f]{40}$ ]]; then
  echo "CI_CHECK_ERROR detail=usage"
  exit 2
fi

# Capture the complete outcome before exposing it.
run_body() {

poll_max="${POLL_MAX:-20}"
poll_interval="${POLL_INTERVAL:-15}"
grace_iterations="${GRACE_ITERATIONS:-4}"
settle_iterations="${SETTLE_ITERATIONS-2}"
if ! [[ "${settle_iterations}" =~ ^[1-9][0-9]{0,8}$ ]]; then
  echo "CI_CHECK_ERROR detail=invalid SETTLE_ITERATIONS"
  exit 2
fi

# Shared jq predicate: is this check-run the one this loop's own Copilot review run produces?
# Matched by name (copilot-pull-request-reviewer) TOGETHER WITH its parent workflow run being one
# of the "Running Copilot Code Review" / actor Copilot runs identified from $ids (the caller's
# workflow-runs snapshot) -- not by name alone, so a legitimately-named third-party check-run can't
# be silently dropped. The parent run id is parsed from the /<owner>/<repo>/actions/runs/<id>/
# segment of details_url, the same way the run_id association below already does. Binding the
# repo path (not just "/actions/runs/") is what actually excludes a same-named third-party
# check-run hosted elsewhere: "/actions/runs/<id>/" is GitHub's URL shape for ANY repo's Actions
# runs, not just this one, so a bare "/actions/runs/" anchor would match a third-party
# check-run's own details_url whenever its run number collides with one of $ids. Binding
# owner/repo alone leaves two holes:
# (1) a foreign host serving the identical /<owner>/<repo>/actions/runs/<id>/ path (nothing would
# pin the pattern to github.com), and (2) a bare owner/repo match with no string-start anchor
# matches a github.com URL for this owner/repo embedded inside another host's query string (e.g.
# https://evil.example.com/x?u=https://github.com/o/r/actions/runs/999/job/1). The pattern is
# therefore anchored to BOTH the absolute string start (`\A`) AND the literal https://github.com/
# host. Pinning to github.com is deliberately in scope: SKILL.md's "Outside this matrix is
# by-design unsupported" section already puts a GitLab mirror, a self-hosted GHES instance, and any
# non-github.com push remote out of scope for this loop, so there is no GHES case left to
# false-negative. GitHub owner/repo names allow only [A-Za-z0-9_.-]; "." is the one of those that
# is itself a regex metacharacter (it would otherwise match any single character), so
# esc_repo_component escapes it before the value is spliced into the pattern -- hyphens and
# underscores need no
# escaping outside a character class. `capture()` on a non-matching string produces NO output at
# all (not an error, see the failing-check-runs comment further down), so binding it directly with
# `as` would make the WHOLE conjunct produce zero outputs -- not `false` -- and
# `select(... | not)` would then silently drop the entry rather than keep or reject it. Wrapping
# in `[...]` first (same idiom as the run_id extraction below) forces exactly zero-or-one outputs
# so a details_url that doesn't match (third-party app, malformed, or missing entirely) yields
# $rstr == null and the predicate is false, never an error and never a dropped row.
OWN_COPILOT_CHECK_DEF='def esc_repo_component: gsub("\\."; "\\.");
def run_id_pattern($owner; $repo): "\\Ahttps://github\\.com/" + ($owner|esc_repo_component) + "/" + ($repo|esc_repo_component) + "/actions/runs/(?<r>[0-9]+)/";
def is_own_copilot_check($ids; $owner; $repo):
  (.name == "copilot-pull-request-reviewer") and
  ((((.details_url // "") | [(try capture(run_id_pattern($owner; $repo)) catch null)]
      | if length == 0 then null else .[0].r end)) as $rstr |
    if $rstr == null then false else (($rstr | tonumber) as $rid | ($ids | index($rid)) != null) end);
'

# The SHAPE of a slurped list response, checked before anything counts out of it. `--paginate
# --slurp` wraps each page in the outer array, so an answered request always yields at least one
# page carrying the named array; `[]` is ZERO pages, which no answered request produces. Every scan
# below is a `map(...)|length` over `.[].<field>[]`, and every one of them reads zero out of `[]` --
# so a gate that fetched nothing at all came back `CI_GREEN head=<sha>` once the registration grace
# window was exhausted (measured, with both reads stubbed to `[]`). Green for a commit whose checks
# were never read is the single worst answer this script can give.
list_pages_ok() {  # <json> <field>
  printf '%s' "$1" | jq -e --arg f "$2" 'type == "array" and length > 0
      and all(.[]; (.[$f] | type) == "array")' >/dev/null 2>&1
}

# The check-runs endpoint returns the latest run per check SUITE. Each workflow run is its own suite,
# so a workflow that runs again on the same head (for example on `pull_request: edited`) returns its
# old check-run next to the new one. Keep only the newest check-run (highest id) per check identity:
# app + name, plus the workflow id for an Actions check-run, because two workflows can have jobs
# with the same name. A check-run whose run id is not in the head's workflow runs keeps its own id
# as identity and is never merged.
latest_checks() {
  printf '%s\n' "${raw}" "${wf_raw}" | jq -cs --arg owner "${owner}" --arg repo "${repo}" "${OWN_COPILOT_CHECK_DEF}"'
    ([.[1][].workflow_runs[] | {key: (.id | tostring), value: .workflow_id}] | from_entries) as $wfid
    | [[.[0][].check_runs[]]
       | group_by(((.details_url // "") | [(try capture(run_id_pattern($owner; $repo)) catch null)]
                   | if length == 0 then null else .[0].r end) as $r
                  | if $r != null and $wfid[$r] != null then [.app.id, .name, $wfid[$r]] else [.id] end)
       | map(max_by(.id))[]]
    | [{check_runs: .}]'
}

signal_ids() {
  printf '%s\n' "${raw}" "${wf_raw}" | jq -cs --argjson ids "${copilot_run_ids}" \
    --arg owner "${owner}" --arg repo "${repo}" "${OWN_COPILOT_CHECK_DEF}"'
    {checks: ([.[0][].check_runs[]
       | select(is_own_copilot_check($ids; $owner; $repo) | not) | .id] | unique),
     workflows: ([.[1][].workflow_runs[]
       | select(.name != "Running Copilot Code Review" or .actor.login != "Copilot") | .id] | unique)}'
}

previous_signal_ids=""
stable_iterations=0
settled=false
check_error=""
pending_checks='[]'
pending_n=0
legacy_pending_label=""
wf_pending_label=""

# Bounded poll for completion first. A check-run with status != "completed" has conclusion: null
# -- the failing-conclusion query further down would silently see nothing and read that as green,
# even though the check hasn't actually run yet. Check-runs alone are not enough either: a
# workflow that's still active but hasn't materialized a check-run object yet makes the check-runs
# array look empty while a run is genuinely in flight -- so completeness also probes workflow-runs.
for (( i=1; i<=poll_max; i++ )); do
  if raw=$("${GH}" api --hostname github.com --paginate --slurp "repos/${owner}/${repo}/commits/${head_sha}/check-runs?per_page=100") \
     && list_pages_ok "${raw}" check_runs \
     && wf_raw=$("${GH}" api --hostname github.com --paginate --slurp "repos/${owner}/${repo}/actions/runs?head_sha=${head_sha}&per_page=100") \
     && list_pages_ok "${wf_raw}" workflow_runs \
     && copilot_run_ids=$(printf '%s' "${wf_raw}" | jq -c '[.[].workflow_runs[]
          | select(.name == "Running Copilot Code Review" and .actor.login == "Copilot") | .id]') \
     && raw=$(latest_checks) \
     && pending_checks=$(printf '%s' "${raw}" | jq --argjson ids "${copilot_run_ids}" --arg owner "${owner}" --arg repo "${repo}" "${OWN_COPILOT_CHECK_DEF}"' [.[].check_runs[]
          | select(is_own_copilot_check($ids; $owner; $repo) | not)
          | select(.status != "completed") | .name]') \
     && pending_n=$(printf '%s' "${pending_checks}" | jq 'length') \
     && [ "${pending_n}" -eq "${pending_n}" ] 2>/dev/null \
     && total_checks=$(printf '%s' "${raw}" | jq --argjson ids "${copilot_run_ids}" --arg owner "${owner}" --arg repo "${repo}" "${OWN_COPILOT_CHECK_DEF}"' [.[].check_runs[]
          | select(is_own_copilot_check($ids; $owner; $repo) | not)] | length') \
     && [ "${total_checks}" -eq "${total_checks}" ] 2>/dev/null \
     && legacy_raw=$("${GH}" api --hostname github.com "repos/${owner}/${repo}/commits/${head_sha}/status" --jq '[.state, .total_count] | @tsv') \
     && IFS=$'\t' read -r legacy_state legacy_total <<<"${legacy_raw}" \
     && [ -n "${legacy_state}" ] && [ "${legacy_total}" -eq "${legacy_total}" ] 2>/dev/null \
     && wf_total=$(printf '%s' "${wf_raw}" | jq '[.[].workflow_runs[]
          | select(.name != "Running Copilot Code Review" or .actor.login != "Copilot")] | length') \
     && wf_pending_n=$(printf '%s' "${wf_raw}" | jq '[.[].workflow_runs[]
          | select(.name != "Running Copilot Code Review" or .actor.login != "Copilot")
          | select(.status != "completed")] | length') \
     && [ "${wf_total}" -eq "${wf_total}" ] 2>/dev/null \
     && [ "${wf_pending_n}" -eq "${wf_pending_n}" ] 2>/dev/null \
     && current_signal_ids=$(signal_ids); then
    :  # every fetch, parse, and validation this iteration succeeded
  else
    check_error="check-runs, legacy-status, or workflow-runs fetch/parse failed for ${head_sha}"
    break
  fi

  # total_count==0 is GitHub's empty-set default (state defaults to "pending" even though no
  # context has ever posted) -- not applicable, not actually pending.
  legacy_pending=false
  [ "${legacy_total}" != "0" ] && [ "${legacy_state}" = "pending" ] && legacy_pending=true

  # Zero workflow runs AND zero APPLICABLE check-runs (total_checks already excludes this loop's
  # own copilot-pull-request-reviewer check-run, same predicate as pending_checks above) mirrors
  # the legacy total_count==0 default: nothing has ever run against this commit, which is
  # eventually not applicable, not pending. But unlike the legacy-status default, Actions object
  # creation has an observed ~10s lag after a push -- give it a grace period before concluding
  # not-applicable, so a genuinely-about-to-appear check-run isn't false-greened.
  if [ "${wf_total}" = "0" ] && [ "${total_checks}" = "0" ]; then
    if [ "${i}" -le "${grace_iterations}" ]; then
      wf_pending=true
    else
      wf_pending=false
    fi
  else
    wf_pending=false
    [ "${wf_pending_n}" -gt 0 ] && wf_pending=true
  fi

  legacy_pending_label=""
  [ "${legacy_pending}" = true ] && legacy_pending_label="legacy-status"
  wf_pending_label=""
  [ "${wf_pending}" = true ] && wf_pending_label="workflow-runs"

  if [ "${current_signal_ids}" != "${previous_signal_ids}" ]; then
    stable_iterations=0
  fi
  previous_signal_ids="${current_signal_ids}"
  if [ "${pending_n}" -eq 0 ] && [ "${legacy_pending}" = false ] && [ "${wf_pending}" = false ]; then
    stable_iterations=$((stable_iterations + 1))
    if [ "${stable_iterations}" -ge "${settle_iterations}" ] \
       || { [ "${wf_total}" -eq 0 ] && [ "${total_checks}" -eq 0 ]; }; then
      settled=true
      break
    fi
  else
    stable_iterations=0
  fi

  [ "${i}" -lt "${poll_max}" ] && sleep "${poll_interval}"
done

# A fetch/parse failure is not the same thing as "still pending" -- silently retrying it into
# CI_PENDING would let a real outage (auth, rate limit, network) masquerade as a normal
# in-progress wait forever instead of surfacing as the distinct, diagnosable failure it is.
if [ -n "${check_error}" ]; then
  echo "CI_CHECK_ERROR detail=${check_error}"
  exit 2
fi

if [ "${pending_n}" -gt 0 ] || [ -n "${legacy_pending_label}" ] || [ -n "${wf_pending_label}" ]; then
  labels=$(jq -cn --argjson checks "${pending_checks}" --arg legacy "${legacy_pending_label}" --arg workflow "${wf_pending_label}" '
    $checks + [$legacy,$workflow] | map(select(length>0))') || {
    echo "CI_CHECK_ERROR detail=pending checks encoding failed"
    exit 2
  }
  echo "CI_PENDING checks=${labels} head=${head_sha}"
  exit 1
fi

# --- Completion confirmed (every check-run above is completed). Gather every failing signal. ---

# History associates older distinct runs only. Read it BEFORE the authoritative latest snapshot
# so a newly appearing failure cannot suppress its workflow failure without being classified.
if ! association_raw=$("${GH}" api --hostname github.com --paginate --slurp "repos/${owner}/${repo}/commits/${head_sha}/check-runs?per_page=100&filter=all") \
   || ! list_pages_ok "${association_raw}" check_runs; then
  echo "CI_CHECK_ERROR detail=check-runs association fetch/parse failed for ${head_sha}"
  exit 2
fi

# Capture usable ids, not just the name -- gh run view wants the Actions workflow run id, parsed
# out of details_url's /<owner>/<repo>/actions/runs/<id>/ path segment (run_id_pattern, defined in
# OWN_COPILOT_CHECK_DEF above and reused here for the same owner/repo-bound anchor). run_id comes
# back null for a check-run posted by a non-Actions (third-party) app -- capture() on a
# non-matching string produces NO output at all (not an error), so a bare `try capture(...) catch
# null` never reaches its catch branch and the surrounding object construction would silently drop
# the whole entry instead of keeping it with run_id: null. Wrapping in `[...]` first forces exactly
# zero-or-one outputs so the length check can tell "no match" apart from "matched", in both the
# empty-output and thrown-error cases. Binding owner/repo (not just "/actions/runs/") narrows but
# does not by itself make the "null for third-party" claim above true: a bare owner/repo match with
# no host or string-start anchor still matched the third-party app's own URL whenever it happened
# to contain the identical /<owner>/<repo>/actions/runs/<n>/ path on some other host, or a
# github.com URL for this owner/repo embedded inside another host's query string. The pattern's
# full anchor is string-start + https://github.com/ + owner/repo, which is what actually closes
# both holes and hands gh run view a run id that is genuinely one of its own.
if ! raw=$("${GH}" api --hostname github.com --paginate --slurp "repos/${owner}/${repo}/commits/${head_sha}/check-runs?per_page=100") \
   || ! list_pages_ok "${raw}" check_runs; then
  echo "CI_CHECK_ERROR detail=failing-check-runs fetch/parse failed, or returned no pages, for ${head_sha}"
  exit 2
fi

# Fetch workflow-runs now (not only later, for the startup_failure probe) so the own-Copilot
# check-run exclusion below (final_pending / failing_checks) has a snapshot to associate against.
# This IS the same wf_raw the startup_failure section further down reuses -- one fetch serves both,
# so this doesn't add a second round trip to the endpoint.
if ! wf_raw=$("${GH}" api --hostname github.com --paginate --slurp "repos/${owner}/${repo}/actions/runs?head_sha=${head_sha}&per_page=100") \
   || ! list_pages_ok "${wf_raw}" workflow_runs \
   || ! copilot_run_ids=$(printf '%s' "${wf_raw}" | jq -c '[.[].workflow_runs[]
        | select(.name == "Running Copilot Code Review" and .actor.login == "Copilot") | .id]') \
   || ! raw=$(latest_checks); then
  echo "CI_CHECK_ERROR detail=workflow-runs fetch/parse failed, or returned no pages, for ${head_sha}"
  exit 2
fi

# Re-assert completeness on this fresh fetch before trusting the failing-only filter below --
# mirrors the poll's own pending_checks predicate (the is_own_copilot_check exclusion ahead of the
# status!=completed filter). A check-run that registers as queued/in_progress
# (conclusion: null) in the window between the poll's confirming fetch and this one would
# otherwise be invisible to a failing-conclusion-only query and silently read as green. Excludes
# this loop's own copilot-pull-request-reviewer check-run, same as the poll's own predicate.
if ! final_pending=$(printf '%s' "${raw}" | jq --argjson ids "${copilot_run_ids}" --arg owner "${owner}" --arg repo "${repo}" "${OWN_COPILOT_CHECK_DEF}"' [.[].check_runs[]
       | select(is_own_copilot_check($ids; $owner; $repo) | not)
       | select(.status != "completed") | .name]') \
   || ! final_pending_n=$(printf '%s' "${final_pending}" | jq 'length') \
   || ! [ "${final_pending_n}" -eq "${final_pending_n}" ] 2>/dev/null; then
  echo "CI_CHECK_ERROR detail=failing-check-runs fetch/parse failed for ${head_sha}"
  exit 2
fi
if [ "${final_pending_n}" -gt 0 ]; then
  echo "CI_PENDING checks=$(printf '%s' "${final_pending}" | jq -c '.') head=${head_sha}"
  exit 1
fi

# The conclusion vocabulary this script knows, both halves of it. A completed conclusion in neither
# list is not green and not failing -- it is a value this script has never seen, and the only safe
# answer is to say so. The failing list below was written as an allow-list of what counts as bad,
# which made every other completed conclusion green by omission: GitHub adding one enum value would
# have turned this gate fail-open, silently, on every repository at once. Green is something a
# conclusion has to be named to earn.
#
# Both scans that classify a FAILING conclusion -- check-runs here, workflow-runs further down --
# read `FAILING_CONCLUSIONS` too, rather than repeating the same six values in a jq `or` chain. Two
# copies is what put the fail-open back within reach from the other side: adding a new GitHub enum
# value here would have taught the unknown scan to accept it while neither failing scan classified
# it, and the gate would answer `CI_GREEN` on a conclusion that means the head is broken. One list,
# three readers.
PASSING_CONCLUSIONS='["success","neutral","skipped"]'
FAILING_CONCLUSIONS='["failure","timed_out","cancelled","action_required","startup_failure","stale"]'

if ! unknown_checks=$(printf '%s' "${raw}" | jq -c --argjson ids "${copilot_run_ids}" --arg owner "${owner}" --arg repo "${repo}" \
       --argjson pass "${PASSING_CONCLUSIONS}" --argjson fail "${FAILING_CONCLUSIONS}" "${OWN_COPILOT_CHECK_DEF}"' [.[].check_runs[]
       | select(is_own_copilot_check($ids; $owner; $repo) | not)
       | select(.status == "completed")
       | select(((.conclusion // "null") | IN($pass[], $fail[])) | not)
       | {name, conclusion}]'); then
  echo "CI_CHECK_ERROR detail=unknown-conclusion scan failed for ${head_sha}"
  exit 2
fi
if [ "$(printf '%s' "${unknown_checks}" | jq 'length')" -gt 0 ]; then
  echo "CI_CHECK_ERROR detail=check-run conclusion(s) this script does not know, refusing to call the head green or failing: ${unknown_checks}"
  exit 2
fi

# Also excludes the own copilot-pull-request-reviewer check-run -- a queued/abandoned instance of
# it must never surface as a "failing" (nor pending, above) signal any more than its parent
# workflow run does.
if ! failing_checks=$(printf '%s' "${raw}" | jq --argjson ids "${copilot_run_ids}" --arg owner "${owner}" --arg repo "${repo}" \
       --argjson fail "${FAILING_CONCLUSIONS}" "${OWN_COPILOT_CHECK_DEF}"' [.[].check_runs[]
       | select(is_own_copilot_check($ids; $owner; $repo) | not)
       | select(.conclusion | IN($fail[]))
       | {name, conclusion, check_run_id: .id,
          run_id: ((.details_url // "") | ([(try capture(run_id_pattern($owner; $repo)) catch null)]
            | if length == 0 then null else .[0].r end)),
          html_url}]') \
   || ! failing_n=$(printf '%s' "${failing_checks}" | jq 'length') \
   || ! [ "${failing_n}" -eq "${failing_n}" ] 2>/dev/null; then
  echo "CI_CHECK_ERROR detail=failing-check-runs fetch/parse failed for ${head_sha}"
  exit 2
fi

# Some required contexts post through the legacy commits-status API and never appear in
# check-runs at all. legacy_total==0 means not applicable (GitHub's empty-set default) -- treat
# it as green, never a real pending/failing state.
if ! legacy_raw=$("${GH}" api --hostname github.com "repos/${owner}/${repo}/commits/${head_sha}/status" --jq '[.state, .total_count] | @tsv') \
   || ! IFS=$'\t' read -r legacy_state legacy_total <<<"${legacy_raw}" \
   || [ -z "${legacy_state}" ] || ! [ "${legacy_total}" -eq "${legacy_total}" ] 2>/dev/null; then
  echo "CI_CHECK_ERROR detail=legacy-status re-fetch/parse failed for ${head_sha}"
  exit 2
fi

# Re-assert legacy pending on this fresh fetch, mirroring the poll's own legacy_pending=true
# predicate and the check-runs (the final_pending re-assertion above) / workflow-runs (below)
# re-assertions. Legacy aggregate states are success|pending|failure|error, and
# the classification below gates on non-success, not failing-only: a legacy context that registers
# as pending in the window between the poll's confirming fetch and this re-fetch would otherwise be
# emitted as a "failing" context, reaching the orchestrator as CI_FAILING -- which
# classifies any legacy failure as complex -- and pausing the loop on a false complex
# classification.
# Mixed pending+failure resolves to aggregate "failure" and still falls through to the failing
# classification below, matching the poll's behavior.
if [ "${legacy_total}" != "0" ] && [ "${legacy_state}" = "pending" ]; then
  echo "CI_PENDING checks=[\"legacy-status\"] head=${head_sha}"
  exit 1
fi

legacy_failing='[]'
if [ "${legacy_total}" != "0" ] && [ "${legacy_state}" != "success" ]; then
  if ! legacy_failing=$("${GH}" api --hostname github.com --paginate "repos/${owner}/${repo}/commits/${head_sha}/status" \
        --jq '.statuses[] | select(.state!="success") | {context, description, target_url}' \
        | jq -s '.'); then
    echo "CI_CHECK_ERROR detail=legacy failing-contexts fetch failed for ${head_sha}"
    exit 2
  fi
fi

# startup_failure is a WORKFLOW-RUN conclusion, not a check-run one -- a workflow that fails at
# startup commonly emits no check-run at all, so the check-runs signal above can miss it entirely.
# Scope this probe to runs with zero check-runs only, and exclude this loop's own "Running
# Copilot Code Review" run (actor Copilot) -- it is review liveness, not a CI failure to gate on.
# Union earlier filter=all history with the classified latest snapshot: history recovers hidden
# associations, while current checks remain associated even if they appeared after the history read.
# wf_raw is reused from the final own-Copilot exclusion fetch, not re-fetched here.
# Uses the same string-start + host + owner/repo anchored run_id_pattern as the own-Copilot
# exclusion and failing_checks' run_id above -- this predicate carries NO name filter at all (unlike
# those two, it must catch every app's check-run to build a complete association set), so this is
# the call site where the foreign-host collision hole mattered most: any app's check-run whose
# details_url happened to contain the identical /<owner>/<repo>/actions/runs/<id>/ path on some
# OTHER host, or a github.com URL for this owner/repo embedded inside another host's query string,
# could wrongly associate with (and so exclude from bad_wf_runs) a workflow run that only
# coincidentally shares that id.
if ! checked_run_ids=$(printf '%s\n' "${association_raw}" "${raw}" | jq -cs --arg owner "${owner}" --arg repo "${repo}" "${OWN_COPILOT_CHECK_DEF}"' [.[][].check_runs[]
        | ((.details_url // "") | (try capture(run_id_pattern($owner; $repo)) catch null) | .r)
        | select(. != null) | tonumber] | unique'); then
  echo "CI_CHECK_ERROR detail=failing-check-runs association fetch/parse failed for ${head_sha}"
  exit 2
fi

# Symmetry with the check-runs re-assertion above: a non-Copilot workflow run still in flight
# here (status != "completed") must also force CI_PENDING, not fall through to the bad-conclusion
# filter below, which only classifies completed runs and would otherwise miss it entirely.
if ! final_wf_pending=$(printf '%s' "${wf_raw}" | jq -c '[.[].workflow_runs[]
        | select(.name != "Running Copilot Code Review" or .actor.login != "Copilot")
        | select(.status != "completed") | .name]') \
   || ! final_wf_pending_n=$(printf '%s' "${final_wf_pending}" | jq 'length') \
   || ! [ "${final_wf_pending_n}" -eq "${final_wf_pending_n}" ] 2>/dev/null; then
  echo "CI_CHECK_ERROR detail=workflow-runs fetch/parse failed for ${head_sha}"
  exit 2
fi
if [ "${final_wf_pending_n}" -gt 0 ]; then
  echo "CI_PENDING checks=$(printf '%s' "${final_wf_pending}" | jq -c '.') head=${head_sha}"
  exit 1
fi

# Same rule for workflow runs: a completed conclusion in neither vocabulary is a value this script
# has never seen, and the bad-conclusion query below would have passed it over as green.
# No `checked_run_ids` filter here, unlike bad_wf_runs below. That filter is right THERE -- a
# failing workflow that has check-runs is already caught by the check-run scan, so re-reporting it
# would be duplication. It is wrong HERE, and would reopen the fail-open this check exists to
# close: nearly every ordinary workflow appears in checked_run_ids, so a run whose own conclusion
# is a value this script does not know, but whose check-run concluded `success`, would pass the
# check-run scan AND be excluded from this one -- CI_GREEN on a signal nobody could interpret.
# The unknown-value question needs no deduplication; it needs to see every completed run.
if ! unknown_wf=$(printf '%s' "${wf_raw}" | jq -c \
        --argjson pass "${PASSING_CONCLUSIONS}" --argjson fail "${FAILING_CONCLUSIONS}" '
        [.[].workflow_runs[]
         | select(.status == "completed")
         | select(.name != "Running Copilot Code Review" or .actor.login != "Copilot")
         | select(((.conclusion // "null") | IN($pass[], $fail[])) | not)
         | {name, id, conclusion}]'); then
  echo "CI_CHECK_ERROR detail=unknown workflow-run conclusion scan failed for ${head_sha}"
  exit 2
fi
if [ "$(printf '%s' "${unknown_wf}" | jq 'length')" -gt 0 ]; then
  echo "CI_CHECK_ERROR detail=workflow-run conclusion(s) this script does not know, refusing to call the head green or failing: ${unknown_wf}"
  exit 2
fi

if ! bad_wf_runs=$(printf '%s' "${wf_raw}" | jq -c --argjson checked "${checked_run_ids}" \
        --argjson fail "${FAILING_CONCLUSIONS}" '
        [.[].workflow_runs[]
         | select(.status == "completed")
         | select(.conclusion | IN($fail[]))
         | select((.id | IN($checked[])) | not)
         | select(.name != "Running Copilot Code Review" or .actor.login != "Copilot")
         | {name, id, conclusion, html_url}]') \
   || ! bad_wf_n=$(printf '%s' "${bad_wf_runs}" | jq 'length') \
   || ! [ "${bad_wf_n}" -eq "${bad_wf_n}" ] 2>/dev/null; then
  echo "CI_CHECK_ERROR detail=workflow-runs fetch/parse failed for ${head_sha}"
  exit 2
fi

legacy_failing_n=$(printf '%s' "${legacy_failing}" | jq 'length')
if [ "${failing_n}" -eq 0 ] && [ "${legacy_failing_n}" -eq 0 ] && [ "${bad_wf_n}" -eq 0 ]; then
  if ! final_signal_ids=$(signal_ids); then
    echo "CI_CHECK_ERROR detail=signal identity parse failed for ${head_sha}"
    exit 2
  fi
  if [ "${settled}" != true ] || [ "${final_signal_ids}" != "${previous_signal_ids}" ]; then
    echo "CI_PENDING checks=[\"signal-set-settling\"] head=${head_sha}"
    exit 1
  fi
  echo "CI_GREEN head=${head_sha}"
  exit 0
fi

# Pull a log excerpt for each failing check-run entry so the orchestrator can classify without a
# second round trip. Exception: a `stale` entry skips the log pull -- its conclusion does not
# speak for the current head, there's nothing meaningful to classify from a log, and it's always
# complex.
#
# Bound aggregate diagnostic text before emitting authoritative CI JSON. Truncation preserves
# whole UTF-8 codepoints and identifies the original excerpt with a size and digest marker.
# Share the detail budget across checks; result arrays and identities stay complete.
detail_entries=$((failing_n + legacy_failing_n))
LOG_EXCERPT_MAX_BYTES=$((16384 / (detail_entries > 0 ? detail_entries : 1)))
legacy_failing=$(printf '%s' "${legacy_failing}" | python3 "${script_dir}/receipt-output.py" ci-legacy "${LOG_EXCERPT_MAX_BYTES}") \
  || { echo 'CI_CHECK_ERROR detail=legacy-detail-encoding-failed'; exit 2; }
enriched='[]'
while IFS= read -r entry; do
  [ -z "${entry}" ] && continue
  conclusion=$(printf '%s' "${entry}" | jq -r '.conclusion')
  run_id=$(printf '%s' "${entry}" | jq -r '.run_id')
  check_run_id=$(printf '%s' "${entry}" | jq -r '.check_run_id')
  log_excerpt=""
  if [ "${conclusion}" = "stale" ]; then
    log_excerpt=""
  elif [ "${run_id}" != "null" ] && [ -n "${run_id}" ]; then
    # stdout only. With `2>&1` a failed `gh run view` (auth, deleted run, rate limit) would put its
    # error text here and it would travel on as the failing check's "log excerpt", which the
    # orchestrator then classifies simple-vs-complex against. Letting stderr through to this
    # script's own stderr keeps it diagnosable while an unavailable log stays visibly empty.
    log_excerpt=$("${GH}" run view "${run_id}" --log-failed --repo "github.com/${owner}/${repo}" || true)
  else
    # Third-party-app caveat: no workflow run behind it, so run_id is null and there's no
    # `gh run view` log to pull. Fall back to the check-run's own output, or its html_url.
    # stdout only, and here it is a correctness matter rather than just presentation: the branch
    # below tests `output_val` against empty and the literal "null" to decide whether to fall back to
    # the check-run's html_url. With `2>&1`, a failed fetch produced an error string that is neither,
    # so the fallback never fired and gh's error text was reported as the check's own output.
    output_val=$("${GH}" api --hostname github.com "repos/${owner}/${repo}/check-runs/${check_run_id}" --jq '.output' || true)
    if [ -z "${output_val}" ] || [ "${output_val}" = "null" ]; then
      log_excerpt=$(printf '%s' "${entry}" | jq -r '.html_url')
    else
      log_excerpt="${output_val}"
    fi
  fi
  log_bytes=$(printf '%s' "${log_excerpt}" | wc -c | tr -d '[:space:]')
  if [ "${log_bytes}" -gt "${LOG_EXCERPT_MAX_BYTES}" ]; then
    log_digest=$(printf '%s' "${log_excerpt}" | python3 -c 'import hashlib,sys; print("sha256:"+hashlib.sha256(sys.stdin.buffer.read()).hexdigest())') \
      || { echo 'CI_CHECK_ERROR detail=log-digest-failed'; exit 2; }
    log_excerpt="[truncated bytes=${log_bytes} digest=${log_digest}]
$(printf '%s' "${log_excerpt}" | python3 -c 'import sys; b=sys.stdin.buffer.read(); n=int(sys.argv[1]); print(b[-n:].decode("utf-8",errors="ignore") if n else "",end="")' "${LOG_EXCERPT_MAX_BYTES}")"
  fi
  if ! enriched=$(printf '%s' "${enriched}" | jq --argjson e "${entry}" --arg log "${log_excerpt}" '. + [$e + {log_excerpt: $log}]'); then
    echo "CI_CHECK_ERROR detail=failed to attach log excerpt for check_run_id=${check_run_id}"
    exit 2
  fi
done < <(printf '%s' "${failing_checks}" | jq -c '.[]')

echo "CI_FAILING failing_checks=$(printf '%s' "${enriched}" | jq -c '.') legacy_failing=$(printf '%s' "${legacy_failing}" | jq -c '.') bad_workflow_runs=$(printf '%s' "${bad_wf_runs}" | jq -c '.') head=${head_sha}"
exit 3

}  # end run_body

ci_stdout=$(run_body)
ec=$?
printf '%s\n' "${ci_stdout}"
exit "${ec}"
