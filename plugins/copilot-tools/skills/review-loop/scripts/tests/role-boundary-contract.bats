#!/usr/bin/env bats
# Static contract checks on SKILL.md, the agent files and the scripts. The first group pins the
# defences that catch a role acting outside its role: the SUBAGENT-STOP guard in SKILL.md, the agent
# files' ban on invoking a skill, the agents' tool allowlists, and operating rule 5's removal
# prohibition. Further static checks follow it.
#
# Why static rather than behavioural: these role-boundary failures have no runtime surface to test.
# A monitor can load SKILL.md and execute it as the orchestrator, dispatching roles beneath itself;
# a clerk can call none of the bundled scripts and report successes that are materially false.
# Neither is reachable from a script's stdin -- the only artefact such a failure touches is the
# prose the harness hands the role. So the contract is on the prose, the same way
# line-xref-contract.bats pins the doc set's cross-reference shape.
#
# Load-bearing vs non-regression, stated per test below: a test that stays green whether or not the
# guarded text is present proves nothing about that text, and saying which is which keeps a reader
# from citing one as evidence for the other.

SKILL="${BATS_TEST_DIRNAME}/../../SKILL.md"
AGENTS_DIR="${BATS_TEST_DIRNAME}/../../../../agents"

# Operating rule 5's removal prohibition, pinned verbatim.
#
# Verbatim, and not by pattern, because a pattern accepts rewrites that keep every token it looks
# for: `unless another covers it` inverts the polarity into a licence to remove, `the last of the
# allowlist, ...` licenses removing two of the three, a parenthetical carve-out rides along inside
# the object list, and a decoy sentence supplies the names for a gutted real one. A pattern loose
# enough to survive an innocent rewording is loose enough to accept one of those; the only shape
# of this check that cannot be worded around is one that admits exactly one wording. Rewriting the
# sentence stays allowed -- update this fixture in the same commit, which is the deliberate step a
# pattern lets a maintainer skip.
#
# A fixture pins wording; the search space is what decides whether the pin means anything, and
# the search space lives in lib/rule5_prose.py, whose header carries that half of the reasoning --
# including what it still cannot see.
PROHIBITION='Never remove the allowlist, the `<SUBAGENT-STOP>` block or the per-agent prohibition on the grounds that another covers it.'
rule5_paragraphs() {
  python3 "${BATS_TEST_DIRNAME}/lib/rule5_prose.py" "$1"
}

# Agent entrypoint files live directly under AGENTS_DIR as <name>.md. A sibling <name>.CLAUDE.md
# is auxiliary context for that agent, not a separate agent, so both tests below that walk every
# agent file must exclude it: adding a legitimate agents/review-clerk.CLAUDE.md reproduces both
# tests going red without this exclusion.
# Collecting by frontmatter `name:` instead would silently drop
# an agent from the count whose frontmatter is broken, rather than failing the Skill-tool /
# prohibition checks on it -- exactly the failure these tests exist to catch. `while read` rather
# than `mapfile` keeps this working under bash 3.2. Populates the caller's `files` array.
collect_agent_files() {
  files=()
  local f
  while IFS= read -r f; do
    case "$f" in
      *.CLAUDE.md) continue ;;
    esac
    files+=("$f")
  done < <(find "${AGENTS_DIR}" -maxdepth 1 -name '*.md' | sort)
}

# ---------------------------------------------------------------------------
# A leaf that loads SKILL.md must stop instead of executing it
# ---------------------------------------------------------------------------

@test "SKILL.md carries a SUBAGENT-STOP guard ahead of every orchestrator instruction" {
  # Load-bearing: fails when SKILL.md lacks the guard.
  [ "$(grep -c '^<SUBAGENT-STOP>$' "${SKILL}")" -eq 1 ]
  [ "$(grep -c '^</SUBAGENT-STOP>$' "${SKILL}")" -eq 1 ]

  open=$(grep -n '^<SUBAGENT-STOP>$' "${SKILL}" | cut -d: -f1)
  close=$(grep -n '^</SUBAGENT-STOP>$' "${SKILL}" | cut -d: -f1)
  title=$(grep -n '^# ' "${SKILL}" | head -n1 | cut -d: -f1)
  [ -n "${title}" ]
  [ "${open}" -lt "${close}" ]
  # A guard placed after any instruction is a guard the leaf reads too late.
  [ "${close}" -lt "${title}" ]

  # A bare substring grep for 'ignore this skill' also passes on a guard that reads "do not
  # ignore this skill", so it alone proves nothing about direction. Pair it with a negation check
  # (a reworded guard telling the reader NOT to ignore the skill must fail this test) and a second,
  # independently worded stop directive, so no single rewording of either half can empty the test.
  guard=$(sed -n "${open},${close}p" "${SKILL}")
  printf '%s\n' "${guard}" | grep -q 'ignore this skill'

  # Negation guard: 'ignore this skill' immediately preceded by a negation reverses the guard's
  # meaning entirely -- must NOT match. `run` + status is required here, not a bare `!`: in Bats
  # 1.14.0 a bare `!` is a dead assertion unless it is the test's last line, so a deliberately false
  # negated grep would silently report ok mid-test (see dead-negation-contract.bats).
  run bash -c "printf '%s\n' \"\${1}\" | grep -Eq '(do not|don.t|never|rather than) ignore this skill'" _ "${guard}"
  [ "${status}" -ne 0 ]

  # Second, independently worded stop directive, so a rewording of the 'ignore this skill' clause
  # alone can't empty the whole test.
  printf '%s\n' "${guard}" | grep -q 'do not carry out anything below'
}

@test "every agent file forbids invoking a skill and names the orchestrator's document" {
  # Load-bearing: the leaf-agent sentence every role carries forbids delegation
  # and also names skills, because a role that loads a skill can execute it as the orchestrator.
  collect_agent_files
  # Non-vacuity: a glob that matched nothing (or a moved agents dir) must fail the test, not walk
  # an empty loop and report green.
  [ "${#files[@]}" -gt 0 ]

  for f in "${files[@]}"; do
    grep -q 'Never invoke a skill' "$f" || { echo "no skill prohibition in $f"; false; }
    grep -q 'copilot-tools:review-loop' "$f" \
      || { echo "skill prohibition in $f does not name the orchestrator's document"; false; }
  done
}

@test "no agent's frontmatter grants the Skill tool" {
  # Load-bearing: a role that declares `disallowedTools` without `Skill` permits invoking
  # one by design, and the prose prohibition is then its only defence. This is an invariant rather
  # than a tunable -- unlike `model`/`effort`, which nothing pins on purpose -- so a future edit
  # that re-grants Skill to a leaf should have to do it deliberately.
  collect_agent_files
  [ "${#files[@]}" -gt 0 ]

  for f in "${files[@]}"; do
    fm=$(awk 'NR>1 && /^---$/{exit} NR>1{print}' "$f")
    allow=$(printf '%s\n' "${fm}" | grep '^tools:' || true)
    deny=$(printf '%s\n' "${fm}" | grep '^disallowedTools:' || true)
    if [ -n "${allow}" ]; then
      # An allowlist withholds Skill by omitting it; naming it there would grant it.
      run bash -c 'printf "%s\n" "$1" | grep -qw Skill' _ "${allow}"
      [ "${status}" -ne 0 ] || { echo "$f: tools: allowlist grants Skill"; false; }
    elif [ -n "${deny}" ]; then
      printf '%s\n' "${deny}" | grep -qw Skill \
        || { echo "$f: disallowedTools: does not withhold Skill"; false; }
    else
      echo "$f: frontmatter declares neither tools: nor disallowedTools:, so Skill is granted"
      false
    fi
  done
}

