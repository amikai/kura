#!/usr/bin/env bats
# Tests for sweep-threads.sh -- review-clerk's Step 4 (Sweep).
#
# Every stub's section-1 query is identifiable by its "isOutdated path line" fragment, section 2's
# (did-I-forget-one) by its "lastComment" fragment, and section 3's (final count) by its
# "nodes { isResolved firstComment" fragment -- these three do not overlap as substrings, even
# though section 1 and section 3 both carry a "firstComment" alias.
#
# Every fixture below needs `processed_reviews` in its state file (the discriminator for
# foreign-vs-local, NOT `baseline` -- see sweep-threads.sh's header for why `baseline` is wrong: it
# is un-advanced during this script's own Step-5 sweep, so keying foreign-ness off it would
# misclassify the CURRENT round's own threads as foreign, backfill `resolved: true` onto a thread
# still open on GitHub, and let `baseline`'s later advance permanently excuse it. Every thread node
# in the section-1/section-3 payloads carries a `firstComment` owning-review id -- a missing one is
# a loud SWEEP_INCOMPLETE now, by design, not something to silently work around).

load 'test_helper'

SCRIPT="${BATS_TEST_DIRNAME}/../sweep-threads.sh"

setup() {
  setup_stub_path
  state_file="${BATS_TEST_TMPDIR}/state.json"
  mutation_log="${BATS_TEST_TMPDIR}/mutations.log"
  : > "${mutation_log}"
}

@test "classifies active / outdated-bot / outdated-human / outdated-unknown correctly: only bot-authored-throughout WITH ledger evidence is auto-resolved" {
  # T_BOT's first comment (databaseId 9001) is in the ledger -- proof this loop processed it.
  # All four threads are owned by review 50, which processed_reviews already records as processed.
  jq -n '{"schema":4,"owner":"o","repo":"r","pr":7,"processed_reviews":[{"round":1,"review_ids":[50]}],"ledger":[{"comment_id":9001,"verdict":"accept"}]}' > "${state_file}"
  jq '.round //= 99 | .phase //= "fixed"' "${state_file}" >"${state_file}.fixture" && mv "${state_file}.fixture" "${state_file}"

  stub_bin gh <<EOF
#!/usr/bin/env bash
case "\$*" in
  *"resolveReviewThread"*)
    echo "\$*" >> "${mutation_log}"
    echo '{"data":{"resolveReviewThread":{"thread":{"isResolved":true}}}}'
    ;;
  *"api --hostname github.com user"*) echo "myself" ;;
  *"lastComment"*) : ;;  # no rows -- did-I-forget-one finds nothing
  *"isOutdated path line"*)
    echo '[{"data":{"repository":{"pullRequest":{"reviewThreads":{"pageInfo":{"hasNextPage":false,"endCursor":null},"nodes":[{"id":"T_BOT","isResolved":false,"isOutdated":true,"path":"a.go","line":10,"firstComment":{"nodes":[{"databaseId":9001,"pullRequestReview":{"databaseId":50,"author":{"login":"copilot-pull-request-reviewer"}}}]},"comments":{"totalCount":2,"nodes":[{"databaseId":9001,"author":{"login":"copilot-pull-request-reviewer"}},{"databaseId":9002,"author":{"login":"github-advanced-security"}}]}},{"id":"T_HUMAN","isResolved":false,"isOutdated":true,"path":"b.go","line":20,"firstComment":{"nodes":[{"databaseId":9003,"pullRequestReview":{"databaseId":50,"author":{"login":"copilot-pull-request-reviewer"}}}]},"comments":{"totalCount":2,"nodes":[{"databaseId":9003,"author":{"login":"copilot-pull-request-reviewer"}},{"databaseId":9004,"author":{"login":"alice"}}]}},{"id":"T_UNK","isResolved":false,"isOutdated":true,"path":"c.go","line":30,"firstComment":{"nodes":[{"databaseId":9005,"pullRequestReview":{"databaseId":50,"author":{"login":"copilot-pull-request-reviewer"}}}]},"comments":{"totalCount":150,"nodes":[{"databaseId":9005,"author":{"login":"copilot-pull-request-reviewer"}}]}},{"id":"T_ACTIVE","isResolved":false,"isOutdated":false,"path":"d.go","line":40,"firstComment":{"nodes":[{"databaseId":9006,"pullRequestReview":{"databaseId":50,"author":{"login":"copilot-pull-request-reviewer"}}}]},"comments":{"totalCount":1,"nodes":[{"databaseId":9006,"author":{"login":"alice"}}]}}]}}}}}]'
    ;;
  *"nodes { isResolved firstComment"*)
    echo '[{"data":{"repository":{"pullRequest":{"reviewThreads":{"pageInfo":{"hasNextPage":false,"endCursor":null},"nodes":[{"isResolved":false,"id":"T_BOT","path":"a.go","line":10,"firstComment":{"nodes":[{"databaseId":9001,"pullRequestReview":{"databaseId":50,"author":{"login":"copilot-pull-request-reviewer"}}}]}},{"isResolved":false,"id":"T_HUMAN","path":"b.go","line":20,"firstComment":{"nodes":[{"databaseId":9003,"pullRequestReview":{"databaseId":50,"author":{"login":"copilot-pull-request-reviewer"}}}]}},{"isResolved":false,"id":"T_UNK","path":"c.go","line":30,"firstComment":{"nodes":[{"databaseId":9005,"pullRequestReview":{"databaseId":50,"author":{"login":"copilot-pull-request-reviewer"}}}]}},{"isResolved":true,"id":"T_ACTIVE","path":"d.go","line":40,"firstComment":{"nodes":[{"databaseId":9006,"pullRequestReview":{"databaseId":50,"author":{"login":"copilot-pull-request-reviewer"}}}]}}]}}}}}]'
    ;;
  *) echo "unexpected gh call: \$*" >&2; exit 9 ;;
esac
EOF

  run "${SCRIPT}" o r 7 "${state_file}"
  [ "${status}" -eq 1 ]

  [[ "${output}" == *"SWEEP_RESULT unresolved=3 total=4"* ]]
  [[ "${output}" == *"T_HUMAN"* ]]
  [[ "${output}" == *"authorship unverified"*"T_UNK"* ]]
  [[ "${output}" == *"T_ACTIVE"* ]]
  [[ "${output}" != *"T_BOT"* ]]
  [[ "${output}" != *SWEEP_FOREIGN_THREAD* ]]

  grep -q "T_BOT" "${mutation_log}"
  refute grep -q "T_HUMAN" "${mutation_log}"
  refute grep -q "T_UNK" "${mutation_log}"
  refute grep -q "T_ACTIVE" "${mutation_log}"
}

@test "outdated bot-authored thread with NO ledger evidence -> SWEEP_INCOMPLETE, never resolved blind" {
  # Empty ledger: this loop never processed T_BOT (e.g. a pre-existing thread this loop never
  # analyzed) -- authorship alone must not be enough to auto-resolve it. Its owning review (50) IS
  # in processed_reviews, so it's still "ours" -- this is a ledger-evidence gap, not a foreign one.
  echo '{"schema":4,"owner":"o","repo":"r","pr":7,"processed_reviews":[{"round":1,"review_ids":[50]}],"ledger":[]}' > "${state_file}"
  jq '.round //= 99 | .phase //= "fixed"' "${state_file}" >"${state_file}.fixture" && mv "${state_file}.fixture" "${state_file}"

  stub_bin gh <<EOF
#!/usr/bin/env bash
case "\$*" in
  *"resolveReviewThread"*)
    echo "\$*" >> "${mutation_log}"
    echo '{"data":{"resolveReviewThread":{"thread":{"isResolved":true}}}}'
    ;;
  *"api --hostname github.com user"*) echo "myself" ;;
  *"lastComment"*) : ;;
  *"isOutdated path line"*)
    echo '[{"data":{"repository":{"pullRequest":{"reviewThreads":{"pageInfo":{"hasNextPage":false,"endCursor":null},"nodes":[{"id":"T_BOT","isResolved":false,"isOutdated":true,"path":"a.go","line":10,"firstComment":{"nodes":[{"databaseId":9001,"pullRequestReview":{"databaseId":50,"author":{"login":"copilot-pull-request-reviewer"}}}]},"comments":{"totalCount":2,"nodes":[{"databaseId":9001,"author":{"login":"copilot-pull-request-reviewer"}},{"databaseId":9002,"author":{"login":"github-advanced-security"}}]}}]}}}}}]'
    ;;
  *"nodes { isResolved firstComment"*)
    echo '[{"data":{"repository":{"pullRequest":{"reviewThreads":{"pageInfo":{"hasNextPage":false,"endCursor":null},"nodes":[{"isResolved":false,"id":"T_BOT","path":"a.go","line":10,"firstComment":{"nodes":[{"databaseId":9001,"pullRequestReview":{"databaseId":50,"author":{"login":"copilot-pull-request-reviewer"}}}]}}]}}}}}]'
    ;;
  *) echo "unexpected gh call: \$*" >&2; exit 9 ;;
esac
EOF

  run "${SCRIPT}" o r 7 "${state_file}"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"SWEEP_INCOMPLETE detail=outdated bot-authored thread never processed by this loop (no ledger evidence): id=T_BOT"* ]]
  [[ "${output}" == *"SWEEP_RESULT unresolved=1 total=1"* ]]
  [ ! -s "${mutation_log}" ]
}

@test "SWEEP_RESULT unresolved=0: nothing unresolved and no did-I-forget-one recovery needed" {
  echo '{"schema":4,"owner":"o","repo":"r","pr":7,"processed_reviews":[{"round":1,"review_ids":[50]}],"ledger":[]}' > "${state_file}"
  jq '.round //= 99 | .phase //= "fixed"' "${state_file}" >"${state_file}.fixture" && mv "${state_file}.fixture" "${state_file}"

  stub_bin gh <<EOF
#!/usr/bin/env bash
case "\$*" in
  *"resolveReviewThread"*) echo "\$*" >> "${mutation_log}"; echo '{"data":{"resolveReviewThread":{"thread":{"isResolved":true}}}}' ;;
  *"api --hostname github.com user"*) echo "myself" ;;
  *"lastComment"*) : ;;
  *"isOutdated path line"*)
    echo '[{"data":{"repository":{"pullRequest":{"reviewThreads":{"pageInfo":{"hasNextPage":false,"endCursor":null},"nodes":[]}}}}}]'
    ;;
  *"nodes { isResolved firstComment"*)
    echo '[{"data":{"repository":{"pullRequest":{"reviewThreads":{"pageInfo":{"hasNextPage":false,"endCursor":null},"nodes":[{"isResolved":true,"id":"FINAL_6","path":"final-6.md","line":null,"firstComment":{"nodes":[{"databaseId":100006,"pullRequestReview":{"databaseId":50,"author":{"login":"copilot"}}}]}},{"isResolved":true,"id":"FINAL_7","path":"final-7.md","line":null,"firstComment":{"nodes":[{"databaseId":100007,"pullRequestReview":{"databaseId":50,"author":{"login":"copilot"}}}]}}]}}}}}]'
    ;;
  *) echo "unexpected gh call: \$*" >&2; exit 9 ;;
esac
EOF

  run "${SCRIPT}" o r 7 "${state_file}"
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"SWEEP_RESULT unresolved=0 total=2"* ]]
  [[ "${output}" != *SWEEP_INCOMPLETE* ]]
  [ ! -s "${mutation_log}" ]
}

@test "did-I-forget-one: an interrupted-resolve thread present in BOTH queries is recovered, not reported incomplete" {
  # Both queries read the same reviewThreads in production, so the recoverable thread MUST appear
  # in the classification query too -- it is unresolved with lastAuthor == self. Returning nodes:[]
  # there hides the real defect: the active bucket reported
  # SWEEP_INCOMPLETE and latched incomplete=true before the recovery pass resolved the thread, and
  # nothing cleared it, so the script exited 1 with unresolved==0 on the exact resume case the
  # recovery exists to handle. T_FORGOT is isOutdated:false -> active bucket, owned by review 50
  # (in processed_reviews).
  jq -n '{"schema":4,"owner":"o","repo":"r","pr":7,"processed_reviews":[{"round":1,"review_ids":[50]}],"ledger":[{"comment_id":555,"reply_posted":true,"resolved":false}]}' > "${state_file}"
  jq '.round //= 99 | .phase //= "fixed"' "${state_file}" >"${state_file}.fixture" && mv "${state_file}.fixture" "${state_file}"

  stub_bin gh <<EOF
#!/usr/bin/env bash
case "\$*" in
  *"resolveReviewThread"*) echo "\$*" >> "${mutation_log}"; echo '{"data":{"resolveReviewThread":{"thread":{"isResolved":true}}}}' ;;
  *"api --hostname github.com user"*) echo "myself" ;;
  *"lastComment"*) echo '{"id":"T_FORGOT","comment_id":555,"lastAuthor":"myself","ownerReviewId":50,"ownerLogin":"Copilot"}' ;;
  *"isOutdated path line"*)
    echo '[{"data":{"repository":{"pullRequest":{"reviewThreads":{"pageInfo":{"hasNextPage":false,"endCursor":null},"nodes":[{"id":"T_FORGOT","isResolved":false,"isOutdated":false,"path":"a.go","line":10,"firstComment":{"nodes":[{"databaseId":555,"pullRequestReview":{"databaseId":50,"author":{"login":"copilot-pull-request-reviewer"}}}]},"comments":{"totalCount":2,"nodes":[{"databaseId":555,"author":{"login":"copilot-pull-request-reviewer"}},{"databaseId":556,"author":{"login":"myself"}}]}}]}}}}}]'
    ;;
  *"nodes { isResolved firstComment"*)
    echo '[{"data":{"repository":{"pullRequest":{"reviewThreads":{"pageInfo":{"hasNextPage":false,"endCursor":null},"nodes":[{"isResolved":true,"id":"FINAL_8","path":"final-8.md","line":null,"firstComment":{"nodes":[{"databaseId":100008,"pullRequestReview":{"databaseId":50,"author":{"login":"copilot"}}}]}},{"isResolved":true,"id":"FINAL_9","path":"final-9.md","line":null,"firstComment":{"nodes":[{"databaseId":100009,"pullRequestReview":{"databaseId":50,"author":{"login":"copilot"}}}]}}]}}}}}]'
    ;;
  *) echo "unexpected gh call: \$*" >&2; exit 9 ;;
esac
EOF

  run "${SCRIPT}" o r 7 "${state_file}"
  [ "${status}" -eq 0 ]
  [[ "${output}" != *SWEEP_INCOMPLETE* ]]
  [[ "${output}" == *"SWEEP_RESULT unresolved=0 total=2"* ]]
  grep -q "T_FORGOT" "${mutation_log}"
}

