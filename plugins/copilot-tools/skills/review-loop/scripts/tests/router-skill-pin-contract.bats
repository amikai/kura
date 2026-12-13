#!/usr/bin/env bats
# Pins replay/router.py's routing rules to the exact SKILL.md text they were read off, the same
# way line-xref-contract.bats and role-boundary-contract.bats pin other prose shapes. This is
# the defect class: "nothing pins SKILL.md's description of
# record-challenger.sh to the script, and it has gone stale twice." router.py is exactly as
# exposed -- every function in it is a hand reimplementation of a SKILL.md rule, and nothing
# detected the two drifting apart once SKILL.md's own wording changed.
#
# This is a REAL gate, not advisory: a mismatch or an unresolvable anchor fails this test, and the
# failure message (see skill_pin_check.py) says which region moved and which router rule to
# re-check -- re-recording the digest without re-reading the rule is the wrong fix, and the message
# says so explicitly rather than leaving that to be inferred.

DETECT="${BATS_TEST_DIRNAME}/lib/skill_pin_check.py"
SKILL="${BATS_TEST_DIRNAME}/../../SKILL.md"

@test "every replay/router.py routing rule's pinned SKILL.md region still matches its recorded digest" {
  run python3 "${DETECT}" "${SKILL}"
  [ "${status}" -eq 0 ]
  [ -z "${output}" ]
}

@test "initial path resolution failures return SKILL_PIN_ERROR without a traceback" {
  run env TESTDIR="${BATS_TEST_DIRNAME}" python3 - <<'PY'
import contextlib, io, os, pathlib, sys
sys.path.insert(0, os.path.join(os.environ["TESTDIR"], "lib"))
import skill_pin_check as spc

original = pathlib.Path.resolve
for error in (OSError("resolve failed"), RuntimeError("symlink loop")):
    pathlib.Path.resolve = lambda self, strict=False, error=error: (_ for _ in ()).throw(error)
    sys.argv = ["skill_pin_check.py", "SKILL.md"]
    output = io.StringIO()
    with contextlib.redirect_stdout(output):
        rc = spc.main()
    assert rc == 2, (error, rc, output.getvalue())
    assert "SKILL_PIN_ERROR=could not read" in output.getvalue(), output.getvalue()
    assert "Traceback" not in output.getvalue(), output.getvalue()
pathlib.Path.resolve = original
print("initial resolve errors handled")
PY
  [ "${status}" -eq 0 ] || { echo "${output}"; false; }
}

@test "source path resolution failures are named source problems without a traceback" {
  run env TESTDIR="${BATS_TEST_DIRNAME}" ROOT="${BATS_TEST_TMPDIR}/review-loop" python3 - <<'PY'
import contextlib, hashlib, io, os, pathlib, sys
sys.path.insert(0, os.path.join(os.environ["TESTDIR"], "lib"))
sys.path.insert(0, os.path.join(os.environ["TESTDIR"], "replay"))
import skill_pin_check as spc, router

root = pathlib.Path(os.environ["ROOT"])
root.mkdir(); skill = root / "SKILL.md"; skill.write_text("placeholder\n")
original_resolve = pathlib.Path.resolve
original_decisions = router.DECISIONS
original_pins = router.ROUTER_PINS
router.DECISIONS = {"synthetic": lambda inp: inp}
router.ROUTER_PINS = {"synthetic": [{
    "source": "boom.md", "start": "start", "end": "end",
    "sha256": hashlib.sha256(b"").hexdigest(),
}]}
try:
    for error in (OSError("resolve failed"), RuntimeError("symlink loop"), ValueError("bad path")):
        def resolve(path, strict=False, error=error):
            if path.name == "boom.md":
                raise error
            return original_resolve(path, strict=strict)
        pathlib.Path.resolve = resolve
        sys.argv = ["skill_pin_check.py", str(skill)]
        output = io.StringIO()
        with contextlib.redirect_stdout(output):
            rc = spc.main()
        message = output.getvalue()
        assert rc == 1, (error, rc, message)
        assert "synthetic" in message and "boom.md" in message, message
        assert "cannot be resolved" in message, message
        assert "Traceback" not in message, message
finally:
    pathlib.Path.resolve = original_resolve
    router.DECISIONS = original_decisions
    router.ROUTER_PINS = original_pins
print("source resolve errors handled")
PY
  [ "${status}" -eq 0 ] || { echo "${output}"; false; }
}

