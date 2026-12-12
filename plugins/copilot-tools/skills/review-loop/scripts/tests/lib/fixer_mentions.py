#!/usr/bin/env python3
"""List every line in the given files that mentions a `fixer`.

Prints `<path>\t<count>` per file (`--counts`, the default) or `<path>:<line>: <text>` per mention
(`--list`, for reading a failure). Judges nothing: the contract is a golden count, checked by
role-boundary-contract.bats.

## Why a golden count and not a rule

The `review-fixer` role has no agent definition; its work is the orchestrator's Step 4. The thing
worth preventing is a later edit quietly putting the role back — as an agent definition, or as an
instruction in prose that reads like routing. Rule-based detectors can be bypassed; the examples
below explain why this check uses a golden count:

  1. A BLACKLIST of dispatch verbs (`dispatch ... fixer`, `back to ... fixer`, `subagent_type`).
     Defeated by "Invoke `review-fixer` for Step 4", "Use the review-fixer agent to apply accepted
     fixes", "Ask copilot-tools:review-fixer to commit the patch". The ways to phrase an
     instruction are open-ended.

  2. A WHITELIST of history markers over a 200-character window. Symmetric windows mask: a live
     instruction 120 characters after an innocent history marker passes, and inserting
     "Use `review-fixer` to apply accepted fixes." directly above the Roles table passes the whole
     contract test, because a legitimate history marker sits just before that heading.

  3. The same whitelist scoped to the SENTENCE. Fails in both directions at once: "Use the
     former `review-fixer` role to apply accepted fixes." carries a marker word incidentally and
     passes, a markdown list item with no sentence-ending punctuation merges into a neighbouring
     history sentence and passes, and "The removed `review-fixer` owned Step 4." — legitimate
     history — is flagged because `removed` is not one of the listed markers.

The pattern is that any rule distinguishing "history" from "instruction" is a natural-language
judgement, and a regex cannot make it in either direction. So this makes no judgement. It counts.
Every existing mention is recorded in the golden fixture; adding one fails the contract, and the
author has to update the fixture deliberately and say why in the commit. That is exactly the
property the rule-based versions reach for: putting the role back becomes an explicit act
rather than an edit that slips through.

The unit is the MATCH, not the line -- see `mentions()`. Counting lines would let a second mention
be appended to a line that already has one, which is a single-edit bypass.

Known and accepted limit: deleting one legitimate mention while adding one instruction leaves the
count unchanged. That takes two coordinated edits and is visible in the diff, where the rule-based
versions fail to a single careless one.
"""

import html
import os
import re
import sys
import unicodedata
from html.parser import HTMLParser

import markdown_blocks as blocks

MENTION = re.compile(r"(?:review-)?fixer", re.IGNORECASE)

# Characters that render as nothing and split a word for a naive matcher. `fix\u00ader` with a soft
# hyphen in the middle reads as "fixer" to every human and to markdown, and a naive matcher misses
# it. Stripping them closes the class rather than the one character.
# `unicodedata.category(c) == "Cf"` covers soft hyphen, the zero-width family, the bidirectional
# controls and the BOM in one test.
INVISIBLE = "".join(chr(c) for c in range(0x110000) if unicodedata.category(chr(c)) == "Cf")
INVISIBLE_RE = re.compile(f"[{re.escape(INVISIBLE)}]")


class _Visible(HTMLParser):
    """Everything a reader sees, with tags and comments dropped.

    Markup that renders as nothing between two characters of a word is a hiding place:
    `review-fi<!-- x -->xer` and `review-fi<span></span>xer` both read as `review-fixer` on the page
    and a plain matcher finds nothing -- the same single-edit bypass the character references and
    the soft hyphen are, one layer further out.

    A REGEX for this is refused: `</?[A-Za-z][^<>]*>` ends at the first `>`, so
    `<span title=">" ></span>` leaves `" ></span>` behind and the bypass survives one attribute
    later.
    Quoting, attribute grammar and tag boundaries are what a tokenizer already knows, and `html.parser`
    is stdlib. It also carries state across `feed` calls, so a tag split across lines still drops --
    which is why the whole file is fed at once rather than line by line.

    Dropping every tag is deliberate and wider than the shapes that show it: this matcher
    wants what a reader sees, and a tag never contributes a letter to a word. The cost is that two
    words separated only by a tag fuse, which can only ADD a match -- and a new match is a
    golden-count change someone has to make deliberately, which is what this contract is for.
    """

    def __init__(self):
        super().__init__(convert_charrefs=True)
        self.text = []

    def handle_data(self, data):
        self.text.append(data)