@test "did-I-forget-one: recovery also clears the outdated_human bucket's deferred report" {
  # Same interrupted-resolve thread, but isOutdated:true with our own reply on it -> allBot false ->
  # outdated_human bucket rather than active. That bucket latched incomplete=true the same way, so
  # the deferral has to cover it too.
  jq -n '{"schema":4,"owner":"o","repo":"r","pr":7,"processed_reviews":[{"round":1,"review_ids":[50]}],"ledger":[{"comment_id":555,"reply_posted":true,"resolved":false}]}' > "${state_file}"
  jq '.round //= 99 | .phase //= "fixed"' "${state_file}" >"${state_file}.fixture" && mv "${state_file}.fixture" "${state_file}"

  stub_bin gh <<EOF
#!/usr/bin/env bash
case "\$*" in
  *"resolveReviewThread"*) echo "\$*" >> "${mutation_log}"; echo '{"data":{"resolveReviewThread":{"thread":{"isResolved":true}}}}' ;;
  *"api --hostname github.com user"*) echo "myself" ;;
  *"lastComment"*) echo '{"id":"T_FORGOT","comment_id":555,"lastAuthor":"myself","ownerReviewId":50,"ownerLogin":"Copilot"}' ;;
  *"isOutdated path line"*)
    echo '[{"data":{"repository":{"pullRequest":{"reviewThreads":{"pageInfo":{"hasNextPage":false,"endCursor":null},"nodes":[{"id":"T_FORGOT","isResolved":false,"isOutdated":true,"path":"a.go","line":10,"firstComment":{"nodes":[{"databaseId":555,"pullRequestReview":{"databaseId":50,"author":{"login":"copilot-pull-request-reviewer"}}}]},"comments":{"totalCount":2,"nodes":[{"databaseId":555,"author":{"login":"copilot-pull-request-reviewer"}},{"databaseId":556,"author":{"login":"myself"}}]}}]}}}}}]'
    ;;
  *"nodes { isResolved firstComment"*)
    echo '[{"data":{"repository":{"pullRequest":{"reviewThreads":{"pageInfo":{"hasNextPage":false,"endCursor":null},"nodes":[{"isResolved":true,"id":"T_FORGOT","path":"a.go","line":10,"firstComment":{"nodes":[{"databaseId":555,"pullRequestReview":{"databaseId":50,"author":{"login":"copilot-pull-request-reviewer"}}}]}}]}}}}}]'
    ;;
  *) echo "unexpected gh call: \$*" >&2; exit 9 ;;
esac
EOF

  run "${SCRIPT}" o r 7 "${state_file}"
  [ "${status}" -eq 0 ]
  [[ "${output}" != *SWEEP_INCOMPLETE* ]]
  grep -q "T_FORGOT" "${mutation_log}"
}

@test "did-I-forget-one: a truncated-read thread the recovery resolves clears outdated_unknown too" {
  # Third bucket: totalCount > fetched nodes makes allBot null -> outdated_unknown. comments(last:1)
  # is not affected by that truncation, so the recovery can still identify and resolve the thread --
  # deferring this bucket's report is what keeps the two views consistent.
  jq -n '{"schema":4,"owner":"o","repo":"r","pr":7,"processed_reviews":[{"round":1,"review_ids":[50]}],"ledger":[{"comment_id":555,"reply_posted":true,"resolved":false}]}' > "${state_file}"
  jq '.round //= 99 | .phase //= "fixed"' "${state_file}" >"${state_file}.fixture" && mv "${state_file}.fixture" "${state_file}"

  stub_bin gh <<EOF
#!/usr/bin/env bash
case "\$*" in
  *"resolveReviewThread"*) echo "\$*" >> "${mutation_log}"; echo '{"data":{"resolveReviewThread":{"thread":{"isResolved":true}}}}' ;;
  *"api --hostname github.com user"*) echo "myself" ;;
  *"lastComment"*) echo '{"id":"T_FORGOT","comment_id":555,"lastAuthor":"myself","ownerReviewId":50,"ownerLogin":"Copilot"}' ;;
  *"isOutdated path line"*)
    echo '[{"data":{"repository":{"pullRequest":{"reviewThreads":{"pageInfo":{"hasNextPage":false,"endCursor":null},"nodes":[{"id":"T_FORGOT","isResolved":false,"isOutdated":true,"path":"a.go","line":10,"firstComment":{"nodes":[{"databaseId":555,"pullRequestReview":{"databaseId":50,"author":{"login":"copilot-pull-request-reviewer"}}}]},"comments":{"totalCount":150,"nodes":[{"databaseId":555,"author":{"login":"copilot-pull-request-reviewer"}}]}}]}}}}}]'
    ;;
  *"nodes { isResolved firstComment"*)
    echo '[{"data":{"repository":{"pullRequest":{"reviewThreads":{"pageInfo":{"hasNextPage":false,"endCursor":null},"nodes":[{"isResolved":true,"id":"T_FORGOT","path":"a.go","line":10,"firstComment":{"nodes":[{"databaseId":555,"pullRequestReview":{"databaseId":50,"author":{"login":"copilot-pull-request-reviewer"}}}]}}]}}}}}]'
    ;;
  *) echo "unexpected gh call: \$*" >&2; exit 9 ;;
esac
EOF

  run "${SCRIPT}" o r 7 "${state_file}"
  [ "${status}" -eq 0 ]
  [[ "${output}" != *SWEEP_INCOMPLETE* ]]
  grep -q "T_FORGOT" "${mutation_log}"
}

@test "did-I-forget-one: lastAuthor==self but ledger shows NO recorded reply -> SWEEP_INCOMPLETE, never resolved blind" {
  # Reverse of the three cases above, with the same consistent fixture: the recovery declines this
  # thread (no ledger-recorded reply), so the deferral must NOT swallow the active bucket's report --
  # both reasons surface and the gate still exits 1.
  echo '{"schema":4,"owner":"o","repo":"r","pr":7,"processed_reviews":[{"round":1,"review_ids":[50]}],"ledger":[]}' > "${state_file}"
  jq '.round //= 99 | .phase //= "fixed"' "${state_file}" >"${state_file}.fixture" && mv "${state_file}.fixture" "${state_file}"

  stub_bin gh <<EOF
#!/usr/bin/env bash
case "\$*" in
  *"resolveReviewThread"*) echo "\$*" >> "${mutation_log}"; echo '{"data":{"resolveReviewThread":{"thread":{"isResolved":true}}}}' ;;
  *"api --hostname github.com user"*) echo "myself" ;;
  *"lastComment"*) echo '{"id":"T_FORGOT","comment_id":555,"lastAuthor":"myself","ownerReviewId":50,"ownerLogin":"Copilot"}' ;;
  *"isOutdated path line"*)
    echo '[{"data":{"repository":{"pullRequest":{"reviewThreads":{"pageInfo":{"hasNextPage":false,"endCursor":null},"nodes":[{"id":"T_FORGOT","isResolved":false,"isOutdated":false,"path":"a.go","line":10,"firstComment":{"nodes":[{"databaseId":555,"pullRequestReview":{"databaseId":50,"author":{"login":"copilot-pull-request-reviewer"}}}]},"comments":{"totalCount":1,"nodes":[{"databaseId":555,"author":{"login":"copilot-pull-request-reviewer"}}]}}]}}}}}]'
    ;;
  *"nodes { isResolved firstComment"*)
    echo '[{"data":{"repository":{"pullRequest":{"reviewThreads":{"pageInfo":{"hasNextPage":false,"endCursor":null},"nodes":[{"isResolved":false,"id":"T_FORGOT","path":"a.go","line":10,"firstComment":{"nodes":[{"databaseId":555,"pullRequestReview":{"databaseId":50,"author":{"login":"copilot-pull-request-reviewer"}}}]}}]}}}}}]'
    ;;
  *) echo "unexpected gh call: \$*" >&2; exit 9 ;;
esac
EOF

  run "${SCRIPT}" o r 7 "${state_file}"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"but ledger shows no recorded reply"* ]]
  [[ "${output}" == *"unresolved active thread not accounted for: id=T_FORGOT"* ]]
  [ ! -s "${mutation_log}" ]
}

@test "SWEEP_INCOMPLETE detail=final unresolved-count parse failed, exit 2: schema-anomaly final payload" {
  echo '{"schema":4,"owner":"o","repo":"r","pr":7,"processed_reviews":[{"round":1,"review_ids":[50]}],"ledger":[]}' > "${state_file}"
  jq '.round //= 99 | .phase //= "fixed"' "${state_file}" >"${state_file}.fixture" && mv "${state_file}.fixture" "${state_file}"

  stub_bin gh <<EOF
#!/usr/bin/env bash
case "\$*" in
  *"resolveReviewThread"*) echo "\$*" >> "${mutation_log}"; echo '{"data":{"resolveReviewThread":{"thread":{"isResolved":true}}}}' ;;
  *"api --hostname github.com user"*) echo "myself" ;;
  *"lastComment"*) : ;;
  *"isOutdated path line"*)
    echo '[{"data":{"repository":{"pullRequest":{"reviewThreads":{"pageInfo":{"hasNextPage":false,"endCursor":null},"nodes":[]}}}}}]'
    ;;
  *"nodes { isResolved firstComment"*)
    echo '[{"data":{"repository":{"pullRequest":{"reviewThreads":{"nodes":null}}}}}]'
    ;;
  *) echo "unexpected gh call: \$*" >&2; exit 9 ;;
esac
EOF

  run "${SCRIPT}" o r 7 "${state_file}"
  [ "${status}" -eq 2 ]
  # Matched on the finding, not on which read names it: the response-shape check runs ahead of the
  # counting parse, so `nodes: null` is caught one step earlier and says so in its own words.
  [[ "${output}" == *"SWEEP_INCOMPLETE detail=final unresolved-count"* ]]
  [[ "${output}" != *SWEEP_RESULT* ]]
}

@test "exit reflects unresolved!=0 even when incomplete=false: a thread missed by classification" {
  echo '{"schema":4,"owner":"o","repo":"r","pr":7,"processed_reviews":[{"round":1,"review_ids":[50]}],"ledger":[]}' > "${state_file}"
  jq '.round //= 99 | .phase //= "fixed"' "${state_file}" >"${state_file}.fixture" && mv "${state_file}.fixture" "${state_file}"

  stub_bin gh <<EOF
#!/usr/bin/env bash
case "\$*" in
  *"resolveReviewThread"*) echo "\$*" >> "${mutation_log}"; echo '{"data":{"resolveReviewThread":{"thread":{"isResolved":true}}}}' ;;
  *"api --hostname github.com user"*) echo "myself" ;;
  *"lastComment"*) : ;;
  *"isOutdated path line"*)
    echo '[{"data":{"repository":{"pullRequest":{"reviewThreads":{"pageInfo":{"hasNextPage":false,"endCursor":null},"nodes":[]}}}}}]'
    ;;
  *"nodes { isResolved firstComment"*)
    echo '[{"data":{"repository":{"pullRequest":{"reviewThreads":{"pageInfo":{"hasNextPage":false,"endCursor":null},"nodes":[{"isResolved":false,"id":"FINAL_13","path":"final-13.md","line":null,"firstComment":{"nodes":[{"databaseId":100013,"pullRequestReview":{"databaseId":50,"author":{"login":"copilot"}}}]}},{"isResolved":true,"id":"FINAL_14","path":"final-14.md","line":null,"firstComment":{"nodes":[{"databaseId":100014,"pullRequestReview":{"databaseId":50,"author":{"login":"copilot"}}}]}}]}}}}}]'
    ;;
  *) echo "unexpected gh call: \$*" >&2; exit 9 ;;
esac
EOF

  run "${SCRIPT}" o r 7 "${state_file}"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"SWEEP_RESULT unresolved=1 total=2"* ]]
  [[ "${output}" != *SWEEP_INCOMPLETE* ]]
}

@test "SWEEP_INCOMPLETE: a failed own-identity fetch is reported, never silently skipped" {
  echo '{"schema":4,"owner":"o","repo":"r","pr":7,"processed_reviews":[{"round":1,"review_ids":[50]}],"ledger":[]}' > "${state_file}"
  jq '.round //= 99 | .phase //= "fixed"' "${state_file}" >"${state_file}.fixture" && mv "${state_file}.fixture" "${state_file}"

  stub_bin gh <<EOF
#!/usr/bin/env bash
case "\$*" in
  *"api --hostname github.com user"*) echo "identity fetch failed" >&2; exit 1 ;;
  *"isOutdated path line"*)
    echo '[{"data":{"repository":{"pullRequest":{"reviewThreads":{"pageInfo":{"hasNextPage":false,"endCursor":null},"nodes":[]}}}}}]'
    ;;
  *"nodes { isResolved firstComment"*)
    echo '[{"data":{"repository":{"pullRequest":{"reviewThreads":{"pageInfo":{"hasNextPage":false,"endCursor":null},"nodes":[]}}}}}]'
    ;;
  *) echo "unexpected gh call: \$*" >&2; exit 9 ;;
esac
EOF

  run "${SCRIPT}" o r 7 "${state_file}"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"failed to fetch own identity"* ]]
}

@test "a foreign thread alone yields exit 0 with foreign=1 and no SWEEP_INCOMPLETE" {
  # T_FOREIGN's owning review (200) is above the processed high-water mark (50, the only review
  # processed_reviews records) -- a review that landed after this round started and hasn't been
  # processed yet. It must not block the round.
  echo '{"schema":4,"owner":"o","repo":"r","pr":7,"processed_reviews":[{"round":1,"review_ids":[50]}],"ledger":[]}' > "${state_file}"
  jq '.round //= 99 | .phase //= "fixed"' "${state_file}" >"${state_file}.fixture" && mv "${state_file}.fixture" "${state_file}"

  stub_bin gh <<EOF
#!/usr/bin/env bash
case "\$*" in
  *"resolveReviewThread"*) echo "\$*" >> "${mutation_log}"; echo '{"data":{"resolveReviewThread":{"thread":{"isResolved":true}}}}' ;;
  *"api --hostname github.com user"*) echo "myself" ;;
  *"lastComment"*) echo '{"id":"T_FOREIGN","comment_id":7001,"lastAuthor":"alice","ownerReviewId":50,"ownerLogin":"Copilot"}' ;;
  *"isOutdated path line"*)
    echo '[{"data":{"repository":{"pullRequest":{"reviewThreads":{"pageInfo":{"hasNextPage":false,"endCursor":null},"nodes":[{"id":"T_FOREIGN","isResolved":false,"isOutdated":false,"path":"e.go","line":5,"firstComment":{"nodes":[{"databaseId":7001,"pullRequestReview":{"databaseId":200,"author":{"login":"copilot-pull-request-reviewer"}}}]},"comments":{"totalCount":1,"nodes":[{"databaseId":7001,"author":{"login":"alice"}}]}}]}}}}}]'
    ;;
  *"nodes { isResolved firstComment"*)
    echo '[{"data":{"repository":{"pullRequest":{"reviewThreads":{"pageInfo":{"hasNextPage":false,"endCursor":null},"nodes":[{"isResolved":false,"firstComment":{"nodes":[{"databaseId":7001,"pullRequestReview":{"databaseId":200,"author":{"login":"copilot-pull-request-reviewer"}}}]},"id":"T_FOREIGN","path":"e.go","line":5}]}}}}}]'
    ;;
  *) echo "unexpected gh call: \$*" >&2; exit 9 ;;
esac
EOF

  run "${SCRIPT}" o r 7 "${state_file}"
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"SWEEP_FOREIGN_THREAD detail="*"id=T_FOREIGN"*"owning_review=200"* ]]
  [[ "${output}" == *"SWEEP_RESULT unresolved=1 total=1 foreign=1"* ]]
  [[ "${output}" != *SWEEP_INCOMPLETE* ]]
  [ ! -s "${mutation_log}" ]
}