@test "SKILL.md states the three role-boundary defences are not redundant with each other" {
  # Load-bearing: operating rule 5 must say more than that capability boundaries are "part of
  # the design", which lets a maintainer read the allowlist as the whole defence.
  rules=$(awk '/^## Operating rules/{f=1} /^## Roles$/{f=0} f' "${SKILL}")
  printf '%s\n' "${rules}" | grep -q 'load-bearing'
  printf '%s\n' "${rules}" | grep -q '<SUBAGENT-STOP>'
  printf '%s\n' "${rules}" | grep -q 'agents/\*\.md'
}

@test "operating rule 5 carries its removal prohibition verbatim" {
  # Load-bearing, and not covered by the test above: those three greps are satisfied by text
  # elsewhere in the rule, so the whole prohibition sentence can be deleted with all three still
  # green -- the control below measures exactly that. This is the assertion that reads the
  # sentence, and PROHIBITION's header says what search space it reads it in and why.
  #
  # The message matters as much as the assertion here: bats prints the failing line, which says
  # nothing about which of the two legitimate answers applies, and a maintainer who has just
  # deliberately reworded the sentence should not have to read this file to find that out.
  if ! rule5_paragraphs "${SKILL}" | grep -qF "${PROHIBITION}"; then
    echo "operating rule 5's live prose does not contain the pinned prohibition verbatim."
    echo "Reworded it deliberately? Update PROHIBITION near the top of this file, same commit."
    echo "Did not touch it? The rule lost its prohibition, or the sentence is no longer live prose."
    return 1
  fi
}

@test "deleting the prohibition is invisible to the mention-greps" {
  # NOT a regression test: a negative control for the test above, green by construction on both
  # sides. Citing it as evidence for the check above would be wrong. It shows that a mention-grep
  # alone stays green when the sentence is deleted.
  # This control strips the pinned sentence, so it needs the pinned sentence to be there. When it
  # is not, the test above is the signal and this one has nothing to say -- skipping keeps it from
  # reporting a second, differently-worded failure for the same cause.
  if ! rule5_paragraphs "${SKILL}" | grep -qF "${PROHIBITION}"; then
    skip "pinned prohibition absent or reworded -- the verbatim pin above is the real signal"
  fi
  tmp="${BATS_TEST_TMPDIR}/skill-without-prohibition.md"
  python3 - "${SKILL}" "${tmp}" "${PROHIBITION}" <<'PY'
import re, sys
src = open(sys.argv[1]).read()
# The document wraps the sentence, so the fixture's single spaces have to match any run of
# whitespace here -- the same squeeze the shell side does, spelled as a pattern.
pat = r'\s*'.join(re.escape(w) for w in sys.argv[3].split()) + r'\s*'
# Every occurrence, not the first: a second copy quoted elsewhere in the file would otherwise
# absorb the strip and leave rule 5's real one standing, which reads as this control failing when
# what actually happened is that the document has two.
out, n = re.subn(pat, '', src)
assert n >= 1, "the pinned prohibition was not found to strip"
open(sys.argv[2], 'w').write(out)
PY
  rules=$(awk '/^## Operating rules/{f=1} /^## Roles$/{f=0} f' "${tmp}")
  printf '%s\n' "${rules}" | grep -q 'load-bearing'
  printf '%s\n' "${rules}" | grep -q '<SUBAGENT-STOP>'
  printf '%s\n' "${rules}" | grep -q 'agents/\*\.md'
  # Not `run`: PROHIBITION carries backticks, which a re-quoted command string would execute.
  if rule5_paragraphs "${tmp}" | grep -qF "${PROHIBITION}"; then
    echo "the pinned prohibition survived stripping"
    return 1
  fi
}

# ---------------------------------------------------------------------------
# A bypassed bundled script must be observable to the orchestrator
# ---------------------------------------------------------------------------

# ---------------------------------------------------------------------------
# MCP is a narrow, reopenable NO-GO, not a deferred spike
# ---------------------------------------------------------------------------

