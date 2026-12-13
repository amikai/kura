#!/usr/bin/env bats
# Static contract check guarding the dead-negation rule: no `.bats` file in this suite may contain a
# bare `!`-negated command, at any position from its first `@test` line onward. (Scanning starts at
# that line and does not stop at a block's closing brace -- see `offenders`, which explains why that
# is the safe direction.)
#
# A rule on "not the last line" needs successive predicates to decide which negations sit in a
# status-consumed position, each correct about another shape and wrong about a new one. The
# position question is about the shell's parse tree; this gate does not ask it. Write `refute
# <command>` or an `if <command>; then echo ...; false; fi` pair, or annotate the line with `#
# dead-negation-ok: <reason>`.
#
# Why static rather than behavioural: the bug this guards against is precisely a test that reports
# `ok` regardless of whether the thing it forbids happened -- there is no runtime signal to assert
# on, because the whole point of the defect is that nothing downstream ever looks at the negated
# command's status. Reading the `.bats` files as text is the only way to catch the shape before
# someone writes a ninth one.
#
# Fixture bodies below build their own literal `@test` line through `printf '%s ...' "${at_test}"`
# rather than writing it inside a heredoc directly. bats-preprocess (which turns every `.bats` file
# into a runnable script, including THIS one) rewrites any physical line matching `@test "..." {`
# wherever it appears in the raw file text -- it has no idea what a heredoc is, so a fixture written
# as a plain `<<'EOF' ... @test "..." { ... EOF` block gets its own `@test` line silently rewritten
# by bats before this file's tests ever run, corrupting the fixture the tests below depend on. No
# such line ever starts with the literal five characters `@test` in this file's own text.

LIB_DIR="${BATS_TEST_DIRNAME}/lib"
DETECT="${LIB_DIR}/no_dead_mid_test_negation.py"
TEST_DIR="${BATS_TEST_DIRNAME}"
at_test="@test"

@test "no .bats file in this suite has a bare mid-test negation (issue #110)" {
  run python3 "${DETECT}" "${TEST_DIR}"
  [ "${status}" -eq 0 ]
  [ -z "${output}" ]
}

@test "the detector flags the bug's own reproduction (verified by construction)" {
  # Prove a deliberately reintroduced bare `!` is reported, in an isolated fixture directory so
  # this test never touches the real suite.
  fixture="${BATS_TEST_TMPDIR}/reintroduced"
  mkdir -p "${fixture}"
  {
    printf '#!/usr/bin/env bats\n'
    printf '%s "a dead mid-test negation, exactly issue #110'"'"'s shape" {\n' "${at_test}"
    printf '  ! grep -q "T_HUMAN" "${mutation_log}"\n'
    printf '  echo "reports ok even when T_HUMAN is present"\n'
    printf '}\n'
  } > "${fixture}/regressed.bats"
  run python3 "${DETECT}" "${fixture}"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"regressed.bats:3"* ]]
}

@test "a negation on the LAST line is flagged too, which is the rule change" {
  # A last-line negation is often live -- but `! g; echo x`, `! g && echo ok` and
  # `for …; do ! g; done &` all sit on a last line too, and only the first of those three is dead.
  # The gate does not sort them; the author says which, with `refute` or an annotation.
  fixture="${BATS_TEST_TMPDIR}/lastline"
  mkdir -p "${fixture}"
  {
    printf '#!/usr/bin/env bats\n'
    printf '%s "a negation on the last line" {\n' "${at_test}"
    printf '  echo "setup"\n'
    printf '  ! grep -q "T_HUMAN" "${mutation_log}"\n'
    printf '}\n'
  } > "${fixture}/last.bats"
  run python3 "${DETECT}" "${fixture}"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"last.bats:4"* ]]
}

@test "an opt-out WITH a reason silences the line, on the line or the one above" {
  fixture="${BATS_TEST_TMPDIR}/optout"
  mkdir -p "${fixture}"
  {
    printf '#!/usr/bin/env bats\n'
    printf '%s "annotated on the same line" {\n' "${at_test}"
    printf '  echo "setup"\n'
    printf '  ! grep -q "T_HUMAN" "${mutation_log}"  # dead-negation-ok: last command, status judged\n'
    printf '}\n'
    printf '%s "annotated on the line above" {\n' "${at_test}"
    printf '  echo "setup"\n'
    printf '  # dead-negation-ok: last command, status judged\n'
    printf '  ! grep -q "T_HUMAN" "${mutation_log}"\n'
    printf '}\n'
  } > "${fixture}/ok.bats"
  run python3 "${DETECT}" "${fixture}"
  [ "${status}" -eq 0 ]
  [ -z "${output}" ]
}

@test "an opt-out with NO reason does not silence, and the message says why" {
  # A bare marker is the shape that turns an annotation back into a silent pass. It has to be
  # refused, and refused legibly, or the opt-out becomes the hole the predicate versions were.
  fixture="${BATS_TEST_TMPDIR}/bare-marker"
  mkdir -p "${fixture}"
  {
    printf '#!/usr/bin/env bats\n'
    printf '%s "marker with no reason" {\n' "${at_test}"
    printf '  echo "setup"\n'
    printf '  ! grep -q "T_HUMAN" "${mutation_log}"  # dead-negation-ok\n'
    printf '}\n'
  } > "${fixture}/bare.bats"
  run python3 "${DETECT}" "${fixture}"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"bare.bats:4"* ]]
  [[ "${output}" == *"carries no reason"* ]]
}

@test "the sanctioned idioms are not flagged" {
  # `refute` and the if/false pair are what the rule asks for, so neither may trip it -- otherwise
  # the gate forbids its own remedy.
  fixture="${BATS_TEST_TMPDIR}/idioms"
  mkdir -p "${fixture}"
  {
    printf '#!/usr/bin/env bats\n'
    printf '%s "refute" {\n' "${at_test}"
    printf '  refute grep -q "T_HUMAN" "${mutation_log}"\n'
    printf '  echo "still checked"\n'
    printf '}\n'
    printf '%s "if/false pair" {\n' "${at_test}"
    printf '  if grep -q "T_HUMAN" "${mutation_log}"%s then echo "found"%s false%s fi\n' ";" ";" ";"
    printf '  echo "still checked"\n'
    printf '}\n'
  } > "${fixture}/idioms.bats"
  run python3 "${DETECT}" "${fixture}"
  [ "${status}" -eq 0 ]
  [ -z "${output}" ]
}