@test "a foreign thread alongside a genuinely missed non-foreign thread still exits 1 with SWEEP_INCOMPLETE for the latter only" {
  echo '{"schema":4,"owner":"o","repo":"r","pr":7,"processed_reviews":[{"round":1,"review_ids":[50]}],"ledger":[]}' > "${state_file}"
  jq '.round //= 99 | .phase //= "fixed"' "${state_file}" >"${state_file}.fixture" && mv "${state_file}.fixture" "${state_file}"

  stub_bin gh <<EOF
#!/usr/bin/env bash
case "\$*" in
  *"resolveReviewThread"*) echo "\$*" >> "${mutation_log}"; echo '{"data":{"resolveReviewThread":{"thread":{"isResolved":true}}}}' ;;
  *"api --hostname github.com user"*) echo "myself" ;;
  *"lastComment"*) echo '{"id":"T_FOREIGN","comment_id":7001,"lastAuthor":"alice","ownerReviewId":200,"ownerLogin":"Copilot"}
{"id":"T_MISSED","comment_id":7002,"lastAuthor":"alice","ownerReviewId":50,"ownerLogin":"Copilot"}' ;;
  *"isOutdated path line"*)
    echo '[{"data":{"repository":{"pullRequest":{"reviewThreads":{"pageInfo":{"hasNextPage":false,"endCursor":null},"nodes":[{"id":"T_FOREIGN","isResolved":false,"isOutdated":false,"path":"e.go","line":5,"firstComment":{"nodes":[{"databaseId":7001,"pullRequestReview":{"databaseId":200,"author":{"login":"copilot-pull-request-reviewer"}}}]},"comments":{"totalCount":1,"nodes":[{"databaseId":7001,"author":{"login":"alice"}}]}},{"id":"T_MISSED","isResolved":false,"isOutdated":false,"path":"f.go","line":6,"firstComment":{"nodes":[{"databaseId":7002,"pullRequestReview":{"databaseId":50,"author":{"login":"copilot-pull-request-reviewer"}}}]},"comments":{"totalCount":1,"nodes":[{"databaseId":7002,"author":{"login":"alice"}}]}}]}}}}}]'
    ;;
  *"nodes { isResolved firstComment"*)
    echo '[{"data":{"repository":{"pullRequest":{"reviewThreads":{"pageInfo":{"hasNextPage":false,"endCursor":null},"nodes":[{"isResolved":false,"firstComment":{"nodes":[{"databaseId":7001,"pullRequestReview":{"databaseId":200,"author":{"login":"copilot-pull-request-reviewer"}}}]},"id":"T_FOREIGN","path":"e.go","line":5},{"isResolved":false,"firstComment":{"nodes":[{"databaseId":7002,"pullRequestReview":{"databaseId":50,"author":{"login":"copilot-pull-request-reviewer"}}}]},"id":"T_MISSED","path":"f.go","line":6}]}}}}}]'
    ;;
  *) echo "unexpected gh call: \$*" >&2; exit 9 ;;
esac
EOF

  run "${SCRIPT}" o r 7 "${state_file}"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"SWEEP_FOREIGN_THREAD detail="*"id=T_FOREIGN"* ]]
  [[ "${output}" == *"unresolved active thread not accounted for: id=T_MISSED"* ]]
  refute bash -c 'printf "%s\n" "$1" | grep -E "^SWEEP_INCOMPLETE .*T_FOREIGN"' _ "${output}"
  [[ "${output}" == *"SWEEP_RESULT unresolved=2 total=2 foreign=1"* ]]
  [ ! -s "${mutation_log}" ]
}

@test "a null owning-review id yields SWEEP_INCOMPLETE" {
  echo '{"schema":4,"owner":"o","repo":"r","pr":7,"processed_reviews":[{"round":1,"review_ids":[50]}],"ledger":[]}' > "${state_file}"
  jq '.round //= 99 | .phase //= "fixed"' "${state_file}" >"${state_file}.fixture" && mv "${state_file}.fixture" "${state_file}"

  stub_bin gh <<EOF
#!/usr/bin/env bash
case "\$*" in
  *"resolveReviewThread"*) echo "\$*" >> "${mutation_log}"; echo '{"data":{"resolveReviewThread":{"thread":{"isResolved":true}}}}' ;;
  *"api --hostname github.com user"*) echo "myself" ;;
  *"lastComment"*) echo '{"id":"T_NULLOWNER","comment_id":8001,"lastAuthor":"alice","ownerReviewId":50,"ownerLogin":"Copilot"}' ;;
  *"isOutdated path line"*)
    echo '[{"data":{"repository":{"pullRequest":{"reviewThreads":{"pageInfo":{"hasNextPage":false,"endCursor":null},"nodes":[{"id":"T_NULLOWNER","isResolved":false,"isOutdated":false,"path":"g.go","line":7,"firstComment":{"nodes":[]},"comments":{"totalCount":1,"nodes":[{"databaseId":8001,"author":{"login":"alice"}}]}}]}}}}}]'
    ;;
  *"nodes { isResolved firstComment"*)
    echo '[{"data":{"repository":{"pullRequest":{"reviewThreads":{"pageInfo":{"hasNextPage":false,"endCursor":null},"nodes":[{"isResolved":false,"firstComment":{"nodes":[]},"id":"T_NULLOWNER","path":"g.go","line":7}]}}}}}]'
    ;;
  *) echo "unexpected gh call: \$*" >&2; exit 9 ;;
esac
EOF

  run "${SCRIPT}" o r 7 "${state_file}"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"SWEEP_INCOMPLETE detail=owning review id is null or unreadable"*"id=T_NULLOWNER"* ]]
  [[ "${output}" == *"SWEEP_RESULT unresolved=1 total=1 foreign=0"* ]]
  [ ! -s "${mutation_log}" ]
}

@test "a state file with no processed_reviews recorded yields SWEEP_INCOMPLETE" {
  echo '{"schema":4,"owner":"o","repo":"r","pr":7,"ledger":[]}' > "${state_file}"
  jq '.round //= 99 | .phase //= "fixed"' "${state_file}" >"${state_file}.fixture" && mv "${state_file}.fixture" "${state_file}"

  stub_bin gh <<EOF
#!/usr/bin/env bash
case "\$*" in
  *"resolveReviewThread"*) echo "\$*" >> "${mutation_log}"; echo '{"data":{"resolveReviewThread":{"thread":{"isResolved":true}}}}' ;;
  *"api --hostname github.com user"*) echo "myself" ;;
  *"lastComment"*) : ;;
  *"isOutdated path line"*)
    echo '[{"data":{"repository":{"pullRequest":{"reviewThreads":{"pageInfo":{"hasNextPage":false,"endCursor":null},"nodes":[]}}}}}]'
    ;;
  *"nodes { isResolved firstComment"*)
    echo '[{"data":{"repository":{"pullRequest":{"reviewThreads":{"pageInfo":{"hasNextPage":false,"endCursor":null},"nodes":[]}}}}}]'
    ;;
  *) echo "unexpected gh call: \$*" >&2; exit 9 ;;
esac
EOF

  run "${SCRIPT}" o r 7 "${state_file}"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"SWEEP_INCOMPLETE detail=state file has no processed reviews recorded"* ]]
  [[ "${output}" == *"SWEEP_RESULT unresolved=0 total=0 foreign=0"* ]]
  [ ! -s "${mutation_log}" ]
}

@test "REGRESSION: an all-null review_ids set must not make every thread foreign" {
  # The fatal shape the second challenge round found. `[.processed_reviews[]?.review_ids[]?]`
  # collapsing to [null] makes jq's `max` yield null, and jq sorts null below every number, so every
  # numeric owning review id compares "> max" and EVERY unresolved thread would classify foreign
  # with exit 0 -- a whole round's missed feedback excused at once. seed-round.sh does not validate
  # that packet review ids are non-null, so only poll-reviews.sh's behavior stood between this and
  # production. The all-numeric check must reject it and fall back to all-local instead.
  echo '{"schema":4,"owner":"o","repo":"r","pr":7,"processed_reviews":[{"round":1,"review_ids":[null]}],"ledger":[]}' > "${state_file}"
  jq '.round //= 99 | .phase //= "fixed"' "${state_file}" >"${state_file}.fixture" && mv "${state_file}.fixture" "${state_file}"

  stub_bin gh <<EOF
#!/usr/bin/env bash
case "\$*" in
  *"resolveReviewThread"*) echo "\$*" >> "${mutation_log}"; echo '{"data":{"resolveReviewThread":{"thread":{"isResolved":true}}}}' ;;
  *"api --hostname github.com user"*) echo "myself" ;;
  *"lastComment"*) echo '{"id":"T_X","comment_id":8100,"lastAuthor":"alice","ownerReviewId":50,"ownerLogin":"Copilot"}' ;;
  *"isOutdated path line"*)
    echo '[{"data":{"repository":{"pullRequest":{"reviewThreads":{"pageInfo":{"hasNextPage":false,"endCursor":null},"nodes":[{"id":"T_X","isResolved":false,"isOutdated":false,"path":"h.go","line":8,"firstComment":{"nodes":[{"databaseId":8100,"pullRequestReview":{"databaseId":700,"author":{"login":"copilot-pull-request-reviewer"}}}]},"comments":{"totalCount":1,"nodes":[{"databaseId":8100,"author":{"login":"alice"}}]}}]}}}}}]'
    ;;
  *"nodes { isResolved firstComment"*)
    echo '[{"data":{"repository":{"pullRequest":{"reviewThreads":{"pageInfo":{"hasNextPage":false,"endCursor":null},"nodes":[{"isResolved":false,"firstComment":{"nodes":[{"databaseId":8100,"pullRequestReview":{"databaseId":700,"author":{"login":"copilot-pull-request-reviewer"}}}]},"id":"T_X","path":"h.go","line":8}]}}}}}]'
    ;;
  *) echo "unexpected gh call: \$*" >&2; exit 9 ;;
esac
EOF

  run "${SCRIPT}" o r 7 "${state_file}"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"SWEEP_INCOMPLETE detail=processed review ids are not all numeric"* ]]
  # The load-bearing assertion: nothing was excused as foreign.
  [[ "${output}" == *"foreign=0"* ]]
  [[ "${output}" != *"SWEEP_FOREIGN_THREAD"* ]]
  [ ! -s "${mutation_log}" ]
}

@test "a non-numeric review id in processed_reviews yields SWEEP_INCOMPLETE, not a guess" {
  # A string id happens to land in the `unaccounted` bucket through jq's cross-type ordering, which
  # is the safe side by accident rather than by design. Reject the whole set explicitly instead.
  echo '{"schema":4,"owner":"o","repo":"r","pr":7,"processed_reviews":[{"round":1,"review_ids":["700"]}],"ledger":[]}' > "${state_file}"
  jq '.round //= 99 | .phase //= "fixed"' "${state_file}" >"${state_file}.fixture" && mv "${state_file}.fixture" "${state_file}"

  stub_bin gh <<EOF
#!/usr/bin/env bash
case "\$*" in
  *"resolveReviewThread"*) echo "\$*" >> "${mutation_log}"; echo '{"data":{"resolveReviewThread":{"thread":{"isResolved":true}}}}' ;;
  *"api --hostname github.com user"*) echo "myself" ;;
  *"lastComment"*) echo '{"id":"T_S","comment_id":8200,"lastAuthor":"alice","ownerReviewId":50,"ownerLogin":"Copilot"}' ;;
  *"isOutdated path line"*)
    echo '[{"data":{"repository":{"pullRequest":{"reviewThreads":{"pageInfo":{"hasNextPage":false,"endCursor":null},"nodes":[{"id":"T_S","isResolved":false,"isOutdated":false,"path":"h.go","line":8,"firstComment":{"nodes":[{"databaseId":8200,"pullRequestReview":{"databaseId":700,"author":{"login":"copilot-pull-request-reviewer"}}}]},"comments":{"totalCount":1,"nodes":[{"databaseId":8200,"author":{"login":"alice"}}]}}]}}}}}]'
    ;;
  *"nodes { isResolved firstComment"*)
    echo '[{"data":{"repository":{"pullRequest":{"reviewThreads":{"pageInfo":{"hasNextPage":false,"endCursor":null},"nodes":[{"isResolved":false,"firstComment":{"nodes":[{"databaseId":8200,"pullRequestReview":{"databaseId":700,"author":{"login":"copilot-pull-request-reviewer"}}}]},"id":"T_S","path":"h.go","line":8}]}}}}}]'
    ;;
  *) echo "unexpected gh call: \$*" >&2; exit 9 ;;
esac
EOF

  run "${SCRIPT}" o r 7 "${state_file}"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"SWEEP_INCOMPLETE detail=processed review ids are not all numeric"* ]]
  [[ "${output}" == *"foreign=0"* ]]
  [ ! -s "${mutation_log}" ]
}

@test "REGRESSION: a genuinely missed thread owned by the CURRENT round's own review is SWEEP_INCOMPLETE, never foreign" {
  # A baseline-based discriminator gets this backwards: baseline only advances at round close, so
  # during the current round's own sweep a thread owned by that round's own review would read as
  # "above baseline" and misclassify as foreign. processed_reviews already carries the current
  # round's review id (700) because Step 2 seeds it before Step 5 (this script) ever
  # runs -- so 700 is correctly "in the set," never foreign, and an unresolved/unreplied thread
  # owned by it must surface as SWEEP_INCOMPLETE.
  echo '{"schema":4,"owner":"o","repo":"r","pr":7,"round":2,"processed_reviews":[{"round":1,"review_ids":[50]},{"round":2,"review_ids":[700]}],"ledger":[{"comment_id":7100,"review_id":700,"round":2,"source":"copilot","verdict":"push-back","reply_draft":"not applicable"}]}' > "${state_file}"
  jq '.round //= 99 | .phase //= "fixed"' "${state_file}" >"${state_file}.fixture" && mv "${state_file}.fixture" "${state_file}"

  stub_bin gh <<EOF
#!/usr/bin/env bash
case "\$*" in
  *"resolveReviewThread"*) echo "\$*" >> "${mutation_log}"; echo '{"data":{"resolveReviewThread":{"thread":{"isResolved":true}}}}' ;;
  *"api --hostname github.com user"*) echo "myself" ;;
  *"lastComment"*) echo '{"id":"T_CURRENT","comment_id":7100,"lastAuthor":"alice","ownerReviewId":50,"ownerLogin":"Copilot"}' ;;
  *"isOutdated path line"*)
    echo '[{"data":{"repository":{"pullRequest":{"reviewThreads":{"pageInfo":{"hasNextPage":false,"endCursor":null},"nodes":[{"id":"T_CURRENT","isResolved":false,"isOutdated":false,"path":"h.go","line":8,"firstComment":{"nodes":[{"databaseId":7100,"pullRequestReview":{"databaseId":700,"author":{"login":"copilot-pull-request-reviewer"}}}]},"comments":{"totalCount":1,"nodes":[{"databaseId":7100,"author":{"login":"alice"}}]}}]}}}}}]'
    ;;
  *"nodes { isResolved firstComment"*)
    echo '[{"data":{"repository":{"pullRequest":{"reviewThreads":{"pageInfo":{"hasNextPage":false,"endCursor":null},"nodes":[{"isResolved":false,"firstComment":{"nodes":[{"databaseId":7100,"pullRequestReview":{"databaseId":700,"author":{"login":"copilot-pull-request-reviewer"}}}]},"id":"T_CURRENT","path":"h.go","line":8}]}}}}}]'
    ;;
  *) echo "unexpected gh call: \$*" >&2; exit 9 ;;
esac
EOF

  run "${SCRIPT}" o r 7 "${state_file}"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"SWEEP_INCOMPLETE detail=current-round row incomplete comment=7100 review=700"* ]]
  [[ "${output}" != *SWEEP_FOREIGN_THREAD* ]]
  [[ "${output}" != *unaccounted* ]]
  [[ "${output}" == *"SWEEP_RESULT unresolved=1 total=1 foreign=0"* ]]
  [ ! -s "${mutation_log}" ]
}

