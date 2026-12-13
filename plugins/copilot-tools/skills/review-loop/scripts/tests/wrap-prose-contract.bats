#!/usr/bin/env bats
# Controls for wrap_prose.py, whose whole claim is that it proves its own re-wrap changed nothing.
#
# The failure this file guards: a line ending in two spaces goes through --write, the break is
# deleted, and the script prints "flowed text unchanged" at exit 0 -- a guard that flows on strip()
# cannot see the loss. Hard-break lines are excluded, so the tests that name them pin the exclusion
# and the guard.
#
# Every test whose fixture must actually be re-wrapped asserts that --write reached the "re-wrapped"
# branch. Without that assertion, a control whose fixture an exclusion stops wrapping goes silently
# vacuous.

WRAP="${BATS_TEST_DIRNAME}/lib/wrap_prose.py"
FIXER="${BATS_TEST_DIRNAME}/lib/fixer_mentions.py"

setup() { F="${BATS_TEST_TMPDIR}/t.md"; }

# long <suffix> -- one prose line past the 100-column limit, ending in <suffix>.
long() { printf 'word %.0s' $(seq 1 40); }

@test "usage documents scanner blocks and literal prefix guards" {
  run python3 - "${WRAP}" <<'PY'
import importlib.util, sys
spec = importlib.util.spec_from_file_location("wrap_prose", sys.argv[1])
wp = importlib.util.module_from_spec(spec); spec.loader.exec_module(wp)
doc = " ".join(wp.__doc__.split())
assert "scanner-classified fenced or indented code" in doc
assert "raw HTML blocks and comments" in doc
assert "any source line whose stripped text starts with `#`, `|`, or `>`" in doc
for prefix in ("#not-an-atx ", "| not-a-table "):
    line = prefix + "word " * 40
    assert wp.classify([line])[0] == (line, False)
    assert wp.rewrap(line) == line
print("usage and literal-prefix guards agree")
PY
  [ "${status}" -eq 0 ] || { echo "${output}"; false; }
}

@test "a trailing hard break survives --write, and the file still says so" {
  # Second line is also long, so the file has real work in it -- with only the excluded line,
  # --write short-circuits to "already wrapped" and this asserts nothing.
  printf '%s  \n%s\n' "$(long)" "$(long)" > "${F}"
  run python3 "${WRAP}" --write "${F}"
  [ "${status}" -eq 0 ] || { echo "${output}"; false; }
  [[ "${output}" == *"re-wrapped"* ]] || {
    echo "vacuous: --write never left the already-wrapped branch: ${output}"; false
  }
  # The break is two spaces at end of some line; grep -c counts lines that still carry one.
  [ "$(grep -c '  $' "${F}")" -eq 1 ] || {
    echo "the hard break was deleted by the re-wrap:"; sed -n l "${F}" | head -5; false
  }
}

@test "--write leaves no line past the limit, measured directly" {
  # A tool that reports success and leaves its own checker failing is the shape this file exists to
  # catch. Two plain long lines: everything here is wrappable, so everything must come out under the
  # limit. No excluded shape in the fixture, because the assertion below measures raw lengths and
  # cannot know about exclusions -- which is the point of measuring them.
  printf '%s\n%s\n' "$(long)" "$(long)" > "${F}"
  run python3 "${WRAP}" --write "${F}"
  [ "${status}" -eq 0 ] || { echo "${output}"; false; }
  [[ "${output}" == *"re-wrapped"* ]] || {
    echo "vacuous: --write never left the already-wrapped branch: ${output}"; false
  }
  # Measure the OUTPUT directly. Asking --check instead makes this tautological: over_limit now
  # defines an offender through wrap_line, so a wrap_line that emits over-limit lines is excused by
  # the very check that is supposed to catch it. Measured -- a mutant wrapping to 140 columns went
  # green against the --check form and red against this one.
  overlong=$(awk 'length > 100 { print NR": "length }' "${F}")
  [ -z "${overlong}" ] || {
    echo "--write emitted lines past the limit:"; echo "${overlong}"; false
  }
}

