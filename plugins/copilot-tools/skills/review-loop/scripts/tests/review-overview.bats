#!/usr/bin/env bats
# Tests for review-overview.sh -- Copilot's overviews of one head that mention Previously missed.

load 'test_helper'

SCRIPT="${BATS_TEST_DIRNAME}/../review-overview.sh"
H="aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
H2="bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"

setup() {
  setup_stub_path
}

# stub_reviews <pages-json> -- answers the paginated reviews read and nothing else.
stub_reviews() {
  printf '%s' "$1" > "${BATS_TEST_TMPDIR}/reviews.json"
  stub_bin gh <<EOF
#!/usr/bin/env bash
case "\$*" in
  "api --hostname github.com --paginate --slurp repos/o/r/pulls/7/reviews?per_page=100")
    cat "${BATS_TEST_TMPDIR}/reviews.json" ;;
  *) echo "unexpected gh call: \$*" >&2; exit 9 ;;
esac
EOF
}

review() {  # review <id> <login> <commit> <body>
  jq -cn --argjson id "$1" --arg login "$2" --arg commit "$3" --arg body "$4" \
    '{id:$id, user:{login:$login}, commit_id:$commit, body:$body}'
}

# section <n> -- a Copilot-shaped Previously missed section with <n> Low-severity findings.
section() {
  python3 -c '
import sys
n = int(sys.argv[1])
item = ("<details>\n<summary><picture><img src=\"y\" alt=\"Low severity\"></picture> Finding {k}"
        "</summary>\n\n`docs/a.md:{k}`\n\nBody {k}.\n</details>")
head = ("<details>\n<summary><strong>Previously missed ({n})</strong></summary>\n\n"
        "In code that has not changed since last review\n\n").format(n=n)
print(head + "\n\n".join(item.format(k=k) for k in range(1, n + 1)) + "\n</details>", end="")
' "$1"
}

@test "counts matching Copilot reviews of the given head only" {
  stub_reviews "[[$(review 1 'copilot-pull-request-reviewer[bot]' "${H}" "$(section 2)"),
    $(review 2 'copilot-pull-request-reviewer[bot]' "${H2}" "$(section 5)"),
    $(review 3 'github-advanced-security[bot]' "${H}" "$(section 7)"),
    $(review 4 'someone' "${H}" "$(section 9)")],
    [$(review 5 'Copilot' "${H}" "$(section 1)")]]"
  run "${SCRIPT}" o r 7 "${H}"
  [ "${status}" -eq 0 ] || { echo "${output}"; false; }
  [ "${output}" = "REVIEW_OVERVIEW head=${H} previously_missed=2 reviews=1,5" ]
}

@test "an overview with no Previously missed section, or a null body, counts 0" {
  stub_reviews "[[$(review 1 'copilot-pull-request-reviewer[bot]' "${H}" '### 🔵 Needs a closer look'),
    {\"id\":2,\"user\":{\"login\":\"copilot-pull-request-reviewer[bot]\"},\"commit_id\":\"${H}\",\"body\":null}]]"
  run "${SCRIPT}" o r 7 "${H}"
  [ "${status}" -eq 0 ] || { echo "${output}"; false; }
  [ "${output}" = "REVIEW_OVERVIEW head=${H} previously_missed=0 reviews=" ]
}

@test "REVIEW_OVERVIEW_ERROR: a failed read is never a zero count" {
  stub_bin gh <<'EOF'
#!/usr/bin/env bash
echo "HTTP 502" >&2; exit 1
EOF
  run "${SCRIPT}" o r 7 "${H}"
  [ "${status}" -eq 2 ]
  [[ "${output}" == REVIEW_OVERVIEW_ERROR=* ]]
  [[ "${output}" != *"previously_missed="* ]]
}

@test "REVIEW_OVERVIEW_ERROR: an unparseable response is never a zero count" {
  stub_reviews 'not json'
  run "${SCRIPT}" o r 7 "${H}"
  [ "${status}" -eq 2 ]
  [[ "${output}" == REVIEW_OVERVIEW_ERROR=* ]]
}

@test "REVIEW_OVERVIEW_ERROR: the head must be a 40-hex sha" {
  run "${SCRIPT}" o r 7 abc123
  [ "${status}" -eq 2 ]
  [[ "${output}" == REVIEW_OVERVIEW_ERROR=* ]]
}

@test "REVIEW_OVERVIEW_ERROR: an unknown fifth argument is refused" {
  stub_reviews '[[]]'
  run "${SCRIPT}" o r 7 "${H}" --everything
  [ "${status}" -eq 2 ]
  [[ "${output}" == REVIEW_OVERVIEW_ERROR=* ]]
}

@test "REVIEW_OVERVIEW_ERROR: a reviews response that is not pages of review objects" {
  stub_reviews '{"message":"Bad credentials"}'
  run "${SCRIPT}" o r 7 "${H}"
  [ "${status}" -eq 2 ]
  [[ "${output}" == REVIEW_OVERVIEW_ERROR=* ]]
}

@test "--findings emits the full body of each matching review" {
  body="### Needs a closer look
$(section 2)
<details><summary>Files not reviewed (1)</summary>z</details>"
  stub_reviews "[[$(review 7 'copilot-pull-request-reviewer[bot]' "${H}" "${body}"),
    $(review 8 'copilot-pull-request-reviewer[bot]' "${H2}" "${body}"),
    $(review 9 'copilot-pull-request-reviewer[bot]' "${H}" '### Approval')]]"
  run "${SCRIPT}" o r 7 "${H}" --findings
  [ "${status}" -eq 0 ] || { echo "${output}"; false; }
  [ "$(jq -r 'map("\(.id):\(.review_id)") | join(",")' <<<"${output}")" = "missed-7:7" ]
  [ "$(jq -r '.[0] | [.user, .commit_id] | @tsv' <<<"${output}")" \
    = "$(printf 'copilot-pull-request-reviewer[bot]\t%s' "${H}")" ]
  [ "$(jq -r '.[0].body' <<<"${output}")" = "${body}" ]
}