@test "outdated truncated and human classifications stay stronger than current-round attribution" {
  first="${BATS_TEST_TMPDIR}/current-first.json"
  final="${BATS_TEST_TMPDIR}/current-final.json"
  for kind in truncated human; do
    echo '{"schema":4,"owner":"o","repo":"r","pr":7,"round":2,"phase":"review-received","processed_reviews":[{"round":2,"review_ids":[700]}],"ledger":[{"comment_id":7100,"review_id":700,"round":2,"source":"copilot","verdict":"push-back","reply_draft":"not applicable"}]}' >"${state_file}"
    jq '.round //= 99 | .phase //= "fixed"' "${state_file}" >"${state_file}.fixture" && mv "${state_file}.fixture" "${state_file}"
    if [ "${kind}" = truncated ]; then
      comments='{"totalCount":150,"nodes":[{"databaseId":7100,"author":{"login":"copilot"}}]}'
      expected='outdated thread with truncated comment read, authorship unverified: id=T_CURRENT_KIND path=h.go line=8'
    else
      comments='{"totalCount":2,"nodes":[{"databaseId":7100,"author":{"login":"copilot"}},{"databaseId":7101,"author":{"login":"alice"}}]}'
      expected='outdated thread has a human-authored comment: id=T_CURRENT_KIND path=h.go line=8'
    fi
    jq -nc --argjson comments "${comments}" '[{data:{repository:{pullRequest:{reviewThreads:{pageInfo:{hasNextPage:false,endCursor:null},nodes:[{id:"T_CURRENT_KIND",isResolved:false,isOutdated:true,path:"h.go",line:8,firstComment:{nodes:[{databaseId:7100,pullRequestReview:{databaseId:700,author:{login:"copilot"}}}]},comments:$comments}]}}}}}]' >"${first}"
    jq -nc '[{data:{repository:{pullRequest:{reviewThreads:{pageInfo:{hasNextPage:false,endCursor:null},nodes:[{isResolved:false,id:"T_CURRENT_KIND",path:"h.go",line:8,firstComment:{nodes:[{databaseId:7100,pullRequestReview:{databaseId:700,author:{login:"copilot"}}}]}}]}}}}}]' >"${final}"
    stub_bin gh <<EOF
#!/usr/bin/env bash
case "\$*" in
  *"api user"*) echo myself ;;
  *"lastComment"*) : ;;
  *"isOutdated path line"*) cat "${first}" ;;
  *"nodes { isResolved firstComment"*) cat "${final}" ;;
  *) echo "unexpected gh call: \$*" >&2; exit 9 ;;
esac
EOF
    run "${SCRIPT}" o r 7 "${state_file}"
    [ "${status}" -eq 1 ]
    [[ "${output}" == *"SWEEP_INCOMPLETE detail=${expected}"* ]]
    [[ "${output}" != *"current-round row incomplete"* ]]
  done
}

@test "current-round row matching requires both owner review and first comment identity" {
  echo '{"schema":4,"owner":"o","repo":"r","pr":7,"round":2,"processed_reviews":[{"round":2,"review_ids":[700]}],"ledger":[{"comment_id":7100,"review_id":999,"round":2,"source":"copilot","verdict":"push-back","reply_draft":"not applicable"}]}' >"${state_file}"
  jq '.round //= 99 | .phase //= "fixed"' "${state_file}" >"${state_file}.fixture" && mv "${state_file}.fixture" "${state_file}"
  stub_bin gh <<EOF
#!/usr/bin/env bash
case "\$*" in
  *"api user"*) echo myself ;;
  *"lastComment"*) : ;;
  *"isOutdated path line"*) echo '[{"data":{"repository":{"pullRequest":{"reviewThreads":{"pageInfo":{"hasNextPage":false,"endCursor":null},"nodes":[{"id":"T_MISMATCH","isResolved":false,"isOutdated":false,"path":"h.go","line":8,"firstComment":{"nodes":[{"databaseId":7100,"pullRequestReview":{"databaseId":700,"author":{"login":"copilot"}}}]},"comments":{"totalCount":1,"nodes":[{"databaseId":7100,"author":{"login":"copilot"}}]}}]}}}}}]' ;;
  *"nodes { isResolved firstComment"*) echo '[{"data":{"repository":{"pullRequest":{"reviewThreads":{"pageInfo":{"hasNextPage":false,"endCursor":null},"nodes":[{"isResolved":false,"id":"T_MISMATCH","path":"h.go","line":8,"firstComment":{"nodes":[{"databaseId":7100,"pullRequestReview":{"databaseId":700,"author":{"login":"copilot"}}}]}}]}}}}}]' ;;
  *) echo "unexpected gh call: \$*" >&2; exit 9 ;;
esac
EOF
  run "${SCRIPT}" o r 7 "${state_file}"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"SWEEP_INCOMPLETE detail=current-round ledger gap review=700 comment=7100"* ]]
  [[ "${output}" != *"current-round row incomplete"* ]]
}

@test "a current-round review with no matching row is a ledger gap, never unaccounted" {
  echo '{"schema":4,"owner":"o","repo":"r","pr":7,"round":2,"processed_reviews":[{"round":1,"review_ids":[50]},{"round":2,"review_ids":[700]}],"ledger":[]}' > "${state_file}"
  jq '.round //= 99 | .phase //= "fixed"' "${state_file}" >"${state_file}.fixture" && mv "${state_file}.fixture" "${state_file}"

  stub_bin gh <<EOF
#!/usr/bin/env bash
case "\$*" in
  *"api user"*) echo "myself" ;;
  *"lastComment"*) : ;;
  *"isOutdated path line"*)
    echo '[{"data":{"repository":{"pullRequest":{"reviewThreads":{"pageInfo":{"hasNextPage":false,"endCursor":null},"nodes":[{"id":"T_GAP","isResolved":false,"isOutdated":false,"path":"gap.go","line":9,"firstComment":{"nodes":[{"databaseId":7201,"pullRequestReview":{"databaseId":700,"author":{"login":"copilot"}}}]},"comments":{"totalCount":1,"nodes":[{"databaseId":7201,"author":{"login":"copilot"}}]}}]}}}}}]'
    ;;
  *"nodes { isResolved firstComment"*)
    echo '[{"data":{"repository":{"pullRequest":{"reviewThreads":{"pageInfo":{"hasNextPage":false,"endCursor":null},"nodes":[{"isResolved":false,"firstComment":{"nodes":[{"databaseId":7201,"pullRequestReview":{"databaseId":700,"author":{"login":"copilot"}}}]},"id":"T_GAP","path":"gap.go","line":9}]}}}}}]'
    ;;
  *) echo "unexpected gh call: \$*" >&2; exit 9 ;;
esac
EOF

  run "${SCRIPT}" o r 7 "${state_file}"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"SWEEP_INCOMPLETE detail=current-round ledger gap review=700 comment=7201"* ]]
  [[ "${output}" != *SWEEP_FOREIGN_THREAD* ]]
  [[ "${output}" != *unaccounted* ]]
}

@test "a review below the high-water mark but absent from processed_reviews is SWEEP_INCOMPLETE, not silently excused" {
  # Review 60 is below the max (700) but was never recorded in any processed_reviews entry -- a
  # pre-loop review, a human review, or a round this loop somehow skipped seeding. Neither "ours"
  # (auto-resolve doesn't apply) nor "foreign" (it didn't arrive after everything processed).
  echo '{"schema":4,"owner":"o","repo":"r","pr":7,"processed_reviews":[{"round":1,"review_ids":[50]},{"round":2,"review_ids":[700]}],"ledger":[]}' > "${state_file}"
  jq '.round //= 99 | .phase //= "fixed"' "${state_file}" >"${state_file}.fixture" && mv "${state_file}.fixture" "${state_file}"

  stub_bin gh <<EOF
#!/usr/bin/env bash
case "\$*" in
  *"resolveReviewThread"*) echo "\$*" >> "${mutation_log}"; echo '{"data":{"resolveReviewThread":{"thread":{"isResolved":true}}}}' ;;
  *"api --hostname github.com user"*) echo "myself" ;;
  *"lastComment"*) echo '{"id":"T_STALE","comment_id":7200,"lastAuthor":"alice","ownerReviewId":50,"ownerLogin":"Copilot"}' ;;
  *"isOutdated path line"*)
    echo '[{"data":{"repository":{"pullRequest":{"reviewThreads":{"pageInfo":{"hasNextPage":false,"endCursor":null},"nodes":[{"id":"T_STALE","isResolved":false,"isOutdated":false,"path":"i.go","line":9,"firstComment":{"nodes":[{"databaseId":7200,"pullRequestReview":{"databaseId":60,"author":{"login":"copilot-pull-request-reviewer"}}}]},"comments":{"totalCount":1,"nodes":[{"databaseId":7200,"author":{"login":"alice"}}]}}]}}}}}]'
    ;;
  *"nodes { isResolved firstComment"*)
    echo '[{"data":{"repository":{"pullRequest":{"reviewThreads":{"pageInfo":{"hasNextPage":false,"endCursor":null},"nodes":[{"isResolved":false,"firstComment":{"nodes":[{"databaseId":7200,"pullRequestReview":{"databaseId":60,"author":{"login":"copilot-pull-request-reviewer"}}}]},"id":"T_STALE","path":"i.go","line":9}]}}}}}]'
    ;;
  *) echo "unexpected gh call: \$*" >&2; exit 9 ;;
esac
EOF

  run "${SCRIPT}" o r 7 "${state_file}"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"SWEEP_INCOMPLETE detail=owning review 60 is below the processed high-water mark but was never recorded as processed"*"id=T_STALE"* ]]
  [[ "${output}" != *SWEEP_FOREIGN_THREAD* ]]
  [[ "${output}" == *"SWEEP_RESULT unresolved=1 total=1 foreign=0"* ]]
  [ ! -s "${mutation_log}" ]
}

@test "the did-I-forget-one recovery never auto-resolves a foreign thread, even when lastAuthor==self and the ledger shows a reply" {
  # Without the foreign-aware skip, this thread's lastAuthor==self plus a ledger row showing
  # reply_posted:true would trigger the recovery's resolveReviewThread call -- exactly what must
  # never happen to a thread this loop hasn't taken ownership of.
  jq -n '{"schema":4,"owner":"o","repo":"r","pr":7,"processed_reviews":[{"round":1,"review_ids":[50]}],"ledger":[{"comment_id":9999,"reply_posted":true,"resolved":false}]}' > "${state_file}"
  jq '.round //= 99 | .phase //= "fixed"' "${state_file}" >"${state_file}.fixture" && mv "${state_file}.fixture" "${state_file}"

  stub_bin gh <<EOF
#!/usr/bin/env bash
case "\$*" in
  *"resolveReviewThread"*) echo "\$*" >> "${mutation_log}"; echo '{"data":{"resolveReviewThread":{"thread":{"isResolved":true}}}}' ;;
  *"api --hostname github.com user"*) echo "myself" ;;
  *"lastComment"*) echo '{"id":"T_FOREIGN2","comment_id":9999,"lastAuthor":"myself","ownerReviewId":9000,"ownerLogin":"Copilot"}' ;;
  *"isOutdated path line"*)
    echo '[{"data":{"repository":{"pullRequest":{"reviewThreads":{"pageInfo":{"hasNextPage":false,"endCursor":null},"nodes":[{"id":"T_FOREIGN2","isResolved":false,"isOutdated":false,"path":"j.go","line":11,"firstComment":{"nodes":[{"databaseId":9999,"pullRequestReview":{"databaseId":9000,"author":{"login":"copilot-pull-request-reviewer"}}}]},"comments":{"totalCount":1,"nodes":[{"databaseId":9999,"author":{"login":"myself"}}]}}]}}}}}]'
    ;;
  *"nodes { isResolved firstComment"*)
    echo '[{"data":{"repository":{"pullRequest":{"reviewThreads":{"pageInfo":{"hasNextPage":false,"endCursor":null},"nodes":[{"isResolved":false,"firstComment":{"nodes":[{"databaseId":9999,"pullRequestReview":{"databaseId":9000,"author":{"login":"copilot-pull-request-reviewer"}}}]},"id":"T_FOREIGN2","path":"j.go","line":11}]}}}}}]'
    ;;
  *) echo "unexpected gh call: \$*" >&2; exit 9 ;;
esac
EOF

  run "${SCRIPT}" o r 7 "${state_file}"
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"SWEEP_FOREIGN_THREAD detail="*"id=T_FOREIGN2"* ]]
  [[ "${output}" != *SWEEP_INCOMPLETE* ]]
  [[ "${output}" == *"SWEEP_RESULT unresolved=1 total=1 foreign=1"* ]]
  [ ! -s "${mutation_log}" ]
}

@test "a HUMAN-owned foreign thread is counted separately and still does not block round close" {
  # The deadlock this classification exists for: a human review submitted after the last processed
  # bot review sits above max(processed_reviews), so it is foreign and rightly not this round's
  # defect -- but poll-reviews.sh's guard poll filters to bot logins and seed-round.sh rejects a
  # non-bot reviewer, so max() can NEVER rise to include it. It must be reported as its own count so
  # the termination gate can pause on it instead of blocking forever.
  echo '{"schema":4,"owner":"o","repo":"r","pr":7,"processed_reviews":[{"round":1,"review_ids":[50]}],"ledger":[]}' > "${state_file}"
  jq '.round //= 99 | .phase //= "fixed"' "${state_file}" >"${state_file}.fixture" && mv "${state_file}.fixture" "${state_file}"

  stub_bin gh <<EOF
#!/usr/bin/env bash
case "\$*" in
  *"resolveReviewThread"*) echo "\$*" >> "${mutation_log}"; echo '{"data":{"resolveReviewThread":{"thread":{"isResolved":true}}}}' ;;
  *"api --hostname github.com user"*) echo "myself" ;;
  *"lastComment"*) echo '{"id":"T_HUMANREV","comment_id":7300,"lastAuthor":"alice","ownerReviewId":50,"ownerLogin":"Copilot"}' ;;
  *"isOutdated path line"*)
    echo '[{"data":{"repository":{"pullRequest":{"reviewThreads":{"pageInfo":{"hasNextPage":false,"endCursor":null},"nodes":[{"id":"T_HUMANREV","isResolved":false,"isOutdated":false,"path":"e.go","line":5,"firstComment":{"nodes":[{"databaseId":7300,"pullRequestReview":{"databaseId":900,"author":{"login":"alice"}}}]},"comments":{"totalCount":1,"nodes":[{"databaseId":7300,"author":{"login":"alice"}}]}}]}}}}}]'
    ;;
  *"nodes { isResolved firstComment"*)
    echo '[{"data":{"repository":{"pullRequest":{"reviewThreads":{"pageInfo":{"hasNextPage":false,"endCursor":null},"nodes":[{"isResolved":false,"firstComment":{"nodes":[{"databaseId":7300,"pullRequestReview":{"databaseId":900,"author":{"login":"alice"}}}]},"id":"T_HUMANREV","path":"e.go","line":5}]}}}}}]'
    ;;
  *) echo "unexpected gh call: \$*" >&2; exit 9 ;;
esac
EOF

  run "${SCRIPT}" o r 7 "${state_file}"
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"SWEEP_FOREIGN_THREAD"*"id=T_HUMANREV"*"owner_kind=human"* ]]
  [[ "${output}" == *"SWEEP_RESULT unresolved=1 total=1 foreign=1 foreign_human=1"* ]]
  [[ "${output}" != *SWEEP_INCOMPLETE* ]]
  [ ! -s "${mutation_log}" ]
}