@test "losing a hard break is REFUSED, not reported as unchanged" {
  # The guard itself, exercised directly: flowed() must distinguish the two, or the test above
  # passes for as long as wrap_line happens to be right and stops covering anything the day it is not.
  run python3 -c "
import sys; sys.path.insert(0, '$(dirname "${WRAP}")')
import wrap_prose
a = wrap_prose.flowed('alpha beta  \ngamma')
b = wrap_prose.flowed('alpha beta\ngamma')
print('SAME' if a == b else 'DIFFERENT')
"
  [ "${status}" -eq 0 ] || { echo "${output}"; false; }
  [[ "${output}" == *"DIFFERENT"* ]] || {
    echo "flowed() cannot see a lost hard break, so the REFUSED branch can never fire"; false
  }
}

@test "an excluded hard-break line is left alone, not reported as work" {
  # The exclusion is deliberate and this pins the consequence rather than hiding it: the line is
  # not wrapped, so it is not offered as something to wrap. The guard below is what keeps the
  # exclusion honest -- if a future change starts wrapping these again and eats the break, flowed()
  # catches it whether or not this list was updated.
  printf '%s  \n' "$(long)" > "${F}"
  run python3 "${WRAP}" --check "${F}"
  [ "${status}" -eq 0 ] || { echo "${output}"; false; }
}

@test "the backslash spelling of a hard break also survives" {
  printf '%s\\\n%s\n' "$(long)" "$(long)" > "${F}"
  run python3 "${WRAP}" --write "${F}"
  [ "${status}" -eq 0 ] || { echo "${output}"; false; }
  [[ "${output}" == *"re-wrapped"* ]] || {
    echo "vacuous: --write never left the already-wrapped branch: ${output}"; false
  }
  grep -q '\\$' "${F}" || { echo "the backslash break was lost:"; sed -n l "${F}" | head -5; false; }
}

@test "a blockquote line is excluded, because wrap_line drops the > from continuations" {
  # Deliberate under-coverage, unlike the table row: a blockquote CAN be wrapped, but `wrap_line`
  # carries only indent and list marker, so continuations fall out of the quote -- and `flowed()`
  # cannot see it, the words being identical. Carrying the prefix instead makes
  # flowed('> A') != flowed('> A' + '> B'), so --write REFUSES on every file with a long quote
  # unless flowed() is weakened, which trades a silent corruption for a blind guard.
  printf '> %s\n' "$(long)" > "${F}"
  run python3 "${WRAP}" --check "${F}"
  [ "${status}" -eq 0 ] || { echo "${output}"; false; }
  run python3 "${WRAP}" --write "${F}"
  [ "${status}" -eq 0 ] || { echo "${output}"; false; }
  [ "$(wc -l < "${F}")" -eq 1 ] || { echo "the quoted line was wrapped:"; cat "${F}"; false; }
}

@test "--over below the limit is refused, not silently answered with a no-op re-wrap" {
  # Offenders are selected at the threshold but wrapped TO LIMIT, so a threshold under LIMIT picks
  # lines the wrap cannot shorten: --write reported "re-wrapped 1 line(s) ... flowed text
  # unchanged" at exit 0 while changing nothing, and --check at the same threshold kept failing.
  # Reachable by walking --over downward during a burn-down and stepping past 100.
  printf '%s\n' "$(long)" > "${F}"
  before=$(md5 -q "${F}" 2>/dev/null || md5sum "${F}" | cut -d' ' -f1)
  run python3 "${WRAP}" --write --over 50 "${F}"
  [ "${status}" -eq 2 ]
  [[ "${output}" != *"re-wrapped"* ]]
  after=$(md5 -q "${F}" 2>/dev/null || md5sum "${F}" | cut -d' ' -f1)
  [ "${before}" = "${after}" ]
}

@test "--over above the limit still selects, so the guard bounds rather than bans" {
  printf '%s\n' "$(python3 -c "print('q '*70)")" > "${F}"
  run python3 "${WRAP}" --check --over 120 "${F}"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"limit 120"* ]]
}

@test "--over with a missing or non-numeric value is a usage error, not a traceback" {
  printf 'short\n' > "${F}"
  run python3 "${WRAP}" --check --over abc "${F}"
  [ "${status}" -eq 2 ]
  [[ "${output}" != *"Traceback"* ]]
}