# Markdown code -- a fenced block, or an inline span between backtick runs -- renders VERBATIM, so
# markup inside it is text a reader sees rather than markup that disappears. Stripping tags there
# would reverse this matcher's own rule: ``Use `<review-fixer>` for Step 4`` shows `<review-fixer>`
# on the page, and `_Visible` would drop it as a tag and leave the golden count unchanged -- a
# single-edit bypass of the contract, in the one construct whose whole purpose is showing markup
# literally.
#
# The FENCE half is a line scanner, not a regex. The obvious regex folds the opener's indentation
# into a backreference for the closer (so a legal closer indented differently is missed), lets a
# closer carry trailing text, and accepts a backtick opener whose info string contains a backtick
# -- which opens no fence at all. Each error runs the "code" region past where it really ends, and
# everything swallowed into it keeps its markup: a later
# `review-fi<span></span>xer` below such a point reads as `review-fixer` on the page while the
# detector holds the span and counts nothing. The rules, from CommonMark v0.31.2 §4.5:
#
#   * An opener is 0-3 spaces of indentation then three or more backticks or tildes. A BACKTICK
#     opener's info string may not contain a backtick; a tilde opener's may.
#   * A closer is 0-3 spaces -- its own, unrelated to the opener's -- then the same character, at
#     least as long, and nothing but whitespace after it.
#   * An unclosed fence runs to the end of the document.
CODE_SPAN = re.compile(r"(?<!`)(?P<t>`+)(?!`)(?:[^\n]|\n(?![ \t]*\n))+?(?<!`)(?P=t)(?!`)")


def _fence_spans(text):
    """`(start, end)` for every fenced block in `text`, in order."""
    return blocks.spans(text, "fence")


# A BACKSLASH-ESCAPED backtick is a literal backtick, not a delimiter (CommonMark 2.4). Treating
# one as a delimiter would open a "span" around markup a reader sees as ordinary prose:
# `` Use \`review-fi<span></span>xer\` `` renders with visible backticks and no code, so the span
# must be stripped and the mention counted.
# Neutralised for the SEARCH only, one character per character, so every offset still indexes the
# original text.
ESCAPED_BACKTICK = re.compile(r"(?<!\\)((?:\\\\)*)\\`")


def _mask_escaped_backticks(text):
    return ESCAPED_BACKTICK.sub(lambda m: m.group(1) + "\\x", text)


# A CommonMark indented code block: four spaces of indentation, opening where no paragraph is in
# progress, running to the next non-blank line indented less than four. Inside one, markup is not
# markup -- the page shows `<review-fixer>` verbatim -- so a split-word mention there must not be
# stripped as an HTML tag, as it must not be inside a fence. `    Use <review-fixer> for Step 4.`
# under a blank line renders the role name in plain sight and must count.
#
# Classification is delegated to the shared block scanner, which resolves indentation relative to
# active containers and paragraph state. List-first indented code is code; an indented continuation
# of an existing list-item paragraph remains prose.
def _indent_code_spans(text, fenced):
    """`(start, end)` for every container-aware indented code block in `text`."""
    del fenced  # Fence precedence is already part of the shared scanner.
    return blocks.spans(text, "indented")