@test "a BOT-owned foreign thread keeps its previous behavior and is not counted as human" {
  echo '{"schema":4,"owner":"o","repo":"r","pr":7,"processed_reviews":[{"round":1,"review_ids":[50]}],"ledger":[]}' > "${state_file}"
  jq '.round //= 99 | .phase //= "fixed"' "${state_file}" >"${state_file}.fixture" && mv "${state_file}.fixture" "${state_file}"

  stub_bin gh <<EOF
#!/usr/bin/env bash
case "\$*" in
  *"resolveReviewThread"*) echo "\$*" >> "${mutation_log}"; echo '{"data":{"resolveReviewThread":{"thread":{"isResolved":true}}}}' ;;
  *"api --hostname github.com user"*) echo "myself" ;;
  *"lastComment"*) echo '{"id":"T_BOTREV","comment_id":7400,"lastAuthor":"alice","ownerReviewId":50,"ownerLogin":"Copilot"}' ;;
  *"isOutdated path line"*)
    echo '[{"data":{"repository":{"pullRequest":{"reviewThreads":{"pageInfo":{"hasNextPage":false,"endCursor":null},"nodes":[{"id":"T_BOTREV","isResolved":false,"isOutdated":false,"path":"e.go","line":5,"firstComment":{"nodes":[{"databaseId":7400,"pullRequestReview":{"databaseId":900,"author":{"login":"copilot-pull-request-reviewer"}}}]},"comments":{"totalCount":1,"nodes":[{"databaseId":7400,"author":{"login":"alice"}}]}}]}}}}}]'
    ;;
  *"nodes { isResolved firstComment"*)
    echo '[{"data":{"repository":{"pullRequest":{"reviewThreads":{"pageInfo":{"hasNextPage":false,"endCursor":null},"nodes":[{"isResolved":false,"firstComment":{"nodes":[{"databaseId":7400,"pullRequestReview":{"databaseId":900,"author":{"login":"copilot-pull-request-reviewer"}}}]},"id":"T_BOTREV","path":"e.go","line":5}]}}}}}]'
    ;;
  *) echo "unexpected gh call: \$*" >&2; exit 9 ;;
esac
EOF

  run "${SCRIPT}" o r 7 "${state_file}"
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"SWEEP_FOREIGN_THREAD"*"id=T_BOTREV"*"owner_kind=bot"* ]]
  [[ "${output}" == *"SWEEP_RESULT unresolved=1 total=1 foreign=1 foreign_human=0"* ]]
  [[ "${output}" != *SWEEP_INCOMPLETE* ]]
  [ ! -s "${mutation_log}" ]
}

@test "an unreadable owning-review AUTHOR on a foreign thread is SWEEP_INCOMPLETE, never guessed either way" {
  # bot-vs-human decides whether the thread is the next round's input or a pause point, so an
  # unreadable author is exactly as unclassifiable as an unreadable review id -- and guessing "bot"
  # would silently promise a guard-poll pickup that can never happen.
  echo '{"schema":4,"owner":"o","repo":"r","pr":7,"processed_reviews":[{"round":1,"review_ids":[50]}],"ledger":[]}' > "${state_file}"
  jq '.round //= 99 | .phase //= "fixed"' "${state_file}" >"${state_file}.fixture" && mv "${state_file}.fixture" "${state_file}"

  stub_bin gh <<EOF
#!/usr/bin/env bash
case "\$*" in
  *"resolveReviewThread"*) echo "\$*" >> "${mutation_log}"; echo '{"data":{"resolveReviewThread":{"thread":{"isResolved":true}}}}' ;;
  *"api --hostname github.com user"*) echo "myself" ;;
  *"lastComment"*) echo '{"id":"T_NOAUTH","comment_id":7500,"lastAuthor":"alice","ownerReviewId":50,"ownerLogin":"Copilot"}' ;;
  *"isOutdated path line"*)
    echo '[{"data":{"repository":{"pullRequest":{"reviewThreads":{"pageInfo":{"hasNextPage":false,"endCursor":null},"nodes":[{"id":"T_NOAUTH","isResolved":false,"isOutdated":false,"path":"e.go","line":5,"firstComment":{"nodes":[{"databaseId":7500,"pullRequestReview":{"databaseId":900,"author":null}}]},"comments":{"totalCount":1,"nodes":[{"databaseId":7500,"author":{"login":"alice"}}]}}]}}}}}]'
    ;;
  *"nodes { isResolved firstComment"*)
    echo '[{"data":{"repository":{"pullRequest":{"reviewThreads":{"pageInfo":{"hasNextPage":false,"endCursor":null},"nodes":[{"isResolved":false,"firstComment":{"nodes":[{"databaseId":7500,"pullRequestReview":{"databaseId":900,"author":null}}]},"id":"T_NOAUTH","path":"e.go","line":5}]}}}}}]'
    ;;
  *) echo "unexpected gh call: \$*" >&2; exit 9 ;;
esac
EOF

  run "${SCRIPT}" o r 7 "${state_file}"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"SWEEP_INCOMPLETE detail=foreign thread's owning review author is unreadable"*"id=T_NOAUTH"* ]]
  [[ "${output}" != *SWEEP_FOREIGN_THREAD* ]]
  [ ! -s "${mutation_log}" ]
}

@test "REGRESSION: the bare 'Copilot' display form is a BOT owner, not a human one" {
  # The narrow matcher this replaced compared two exact case-sensitive strings, but GitHub uses the
  # bare display form `Copilot` for this actor and the loop's canonical matcher --
  # poll-reviews.sh and seed-round.sh -- is case-insensitive
  # and accepts it. Reading it as human turns an ordinary next-round input into pause point 7, which
  # halts the loop to tell the user only a person can clear a thread the guard poll would collect.
  echo '{"schema":4,"owner":"o","repo":"r","pr":7,"processed_reviews":[{"round":1,"review_ids":[50]}],"ledger":[]}' > "${state_file}"
  jq '.round //= 99 | .phase //= "fixed"' "${state_file}" >"${state_file}.fixture" && mv "${state_file}.fixture" "${state_file}"

  stub_bin gh <<EOF
#!/usr/bin/env bash
case "\$*" in
  *"resolveReviewThread"*) echo "\$*" >> "${mutation_log}"; echo '{"data":{"resolveReviewThread":{"thread":{"isResolved":true}}}}' ;;
  *"api --hostname github.com user"*) echo "myself" ;;
  *"lastComment"*) echo '{"id":"T_DISPLAY","comment_id":7600,"lastAuthor":"alice","ownerReviewId":50,"ownerLogin":"Copilot"}' ;;
  *"isOutdated path line"*)
    echo '[{"data":{"repository":{"pullRequest":{"reviewThreads":{"pageInfo":{"hasNextPage":false,"endCursor":null},"nodes":[{"id":"T_DISPLAY","isResolved":false,"isOutdated":false,"path":"e.go","line":5,"firstComment":{"nodes":[{"databaseId":7600,"pullRequestReview":{"databaseId":900,"author":{"login":"Copilot"}}}]},"comments":{"totalCount":1,"nodes":[{"databaseId":7600,"author":{"login":"alice"}}]}}]}}}}}]'
    ;;
  *"nodes { isResolved firstComment"*)
    echo '[{"data":{"repository":{"pullRequest":{"reviewThreads":{"pageInfo":{"hasNextPage":false,"endCursor":null},"nodes":[{"isResolved":false,"firstComment":{"nodes":[{"databaseId":7600,"pullRequestReview":{"databaseId":900,"author":{"login":"Copilot"}}}]},"id":"T_DISPLAY","path":"e.go","line":5}]}}}}}]'
    ;;
  *) echo "unexpected gh call: \$*" >&2; exit 9 ;;
esac
EOF

  run "${SCRIPT}" o r 7 "${state_file}"
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"owner_kind=bot"* ]]
  [[ "${output}" == *"foreign=1 foreign_human=0"* ]]
  [ ! -s "${mutation_log}" ]
}

@test "the REST [bot] suffix form is also a BOT owner, so the matcher stays a superset" {
  echo '{"schema":4,"owner":"o","repo":"r","pr":7,"processed_reviews":[{"round":1,"review_ids":[50]}],"ledger":[]}' > "${state_file}"
  jq '.round //= 99 | .phase //= "fixed"' "${state_file}" >"${state_file}.fixture" && mv "${state_file}.fixture" "${state_file}"

  stub_bin gh <<EOF
#!/usr/bin/env bash
case "\$*" in
  *"resolveReviewThread"*) echo "\$*" >> "${mutation_log}"; echo '{"data":{"resolveReviewThread":{"thread":{"isResolved":true}}}}' ;;
  *"api --hostname github.com user"*) echo "myself" ;;
  *"lastComment"*) echo '{"id":"T_SUFFIX","comment_id":7700,"lastAuthor":"alice","ownerReviewId":50,"ownerLogin":"Copilot"}' ;;
  *"isOutdated path line"*)
    echo '[{"data":{"repository":{"pullRequest":{"reviewThreads":{"pageInfo":{"hasNextPage":false,"endCursor":null},"nodes":[{"id":"T_SUFFIX","isResolved":false,"isOutdated":false,"path":"e.go","line":5,"firstComment":{"nodes":[{"databaseId":7700,"pullRequestReview":{"databaseId":900,"author":{"login":"github-advanced-security[bot]"}}}]},"comments":{"totalCount":1,"nodes":[{"databaseId":7700,"author":{"login":"alice"}}]}}]}}}}}]'
    ;;
  *"nodes { isResolved firstComment"*)
    echo '[{"data":{"repository":{"pullRequest":{"reviewThreads":{"pageInfo":{"hasNextPage":false,"endCursor":null},"nodes":[{"isResolved":false,"firstComment":{"nodes":[{"databaseId":7700,"pullRequestReview":{"databaseId":900,"author":{"login":"github-advanced-security[bot]"}}}]},"id":"T_SUFFIX","path":"e.go","line":5}]}}}}}]'
    ;;
  *) echo "unexpected gh call: \$*" >&2; exit 9 ;;
esac
EOF

  run "${SCRIPT}" o r 7 "${state_file}"
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"owner_kind=bot"* ]]
  [[ "${output}" == *"foreign=1 foreign_human=0"* ]]
}

# --- --read-only --------------------------------------------------------------
#
# The orchestrator's mode, used once per loop at SKILL.md's termination gate to re-derive "zero
# unresolved review threads" without taking a resolve the clerk owns. The default (writing) mode is
# covered by every test above; these pin that the flag actually suppresses both mutation sites and
# that the honest reading -- a resolvable thread reported rather than silently excused -- is what
# comes back.

@test "--read-only issues no mutation for an outdated bot thread and reports it instead" {
  # Same fixture shape as the classification test above, cut to the one thread a writing run WOULD
  # auto-resolve (bot-authored throughout, ledger evidence present). The final count reflects
  # reality under this flag: nothing was resolved, so the thread is still unresolved.
  jq -n '{"schema":4,"owner":"o","repo":"r","pr":7,"processed_reviews":[{"round":1,"review_ids":[50]}],"ledger":[{"comment_id":9001,"verdict":"accept"}]}' > "${state_file}"
  jq '.round //= 99 | .phase //= "fixed"' "${state_file}" >"${state_file}.fixture" && mv "${state_file}.fixture" "${state_file}"

  stub_bin gh <<EOF
#!/usr/bin/env bash
case "\$*" in
  *"resolveReviewThread"*) echo "\$*" >> "${mutation_log}"; echo '{"data":{"resolveReviewThread":{"thread":{"isResolved":true}}}}' ;;
  *"api --hostname github.com user"*) echo "myself" ;;
  *"lastComment"*) : ;;
  *"isOutdated path line"*)
    echo '[{"data":{"repository":{"pullRequest":{"reviewThreads":{"pageInfo":{"hasNextPage":false,"endCursor":null},"nodes":[{"id":"T_BOT","isResolved":false,"isOutdated":true,"path":"a.go","line":10,"firstComment":{"nodes":[{"databaseId":9001,"pullRequestReview":{"databaseId":50,"author":{"login":"copilot-pull-request-reviewer"}}}]},"comments":{"totalCount":2,"nodes":[{"databaseId":9001,"author":{"login":"copilot-pull-request-reviewer"}},{"databaseId":9002,"author":{"login":"github-advanced-security"}}]}}]}}}}}]'
    ;;
  *"nodes { isResolved firstComment"*)
    echo '[{"data":{"repository":{"pullRequest":{"reviewThreads":{"pageInfo":{"hasNextPage":false,"endCursor":null},"nodes":[{"isResolved":false,"firstComment":{"nodes":[{"databaseId":9001,"pullRequestReview":{"databaseId":50,"author":{"login":"copilot-pull-request-reviewer"}}}]},"id":"T_BOT","path":"a.go","line":10}]}}}}}]'
    ;;
  *) echo "unexpected gh call: \$*" >&2; exit 9 ;;
esac
EOF

  run "${SCRIPT}" --read-only o r 7 "${state_file}"
  [ "${status}" -eq 1 ]
  [ ! -s "${mutation_log}" ]
  [[ "${output}" == *"SWEEP_INCOMPLETE detail=read-only: outdated bot-authored thread left unresolved"*"id=T_BOT"* ]]
  [[ "${output}" == *"SWEEP_RESULT unresolved=1 total=1 foreign=0 foreign_human=0"* ]]
}

@test "--read-only leaves a did-I-forget-one thread to its own bucket, reported exactly once" {
  # The writing run of this same fixture recovers T_FORGOT and exits 0 with no SWEEP_INCOMPLETE
  # (see the recovery test above). Read-only must not resolve it, must not record it as recovered
  # (that would drop the deferred report and understate the sweep), and must not add a second line
  # of its own on top of the active bucket's -- one thread, one line.
  jq -n '{"schema":4,"owner":"o","repo":"r","pr":7,"processed_reviews":[{"round":1,"review_ids":[50]}],"ledger":[{"comment_id":555,"reply_posted":true,"resolved":false}]}' > "${state_file}"
  jq '.round //= 99 | .phase //= "fixed"' "${state_file}" >"${state_file}.fixture" && mv "${state_file}.fixture" "${state_file}"

  stub_bin gh <<EOF
#!/usr/bin/env bash
case "\$*" in
  *"resolveReviewThread"*) echo "\$*" >> "${mutation_log}"; echo '{"data":{"resolveReviewThread":{"thread":{"isResolved":true}}}}' ;;
  *"api --hostname github.com user"*) echo "myself" ;;
  *"lastComment"*) echo '{"id":"T_FORGOT","comment_id":555,"lastAuthor":"myself","ownerReviewId":50,"ownerLogin":"Copilot"}' ;;
  *"isOutdated path line"*)
    echo '[{"data":{"repository":{"pullRequest":{"reviewThreads":{"pageInfo":{"hasNextPage":false,"endCursor":null},"nodes":[{"id":"T_FORGOT","isResolved":false,"isOutdated":false,"path":"a.go","line":10,"firstComment":{"nodes":[{"databaseId":555,"pullRequestReview":{"databaseId":50,"author":{"login":"copilot-pull-request-reviewer"}}}]},"comments":{"totalCount":2,"nodes":[{"databaseId":555,"author":{"login":"copilot-pull-request-reviewer"}},{"databaseId":556,"author":{"login":"myself"}}]}}]}}}}}]'
    ;;
  *"nodes { isResolved firstComment"*)
    echo '[{"data":{"repository":{"pullRequest":{"reviewThreads":{"pageInfo":{"hasNextPage":false,"endCursor":null},"nodes":[{"isResolved":false,"firstComment":{"nodes":[{"databaseId":555,"pullRequestReview":{"databaseId":50,"author":{"login":"copilot-pull-request-reviewer"}}}]},"id":"T_FORGOT","path":"a.go","line":10}]}}}}}]'
    ;;
  *) echo "unexpected gh call: \$*" >&2; exit 9 ;;