@test "a line the wrap cannot shorten is not reported, so --write converges on it" {
  # break_long_words=False leaves a single over-long token intact, so a --write could write the
  # file, report "flowed text unchanged" at exit 0, and leave --check failing on the residual --
  # the same shape the --over guard rejects one argument over. Refusing the write would discard
  # the legitimate wraps in the same file.
  printf 'see https://example.com/%s end\n%s\n' "$(python3 -c "print('a'*140)")" "$(long)" > "${F}"
  run python3 "${WRAP}" --write "${F}"
  [ "${status}" -eq 0 ] || { echo "${output}"; false; }
  [[ "${output}" == *"re-wrapped"* ]] || { echo "vacuous: ${output}"; false; }
  run python3 "${WRAP}" --check "${F}"
  [ "${status}" -eq 0 ] || {
    echo "--check rejects the output of --write:"; echo "${output}"; false
  }
  grep -q 'https://example.com/aaa' "${F}" || { echo "the URL was broken up"; false; }
}

# These fixtures are intentionally behavioural. They assert bytes and
# second-pass outcomes, rather than treating an exit status or a classifier name as evidence.
@test "#187 preserves top-level and container-relative indented code while wrapping list prose" {
  cat > "${F}" <<EOF
intro

    top code $(long)

- list prose $(long)

    continuation prose $(long)

        nested code $(long)

1. ordered prose

   - nested prose

       continuation $(long)

           nested ordered code $(long)

following prose $(long)
EOF
  before_code=$(grep -E 'top code|nested code|nested ordered code' "${F}")
  run python3 "${WRAP}" --write "${F}"
  [ "${status}" -eq 0 ] || { echo "${output}"; false; }
  [[ "${output}" == *"re-wrapped"* ]]
  after_code=$(grep -E 'top code|nested code|nested ordered code' "${F}")
  [ "${before_code}" = "${after_code}" ]
  run python3 "${WRAP}" --check "${F}"
  [ "${status}" -eq 0 ] || { echo "${output}"; false; }
}

@test "#187 expands tabs by columns and ends list containers before following prose" {
  printf 'lead\n\n\t%s\n\n- item\n\n\t\t%s\n\noutside %s\n' "$(long)" "$(long)" "$(long)" > "${F}"
  before=$(grep $'^\t' "${F}")
  run python3 "${WRAP}" --write "${F}"
  [ "${status}" -eq 0 ] || { echo "${output}"; false; }
  [ "$(grep $'^\t' "${F}")" = "${before}" ]
  [ "$(grep -v $'^\t' "${F}" | awk 'length > 100 {print}')" = "" ]
}

@test "YAML frontmatter cannot leak fence state into document prose" {
  {
    printf '%s\n' '---' '  ```' '---'
    long
    printf '\n'
  } > "${F}"
  frontmatter=$(head -n 3 "${F}")

  run python3 "${WRAP}" --write "${F}"
  [ "${status}" -eq 0 ] || { echo "${output}"; false; }
  [[ "${output}" == *"re-wrapped"* ]] || { echo "frontmatter hid body prose: ${output}"; false; }
  [ "$(head -n 3 "${F}")" = "${frontmatter}" ]
  run python3 "${WRAP}" --check "${F}"
  [ "${status}" -eq 0 ] || { echo "${output}"; false; }
}

@test "spaced thematic breaks leave following indented code unchanged" {
  for marker in '* * *' '- - -' '_ _ _'; do
    printf '%s\n    literal <review-fixer> %s\n' "${marker}" "$(long)" > "${F}"
    before=$(cat "${F}")
    run python3 "${WRAP}" --write "${F}"
    [ "${status}" -eq 0 ] || { echo "${marker}: ${output}"; false; }
    [ "$(cat "${F}")" = "${before}" ] || { echo "${marker} exposed code:"; cat "${F}"; false; }

    printf -- '- item\n%s\n    literal <review-fixer> %s\n' "${marker}" "$(long)" > "${F}"
    before=$(cat "${F}")
    run python3 "${WRAP}" --write "${F}"
    [ "${status}" -eq 0 ] || { echo "after list ${marker}: ${output}"; false; }
    [ "$(cat "${F}")" = "${before}" ] || {
      echo "${marker} retained a prior list frame:"; cat "${F}"; false
    }
  done
}

