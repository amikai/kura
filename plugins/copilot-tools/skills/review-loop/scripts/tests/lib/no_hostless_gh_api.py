#!/usr/bin/env python3
"""Reject executable gh api calls that can inherit GH_HOST."""

from __future__ import print_function

import ast
import os
import re
import shlex
import sys

GH_WORDS = {"gh", "${GH}", "$GH"}
SEPARATORS = {";", "&&", "||", "|", "&", "(", "{", "then", "do", "else", "elif"}
PREFIX_WORDS = {"if", "while", "until", "!", "command", "builtin"}
# lib.sh helpers that run their trailing words as a command, keyed to how many of their own
# arguments precede it.
COMMAND_WRAPPERS = {"capture_split": 2}
ASSIGNMENT = re.compile(r"^[A-Za-z_][A-Za-z0-9_]*=")
FALLBACK_API = re.compile(
    r'(?m)(?:^|[;&|]\s*|\$\()\s*(?:(?:if\s+)?(?:!\s+)?capture_split\s+\S+\s+\S+\s+)?'
    r'(?:"\$\{GH\}"|gh)\s+api'
    r'(?!\s+--hostname\s+github\.com(?:\s|$))'
)
FALLBACK_RUN_VIEW = re.compile(
    r'(?m)(?:^|[;&|]\s*|\$\()\s*(?:(?:if\s+)?(?:!\s+)?capture_split\s+\S+\s+\S+\s+)?'
    r'(?:"\$\{GH\}"|gh)\s+run\s+view\b'
    r'(?![^\n;|&]*--repo\s+github\.com/)'
)
HEREDOC = re.compile(r"<<(-?)[ \t]*(['\"]?)([A-Za-z_][A-Za-z0-9_]*)\2")


def strip_heredocs(text):
    lines = text.splitlines(True)
    out = []
    pending = []
    for line in lines:
        if pending:
            delimiter, strip_tabs = pending[0]
            candidate = line.rstrip("\r\n")
            if strip_tabs:
                candidate = candidate.lstrip("\t")
            out.append("\n")
            if candidate == delimiter:
                pending.pop(0)
            continue
        out.append(line)
        for match in HEREDOC.finditer(line):
            pending.append((match.group(3), bool(match.group(1))))
    return "".join(out)


def strip_comments(text):
    out = []
    quote = None
    i = 0
    token_start = True
    while i < len(text):
        ch = text[i]
        if quote == "'":
            out.append(ch)
            if ch == "'":
                quote = None
            i += 1
            continue
        if quote == '"':
            out.append(ch)
            if ch == "\\" and i + 1 < len(text):
                out.append(text[i + 1])
                i += 2
                continue
            if ch == '"':
                quote = None
            i += 1
            continue
        if ch == "'" or ch == '"':
            quote = ch
            out.append(ch)
            token_start = False
            i += 1
            continue
        if ch == "#" and token_start:
            end = text.find("\n", i)
            if end < 0:
                break
            out.append("\n")
            i = end + 1
            token_start = True
            continue
        out.append(ch)
        token_start = ch.isspace() or ch in ";|&(){}"
        i += 1
    return "".join(out)


def extract_dollar_substitution(text, start):
    depth = 1
    quote = None
    i = start + 2
    body_start = i
    while i < len(text):
        ch = text[i]
        if quote == "'":
            if ch == "'":
                quote = None
            i += 1
            continue
        if quote == '"':
            if ch == "\\":
                i += 2
                continue
            if ch == '"':
                quote = None
                i += 1
                continue
            if text.startswith("$(", i):
                _, i = extract_dollar_substitution(text, i)
                continue
            i += 1
            continue
        if ch in "'\"":
            quote = ch
            i += 1
            continue
        if ch == "\\":
            i += 2
            continue
        if text.startswith("$(", i):
            depth += 1
            i += 2
            continue
        if ch == ")":
            depth -= 1
            if depth == 0:
                return text[body_start:i], i + 1
        i += 1
    return text[body_start:], len(text)


def split_substitutions(text):
    outer = []
    nested = []
    quote = None
    i = 0
    while i < len(text):
        ch = text[i]
        if quote == "'":
            outer.append(ch)
            if ch == "'":
                quote = None
            i += 1
            continue
        if ch == '"':
            outer.append(ch)
            if text.startswith("$(", i):
                body, end = extract_dollar_substitution(text, i)
                nested.append(body)
                outer.append(" ")
                i = end
                continue
            if ch == "`":
                end = text.find("`", i + 1)
                if end >= 0:
                    nested.append(text[i + 1:end])
                    outer.append(" ")
                    i = end + 1
                    continue
            if ch == "\\" and i + 1 < len(text):
                outer.extend((ch, text[i + 1]))
                i += 2
                continue
            if ch == '"':
                quote = None
            i += 1
            continue
        if ch == "\\" and i + 1 < len(text):
            outer.extend((ch, text[i + 1]))
            i += 2
            continue
        if ch == "'":
            quote = "'"
            outer.append(ch)
            i += 1
            continue
        if ch == '"':
            quote = '"'
            outer.append(ch)
            i += 1
            continue
        if text.startswith("$(", i):
            body, end = extract_dollar_substitution(text, i)
            nested.append(body)
            outer.append(" ")
            i = end
            continue
        if ch == "`":
            end = text.find("`", i + 1)
            if end >= 0:
                nested.append(text[i + 1:end])
                outer.append(" ")
                i = end + 1
                continue
        outer.append(ch)
        i += 1
    return "".join(outer), nested