@test "the detector does not flag a heredoc body line that happens to start with !" {
  fixture="${BATS_TEST_TMPDIR}/heredoc"
  mkdir -p "${fixture}"
  {
    printf '#!/usr/bin/env bats\n'
    printf '%s "a stub script body is not code this repo'"'"'s set -e watches" {\n' "${at_test}"
    printf '  cat > "${STUB_BIN}/gh" <<EOF\n'
    printf '!/usr/bin/env bash\n'
    printf 'echo hi\n'
    printf 'EOF\n'
    printf '  chmod +x "${STUB_BIN}/gh"\n'
    printf '}\n'
  } > "${fixture}/ok.bats"
  run python3 "${DETECT}" "${fixture}"
  [ "${status}" -eq 0 ]
  [ -z "${output}" ]
}

@test "a here-string is not a heredoc opener, and does not blank the rest of the file" {
  # Without its lookbehind, HEREDOC_START matches from the SECOND `<` of `<<<WORD`, so
  # strip_heredocs reads a here-string as a heredoc opener and blanks every line to the next line
  # equal to the operand -- usually the rest of the file, and with it every negation below: exit 0,
  # nothing reported. A single-word operand, bare or quoted, matches the `(['"]?)(\w+)\1` part;
  # this fixture uses the bare form.
  fixture="${BATS_TEST_TMPDIR}/here-string"
  mkdir -p "${fixture}"
  {
    printf '#!/usr/bin/env bats\n'
    printf '%s "a here-string above a bare negation" {\n' "${at_test}"
    printf '  grep -q x %sEOF\n' "<<<"
    printf '  ! grep -q "T_HUMAN" "${log}"\n'
    printf '  echo "tail"\n'
    printf '}\n'
  } > "${fixture}/hs.bats"
  run python3 "${DETECT}" "${fixture}"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"hs.bats:4"* ]]
}

@test "a quoted << inside a string is not a heredoc opener" {
  # `echo "<<EOF"` mentions a heredoc inside a string without opening one. The lookbehind cannot
  # reject it, since that `<<` is a genuine `<<`. HEREDOC_START's quote backreference rejects it,
  # and so, independently, does the shell-visible `heredoc_view` check in strip_heredocs, so the
  # file is not blanked and the bare `!` below is reported.
  fixture="${BATS_TEST_TMPDIR}/quoted-heredoc"
  mkdir -p "${fixture}"
  {
    printf '#!/usr/bin/env bats\n'
    printf '%s "a quoted << above a bare negation" {\n' "${at_test}"
    printf '  echo "%sEOF"\n' "<<"
    printf '  ! grep -q "T_HUMAN" "${log}"\n'
    printf '  echo "tail"\n'
    printf '}\n'
  } > "${fixture}/quoted.bats"
  run python3 "${DETECT}" "${fixture}"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"quoted.bats:4"* ]]
}

@test "a << inside a comment is not a heredoc opener, inline or on its own line" {
  # A `<<WORD` in a shell comment is not an opener. Read as one, it would blank the file from there
  # and hide the bare `!` below, in the comment-only shape and in the inline shape.
  #
  # The inline shape is pinned too because skipping comment-only lines would not handle it. The
  # comment-stripped search in strip_heredocs (`_code_comment_state`) and its `heredoc_view` check,
  # which rejects a `<<` that is not shell syntax, each reject a commented `<<WORD` on their own.
  fixture="${BATS_TEST_TMPDIR}/comment-heredoc"
  mkdir -p "${fixture}"
  {
    printf '#!/usr/bin/env bats\n'
    printf '%s "a comment-only << above a bare negation" {\n' "${at_test}"
    printf '  # %sEOF\n' "<<"
    printf '  ! grep -q "T_HUMAN" "${log}"\n'
    printf '  echo "tail"\n'
    printf '}\n'
  } > "${fixture}/only.bats"
  {
    printf '#!/usr/bin/env bats\n'
    printf '%s "an inline trailing-comment << above a bare negation" {\n' "${at_test}"
    printf '  run something   # see %sEOF\n' "<<"
    printf '  ! grep -q "T_HUMAN" "${log}"\n'
    printf '  echo "tail"\n'
    printf '}\n'
  } > "${fixture}/inline.bats"
  run python3 "${DETECT}" "${fixture}"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"only.bats:4"* ]]
  [[ "${output}" == *"inline.bats:4"* ]]
}

@test "the command-starters the pattern could not see are seen now" {
  # Dropping the position exemption does not widen what the pattern can SEE, so each token must be
  # in the pattern: without it the exit is 0 with nothing reported.
  #
  # EVERY starter token comes from an argument. Written literally, this file's own text would carry
  # `{ !`, `) !`, `else !`, `elif !`, `while !` and `until !`, and the detector -- which reads .bats as
  # text, with no notion that this one generates fixtures -- would flag its own contract file.
  fixture="${BATS_TEST_TMPDIR}/starters"
  mkdir -p "${fixture}"
  {
    printf '#!/usr/bin/env bats\n'
    printf '%s "starters" {\n' "${at_test}"
    printf '  %s ! grep -q A "${log}"%s %s\n' "{" ";" "}"
    printf '  case x in\n'
    printf '    x%s ! grep -q B "${log}" %s%s\n' ")" ";" ";"
    printf '  esac\n'
    printf '  if false%s then echo a%s %s ! grep -q C "${log}"%s fi\n' ";" ";" "else" ";"
    printf '  if false%s then echo a%s %s ! grep -q D "${log}"%s then echo b%s fi\n' ";" ";" "elif" ";" ";"
    printf '  %s ! grep -q E "${log}"%s do break%s done\n' "while" ";" ";"
    printf '  %s ! grep -q F "${log}"%s do break%s done\n' "until" ";" ";"
    printf '  echo tail\n'
    printf '}\n'
  } > "${fixture}/starters.bats"
  run python3 "${DETECT}" "${fixture}"
  [ "${status}" -eq 1 ]
  for n in 3 5 7 8 9 10; do
    [[ "${output}" == *"starters.bats:${n}"* ]] || { echo "line ${n} not reported: ${output}"; false; }
  done
}

@test "the opt-out has to be a real comment, and cannot bleed onto the next line" {
  # The annotation itself must not open holes: a marker inside a string must not silence the line
  # below it, and an INLINE reason written for one negation must not silence a different,
  # unannotated negation on the next line. An opt-out that can be tripped by accident is a silent
  # pass.
  fixture="${BATS_TEST_TMPDIR}/optout-sound"
  mkdir -p "${fixture}"
  {
    printf '#!/usr/bin/env bats\n'
    printf '%s "marker in a string does not silence" {\n' "${at_test}"
    printf '  echo "# dead-negation-ok: not a real annotation"\n'
    printf '  ! grep -q A "${log}"\n'
    printf '}\n'
    printf '%s "an inline reason does not bleed downward" {\n' "${at_test}"
    printf '  ! grep -q B "${log}"  # dead-negation-ok: a real reason for THIS line\n'
    printf '  ! grep -q C "${log}"\n'
    printf '}\n'
  } > "${fixture}/sound.bats"
  run python3 "${DETECT}" "${fixture}"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"sound.bats:4"* ]]
  [[ "${output}" == *"sound.bats:8"* ]]
  # The annotated line itself stays silenced.
  [[ "${output}" != *"sound.bats:7"* ]] || { echo "${output}"; false; }
}