@test "a top-level ATX heading ends a prior list before indented code" {
  printf -- '- item\n# Heading\n    literal <review-fixer> %s\n' "$(long)" > "${F}"
  before=$(cat "${F}")
  run python3 "${WRAP}" --write "${F}"
  [ "${status}" -eq 0 ] || { echo "${output}"; false; }
  [ "$(cat "${F}")" = "${before}" ] || { echo "ATX heading retained list:"; cat "${F}"; false; }
}

@test "list-contained ATX headings remain byte-identical" {
  printf -- '- # Heading %s\n' "$(long)" > "${F}"
  before="${BATS_TEST_TMPDIR}/before.md"
  cp "${F}" "${before}"
  run python3 "${WRAP}" --check "${F}"
  [ "${status}" -eq 0 ] || { echo "${output}"; false; }
  for attempt in 1 2; do
    run python3 "${WRAP}" --write "${F}"
    [ "${status}" -eq 0 ] || { echo "write ${attempt}: ${output}"; false; }
    cmp "${before}" "${F}" || { echo "write ${attempt} changed heading:"; cat "${F}"; false; }
  done
}

@test "list items whose first block is indented code remain byte-identical" {
  for marker in '-     ' '1.     '; do
    printf '%s literal <review-fixer> %s\n' "${marker}" "$(long)" > "${F}"
    before=$(cat "${F}")
    run python3 "${WRAP}" --check "${F}"
    [ "${status}" -eq 0 ] || { echo "check ${marker}: ${output}"; false; }
    run python3 "${WRAP}" --write "${F}"
    [ "${status}" -eq 0 ] || { echo "write ${marker}: ${output}"; false; }
    [ "$(cat "${F}")" = "${before}" ] || { echo "${marker} changed:"; cat "${F}"; false; }
  done
}

@test "GFM table rows without leading pipes remain byte-identical" {
  {
    printf '%s\n' 'left | right' '--- | ---'
    printf 'left %s| right\n' "$(long)"
  } > "${F}"
  before=$(cat "${F}")
  run python3 - "${WRAP}" "${F}" <<'PY'
import importlib.util, pathlib, sys
spec = importlib.util.spec_from_file_location("wrap_prose", sys.argv[1])
wp = importlib.util.module_from_spec(spec); spec.loader.exec_module(wp)
assert all(not line.wrappable for line in wp._scan_document(pathlib.Path(sys.argv[2]).read_text()))
PY
  [ "${status}" -eq 0 ] || { echo "${output}"; false; }
  run python3 "${WRAP}" --check "${F}"
  [ "${status}" -eq 0 ] || { echo "${output}"; false; }
  for attempt in 1 2; do
    run python3 "${WRAP}" --write "${F}"
    [ "${status}" -eq 0 ] || { echo "write ${attempt}: ${output}"; false; }
    [ "$(cat "${F}")" = "${before}" ] || { echo "write ${attempt} changed table:"; cat "${F}"; false; }
  done
}

@test "a table closes paragraph state before following type-7 HTML" {
  cat > "${F}" <<EOF
left | right
--- | ---
value | value
<span>
raw html payload $(long)

EOF
  before="${BATS_TEST_TMPDIR}/table-html.before"
  cp "${F}" "${before}"
  run python3 - "${WRAP}" "${F}" <<'PY'
import importlib.util, pathlib, sys
spec = importlib.util.spec_from_file_location("wrap_prose", sys.argv[1])
wp = importlib.util.module_from_spec(spec); spec.loader.exec_module(wp)
scanned = wp._scan_document(pathlib.Path(sys.argv[2]).read_text())
assert scanned[3].kind == "html", scanned[3].kind
assert scanned[4].kind == "html", scanned[4].kind
assert not scanned[4].wrappable
PY
  [ "${status}" -eq 0 ] || { echo "${output}"; false; }
  run python3 "${WRAP}" --write "${F}"
  [ "${status}" -eq 0 ] || { echo "${output}"; false; }
  cmp "${before}" "${F}" || { echo "table-adjacent HTML changed:"; cat "${F}"; false; }
}

