#!/usr/bin/env python3
"""Detect a bare `!`-negated command anywhere inside a `@test` block.

In bats (and bash generally), `set -e` -- which is what makes a bare command inside a
`@test` block act as an assertion -- is specified to ignore the exit status of any command that is
the operand of `!`. bats itself judges a test's outcome from its LAST command's status. Combine the
two: a `!`-negated command that is NOT the last line of its test can be false (the thing it forbids
did happen) and the test still reports `ok`, because nothing downstream of that line ever looks at
its status. A minimal reproduction:

    @test "FALSE negation mid-test" {
      ! grep -q "" /etc/hosts        # grep succeeds, so the negation is FALSE
      echo "if you see ok, the assertion was dead"
    }

A "this must NOT appear" check written that way proves nothing. A sanctioned form is the
`refute <command> [args...]` helper in `test_helper.bash`, which runs `<command>` under an ordinary
(non-negated) `if` and fails the test itself when it succeeds -- the same shape
`role-boundary-contract.bats` and `ci-gate.bats` use by hand (`if grep -q ...; then echo ...;
false; fi`), spelled as a name instead of repeated inline. This script does not care which
sanctioned assertion form a `.bats` file uses (`refute`, an `if`/`false` pair, or anything else
that never opens with a bare `!`), only that no `.bats` file contains the dead shape.

Scope: this looks for a `!` that opens a command -- at the start of a line, or after one of the
tokens listed in the bound below on the same physical line. A `!` inside a longer pipeline such as
`foo && ! grep ...` counts exactly like one on its own line, for the same `set -e` reason. Heredoc
bodies are skipped entirely: several tests in this suite write literal `gh` stub
scripts via `<<EOF ... EOF`, and a stub's OWN body is not bash `set -e` is watching here. A
here-string (`<<<WORD`) is deliberately NOT a heredoc for this purpose -- its operand is a value,
not a delimiter, and nothing after it is a body -- so treating one as an opener would blank real
test lines rather than fixture text.

NO POSITION EXEMPTION. Every bare leading `!` inside a `@test` block is reported, wherever it sits,
including on the block's last line.

That is deliberate. Deciding whether a given `!` is in a status-consumed position requires the
shell's parse tree: nesting, `&`, `&&` versus `||`, pipelines, subshells, and line continuations.
A regex over lines cannot answer that.

So the rule does not model shell. A bare `!` is not written here at all: use `refute <command>` from
`test_helper.bash`, or an `if <command>; then echo ...; false; fi` pair. Where a bare `!` is genuinely
right and this script cannot know it, say so on the line, or on the line above it:

    ! some-command            # dead-negation-ok: <why the status is consumed here>

The opt-out requires a reason -- a bare marker is refused. The `#` must be unquoted, and it must
follow whitespace or start the line: neither `echo "# dead-negation-ok: x"` nor a marker glued to
the preceding character (`"${log}"file# ...`) silences anything. Some markers bash itself reads as
comments are refused by that rule too; this reader is deliberately narrow. Write the marker after a
space. The above-the-line
form only counts on a line that is nothing but that comment, so an inline reason written for one
negation cannot bleed onto the next.

**The bound, stated rather than closed.** This script is not a shell parser. What it can SEE is
`NEGATION`'s business, and that pattern accepts a `!` at line start or after `;`, `&`, `|`, `(`,
`{`, `)`, `then`, `do`, `else`, `elif`, `while` or `until`. A `!` introduced by some other token is
missed, and heredoc bodies are skipped deliberately. Answering the position question does not
settle visibility, so a residual remains.

Usage: no_dead_mid_test_negation.py <dir-of-bats-files>
Exit 0 = clean; exit 1 = offending sites listed on stdout, one message.
"""

import pathlib
import re
import sys