@test "a quoted brace spanning lines does not truncate the block" {
  # A `}` inside a multi-line single-quoted string reads as syntax to a per-line brace count, drives
  # the depth to 0, and leaves everything below it unscanned. Braces are not consulted at all; the
  # block runs to the next `@test` line, so a quoted brace is just text.
  fixture="${BATS_TEST_TMPDIR}/multiline-quote"
  mkdir -p "${fixture}"
  {
    printf '#!/usr/bin/env bats\n'
    printf '%s "a brace inside a multi-line string" {\n' "${at_test}"
    printf "  run bash -c '\n"
    printf '  echo }\n'
    printf "'\n"
    printf '  ! grep -q A "${log}"\n'
    printf '  echo tail\n'
    printf '}\n'
  } > "${fixture}/mq.bats"
  run python3 "${DETECT}" "${fixture}"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"mq.bats:6"* ]]
}

@test "the opener reader recognizes real comments after ordinary shell metacharacters" {
  # Bash's word-start rule is wider than whitespace-or-start, and wider than `;&|(`: each subset
  # misses a shape here (`run x;# see <<EOF`, `(run x)# see <<EOF`, `run x >#f`). Fixtures built
  # FROM the predicate's own tuple prove nothing: a loop over the constant asserts only that the
  # module agrees with itself, and it stays green with a bogus `@` in the tuple.
  #
  # So the expectations here are hand-written per shape from what bash actually does, and they stay
  # correct if the constant changes. Verified on GNU bash 5.3.15: `echo a;# x`, `(echo a)# x`,
  # `echo a &# x` and `echo a |# x` all comment out the rest; `echo hi >#zzz` is a syntax error and
  # creates no file `#zzz`, because `#zzz` is a comment and the redirect loses its target.
  #
  # These hand-written expectations pin ordinary command separators. Word-form closing syntax is
  # covered separately because its `)` preserves the containing word instead of starting a comment.
  for tok in ';' '&' '|' '(' ')' '<' '>'; do
    fixture="${BATS_TEST_TMPDIR}/meta-${RANDOM}${RANDOM}"
    mkdir -p "${fixture}"
    {
      printf '#!/usr/bin/env bats\n'
      printf '%s "metacharacter then comment" {\n' "${at_test}"
      printf '  run something%s%s see <<EOF\n' "${tok}" '#'
      printf '  ! grep -q A "${log}"\n'
      printf '  echo tail\n'
      printf '}\n'
    } > "${fixture}/m.bats"
    run python3 "${DETECT}" "${fixture}"
    # One fixture per token, so a partial regression names the token it broke on. Asserted with
    # plain `[`, not bats-support's `fail`: this suite loads no bats-support, so a `|| fail ...` arm
    # exits 127 with "command not found" and the diagnostic it promises never prints.
    echo "token=${tok} status=${status} output=${output}"
    [ "${status}" -eq 1 ]
    [[ "${output}" == *"m.bats:4"* ]]
  done
}

@test "the marker reader takes the narrow rule, so an expansion's ')' cannot fake an opt-out" {
  # Adding `)` to a set shared with the opener reader would silence a real dead negation: bash's
  # metacharacter rule says UNQUOTED metacharacter, and the `)` closing `$( )`, `<( )`, `$(( ))`,
  # `x=(a b)` or an extglob is part of a word, not a separator. In bash,
  # `set -- $(echo a)# x; echo "argc=$# argv=[$*]"` prints
  # `argc=2 argv=[a# x]` -- `a#` is one word, so bash reads no comment.
  # Applying the heredoc reader's shell-comment decisions to the marker reader would invent opt-outs
  # Bash never sees. The marker's error directions remain asymmetric: missing a valid opt-out reports,
  # while inventing one hides a finding. Its whitespace/start-only policy therefore stays separate.
  for expr in '$(echo f)' '<(echo f)' '$((1+1))'; do
    fixture="${BATS_TEST_TMPDIR}/expr-${RANDOM}${RANDOM}"
    mkdir -p "${fixture}"
    {
      printf '#!/usr/bin/env bats\n'
      printf '%s "expansion then glued marker" {\n' "${at_test}"
      printf '  echo setup\n'
      printf '  ! grep -q A %s%s dead-negation-ok: bash reads no comment here\n' "${expr}" '#'
      printf '  echo tail\n'
      printf '}\n'
    } > "${fixture}/e.bats"
    run python3 "${DETECT}" "${fixture}"
    echo "expr=${expr} status=${status} output=${output}"
    [ "${status}" -eq 1 ]
    [[ "${output}" == *"e.bats:4"* ]]
  done
}

@test "an opt-out glued to the end of a word is not an opt-out, because bash sees no comment" {
  # The marker reader must not treat ANY unquoted `#` as a comment start: otherwise
  # `"${log}"file# dead-negation-ok: reason` silences the negation above it while bash reads the
  # whole thing as one word and no comment at all. One shared predicate cannot serve both readers:
  # the opener reader needs metacharacters ADDED, this reader needs the glued case REMOVED, and a
  # shared set reopens the glued case on `$(echo f)#`. The command-starter and narrow marker-reader
  # behaviors are pinned by their dedicated tests, not by this one; this test pins the plain-word
  # glued shape. The spaced form still opts out.
  fixture="${BATS_TEST_TMPDIR}/glued"
  mkdir -p "${fixture}"
  {
    printf '#!/usr/bin/env bats\n'
    printf '%s "glued marker" {\n' "${at_test}"
    printf '  echo setup\n'
    printf '  ! grep -q A "${log}"file%s dead-negation-ok: not a comment\n' '#'
    printf '  echo tail\n'
    printf '}\n'
  } > "${fixture}/glued.bats"
  run python3 "${DETECT}" "${fixture}"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"glued.bats:4"* ]]

  {
    printf '#!/usr/bin/env bats\n'
    printf '%s "spaced marker" {\n' "${at_test}"
    printf '  echo setup\n'
    printf '  ! grep -q A "${log}" %s dead-negation-ok: a real reason\n' '#'
    printf '  echo tail\n'
    printf '}\n'
  } > "${fixture}/glued.bats"
  run python3 "${DETECT}" "${fixture}"
  [ "${status}" -eq 0 ]
}