@test "a table closes paragraph state before indented code and visible fixer mentions" {
  cat > "${F}" <<EOF
left | right
--- | ---
value | value
    <review-fixer>
    payload $(long)
EOF
  before="${BATS_TEST_TMPDIR}/table-code.before"
  cp "${F}" "${before}"
  run python3 - "${WRAP}" "${FIXER}" "${F}" <<'PY'
import importlib.util, pathlib, sys
wrap_spec = importlib.util.spec_from_file_location("wrap_prose", sys.argv[1])
wp = importlib.util.module_from_spec(wrap_spec); wrap_spec.loader.exec_module(wp)
fixer_spec = importlib.util.spec_from_file_location("fixer_mentions", sys.argv[2])
fm = importlib.util.module_from_spec(fixer_spec); fixer_spec.loader.exec_module(fm)
scanned = wp._scan_document(pathlib.Path(sys.argv[3]).read_text())
assert scanned[3].kind == "indented", scanned[3].kind
assert scanned[4].kind == "indented", scanned[4].kind
assert len(fm.mentions(sys.argv[3])) == 1, fm.mentions(sys.argv[3])
PY
  [ "${status}" -eq 0 ] || { echo "${output}"; false; }
  run python3 "${WRAP}" --write "${F}"
  [ "${status}" -eq 0 ] || { echo "${output}"; false; }
  cmp "${before}" "${F}" || { echo "table-adjacent code changed:"; cat "${F}"; false; }
}

@test "raw openers at relative indent four remain visible indented code" {
  for shape in top-level list-first; do
    case "${shape}" in
      top-level) printf '    <review-fixer>\n    payload %s\n' "$(long)" > "${F}" ;;
      list-first) printf -- '-     <!-- review-fixer -->\n      payload %s\n' "$(long)" > "${F}" ;;
    esac
    before="${BATS_TEST_TMPDIR}/${shape}.before"
    cp "${F}" "${before}"
    run python3 - "${WRAP}" "${FIXER}" "${F}" <<'PY'
import importlib.util, pathlib, sys
wrap_spec = importlib.util.spec_from_file_location("wrap_prose", sys.argv[1])
wp = importlib.util.module_from_spec(wrap_spec); wrap_spec.loader.exec_module(wp)
fixer_spec = importlib.util.spec_from_file_location("fixer_mentions", sys.argv[2])
fm = importlib.util.module_from_spec(fixer_spec); fixer_spec.loader.exec_module(fm)
scanned = wp._scan_document(pathlib.Path(sys.argv[3]).read_text())
assert all(line.kind == "indented" for line in scanned), [line.kind for line in scanned]
assert len(fm.mentions(sys.argv[3])) == 1, fm.mentions(sys.argv[3])
PY
    [ "${status}" -eq 0 ] || { echo "${shape}: ${output}"; false; }
    run python3 "${WRAP}" --write "${F}"
    [ "${status}" -eq 0 ] || { echo "${shape}: ${output}"; false; }
    cmp "${before}" "${F}" || { echo "${shape} code changed:"; cat "${F}"; false; }
  done
}

@test "table detection does not cross list item identities" {
  printf -- '- left %s| right\n- --- | ---\n' "$(long)" > "${F}"
  run python3 "${WRAP}" --write "${F}"
  [ "${status}" -eq 0 ] || { echo "${output}"; false; }
  [[ "${output}" == *"re-wrapped"* ]] || { echo "distinct items became a table: ${output}"; false; }
  [ -z "$(awk 'length > 100 {print}' "${F}")" ] || { cat "${F}"; false; }
}

@test "table detection rejects under-indented lazy list continuations" {
  printf -- '- left %s| right\n--- | ---\nbody | cells\n' "$(long)" > "${F}"
  run python3 "${WRAP}" --write "${F}"
  [ "${status}" -eq 0 ] || { echo "${output}"; false; }
  [[ "${output}" == *"re-wrapped"* ]] || { echo "lazy lines became a table: ${output}"; false; }
  [ -z "$(awk 'length > 100 {print}' "${F}")" ] || { cat "${F}"; false; }
}

@test "a wrap that would generate a backslash hard break is refused repeatedly" {
  { printf 'word %.0s' $(seq 1 18); printf 'token\\ tail\n'; } > "${F}"
  before=$(cat "${F}")
  for attempt in 1 2; do
    run python3 "${WRAP}" --write "${F}"
    [ "${status}" -ne 0 ] || { echo "write ${attempt} accepted a generated hard break"; false; }
    [ "$(cat "${F}")" = "${before}" ] || { echo "write ${attempt} changed bytes:"; cat "${F}"; false; }
  done
}