esac
EOF

  run "${SCRIPT}" --read-only o r 7 "${state_file}"
  [ "${status}" -eq 1 ]
  [ ! -s "${mutation_log}" ]
  [ "$(printf '%s\n' "${output}" | grep -c '^SWEEP_INCOMPLETE ')" -eq 1 ]
  [[ "${output}" == *"unresolved active thread not accounted for: id=T_FORGOT"* ]]
  [[ "${output}" == *"SWEEP_RESULT unresolved=1 total=1 foreign=0 foreign_human=0"* ]]
}

@test "--read-only stays clean when there is genuinely nothing to resolve" {
  # The shape the termination gate expects to see: nothing unresolved, so read-only and writing
  # runs agree exactly and the flag costs nothing. Without this, the two tests above would be
  # consistent with a flag that reports SWEEP_INCOMPLETE unconditionally.
  echo '{"schema":4,"owner":"o","repo":"r","pr":7,"processed_reviews":[{"round":1,"review_ids":[50]}],"ledger":[]}' > "${state_file}"
  jq '.round //= 99 | .phase //= "fixed"' "${state_file}" >"${state_file}.fixture" && mv "${state_file}.fixture" "${state_file}"

  stub_bin gh <<EOF
#!/usr/bin/env bash
case "\$*" in
  *"resolveReviewThread"*) echo "\$*" >> "${mutation_log}"; echo '{"data":{"resolveReviewThread":{"thread":{"isResolved":true}}}}' ;;
  *"api --hostname github.com user"*) echo "myself" ;;
  *"lastComment"*) : ;;
  *"isOutdated path line"*)
    echo '[{"data":{"repository":{"pullRequest":{"reviewThreads":{"pageInfo":{"hasNextPage":false,"endCursor":null},"nodes":[]}}}}}]'
    ;;
  *"nodes { isResolved firstComment"*)
    echo '[{"data":{"repository":{"pullRequest":{"reviewThreads":{"pageInfo":{"hasNextPage":false,"endCursor":null},"nodes":[{"isResolved":true,"id":"FINAL_31","path":"final-31.md","line":null,"firstComment":{"nodes":[{"databaseId":100031,"pullRequestReview":{"databaseId":50,"author":{"login":"copilot"}}}]}},{"isResolved":true,"id":"FINAL_32","path":"final-32.md","line":null,"firstComment":{"nodes":[{"databaseId":100032,"pullRequestReview":{"databaseId":50,"author":{"login":"copilot"}}}]}}]}}}}}]'
    ;;
  *) echo "unexpected gh call: \$*" >&2; exit 9 ;;
esac
EOF

  run "${SCRIPT}" --read-only o r 7 "${state_file}"
  [ "${status}" -eq 0 ]
  [ ! -s "${mutation_log}" ]
  [[ "${output}" != *SWEEP_INCOMPLETE* ]]
  [[ "${output}" == *"SWEEP_RESULT unresolved=0 total=2 foreign=0 foreign_human=0"* ]]
}

@test "an unknown flag anywhere in the leading option run is refused, never silently read as <owner>" {
  # Without the flag parser's catch-all, `--reed-only` would land in \$1 (or, once shifted past a
  # recognized flag, in whatever positional slot came next) as the owner, and the sweep would run
  # against a nonexistent repo -- a typo turning into a confusing GraphQL failure instead of a clear
  # refusal. Nothing is fetched, so no stub is needed.
  echo '{"schema":4,"owner":"o","repo":"r","pr":7,"processed_reviews":[{"round":1,"review_ids":[50]}],"ledger":[]}' > "${state_file}"
  jq '.round //= 99 | .phase //= "fixed"' "${state_file}" >"${state_file}.fixture" && mv "${state_file}.fixture" "${state_file}"
  run "${SCRIPT}" --reed-only o r 7 "${state_file}"
  [ "${status}" -eq 2 ]
  [[ "${output}" == *"SWEEP_INCOMPLETE detail=unknown argument '--reed-only'"* ]]
}

@test "a trailing --read-only is refused, never silently ignored into writing mode" {
  # The misparse that would fail in the UNSAFE direction: without the trailing-argument check, a
  # `--read-only` after the four operands would fall past the leading option run, read_only would
  # stay false, and the sweep would issue the resolveReviewThread mutations the flag exists to
  # suppress -- silently, with a clean SWEEP_RESULT. "Options after operands" is the more common CLI
  # habit, so this shape is likely, not exotic. The script refuses it loudly, naming the
  # leading-only rule. Nothing is fetched, so no stub is needed.
  echo '{"schema":4,"owner":"o","repo":"r","pr":7,"processed_reviews":[{"round":1,"review_ids":[50]}],"ledger":[]}' > "${state_file}"
  jq '.round //= 99 | .phase //= "fixed"' "${state_file}" >"${state_file}.fixture" && mv "${state_file}.fixture" "${state_file}"
  run "${SCRIPT}" o r 7 "${state_file}" --read-only
  [ "${status}" -eq 2 ]
  [[ "${output}" == *"unexpected argument after <state-file>: '--read-only'"* ]]
  [[ "${output}" == *"options are leading-only"* ]]
}

@test "leading read-only with a trailing operand preserves state and makes no GitHub call" {
  jq -n '{schema:4,owner:"o",repo:"r",pr:7,round:1,phase:"fixed",processed_reviews:[{round:1,review_ids:[50]}],ledger:[]}' >"${state_file}"
  cp "${state_file}" "${state_file}.before"
  calls="${BATS_TEST_TMPDIR}/gh.calls"
  stub_bin gh <<EOF
#!/usr/bin/env bash
: >"${calls}"
exit 99
EOF
  run "${SCRIPT}" --read-only o r 7 "${state_file}" extra-operand
  [ "${status}" -eq 2 ]
  [[ "${output}" == *"unexpected argument after <state-file>: 'extra-operand'"* ]]
  [ ! -e "${calls}" ]
  cmp "${state_file}.before" "${state_file}"
}

@test "any extra argument after <state-file> is refused, not ignored" {
  # Same tail guard, non-flag shape: a fifth operand (a stray path, a shell-glob leftover) must not
  # be dropped on the floor either. Binding only \$1..\$4 and never looking at the rest would
  # discard every trailing argument silently.
  echo '{"schema":4,"owner":"o","repo":"r","pr":7,"processed_reviews":[{"round":1,"review_ids":[50]}],"ledger":[]}' > "${state_file}"
  jq '.round //= 99 | .phase //= "fixed"' "${state_file}" >"${state_file}.fixture" && mv "${state_file}.fixture" "${state_file}"
  run "${SCRIPT}" o r 7 "${state_file}" extra-operand
  [ "${status}" -eq 2 ]
  [[ "${output}" == *"unexpected argument after <state-file>: 'extra-operand'"* ]]
}

@test "a known flag followed by an unknown flag is refused, not shifted into <owner>" {
  # The flag parser loops rather than testing \$1 once, so a recognized `--read-only` followed by an
  # unknown flag must still hit the `--*` catch-all instead of `--reed-only` being shifted into
  # <owner> -- which would misparse every remaining positional and surface as a wrong-cause
  # SWEEP_INCOMPLETE (state file / graphql fetch) rather than this `unknown argument` refusal.
  echo '{"schema":4,"owner":"o","repo":"r","pr":7,"processed_reviews":[{"round":1,"review_ids":[50]}],"ledger":[]}' > "${state_file}"
  jq '.round //= 99 | .phase //= "fixed"' "${state_file}" >"${state_file}.fixture" && mv "${state_file}.fixture" "${state_file}"
  run "${SCRIPT}" --read-only --reed-only o r 7 "${state_file}"
  [ "${status}" -eq 2 ]
  [[ "${output}" == *"SWEEP_INCOMPLETE detail=unknown argument '--reed-only'"* ]]
  [[ "${output}" != *"graphql reviewThreads fetch failed"* ]]
}

@test "SWEEP_INCOMPLETE: a foreign thread appearing only in the final fetch with an unreadable owner is not released" {
  # Section 1 refuses to classify a foreign thread whose owning review author is unreadable and
  # reports SWEEP_INCOMPLETE. The final count must apply the same rule, or a thread appearing
  # between the two fetches with a null author is counted as foreign and released -- the exact
  # guess the header says is never made. At the round-close gate a released thread is one nobody
  # looks at again.
  echo '{"schema":4,"owner":"o","repo":"r","pr":7,"processed_reviews":[{"round":1,"review_ids":[50]}],"ledger":[]}' > "${state_file}"
  jq '.round //= 99 | .phase //= "fixed"' "${state_file}" >"${state_file}.fixture" && mv "${state_file}.fixture" "${state_file}"

  stub_bin gh <<EOF
#!/usr/bin/env bash
case "\$*" in
  *"resolveReviewThread"*) echo "\$*" >> "${mutation_log}"; echo '{"data":{"resolveReviewThread":{"thread":{"isResolved":true}}}}' ;;
  *"api --hostname github.com user"*) echo "myself" ;;
  *"lastComment"*) : ;;
  *"isOutdated path line"*)
    echo '[{"data":{"repository":{"pullRequest":{"reviewThreads":{"pageInfo":{"hasNextPage":false,"endCursor":null},"nodes":[]}}}}}]'
    ;;
  *"nodes { isResolved firstComment"*)
    echo '[{"data":{"repository":{"pullRequest":{"reviewThreads":{"pageInfo":{"hasNextPage":false,"endCursor":null},"nodes":[{"isResolved":false,"firstComment":{"nodes":[{"databaseId":9001,"pullRequestReview":{"databaseId":200,"author":null}}]},"id":"FINAL_33","path":"final-33.md","line":null}]}}}}}]'
    ;;
  *) echo "unexpected gh call: \$*" >&2; exit 9 ;;
esac
EOF

  run "${SCRIPT}" o r 7 "${state_file}"
  [[ "${output}" == *SWEEP_INCOMPLETE* ]] || { echo "${output}"; false; }
  [[ "${output}" == *"owning review author is unreadable"* ]]
  # Exit 1, the incomplete-sweep code -- not 2, which is reserved for a fetch or parse that failed.
  [ "${status}" -eq 1 ]
  [ ! -s "${mutation_log}" ]
}

@test "SWEEP_INCOMPLETE: a final read with no pages is never a completed sweep" {
  # `--slurp` wraps each page in the outer array, so an answered request carries at least one page
  # with a `nodes` array. `[]` is zero pages, and both count branches are `map(...)|length` over
  # `.[]…nodes[]` -- they read zero out of it. Measured: `SWEEP_RESULT unresolved=0 total=0
  # foreign=0 foreign_human=0` at exit 0, which tells the round-close gate the PR is clean on a read
  # that returned nothing at all.
  echo '{"schema":4,"owner":"o","repo":"r","pr":7,"processed_reviews":[{"round":1,"review_ids":[50]}],"ledger":[]}' > "${state_file}"
  jq '.round //= 99 | .phase //= "fixed"' "${state_file}" >"${state_file}.fixture" && mv "${state_file}.fixture" "${state_file}"

  stub_bin gh <<EOF
#!/usr/bin/env bash
case "\$*" in
  *"resolveReviewThread"*) echo "\$*" >> "${mutation_log}"; echo '{"data":{"resolveReviewThread":{"thread":{"isResolved":true}}}}' ;;
  *"api --hostname github.com user"*) echo "myself" ;;
  *"lastComment"*) : ;;
  *"isOutdated path line"*)
    echo '[{"data":{"repository":{"pullRequest":{"reviewThreads":{"pageInfo":{"hasNextPage":false,"endCursor":null},"nodes":[]}}}}}]'
    ;;
  *"nodes { isResolved firstComment"*) echo '[]' ;;
  *) echo "unexpected gh call: \$*" >&2; exit 9 ;;
esac
EOF

  run "${SCRIPT}" o r 7 "${state_file}"
  [ "${status}" -eq 2 ] || { echo "${output}"; false; }
  [[ "${output}" == *"SWEEP_INCOMPLETE detail=final unresolved-count"* ]] || { echo "${output}"; false; }
  [[ "${output}" != *SWEEP_RESULT* ]]
}

@test "SWEEP_INCOMPLETE: an EMPTY owner login in the final fetch is unreadable too, not a human" {
  # Section 1 reads the field as `.ownerLogin // ""` and refuses anything that comes out empty, so
  # an empty login is exactly as unclassifiable there as a missing one. A final count testing only
  # `== null` would count an empty string as foreign AND as foreign_human -- released, and
  # classified as a human on nothing but the absence of a bot pattern.
  echo '{"schema":4,"owner":"o","repo":"r","pr":7,"processed_reviews":[{"round":1,"review_ids":[50]}],"ledger":[]}' > "${state_file}"
  jq '.round //= 99 | .phase //= "fixed"' "${state_file}" >"${state_file}.fixture" && mv "${state_file}.fixture" "${state_file}"

  stub_bin gh <<EOF
#!/usr/bin/env bash
case "\$*" in
  *"resolveReviewThread"*) echo "\$*" >> "${mutation_log}"; echo '{"data":{"resolveReviewThread":{"thread":{"isResolved":true}}}}' ;;
  *"api --hostname github.com user"*) echo "myself" ;;
  *"lastComment"*) : ;;
  *"isOutdated path line"*)
    echo '[{"data":{"repository":{"pullRequest":{"reviewThreads":{"pageInfo":{"hasNextPage":false,"endCursor":null},"nodes":[]}}}}}]'
    ;;
  *"nodes { isResolved firstComment"*)
    echo '[{"data":{"repository":{"pullRequest":{"reviewThreads":{"pageInfo":{"hasNextPage":false,"endCursor":null},"nodes":[{"isResolved":false,"firstComment":{"nodes":[{"databaseId":9002,"pullRequestReview":{"databaseId":200,"author":{"login":""}}}]},"id":"FINAL_34","path":"final-34.md","line":null}]}}}}}]'
    ;;
  *) echo "unexpected gh call: \$*" >&2; exit 9 ;;
esac
EOF

  run "${SCRIPT}" o r 7 "${state_file}"
  [[ "${output}" == *SWEEP_INCOMPLETE* ]] || { echo "${output}"; false; }
  [[ "${output}" == *"owning review author is unreadable"* ]] || { echo "${output}"; false; }
  [ "${status}" -eq 1 ]
  [ ! -s "${mutation_log}" ]
  # ...and it is not reported as a human-owned thread on the way out either: `foreign_human` drives
  # a different pause point, and an empty login is no more a human than it is a bot.
  [[ "${output}" == *"foreign_human=0"* ]] || { echo "${output}"; false; }
}

@test "SWEEP_INCOMPLETE: a thread whose isResolved is null is unreadable, not resolved" {
  # GraphQL answers a partial failure with `data` present and the failed fields null, so a node can
  # arrive with `isResolved: null` on an otherwise well-formed response. `select(.isResolved ==
  # false)` then puts that thread in NO partition: it is never resolved, never reported, never
  # counted as unresolved -- while `total` still includes it. Unguarded, a two-thread response
  # with one null passes the shape check and counts `unresolved=0`, telling the round-close gate
  # the PR is clean on a read that cannot say whether one of its threads is open. That is the same
  # guess this script already refuses to make about an unreadable owner login.
  echo '{"schema":4,"owner":"o","repo":"r","pr":7,"processed_reviews":[{"round":1,"review_ids":[50]}],"ledger":[]}' > "${state_file}"
  jq '.round //= 99 | .phase //= "fixed"' "${state_file}" >"${state_file}.fixture" && mv "${state_file}.fixture" "${state_file}"

  stub_bin gh <<EOF
#!/usr/bin/env bash
case "\$*" in
  *"resolveReviewThread"*) echo "\$*" >> "${mutation_log}"; echo '{"data":{"resolveReviewThread":{"thread":{"isResolved":true}}}}' ;;
  *"api --hostname github.com user"*) echo "myself" ;;
  *"lastComment"*) : ;;
  *"isOutdated path line"*)
    echo '[{"data":{"repository":{"pullRequest":{"reviewThreads":{"pageInfo":{"hasNextPage":false,"endCursor":null},"nodes":[{"id":"T1","isResolved":null,"isOutdated":false,"path":"a.md","line":1,"firstComment":{"nodes":[{"databaseId":11,"pullRequestReview":{"databaseId":50,"author":{"login":"copilot"}}}]}}]}}}}}]'
    ;;
  *"nodes { isResolved firstComment"*) echo '[]' ;;
  *) echo "unexpected gh call: \$*" >&2; exit 9 ;;