@test "alternate-named candidates supply prose pins while sibling sources stay relative" {
  root="${BATS_TEST_TMPDIR}/review-loop"
  mkdir -p "${root}/scripts"
  cp "${SKILL}" "${root}/SKILL.md"
  cp "${SKILL}" "${root}/candidate.md"
  cp "${BATS_TEST_DIRNAME}/../terminate-gate.sh" "${root}/scripts/terminate-gate.sh"

  sed 's/^## Step 3 — Route verdicts$/## MUTATED CANDIDATE/' \
    "${root}/candidate.md" > "${root}/candidate.new"
  mv "${root}/candidate.new" "${root}/candidate.md"
  run python3 "${DETECT}" "${root}/candidate.md"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"step3_route_verdicts"* ]]

  cp "${SKILL}" "${root}/candidate.md"
  sed -i.bak '/REPLAY_ROUTER_PIN_START step6_termination_gate/a\
# MUTATED SIBLING SOURCE' "${root}/scripts/terminate-gate.sh"
  rm -f "${root}/scripts/terminate-gate.sh.bak"
  run python3 "${DETECT}" "${root}/candidate.md"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"step6_termination_gate"* ]]
  [[ "${output}" == *"scripts/terminate-gate.sh"* ]]
}

@test "the pin check fails, loudly and by name, when a pinned region's text changes" {
  # Verified by mutation, the same way this suite's other prose-pinning contracts prove they bite:
  # copy SKILL.md, corrupt one line inside a pinned region (Step 6's termination gate), and confirm
  # the checker goes red and names the right rule -- never silently pass a moved region.
  scratch="${BATS_TEST_TMPDIR}/SKILL.md"
  cp "${SKILL}" "${scratch}"
  awk '
    /^## Step 6 — Next round, or terminate$/ { print; getline; print "MUTATED FOR TEST"; next }
    { print }
  ' "${SKILL}" > "${scratch}.new" && mv "${scratch}.new" "${scratch}"

  run python3 "${DETECT}" "${scratch}"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"step6_termination_gate"* ]]
  [[ "${output}" == *"has changed since this rule was last verified"* ]]
  [[ "${output}" == *"re-read"* || "${output}" == *"Re-read"* ]]
}

@test "the pin check fails, loudly, when a pinned heading anchor disappears" {
  scratch="${BATS_TEST_TMPDIR}/SKILL.md"
  sed 's/^## Step 3 — Route verdicts$/## Step 3 — Renamed for test/' "${SKILL}" > "${scratch}"

  run python3 "${DETECT}" "${scratch}"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"step3_route_verdicts"* ]]
  [[ "${output}" == *"start anchor not found"* ]]
}

@test "a pinned anchor matching more than one line is named, with every occurrence" {
  # find_line must not return the FIRST hit without checking for a second, or a
  # duplicated heading resolves the region to whichever copy came first.
  scratch="${BATS_TEST_TMPDIR}/SKILL.md"
  { cat "${SKILL}"; echo '## Step 3 — Route verdicts'; } > "${scratch}"

  run python3 "${DETECT}" "${scratch}"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"step3_route_verdicts"* ]]
  [[ "${output}" == *"start anchor is ambiguous"* ]]
  [[ "${output}" == *"occurs 2 times (lines "* ]]
}

@test "ambiguity is what stops a pristine stale copy certifying a drifted live section" {
  # The shape that first-match resolution reports GREEN for:
  # an old byte-identical copy of a rule block left above the live one, which has since drifted.
  # The digest keeps matching the stale copy, so the pin certifies text no rule was read off.
  #
  # The fixture proves its own non-vacuity: it asserts first-match extraction still hashes to the
  # RECORDED digest before running the checker. Without that assertion this test would pass for
  # the wrong reason if the copy were not pristine.
  run env TESTDIR="${BATS_TEST_DIRNAME}" SCRATCH="${BATS_TEST_TMPDIR}/SKILL.md" \
    python3 - "${SKILL}" <<'PY'
import hashlib, os, pathlib, sys

sys.path.insert(0, os.path.join(os.environ["TESTDIR"], "replay"))
import router

lines = pathlib.Path(sys.argv[1]).read_text().split("\n")
pin = router.ROUTER_PINS["step3_route_verdicts"][0]
start = lines.index(pin["start"])
end = lines.index(pin["end"])
region = lines[start:end]

live = list(region)
live[1] = "DRIFTED SINCE THE PIN WAS RECORDED"
assert live != region, "the mutation did not change the live copy"

# The pasted block carries its own trailing heading, as a copied-and-not-deleted section does.
# Without it the stale copy has no terminator of its own and first-match spans both copies,
# which changes the digest and would go red for an unrelated reason.
out = lines[:start] + region + [pin["end"]] + live + lines[end:]
pathlib.Path(os.environ["SCRATCH"]).write_text("\n".join(out))

first = out.index(pin["start"])
stale = "\n".join(out[first:out.index(pin["end"])])
digest = hashlib.sha256(stale.encode()).hexdigest()
assert digest == pin["sha256"], (
    f"fixture is vacuous: first-match extraction gives {digest}, not the recorded "
    f"{pin['sha256']}, so this would have gone red under first-match too"
)
print("first-match would have hashed the pristine copy")
PY
  [ "${status}" -eq 0 ] || { echo "${output}"; false; }
  [[ "${output}" == *"first-match would have hashed the pristine copy"* ]]

  run python3 "${DETECT}" "${BATS_TEST_TMPDIR}/SKILL.md"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"step3_route_verdicts"* ]]
  [[ "${output}" == *"ambiguous"* ]]
}