@test "wrap refuses candidates that create contextual Markdown blocks" {
  for shape in table thematic; do
    case "${shape}" in
      table) { printf 'left '; printf 'word %.0s' $(seq 1 17); printf '| right --- | ---\n'; } > "${F}" ;;
      thematic) printf '%s\n' "--- $(python3 -c "print('x' * 140)")" > "${F}" ;;
    esac
    before="${BATS_TEST_TMPDIR}/${shape}.before"
    cp "${F}" "${before}"
    for attempt in 1 2; do
      run python3 "${WRAP}" --write "${F}"
      [ "${status}" -ne 0 ] || { echo "${shape} write ${attempt} changed block structure"; false; }
      cmp "${before}" "${F}" || { echo "${shape} write ${attempt} changed bytes:"; cat "${F}"; false; }
    done
  done
}

@test "type-7 attribute grammar distinguishes prose from protected raw HTML" {
  for invalid in '<Comp {...props}>' '<span 1abc>'; do
    printf '%s\nordinary prose %s\n' "${invalid}" "$(long)" > "${F}"
    run python3 "${WRAP}" --write "${F}"
    [ "${status}" -eq 0 ] || { echo "${invalid}: ${output}"; false; }
    [[ "${output}" == *"re-wrapped"* ]] || {
      echo "invalid tag stayed protected: ${invalid}: ${output}"; false
    }
    [ -z "$(awk 'length > 100 {print}' "${F}")" ] || { cat "${F}"; false; }
  done

  printf '%s\nraw html payload %s\n' '<span class="x">' "$(long)" > "${F}"
  before="${BATS_TEST_TMPDIR}/valid-type7.before"
  cp "${F}" "${before}"
  run python3 "${WRAP}" --write "${F}"
  [ "${status}" -eq 0 ] || { echo "${output}"; false; }
  cmp "${before}" "${F}" || { echo "valid type-7 HTML changed:"; cat "${F}"; false; }
}

@test "#189 terminated comments and type-6 HTML cannot hide following prose behind a fence" {
  for shape in comment type6; do
    if [ "${shape}" = comment ]; then
      printf '<!--\n```\n-->\n%s\n' "$(long)" > "${F}"
    else
      printf '<div>\n```\n</div>\n\n%s\n' "$(long)" > "${F}"
    fi
    run python3 "${WRAP}" --write "${F}"
    [ "${status}" -eq 0 ] || { echo "${shape}: ${output}"; false; }
    [[ "${output}" == *"re-wrapped"* ]] || { echo "${shape} stayed hidden: ${output}"; false; }
    [ -z "$(awk 'length > 100 {print}' "${F}")" ] || { cat "${F}"; false; }
  done
}