@test "word-form closers keep glued hashes literal so real heredocs remain visible" {
  for expr in \
    '$(echo /dev/null)' \
    '<(cmd)' \
    '>(cmd)' \
    '$((1+1))' \
    'x=(a b)' \
    'indexed=([0]=v)' \
    'assoc=([key]=v)' \
    'items+=(a)' \
    'items=(case x in y)' \
    '@(a|#b)' \
    '@([\)])' \
    '@([)' \
    '@([[:alpha:]])' \
    '@(a|+(b|#c))'
  do
    fixture="${BATS_TEST_TMPDIR}/word-form-${RANDOM}${RANDOM}"
    mkdir -p "${fixture}"
    {
      printf '#!/usr/bin/env bats\n'
      printf '%s "word form before a real heredoc" {\n' "${at_test}"
      printf '  cat %s%szz <<EOF\n' "${expr}" '#'
      printf "cat <<'INNER'\n"
      printf 'EOF\n'
      printf '  ! grep -q A "${log}"\n'
      printf '  echo tail\n'
      printf '}\n'
    } > "${fixture}/word.bats"
    run python3 "${DETECT}" "${fixture}"
    echo "expr=${expr} status=${status} output=${output}"
    [ "${status}" -eq 1 ]
    [[ "${output}" == *"word.bats:6"* ]]
  done
}

@test "nested command comments are real while nested glued hashes and outer continuity stay literal" {
  run python3 - "${DETECT}" <<'PY'
import importlib.util
import sys

spec = importlib.util.spec_from_file_location("detector", sys.argv[1])
module = importlib.util.module_from_spec(spec)
spec.loader.exec_module(module)

real_comments = [
    "echo $(echo ok; # fake <<EOF",
    'echo "$(echo ok; # fake <<EOF',
    "echo <(cmd | # fake <<EOF",
    "echo >(cmd && # fake <<EOF",
    "echo `cmd; # fake <<EOF",
    "array=(a # fake <<EOF",
    "echo ${value:-$(echo ok; # fake <<EOF",
    "echo $((1 + $(echo ok; # fake <<EOF",
    "echo @($(echo ok; # fake <<EOF)",
    "echo ${value:-`echo ok; # fake <<EOF",
    "echo ${value:-<(echo ok; # fake <<EOF",
    "((1))# fake <<EOF",
]
for line in real_comments:
    code = module._code_of(line)
    assert "<<EOF" not in code, (line, code)

literal_hashes = [
    "echo $(echo word#literal)#outer <<EOF",
    "echo <(echo word#literal)#outer <<EOF",
    "echo >(echo word#literal)#outer <<EOF",
    "echo `echo word#literal`#outer <<EOF",
    "array=(word#literal)#outer <<EOF",
    "echo $((16#ff))#outer <<EOF",
    "echo ${value#pattern}#outer <<EOF",
    "echo ${value##pattern}#outer <<EOF",
    "echo '@(a|#b)'#outer <<EOF",
    "echo \"quoted # text\"#outer <<EOF",
    "echo $'ansi # text'#outer <<EOF",
    "echo @(a|#b)#outer <<EOF",
    "echo @(a|+(b|#c))#outer <<EOF",
    "cat $(case x in x) echo ok;; esac)#zz <<EOF",
    "echo $(printf %s case x in y)#zz <<EOF",
    "echo $(case x in [)]) echo ok;; esac)#zz <<EOF",
    "echo $(case x in []\\)]) echo ok;; esac)#zz <<EOF",
    "echo $(case x in [\\]]) echo ok;; esac)#zz <<EOF",
    "echo $(if true; then case x in x) echo ok;; esac; fi)#zz <<EOF",
    "echo $(! case x in x) echo ok;; esac)#zz <<EOF",
    "echo $(time case x in x) echo ok;; esac)#zz <<EOF",
    "echo $(time -p case x in x) echo ok;; esac)#zz <<EOF",
    "echo $(time -- case x in x) echo ok;; esac)#zz <<EOF",
    "!#zz <<EOF",
    "echo $(-p case x in y)#zz <<EOF",
    "cat $( [[ '#b' =~ ^(a|#b)$ ]]; echo /dev/null )#zz <<EOF",
    "cat $( [[ '#b' == @(a|#b) ]]; echo /dev/null )#zz <<EOF",
    "cat $( [[ '#b' == !(a|#b) ]]; echo /dev/null )#zz <<EOF",
    ": $( [[ x =~ ^(x]]#b)$ ]]; echo ok )#zz <<EOF",
    ": $( [[ ']]' =~ ^(]])$ ]]; echo ok )#zz <<EOF",
    ": $( [[ x =~ x && ']]' =~ ^(]])$ ]]; echo ok )#zz <<EOF",
    "cat $(coproc case x in x) echo ok;; esac)#zz <<EOF",
    "cat $(coproc worker case x in x) echo ok;; esac)#zz <<EOF",
    "cat $(coproc worker { case x in x) echo ok;; esac; })#zz <<EOF",
    "cat $(coproc worker if true; then :; fi)#zz <<EOF",
    "cat $(coproc worker while false; do :; done)#zz <<EOF",
    "cat $(coproc worker until true; do :; done)#zz <<EOF",
    "cat $(coproc worker [[ x == x ]])#zz <<EOF",
    "cat $(coproc worker ((1)))#zz <<EOF",
    "cat $(function f { case x in x) echo ok;; esac; }; f)#zz <<EOF",
    "cat $(function f  { case x in x) echo ok;; esac; }; f)#zz <<EOF",
    "cat $(function f () { case x in x) echo ok;; esac; }; f)#zz <<EOF",
    "[[#zz <<EOF",
    "{#zz <<EOF",
    "[[\v#zz <<EOF",
    "{\v#zz <<EOF",
]
for line in literal_hashes:
    code = module._code_of(line)
    assert code == line, (line, code)

for line in (
    "echo ${x:-${y}}",
    "echo $((1 + $((2))))",
    "echo @(${x:-${y}})",
):
    code = module._code_of(line)
    assert code == line, (line, code)

class_line = "echo $(case x in [\\]]) echo ok;; esac)#zz <<EOF"
code, comment, stack, heredoc_view = module._code_comment_state(class_line)
assert code == class_line and comment == ""
assert len(stack) == 1 and stack[0]["kind"] == "root", stack
assert "<<EOF" in heredoc_view, heredoc_view

for line in (
    "cat $(coproc worker { case x in x) echo ok;; esac; })#zz <<EOF",
    "cat $(coproc worker if true; then :; fi)#zz <<EOF",
    "cat $(coproc worker while false; do :; done)#zz <<EOF",
    "cat $(coproc worker until true; do :; done)#zz <<EOF",
    "cat $(coproc worker [[ x == x ]])#zz <<EOF",
    "cat $(coproc worker ((1)))#zz <<EOF",
):
    code, comment, stack, heredoc_view = module._code_comment_state(line)
    assert code == line and comment == "", (line, code, comment)
    assert len(stack) == 1 and stack[0]["kind"] == "root", (line, stack)
    assert "<<EOF" in heredoc_view, (line, heredoc_view)
PY
  [ "${status}" -eq 0 ]
}