# CommonMark parses NO inline anything inside raw HTML, so a backtick in a tag's attribute or
# inside an HTML comment is content, not a code-span delimiter. Left as delimiters, they pair with
# each other or with prose backticks and mask the text between them: `review-fi<span title="`x`">
# </span>xer` and `review-fi<!-- `x` -->xer` both render as `review-fixer` on the page and must
# count: each is a single-edit bypass of "any new mention fails", from the one construct where a
# backtick is guaranteed to be content.
#
# Masked to a space rather than removed, so every offset still indexes the original text.
class _MarkupExtents(HTMLParser):
    """`(start, end)` for every HTML tag and comment in the text fed."""

    def __init__(self, text):
        super().__init__(convert_charrefs=True)
        self._text = text
        lines = text.split("\n")
        self._starts = [0]
        for line in lines[:-1]:
            self._starts.append(self._starts[-1] + len(line) + 1)
        self.extents = []

    def _start(self):
        line, col = self.getpos()
        return self._starts[line - 1] + col if line - 1 < len(self._starts) else None

    def _record_raw(self, raw):
        start = self._start()
        if start is not None and raw:
            self.extents.append((start, start + len(raw)))

    def _record_to(self, closer):
        start = self._start()
        if start is None:
            return
        end = self._text.find(closer, start)
        self.extents.append((start, len(self._text) if end < 0 else end + len(closer)))

    def handle_starttag(self, tag, attrs):
        self._record_raw(self.get_starttag_text())

    def handle_startendtag(self, tag, attrs):
        self._record_raw(self.get_starttag_text())

    def handle_endtag(self, tag):
        self._record_to(">")

    def handle_comment(self, data):
        self._record_to("-->")


def _mask_markup_backticks(text):
    """`text` with every backtick inside a tag or comment replaced by a space, same length."""
    scanner = _MarkupExtents(text)
    try:
        scanner.feed(text)
        scanner.close()
    except Exception:
        # A body html.parser cannot read is not a reason to stop counting: leave the text alone and
        # let the code-span rules see it unmasked.
        return text
    if not scanner.extents:
        return text
    chars = list(text)
    for start, end in scanner.extents:
        for i in range(start, min(end, len(chars))):
            if chars[i] == "`":
                chars[i] = " "
    return "".join(chars)


def _code_segments(text):
    """`text` split into `(kind, chunk)` pairs at code and raw-block boundaries."""
    code_spans = list(_fence_spans(text))
    code_spans += _indent_code_spans(text, code_spans)
    raw_spans = blocks.spans(text, "comment") + blocks.spans(text, "html")
    searchable = _mask_markup_backticks(_mask_escaped_backticks(text))

    for start, end in blocks.inline_regions(text):
        for match in CODE_SPAN.finditer(searchable[start:end]):
            code_spans.append((start + match.start(), start + match.end()))

    spans = [(start, end, "code") for start, end in code_spans]
    spans += [(start, end, "raw") for start, end in raw_spans]
    spans.sort()
    out, at = [], 0
    for start, end, kind in spans:
        if start < at:
            continue
        if start > at:
            out.append(("prose", text[at:start]))
        out.append((kind, text[start:end]))
        at = end
    if at < len(text):
        out.append(("prose", text[at:]))
    return out


COMMONMARK_BANG_MARKUP = re.compile(
    r"<!--(?!>|->)(?:[^-]|-(?!-))*-->"
    r"|<!\[CDATA\[[\s\S]*?\]\]>"
    r"|<![A-Z]+[ \t\n\v\f\r]+[^>]*>"
    r"|<!"
)


def _protect_invalid_bang_markup(text):
    """Expose invalid CommonMark `<!` forms to HTMLParser as visible prose."""
    return COMMONMARK_BANG_MARKUP.sub(
        lambda match: "&lt;!" if match.group(0) == "<!" else match.group(0), text
    )


def strip_markup(text):
    """`text` with HTML tags and comments removed OUTSIDE code, line structure preserved."""
    pieces = []
    for kind, chunk in _code_segments(text):
        if kind == "code":
            pieces.append(chunk)
            continue
        parser = _Visible()
        parser.feed(_protect_invalid_bang_markup(chunk) if kind == "prose" else chunk)
        parser.close()
        pieces.append("".join(parser.text))
    return "".join(pieces)


# Markdown inline markup renders away exactly as HTML markup does: `review-fi**xer**` and
# `review-fi[xer](url)` both read as `review-fixer` on the page and must count, though the letters
# are not adjacent in the source. Links collapse to their text (the target is not visible prose);
# emphasis, strikethrough and code delimiters are dropped.
#
# Same trade as dropping tags, for the same reason: this can only ever FUSE what a reader already
# sees as one word, so it can add a match and never hide one, and an added match is a golden-count
# change someone has to make deliberately.
# All four link forms, not just the inline one: a REFERENCE link renders identically, so
# `review-fi[xer][role]` (full), `review-fi[xer][]` (collapsed) and `review-fi[xer]` (shortcut)
# must count too -- missing any of them is the single-edit re-introduction this whole contract
# exists to stop. The shortcut form is stripped even where no definition exists, where a reader
# does see the brackets: that direction
# only ever FUSES what is already adjacent, so it can add a match and never hide one, which is the
# same trade the paragraph above makes for tags and emphasis.
MD_LINK_INLINE = re.compile(r"\[([^\]]*)\]\([^)]*\)")
MD_LINK_REFERENCE = re.compile(r"\[([^\]]*)\]\[[^\]]*\]")
MD_LINK_SHORTCUT = re.compile(r"\[([^\]]*)\]")
MD_EMPHASIS = re.compile(r"[*_~`]")