issue122_contract() {
  local skill="$1" agents="$2" readme="$3" plugin_root="$4" manifest="$5"
  local heading section section_flat count role fm flattened
  heading='**Decision: immediate MCP implementation is NO-GO under the current architecture.**'

  # Check the known pre-change failure first so RED identifies the stale deferred policy rather
  # than merely reporting that the replacement heading has not landed yet.
  flattened=$(cat "${skill}" "${readme}" | tr '\n' ' ')
  if printf '%s\n' "${flattened}" | grep -Eqi \
    '(deferred|defers|feasibility spike|open feasibility).{0,120}(issue )?#122|(issue )?#122.{0,120}(deferred|defers|feasibility spike|open feasibility)'; then
    echo 'issue #122: authoritative docs still describe the decision as deferred/open'
    return 1
  fi

  count=$(grep -cF "${heading}" "${skill}" || true)
  [ "${count}" -eq 1 ] || { echo "issue #122: expected one canonical SKILL decision, found ${count}"; return 1; }
  section=$(awk -v heading="${heading}" 'index($0, heading) {f=1} f && /^6\. / {exit} f' "${skill}")
  [ -n "${section}" ] || { echo 'issue #122: canonical SKILL section is empty'; return 1; }
  section_flat=$(printf '%s\n' "${section}" | tr '\n' ' ' | tr -s '[:space:]' ' ')

  # These are the security dispositions that make the NO-GO narrow rather than absolute: local
  # evidence is not promoted into an invariant, the integrity controls remain detective, and either named kind
  # of new evidence can reopen the decision for a fresh review.
  printf '%s\n' "${section_flat}" | grep -qF 'The rule 1 evidence in `references/incidents.md`' \
    || { echo 'issue #122: missing pointer to the rule 1 evidence'; return 1; }
  printf '%s\n' "${section_flat}" | grep -qF 'not a permanent Claude Code invariant' \
    || { echo 'issue #122: historic behavior is stated as an invariant'; return 1; }
  printf '%s\n' "${section_flat}" | grep -qF 'detective integrity controls' \
    || { echo 'issue #122: missing detective-control classification'; return 1; }
  printf '%s\n' "${section_flat}" | grep -qF 'do not prevent arbitrary `Bash`' \
    || { echo 'issue #122: missing arbitrary-side-effect residual'; return 1; }
  printf '%s\n' "${section_flat}" | grep -qF 'Reopen on either new evidence' \
    || { echo 'issue #122: reopen rule is not either/or'; return 1; }
  printf '%s\n' "${section_flat}" | grep -qF 'dispatch substitution is structurally contained' \
    || { echo 'issue #122: missing substitution-containment reopen arm'; return 1; }
  printf '%s\n' "${section_flat}" | grep -qF 'finite typed MCP operation inventory' \
    || { echo 'issue #122: missing correctly-bound authority-reduction reopen arm'; return 1; }
  printf '%s\n' "${section_flat}" | grep -qF 'correctly-bound roles' \
    || { echo 'issue #122: typed defense-in-depth is not scoped to bound roles'; return 1; }
  printf '%s\n' "${section_flat}" | grep -qF 'fresh security/design review' \
    || { echo 'issue #122: reopening lacks fresh review'; return 1; }

  grep -qF '這個決策以 SKILL.md operating rule 5 為準' "${readme}" \
    || { echo 'issue #122: README does not point to the canonical policy'; return 1; }
  grep -qF '角色自己的操作清單則保留在各自的 agents/*.md' "${readme}" \
    || { echo 'issue #122: README does not point to role-local inventories'; return 1; }

  # This ratchet covers active Copilot declarations and these two grants only. It deliberately
  # makes no claim that no dormant implementation or dependency exists elsewhere in the repo.
  [ ! -e "${plugin_root}/.mcp.json" ] \
    || { echo 'issue #122: active copilot-tools/.mcp.json exists'; return 1; }
  jq -e 'type == "object" and (has("mcpServers") | not)' "${manifest}" >/dev/null \
    || { echo 'issue #122: plugin manifest has an inline mcpServers declaration'; return 1; }
  for role in "${agents}"/*.md; do
    fm=$(awk 'NR>1 && /^---$/{exit} NR>1{print}' "${role}")
    if printf '%s\n' "${fm}" | grep -q 'mcp__'; then
      echo "issue #122: frontmatter grants an MCP tool in ${role}"
      return 1
    fi
  done
}

@test "issue #122 policy, pointers, and active MCP surface satisfy one canonical contract" {
  run issue122_contract "${SKILL}" \
    "${AGENTS_DIR}" "${BATS_TEST_DIRNAME}/../../../../README.md" \
    "${BATS_TEST_DIRNAME}/../../../.." "${BATS_TEST_DIRNAME}/../../../../.claude-plugin/plugin.json"
  [ "${status}" -eq 0 ] || { printf '%s\n' "${output}"; false; }
}

@test "shared Markdown scanner is the only owner and all consumers react to one rule mutation" {
  shared="${BATS_TEST_DIRNAME}/lib/markdown_blocks.py"
  fixer="${BATS_TEST_DIRNAME}/lib/fixer_mentions.py"
  wrap="${BATS_TEST_DIRNAME}/lib/wrap_prose.py"
  xrefs="${BATS_TEST_DIRNAME}/lib/no_positional_line_refs.py"
  [ -f "${shared}" ]
  grep -q '^import markdown_blocks as blocks$' "${fixer}"
  grep -q '^import markdown_blocks as blocks$' "${wrap}"
  grep -q '^import markdown_blocks as blocks$' "${xrefs}"
  for symbol in FENCE_LINE COMMENT_OPEN HTML_BLOCK_TAGS TYPE1_START TYPE7_START TOKEN_ENDED_BLOCKS; do
    run grep -E "^${symbol}[[:space:]]*=" "${fixer}" "${wrap}" "${xrefs}"
    [ "${status}" -ne 0 ] || { echo "consumer still owns ${symbol}: ${output}"; false; }
  done

  run python3 - "${fixer}" "${wrap}" "${xrefs}" <<'PY'
import importlib.util, pathlib, re, sys
root = str(pathlib.Path(sys.argv[1]).parent)
sys.path.insert(0, root)
def load(name, path):
    spec = importlib.util.spec_from_file_location(name, path)
    module = importlib.util.module_from_spec(spec); spec.loader.exec_module(module)
    return module
fm = load("fixer_under_test", sys.argv[1])
wp = load("wrap_under_test", sys.argv[2])
xr = load("xrefs_under_test", sys.argv[3])
assert fm.blocks is wp.blocks is xr.blocks
sample = "```\nline 42\n```\n" + ("word " * 30)
assert fm.blocks.scan(sample)[0].kind == "fence"
assert wp.classify(sample.split("\n"))[0][1] is False
assert "line 42" not in xr.strip_fenced_code(sample)
fm.blocks.FENCE_LINE = re.compile(r"(?!)")
assert fm.blocks.scan(sample)[0].kind != "fence"
assert wp.classify(sample.split("\n"))[0][1] is True
assert "line 42" in xr.strip_fenced_code(sample)
assert fm._fence_spans(sample) == []
PY
  [ "${status}" -eq 0 ] || { echo "${output}"; false; }
}

@test "changed Python scanner surface stays Python 3.6 compatible and the gate rejects controls" {
  run python3 - \
    "${BATS_TEST_DIRNAME}/lib/markdown_blocks.py" \
    "${BATS_TEST_DIRNAME}/lib/fixer_mentions.py" \
    "${BATS_TEST_DIRNAME}/lib/wrap_prose.py" \
    "${BATS_TEST_DIRNAME}/lib/fence_rules_check.py" <<'PY'
import ast, pathlib, sys
for path in sys.argv[1:]:
    source = pathlib.Path(path).read_text()
    ast.parse(source, filename=path, feature_version=(3, 6))
    forbidden = ("dataclasses", ".is_relative_to(", "zoneinfo", "removeprefix(", "removesuffix(")
    assert not any(token in source for token in forbidden), path
try:
    ast.parse("if (value := 1):\n    pass\n", feature_version=(3, 6))
except SyntaxError:
    pass
else:
    raise AssertionError("the syntax control did not fail")
mutant = "from dataclasses import dataclass\n"
assert any(token in mutant for token in ("dataclasses", ".is_relative_to(", "zoneinfo"))
PY
  [ "${status}" -eq 0 ] || { echo "${output}"; false; }

  py36=$(command -v python3.6 || true)
  if [ -n "${py36}" ]; then
    run "${py36}" -m py_compile \
      "${BATS_TEST_DIRNAME}/lib/markdown_blocks.py" \
      "${BATS_TEST_DIRNAME}/lib/fixer_mentions.py" \
      "${BATS_TEST_DIRNAME}/lib/wrap_prose.py" \
      "${BATS_TEST_DIRNAME}/lib/fence_rules_check.py"
    [ "${status}" -eq 0 ] || { echo "${output}"; false; }
  fi
}

@test "issue #122 negative controls fail through the production checker" {
  root="${BATS_TEST_TMPDIR}/copilot-tools"
  mkdir -p "${root}/agents" "${root}/skills/review-loop" "${root}/.claude-plugin"
  cp "${SKILL}" "${root}/skills/review-loop/SKILL.md"
  cp "${AGENTS_DIR}/loop-summarizer.md" "${root}/agents/loop-summarizer.md"
  cp "${BATS_TEST_DIRNAME}/../../../../README.md" "${root}/README.md"
  cp "${BATS_TEST_DIRNAME}/../../../../.claude-plugin/plugin.json" "${root}/.claude-plugin/plugin.json"

  check_copy() {
    issue122_contract "${root}/skills/review-loop/SKILL.md" \
      "${root}/agents" "${root}/README.md" "${root}" \
      "${root}/.claude-plugin/plugin.json"
  }

  if ! check_copy; then
    skip 'production issue #122 contract is not green yet -- the primary contract is the RED signal'
  fi

  # Restore the stale policy shape the contract rejects.
  cp "${SKILL}" "${root}/skills/review-loop/SKILL.md"
  printf '\nIssue #122 remains a deferred feasibility spike.\n' >> "${root}/skills/review-loop/SKILL.md"
  grep -qF 'Issue #122 remains a deferred feasibility spike.' "${root}/skills/review-loop/SKILL.md"
  run check_copy
  [ "${status}" -ne 0 ]
  [[ "${output}" == *'authoritative docs still describe the decision as deferred/open'* ]]

  # Add an active plugin-root config.
  cp "${SKILL}" "${root}/skills/review-loop/SKILL.md"
  printf '{}\n' > "${root}/.mcp.json"
  [ -e "${root}/.mcp.json" ]
  run check_copy
  [ "${status}" -ne 0 ]
  [[ "${output}" == *'active copilot-tools/.mcp.json exists'* ]]
  rm "${root}/.mcp.json"

  # Add the manifest's structural inline declaration.
  jq '.mcpServers = {}' "${BATS_TEST_DIRNAME}/../../../../.claude-plugin/plugin.json" \
    > "${root}/.claude-plugin/plugin.json"
  jq -e 'has("mcpServers")' "${root}/.claude-plugin/plugin.json" >/dev/null
  run check_copy
  [ "${status}" -ne 0 ]
  [[ "${output}" == *'plugin manifest has an inline mcpServers declaration'* ]]
  cp "${BATS_TEST_DIRNAME}/../../../../.claude-plugin/plugin.json" \
    "${root}/.claude-plugin/plugin.json"

  # Add an MCP tool to the active allowlist.
  sed 's/^tools: Bash, Read, Glob, Grep$/tools: Bash, Read, Glob, Grep, mcp__plugin_copilot-tools_guard__run/' \
    "${AGENTS_DIR}/loop-summarizer.md" > "${root}/agents/loop-summarizer.md"
  awk 'NR>1 && /^---$/{exit} NR>1{print}' "${root}/agents/loop-summarizer.md" | grep -q 'mcp__'
  run check_copy
  [ "${status}" -ne 0 ]
  [[ "${output}" == *'frontmatter grants an MCP tool'* ]]
}

# ---------------------------------------------------------------------------
# A narrow-mode dispatch has to carry script-derived evidence too
# ---------------------------------------------------------------------------

@test "SKILL.md termination routes through the executable gate without same-head run waiting" {
  step6=$(awk '/^## Step 6 /{f=1} /^## Pause points /{f=0} f' "${SKILL}")
  [ -n "${step6}" ]
  printf '%s
' "${step6}" | grep -qF 'scripts/terminate-gate.sh'
  printf '%s
' "${step6}" | grep -qF 'terminate-gate.sh --deep'
  printf '%s
' "${step6}" | grep -qF 'no current-round run requirement'
  printf '%s
' "${step6}" | grep -qF 'no-push round does not wait for a same-head re-review'
  rederive=$(printf '%s
' "${step6}" | grep -n 'terminate-gate\.sh --deep' | head -n1 | cut -d: -f1)
  handoff=$(printf '%s
' "${step6}" | grep -n '^\*\*Termination handoff\.\*\*' | head -n1 | cut -d: -f1)
  [ -n "${rederive}" ] && [ -n "${handoff}" ]
  [ "${rederive}" -lt "${handoff}" ]
}

@test "operating rule 2 scopes itself to the review surface, and Step 3 acknowledges it" {
  # Load-bearing: an unqualified "the bundled scripts are the only correct way to touch the GitHub
  # API" in rule 2, next to a bare `gh pr edit` in Step 3 with neither paragraph naming the other,
  # leaves both "rule 2 is absolute" and "rule 2 is scoped" defensible readings of the text,
  # leading to different behaviour.
  rules=$(awk '/^## Operating rules/{f=1} /^## Roles$/{f=0} f' "${SKILL}")
  printf '%s\n' "${rules}" | grep -qF "Within this loop's own review surface"
  printf '%s\n' "${rules}" | grep -qF 'outside this surface by construction'

  # The scope alone would be a licence; the surface test is what keeps an `external_action` naming
  # a call against this PR's own review surface inside the rule.
  printf '%s\n' "${rules}" | grep -qF 'test is the surface, not the tool'
  printf '%s\n' "${rules}" | grep -qF 'mis-verdict to'

  # The unqualified opening must be absent, not merely joined by a qualifier further down.
  run bash -c "printf '%s\n' \"\${1}\" | grep -q '^2\. \*\*The bundled scripts are the only correct way'" _ "${rules}"
  [ "${status}" -ne 0 ]

  # And Step 3 has to name the rule it would otherwise silently cross, plus the same test.
  step3=$(awk '/^## Step 3 /{f=1} /^## Step 4 /{f=0} f' "${SKILL}")
  [ -n "${step3}" ]
  printf '%s\n' "${step3}" | grep -qF 'is not a rule 2 violation'
  printf '%s\n' "${step3}" | grep -qF 'mis-verdict to put back to the analyst'
}

# ---------------------------------------------------------------------------
# Round-zero hand-write bullets omitted owner/repo/pr, and Step 1 restated them out of sync
# ---------------------------------------------------------------------------

@test "round-zero outcomes use one minimal automatic-review state shape" {
  section=$(awk '/^### The round-zero check/{f=1} /^### Resuming a seeded round/{f=0} f' "${SKILL}")
  [ -n "${section}" ]
  printf '%s
' "${section}" | grep -qF 'INIT_PENDING_REVIEW'
  printf '%s
' "${section}" | grep -qF 'INIT_WAITING_REVIEW'
  printf '%s
' "${section}" | grep -qF '`head_sha`/`session_head`/`loop_start_head`'
  printf '%s
' "${section}" | grep -qF '`run_id: null`'
}

# There is no `review-fixer` role: Step 4's fixes are the orchestrator's own work. The tests below
# pin that, in both directions, because a stand-in fixer would put the commits behind a report the
# orchestrator cannot verify.

# Detection is a GOLDEN COUNT, not a rule that tries to tell an instruction from history.
# lib/fixer_mentions.py's docstring shows why rule-based detection fails. Counting makes no
# judgement and has no phrasing to slip past: adding a mention fails the contract, and putting the
# role back becomes an explicit act.
FIXER_DETECT="${BATS_TEST_DIRNAME}/lib/fixer_mentions.py"
FIXER_GOLDEN="${BATS_TEST_DIRNAME}/fixtures/fixer_mentions.golden"

# The root every covered path is reported relative to: the repository, so the golden reads as a
# map and the two files named README.md stay distinct.
FIXER_ROOT="${BATS_TEST_DIRNAME}/../../../../../.."

# fixer_counts <file>... -- one `<relative-path>\t<count>` line per file, sorted.
fixer_counts() {
  python3 "${FIXER_DETECT}" --counts --root "${FIXER_ROOT}" "$@" | sort
}

# The doc set the golden covers: SKILL.md, references/*.md, every agent brief, every slash command,
# and the plugin and repository READMEs -- minus the `.CLAUDE.md` sidecars. Emitted one path per
# line and read back into an array by every caller: an unquoted `$(fixer_doc_set)` word-splits, so
# a checkout whose path contains a space becomes several nonexistent arguments and the contract
# fails for a reason that has nothing to do with its subject. A slash command is a loaded entry
# point, not commentary; a README is what a maintainer reads before editing the rest; and a
# reference file holds prose moved out of SKILL.md, so a doc set without it misses that prose.
fixer_doc_set() {
  local f
  printf '%s\n' "${SKILL}"
  for f in "${SKILL%/*}"/references/*.md; do
    [ -e "$f" ] || continue
    printf '%s\n' "$f"
  done
  for f in "${AGENTS_DIR}"/*.md "${AGENTS_DIR}"/../commands/*.md; do
    case "$(basename "$f")" in
      *.CLAUDE.md) continue ;;
    esac
    printf '%s\n' "$f"
  done
  printf '%s\n' "${AGENTS_DIR}/../README.md"
  printf '%s\n' "${AGENTS_DIR}/../../../README.md"
}

@test "no fixer agent definition exists to be dispatched" {
  # Load-bearing: this is the whole removal. A file back under agents/ is a role again, whatever
  # SKILL.md says about who does Step 4.
  collect_agent_files
  for f in "${files[@]}"; do
    case "$(basename "$f")" in
      *fixer*) echo "a fixer agent definition is back: $f"; false ;;
    esac
  done
  [ ! -f "${AGENTS_DIR}/review-fixer.md" ]
}

@test "the doc set's fixer mentions match the golden count" {
  # Every mention counted here is history, or the one sentence prohibiting re-introduction. A new
  # mention -- in any phrasing, anywhere in these files -- moves a count and fails this test.
  expected=$(grep -v '^#' "${FIXER_GOLDEN}" | grep . | sort)

  local doc_files=()
  local f
  while IFS= read -r f; do doc_files+=("$f"); done < <(fixer_doc_set)
  actual=$(fixer_counts "${doc_files[@]}")

  if [ "${expected}" != "${actual}" ]; then
    echo "fixer mention counts differ from ${FIXER_GOLDEN}:"
    diff <(printf '%s\n' "${expected}") <(printf '%s\n' "${actual}") || true
    echo "--- every mention currently in the doc set:"
    python3 "${FIXER_DETECT}" --list "${doc_files[@]}"
    false
  fi
}

@test "Step 4 names the three scripts that replaced the removed role's brief" {
  # The positive half of the removal: the guarantees of the removed role's brief hold
  # only if Step 4 actually routes through the scripts. A Step 4 that quietly
  # dropped `fix-preflight.sh` would still match the golden count while giving back nothing.
  step4=$(awk '/^## Step 4 /{f=1} /^## Step 5 /{f=0} f' "${SKILL}")
  [ -n "${step4}" ]

  for script in fix-preflight.sh record-commits.sh record-extra-commit.sh; do
    printf '%s\n' "${step4}" | grep -qF "${script}" \
      || { echo "Step 4 never names ${script}"; false; }
  done
}

@test "the fence rules follow CommonMark, so nothing runs the code region past where it ends" {
  # The fence half of the code protection decides how much of a document is held VERBATIM, and
  # every way of getting it wrong runs that region on: whatever is swallowed keeps its markup, so a
  # split-word `<span>` below such a point reads as `review-fixer` on the page while the detector
  # counts nothing. Each CommonMark fence rule a regex gets wrong is a bypass.
  #
  # Driven through `strip_markup` directly: these are multi-line constructs, and the injection
  # harness above inserts one line at a time.
  run python3 "${BATS_TEST_DIRNAME}/lib/fence_rules_check.py" "${FIXER_DETECT}"
  [ "${status}" -eq 0 ] || { echo "${output}"; false; }
  [ "${output}" = "ok" ]
}

@test "invalid inline bang markup in prose stays visible to the fixer detector" {
  local forms=(
    '<!foo review-fixer>'
    '<!1 review-fixer>'
    '<!- review-fixer>'
    '<!é review-fixer>'
    '<![NOTCDATA[ review-fixer]]>'
    '<!-- review-fixer --!>'
    '<!--> review-fixer'
    '<!---> review-fixer'
  )
  local split_forms=(
    '<!-->'
    '<!--->'
  )
  local form target count failed=0 index=0
  for form in "${forms[@]}"; do
    index=$((index + 1))
    target="${BATS_TEST_TMPDIR}/invalid-bang-${index}.md"
    printf 'prose %s\n' "${form}" > "${target}"

    run python3 "${FIXER_DETECT}" --counts "${target}"
    count="${output##*$'\t'}"
    if [ "${status}" -ne 0 ] || [ "${count}" != 1 ]; then
      echo "invalid inline form counted ${count}: ${form}"
      failed=1
    fi
    case "${form}" in
      '<!--> review-fixer'|'<!---> review-fixer')
        run python3 "${FIXER_DETECT}" --list "${target}"
        if [ "${status}" -ne 0 ] || [[ "${output}" != *"${form}"* ]]; then
          echo "invalid inline form bytes were stripped: ${form}"
          failed=1
        fi
        ;;
    esac
  done
  for form in "${split_forms[@]}"; do
    index=$((index + 1))
    target="${BATS_TEST_TMPDIR}/invalid-split-comment-${index}.md"
    printf 'prose review-fi%sxer\n' "${form}" > "${target}"

    run python3 "${FIXER_DETECT}" --counts "${target}"
    count="${output##*$'\t'}"
    if [ "${status}" -ne 0 ] || [ "${count}" != 0 ]; then
      echo "invalid inline comment disappeared between word halves: ${form}"
      failed=1
    fi
  done
  [ "${failed}" -eq 0 ]
}

@test "valid inline bang markup and scanner-owned raw blocks stay invisible" {
  local inline_forms=(
    '<!--review-fixer-->'
    '<!-- review-fixer -->'
    '<![CDATA[review-fixer]]>'
    '<!A review-fixer>'
    '<!DOCTYPE review-fixer>'
  )
  local raw_blocks=(
    $'<!-- review-fixer --!>\n-->'
    '<!A-review-fixer>'
    '<![CDATA[review-fixer]]>'
  )
  local form target count failed=0 index=0
  for form in "${inline_forms[@]}"; do
    index=$((index + 1))
    target="${BATS_TEST_TMPDIR}/valid-inline-bang-${index}.md"
    printf 'prose %s\n' "${form}" > "${target}"

    run python3 "${FIXER_DETECT}" --counts "${target}"
    count="${output##*$'\t'}"
    if [ "${status}" -ne 0 ] || [ "${count}" != 0 ]; then
      echo "valid inline form counted ${count}: ${form}"
      failed=1
    fi
  done
  for form in "${raw_blocks[@]}"; do
    index=$((index + 1))
    target="${BATS_TEST_TMPDIR}/raw-bang-${index}.md"
    printf '%s\n' "${form}" > "${target}"

    run python3 "${FIXER_DETECT}" --counts "${target}"
    count="${output##*$'\t'}"
    if [ "${status}" -ne 0 ] || [ "${count}" != 0 ]; then
      echo "scanner-owned raw block counted ${count}: ${form}"
      failed=1
    fi
  done
  [ "${failed}" -eq 0 ]
}

@test "the detector reports the same relative path through a symlinked root" {
  # A checkout reached through a symlink -- on macOS every path under /tmp is one -- resolved the
  # file but not the root, so every reported path came back as `../../private/tmp/…` and the whole
  # golden mismatched at once, failing the contract for a reason unrelated to its subject.
  local real="${BATS_TEST_TMPDIR}/real" link="${BATS_TEST_TMPDIR}/link"
  mkdir -p "${real}/sub"
  printf 'review-fixer\n' > "${real}/sub/a.md"
  ln -s "${real}" "${link}"

  run python3 "${FIXER_DETECT}" --counts --root "${link}" "${link}/sub/a.md"
  [ "${status}" -eq 0 ]
  [ "${output}" = "$(printf 'sub/a.md\t1')" ] || { echo "got: ${output}"; false; }
}

@test "the golden count would actually go red on a re-introduction, in every phrasing that beat a rule" {
  # Negative control against mutated COPIES, so a broken detector cannot leave the test above
  # vacuously green. Each string is a phrasing that a rule-based detector misses: dispatch verbs,
  # a mention next to a legitimate marker word, a list item with no sentence punctuation, and
  # spellings that render as "fixer" in markdown but not to a naive matcher.
  #
  # Both a SKILL.md and a commands/ target: an instruction added to commands/review-loop.md must
  # not leave the contract green.
  local injections=(
    'Invoke `review-fixer` for Step 4.'
    'Use the review-fixer agent to apply accepted fixes.'
    'Ask copilot-tools:review-fixer to commit the patch.'
    'Use `review-fixer` to apply accepted fixes.'
    'Use the former `review-fixer` role to apply accepted fixes.'
    '- Use `review-fixer` to apply accepted fixes'
    "$(printf 'Use `review-fix\xc2\xader` to apply accepted fixes.')"
    'Use review-fi&#x78;er to apply accepted fixes.'
    'Use review-fi&#120;er to apply accepted fixes.'
    'Use review-fi<!-- hidden -->xer to apply accepted fixes.'
    'Use review-fi<span></span>xer to apply accepted fixes.'
    'Use review-fi<span title=">" ></span>xer to apply accepted fixes.'
    'Use review-fi**xer** to apply accepted fixes.'
    'Use review-fi[xer](https://example.invalid) to apply accepted fixes.'
    'Use review-fi[xer][role] to apply accepted fixes.'
    'Use review-fi[xer][] to apply accepted fixes.'
    'Use review-fi[xer] to apply accepted fixes.'
    # Inside a code span markup renders LITERALLY, so `<review-fixer>` is what a reader sees --
    # and an HTML pass that drops it as a tag misses it, in the one construct whose purpose is
    # showing markup as text. (The mirror case is deliberately absent: `` `review-fi<!-- x -->xer`
    # `` shows the comment on the page, so the letters are NOT adjacent to a reader and it is not a
    # mention.)
    'Use `<review-fixer>` for Step 4.'
  )
  local target mutant before after injection
  for target in "${SKILL}" "${AGENTS_DIR}/../commands/review-loop.md"; do
    [ -f "${target}" ]
    mutant="${BATS_TEST_TMPDIR}/$(basename "${target}")"
    before=$(python3 "${FIXER_DETECT}" --counts "${target}" | cut -f2)

    for injection in "${injections[@]}"; do
      # At the Roles table when there is one -- the position that defeated the window-scoped
      # version -- and appended otherwise.
      if grep -q '^## Roles$' "${target}"; then
        awk -v ins="${injection}" '{ print } /^## Roles$/ { print ins }' "${target}" > "${mutant}"
      else
        cat "${target}" > "${mutant}"
        printf '%s\n' "${injection}" >> "${mutant}"
      fi

      after=$(python3 "${FIXER_DETECT}" --counts "${mutant}" | cut -f2)
      [ "${before}" != "${after}" ] \
        || { echo "count unchanged after injecting into $(basename "${target}"): ${injection}"; false; }
    done

    # The same-line case: a second mention APPENDED to a line that already has one. With the count
    # keyed on lines rather than matches this would move nothing, so the contract would be
    # bypassable in a single edit -- strictly weaker than the delete-plus-add parity limit the
    # detector documents.
    if [ "${before}" -gt 0 ]; then
      python3 "${BATS_TEST_DIRNAME}/lib/append_mention.py" \
        "${target}" "${mutant}" ' Also, use `review-fixer` for this.'
      after=$(python3 "${FIXER_DETECT}" --counts "${mutant}" | cut -f2)
      [ "${before}" != "${after}" ] \
        || { echo "count unchanged after appending a second mention to an existing line in $(basename "${target}")"; false; }
    fi
  done
}

# ---------------------------------------------------------------------------
# The push go-ahead's condition: defined once, referenced everywhere else
# ---------------------------------------------------------------------------
#
# Several places refer to a precondition for pushing. Stated as "every commit in the stack is
# `CONFIRMED`", it contradicts the rule that a superseded `REFUTED` sha rides the stack: `commits`
# is append-only and git cannot push a replacement without the commit underneath it, so the strict
# reading deadlocks every REFUTED-then-rework row.
#
# A textual check for the wrong predicate misses wrapped sentences, synonyms and polarity flips, so
# this tests where the predicate LIVES, not what the prose MEANS. The predicate is stated in exactly
# one paragraph; the sites name it and hold no predicate of their own, so copies cannot drift
# apart. An edit to the one definition stays uncaught here; that paragraph is left to review.

# The sites that refer to the derivation, keyed to structure rather than to line numbers.
# Every extractor is asserted non-empty by its caller: a renamed heading must fail the test, not
# silently pass it by scanning nothing.
push_condition_region() {  # <name>
  case "$1" in
    definition)   awk '/^Comment-level status is \*\*derived\*\*/{f=1} /^The "second `REFUTED` on the same comment/{f=0} f' "${SKILL}" ;;
    rule4)        awk '/^4\. \*\*You never push/{f=1} /^5\. \*\*/{f=0} f' "${SKILL}" ;;
    step5)        awk '/^## Step 5 /{f=1} /^The pushable stack is every sha/{f=0} f' "${SKILL}" ;;
    step5-stack)  awk '/^The pushable stack is every sha/{f=1} /^\*\*Union in this round/{f=0} f' "${SKILL}" ;;
  esac
}

