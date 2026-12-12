#!/usr/bin/env bash
# loop-guard.sh  (PreToolUse hook; reads the hook JSON on stdin)
#
# Denies these review-loop violations before the tool call runs:
#   G1  an Agent dispatch of a copilot-tools role that passes `name` or `model` (SKILL.md rule 1);
#   G2  a copilot-tools leaf role (agent_type copilot-tools:*) that writes to GitHub through
#       gh api, or runs a gh command outside the leaf read allowlist (LEAF_READS);
#   G3  the main session (no agent_id) running `git push`, a gh api write to the PR's reviews,
#       review comments, threads or reviewer requests, or `gh pr comment|review` or
#       `gh pr ... --add-reviewer`, while a copilot-review-loop-<pr>.json state file exists in the
#       common git dir of the hook cwd or in one of its worktrees/*/ dirs (SKILL.md rules 2 and
#       4); close-round.sh is the path.
#   A gh api graphql call that reads its query from a file (`query=@...`) or from `--input` counts
#   as a write for G2 and as a review-surface write for G3, because its target is unknown.
#
# Fail-open: the script exits 0 on every path and prints nothing unless it denies. A missing
# python3, unparsable input or a failed git call allows the call. A deny is one
# hookSpecificOutput JSON object on stdout.
#
# Position rule: a Bash command counts only per simple command, split on && || ; ;; | & ( )
# <( >( and newline, and only when its first token, after leading shell reserved words and
# VAR=value words, is `git` or `gh`. Text inside quotes (a quote may span lines), backticks, a
# heredoc body, a `#` comment or the words of a NAME=( ... ) array, a `$(...)` among them
# included, is never a command, so `git commit -m "git push"` and `rg 'git push'` pass; any other
# unquoted `$(...)` or `(...)` body is checked as a command list. Wrapper commands (`env`,
# `command`, `exec`, `bash -c`) are not seen through.
#
# Fast path: bash matches the raw stdin text before any other process starts, and returns unless
# the tool is Bash or Agent and, for Bash, the text holds `git` or `gh` as a word; a JSON `\n`,
# `\r` or `\t` escape counts as a word boundary. The match also runs on the text with quotes and
# backslashes removed, so a command name written as g\h, 'g'h or gi\t still reaches python3. A
# false match only costs the python3 pass, which decides alone.

