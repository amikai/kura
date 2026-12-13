# Writing style for loop-composed text

Every text the review loop composes uses ASD-STE100 Simplified Technical English. This covers each
writer's prose fields:

| Writer | Fields |
|---|---|
| `review-analyst` | `reply_draft`, `issue_draft`, `rationale`, `evidence`, `fix_hint`, `external_action` |
| `review-challenger` | `failure_scenario`, `notes` |
| `loop-summarizer` | the end-of-loop report |
| orchestrator | `update-reply-draft.sh` rewrites, a defer `reply_draft`, `user_decision`, `external_ref` |
| orchestrator | a drop-the-fix `reply_draft` |
| orchestrator | commit subjects and bodies, `record-extra-commit.sh` reasons |

## Rules

- Write in English.
- Put one fact in each sentence. Keep a sentence to 20 words for an instruction and 25 words for a
  description.
- Use the active voice. Name the actor: "seed-round.sh refuses the packet", not "the packet is
  refused".
- Use only ASD-STE100 dictionary words, with their approved meaning and part of speech. If no
  approved word fits, use a technical noun or a technical verb, for example `rebase`.
- Do not use idioms, slang or figures of speech.
- Use the present tense for facts and the imperative for instructions.
- Write a list for a sequence of steps or a set of items, not a long sentence.

## What stays as it is

Code identifiers, file paths, shas, URLs, issue and comment numbers, script tokens and quoted tool
output stay exactly as they are. Do not quote non-English text, for example a reviewer's words. Link
to the comment, or give its meaning in English.

## Check

`seed-round.sh` refuses a `reply_draft` or `issue_draft` that has a CJK character anywhere, code
spans included, when it writes the draft. `update-reply-draft.sh` applies the same check to the
`reply_draft` that it writes. Before a post, `reply-resolve.sh` refuses a reply body with a CJK
character, whatever field it came from, and `ensure-followup-issue.sh` refuses a CJK `issue_draft`.
No script checks the other fields or the sentence rules.