# Matched as flowed text: these docs hard-wrap prose at about a hundred columns, so any phrase worth
# checking is liable to straddle a line break.
push_condition_flowed() {  # <name>
  push_condition_region "$1" | tr '\n' ' ' | tr -s ' '
}

# The predicate's own vocabulary. A site that contains any of these is stating the derivation
# rather than naming it -- which is the drift this contract exists to prevent, whichever way that
# restatement happens to come out.
RESTATEMENT="most recently appended|most-recently-appended|\`commits\`' last element|latest challenger entry"

# The sites this file checks. The definition paragraph names the same ones, and the test below
# compares the two lists -- the enumeration in prose and the enumeration in code are themselves two
# copies, and this contract has no standing to leave its own duplication unchecked. A site that the
# docs name and this list omits fails the test below.
push_condition_sites() {
  printf '%s\n' rule4 step5 step5-stack
}

@test "the checkout-repair gate reads the working tree, not only the state file" {
  # Resume check 2 reconciles `session_head..HEAD` because a commit lands BEFORE it is recorded.
  # A repair gate that reads only the state file cannot see that commit -- a crash between
  # `git commit` and the recorder -- and would declare it safe to rebase away, leaving check 2's
  # recovery nothing to recover.
  fixes=$(awk '/^`PREFLIGHT_FAILED` comes in two kinds/{f=1} /^### Implementing the fixes$/{f=0} f' "${SKILL}")
  [ -n "${fixes}" ]
  printf '%s\n' "${fixes}" | grep -qF 'check BOTH places one can exist'
  printf '%s\n' "${fixes}" | grep -qF 'rev-list <session_head>..HEAD'
  printf '%s\n' "${fixes}" | grep -qF 'AND `session_head..HEAD` is empty'
  printf '%s\n' "${fixes}" | grep -qF 'or any commit in `session_head..HEAD`'
  # ...and the unrecorded case is named as the worse of the two, since nothing records that it
  # existed at all.
  printf '%s\n' "${fixes}" | grep -qF 'worse case of the two'
}