IFS= read -r -d '' input
tool_re='"tool_name"[[:space:]]*:[[:space:]]*"(Bash|Agent)"'
word_re='(^|[^[:alnum:]_]|\\[nrt])(git|gh)([^[:alnum:]_]|$)'
[[ ${input} =~ ${tool_re} ]] || exit 0
bare=${input//[\"\'\\]/}
[[ ${BASH_REMATCH[1]} == Agent || ${input} =~ ${word_re} || ${bare} =~ ${word_re} ]] || exit 0

python3 -I -c '
import glob, json, os, re, shlex, subprocess, sys

G1 = ("Dispatch copilot-tools roles with subagent_type only: a name or model argument defeats "
      "the role definition (review-loop SKILL.md, operating rule 1).")
G2 = ("copilot-tools leaf roles never write to GitHub: this gh call changes GitHub state. "
      "Return the finding to the orchestrator instead.")
G3 = ("A review loop is live for this repository: push and post review replies through "
      "close-round.sh (review-loop SKILL.md, rules 2 and 4), or end the loop first.")

VALUE_FLAGS = {"-X", "--method", "-f", "-F", "--field", "--raw-field", "-H", "--header",
               "--input", "-q", "--jq", "-t", "--template", "--hostname", "--cache", "-p",
               "--preview"}
WRITE_FLAGS = {"-f", "-F", "--field", "--raw-field", "--input"}
# git global options that take the next word as their value.
GIT_VALUE_OPTS = {"-C", "-c", "--git-dir", "--work-tree", "--namespace", "--config-env",
                  "--attr-source"}
# The loop surface of a gh api write: PR reviews, review comments, threads, reviewer requests.
REVIEW_SURFACE = re.compile(r"pulls/(?:[^/?\s]+/)?(?:comments|reviews|requested_reviewers)"
                            r"|PullRequestReview|ReviewThread|[Rr]equestReviews")
# Leaf read allowlist: G2 denies every other gh command, a new or unknown one included.
# None = any subcommand. gh api has its own write test.
LEAF_READS = {"pr": {"list", "status", "checkout", "checks", "diff", "view"},
              "issue": {"list", "status", "view"}, "run": {"list", "view", "watch"},
              "repo": {"view"}, "release": {"list", "view"}, "workflow": {"list", "view"},
              "auth": {"status"}, "search": None, "status": None, "help": None, "version": None,
              "--version": None}
# Shell words after which the next word is in command position.
RESERVED = {"if", "then", "elif", "else", "do", "while", "until", "!", "{", "time", "coproc",
            "function"}
# The scan runs on a line whose ((...)), $((...)) and $[...] arithmetic mask_arith has blanked,
# so a << inside arithmetic that closes on the same line does not open a heredoc (ponytail:
# arithmetic that spans lines is not masked). Quoted text and escapes match first, so only a
# heredoc operator outside quotes sets group 2, and only a # that starts a word outside quotes
# sets group 3 (a comment to the line end). Group 2 is the whole delimiter word: quoted, escaped
# and plain segments joined (E"OF", E\OF, "END DOC"), unquoted later as the shell does. It starts
# with a letter, underscore, quote or backslash (ponytail: an unquoted digit delimiter such as
# `<<123` is not recognized). Group 1 is unused.
# Group 4 is a quote still open at the line end; drop_heredoc_bodies carries it to later lines.
HEREDOC_OP = re.compile(r"\x27[^\x27]*\x27|\"(?:\\.|[^\"\\])*\"|\\.|<<<"
                        r"|<<-?[ \t]*()((?=[A-Za-z_\x27\"\\])(?:\x27[^\x27]*\x27"
                        r"|\"(?:\\.|[^\"\\])*\"|\\.|[^\s;&|<>()\x27\"\\])+)"
                        r"|(?<![^\s;&|()])(#.*)|(\x27[^\x27]*$|\"(?:\\.|[^\"\\])*$)")
QUOTE_END = {"\x27": re.compile(r"[^\x27]*\x27"), "\"": re.compile(r"(?:\\.|[^\"\\])*\"")}


def deny(reason):
    print(json.dumps({"hookSpecificOutput": {"hookEventName": "PreToolUse",
                                             "permissionDecision": "deny",
                                             "permissionDecisionReason": reason}}))
    sys.exit(0)


def mask_arith(line):
    # Blanks each ((...)) and $[...] outside quotes that closes on the same line, by bracket
    # depth, any nesting included. A (( that does not close as )) on the line is a pair of
    # subshells or arithmetic that spans lines, and it stays as is.
    out, i, quote = list(line), 0, None
    while i < len(line):
        c = line[i]
        if quote:
            if c == "\\" and quote == "\"":
                i += 2
                continue
            quote = None if c == quote else quote
            i += 1
            continue
        if c in "\x27\"":
            quote, i = c, i + 1
            continue
        if c == "\\":
            i += 2
            continue
        pair = "()" if line.startswith("((", i) else "[]" if line.startswith("$[", i) else ""
        if not pair:
            i += 1
            continue
        depth, end = 0, None
        for j in range(i, len(line)):
            depth += (line[j] == pair[0]) - (line[j] == pair[1])
            if depth == 0 and line[j] == pair[1]:
                end = j
                break
        if end is None or (pair == "()" and line[end - 1] != ")"):
            i += 2
            continue
        out[i:end + 1] = " " * (end + 1 - i)
        i = end + 1
    return "".join(out)


def drop_heredoc_bodies(text):
    out, ends, open_quote = [], [], None
    for line in text.split("\n"):
        if ends:
            word, dash = ends[0]  # <<- removes leading tabs only; <<WORD needs an exact line
            if (line.lstrip("\t") if dash else line) == word:
                ends.pop(0)
            continue
        pos = 0
        if open_quote:
            m = QUOTE_END[open_quote].match(line)
            if not m:
                out.append(line)
                continue
            pos, open_quote = m.end(), None
        for m in HEREDOC_OP.finditer(line[:pos] + mask_arith(line[pos:]), pos):
            if m[4]:
                open_quote = m[4][0]
            if m[3]:
                line = line[:m.start()]
                break
            if m[2]:
                try:
                    word = shlex.split(m[2])[0]  # quote removal, as the shell does
                except (ValueError, IndexError):
                    word = m[2]
                ends.append((word, m[0].startswith("<<-")))
        out.append(line)
    return "\n".join(out)


def simple_commands(text):
    text = drop_heredoc_bodies(text)
    lex = shlex.shlex(text, posix=True, punctuation_chars=";&|<>()\n")
    lex.whitespace, lex.whitespace_split, lex.commenters = " \t\r", True, ""
    cmd, array, prev = [], 0, ""
    for tok in lex:
        punct = set(tok) <= set(";&|()\n") or (set(tok) <= set("<>(") and "(" in tok)
        if array:  # the words of a NAME=( ... ) array assignment are not a command
            # array counts the parens still open; only a $( or <( / >( opens one inside it, so a
            # quoted ( stays a word. The array ends at the ) that brings the count to zero.
            closed = None
            if set(tok) <= set(";&|()<>\n"):  # also `)>` and `)<`, a ) joined to a redirect
                for i, ch in enumerate(tok):
                    if ch == "(" and (prev.endswith("$") or tok[i - 1:i] in ("<", ">")):
                        array += 1
                    elif ch == ")":
                        array -= 1
                        if array == 0:
                            closed = i
                            break
            prev = tok
            if closed is None:
                continue
            if not tok[closed + 1:].strip(" \t"):
                continue  # a bare ) ends the array; the assignment command goes on
            yield cmd  # an operator joined to the ) (`);`, `)&&(`) ends the command
            cmd = []
            continue
        if tok == "(" and cmd and cmd[-1].endswith("="):
            array, prev = 1, ""
        elif punct:
            yield cmd
            cmd = []
        else:
            cmd.append(tok)
    yield cmd


def split_short(args):
    # pflag short flags: a cluster such as -iXDELETE or an attached value such as -X=DELETE or
    # -fbody=x becomes separate words (-i, -X, DELETE), so the checks below see one form.
    out = []
    for a in args:
        if not a.startswith("-") or a.startswith("--") or len(a) <= 2:
            out.append(a)
            continue
        for j in range(1, len(a)):
            flag = "-" + a[j]
            out.append(flag)
            if flag in VALUE_FLAGS:
                rest = a[j + 1:]
                rest = rest[1:] if rest.startswith("=") else rest
                if rest:
                    out.append(rest)
                break
    return out


def gh_api(args):
    args = split_short(args)
    method, endpoint, i = "", None, 1
    while i < len(args):
        a = args[i]
        if a in ("-X", "--method") and i + 1 < len(args):
            method = args[i + 1]
        elif a.startswith("--method="):
            method = a[9:]
        if a in VALUE_FLAGS:
            i += 1
        elif not a.startswith("-") and endpoint is None:
            endpoint = a
        i += 1
    g2 = method.upper() in ("POST", "PATCH", "PUT", "DELETE")
    # The graphql API path is graphql (or api/graphql on GitHub Enterprise), with or without a
    # leading or trailing slash or a scheme (any case) and host; a query string, a fragment and
    # letter case do not change it, and a longer path is REST.
    path = re.split(r"[?#]", endpoint or "", maxsplit=1)[0]
    path = re.sub(r"(?i)^https?://[^/]+", "", path)
    gql = path.strip("/").lower() in ("graphql", "api/graphql")
    if gql:
        if any("query=@" in a or a == "--input" or a.startswith("--input=") for a in args):
            return True, True  # the query is in a file: its target is unknown, so fail closed
        g2 = g2 or any("mutation" in a for a in args)
    elif not method:
        # gh api sends POST when fields are given and no method is set.
        g2 = any(a in WRITE_FLAGS or a.startswith(("--field=", "--raw-field=", "--input="))
                 for a in args)
    # A REST call reaches the review surface only through its endpoint; graphql names it in
    # the query, so its arguments are scanned.
    surface = args if gql else [endpoint or ""]
    return g2, g2 and any(REVIEW_SURFACE.search(a) for a in surface)


def classify(text):
    hits = set()
    try:
        commands = list(simple_commands(text))
    except ValueError:
        return hits
    for cmd in commands:
        while cmd and cmd[0] in RESERVED:
            # NAME in `function NAME { cmd; }` and `coproc NAME { cmd; }` is not a command.
            skip = 2 if cmd[0] == "function" or (
                cmd[0] == "coproc" and cmd[2:3] and cmd[2] in RESERVED) else 1
            if cmd[0] == "time":  # bash `time [-p] [--] pipeline`; a second -p is a command
                skip += cmd[1:2] == ["-p"]
                skip += cmd[skip:skip + 1] == ["--"]
            cmd = cmd[skip:]
        while cmd and re.match(r"[A-Za-z_][A-Za-z0-9_]*\+?=", cmd[0]):
            cmd = cmd[1:]
        if not cmd:
            continue
        args = cmd[1:]
        if cmd[0] == "git":
            i = 0
            while i < len(args) and args[i].startswith("-"):
                i += 2 if args[i] in GIT_VALUE_OPTS else 1
            if args[i:i + 1] == ["push"]:
                hits.add("g3")
        elif cmd[0] == "gh":
            # A repo flag (-R X, --repo X, -RX, -R=X, --repo=X) may come before the command group.
            while args and (args[0] in ("-R", "--repo") or args[0].startswith(("-R", "--repo="))):
                args = args[2:] if args[0] in ("-R", "--repo") else args[1:]
            sub = args[1] if len(args) > 1 else ""
            if args[:1] == ["api"]:
                g2, g3 = gh_api(args)
                hits |= ({"g2"} if g2 else set()) | ({"g3"} if g3 else set())
            else:
                top = args[0] if args else ""
                if top not in LEAF_READS or (LEAF_READS[top] is not None
                                             and sub not in LEAF_READS[top]):
                    hits.add("g2")
                if top == "pr" and (sub in ("comment", "review") or any(
                        a.startswith("--add-reviewer") for a in args)):
                    hits.add("g3")
    return hits


def loop_live(cwd):
    out = subprocess.run(["git", "-C", cwd or ".", "rev-parse", "--path-format=absolute",
                          "--git-common-dir"], stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                         universal_newlines=True, check=True)  # Python 3.6 arguments
    common = out.stdout.strip()
    paths = (glob.glob(glob.escape(common) + "/copilot-review-loop-*.json")
             + glob.glob(glob.escape(common) + "/worktrees/*/copilot-review-loop-*.json"))
    return any(re.search(r"/copilot-review-loop-[0-9]+\.json$", p) and os.path.isfile(p)
               for p in paths)


try:
    data = json.load(sys.stdin)
    tool, ti = data.get("tool_name"), data.get("tool_input") or {}
    agent_type = data.get("agent_type") or ""
    if tool == "Agent":
        if (ti.get("subagent_type") or "").startswith("copilot-tools:") and (
                ti.get("name") or ti.get("model")):
            deny(G1)
    elif tool == "Bash":
        hits = classify(ti.get("command") or "")
        if "g2" in hits and agent_type.startswith("copilot-tools:"):
            deny(G2)
        if "g3" in hits and not data.get("agent_id") and loop_live(data.get("cwd")):
            deny(G3)
except Exception:
    pass
' <<<"${input}" 2>/dev/null
exit 0