TEST_OPEN = re.compile(r"^\s*@test\b.*\{\s*$")
# The lookbehind keeps a HERE-STRING out of this. Without it the pattern matches from the SECOND `<`
# of `<<<WORD`, so `strip_heredocs` treats a here-string as a heredoc opener and blanks every line
# from there to the next line equal to the operand -- usually the rest of the file, and with it
# every negation below, so a bare `!` after the here-string goes unreported. A single-word
# here-string operand, bare or quoted, matches the `(['"]?)(\w+)\1` part; the here-string fixture
# in dead-negation-contract.bats uses the bare form. The same lookbehind stops the third `<` of
# `<<<<` from being read as a delimiter.
#
# The quotes are BACKREFERENCED, not two independent optionals. Independent optionals accept a
# closing quote that was never opened, so the mismatched `<<"EOF'` would read as an opener with
# delimiter `EOF` and blank the rest of the file up to the next line equal to `EOF`. Requiring the
# pair to match rejects it without making this script quote-aware in general; the backreference is
# the only guard for that form. A `<<` inside a quoted string, such as `echo "<<EOF"`, is rejected
# by the backreference and, independently, by the shell-visible `heredoc_view` check in
# `strip_heredocs`.
#
# A `<<WORD` inside a shell COMMENT is not an opener. The comment-stripped search in
# `strip_heredocs` (`_code_comment_state`) and the `heredoc_view` check, which rejects a `<<` that
# is not shell syntax, each reject it on their own. The comment portion of every line is
# stripped, not only comment-only lines skipped, because an inline comment such as
# `run something   # see <<EOF` is not a comment-only line.
HEREDOC_START = re.compile(r"""(?<!<)<<-?\s*(['"]?)(\w+)\1\s*$""")
# A `!` that starts a logical command: first token on the line, or immediately following one of
# the shell operators that begin a new command on the same physical line.
NEGATION = re.compile(r"(^|[;&|(){]|\b(?:then|do|else|elif|while|until)\b)\s*!\s+\S")
COMMENT_ONLY = re.compile(r"^\s*#")


def strip_heredocs(lines):
    """Blank out heredoc bodies in place, returning a same-length list of lines.

    A stub `gh`/`git` script written via `<<EOF ... EOF` is literal text handed to another
    interpreter, not code this repo's own `set -e` ever sees -- a line inside one that happens to
    start with `!` (a commit message, a JSON body) is not the shape this detector exists for.
    Lexer state is carried across physical command lines and across a consumed heredoc body.
    Delimiter spelling is matched in comment-stripped source, while a same-width shell-visible
    projection decides whether that specific `<<` operator is syntax rather than quoted/opaque data.
    """
    out = list(lines)
    stack = [_new_shell("root")]
    i = 0
    while i < len(out):
        code, _, stack, heredoc_view = _code_comment_state(out[i], stack)
        candidate = HEREDOC_START.search(code)
        m = candidate if candidate and heredoc_view[candidate.start():candidate.start() + 2] == "<<" else None
        if m:
            terminator = m.group(2)  # group 1 is the quote, empty when unquoted
            j = i + 1
            while j < len(out) and out[j].strip() != terminator:
                out[j] = ""
                j += 1
            _finish_physical_line(stack)
            i = j + 1
        else:
            _finish_physical_line(stack)
            i += 1
    return out


OPT_OUT = re.compile(r"#\s*dead-negation-ok:\s*\S")
OPT_OUT_BARE = re.compile(r"#\s*dead-negation-ok\b")


def offenders_in_test(lines, path, block_start_lineno):
    """lines: the @test block's OWN lines (its `@test ... {` line through the line before the next
    such line, or end of file -- see `offenders` for why braces are not consulted), already
    heredoc-stripped. Returns a list of "<file>:<line> (<snippet>)" for every bare leading `!`
    that does not carry an opt-out with a reason."""
    found = []
    for idx, line in enumerate(lines):
        stripped = line.strip()
        if not stripped or COMMENT_ONLY.match(line):
            continue
        if not NEGATION.search(line):
            continue
        # The annotation has to BE a comment, not text that merely contains the marker, which is
        # why this is not `line.find("#")`: neither `echo "# dead-negation-ok: x"` nor
        # `"${log}"file# dead-negation-ok: x` may silence the line. The empty `starters` set is
        # deliberate and `_scan_comment` says why.
        own = _comment_of(line)
        # And the above-line form only counts on a line that is nothing but that comment. Taking it
        # from the raw previous line would let an INLINE annotation bleed downward: a reason written
        # for one negation would silence a different, unannotated negation on the line below it.
        previous = lines[idx - 1] if idx else ""
        above = previous if COMMENT_ONLY.match(previous) else ""
        if OPT_OUT.search(own) or OPT_OUT.search(above):
            continue
        note = ""
        if OPT_OUT_BARE.search(own) or OPT_OUT_BARE.search(above):
            note = " -- the dead-negation-ok marker carries no reason, so it does not count"
        found.append(f"{path.name}:{block_start_lineno + idx} ({stripped}){note}")
    return found