@test "nested opaque commands, cross-line quotes, and case patterns cannot hide negations" {
  opaque="${BATS_TEST_TMPDIR}/opaque-command"
  multiline="${BATS_TEST_TMPDIR}/cross-line-quote"
  case_dir="${BATS_TEST_TMPDIR}/case-pattern"
  time_case="${BATS_TEST_TMPDIR}/time-case-pattern"
  mkdir -p "${opaque}" "${multiline}" "${case_dir}" "${time_case}"

  {
    printf '#!/usr/bin/env bats\n'
    printf '%s "nested command comment before fake opener" {\n' "${at_test}"
    printf '  echo "${value:-$(echo ok; # fake <<EOF\n'
    printf '  ! grep -q OPAQUE "${log}"\n'
    printf '}\n'
  } > "${opaque}/opaque.bats"
  run python3 "${DETECT}" "${opaque}"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"opaque.bats:4"* ]]

  {
    printf '#!/usr/bin/env bats\n'
    printf '%s "quote closes before fake opener" {\n' "${at_test}"
    printf "  run bash -c '\n"
    printf "  echo ok' # fake <<EOF\n"
    printf '  ! grep -q QUOTE "${log}"\n'
    printf '}\n'
  } > "${multiline}/quote.bats"
  run python3 "${DETECT}" "${multiline}"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"quote.bats:5"* ]]

  {
    printf '#!/usr/bin/env bats\n'
    printf '%s "case pattern close is not substitution close" {\n' "${at_test}"
    printf '  cat $(case x in x) echo ok;; esac)#zz <<EOF\n'
    printf '  ! heredoc body is data\n'
    printf 'EOF\n'
    printf '  ! grep -q CASE "${log}"\n'
    printf '}\n'
  } > "${case_dir}/case.bats"
  run python3 "${DETECT}" "${case_dir}"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"case.bats:6"* ]]
  [[ "${output}" != *"case.bats:4"* ]]

  {
    printf '#!/usr/bin/env bats\n'
    printf '%s "time option terminator preserves case command" {\n' "${at_test}"
    printf '  cat $(time -- case x in x) echo ok;; esac)#zz <<EOF\n'
    printf '  ! heredoc body is data\n'
    printf 'EOF\n'
    printf '  ! grep -q TIME "${log}"\n'
    printf '}\n'
  } > "${time_case}/time.bats"
  run python3 "${DETECT}" "${time_case}"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"time.bats:6"* ]]
  [[ "${output}" != *"time.bats:4"* ]]
}