def strip_markdown(text):
    """`text` with inline Markdown emphasis and link syntax reduced to what it renders as."""
    # Inline and reference first, shortcut last: the first two consume their trailing `(...)`/`[...]`,
    # and a shortcut pass run before them would eat the text half and leave the target behind.
    for pattern in (MD_LINK_INLINE, MD_LINK_REFERENCE, MD_LINK_SHORTCUT):
        text = pattern.sub(r"\1", text)
    return MD_EMPHASIS.sub("", text)


def normalize(line):
    """Fold a line to what a reader sees: HTML comments and tags removed, character references
    decoded, Markdown emphasis and link syntax reduced, NFKC, invisible formatting characters
    removed, runs of whitespace collapsed. Applied before matching, so a mention cannot hide inside
    a word.

    The decode is first and is the same class of hiding place as the invisible characters below,
    one layer up: GitHub renders Markdown with HTML in it, so `review-fi&#x78;er` reads as
    `review-fixer` on the page while a matcher over the raw text sees neither, which is a
    single-edit bypass of the whole contract. `html.unescape` covers the numeric forms and the named
    ones together, so this closes the class rather than one spelling.
    """
    decoded = strip_markdown(html.unescape(line))
    return " ".join(INVISIBLE_RE.sub("", unicodedata.normalize("NFKC", decoded)).split())


def mentions(path):
    """Every MATCH, not every matching line.

    Counting lines would make the contract bypassable in a single edit: a line that already carries
    a legitimate history mention could have `Use review-fixer …` appended to it and the count would
    not move. That is strictly weaker than the delete-plus-add parity limit named above, which at
    least needs two coordinated edits.
    """
    with open(path, encoding="utf-8") as fh:
        source = fh.read()
    # Markup is stripped from the WHOLE file, not line by line: a tag or a comment may span lines,
    # and a tokenizer fed one line at a time would emit the pieces around it as visible text. The
    # line numbers `--list` reports come from the stripped text, so a mention inside a multi-line
    # tag is reported at the line the tokenizer leaves it on -- close enough to find, and this mode
    # is for reading a failure rather than for machine consumption.
    out = []
    for i, line in enumerate(strip_markup(source).split("\n"), 1):
        flat = normalize(line)
        for _ in MENTION.finditer(flat):
            out.append((i, flat))
    return out


def main(argv):
    mode = "--counts"
    if argv and argv[0] in ("--counts", "--list"):
        mode, argv = argv[0], argv[1:]
    # Paths are reported relative to --root, never by basename: the covered set holds more than one
    # file called README.md, and keying the golden on the basename would collapse them into one
    # ambiguous row. Relative paths also make the fixture readable as a map of what is covered.
    #
    # BOTH sides are canonicalised, not just the file. Resolving only the file produces paths like
    # `../../private/tmp/…/copilot-tools/…` for a checkout under a symlinked directory -- on macOS
    # `/tmp` is a symlink to `/private/tmp`, so every path in the golden would mismatch at once and
    # the contract would fail for a reason that has nothing to do with its subject.
    root = None
    if argv and argv[0] == "--root":
        root, argv = os.path.realpath(argv[1]), argv[2:]
    if not argv:
        print(
            "usage: fixer_mentions.py [--counts|--list] [--root DIR] <file>...", file=sys.stderr
        )
        return 2
    for path in argv:
        shown = os.path.relpath(os.path.realpath(path), root) if root else path
        found = mentions(path)
        if mode == "--counts":
            print(f"{shown}\t{len(found)}")
        else:
            for lineno, text in found:
                print(f"{shown}:{lineno}: {text}")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