# The opt-out reader deliberately keeps its narrow whitespace/start-only policy. Heredoc detection
# uses the separate word-aware lexer below; sharing its broader shell-comment decisions here would
# let syntax such as `$(cmd)#marker` fabricate an opt-out that Bash does not see.
def _scan_comment(line, starters):
    r"""Split at the narrow opt-out comment boundary.

    Only start-of-line, whitespace, and the supplied starter characters can begin a marker comment.
    `_comment_of` passes no starters, so a marker glued to the preceding character fails loud.
    Heredoc detection does not call this function."""
    out = []
    in_s = in_d = False
    i = 0
    while i < len(line):
        c = line[i]
        if c == "\\":
            out.append(c)
            if i + 1 < len(line):
                out.append(line[i + 1])
            i += 2
            continue
        if c == "'" and not in_d:
            in_s = not in_s
        elif c == '"' and not in_s:
            in_d = not in_d
        elif not in_s and not in_d and c == "#" and (
            i == 0 or line[i - 1].isspace() or line[i - 1] in starters
        ):
            return "".join(out), line[i:]
        out.append(c)
        i += 1
    return "".join(out), ""


def _new_shell(kind, word_start=True, command_start=None):
    """Build one command-text context for the bounded comment lexer."""
    if command_start is None:
        command_start = word_start
    return {
        "kind": kind,
        "lex": "shell",
        "word_start": word_start,
        "command_start": command_start,
        "assignment": "start" if word_start else "invalid",
        "quote": "",
        "continued": False,
        "time_options": False,
        "coproc_state": "",
        "function_state": "",
        "case_stack": [],
    }


def _new_opaque(kind, command_form=False):
    """Build a context whose `#` bytes are syntax/data, never shell comments."""
    context = {
        "kind": kind,
        "lex": "opaque",
        "depth": 0,
        "quote": "",
        "command_form": command_form,
    }
    if kind == "case_class":
        context.update(class_pos=0, class_negated=False, class_operator="")
    elif kind == "conditional":
        context.update(
            conditional_regex="before",
            conditional_pattern="before",
            conditional_word_start=True,
            conditional_continued=False,
        )
    return context


def _finish_shell(stack, word_starts_after_close):
    """Close a shell context and restore the enclosing word boundary."""
    stack.pop()
    parent = stack[-1]
    if parent["lex"] == "shell":
        parent["word_start"] = word_starts_after_close
        parent["command_start"] = word_starts_after_close
        parent["time_options"] = False
        parent["assignment"] = "start" if word_starts_after_close else "invalid"


def _finish_opaque(stack):
    """Close an opaque host without inventing shell fields on an opaque parent."""
    stack.pop()
    parent = stack[-1]
    if parent["lex"] == "shell":
        parent["word_start"] = False
        parent["command_start"] = False
        parent["assignment"] = "invalid"


def _finish_physical_line(stack):
    """Advance only newline-sensitive shell word state; quotes and nested contexts persist."""
    context = stack[-1]
    if context["lex"] == "opaque" and context["kind"] == "conditional":
        if context["conditional_continued"]:
            context["conditional_continued"] = False
            return
        if context["quote"]:
            return
        if context["conditional_regex"] == "active":
            context["conditional_regex"] = "after"
        if context["conditional_pattern"] == "active":
            context["conditional_pattern"] = "after"
        context["conditional_word_start"] = True
        return
    if context["lex"] == "shell" and context["continued"]:
        context["continued"] = False
        return
    if context["lex"] == "shell" and not context["quote"]:
        context["word_start"] = True
        context["command_start"] = context["kind"] != "array"
        context["time_options"] = False
        context["coproc_state"] = ""
        context["function_state"] = ""
        context["assignment"] = "start"


def _shell_keyword_at(line, i, word):
    """Whether `word` starts here and ends at a shell token boundary."""
    if not line.startswith(word, i):
        return False
    end = i + len(word)
    return end == len(line) or line[end] in " \t" or line[end] in ";&|()<>"