@test "every ROUTER_PINS anchor is exact heading/line TEXT, never a line number" {
  # This guard would itself violate the no-positional-line-refs rule if its own anchors named a
  # line number instead of text -- assert every start/end value is a real, non-numeric line of
  # prose, not something that could be confused with a line reference.
  run python3 -c "
import sys
sys.path.insert(0, '${BATS_TEST_DIRNAME}/replay')
import router
for name, pins in router.ROUTER_PINS.items():
    for index, pin in enumerate(pins):
        for key in ('start', 'end'):
            value = pin[key]
            if not isinstance(value, str) or not value.strip():
                print(f'{name}[{index}].{key} is not a non-empty string')
                sys.exit(1)
            if value.strip().isdigit():
                print(f'{name}[{index}].{key} looks like a bare line number: {value!r}')
                sys.exit(1)
"
  [ "${status}" -eq 0 ]
  [ -z "${output}" ]
}

@test "Step 6 source pins distinguish deep, plain, shared, and outside-region shell mutations" {
  root="${BATS_TEST_TMPDIR}/review-loop"
  mkdir -p "${root}/scripts"
  cp "${SKILL}" "${root}/SKILL.md"
  cp "${BATS_TEST_DIRNAME}/../terminate-gate.sh" "${root}/scripts/terminate-gate.sh"

  mutate_and_check() { # marker, expected names, rejected name
    local marker="$1" expected="$2" rejected="$3"
    cp "${BATS_TEST_DIRNAME}/../terminate-gate.sh" "${root}/scripts/terminate-gate.sh"
    sed -i.bak "/${marker}/a\\
# MUTATED FOR PIN TEST" "${root}/scripts/terminate-gate.sh"
    rm -f "${root}/scripts/terminate-gate.sh.bak"
    run python3 "${DETECT}" "${root}/SKILL.md"
    [ "${status}" -eq 1 ]
    for name in ${expected}; do [[ "${output}" == *"${name}"* ]]; done
    [ -z "${rejected}" ] || [[ "${output}" != *"${rejected}"* ]]
  }

  mutate_and_check 'REPLAY_ROUTER_PIN_START step6_termination_gate' 'step6_termination_gate' 'step6_plain_mode_stop_rules'
  mutate_and_check 'REPLAY_ROUTER_PIN_START step6_plain_mode_stop_rules' 'step6_plain_mode_stop_rules' 'step6_termination_gate'
  mutate_and_check 'REPLAY_ROUTER_PIN_START step6_shared_state_and_policy' 'step6_termination_gate step6_plain_mode_stop_rules' ''

  cp "${BATS_TEST_DIRNAME}/../terminate-gate.sh" "${root}/scripts/terminate-gate.sh"
  sed -i.bak 's/GATE_ERROR source=\$1 detail=/BROKEN_GATE_ERROR origin=\$1 message=/' \
    "${root}/scripts/terminate-gate.sh"
  rm -f "${root}/scripts/terminate-gate.sh.bak"
  run python3 "${DETECT}" "${root}/SKILL.md"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"step6_termination_gate"* ]]
  [[ "${output}" == *"step6_plain_mode_stop_rules"* ]]

  cp "${BATS_TEST_DIRNAME}/../terminate-gate.sh" "${root}/scripts/terminate-gate.sh"
  sed -i.bak '2a\
# OUTSIDE MUTATION
' "${root}/scripts/terminate-gate.sh" && rm -f "${root}/scripts/terminate-gate.sh.bak"
  run python3 "${DETECT}" "${root}/SKILL.md"
  [ "${status}" -eq 0 ]
}

