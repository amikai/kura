#!/usr/bin/env bats
# Tests for check-overview-verdicts.sh -- the check on the analyst's verdicts for Step 6's
# previously_missed route.

load 'test_helper'

SCRIPT="${BATS_TEST_DIRNAME}/../check-overview-verdicts.sh"

setup() {
  findings="${BATS_TEST_TMPDIR}/findings.json"
  verdicts="${BATS_TEST_TMPDIR}/verdicts.json"
  printf '%s' '[{"id":"missed-105","review_id":105,"user":"u","commit_id":"c","body":"b"}]' > "${findings}"
}

@test "well-formed verdicts pass and count the items to fix" {
  printf '%s' '[
    {"comment_id":"missed-105:docs/a.md:3","review_id":105,"verdict":"accept","fix_hint":"fix it","reply_draft":""},
    {"comment_id":"missed-105:docs/a.md:4-6","review_id":105,"verdict":"push-back","rationale":"wrong","evidence":["man x"]}]' \
    > "${verdicts}"
  run "${SCRIPT}" "${findings}" "${verdicts}"
  [ "${status}" -eq 0 ]
  [ "${output}" = "OVERVIEW_VERDICTS_OK verdicts=2 fix=1" ]
  run "${SCRIPT}" "${findings}" "${verdicts}" extra
  [ "${status}" -eq 2 ]
  [[ "${output}" == "OVERVIEW_VERDICTS_ERROR=usage:"* ]]
}

@test "each contract violation is reported" {
  printf '%s' '[
    {"comment_id":"missed-105:docs/a.md:3","review_id":105,"verdict":"defer","reply_draft":"hi"},
    {"comment_id":"missed-106:docs/a.md:3","review_id":106,"verdict":"accept","fix_hint":"x"},
    {"comment_id":"missed-105:docs/a.md:4","review_id":104,"verdict":"refine"},
    {"comment_id":"missed-105:docs/a.md:5","review_id":105,"verdict":"push-back","rationale":"r"},
    {"comment_id":"missed-105:docs/a.md:5","review_id":105,"verdict":"accept","fix_hint":"x"},
    {"comment_id":"missed-105:docs/a.md:6","review_id":105,"verdict":"accept","fix_hint":"x","reply_draft":false},
    {"comment_id":"missed-105:docs/a.md","review_id":105,"verdict":"accept","fix_hint":"x"}]' \
    > "${verdicts}"
  run "${SCRIPT}" "${findings}" "${verdicts}"
  [ "${status}" -eq 2 ]
  [[ "${output}" == *"missed-105:docs/a.md:5: duplicate comment_id"* ]]
  [[ "${output}" == *"missed-105:docs/a.md:3: verdict must be accept, refine or push-back"* ]]
  [[ "${output}" == *"missed-105:docs/a.md:3: reply_draft must be empty"* ]]
  [[ "${output}" == *"missed-106:docs/a.md:3: missed-106 is not an id in the findings"* ]]
  [[ "${output}" == *"missed-105:docs/a.md:4: review_id must be 105"* ]]
  [[ "${output}" == *"missed-105:docs/a.md:4: refine needs a non-empty fix_hint"* ]]
  [[ "${output}" == *"missed-105:docs/a.md:5: push-back needs a non-empty rationale and evidence"* ]]
  [[ "${output}" == *"missed-105:docs/a.md:6: reply_draft must be empty"* ]]
  [[ "${output}" == *"missed-105:docs/a.md: comment_id must be missed-<review-id>:<path>:<line>"* ]]
}