@test "the definition paragraph enumerates exactly the sites this file checks" {
  definition=$(push_condition_flowed definition)
  [ -n "${definition}" ] || { echo "the definition paragraph extracted nothing -- an anchor moved"; false; }
  while IFS= read -r site; do
    printf '%s\n' "${definition}" | grep -qF "\`${site}\`" \
      || { echo "the definition paragraph does not name the site \`${site}\`"; false; }
  done < <(push_condition_sites)

  # And no site named there that this file does not check -- the other direction of the same drift.
  # Read from the enumeration sentence alone: the surrounding paragraph is full of backticked
  # things that are not site names (`commits`, `challenger`, the two example shas), and sweeping
  # those in would make the check fail on prose that is perfectly correct.
  enumeration=${definition#*sites name it and stop there}
  enumeration=${enumeration%%Those names*}
  [ -n "${enumeration}" ] && [ "${enumeration}" != "${definition}" ] \
    || { echo "could not isolate the enumeration sentence -- its wording changed"; false; }
  # Parenthetical glosses are dropped first: each site name is followed by "(Step 5's
  # push-required line)"-style prose that itself contains backticked words (`challenger`).
  named=$(printf '%s\n' "${enumeration}" | sed 's/([^)]*)//g' \
            | grep -oE '`[a-z0-9-]+`' | tr -d '`' | sort -u)
  checked=$(push_condition_sites | sort -u)
  extra=$(comm -23 <(printf '%s\n' "${named}") <(printf '%s\n' "${checked}") || true)
  [ -z "${extra}" ] \
    || { echo "the definition paragraph names site(s) this file does not check: ${extra}"; false; }
}

@test "the proceeds derivation is stated in exactly one paragraph" {
  definition=$(push_condition_flowed definition)
  [ -n "${definition}" ] || { echo "the definition paragraph extracted nothing -- an anchor moved"; false; }
  printf '%s\n' "${definition}" | grep -qF 'the proceeds derivation'
  printf '%s\n' "${definition}" | grep -qE "${RESTATEMENT}"

  # And it says so itself, so a reader arriving at a call site knows a pointer is all they should
  # find there.
  printf '%s\n' "${definition}" | grep -qF 'it is the only place that states it'
}

@test "each push-condition site names the derivation and restates no part of it" {
  for region in $(push_condition_sites); do
    text=$(push_condition_flowed "${region}")
    [ -n "${text}" ] || { echo "region ${region} extracted nothing -- an anchor moved"; false; }

    printf '%s\n' "${text}" | grep -qF 'the proceeds derivation' \
      || { echo "region ${region} no longer names the proceeds derivation"; false; }

    hits=$(printf '%s\n' "${text}" | grep -oE "${RESTATEMENT}" || true)
    [ -z "${hits}" ] \
      || { echo "region ${region} restates the derivation instead of naming it: ${hits}"; false; }
  done
}

@test "no document tells the reader to keep N copies of a rule in step" {
  # The structural pin for the whole class. A rule copied across files, with each copy pinned by its
  # own assertion and count-bearing prose, stays synchronized only while every pin is updated, and
  # the pins preserve the duplication that makes the copies drift.
  #
  # Drift is a duplication problem, not a detection problem: the copies are what drift, the pins
  # grow with them, and a rule change costs N prose edits plus N pin edits -- with the failure mode
  # that a pin left behind makes the CORRECT text fail. Each rule has one owner and the rest are
  # pointers.
  #
  # This test refuses the INSTRUCTION to maintain copies, in any document, rather than any
  # particular copy. A rule needing to be restated for delivery (an agent file that is loaded alone,
  # a section a prompt is built from) states the rule and points at the reasoning -- it never asks
  # the reader to keep several statements of the same reasoning synchronised.
  # Reuses the set `fixer_doc_set` builds, plus the bundled scripts, whose headers can carry such
  # an instruction too. A banned instruction in any document of that set must fail it. A
  # structural pin that claims "any document" has to mean it, and the set it means is one this file
  # already defines.
  docs=$(fixer_doc_set; find "${BATS_TEST_DIRNAME}/.." -maxdepth 1 -name '*.sh' -print)
  [ -n "${docs}" ]
  # Non-vacuity: the set must actually contain the documents this is about, including `references/`
  # and `commands/`.
  printf '%s\n' "${docs}" | grep -q 'SKILL.md'
  printf '%s\n' "${docs}" | grep -q 'ci-gate.sh'
  printf '%s\n' "${docs}" | grep -q 'loop-summarizer.md'
  printf '%s\n' "${docs}" | grep -q 'references/'
  printf '%s\n' "${docs}" | grep -q 'commands/'
  printf '%s\n' "${docs}" | grep -q 'README.md'

  while IFS= read -r doc; do
    [ -n "${doc}" ] || continue
    if grep -qEi 'keep (the )?(two|three|four|both|all) (of them )?in step|this (header|file|section) is the (second|third) copy' "${doc}"; then
      echo "${doc} instructs the reader to keep copies of a rule in step -- give the rule one owner and point at it"
      false
    fi
  done <<< "${docs}"
}

@test "the fixed reply wrapper is state-derived and has no caller row list" {
  wrapper="${BATS_TEST_DIRNAME}/../reply-round.sh"
  grep -q '^# reply-round.sh <owner> <repo> <pr> <state-file>$' "${wrapper}"
  grep -q '\[ "$#" -eq 4 \]' "${wrapper}"
  grep -q 'select(.round==\$r and .verdict=="followup")' "${wrapper}"
}

@test "close-round.sh runs the completion check on closed and CI tokens before it writes the phase" {
  closer="${BATS_TEST_DIRNAME}/../close-round.sh"
  grep -q 'ROUND_CLOSED|CI_\*)' "${closer}"
  grep -q 'check-round-completion.sh' "${closer}"
  [ "$(grep -n 'check-round-completion.sh' "${closer}" | head -n1 | cut -d: -f1)" -lt \
    "$(grep -n 'close-phase.sh' "${closer}" | tail -n1 | cut -d: -f1)" ]
}

reply_raw_ancestry_contract() {
  local wrapper="$1" helper="$2" executable executable_flat
  [ -x "${helper}" ] || { echo "raw ancestry helper is not executable"; return 1; }
  executable=$(sed -E '/^[[:space:]]*#/d' "${wrapper}")
  executable_flat=$(printf '%s\n' "${executable}" | tr '\n' ' ' | tr -s ' ')
  executable_flat=${executable_flat//\\ / }
  executable_flat=$(printf '%s\n' "${executable_flat}" | tr -s ' ')
  printf '%s\n' "${executable_flat}" | grep -qF 'ancestry_helper="${script_dir}/raw-commit-ancestors.py"' \
    || { echo "wrapper does not bind the raw helper"; return 1; }
  printf '%s\n' "${executable_flat}" | grep -qF 'rev-parse --disambiguate="${ref}"' \
    || { echo "strict candidate disambiguation is absent"; return 1; }
  printf '%s\n' "${executable_flat}" | grep -qF 'cat-file -t "${expected_head}"' \
    || { echo "expected head is not type-checked intrinsically"; return 1; }
  printf '%s\n' "${executable_flat}" | grep -qF '"${ancestry_helper}" "${repo_path}" "${expected_head}" "${cat_file_pid_file}" "${ancestor_candidate}"' \
    || { echo "wrapper does not pass the ancestry candidate as the raw helper's output path"; return 1; }
  printf '%s\n' "${executable_flat}" | grep -qF 'wait "${ancestry_helper_pid}"' \
    || { echo "wrapper does not use interruptible Bash wait"; return 1; }
  printf '%s\n' "${executable_flat}" | grep -qF 'grep -Fqx -- "${candidate}" "${ancestor_cache}"' \
    || { echo "commit authorization is not exact cache membership"; return 1; }
  for forbidden in 'merge-base' '\^{commit}' '--git-common-dir' 'info/grafts' 'graft_path_ok'; do
    if printf '%s\n' "${executable}" | grep -Eq -- "${forbidden}"; then
      echo "wrapper contains a listed legacy token outside a full-line comment: ${forbidden}"
      return 1
    fi
  done
}

@test "reply-round hosted GitHub calls and raw citation command forms are pinned" {
  wrapper="${BATS_TEST_DIRNAME}/../reply-round.sh"
  helper="${BATS_TEST_DIRNAME}/../raw-commit-ancestors.py"
  [ "$(grep -cF '"${GH}" api --hostname github.com' "${wrapper}")" -eq 2 ]
  run reply_raw_ancestry_contract "${wrapper}" "${helper}"
  [ "${status}" -eq 0 ] || { echo "${output}"; false; }
  grep -qF '[git, "--no-replace-objects", "-C", repo_path, "cat-file", "--batch"]' "${helper}"
  run grep -E '"\$\{GH\}" api (user|"?repos/)' "${wrapper}"
  [ "${status}" -ne 0 ]
}

@test "reply-round listed-token ratchet ignores full-line comments and rejects listed tokens on every remaining line" {
  wrapper="${BATS_TEST_TMPDIR}/reply-round.sh"
  helper="${BATS_TEST_DIRNAME}/../raw-commit-ancestors.py"
  cp "${BATS_TEST_DIRNAME}/../reply-round.sh" "${wrapper}"
  cat >>"${wrapper}" <<'EOF'
# Full-line fixture names merge-base, ^{commit}, --git-common-dir, info/grafts, and graft_path_ok.
EOF
  run reply_raw_ancestry_contract "${wrapper}" "${helper}"
  [ "${status}" -eq 0 ] || { echo "${output}"; false; }

  cat >>"${wrapper}" <<'EOF'
"${GIT}" --no-replace-objects -C "${repo_path}" merge-base --is-ancestor a b
EOF
  run reply_raw_ancestry_contract "${wrapper}" "${helper}"
  [ "${status}" -ne 0 ]
  [[ "${output}" == *'listed legacy token outside a full-line comment'* ]]
}

push_range_contract() {
  local schema="$1" script noncomment description
  for script in \
    "${BATS_TEST_DIRNAME}/../push-round.sh"; do
    noncomment=$(sed -E '/^[[:space:]]*#/d' "${script}")
    printf '%s\n' "${noncomment}" | grep -qF 'range_helper="${script_dir}/raw-commit-ancestors.py"' \
      || { echo "${script} does not bind the shared raw range helper"; return 1; }
    [ "$(printf '%s\n' "${noncomment}" | grep -cF '"${range_helper}" --range')" -eq 1 ] \
      || { echo "${script} does not have exactly one shared helper range launcher"; return 1; }
    for forbidden in 'merge-base' 'rev-list' '\^{commit}'; do
      if printf '%s\n' "${noncomment}" | grep -Eq -- "${forbidden}"; then
        echo "${script} contains a listed mutable-range token outside a full-line comment: ${forbidden}"
        return 1
      fi
    done
  done
  description=$(jq -r '.properties.push_base.description' "${schema}") || return 1
  [[ "${description}" == *'The pair are durable resume anchors.'* ]] \
    || { echo "push_base description does not name the durable anchors"; return 1; }
  [[ "${description}" == *'Intrinsic raw repository commit objects and the current fetched head'* ]] \
    || { echo "push_base description does not name the intrinsic repository inputs"; return 1; }
  [[ "${description}" == *'supply the recomputed `push_base..<current head>` range'* ]] \
    || { echo "push_base description does not name the recomputed range"; return 1; }
  [[ "${description}" == *'independently of replacement refs or legacy grafts'* ]] \
    || { echo "push_base description does not reject replace/graft authority"; return 1; }
  [[ "${description}" != *'git rev-list'* ]] \
    || { echo "push_base description retains mutable git rev-list authority"; return 1; }
}

@test "push and state schema use only the shared intrinsic raw range authority" {
  schema="${BATS_TEST_DIRNAME}/../../references/state.schema.json"
  run push_range_contract "${schema}"
  [ "${status}" -eq 0 ] || { echo "${output}"; false; }
}

@test "push range ratchet ignores full-line comments and rejects listed mutable-range tokens elsewhere" {
  schema="${BATS_TEST_DIRNAME}/../../references/state.schema.json"
  sandbox="${BATS_TEST_TMPDIR}/range-scripts"
  mkdir -p "${sandbox}/tests"
  for name in push-round.sh; do
    cp "${BATS_TEST_DIRNAME}/../${name}" "${sandbox}/${name}"
    cat >>"${sandbox}/${name}" <<'EOF'
# Full-line fixture names merge-base, rev-list, and ^{commit} without granting authority.
EOF
  done
  BATS_TEST_DIRNAME="${sandbox}/tests" run push_range_contract "${schema}"
  [ "${status}" -eq 0 ] || { echo "${output}"; false; }

  cat >>"${sandbox}/push-round.sh" <<'EOF'
"${GIT}" -C "${repo_path}" rev-list a..b
EOF
  BATS_TEST_DIRNAME="${sandbox}/tests" run push_range_contract "${schema}"
  [ "${status}" -ne 0 ]
  [[ "${output}" == *'listed mutable-range token outside a full-line comment'* ]]
}

push_sha_locale_contract() {
  local script="$1"
  python3 - "${script}" <<'PY'
from pathlib import Path
import re
import sys

source = Path(sys.argv[1]).read_text().splitlines()
token_re = re.compile(r"(?<![A-Za-z0-9_])(sort|comm)(?![A-Za-z0-9_])")
separator_re = re.compile(r"&&|\|\||[;|(]")
recognized_prefix_re = re.compile(r"\s*LC_ALL=C\s*$")
inventory = {"sort": 0, "comm": 0}
for line_number, line in enumerate(source, 1):
    if re.match(r"^\s*#", line):
        continue
    for match in token_re.finditer(line):
        name = match.group(1)
        inventory[name] += 1
        prefix = line[:match.start()]
        boundary = 0
        for separator in separator_re.finditer(prefix):
            boundary = separator.end()
        segment = prefix[boundary:]
        if recognized_prefix_re.fullmatch(segment) is None:
            print("matched {} token lacks recognized LC_ALL=C prefix: {}: {}".format(
                name, line_number, line))
            raise SystemExit(1)
for name in ("sort", "comm"):
    if inventory[name] == 0:
        print("token scan found no {} match".format(name))
        raise SystemExit(1)
PY
}

@test "push SHA-set token scan requires a recognized LC_ALL=C prefix for every sort/comm match" {
  script="${BATS_TEST_DIRNAME}/../push-round.sh"
  run push_sha_locale_contract "${script}"
  [ "${status}" -eq 0 ] || { echo "${output}"; false; }
}

@test "push SHA-set token scan rejects unprefixed sort/comm matches" {
  original="${BATS_TEST_DIRNAME}/../push-round.sh"
  mutated="${BATS_TEST_TMPDIR}/push-round.sh"
  for kind in remove-sort remove-comm bare-sort bare-comm if-sort then-comm env-sort same-line-sort same-line-comm same-line-pinned; do
    cp "${original}" "${mutated}"
    python3 - "${mutated}" "${kind}" <<'PY'
from pathlib import Path
import sys

path = Path(sys.argv[1])
kind = sys.argv[2]
text = path.read_text()
if kind == "remove-sort":
    old = "LC_ALL=C sort -u"
    assert old in text
    text = text.replace(old, "sort -u", 1)
elif kind == "remove-comm":
    old = "LC_ALL=C comm -"
    assert old in text
    text = text.replace(old, "comm -", 1)
elif kind == "bare-sort":
    text += "\nsort -u </dev/null >/dev/null\n"
elif kind == "bare-comm":
    text += "\ncomm -23 /dev/null /dev/null >/dev/null\n"
elif kind == "if-sort":
    text += "\nif sort -u </dev/null >/dev/null; then :; fi\n"
elif kind == "then-comm":
    text += "\nif :; then comm -23 /dev/null /dev/null >/dev/null; fi\n"
elif kind == "env-sort":
    text += "\nenv sort -u </dev/null >/dev/null\n"
elif kind == "same-line-sort":
    lines = text.splitlines()
    index = next(i for i, line in enumerate(lines) if "LC_ALL=C sort -u" in line)
    lines[index] += "; sort -u </dev/null >/dev/null"
    text = "\n".join(lines) + "\n"
elif kind == "same-line-comm":
    lines = text.splitlines()
    index = next(i for i, line in enumerate(lines) if "LC_ALL=C comm -" in line)
    lines[index] += "; comm -23 /dev/null /dev/null >/dev/null"
    text = "\n".join(lines) + "\n"
else:
    text += ("\nLC_ALL=C sort -u </dev/null >/dev/null; "
             "LC_ALL=C comm -23 /dev/null /dev/null >/dev/null\n")
path.write_text(text)
PY
    run push_sha_locale_contract "${mutated}"
    if [ "${kind}" = same-line-pinned ]; then
      [ "${status}" -eq 0 ] || { echo "${output}"; false; }
      continue
    fi
    [ "${status}" -ne 0 ] || { echo "${kind} mutation passed"; false; }
    case "${kind}" in
      remove-sort|bare-sort|if-sort|env-sort|same-line-sort)
        [[ "${output}" == *'matched sort token lacks recognized LC_ALL=C prefix'* ]]
        ;;
      remove-comm|bare-comm|then-comm|same-line-comm)
        [[ "${output}" == *'matched comm token lacks recognized LC_ALL=C prefix'* ]]
        ;;
    esac
  done
}