@test "conditional patterns, regexes, and coproc case contexts preserve outer heredocs" {
  regex_dir="${BATS_TEST_TMPDIR}/conditional-regex"
  pattern_dir="${BATS_TEST_TMPDIR}/conditional-pattern"
  regex_close="${BATS_TEST_TMPDIR}/conditional-close-token"
  regex_paren="${BATS_TEST_TMPDIR}/conditional-close-paren"
  regex_repeat="${BATS_TEST_TMPDIR}/conditional-repeat-regex"
  regex_continued="${BATS_TEST_TMPDIR}/conditional-continued-regex"
  grouped_close="${BATS_TEST_TMPDIR}/conditional-grouped-close"
  coproc_dir="${BATS_TEST_TMPDIR}/coproc-case"
  named_dir="${BATS_TEST_TMPDIR}/named-coproc-case"
  named_brace="${BATS_TEST_TMPDIR}/named-coproc-brace"
  function_group="${BATS_TEST_TMPDIR}/function-group"
  function_spaces="${BATS_TEST_TMPDIR}/function-spaces"
  function_parens="${BATS_TEST_TMPDIR}/function-parens"
  bracket_word="${BATS_TEST_TMPDIR}/bracket-word"
  brace_word="${BATS_TEST_TMPDIR}/brace-word"
  bracket_vt="${BATS_TEST_TMPDIR}/bracket-vt-word"
  brace_vt="${BATS_TEST_TMPDIR}/brace-vt-word"
  conditional_comment="${BATS_TEST_TMPDIR}/conditional-comment"
  conditional_comment_next="${BATS_TEST_TMPDIR}/conditional-comment-next-line"
  conditional_logical="${BATS_TEST_TMPDIR}/conditional-logical-group"
  conditional_and="${BATS_TEST_TMPDIR}/conditional-glued-and"
  conditional_or="${BATS_TEST_TMPDIR}/conditional-glued-or"
  mkdir -p "${regex_dir}" "${pattern_dir}" "${regex_close}" "${regex_paren}" "${regex_repeat}" "${regex_continued}" "${grouped_close}" "${coproc_dir}" "${named_dir}" "${named_brace}" "${function_group}" "${function_spaces}" "${function_parens}" "${bracket_word}" "${brace_word}" "${bracket_vt}" "${brace_vt}" "${conditional_comment}" "${conditional_comment_next}" "${conditional_logical}" "${conditional_and}" "${conditional_or}"

  check_context() {
    local dir="$1" file="$2" opener="$3"
    {
      printf '#!/usr/bin/env bats\n'
      printf '%s "bounded compound context" {\n' "${at_test}"
      printf '  %s\n' "${opener}"
      printf "  cat <<'INNER'\n"
      printf 'EOF\n'
      printf '  ! grep -q LIVE "${log}"\n'
      printf '}\n'
    } > "${dir}/${file}"
    run python3 "${DETECT}" "${dir}"
    [ "${status}" -eq 1 ]
    [[ "${output}" == *"${file}:6"* ]]
    [[ "${output}" != *"${file}:4"* ]]
  }

  check_context "${regex_dir}" regex.bats "cat \$( [[ '#b' =~ ^(a|#b)$ ]]; echo /dev/null )#zz <<EOF"
  check_context "${pattern_dir}" pattern.bats "cat \$( [[ '#b' == @(a|#b) ]]; echo /dev/null )#zz <<EOF"
  check_context "${regex_close}" close.bats ": \$( [[ x =~ ^(x]]#b)$ ]]; echo ok )#zz <<EOF"
  check_context "${regex_paren}" paren.bats ": \$( [[ ']]' =~ ^(]])$ ]]; echo ok )#zz <<EOF"
  check_context "${regex_repeat}" repeat.bats ": \$( [[ x =~ x && ']]' =~ ^(]])$ ]]; echo ok )#zz <<EOF"
  check_context "${grouped_close}" grouped.bats "cat \$( [[ ( x == x )]]; echo /dev/null )#zz <<EOF"
  check_context "${coproc_dir}" coproc.bats "cat \$(coproc case x in x) echo ok;; esac)#zz <<EOF"
  check_context "${named_dir}" named.bats "cat \$(coproc worker case x in x) echo ok;; esac)#zz <<EOF"
  check_context "${named_brace}" brace-coproc.bats "cat \$(coproc worker { case x in x) echo ok;; esac; })#zz <<EOF"
  check_context "${function_group}" function.bats "cat \$(function f { case x in x) echo ok;; esac; }; f)#zz <<EOF"
  check_context "${function_spaces}" function-spaces.bats "cat \$(function f  { case x in x) echo ok;; esac; }; f)#zz <<EOF"
  check_context "${function_parens}" function-parens.bats "cat \$(function f () { case x in x) echo ok;; esac; }; f)#zz <<EOF"
  check_context "${bracket_word}" bracket.bats "[[#zz <<EOF"
  check_context "${brace_word}" brace.bats "{#zz <<EOF"
  check_context "${bracket_vt}" bracket-vt.bats $'[[\v#zz <<EOF'
  check_context "${brace_vt}" brace-vt.bats $'{\v#zz <<EOF'

  {
    printf '#!/usr/bin/env bats\n'
    printf '%s "conditional regex survives escaped newline" {\n' "${at_test}"
    printf '  cat $( [[ x =~ x\\\n'
    printf '#tail ]]; echo ok )#zz <<EOF\n'
    printf "  cat <<'INNER'\n"
    printf 'EOF\n'
    printf '  ! grep -q CONTINUED_REGEX "${log}"\n'
    printf '}\n'
  } > "${regex_continued}/continued.bats"
  run python3 "${DETECT}" "${regex_continued}"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"continued.bats:7"* ]]
  [[ "${output}" != *"continued.bats:5"* ]]

  {
    printf '#!/usr/bin/env bats\n'
    printf '%s "conditional comment keeps later closer" {\n' "${at_test}"
    printf '  [[ x == x # fake ]] <<NOPE\n'
    printf '  ]]\n'
    printf '  ! grep -q CONDITIONAL "${log}"\n'
    printf '}\n'
  } > "${conditional_comment}/comment.bats"
  run python3 "${DETECT}" "${conditional_comment}"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"comment.bats:5"* ]]

  {
    printf '#!/usr/bin/env bats\n'
    printf '%s "conditional comment starts on next line" {\n' "${at_test}"
    printf '  [[ x == x\n'
    printf '  # fake ]] <<NOPE\n'
    printf '  ]]\n'
    printf '  ! grep -q CONDITIONAL "${log}"\n'
    printf '}\n'
  } > "${conditional_comment_next}/comment-next.bats"
  run python3 "${DETECT}" "${conditional_comment_next}"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"comment-next.bats:6"* ]]

  {
    printf '#!/usr/bin/env bats\n'
    printf '%s "logical negation group is not an extglob" {\n' "${at_test}"
    printf '  [[ !( # real comment: fake ) ]] <<NOPE\n'
    printf '  a == b ) ]]\n'
    printf '  ! grep -q LOGICAL "${log}"\n'
    printf '}\n'
  } > "${conditional_logical}/logical.bats"
  run python3 "${DETECT}" "${conditional_logical}"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"logical.bats:5"* ]]

  for spec in "${conditional_and}:&&:and.bats" "${conditional_or}:||:or.bats"; do
    IFS=: read -r dir operator file <<<"${spec}"
    {
      printf '#!/usr/bin/env bats\n'
      printf '%s "glued logical operator ends pattern RHS" {\n' "${at_test}"
      printf '  [[ x == x%s!( # real comment: fake ) ]] <<NOPE\n' "${operator}"
      printf '  a == b ) ]]\n'
      printf '  ! grep -q GLUED "${log}"\n'
      printf '}\n'
    } > "${dir}/${file}"
    run python3 "${DETECT}" "${dir}"
    [ "${status}" -eq 1 ]
    [[ "${output}" == *"${file}:5"* ]]
  done
}

@test "bare arithmetic commands keep shift operators out of heredoc detection" {
  fixture="${BATS_TEST_TMPDIR}/arithmetic-command"
  mkdir -p "${fixture}"
  {
    printf '#!/usr/bin/env bats\n'
    printf '%s "multiline shift is arithmetic" {\n' "${at_test}"
    printf '  (( value <<EOF\n'
    printf '  ))\n'
    printf '  ! grep -q ARITH "${log}"\n'
    printf '}\n'
  } > "${fixture}/arith.bats"
  run python3 "${DETECT}" "${fixture}"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"arith.bats:5"* ]]
}

@test "quoted data, continued words, and nested heredocs preserve opener visibility" {
  quoted="${BATS_TEST_TMPDIR}/quoted-data-opener"
  continued="${BATS_TEST_TMPDIR}/continued-word"
  separator="${BATS_TEST_TMPDIR}/continued-separator"
  nested="${BATS_TEST_TMPDIR}/nested-heredoc"
  mkdir -p "${quoted}" "${continued}" "${separator}" "${nested}"

  {
    printf '#!/usr/bin/env bats\n'
    printf '%s "quoted fake opener" {\n' "${at_test}"
    printf "  echo 'literal <<EOF\n"
    printf "  still quoted'\n"
    printf '  ! grep -q QUOTED "${log}"\n'
    printf '}\n'
  } > "${quoted}/quoted.bats"
  run python3 "${DETECT}" "${quoted}"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"quoted.bats:5"* ]]

  {
    printf '#!/usr/bin/env bats\n'
    printf '%s "escaped newline keeps the word glued" {\n' "${at_test}"
    printf '  echo word\\\n'
    printf '#literal <<EOF\n'
    printf '  ! heredoc body is data\n'
    printf 'EOF\n'
    printf '  ! grep -q CONTINUED "${log}"\n'
    printf '}\n'
  } > "${continued}/continued.bats"
  run python3 "${DETECT}" "${continued}"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"continued.bats:7"* ]]
  [[ "${output}" != *"continued.bats:5"* ]]

  {
    printf '#!/usr/bin/env bats\n'
    printf '%s "separator survives escaped newline" {\n' "${at_test}"
    printf '  echo x; \\\n'
    printf '# fake <<EOF\n'
    printf '  ! grep -q SEPARATOR "${log}"\n'
    printf '}\n'
  } > "${separator}/separator.bats"
  run python3 "${DETECT}" "${separator}"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"separator.bats:5"* ]]

  {
    printf '#!/usr/bin/env bats\n'
    printf '%s "nested heredoc retains substitution state" {\n' "${at_test}"
    printf '  value=$(cat <<EOF\n'
    printf '  nested body\n'
    printf 'EOF\n'
    printf ')#literal <<OUTER\n'
    printf '  ! outer heredoc body is data\n'
    printf 'OUTER\n'
    printf '  ! grep -q NESTED "${log}"\n'
    printf '}\n'
  } > "${nested}/nested.bats"
  run python3 "${DETECT}" "${nested}"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"nested.bats:9"* ]]
  [[ "${output}" != *"nested.bats:7"* ]]
}