@test "#189 ignores fences inside every raw HTML lifetime, including nested containers" {
  cat > "${F}" <<EOF
<!--
\`\`\`
-->
after comment $(long)

<div>
\`\`\`
</div>

after type6 $(long)

<pre>raw

\`\`\`
</pre>
after type1 $(long)

<?pi
\`\`\`
?>
after type3 $(long)

<!ENTITY raw
\`\`\`
>
after type4 $(long)

<![CDATA[
\`\`\`
]]>
after type5 $(long)

<span data-x="y">
\`\`\`

after type7 $(long)

- item
  <!--
  \`\`\`
  -->
  nested after comment $(long)
EOF
  run python3 "${WRAP}" --write "${F}"
  [ "${status}" -eq 0 ] || { echo "${output}"; false; }
  [[ "${output}" == *"re-wrapped"* ]]
  run python3 "${WRAP}" --check "${F}"
  [ "${status}" -eq 0 ] || { echo "${output}"; false; }
}

@test "recovery: raw blocks end when their quote or list container exits" {
  for shape in quote-comment list-comment quote-pre quote-div; do
    case "${shape}" in
      quote-comment) printf '> <!--\n%s\n' "$(long)" > "${F}" ;;
      list-comment) printf -- '- <!--\n%s\n' "$(long)" > "${F}" ;;
      quote-pre) printf '> <pre>raw\n%s\n' "$(long)" > "${F}" ;;
      quote-div) printf '> <div>\n%s\n' "$(long)" > "${F}" ;;
    esac
    run python3 "${WRAP}" --write "${F}"
    [ "${status}" -eq 0 ] || { echo "${shape}: ${output}"; false; }
    [[ "${output}" == *"re-wrapped"* ]] || { echo "${shape} leaked: ${output}"; false; }
    [ -z "$(awk 'length > 100 {print}' "${F}")" ] || { cat "${F}"; false; }
  done
}

@test "recovery: unterminated raw blocks still hold to EOF inside their opening container" {
  for shape in quote-comment list-comment quote-pre quote-div; do
    case "${shape}" in
      quote-comment) printf '> <!--\n> %s\n' "$(long)" > "${F}" ;;
      list-comment) printf -- '- <!--\n  %s\n' "$(long)" > "${F}" ;;
      quote-pre) printf '> <pre>raw\n> %s\n' "$(long)" > "${F}" ;;
      quote-div) printf '> <div>\n> %s\n' "$(long)" > "${F}" ;;
    esac
    before=$(cat "${F}")
    run python3 "${WRAP}" --write "${F}"
    [ "${status}" -eq 0 ] || { echo "${shape}: ${output}"; false; }
    [ "$(cat "${F}")" = "${before}" ] || { echo "${shape} stopped early"; false; }
  done

  run python3 - "${WRAP}" <<'PY'
import importlib.util, sys
spec = importlib.util.spec_from_file_location("wrap_prose", sys.argv[1])
wp = importlib.util.module_from_spec(spec); spec.loader.exec_module(wp)
for source in (
    "<!--\n> marker is raw content\nouter-looking content",
    "- <!--\n  > marker is raw content\n  list content",
    "> <!--\n>> deeper marker is raw content\n> quote content",
):
    kinds = [line.kind for line in wp.blocks.scan(source)]
    assert all(kind == "comment" for kind in kinds), (source, kinds)
PY
  [ "${status}" -eq 0 ] || { echo "${output}"; false; }
}

@test "#189 unterminated comment and token-ended HTML hold to EOF" {
  for opener in '<!--' '<pre>raw' '<?pi' '<!ENTITY raw' '<![CDATA['; do
    printf '%s\n```\n%s\n' "${opener}" "$(long)" > "${F}"
    before=$(cat "${F}")
    run python3 "${WRAP}" --write "${F}"
    [ "${status}" -eq 0 ] || { echo "${opener}: ${output}"; false; }
    [ "$(cat "${F}")" = "${before}" ] || { echo "unterminated ${opener} was changed"; false; }
  done
}

@test "#190 refuses every continuation that would open a Markdown block" {
  run python3 - "${WRAP}" <<'PY'
import importlib.util, sys
spec = importlib.util.spec_from_file_location("wrap_prose", sys.argv[1])
wp = importlib.util.module_from_spec(spec); spec.loader.exec_module(wp)
prefix = "word " * 20
openers = [
    "```lang", "<!-- comment", "<div>", "</div>", "<?pi", "<!ENTITY x",
    "<![CDATA[", "<span>", "# heading", "> quote", "| a | b |", "- item", "1. item",
    "---", "===", "[id]: target",
]
for marker in openers:
    source = prefix + marker
    candidate = wp.rewrap(source)
    assert candidate == source, (marker, candidate)
# Indented code and first-document-position YAML are context-sensitive direct controls.
assert wp.blocks.continuation_opener("    indented")
assert wp.blocks.continuation_opener("---", first_document=True)
# Nearby escaped/non-opening spellings remain ordinary prose and therefore do wrap.
for marker in (r"\# heading", r"\> quote", r"\- item", r"\<!-- comment", "-- not-rule", "[id] target"):
    source = prefix + marker
    assert wp.rewrap(source) != source, marker
PY
  [ "${status}" -eq 0 ] || { echo "${output}"; false; }
}