@test "missing and duplicate shell markers fail with the rule, source, and anchor named" {
  root="${BATS_TEST_TMPDIR}/review-loop"
  mkdir -p "${root}/scripts"
  cp "${SKILL}" "${root}/SKILL.md"
  shell="${BATS_TEST_DIRNAME}/../terminate-gate.sh"

  sed '/^# REPLAY_ROUTER_PIN_END step6_termination_gate$/d' "${shell}" > "${root}/scripts/terminate-gate.sh"
  run python3 "${DETECT}" "${root}/SKILL.md"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"step6_termination_gate"* ]]
  [[ "${output}" == *"scripts/terminate-gate.sh"* ]]
  [[ "${output}" == *"end anchor not found"* ]]

  cp "${shell}" "${root}/scripts/terminate-gate.sh"
  printf '%s\n' '# REPLAY_ROUTER_PIN_START step6_plain_mode_stop_rules' >> "${root}/scripts/terminate-gate.sh"
  run python3 "${DETECT}" "${root}/SKILL.md"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"step6_plain_mode_stop_rules"* ]]
  [[ "${output}" == *"scripts/terminate-gate.sh"* ]]
  [[ "${output}" == *"start anchor is ambiguous"* ]]
}

@test "shell pin markers are exact, unique, comment-only pairs" {
  shell="${BATS_TEST_DIRNAME}/../terminate-gate.sh"
  for region in step6_shared_state_and_policy step6_plain_mode_stop_rules step6_termination_gate; do
    [ "$(grep -c "^# REPLAY_ROUTER_PIN_START ${region}$" "${shell}")" -eq 1 ]
    [ "$(grep -c "^# REPLAY_ROUTER_PIN_END ${region}$" "${shell}")" -eq 1 ]
  done
}

@test "ROUTER_PINS schema rejects empty lists, malformed fields, duplicate tuples, and unsafe sources" {
  run env TESTDIR="${BATS_TEST_DIRNAME}" python3 - <<'PY'
import copy, os, sys
sys.path.insert(0, os.path.join(os.environ["TESTDIR"], "lib"))
sys.path.insert(0, os.path.join(os.environ["TESTDIR"], "replay"))
import skill_pin_check as spc, router

original = copy.deepcopy(router.ROUTER_PINS)
name = sorted(original)[0]
cases = [
    [],
    [{"source": "SKILL.md", "start": "x", "end": "y"}],
    [dict(original[name][0]), dict(original[name][0])],
    [dict(original[name][0], source="/tmp/evil")],
    [dict(original[name][0], source="../evil")],
]
for value in cases:
    router.ROUTER_PINS[name] = value
    problems = spc.pin_schema_problems()
    assert problems and name in "\n".join(problems), (value, problems)
router.ROUTER_PINS.clear(); router.ROUTER_PINS.update(original)
print("schema controls verified")
PY
  [ "${status}" -eq 0 ] || { echo "${output}"; false; }
}

@test "a routing rule with no pin, or a pin with no rule, is reported by name" {
  # An iteration over ROUTER_PINS alone never checks a DECISIONS entry added without a pin --
  # silently, while this file's first @test claims to cover "every routing rule". While both key
  # sets agree, nothing is red; that is the shape of the gap, not evidence against it.
  run env TESTDIR="${BATS_TEST_DIRNAME}" python3 - "${SKILL}" <<'PY'
import os, sys
testdir = os.environ["TESTDIR"]
sys.path.insert(0, os.path.join(testdir, "lib"))
sys.path.insert(0, os.path.join(testdir, "replay"))
import skill_pin_check as spc, router

router.DECISIONS["fabricated_rule"] = lambda inp: inp
missing = spc.key_set_problems()
del router.DECISIONS["fabricated_rule"]

orphan_key = sorted(router.ROUTER_PINS)[0]
router.ROUTER_PINS[orphan_key + "_orphan"] = router.ROUTER_PINS[orphan_key]
orphan = spc.key_set_problems()

assert len(missing) == 1 and "fabricated_rule" in missing[0], missing
assert "no ROUTER_PINS entry" in missing[0], missing
assert any("outlived the routing rule" in p and orphan_key + "_orphan" in p for p in orphan), orphan
del router.ROUTER_PINS[orphan_key + "_orphan"]

# And that the check is actually WIRED INTO the gate, not merely importable. Asserting only on
# key_set_problems() leaves the call site untested: removing it from main() keeps such a test
# green, measured -- which is the same shape as the gap being closed here.
import io, contextlib
router.DECISIONS["fabricated_rule"] = lambda inp: inp
buf = io.StringIO()
with contextlib.redirect_stdout(buf):
    rc = spc.main.__wrapped__() if hasattr(spc.main, "__wrapped__") else spc.main()
del router.DECISIONS["fabricated_rule"]
assert rc == 1, f"main() returned {rc}, so the key-set check is not wired into the gate"
assert "fabricated_rule" in buf.getvalue(), buf.getvalue()
print("both directions reported")
PY
  [ "${status}" -eq 0 ] || { echo "${output}"; false; }
  [[ "${output}" == *"both directions reported"* ]]
}