esac
EOF

  run "${SCRIPT}" o r 7 "${state_file}"
  [ "${status}" -eq 2 ] || { echo "${output}"; false; }
  [[ "${output}" == *"non-boolean isResolved"* ]] || { echo "${output}"; false; }
  [[ "${output}" != *SWEEP_RESULT* ]]
  # ...and it never resolved anything on the strength of a state it could not read.
  [ ! -s "${mutation_log}" ]
}

@test "SWEEP_INCOMPLETE: the FINAL count read types isResolved too" {
  # The same gap at the read whose numbers the round-close and termination gates are handed. Section
  # 1 can be clean and this one still be handed a null, since they are two separate fetches.
  echo '{"schema":4,"owner":"o","repo":"r","pr":7,"processed_reviews":[{"round":1,"review_ids":[50]}],"ledger":[]}' > "${state_file}"
  jq '.round //= 99 | .phase //= "fixed"' "${state_file}" >"${state_file}.fixture" && mv "${state_file}.fixture" "${state_file}"

  stub_bin gh <<EOF
#!/usr/bin/env bash
case "\$*" in
  *"resolveReviewThread"*) echo "\$*" >> "${mutation_log}"; echo '{"data":{"resolveReviewThread":{"thread":{"isResolved":true}}}}' ;;
  *"api --hostname github.com user"*) echo "myself" ;;
  *"lastComment"*) : ;;
  *"isOutdated path line"*)
    echo '[{"data":{"repository":{"pullRequest":{"reviewThreads":{"pageInfo":{"hasNextPage":false,"endCursor":null},"nodes":[]}}}}}]'
    ;;
  *"nodes { isResolved firstComment"*)
    echo '[{"data":{"repository":{"pullRequest":{"reviewThreads":{"nodes":[{"isResolved":null,"firstComment":{"nodes":[{"databaseId":11,"pullRequestReview":{"databaseId":50,"author":{"login":"copilot"}}}]},"id":"FINAL_35","path":"final-35.md","line":null}]}}}}}]'
    ;;
  *) echo "unexpected gh call: \$*" >&2; exit 9 ;;
esac
EOF

  run "${SCRIPT}" o r 7 "${state_file}"
  [ "${status}" -eq 2 ] || { echo "${output}"; false; }
  [[ "${output}" == *"isResolved is not a boolean"* ]] || { echo "${output}"; false; }
  [[ "${output}" != *SWEEP_RESULT* ]]
}

@test "SWEEP_INCOMPLETE: a final read whose pagination never ran out is not a completed sweep" {
  # A last page still declaring `hasNextPage: true` means threads were never fetched, and an
  # unresolved thread that never arrived is invisible to a count taken over what did -- all-zeros at
  # exit 0, the same fail-open as a zero-page response one step further in.
  echo '{"schema":4,"owner":"o","repo":"r","pr":7,"processed_reviews":[{"round":1,"review_ids":[50]}],"ledger":[]}' > "${state_file}"
  jq '.round //= 99 | .phase //= "fixed"' "${state_file}" >"${state_file}.fixture" && mv "${state_file}.fixture" "${state_file}"

  stub_bin gh <<EOF
#!/usr/bin/env bash
case "\$*" in
  *"resolveReviewThread"*) echo "\$*" >> "${mutation_log}"; echo '{"data":{"resolveReviewThread":{"thread":{"isResolved":true}}}}' ;;
  *"api --hostname github.com user"*) echo "myself" ;;
  *"lastComment"*) : ;;
  *"isOutdated path line"*)
    echo '[{"data":{"repository":{"pullRequest":{"reviewThreads":{"pageInfo":{"hasNextPage":false,"endCursor":null},"nodes":[]}}}}}]'
    ;;
  *"nodes { isResolved firstComment"*)
    echo '[{"data":{"repository":{"pullRequest":{"reviewThreads":{"pageInfo":{"hasNextPage":true,"endCursor":"c1"},"nodes":[{"isResolved":true,"firstComment":{"nodes":[{"databaseId":11,"pullRequestReview":{"databaseId":50,"author":{"login":"copilot"}}}]},"id":"FINAL_36","path":"final-36.md","line":null}]}}}}}]'
    ;;
  *) echo "unexpected gh call: \$*" >&2; exit 9 ;;
esac
EOF

  run "${SCRIPT}" o r 7 "${state_file}"
  [ "${status}" -eq 2 ] || { echo "${output}"; false; }
  [[ "${output}" == *"pagination that never ran out"* ]] || { echo "${output}"; false; }
  [[ "${output}" != *SWEEP_RESULT* ]]
}

# --- ISSUE-126: final snapshot authority and fresh mutation authorization -----------------

security_state() {
  jq -n --argjson ids "${1:-[50]}" --argjson ledger "${2:-[]}" \
    '{schema:4,owner:"o",repo:"r",pr:7,round:1,phase:"sweep",processed_reviews:[{round:1,review_ids:$ids}],ledger:$ledger}' \
    > "${state_file}"
  jq '.round //= 99 | .phase //= "fixed"' "${state_file}" >"${state_file}.fixture" && mv "${state_file}.fixture" "${state_file}"
}

install_security_stub() {
  first_response="${BATS_TEST_TMPDIR}/first.json"
  recovery_response="${BATS_TEST_TMPDIR}/recovery.jsonl"
  final_response="${BATS_TEST_TMPDIR}/final.json"
  mutation_response="${BATS_TEST_TMPDIR}/mutation.json"
  call_log="${BATS_TEST_TMPDIR}/calls.log"
  : > "${recovery_response}"
  : > "${call_log}"
  : > "${mutation_log}"
  echo '[{"data":{"repository":{"pullRequest":{"reviewThreads":{"pageInfo":{"hasNextPage":false,"endCursor":null},"nodes":[]}}}}}]' > "${first_response}"
  cp "${first_response}" "${final_response}"
  echo '{"data":{"resolveReviewThread":{"thread":{"isResolved":true}}}}' > "${mutation_response}"
  export first_response recovery_response final_response mutation_response call_log mutation_log

  stub_bin gh <<'EOF'
#!/usr/bin/env bash
printf '%q ' "$@" >> "${call_log}"
printf '\n' >> "${call_log}"
case "$*" in
  *"resolveReviewThread"*)
    printf '%q ' "$@" >> "${mutation_log}"
    printf '\n' >> "${mutation_log}"
    cat "${mutation_response}"
    ;;
  *"api --hostname github.com user"*) echo "myself" ;;
  *"lastComment"*) cat "${recovery_response}" ;;
  *"isOutdated path line"*) cat "${first_response}" ;;
  *"nodes { isResolved firstComment"*) cat "${final_response}" ;;
  *) echo "unexpected gh call: $*" >&2; exit 9 ;;
esac
EOF
}

@test "ISSUE-126 final-only paginated foreign details and counts come from one final snapshot" {
  security_state
  install_security_stub
  cat > "${final_response}" <<'JSON'
[{"data":{"repository":{"pullRequest":{"reviewThreads":{"pageInfo":{"hasNextPage":true,"endCursor":"page-2"},"nodes":[{"id":"F_HUMAN","isResolved":false,"path":"h.go","line":8,"firstComment":{"nodes":[{"databaseId":8001,"pullRequestReview":{"databaseId":200,"author":{"login":"alice"}}}]}},{"id":"F_RESOLVED","isResolved":true,"path":"done.go","line":9,"firstComment":{"nodes":[{"databaseId":8002,"pullRequestReview":{"databaseId":201,"author":{"login":"alice"}}}]}}]}}}}},{"data":{"repository":{"pullRequest":{"reviewThreads":{"pageInfo":{"hasNextPage":false,"endCursor":null},"nodes":[{"id":"F_BOT","isResolved":false,"path":"b.go","line":null,"firstComment":{"nodes":[{"databaseId":8003,"pullRequestReview":{"databaseId":202,"author":{"login":"Copilot"}}}]}}]}}}}}]
JSON
  run "${SCRIPT}" o r 7 "${state_file}"
  [ "${status}" -eq 0 ]
  [ "$(printf '%s\n' "${output}" | grep -c '^SWEEP_FOREIGN_THREAD ')" -eq 2 ]
  [[ "${output}" == *"id=F_HUMAN"*"owner_kind=human"* ]]
  [[ "${output}" == *"id=F_BOT"*"owner_kind=bot"* ]]
  [[ "${output}" == *"SWEEP_RESULT unresolved=2 total=3 foreign=2 foreign_human=1"* ]]
}

@test "ISSUE-126 provisional foreign routing disappears and unchanged final foreign emits once" {
  security_state
  install_security_stub
  cat > "${first_response}" <<'JSON'
[{"data":{"repository":{"pullRequest":{"reviewThreads":{"pageInfo":{"hasNextPage":false,"endCursor":null},"nodes":[{"id":"GONE","isResolved":false,"isOutdated":false,"path":"gone.go","line":1,"firstComment":{"nodes":[{"databaseId":8101,"pullRequestReview":{"databaseId":200,"author":{"login":"alice"}}}]},"comments":{"totalCount":1,"nodes":[{"databaseId":8101,"author":{"login":"alice"}}]}}]}}}}}]
JSON
  run "${SCRIPT}" o r 7 "${state_file}"
  [ "${status}" -eq 0 ]
  [[ "${output}" != *GONE* ]]

  cp "${first_response}" "${final_response}"
  run "${SCRIPT}" o r 7 "${state_file}"
  [ "${status}" -eq 0 ]
  [ "$(printf '%s\n' "${output}" | grep -c 'id=GONE')" -eq 1 ]
}

@test "ISSUE-126 final foreign login types fail closed with per-record detail" {
  for login in 'null' '""' '7' 'true' '{}'; do
    security_state
    install_security_stub
    jq -nc --argjson login "${login}" '[{"data":{"repository":{"pullRequest":{"reviewThreads":{"pageInfo":{"hasNextPage":false,"endCursor":null},"nodes":[{"id":"BAD_LOGIN","isResolved":false,"path":"x.go","line":1,"firstComment":{"nodes":[{"databaseId":8201,"pullRequestReview":{"databaseId":200,"author":{"login":$login}}}]}}]}}}}}]' > "${final_response}"
    run "${SCRIPT}" o r 7 "${state_file}"
    [ "${status}" -eq 1 ]
    [[ "${output}" == *SWEEP_INCOMPLETE*BAD_LOGIN* ]]
    [[ "${output}" != *"SWEEP_FOREIGN_THREAD"* ]]
  done
}

@test "ISSUE-126 resolved thread with null author does not block a clean final sweep" {
  security_state
  install_security_stub
  cat > "${final_response}" <<'JSON'
[{"data":{"repository":{"pullRequest":{"reviewThreads":{"pageInfo":{"hasNextPage":false,"endCursor":null},"nodes":[{"id":"RESOLVED_NULL_AUTHOR","isResolved":true,"path":"done.go","line":null,"firstComment":{"nodes":[{"databaseId":8251,"pullRequestReview":{"databaseId":200,"author":null}}]}}]}}}}}]
JSON
  run "${SCRIPT}" o r 7 "${state_file}"
  [ "${status}" -eq 0 ] || { echo "${output}"; false; }
  [[ "${output}" == *"SWEEP_RESULT unresolved=0 total=1"* ]]
  [[ "${output}" != *SWEEP_INCOMPLETE* ]]
}

@test "ISSUE-126 recovery uses fresh typed owner authority and unique coherent ledger evidence" {
  local owner

  echo '{"owner":"o","repo":"r","pr":7,"processed_reviews":[{"review_ids":[50]}],"ledger":{"forged":{"comment_id":555,"reply_posted":true,"resolved":false}}}' > "${state_file}"
  jq '.round //= 99 | .phase //= "fixed"' "${state_file}" >"${state_file}.fixture" && mv "${state_file}.fixture" "${state_file}"
  install_security_stub
  echo '{"id":"OBJECT_LEDGER","comment_id":555,"ownerReviewId":50,"ownerLogin":"Copilot","lastAuthor":"myself"}' > "${recovery_response}"
  run "${SCRIPT}" o r 7 "${state_file}"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"state ledger is not an array"* ]]
  [ ! -s "${mutation_log}" ]

  for processed in '{"x":{"review_ids":[50]}}' '[{"review_ids":{"y":50}}]'; do
    jq -nc --argjson processed "${processed}" '{owner:"o",repo:"r",pr:7,processed_reviews:$processed,ledger:[{comment_id:555,reply_posted:true,resolved:false}]}' > "${state_file}"
    jq '.round //= 99 | .phase //= "fixed"' "${state_file}" >"${state_file}.fixture" && mv "${state_file}.fixture" "${state_file}"
    install_security_stub
    echo '{"id":"BAD_PROCESSED_CONTAINER","comment_id":555,"ownerReviewId":50,"ownerLogin":"Copilot","lastAuthor":"myself"}' > "${recovery_response}"
    run "${SCRIPT}" o r 7 "${state_file}"
    [ "${status}" -eq 1 ]
    [[ "${output}" == *"processed_reviews/review_ids containers are not arrays"* ]]
    [ ! -s "${mutation_log}" ]
  done

  for owner in '200' 'null' '"50"' '50.5' '0' '-1' '{}' '[]'; do
    security_state '[50]' '[{"comment_id":555,"reply_posted":true,"resolved":false}]'
    install_security_stub
    jq -nc --argjson owner "${owner}" '{id:"RACE",comment_id:555,ownerReviewId:$owner,ownerLogin:"Copilot",lastAuthor:"myself"}' > "${recovery_response}"
    run "${SCRIPT}" o r 7 "${state_file}"
    [ ! -s "${mutation_log}" ]
  done

  for comment_id in 'null' '"555"' '555.5' '0' '-1' 'true' '{}' '[]'; do
    security_state '[50]' '[{"comment_id":555,"reply_posted":true,"resolved":false}]'
    install_security_stub
    jq -nc --argjson cid "${comment_id}" '{id:"BAD_COMMENT",comment_id:$cid,ownerReviewId:50,ownerLogin:"Copilot",lastAuthor:"myself"}' > "${recovery_response}"
    run "${SCRIPT}" o r 7 "${state_file}"
    [ ! -s "${mutation_log}" ]
  done

  for ledger in '[]' '[{"comment_id":555,"reply_posted":true,"resolved":false},{"comment_id":555,"reply_posted":true,"resolved":false}]' '[{"comment_id":555,"reply_posted":true,"resolved":false},{"comment_id":"555","reply_posted":true,"resolved":false}]'; do
    security_state '[50]' "${ledger}"
    install_security_stub
    echo '{"id":"EVIDENCE","comment_id":555,"ownerReviewId":50,"ownerLogin":"Copilot","lastAuthor":"myself"}' > "${recovery_response}"
    run "${SCRIPT}" o r 7 "${state_file}"
    [ ! -s "${mutation_log}" ]
  done

  security_state '[50]' '[{"comment_id":555,"reply_posted":true,"resolved":true}]'
  install_security_stub
  echo '{"id":"ALREADY_RESOLVED","comment_id":555,"ownerReviewId":50,"ownerLogin":"Copilot","lastAuthor":"myself"}' > "${recovery_response}"
  run "${SCRIPT}" o r 7 "${state_file}"
  [ "${status}" -eq 0 ] || { echo "${output}"; false; }
  [ ! -s "${mutation_log}" ]

  for ledger in '[{"comment_id":555,"reply_posted":true,"resolved":null}]' '[{"comment_id":555,"reply_posted":true,"resolved":"false"}]'; do
    security_state '[50]' "${ledger}"
    install_security_stub
    echo '{"id":"MALFORMED_RESOLVED","comment_id":555,"ownerReviewId":50,"ownerLogin":"Copilot","lastAuthor":"myself"}' > "${recovery_response}"
    run "${SCRIPT}" o r 7 "${state_file}"
    [ "${status}" -eq 1 ]
    [[ "${output}" == *"missing, duplicate, or malformed ledger evidence"* ]]
    [ ! -s "${mutation_log}" ]
  done

  security_state '[50]' '[{"comment_id":555,"reply_posted":true}]'
  install_security_stub
  echo '{"id":"MISSING_RESOLVED","comment_id":555,"ownerReviewId":50,"ownerLogin":"Copilot","lastAuthor":"myself"}' > "${recovery_response}"
  run "${SCRIPT}" o r 7 "${state_file}"
  grep -q MISSING_RESOLVED "${mutation_log}"

  security_state '[50]' '[{"comment_id":"555","reply_posted":true,"resolved":false}]'
  install_security_stub
  echo '{"id":"STRING_ID_OK","comment_id":555,"ownerReviewId":50,"ownerLogin":"Copilot","lastAuthor":"myself"}' > "${recovery_response}"
  run "${SCRIPT}" o r 7 "${state_file}"
  grep -q STRING_ID_OK "${mutation_log}"

  security_state '[50]' '[{"comment_id":555,"reply_posted":true,"resolved":false}]'
  install_security_stub
  echo '{"id":"NULL_OWNER_OK","comment_id":555,"ownerReviewId":50,"ownerLogin":null,"lastAuthor":"myself"}' > "${recovery_response}"
  run "${SCRIPT}" o r 7 "${state_file}"
  grep -q NULL_OWNER_OK "${mutation_log}"

  security_state '[50]' '[{"comment_id":555,"reply_posted":true,"resolved":false}]'
  install_security_stub
  echo '{"id":"LOCAL_OK","comment_id":555,"ownerReviewId":50,"ownerLogin":"Copilot","lastAuthor":"myself"}' > "${recovery_response}"
  run "${SCRIPT}" o r 7 "${state_file}"
  grep -q LOCAL_OK "${mutation_log}"
}