@test "--findings passes an alternate Copilot login through unchanged" {
  stub_reviews "[[$(review 7 'Copilot' "${H}" 'Previously missed (1)')]]"
  run "${SCRIPT}" o r 7 "${H}" --findings
  [ "${status}" -eq 0 ] || { echo "${output}"; false; }
  [ "$(jq -r '.[0].user' <<<"${output}")" = "Copilot" ]
}

@test "--findings with no matching review emits an empty array" {
  stub_reviews "[[$(review 7 'copilot-pull-request-reviewer[bot]' "${H}" '### Approval')]]"
  run "${SCRIPT}" o r 7 "${H}" --findings
  [ "${status}" -eq 0 ] || { echo "${output}"; false; }
  [ "${output}" = "[]" ]
}

@test "the keyword matches in any case, with any whitespace, in any form" {
  for body in '**Previously missed (4)** — in code that has not changed.' \
              'PREVIOUSLY MISSED' $'previously\n  missed' $'Previously\xc2\xa0missed'; do
    stub_reviews "[[$(review 7 'copilot-pull-request-reviewer[bot]' "${H}" "${body}")]]"
    run "${SCRIPT}" o r 7 "${H}"
    [ "${output}" = "REVIEW_OVERVIEW head=${H} previously_missed=1 reviews=7" ] \
      || { echo "body=${body}: ${output}"; false; }
  done
}

@test "no markdown structure hides a real section" {
  # Each prefix is one that a fence or block parser can get wrong; a wrong parse must not hide the
  # section that follows it.
  for prefix in $'```\nx\n```\xc2\xa0\ny\n```' $'- item\n  ```\n  code' $'<div>\n```\n</div>' \
                '```foo``` is inline code' $'a\xe2\x80\xa8```'; do
    stub_reviews "[[$(review 7 'copilot-pull-request-reviewer[bot]' "${H}" "${prefix}

$(section 2)")]]"
    run "${SCRIPT}" o r 7 "${H}"
    [ "${output}" = "REVIEW_OVERVIEW head=${H} previously_missed=1 reviews=7" ] \
      || { echo "prefix=${prefix}: ${output}"; false; }
  done
}

@test "a body that only quotes the keyword matches, so a false match blocks convergence" {
  body=$'<details>\n<summary>Suppressed comments (1)</summary>\n\n```\n<summary><strong>Previously missed (3)</strong></summary>\n```\n</details>'
  stub_reviews "[[$(review 7 'copilot-pull-request-reviewer[bot]' "${H}" "${body}")]]"
  run "${SCRIPT}" o r 7 "${H}"
  [ "${output}" = "REVIEW_OVERVIEW head=${H} previously_missed=1 reviews=7" ]
}