def _conditional_close_at(line, i):
    """Whether `]]` is a standalone conditional-closing token here."""
    if not line.startswith("]]", i):
        return False
    before = i == 0 or line[i - 1] in " \t" or line[i - 1] in ';&|()<>'
    end = i + 2
    after = end == len(line) or line[end] in " \t" or line[end] in ";&|)<>"
    return before and after


def _command_introducer_at(line, i):
    """A reserved word after which Bash expects another command, or None."""
    return next(
        (word for word in ("if", "then", "do", "else", "elif", "while", "until", "time")
         if _shell_keyword_at(line, i, word)),
        None,
    )


def _bounded_compound_at(line, i):
    """Whether a compound-command starter modeled by this lexer begins here."""
    return line.startswith("((", i) or any(
        _shell_keyword_at(line, i, word)
        for word in ("case", "if", "while", "until", "[[", "{")
    )


def _advance_assignment(context, c):
    """Advance the finite-state recognition of `name=(` and `name[index]=(`."""
    state = context["assignment"]
    if state == "start":
        context["assignment"] = "name" if c == "_" or c.isalpha() else "invalid"
    elif state == "name":
        if c == "_" or c.isalnum():
            return
        if c == "[":
            context["assignment"] = "index"
        elif c == "+":
            context["assignment"] = "plus"
        elif c == "=":
            context["assignment"] = "equals"
        else:
            context["assignment"] = "invalid"
    elif state == "index":
        if c == "]":
            context["assignment"] = "index_closed"
    elif state == "index_closed":
        if c == "+":
            context["assignment"] = "plus"
        else:
            context["assignment"] = "equals" if c == "=" else "invalid"
    elif state == "plus":
        context["assignment"] = "equals" if c == "=" else "invalid"
    else:
        context["assignment"] = "invalid"