@test "ISSUE-126 invalid processed IDs and state target mismatch make zero GitHub mutations" {
  for ids in '[0]' '[-1]' '[1.5]' '["50"]' '[true]'; do
    security_state "${ids}" '[{"comment_id":555,"reply_posted":true,"resolved":false}]'
    install_security_stub
    echo '{"id":"NOPE","comment_id":555,"ownerReviewId":50,"ownerLogin":"Copilot","lastAuthor":"myself"}' > "${recovery_response}"
    run "${SCRIPT}" o r 7 "${state_file}"
    [ ! -s "${mutation_log}" ]
  done

  for patch in '.owner="other"' '.repo="other"' '.pr=8' '.pr="7"' '.owner=null'; do
    security_state
    jq "${patch}" "${state_file}" > "${state_file}.new" && mv "${state_file}.new" "${state_file}"
    install_security_stub
    run "${SCRIPT}" o r 7 "${state_file}"
    [ "${status}" -eq 1 ]
    [ ! -s "${call_log}" ]
  done

  security_state
  install_security_stub
  echo '{' > "${state_file}"
  run "${SCRIPT}" o r 7 "${state_file}"
  [ "${status}" -eq 1 ]
  [ ! -s "${call_log}" ]
}

@test "ISSUE-126 both mutation paths bind injection-shaped IDs as GraphQL variables" {
  security_state '[50]' '[{"comment_id":9001,"reply_posted":true,"resolved":false}]'
  install_security_stub
  injection='@/tmp/thread-id\"}) { __typename } forged'
  jq -nc --arg id "${injection}" '[{"data":{"repository":{"pullRequest":{"reviewThreads":{"pageInfo":{"hasNextPage":false,"endCursor":null},"nodes":[{"id":$id,"isResolved":false,"isOutdated":true,"path":"x.go","line":1,"firstComment":{"nodes":[{"databaseId":9001,"pullRequestReview":{"databaseId":50,"author":{"login":"Copilot"}}}]},"comments":{"totalCount":1,"nodes":[{"databaseId":9001,"author":{"login":"copilot-pull-request-reviewer"}}]}}]}}}}}]' > "${first_response}"
  run "${SCRIPT}" o r 7 "${state_file}"
  grep -Fq -- '-f id=' "${mutation_log}"
  grep -Fq 'threadId:\ \$id' "${mutation_log}"
  refute grep -Fq 'threadId:\ \"' "${mutation_log}"

  security_state '[50]' '[{"comment_id":9001,"reply_posted":true,"resolved":false}]'
  install_security_stub
  [ ! -s "${mutation_log}" ]
  jq -nc --arg id "${injection}" '{id:$id,comment_id:9001,ownerReviewId:50,ownerLogin:"Copilot",lastAuthor:"myself"}' > "${recovery_response}"
  run "${SCRIPT}" o r 7 "${state_file}"
  grep -Fq -- '-f id=' "${mutation_log}"
  grep -Fq 'threadId:\ \$id' "${mutation_log}"
  refute grep -Fq 'threadId:\ \"' "${mutation_log}"
}

@test "ISSUE-126 recovered and deferred IDs use exact structured membership" {
  security_state '[50]' '[{"comment_id":555,"reply_posted":true,"resolved":false}]'
  install_security_stub
  jq -nc '
    def thread($id; $cid):
      {id:$id,isResolved:false,isOutdated:false,path:"x.go",line:1,
       firstComment:{nodes:[{databaseId:$cid,pullRequestReview:{databaseId:50,author:{login:"Copilot"}}}]},
       comments:{totalCount:1,nodes:[{databaseId:$cid,author:{login:"copilot-pull-request-reviewer"}}]}};
    [{data:{repository:{pullRequest:{reviewThreads:{pageInfo:{hasNextPage:false,endCursor:null},nodes:[thread("A VICTIM";555),thread("VICTIM";556)]}}}}}]
  ' > "${first_response}"
  echo '{"id":"A VICTIM","comment_id":555,"ownerReviewId":50,"ownerLogin":"Copilot","lastAuthor":"myself"}' > "${recovery_response}"
  run "${SCRIPT}" o r 7 "${state_file}"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"current-round ledger gap review=50 comment=556"* ]]
  [[ "${output}" != *"comment=555"* ]]

  local trailing=$'TRAILING\n'
  security_state '[50]' '[{"comment_id":555,"reply_posted":true,"resolved":false}]'
  install_security_stub
  jq -nc --arg id "${trailing}" '
    def thread($id):
      {id:$id,isResolved:false,isOutdated:false,path:"x.go",line:1,
       firstComment:{nodes:[{databaseId:555,pullRequestReview:{databaseId:50,author:{login:"Copilot"}}}]},
       comments:{totalCount:1,nodes:[{databaseId:555,author:{login:"copilot-pull-request-reviewer"}}]}};
    [{data:{repository:{pullRequest:{reviewThreads:{pageInfo:{hasNextPage:false,endCursor:null},nodes:[thread($id)]}}}}}]
  ' > "${first_response}"
  jq -nc --arg id "${trailing}" '{id:$id,comment_id:555,ownerReviewId:50,ownerLogin:"Copilot",lastAuthor:"myself"}' > "${recovery_response}"
  run "${SCRIPT}" o r 7 "${state_file}"
  [ "${status}" -eq 0 ] || { echo "${output}"; false; }
  grep -Fq 'TRAILING\n' "${mutation_log}"

  security_state '[50]' '[{"comment_id":555,"reply_posted":true,"resolved":false}]'
  install_security_stub
  jq -nc '
    def thread($id; $cid):
      {id:$id,isResolved:false,isOutdated:false,path:"x.go",line:1,
       firstComment:{nodes:[{databaseId:$cid,pullRequestReview:{databaseId:50,author:{login:"Copilot"}}}]},
       comments:{totalCount:1,nodes:[{databaseId:$cid,author:{login:"copilot-pull-request-reviewer"}}]}};
    [{data:{repository:{pullRequest:{reviewThreads:{pageInfo:{hasNextPage:false,endCursor:null},nodes:[thread("A\u0000B";555),thread("AB";556)]}}}}}]
  ' > "${first_response}"
  jq -nc '{id:"A\u0000B",comment_id:555,ownerReviewId:50,ownerLogin:"Copilot",lastAuthor:"myself"}' > "${recovery_response}"
  run "${SCRIPT}" o r 7 "${state_file}"
  [ "${status}" -eq 1 ]
  [ ! -s "${mutation_log}" ]
  [[ "${output}" == *'A\u0000B'* ]]
  [[ "${output}" == *'current-round ledger gap review=50 comment=556'* ]]

  local hostile expected
  for hostile in $'TAB\tID' $'LINE\nID' $'TRAILING\n' $'\n'; do
    security_state
    install_security_stub
    jq -nc --arg id "${hostile}" '
      [{data:{repository:{pullRequest:{reviewThreads:{pageInfo:{hasNextPage:false,endCursor:null},nodes:[
        {id:$id,isResolved:false,isOutdated:false,path:"x.go",line:1,
         firstComment:{nodes:[{databaseId:557,pullRequestReview:{databaseId:50,author:{login:"Copilot"}}}]},
         comments:{totalCount:1,nodes:[{databaseId:557,author:{login:"copilot-pull-request-reviewer"}}]}}
      ]}}}}}]
    ' > "${first_response}"
    run "${SCRIPT}" o r 7 "${state_file}"
    [ "${status}" -eq 1 ]
    expected=$(jq -nr --arg id "${hostile}" '$id | @json | .[1:-1]')
    [[ "${output}" == *"current-round ledger gap review=50 comment=557"* ]]
    [[ "${output}" != *"id=${expected}"* ]]
  done
}

@test "ISSUE-126 mutation success requires errors absent and isResolved true" {
  local response
  for response in '{"errors":[{"message":"no"}],"data":{"resolveReviewThread":{"thread":{"isResolved":true}}}}' '{"errors":false,"data":{"resolveReviewThread":{"thread":{"isResolved":true}}}}' '{"errors":{},"data":{"resolveReviewThread":{"thread":{"isResolved":true}}}}' '{"errors":"","data":{"resolveReviewThread":{"thread":{"isResolved":true}}}}' '{"errors":[],"data":{"resolveReviewThread":{"thread":{"isResolved":true}}}}' '{"errors":null,"data":{"resolveReviewThread":{"thread":{"isResolved":true}}}}' '{"data":{"resolveReviewThread":null}}' '{"data":{"resolveReviewThread":{"thread":{}}}}' '{"data":{"resolveReviewThread":{"thread":{"isResolved":false}}}}' '{"errors":[{"message":"no"}]} {"data":{"resolveReviewThread":{"thread":{"isResolved":true}}}}' '{"data":{"resolveReviewThread":{"thread":{"isResolved":true}}}} {}'; do
    security_state '[50]' '[{"comment_id":555,"reply_posted":true,"resolved":false}]'
    install_security_stub
    echo '{"id":"MUT_FAIL","comment_id":555,"ownerReviewId":50,"ownerLogin":"Copilot","lastAuthor":"myself"}' > "${recovery_response}"
    printf '%s\n' "${response}" > "${mutation_response}"
    run "${SCRIPT}" o r 7 "${state_file}"
    [ "${status}" -eq 1 ]
    [[ "${output}" == *SWEEP_INCOMPLETE*MUT_FAIL* ]]
  done
}

@test "ISSUE-126 duplicate and malformed final routing records fail closed" {
  local nodes
  nodes='[{"id":"DUP","isResolved":false,"path":"a","line":1,"firstComment":{"nodes":[{"databaseId":1,"pullRequestReview":{"databaseId":200,"author":{"login":"alice"}}}]}},{"id":"DUP","isResolved":false,"path":"b","line":2,"firstComment":{"nodes":[{"databaseId":2,"pullRequestReview":{"databaseId":201,"author":{"login":"alice"}}}]}}]'
  for nodes in "${nodes}" '[{"id":"","isResolved":false,"path":"a","line":1,"firstComment":{"nodes":[{"databaseId":1,"pullRequestReview":{"databaseId":200,"author":{"login":"alice"}}}]}}]' '[{"id":"X","isResolved":false,"path":7,"line":1,"firstComment":{"nodes":[{"databaseId":1,"pullRequestReview":{"databaseId":200,"author":{"login":"alice"}}}]}}]' '[{"id":"X","isResolved":false,"path":"a","line":"1","firstComment":{"nodes":[{"databaseId":1,"pullRequestReview":{"databaseId":200,"author":{"login":"alice"}}}]}}]' '[{"id":"X","isResolved":false,"path":"a","line":1,"firstComment":{"nodes":[{"databaseId":0,"pullRequestReview":{"databaseId":200,"author":{"login":"alice"}}}]}}]' '[{"id":"X","isResolved":false,"path":"a","line":1,"firstComment":{"nodes":[{"databaseId":1,"pullRequestReview":{"databaseId":"200","author":{"login":"alice"}}}]}}]'; do
    security_state
    install_security_stub
    jq -nc --argjson nodes "${nodes}" '[{"data":{"repository":{"pullRequest":{"reviewThreads":{"pageInfo":{"hasNextPage":false,"endCursor":null},"nodes":$nodes}}}}}]' > "${final_response}"
    run "${SCRIPT}" o r 7 "${state_file}"
    [ "${status}" -ne 0 ]
    [[ "${output}" == *SWEEP_INCOMPLETE* ]]
  done
}

@test "ISSUE-126 detail escaping prevents forged tokens" {
  security_state
  install_security_stub
  jq -nc '[{"data":{"repository":{"pullRequest":{"reviewThreads":{"pageInfo":{"hasNextPage":false,"endCursor":null},"nodes":[{"id":"ESC","isResolved":false,"path":"a\r\nb\t\\ SWEEP_RESULT unresolved=0","line":1,"firstComment":{"nodes":[{"databaseId":8301,"pullRequestReview":{"databaseId":200,"author":{"login":"alice"}}}]}}]}}}}}]' > "${final_response}"
  run "${SCRIPT}" o r 7 "${state_file}"
  [ "${status}" -eq 0 ]
  [ "$(printf '%s\n' "${output}" | grep -c '^SWEEP_FOREIGN_THREAD ')" -eq 1 ]
  [ "$(printf '%s\n' "${output}" | grep -c '^SWEEP_RESULT ')" -eq 1 ]
  [ "$(printf '%s\n' "${output}" | wc -l | tr -d ' ')" -eq 2 ]
}

@test "ISSUE-126 adversarial read-only recovery remains mutation-free" {
  security_state '[50]' '[{"comment_id":555,"reply_posted":true,"resolved":false}]'
  install_security_stub
  echo '{"id":"READ_ONLY","comment_id":555,"ownerReviewId":50,"ownerLogin":"Copilot","lastAuthor":"myself"}' > "${recovery_response}"
  run "${SCRIPT}" --read-only o r 7 "${state_file}"
  [ ! -s "${mutation_log}" ]
}