def shell_tokens(text):
    text = text.replace("\\\n", " ").replace("\n", " ; ")
    lexer = shlex.shlex(text, posix=True, punctuation_chars=";&|(){}")
    lexer.whitespace_split = True
    lexer.commenters = ""
    return list(lexer)


def fallback_shell_failures(text):
    failures = []
    failures.extend(match.group(0) for match in FALLBACK_API.finditer(text))
    failures.extend(match.group(0) for match in FALLBACK_RUN_VIEW.finditer(text))
    return failures


def shell_failures(text, executed_python=None):
    if executed_python is None:
        executed_python = set()
    stripped = strip_comments(strip_heredocs(text))
    outer, nested = split_substitutions(stripped)
    failures = []
    for body in nested:
        failures.extend(shell_failures(body, executed_python))
    try:
        tokens = shell_tokens(outer)
    except ValueError:
        return failures + fallback_shell_failures(stripped)
    command_position = True
    i = 0
    while i < len(tokens):
        token = tokens[i]
        if token in SEPARATORS:
            command_position = True
            i += 1
            continue
        if command_position and (token in PREFIX_WORDS or ASSIGNMENT.match(token)):
            i += 1
            continue
        if command_position and token in COMMAND_WRAPPERS:
            i += 1 + COMMAND_WRAPPERS[token]
            continue
        if command_position and token in {"python", "python3"}:
            if i + 2 < len(tokens) and tokens[i + 1] == "-c":
                match = re.match(r"^\$\{?([A-Za-z_][A-Za-z0-9_]*)\}?$", tokens[i + 2])
                if match:
                    executed_python.add(match.group(1))
            command_position = False
            i += 1
            continue
        if command_position and token in GH_WORDS and i + 1 < len(tokens) and tokens[i + 1] == "api":
            bound = i + 3 < len(tokens) and tokens[i + 2] == "--hostname" and tokens[i + 3] == "github.com"
            if not bound:
                failures.append(token)
            command_position = False
            i += 2
            continue
        if command_position and token in GH_WORDS and tokens[i + 1:i + 3] == ["run", "view"]:
            end = i + 3
            while end < len(tokens) and tokens[end] not in SEPARATORS:
                end += 1
            args = tokens[i:end]
            try:
                repo_index = args.index("--repo")
                repo_value = args[repo_index + 1]
            except (ValueError, IndexError):
                repo_value = ""
            if not repo_value.startswith("github.com/"):
                failures.append(token)
            command_position = False
            i += 3
            continue
        if command_position:
            command_position = False
        i += 1
    return failures


def python_failures(text):
    try:
        tree = ast.parse(text)
    except SyntaxError:
        return []
    failures = []
    for node in ast.walk(tree):
        if not isinstance(node, (ast.List, ast.Tuple)):
            continue
        values = []
        for item in node.elts:
            if isinstance(item, ast.Constant) and isinstance(item.value, str):
                values.append(item.value)
            else:
                values.append(None)
        if values[:2] == ["gh", "api"] and values[2:4] != ["--hostname", "github.com"]:
            failures.append("gh")
    return failures


def embedded_python_payloads(text, executed):
    for name in executed:
        assignment = re.search(
            r"(?ms)^" + re.escape(name) + r"='(.*?)'[ \t]*$",
            text,
        )
        if assignment:
            yield assignment.group(1)


def iter_files(paths):
    for path in paths:
        if os.path.isfile(path):
            yield path
            continue
        for parent, _, names in os.walk(path):
            for name in names:
                if name.endswith((".sh", ".py")):
                    yield os.path.join(parent, name)


def main():
    failures = []
    for path in iter_files(sys.argv[1:]):
        if not path.endswith((".sh", ".py")):
            continue
        with open(path, encoding="utf-8") as handle:
            text = handle.read()
        if path.endswith(".py"):
            found = python_failures(text)
        else:
            executed_python = set()
            found = shell_failures(text, executed_python)
            for payload in embedded_python_payloads(text, executed_python):
                found.extend(python_failures(payload))
        for _ in found:
            failures.append("{}: hostless gh authority call".format(path))
    if failures:
        print("\n".join(failures))
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