@test "ordinary groups and shell operators still start real comments before fake openers" {
  for prefix in '(cmd)' 'echo x;' 'echo x &' 'echo x |' 'echo x >' 'echo x ' ''; do
    fixture="${BATS_TEST_TMPDIR}/real-comment-${RANDOM}${RANDOM}"
    mkdir -p "${fixture}"
    {
      printf '#!/usr/bin/env bats\n'
      printf '%s "real comment before a fake heredoc" {\n' "${at_test}"
      printf '  %s%s fake <<EOF\n' "${prefix}" '#'
      printf '  ! grep -q A "${log}"\n'
      printf '  echo tail\n'
      printf '}\n'
    } > "${fixture}/comment.bats"
    run python3 "${DETECT}" "${fixture}"
    echo "prefix=${prefix} status=${status} output=${output}"
    [ "${status}" -eq 1 ]
    [[ "${output}" == *"comment.bats:4"* ]]
  done
}

@test "the code scanner ratchet rejects repeated search, recursion, and regex aliases" {
  run python3 - "${DETECT}" <<'PY'
import ast
import pathlib
import sys


def alias_pairs(target, value):
    if isinstance(target, ast.Name) and isinstance(value, ast.Name):
        yield target.id, value.id
    elif isinstance(target, (ast.Tuple, ast.List)) and isinstance(value, (ast.Tuple, ast.List)):
        if len(target.elts) == len(value.elts):
            for target_item, value_item in zip(target.elts, value.elts):
                yield from alias_pairs(target_item, value_item)


def target_names(target):
    if isinstance(target, ast.Name):
        yield target.id
    elif isinstance(target, (ast.Tuple, ast.List)):
        for item in target.elts:
            yield from target_names(item)


def propagate_aliases(assignments, aliases):
    changed = True
    while changed:
        changed = False
        for assignment in assignments:
            targets = assignment.targets if isinstance(assignment, ast.Assign) else [assignment.target]
            for target in targets:
                for target_name, value_name in alias_pairs(target, assignment.value):
                    if value_name in aliases and target_name not in aliases:
                        aliases[target_name] = aliases[value_name]
                        changed = True


def called_functions(node, global_aliases):
    aliases = dict(global_aliases)
    assignments = [
        item for item in ast.walk(node)
        if isinstance(item, (ast.Assign, ast.AnnAssign))
    ]
    propagate_aliases(assignments, aliases)
    return {
        aliases[call.func.id]
        for call in ast.walk(node)
        if isinstance(call, ast.Call)
        and isinstance(call.func, ast.Name)
        and call.func.id in aliases
    }


def violations(source):
    tree = ast.parse(source)
    functions = {
        node.name: node for node in tree.body if isinstance(node, ast.FunctionDef)
    }
    scanner = functions.get("_code_comment_state") or functions["_code_comment_of"]
    global_aliases = {name: name for name in functions}
    global_assignments = [
        node for node in tree.body if isinstance(node, (ast.Assign, ast.AnnAssign))
    ]
    propagate_aliases(global_assignments, global_aliases)
    graph = {
        name: called_functions(node, global_aliases) for name, node in functions.items()
    }
    reachable = {scanner.name}
    pending = [scanner.name]
    while pending:
        name = pending.pop()
        for called in graph[name] - reachable:
            reachable.add(called)
            pending.append(called)

    bad = []
    for name in reachable:
        loops = [
            node for node in ast.walk(functions[name])
            if isinstance(node, (ast.For, ast.While))
        ]
        if name == scanner.name and len(loops) != 1:
            bad.append("scanner must have exactly one loop")
        if name != scanner.name and loops:
            bad.append("reachable helper loop")
        for loop in loops:
            if any(
                isinstance(node, (ast.For, ast.While))
                for node in ast.walk(loop)
                if node is not loop
            ):
                bad.append("nested loop")

    visiting = set()
    visited = set()

    def has_cycle(name):
        if name in visiting:
            return True
        if name in visited:
            return False
        visiting.add(name)
        cyclic = any(has_cycle(called) for called in graph[name] if called in reachable)
        visiting.remove(name)
        visited.add(name)
        return cyclic

    if has_cycle(scanner.name):
        bad.append("recursive prefix/suffix scan")

    regex_methods = {"search", "match", "fullmatch"}
    module_aliases = {"re"}
    regex_aliases = set()
    assignments = []
    owners = [tree, *(functions[name] for name in reachable)]
    for owner in owners:
        for node in ast.walk(owner):
            if isinstance(node, ast.Import):
                for alias in node.names:
                    if alias.name == "re":
                        module_aliases.add(alias.asname or alias.name)
            elif isinstance(node, ast.ImportFrom) and node.module == "re":
                for alias in node.names:
                    if alias.name in {*regex_methods, "compile"}:
                        regex_aliases.add(alias.asname or alias.name)
        assignments.extend(
            node for node in ast.walk(owner) if isinstance(node, (ast.Assign, ast.AnnAssign))
        )
    regex_alias_map = {name: name for name in regex_aliases}
    for assignment in assignments:
        value = assignment.value
        targets = assignment.targets if isinstance(assignment, ast.Assign) else [assignment.target]
        contains_regex_attribute = any(
            isinstance(node, ast.Attribute)
            and (
                node.attr in regex_methods
                or (
                    node.attr == "compile"
                    and isinstance(node.value, ast.Name)
                    and node.value.id in module_aliases
                )
            )
            for node in ast.walk(value)
        )
        if contains_regex_attribute:
            for target in targets:
                for name in target_names(target):
                    regex_alias_map.setdefault(name, name)
    propagate_aliases(assignments, regex_alias_map)
    regex_aliases = set(regex_alias_map)

    for name in reachable:
        for node in ast.walk(functions[name]):
            if isinstance(node, ast.Call) and isinstance(node.func, ast.Attribute):
                if node.func.attr in {"find", "index", *regex_methods}:
                    bad.append("repeated search or regex")
            if isinstance(node, ast.Attribute) and (
                node.attr in regex_methods
                or (
                    node.attr == "compile"
                    and isinstance(node.value, ast.Name)
                    and node.value.id in module_aliases
                )
            ):
                bad.append("compiled or aliased regex")
            if isinstance(node, ast.Call) and isinstance(node.func, ast.Name):
                if node.func.id in regex_aliases:
                    bad.append("compiled or aliased regex")
    return bad

source = pathlib.Path(sys.argv[1]).read_text()
assert not violations(source), violations(source)
namespace = {}
exec(compile(source, sys.argv[1], "exec"), namespace)
adversarial = "echo " + "$(" * 2000 + "word" + ")" * 2000 + "#tail <<EOF"
assert namespace["_code_of"](adversarial) == adversarial
repeated_search = '''
def _code_comment_of(line):
    i = 0
    while i < len(line):
        i = line.find("#", i + 1)
    return line, ""
'''
assert "repeated search or regex" in violations(repeated_search)
recursive_slice = '''
def _code_comment_of(line):
    i = 0
    while i < len(line):
        return _code_comment_of(line[1:])
    return line, ""
'''
assert "recursive prefix/suffix scan" in violations(recursive_slice)
indirect_slice = '''
def rescan(part):
    return _code_comment_of(part[:-1])
def _code_comment_of(line):
    i = 0
    while i < len(line):
        return rescan(line[1:])
    return line, ""
'''
assert "recursive prefix/suffix scan" in violations(indirect_slice)
helper_loop = '''
def rescan(line):
    for char in line:
        if char == "#":
            return char
    return ""
def _code_comment_of(line):
    i = 0
    while i < len(line):
        rescan(line)
        i += 1
    return line, ""
'''
assert "reachable helper loop" in violations(helper_loop)
aliased_helper_loop = '''
def rescan(line):
    for char in line:
        if char == "#":
            return char
    return ""
def _code_comment_of(line):
    helper = rescan
    i = 0
    while i < len(line):
        helper(line)
        i += 1
    return line, ""
'''
assert "reachable helper loop" in violations(aliased_helper_loop)
module_aliased_helper_loop = '''
def rescan(line):
    for char in line:
        if char == "#":
            return char
    return ""
helper = rescan
def _code_comment_of(line):
    i = 0
    while i < len(line):
        helper(line)
        i += 1
    return line, ""
'''
assert "reachable helper loop" in violations(module_aliased_helper_loop)
tuple_aliased_helper_loop = '''
def rescan(line):
    for char in line:
        if char == "#":
            return char
    return ""
helper, = (rescan,)
def _code_comment_of(line):
    i = 0
    while i < len(line):
        helper(line)
        i += 1
    return line, ""
'''
assert "reachable helper loop" in violations(tuple_aliased_helper_loop)
aliased_regex = '''
import re
def _code_comment_of(line):
    scan = re.compile(r"#").search
    i = 0
    while i < len(line):
        return scan(line)
    return line, ""
'''
assert "compiled or aliased regex" in violations(aliased_regex)
for imported_alias in (
    '''
from re import search as scan
def _code_comment_of(line):
    i = 0
    while i < len(line):
        return scan(r"#", line)
    return line, ""
''',
    '''
from re import compile as make
def _code_comment_of(line):
    matcher = make(r"#")
    i = 0
    while i < len(line):
        return matcher.search(line)
    return line, ""
''',
    '''
import re as rx
def _code_comment_of(line):
    matcher = rx.compile(r"#")
    i = 0
    while i < len(line):
        return matcher.search(line)
    return line, ""
''',
    '''
from re import search
[scan] = [search]
def _code_comment_of(line):
    i = 0
    while i < len(line):
        return scan(r"#", line)
    return line, ""
''',
    '''
from re import search
def _code_comment_of(line):
    scan, = (search,)
    i = 0
    while i < len(line):
        return scan(r"#", line)
    return line, ""
''',
):
    assert "compiled or aliased regex" in violations(imported_alias), imported_alias
PY
  [ "${status}" -eq 0 ]
}

