#!/usr/bin/env bash
#
# record-decision.sh <state-file> <comment-id> defer <verdict> <user-decision>   (reply_draft on stdin)
# record-decision.sh <state-file> <comment-id> risk
# record-decision.sh <state-file> <comment-id> external <external-ref>
# record-decision.sh <state-file> <comment-id> drop   (reply_draft on stdin)
#
# Records one orchestrator decision on one current-round ledger row. Each kind writes only the
# fields named here, in one validated install:
#   defer     the row verdict must be defer. <verdict> is accept, refine or push-back. Writes
#             user_decision and overwrites verdict with <verdict>. A threaded push-back needs a
#             non-empty reply_draft on stdin and writes it too; every other pick refuses stdin text.
#             A row is threaded when its source is copilot or ghas.
#   risk      Writes risk_override: the shas of every row commit whose latest challenger entry
#             is REFUTED, superseded ones included. reply-round.sh compares the override to that
#             exact set, and pushable-stack.sh drops the shas already on the remote. Refuses a
#             row whose last commit is not REFUTED or that has fewer than two outstanding REFUTED
#             commits, because that row is not at the double-REFUTED pause. A commit is
#             outstanding when its latest challenger entry is REFUTED and no later commit in the
#             row's commits array has a latest entry of CONFIRMED (SKILL.md Step 4).
#   external  the row verdict must be external-fix. Writes external_ref from the non-empty
#             <external-ref>.
#   drop      Writes verdict push-back and the replacement reply_draft from stdin (non-empty)
#             in one install. Up to its last REFUTED commit the row needs two or more
#             outstanding REFUTED commits, as risk does, and every commit after it needs a latest
#             entry of CONFIRMED, with at least one there. The script cannot tell a revert from a
#             rework, so use it only on the drop-the-fix path. Refuses a source ci row, since
#             validate-state.sh allows such a row only verdict ci-fix and undoing a CI fix brings
#             the failure back.
#
# Output (one of, on stdout):
#   DECISION_RECORDED comment_id=<id> kind=<kind>
#   RECORD_DECISION_ERROR=<detail>
#
# Exit: 0 on success, 2 on any refusal or write failure; the state file is unchanged on failure.

set -uo pipefail
umask 077

usage="usage: record-decision.sh <state-file> <comment-id> defer <verdict> <user-decision> | risk | external <external-ref> | drop"

fail() {
  echo "RECORD_DECISION_ERROR=$1"
  exit 2
}

script_dir=$(cd "$(dirname "${BASH_SOURCE[0]}")" >/dev/null 2>&1 && pwd) \
  || fail "could not resolve this script's own directory to locate lib.sh"
# shellcheck source=lib.sh
. "${script_dir}/lib.sh" || fail "could not source lib.sh from ${script_dir}"

[ "$#" -ge 3 ] || fail "${usage}"
state_file="$1" comment="$2" kind="$3"
shift 3
[[ "${comment}" =~ ^(ci-check-)?[1-9][0-9]*$ ]] \
  || fail "comment-id must be a positive integer or ci-check-<positive check-run id>"

case "${kind}:$#" in
  defer:2) verdict="$1" decision="$2" ;;
  risk:0 | drop:0) ;;
  external:1) ref="$1" ;;
  *) fail "${usage}" ;;
esac

[ -f "${state_file}" ] && [ ! -L "${state_file}" ] || fail "state file not found: ${state_file}"
state_shape_ok "${state_file}" required || fail "state file is not a single JSON object with a ledger array"

# Selects the one current-round row for the comment; the filters below read it as $row.
row_select='. as $s | [.ledger[] | select((.comment_id|tostring)==$cid and .round==$s.round)]'
rows=$(jq -c --arg cid "${comment}" "${row_select}" "${state_file}" 2>/dev/null) \
  || fail "could not read the state ledger"
[ "$(jq 'length' <<<"${rows}")" = 1 ] \
  || fail "expected exactly one current-round row for comment ${comment}"
row=$(jq -c '.[0]' <<<"${rows}")