def _code_comment_state(line, stack=None):
    r"""Split one physical line while preserving deterministic lexer state for the next line.

    This is a bounded, deterministic lexer for the comment decision needed by heredoc detection,
    not a Bash parser. Command/process substitutions, backticks, groups, arrays, and bounded
    `case ... in pattern)` state carry their own word boundaries. Conditional `[[ ... ]]` is an
    opaque host with nested substitutions. Bounded direct/named `coproc` prefixes and the
    `function name { ...; }` form preserve command position for modeled compound starters. Arithmetic, parameter, and extglob hosts treat their own `#` as data,
    while nested command/process substitutions re-enter shell
    comment syntax. Quotes, host delimiters, and nested contexts persist across physical lines when
    the caller reuses `stack`. Each input byte is visited once and lexical nesting bounds the stack;
    uncertain or unclosed contexts stay untruncated rather than fabricating a heredoc opener.
    """
    stack = stack if stack is not None else [_new_shell("root")]
    heredoc = list(line)

    def hide(start, end):
        heredoc[start:end] = [" "] * max(0, end - start)

    i = 0
    while i < len(line):
        context = stack[-1]
        c = line[i]
        kind = context["kind"]
        lex = context["lex"]

        if context["quote"]:
            quote = context["quote"]
            hide(i, i + 1)
            if quote == "double" and line.startswith("$((", i):
                hide(i, i + 3)
                stack.append(_new_opaque("arithmetic"))
                i += 3
                continue
            if quote == "double" and line.startswith("${", i):
                hide(i, i + 2)
                stack.append(_new_opaque("parameter"))
                i += 2
                continue
            if quote == "double" and line.startswith("$(", i):
                hide(i, i + 2)
                stack.append(_new_shell("command"))
                i += 2
                continue
            if quote == "double" and c == "`":
                stack.append(_new_shell("backtick"))
                i += 1
                continue
            if quote in ("double", "ansi") and c == "\\":
                hide(i, i + 2)
                if i + 1 >= len(line):
                    if lex == "opaque" and kind == "conditional":
                        context["conditional_continued"] = True
                    elif lex == "shell":
                        context["continued"] = True
                i += 2
                continue
            if (quote == "single" and c == "'") or (quote == "double" and c == '"') or (
                quote == "ansi" and c == "'"
            ):
                context["quote"] = ""
            i += 1
            continue

        if c == "\\":
            hide(i, i + 2)
            if lex == "opaque" and kind == "conditional" and i + 1 >= len(line):
                context["conditional_continued"] = True
                i += 2
                continue
            if lex == "shell" and i + 1 >= len(line):
                context["continued"] = True
                i += 2
                continue
            if lex == "shell":
                context["word_start"] = False
                context["command_start"] = False
                context["assignment"] = "invalid"
            elif kind == "case_class" and i + 1 < len(line):
                context["class_pos"] += 1
            elif kind == "conditional":
                if context["conditional_regex"] == "await":
                    context["conditional_regex"] = "active"
                if context["conditional_pattern"] == "await":
                    context["conditional_pattern"] = "active"
            i += 2
            continue
        if c == "'":
            hide(i, i + 1)
            if lex != "shell" and kind == "conditional":
                if context["conditional_regex"] == "await":
                    context["conditional_regex"] = "active"
                if context["conditional_pattern"] == "await":
                    context["conditional_pattern"] = "active"
            context["quote"] = "single"
            if lex == "shell":
                context["word_start"] = False
                context["command_start"] = False
                context["assignment"] = "invalid"
            i += 1
            continue
        if c == '"':
            hide(i, i + 1)
            if lex != "shell" and kind == "conditional":
                if context["conditional_regex"] == "await":
                    context["conditional_regex"] = "active"
                if context["conditional_pattern"] == "await":
                    context["conditional_pattern"] = "active"
            context["quote"] = "double"
            if lex == "shell":
                context["word_start"] = False
                context["command_start"] = False
                context["assignment"] = "invalid"
            i += 1
            continue
        if lex == "shell" and line.startswith("$'", i):
            hide(i, i + 2)
            context["quote"] = "ansi"
            context["word_start"] = False
            context["command_start"] = False
            context["assignment"] = "invalid"
            i += 2
            continue

        if lex != "shell":
            hide(i, i + 1)
            if kind == "conditional":
                regex_state = context["conditional_regex"]
                pattern_state = context["conditional_pattern"]
                if pattern_state == "active" and (
                    line.startswith("&&", i) or line.startswith("||", i)
                ):
                    context["conditional_pattern"] = "after"
                    context["conditional_word_start"] = True
                    i += 2
                    continue
                if regex_state in ("before", "after") and pattern_state in ("before", "after") \
                        and (line.startswith("==", i) or line.startswith("!=", i)):
                    context["conditional_pattern"] = "await"
                    context["conditional_word_start"] = True
                    hide(i, i + 2)
                    i += 2
                    continue
                if pattern_state in ("await", "active") and c in "?*+@!" \
                        and i + 1 < len(line) and line[i + 1] == "(":
                    context["conditional_pattern"] = "active"
                    context["conditional_word_start"] = False
                    hide(i, i + 2)
                    stack.append(_new_opaque("extglob"))
                    i += 2
                    continue
                if regex_state != "active" and pattern_state != "active" \
                        and c == "#" and context["conditional_word_start"]:
                    return line[:i], line[i:], stack, "".join(heredoc[:i])
                if regex_state != "active" and pattern_state != "active" \
                        and _conditional_close_at(line, i):
                    _finish_opaque(stack)
                    i += 2
                    continue
                if regex_state in ("before", "after") and pattern_state in ("before", "after") \
                        and line.startswith("=~", i):
                    context["conditional_regex"] = "await"
                    context["conditional_word_start"] = True
                    hide(i, i + 2)
                    i += 2
                    continue
                if c in " \t":
                    if regex_state == "active":
                        context["conditional_regex"] = "after"
                    if pattern_state == "active":
                        context["conditional_pattern"] = "after"
                    context["conditional_word_start"] = True
                    i += 1
                    continue
                if regex_state == "await":
                    context["conditional_regex"] = "active"
                if pattern_state == "await":
                    context["conditional_pattern"] = "active"
                context["conditional_word_start"] = c in ";&|()<>"
            if kind == "case_class":
                if c == ")" and len(stack) > 1 and stack[-2].get("kind") == "extglob":
                    _finish_opaque(stack)
                    continue
                operator = context["class_operator"]
                if operator:
                    if line.startswith(operator + "]", i):
                        hide(i, i + 2)
                        context["class_operator"] = ""
                        context["class_pos"] += 2
                        i += 2
                    else:
                        context["class_pos"] += 1
                        i += 1
                    continue
                if line.startswith("[:", i) or line.startswith("[=", i) or line.startswith("[.", i):
                    hide(i, i + 2)
                    context["class_operator"] = line[i + 1]
                    context["class_pos"] += 2
                    i += 2
                    continue
                pos = context["class_pos"]
                if pos == 0 and c in "!^":
                    context["class_negated"] = True
                    context["class_pos"] = 1
                elif c == "]" and (pos == 0 or (context["class_negated"] and pos == 1)):
                    context["class_pos"] += 1
                elif c == "]":
                    _finish_opaque(stack)
                else:
                    context["class_pos"] += 1
                i += 1
                continue
            if line.startswith("$((", i):
                hide(i, i + 3)
                stack.append(_new_opaque("arithmetic"))
                i += 3
                continue
            if line.startswith("${", i):
                hide(i, i + 2)
                stack.append(_new_opaque("parameter"))
                i += 2
                continue
            if line.startswith("$(", i):
                hide(i, i + 2)
                stack.append(_new_shell("command"))
                i += 2
                continue
            if c in "<>" and i + 1 < len(line) and line[i + 1] == "(":
                hide(i, i + 2)
                stack.append(_new_shell("process"))
                i += 2
                continue
            if c == "`":
                stack.append(_new_shell("backtick"))
                i += 1
                continue
            if kind == "conditional":
                i += 1
                continue
            if kind == "arithmetic":
                if c == "(":
                    context["depth"] += 1
                elif c == ")" and context["depth"]:
                    context["depth"] -= 1
                elif c == ")" and i + 1 < len(line) and line[i + 1] == ")":
                    if context["command_form"]:
                        stack.pop()
                        parent = stack[-1]
                        parent["word_start"] = True
                        parent["command_start"] = False
                        parent["time_options"] = False
                        parent["coproc_state"] = ""
                        parent["assignment"] = "start"
                    else:
                        _finish_opaque(stack)
                    i += 2
                    continue
            elif kind == "parameter":
                if c == "{":
                    context["depth"] += 1
                elif c == "}" and context["depth"]:
                    context["depth"] -= 1
                elif c == "}":
                    _finish_opaque(stack)
                    i += 1
                    continue
            else:  # extglob pattern
                if c == "[":
                    stack.append(_new_opaque("case_class"))
                    i += 1
                    continue
                if c == "(":
                    context["depth"] += 1
                elif c == ")" and context["depth"]:
                    context["depth"] -= 1
                elif c == ")":
                    _finish_opaque(stack)
                    i += 1
                    continue
            i += 1
            continue

        if context["command_start"] and line.startswith("((", i):
            hide(i, i + 2)
            context["word_start"] = False
            context["command_start"] = False
            context["time_options"] = False
            context["coproc_state"] = ""
            context["assignment"] = "invalid"
            stack.append(_new_opaque("arithmetic", command_form=True))
            i += 2
            continue
        if context["command_start"] and not context["function_state"] and _shell_keyword_at(line, i, "function"):
            context["word_start"] = True
            context["command_start"] = True
            context["function_state"] = "await_name"
            context["assignment"] = "start"
            i += 8
            continue
        if context["function_state"] in ("after_name", "after_parens"):
            if c in " \t":
                pass
            elif context["function_state"] == "after_name" and line.startswith("()", i):
                context["function_state"] = "after_parens"
                context["command_start"] = True
                i += 2
                continue
            elif not _shell_keyword_at(line, i, "{"):
                context["function_state"] = ""
                context["command_start"] = False
        if context["command_start"] and _shell_keyword_at(line, i, "coproc"):
            context["word_start"] = True
            context["command_start"] = True
            context["coproc_state"] = "await_first"
            context["assignment"] = "start"
            i += 6
            continue
        if context["coproc_state"] == "after_name" and not _bounded_compound_at(line, i):
            context["coproc_state"] = ""
            context["command_start"] = False
        if context["command_start"] and _shell_keyword_at(line, i, "[["):
            hide(i, i + 2)
            context["word_start"] = False
            context["command_start"] = False
            context["time_options"] = False
            context["coproc_state"] = ""
            context["assignment"] = "invalid"
            stack.append(_new_opaque("conditional"))
            i += 2
            continue
        if context["command_start"] and _shell_keyword_at(line, i, "!") and not line.startswith("!(", i):
            context["word_start"] = True
            context["command_start"] = True
            context["time_options"] = False
            context["assignment"] = "start"
            i += 1
            continue
        if context["command_start"] and context["time_options"] and _shell_keyword_at(line, i, "--"):
            context["word_start"] = True
            context["command_start"] = True
            context["time_options"] = False
            context["assignment"] = "start"
            i += 2
            continue
        if context["command_start"] and context["time_options"] and _shell_keyword_at(line, i, "-p"):
            context["word_start"] = True
            context["command_start"] = True
            context["assignment"] = "start"
            i += 2
            continue
        introducer = _command_introducer_at(line, i) if context["command_start"] else None
        if introducer is not None:
            context["word_start"] = True
            context["command_start"] = True
            context["time_options"] = introducer == "time"
            context["coproc_state"] = ""
            context["assignment"] = "start"
            i += len(introducer)
            continue
        if context["command_start"] and _shell_keyword_at(line, i, "{"):
            context["word_start"] = True
            context["command_start"] = True
            context["time_options"] = False
            context["coproc_state"] = ""
            context["function_state"] = ""
            context["assignment"] = "start"
            i += 1
            continue

        case_stack = context["case_stack"]
        case_state = case_stack[-1] if case_stack else ""
        if context["command_start"] and _shell_keyword_at(line, i, "case") and case_state in ("", "body"):
            case_stack.append("await_in")
            context["word_start"] = False
            context["command_start"] = False
            context["time_options"] = False
            context["coproc_state"] = ""
            context["assignment"] = "invalid"
            i += 4
            continue
        if context["word_start"] and case_state == "await_in" and _shell_keyword_at(line, i, "in"):
            case_stack[-1] = "pattern"
            context["word_start"] = False
            context["command_start"] = False
            context["assignment"] = "invalid"
            i += 2
            continue
        if context["command_start"] and case_state and _shell_keyword_at(line, i, "esac"):
            case_stack.pop()
            context["word_start"] = False
            context["command_start"] = False
            context["assignment"] = "invalid"
            i += 4
            continue
        if case_state == "pattern" and c == "[":
            stack.append(_new_opaque("case_class"))
            i += 1
            continue
        if case_state == "pattern" and c == "(" and context["word_start"]:
            i += 1
            continue
        if case_state == "pattern" and c == ")":
            case_stack[-1] = "body"
            context["word_start"] = True
            context["command_start"] = True
            context["assignment"] = "start"
            i += 1
            continue
        if case_state == "body" and (
            line.startswith(";;&", i) or line.startswith(";&", i) or line.startswith(";;", i)
        ):
            case_stack[-1] = "pattern"
            context["word_start"] = True
            context["command_start"] = True
            context["assignment"] = "start"
            i += 3 if line.startswith(";;&", i) else 2
            continue

        if lex == "shell" and context["kind"] in ("command", "process", "array") and c == ")":
            _finish_shell(stack, word_starts_after_close=False)  # word-form close
            i += 1
            continue
        if lex == "shell" and context["kind"] == "group" and c == ")":
            _finish_shell(stack, word_starts_after_close=True)  # ordinary group close
            i += 1
            continue
        if lex == "shell" and context["kind"] == "backtick" and c == "`":
            _finish_shell(stack, word_starts_after_close=False)
            i += 1
            continue

        if c == "#" and context["word_start"]:
            return line[:i], line[i:], stack, "".join(heredoc[:i])
        if line.startswith("$((", i):
            context["word_start"] = False
            context["command_start"] = False
            context["assignment"] = "invalid"
            stack.append(_new_opaque("arithmetic"))
            i += 3
            continue
        if line.startswith("${", i):
            context["word_start"] = False
            context["command_start"] = False
            context["assignment"] = "invalid"
            stack.append(_new_opaque("parameter"))
            i += 2
            continue
        if line.startswith("$(", i):
            context["word_start"] = False
            context["command_start"] = False
            context["assignment"] = "invalid"
            stack.append(_new_shell("command"))
            i += 2
            continue
        if c in "<>" and i + 1 < len(line) and line[i + 1] == "(":
            context["word_start"] = False
            context["command_start"] = False
            context["assignment"] = "invalid"
            stack.append(_new_shell("process"))
            i += 2
            continue
        if c in "?*+@!" and i + 1 < len(line) and line[i + 1] == "(":
            context["word_start"] = False
            context["command_start"] = False
            context["assignment"] = "invalid"
            stack.append(_new_opaque("extglob"))
            i += 2
            continue
        if c == "`":
            context["word_start"] = False
            context["command_start"] = False
            context["assignment"] = "invalid"
            stack.append(_new_shell("backtick"))
            i += 1
            continue
        if c == "(":
            is_array = context["assignment"] == "equals"
            context["word_start"] = not is_array
            context["assignment"] = "start" if not is_array else "invalid"
            stack.append(
                _new_shell("array", command_start=False) if is_array else _new_shell("group")
            )
            i += 1
            continue
        if c == ")":
            context["word_start"] = True
            context["command_start"] = True
            context["assignment"] = "start"
            i += 1
            continue
        if c in " \t":
            if context["coproc_state"] == "reading_name":
                context["coproc_state"] = "after_name"
                context["command_start"] = True
            if context["function_state"] == "reading_name":
                context["function_state"] = "after_name"
                context["command_start"] = True
            context["word_start"] = True
            context["assignment"] = "start"
            i += 1
            continue
        if c in ";&|<>":
            context["word_start"] = True
            context["command_start"] = context["kind"] != "array"
            context["time_options"] = False
            context["coproc_state"] = ""
            context["function_state"] = ""
            context["assignment"] = "start"
            i += 1
            continue

        if context["function_state"] in ("await_name", "reading_name"):
            context["function_state"] = "reading_name"
            context["word_start"] = False
            context["command_start"] = True
            context["assignment"] = "invalid"
            i += 1
            continue

        if context["coproc_state"] in ("await_first", "reading_name"):
            context["coproc_state"] = "reading_name"
            context["word_start"] = False
            context["command_start"] = True
            context["assignment"] = "invalid"
            i += 1
            continue

        _advance_assignment(context, c)
        context["word_start"] = False
        context["command_start"] = False
        context["time_options"] = False
        i += 1

    return line, "", stack, "".join(heredoc)


