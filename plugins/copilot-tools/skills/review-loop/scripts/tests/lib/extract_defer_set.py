#!/usr/bin/env python3
"""Check SKILL.md's statements of the `defer` conversion target set, for the contract test.

Usage: extract_defer_set.py <SKILL.md>

Prints one line per statement found:

    OK <tail>                       the statement names exactly accept, refine and push-back
    EXTRA:<token> <tail>            it also names a verdict outside that set
    MISSING:<token> <tail>          it fails to name one of them

Exit 0 always. No statements found prints nothing, which the caller treats as a failure — this
script's job is to report what is there, not to judge how many there should be.

**Why this asserts absence rather than an exact string, which is the whole point.** A literal
comparison passes widened rules, measured:

  * `grep -oE 'accept/refine/push-back'` is a plain substring match, so
    `accept/refine/push-back/followup` extracts as the same value.
  * Capturing the whole slash-run with `accept(?:/[a-z-]+)+` catches only that shape. It passes
    `push-back or followup` (different separator), `push-back/`followup`` (a backticked value — and
    SKILL.md writes this very set as `` `accept`/`refine` `` elsewhere, so that edit is realistic
    rather than contrived), and `push-back/2nd-pass` (a value whose first character is outside the
    class).

Chasing separators and spellings with a bigger pattern is the unenforceable direction. What the pin
actually needs to know is not how the set is punctuated but **whether the sentence names a verdict it
should not**, so that is what this checks: the tail of each conversion statement must mention every
REQUIRED verdict and none of the FORBIDDEN ones, however they are written.

The tail is the text from the conversion verb's `to`/`into` up to the first sentence-ending period, or
200 characters, whichever comes first. No real conversion statement in SKILL.md contains an
abbreviation, so a plain period is a safe terminator here; the 200-char cap keeps a missing period
from swallowing the rest of the file and reporting a false EXTRA from unrelated prose.

Whitespace is collapsed before matching because a real conversion statement wraps between the verb
and the set ("...has already been converted to\\n   accept/refine/push-back."). A line-oriented match
misses a wrapped statement — measured, and the reason this is a helper rather than a grep.

**The bound, stated rather than closed.** Forbidden verdicts are checked BY NAME. Measured caught:
`/followup`, ` or followup`, ``/`followup` ``, `/external-fix`, `/defer` (the rule declining to convert
at all), and the case variants `Followup` and `CI-FIX`. Measured NOT caught:

  * a non-verdict token — `.../2nd-pass` reads OK, because the check cannot know a non-verdict was meant
    as one;
  * a real verdict spelled so the token match misses it — `external fix`, `ci fix`, `ci_fix`,
    `` `ci`-`fix` ``, `follow-up`;
  * a verdict outside the tail window — past the 200-char cap, or after an abbreviation's `. ` that ends
    the tail early (`..., i.e. followup is also legal`).

Only a non-verdict token has a downstream refusal: a ledger row carrying an unknown verdict is
rejected by `validate-state.sh`'s `VERDICTS` enum (measured:
`STATE_INVALID detail=ledger[0].verdict must be one of … got: 2nd-pass`). **Not** by
`seed-round.sh`'s Validation 1 — that switch reads the analyst's verdicts file at Step 2,
upstream of a pause-point-1 conversion the row never re-enters. A mis-spelled verdict or one
outside the tail window has no backstop at all when the smuggled verdict is `ci-fix`, since a
converted `ci-fix` row validates clean.

The pattern accepts only the spellings it lists; the cases above are its stated bound.
"""
import re
import sys

REQUIRED = ("accept", "refine", "push-back")
# Every other verdict the ledger can hold, `defer` included. Including it is free: STATEMENT
# consumes the statement's own subject ("convert each defer into"), so the tail begins after `to` and
# never contains that `defer`. Measured both ways: with `defer` in the set every real conversion
# statement in SKILL.md still reports OK, and a rule widened to `accept/refine/push-back/defer`
# reports EXTRA:defer instead of passing.
FORBIDDEN = ("followup", "external-fix", "ci-fix", "defer")

STATEMENT = re.compile(r"convert(?:ed)?\s+(?:each\s+defer\s+)?(?:in)?to\s+", re.IGNORECASE)
# A verdict token, however punctuated: optional backticks, and not part of a longer word.
def names(tail, token):
    return re.search(r"(?<![A-Za-z-])`?" + re.escape(token) + r"`?(?![A-Za-z-])", tail, re.IGNORECASE)


def main(argv):
    if len(argv) != 2:
        print("usage: extract_defer_set.py <SKILL.md>", file=sys.stderr)
        return 2
    with open(argv[1], encoding="utf-8") as f:
        joined = re.sub(r"\s+", " ", f.read())

    for m in STATEMENT.finditer(joined):
        rest = joined[m.end():m.end() + 200]
        stop = rest.find(". ")
        tail = rest if stop == -1 else rest[:stop]
        problems = [f"MISSING:{t}" for t in REQUIRED if not names(tail, t)]
        problems += [f"EXTRA:{t}" for t in FORBIDDEN if names(tail, t)]
        print(f"{problems[0] if problems else 'OK'} {tail.strip()}")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