# latest(commit): the last challenger entry whose commit prefix-matches the row commit.
latest_def='def latest($row; $c): ([($row.challenger // [])[] | . as $e | select($e.commit != null and (($e.commit|startswith($c)) or ($c|startswith($e.commit))))] | last | .verdict);'
# outstanding($v): indexes of the REFUTED verdicts after the last CONFIRMED one in $v, which lists
# each row commit's latest verdict in commits order. Both risk and drop read the pause from it.
latest_def+=' def outstanding($v): ([-1] + [range($v | length) | select($v[.] == "CONFIRMED")] | max) as $k | [range($k + 1; $v | length) | select($v[.] == "REFUTED")];'

# check_draft: a threaded push-back reply_draft is non-empty English (references/writing-style.md).
check_draft() {
  [ -n "${draft//[[:space:]]/}" ] || fail "a threaded push-back needs a non-empty reply_draft on stdin"
  jq -en --arg d "${draft}" "${JQ_ENGLISH} english(\$d)" >/dev/null 2>&1 \
    || fail "reply_draft must have no CJK characters (references/writing-style.md)"
}

case "${kind}" in
  defer)
    [ "$(jq -r '.verdict' <<<"${row}")" = defer ] || fail "row verdict is not defer"
    case "${verdict}" in accept | refine | push-back) ;; *) fail "verdict must be accept, refine or push-back" ;; esac
    [ -n "${decision}" ] || fail "user-decision must be non-empty"
    draft=$(cat)
    threaded=0
    jq -e '.source == "copilot" or .source == "ghas"' <<<"${row}" >/dev/null && threaded=1
    if [ "${verdict}" = push-back ] && [ "${threaded}" = 1 ]; then
      check_draft
    else
      [ -z "${draft}" ] || fail "reply_draft on stdin is only for a threaded push-back"
    fi
    edit='.user_decision = $decision | .verdict = $verdict | if $draft != "" then .reply_draft = $draft else . end'
    args=(--arg decision "${decision}" --arg verdict "${verdict}" --arg draft "${draft}")
    ;;
  risk)
    shas=$(jq -c "${latest_def}"'
      . as $row | ($row.commits // []) as $c | [$c[] | latest($row; .)] as $v
      | if ($v | last) != "REFUTED" or (outstanding($v) | length) < 2 then []
        else [range($v | length) | select($v[.] == "REFUTED") | $c[.]] | unique end' \
      <<<"${row}" 2>/dev/null) || fail "could not read challenger entries"
    [ "$(jq 'length' <<<"${shas}")" -ge 2 ] \
      || fail "row is not at the double-REFUTED pause: it needs two or more outstanding REFUTED commits"
    edit='.risk_override = $shas'
    args=(--argjson shas "${shas}")
    ;;
  external)
    [ "$(jq -r '.verdict' <<<"${row}")" = external-fix ] || fail "row verdict is not external-fix"
    [ -n "${ref}" ] || fail "external-ref must be non-empty"
    edit='.external_ref = $ref'
    args=(--arg ref "${ref}")
    ;;
  drop)
    jq -e '.source == "ci"' <<<"${row}" >/dev/null \
      && fail "drop is not offered on a ci row: a reverted CI fix leaves the check failing; use rework or risk"
    jq -e "${latest_def}"'
      . as $row | [($row.commits // [])[] | latest($row; .)] as $v
      | ([range($v | length) | select($v[.] == "REFUTED")] | max) as $k
      | $k != null and (outstanding($v[:$k + 1]) | length) >= 2
        and ($v[$k + 1:] | length) >= 1 and ($v[$k + 1:] | all(. == "CONFIRMED"))' \
      <<<"${row}" >/dev/null 2>&1 \
      || fail "drop needs the double-REFUTED pause: two or more outstanding REFUTED commits, then only commits challenged CONFIRMED"
    draft=$(cat)
    check_draft
    edit='.verdict = "push-back" | .reply_draft = $draft'
    args=(--arg draft "${draft}")
    ;;
esac

now=$(canonical_utc_now) || fail "could not read the current UTC time"
state_write_validated "${state_file}" --arg cid "${comment}" --arg now "${now}" ${args[@]+"${args[@]}"} \
  ".ledger = [.ledger[] | if (.comment_id|tostring)==\$cid and .round==\$round then (${edit}) else . end] | .updated_at = \$now" \
  --argjson round "$(jq '.round' "${state_file}")" "${state_file}" \
  || fail "failed to write the decision: ${STATE_WRITE_ERROR}"

echo "DECISION_RECORDED comment_id=${comment} kind=${kind}"
