#!/usr/bin/env python3
"""run_trace.py <trace.json> -- replay one recorded trace through router.py and report the result.

A trace file is a JSON object:

  {
    "id": "<short unique name, matches the filename>",
    "source": "<where in the repo this trace was reconstructed from -- a SKILL.md section, an
                incidents.md rule, a PR/round number, or a scripts/tests/fixtures file>",
    "decision": "<name of a router.DECISIONS entry>",
    "input": { ... },     # passed straight to that function
    "expected": { ... }   # compared key-for-key against the function's return value
  }

Recording a new trace, in this order, and the order is the point: pick the `decision` this trace
exercises (or add one to router.py first, alongside a header comment naming the SKILL.md rule it
encodes); write `input` in that function's own shape; then write `expected` BY HAND, derived from
the rule or incident the trace's own `source` field cites -- before running anything. Only then run
this script. On disagreement it prints both sides, and the disagreement is a question to answer:
either the router is wrong or your reading of the rule is, and you decide which. It is never an
instruction to paste `actual` over `expected`.

Pasting back what the router returned makes the code under test its own oracle: a wrong router
function is transcribed into `expected` and goes green immediately, and the trace then certifies
the bug. The file should read as "here is the situation, and here is the routing decision the
documented rules produce for it," not as trial and error.

Step 6 read failures are decision-specific staged inputs. Use a bare source only for its compatible
earliest stage, or `{\"stage\": \"state@processed-reviews\"}` / another canonical stage when the
failure must occur after an earlier decision. The router validates that schema; malformed staged
input is reported below as TRACE_ERROR, never as a mismatch or traceback.

Usage: run_trace.py <path-to-trace.json>
Exit 0 and prints "TRACE_OK id=<id>" when the router's output matches `expected` exactly.
Exit 1 and prints a diff-shaped message otherwise. Exit 2 on a malformed trace file or an unknown
`decision` name.
"""

import json
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import router  # noqa: E402


def main():
    if len(sys.argv) != 2:
        print(__doc__.strip())
        return 2

    trace_path = Path(sys.argv[1])
    try:
        trace = json.loads(trace_path.read_text())
    except (OSError, UnicodeError, json.JSONDecodeError) as exc:
        print(f"TRACE_ERROR=could not read/parse {trace_path}: {exc}")
        return 2

    # A non-object root is a malformed trace and has to be rejected HERE, not left to the field
    # loop below: `"id" not in None` raises TypeError, so without it a trace file holding `null`,
    # `1` or `true` prints a traceback and exits 1 -- the code this contract reserves for
    # TRACE_MISMATCH -- instead of the documented exit 2. And a list whose elements happen to be
    # the required field names passes the membership loop and then crashes on
    # `trace["decision"]`, which is why this is a positive isinstance check rather than an
    # exclusion of the types someone thought of: the same rule `lib.sh`'s `state_shape_ok` applies
    # on the bash side, refusing anything that is not a single JSON object outright.
    if not isinstance(trace, dict):
        print(
            f"TRACE_ERROR=trace {trace_path} is not a JSON object "
            f"(root is {type(trace).__name__})"
        )
        return 2

    for field in ("id", "source", "decision", "input", "expected"):
        if field not in trace:
            print(f"TRACE_ERROR=trace {trace_path} is missing required field '{field}'")
            return 2

    # `UnicodeError` is in that except for the same contract, one guard earlier: a trace file that
    # is not valid UTF-8 raises `UnicodeDecodeError` out of `read_text()` -- a subclass of neither
    # `OSError` nor `json.JSONDecodeError` -- which would otherwise print a traceback and exit 1,
    # the code this contract reserves for TRACE_MISMATCH. `UnicodeError` rather than
    # `ValueError`, which would also swallow unrelated value errors from the JSON layer, and rather
    # than `UnicodeDecodeError` alone, since the broader class costs nothing.
    #
    # Same argument as the root guard above, one level in. That guard stops `null`/`1`/`true` at
    # the root, but without these checks a well-shaped object with a list in `decision` reaches
    # `DECISIONS.get()` and tracebacks out at exit 1 -- the code this contract reserves for
    # TRACE_MISMATCH -- and a non-object `expected` reads as a value disagreement rather than a
    # malformed trace. A non-object `input` would still exit 2 without its check, because the
    # router's exception is caught by the try around the call; `input` is checked here only to say
    # which field is wrong instead of naming an exception.
    for field in ("id", "source", "decision"):
        if not isinstance(trace[field], str):
            print(
                f"TRACE_ERROR=trace {trace_path} field '{field}' is "
                f"{type(trace[field]).__name__}, not a string"
            )
            return 2
    for field in ("input", "expected"):
        if not isinstance(trace[field], dict):
            print(
                f"TRACE_ERROR=trace {trace_path} field '{field}' is "
                f"{type(trace[field]).__name__}, not a JSON object"
            )
            return 2

    decision_name = trace["decision"]
    fn = router.DECISIONS.get(decision_name)
    if fn is None:
        print(
            f"TRACE_ERROR=trace {trace_path} names unknown decision '{decision_name}' -- "
            f"known decisions: {sorted(router.DECISIONS)}"
        )
        return 2

    try:
        actual = fn(trace["input"])
    except Exception as exc:  # the router itself raising is a trace/router mismatch, not a pass
        print(f"TRACE_ERROR=router raised evaluating trace {trace['id']}: {exc!r}")
        return 2

    expected = trace["expected"]
    if actual == expected:
        print(f"TRACE_OK id={trace['id']}")
        return 0

    print(f"TRACE_MISMATCH id={trace['id']}")
    print(f"  expected: {json.dumps(expected, sort_keys=True)}")
    print(f"  actual:   {json.dumps(actual, sort_keys=True)}")
    return 1


if __name__ == "__main__":
    sys.exit(main())