@test "mutations prove both word-form and ordinary-group closing decisions matter" {
  fixture="${BATS_TEST_TMPDIR}/mutations"
  mkdir -p "${fixture}/word" "${fixture}/group"
  cp "${DETECT}" "${fixture}/word-detector.py"
  cp "${DETECT}" "${fixture}/group-detector.py"
  python3 - "${fixture}/word-detector.py" "${fixture}/group-detector.py" <<'PY'
import pathlib
import sys

word = pathlib.Path(sys.argv[1])
source = word.read_text()
old = "_finish_shell(stack, word_starts_after_close=False)  # word-form close"
new = "_finish_shell(stack, word_starts_after_close=True)  # word-form close"
assert source.count(old) == 1
word.write_text(source.replace(old, new))

group = pathlib.Path(sys.argv[2])
source = group.read_text()
old = "_finish_shell(stack, word_starts_after_close=True)  # ordinary group close"
new = "_finish_shell(stack, word_starts_after_close=False)  # ordinary group close"
assert source.count(old) == 1
group.write_text(source.replace(old, new))
PY
  {
    printf '#!/usr/bin/env bats\n'
    printf '%s "word close mutation" {\n' "${at_test}"
    printf '  cat $(echo /dev/null)%szz <<EOF\n' '#'
    printf "cat <<'INNER'\n"
    printf 'EOF\n'
    printf '  ! grep -q A "${log}"\n'
    printf '  echo tail\n'
    printf '}\n'
  } > "${fixture}/word/m.bats"
  run python3 "${fixture}/word-detector.py" "${fixture}/word"
  echo "word mutation status=${status} output=${output}"
  [ "${status}" -eq 0 ]
  [ -z "${output}" ]

  {
    printf '#!/usr/bin/env bats\n'
    printf '%s "group close mutation" {\n' "${at_test}"
    printf '  (cmd)%s fake <<EOF\n' '#'
    printf "cat <<'INNER'\n"
    printf '  ! grep -q A "${log}"\n'
    printf '  echo tail\n'
    printf '}\n'
  } > "${fixture}/group/m.bats"
  run python3 "${fixture}/group-detector.py" "${fixture}/group"
  echo "group mutation status=${status} output=${output}"
  [ "${status}" -eq 0 ]
  [ -z "${output}" ]
}