@test "#190 two writes converge and preserve fenced and indented code bytes" {
  cat > "${F}" <<EOF
$(printf 'lead %.0s' $(seq 1 20)) \`\`\`
fenced payload $(long)
\`\`\`

    indented payload $(long)

safe prose $(long)
EOF
  original=$(cat "${F}")
  run python3 "${WRAP}" --write "${F}"
  [ "${status}" -ne 0 ] || { echo "unsafe continuation was accepted: ${output}"; false; }
  [ "$(cat "${F}")" = "${original}" ]
  first=$(cat "${F}")
  run python3 "${WRAP}" --write "${F}"
  [ "${status}" -ne 0 ]
  [ "$(cat "${F}")" = "${first}" ]
}

@test "#190 preflights all files and refuses atomically" {
  A="${BATS_TEST_TMPDIR}/safe.md"; B="${BATS_TEST_TMPDIR}/unsafe.md"
  printf '%s\n' "$(long)" > "${A}"
  printf '%s ``` tail\n%s\n```\n' "$(printf 'lead %.0s' $(seq 1 20))" "$(long)" > "${B}"
  before_a=$(cat "${A}"); before_b=$(cat "${B}")
  run python3 "${WRAP}" --write "${A}" "${B}"
  [ "${status}" -ne 0 ] || { echo "atomic refusal did not fire: ${output}"; false; }
  [ "$(cat "${A}")" = "${before_a}" ]
  [ "$(cat "${B}")" = "${before_b}" ]
}

# agent_wrap_gate <repo-root> <ceilings> -- every agents/*.md is listed, and its wrap_prose.py
# --check count equals its ceiling: a rise fails, and so does an unrecorded fall. A checker error
# fails too. An uncaught exception also exits 1, so a count is read only from exit 0 with no
# output, or exit 1 with empty stderr and nothing but offender lines on stdout.
agent_wrap_gate() {
  local root="$1" ceilings="$2" file count ceiling listed out rc clean status=0
  local err="${BATS_TEST_TMPDIR}/agent-wrap.err"
  listed=$(grep -v '^#' "${ceilings}" | cut -f1 | sort)
  [ "${listed}" = "$(cd "${root}" && printf '%s\n' plugins/copilot-tools/agents/*.md | sort)" ] || {
    echo "ceilings do not list exactly plugins/copilot-tools/agents/*.md"; return 1
  }
  while IFS=$'\t' read -r file ceiling; do
    out=$(python3 "${WRAP}" --check "${root}/${file}" 2>"${err}") && rc=0 || rc=$?
    count=$(printf '%s' "${out}" | grep -c ': prose line of ' || true)
    clean=false
    if [ ! -s "${err}" ]; then
      if [ "${rc}" -eq 0 ] && [ -z "${out}" ]; then clean=true; fi
      if [ "${rc}" -eq 1 ] && [ "${count}" -gt 0 ] \
         && [ "${count}" -eq "$(printf '%s\n' "${out}" | wc -l | tr -d ' ')" ]; then clean=true; fi
    fi
    if [ "${clean}" != true ]; then
      echo "${file}: wrap_prose.py --check failed (rc ${rc})"; cat "${err}"; status=1; continue
    fi
    [ "${count}" -eq "${ceiling}" ] || {
      echo "${file}: ${count} over-limit lines, ceiling ${ceiling}"; status=1
    }
  done < <(grep -v '^#' "${ceilings}")
  return "${status}"
}

@test "agent docs hold their over-limit prose line counts with no slack" {
  root="${BATS_TEST_DIRNAME}/../../../../../.."
  run agent_wrap_gate "${root}" "${BATS_TEST_DIRNAME}/fixtures/agent_wrap.ceilings"
  [ "${status}" -eq 0 ] || { echo "${output}"; false; }

  # One added over-limit prose line in a zero-ceiling doc fails the gate.
  scratch="${BATS_TEST_TMPDIR}/repo"
  mkdir -p "${scratch}/plugins/copilot-tools"
  cp -R "${root}/plugins/copilot-tools/agents" "${scratch}/plugins/copilot-tools/"
  long >> "${scratch}/plugins/copilot-tools/agents/loop-summarizer.md"
  run agent_wrap_gate "${scratch}" "${BATS_TEST_DIRNAME}/fixtures/agent_wrap.ceilings"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"loop-summarizer.md: 1 over-limit lines, ceiling 0"* ]] || {
    echo "${output}"; false
  }

  # A checker that crashes on a zero-ceiling doc prints no offenders; that must not read as 0.
  rm "${scratch}/plugins/copilot-tools/agents/loop-summarizer.md"
  mkdir "${scratch}/plugins/copilot-tools/agents/loop-summarizer.md"
  run agent_wrap_gate "${scratch}" "${BATS_TEST_DIRNAME}/fixtures/agent_wrap.ceilings"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"loop-summarizer.md: wrap_prose.py --check failed"* ]] || {
    echo "${output}"; false
  }
}