def _code_comment_of(line):
    """Split one line using a fresh root context for callers that need no continuity."""
    code, comment, _, _ = _code_comment_state(line)
    return code, comment


def _code_of(line):
    """The line with its lexically recognized comment removed for heredoc detection."""
    return _code_comment_of(line)[0]


def _comment_of(line):
    """The line's `dead-negation-ok` comment, or "" when it has none. Narrowest starter set."""
    return _scan_comment(line, ())[1]


def offenders(root):
    """Blocks are delimited by the `@test` lines themselves: a block runs from its own `@test … {`
    line to the line before the next one, or to end of file.

    Brace counting is gone, and that is the point. Attempts to track `{`/`}` depth were broken by
    braces carried as data and by quote state crossing lines. Tracking shell quoting line by line
    with a regex cannot be made sound; every fix for one data shape opened another. `@test` lines
    cannot be data: bats requires them at the top level and
    rewrites them during preprocessing, and this file's own fixtures go to lengths to avoid writing
    one accidentally. So they are what delimits a block, and no test body content can move the
    boundary.

    The cost is that anything between a block's real closing brace and the next `@test` line is
    scanned as if it were inside the block. A bare `!` at file scope is just as suspect, so this
    errs toward reporting rather than toward the silent truncation it replaces."""
    found = []
    for path in sorted(pathlib.Path(root).glob("*.bats")):
        raw_lines = path.read_text().split("\n")
        lines = strip_heredocs(raw_lines)

        opens = [i for i, line in enumerate(lines) if TEST_OPEN.match(line)]
        for n, start in enumerate(opens):
            stop = opens[n + 1] if n + 1 < len(opens) else len(lines)
            found.extend(offenders_in_test(lines[start:stop], path, start + 1))
    return found


def main():
    if len(sys.argv) != 2:
        print(__doc__.strip())
        return 2
    found = offenders(sys.argv[1])
    if found:
        print(
            "a bare `!`-negated command in a .bats file: set -e ignores its status, and whether "
            "anything downstream consumes it is a question about the shell's parse tree that this "
            "check deliberately does not try to answer (issue #157). Use the `refute` helper or an "
            "if/false pair, or annotate the line `# dead-negation-ok: <reason>`: "
            + "; ".join(found)
        )
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
