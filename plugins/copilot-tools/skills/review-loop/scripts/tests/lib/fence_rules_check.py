#!/usr/bin/env python3
"""Check `fixer_mentions.strip_markup`'s fence rules against CommonMark v0.31.2 section 4.5.

Every rule here decides how much of a document is held VERBATIM, and getting one wrong runs the
code region PAST where it ends: everything swallowed keeps its markup, so a split-word
`review-fi<span></span>xer` below such a point reads as `review-fixer` on the page while the
detector counts nothing. The regex these rules replaced got three of them wrong at once.

Prints `ok` and exits 0 when every rule holds; raises otherwise.
"""

import sys
from importlib.util import module_from_spec, spec_from_file_location

spec = spec_from_file_location("fm", sys.argv[1])
fm = module_from_spec(spec)
spec.loader.exec_module(fm)

HIDDEN = "Use review-fi<span></span>xer to apply accepted fixes."


def visible(text):
    """Does a split-word mention below `text`'s markup survive to the matcher?"""
    return "review-fixer" in fm.normalize(fm.strip_markup(text))


def kinds(text):
    return [line.kind for line in fm.blocks.scan(text)]


# A BACKTICK opener whose info string contains a backtick opens no fence at all, so what follows is
# prose and its markup is stripped as prose.
assert visible("```js`\n" + HIDDEN), "a backtick info string was treated as opening a fence"

# A closer's indentation is its own, unrelated to the opener's -- in BOTH directions, since a rule
# that ties them together is satisfied by whichever direction the test happens to use.
assert visible("  ```\ncode\n```\n" + HIDDEN), "a closer indented less than its opener did not close"
assert visible("```\ncode\n  ```\n" + HIDDEN), "a closer indented more than its opener did not close"

# A longer closer closes; a shorter one does not.
assert visible("```\ncode\n````\n" + HIDDEN), "a longer closer did not close"
assert not visible("````\ncode\n```\n" + HIDDEN), "a shorter closer closed"

# A line with trailing text after the marker is not a closer, so the block runs on -- and the markup
# inside it stays visible text, which is the correct reading of an unclosed fence.
assert not visible("```\ncode\n``` trailing\n" + HIDDEN), "a closer with trailing text closed"

# A tilde opener's info string MAY contain a backtick, and only a tilde closes it.
assert not visible("~~~js`\ncode\n```\n" + HIDDEN), "a backtick line closed a tilde fence"
assert visible("~~~js`\ncode\n~~~\n" + HIDDEN), "a tilde closer did not close its own fence"

# A line-start HTML comment holds no fence: CommonMark parses nothing inside one, so a ``` there
# opens nothing and the prose below it is prose. Read as an unclosed fence it held the rest of the
# file as code, and everything below kept its markup.
assert visible("<!--\n```\n-->\n" + HIDDEN), "a fence marker inside a comment opened a fence"
assert visible(
    "> - <!--\n>   ```\n>   -->\n\n" + HIDDEN
), "a fence marker inside a nested-container comment opened a fence"

# Container order and identity determine where a nested fence or raw block begins and ends.
assert kinds("- > ```\n  > code\n  > ```") == ["fence"] * 3, "list-to-quote fence was missed"
assert kinds("> - > <!--\n>   > hidden\n>   > -->") == ["comment"] * 3, (
    "alternating-container comment was missed"
)
assert kinds("```\n> literal\ncode\n```\n" + HIDDEN) == [
    "fence", "fence", "fence", "fence", "prose"
], "a payload quote marker exited the active fence"
assert kinds("- item\n  ```\n  - ```\n  code\n  ```\n" + HIDDEN) == [
    "prose", "fence", "fence", "fence", "fence", "prose"
], "a payload list marker closed the active fence"
assert kinds("- item\n  ```\n  code\n- sibling " + HIDDEN) == [
    "prose", "fence", "fence", "prose"
], "a same-indent sibling inherited the previous item's fence"
assert kinds("1. item\nlazy continuation\n\n   ```\n   code\n     ```\n2. sibling " + HIDDEN) == [
    "prose", "prose", "blank", "fence", "fence", "fence", "prose"
], "a lazy continuation lost its list container"

# Raw blocks belong to the quote/list container that opened them. An unterminated inner block ends
# when that container ends, so an outer mention must remain visible to the fixer.
for prefix in ("> <!--\n", "- <!--\n", "> <pre>raw\n", "> <div>\n"):
    assert visible(prefix + HIDDEN), "a nested raw block hid an outer mention: " + prefix.strip()
# The same openers genuinely hold when the next line remains in the opening container.
assert not visible("> <!--\n> " + HIDDEN), "a quote comment stopped before quote EOF"
assert not visible("- <!--\n  " + HIDDEN), "a list comment stopped before list EOF"

# ...and a comment that never closes still holds to EOF, so markup inside it stays visible text.
assert not visible("<!--\n```\n" + HIDDEN), "an unterminated comment stopped holding"

# A line-start block-level tag opens a type-6 raw-HTML block that runs to the next blank line, and
# a ``` inside one opens no fence either -- the same rule as the comment, one construct wider.
assert visible("<div>\n```\n</div>\n\n" + HIDDEN), "a fence marker inside a type-6 block opened a fence"
assert visible(
    "> 1. <div>\n>    ```\n>    </div>\n>\n\n" + HIDDEN
), "a fence marker inside nested-container type-6 HTML opened a fence"

# A quote marker may be omitted only while lazily continuing its paragraph. The logical quote
# state survives that omission and marker restoration; a blank line still exits the quote.
lazy_quote = "> paragraph\nlazy continuation\n> 2. ```\n> " + HIDDEN
lazy_lines = fm.blocks.scan(lazy_quote)
assert [line.quote_depth for line in lazy_lines] == [1, 1, 1, 1], (
    "a lazy continuation lost its blockquote state"
)
assert visible(lazy_quote), "a restored quote marker opened a list fence in its paragraph"
nested_lazy_quote = "> > paragraph\n> lazy continuation\n> > 2. ```\n> > " + HIDDEN
nested_lazy_lines = fm.blocks.scan(nested_lazy_quote)
assert [line.quote_depth for line in nested_lazy_lines] == [2, 2, 2, 2], (
    "a partial lazy continuation lost its nested blockquote state"
)
assert visible(nested_lazy_quote), "a restored nested quote marker opened a list fence"
growing_quote = "> outer\n> > paragraph\n> lazy continuation\n> > 2. ```\n> > " + HIDDEN
growing_quote_lines = fm.blocks.scan(growing_quote)
assert [line.quote_depth for line in growing_quote_lines] == [1, 2, 2, 2, 2], (
    "a lazy continuation lost quote depth added inside its paragraph"
)
assert visible(growing_quote), "a restored grown quote depth opened a list fence"
list_nested_quote = "- > paragraph\n  lazy continuation\n  > 2. ```\n  > " + HIDDEN
list_nested_lines = fm.blocks.scan(list_nested_quote)
assert [line.quote_depth for line in list_nested_lines] == [1, 1, 1, 1], (
    "a lazy continuation lost its list-contained blockquote state"
)
assert list_nested_lines[0].container_ids == list_nested_lines[-1].container_ids, (
    "a lazy continuation cleared its list before restoring the inner quote"
)
assert visible(list_nested_quote), "a restored list-contained quote opened a list fence"
quote_exit = fm.blocks.scan("> paragraph\n\noutside")
assert [line.quote_depth for line in quote_exit] == [1, 0, 0], (
    "a genuine blockquote exit retained quote state"
)

# More than four spaces after a list marker use one column as padding and leave the rest as item
# content. The item-owned unclosed fence ends at list exit; ordinary padding behaves the same, while
# a marker indented as top-level code never creates a list frame.
excess_padding = "-     code\n  ```\n  code\n" + HIDDEN
assert kinds(excess_padding) == ["indented", "fence", "fence", "prose"], (
    "excess list-marker padding lost its item container"
)
assert visible(excess_padding), "an item-owned fence survived its list exit"
for marker in ("- ", "-  ", "-   ", "-    "):
    lines = fm.blocks.scan(marker + "item\n  continuation")
    assert lines[0].container_ids == lines[1].container_ids, (
        "ordinary list padding lost its continuation: " + repr(marker)
    )
invalid_list = fm.blocks.scan("    - item")
assert invalid_list[0].kind == "indented" and not invalid_list[0].container_ids, (
    "an indented-code marker opened a list item"
)
indented_lazy = "> paragraph\n    - lazy continuation " + HIDDEN
indented_lazy_lines = fm.blocks.scan(indented_lazy)
assert [line.kind for line in indented_lazy_lines] == ["prose", "prose"], (
    "a four-column list marker interrupted a paragraph"
)
assert [line.quote_depth for line in indented_lazy_lines] == [1, 1], (
    "four-column continuation indentation ended its blockquote"
)
assert visible(indented_lazy), "four-column lazy prose was treated as literal code"
valid_interrupt = fm.blocks.scan("> paragraph\n   - item")
assert valid_interrupt[1].quote_depth == 0 and valid_interrupt[1].container_ids, (
    "a three-column list marker failed to interrupt a paragraph"
)
for spaces in (4, 5):
    nested_interrupt = fm.blocks.scan(
        "- > paragraph\n" + " " * spaces + "1. ```\n" + " " * (spaces + 3) + HIDDEN
    )
    assert [line.kind for line in nested_interrupt[1:]] == ["fence", "fence"], (
        "a valid relative list indent failed to interrupt a nested quote paragraph"
    )
too_deep = fm.blocks.scan("- > paragraph\n      1. lazy continuation " + HIDDEN)
assert too_deep[1].kind == "prose" and too_deep[1].quote_depth == 1, (
    "a four-column relative list marker interrupted a nested quote paragraph"
)
assert visible("- > paragraph\n      1. lazy continuation " + HIDDEN), (
    "four-column relative lazy prose was treated as literal code"
)

# Type-6 HTML is raw through its terminating blank: list and fence markers inside it are inert, and
# Markdown parsing resumes immediately afterward.
type6 = "<div>\n- item\n```\n</div>\n\n" + HIDDEN
assert kinds(type6) == ["html", "html", "html", "html", "blank", "prose"], (
    "type-6 HTML did not hold through its terminating blank"
)
assert visible(type6), "a fence marker inside type-6 HTML opened a fence"
type6_resume = "<div>\n```\n</div>\n\n```\n" + HIDDEN
assert kinds(type6_resume)[4:] == ["fence", "fence"], (
    "Markdown parsing did not resume after type-6 HTML"
)
assert not visible(type6_resume), "a real fence after type-6 HTML was ignored"

# Active list indentation is consumed before a nested quote marker. The fence therefore belongs to
# list -> quote and ends when the list does; an outer quote that follows remains ordinary prose.
list_quote = "- item\n  > ```\n  > code\n> " + HIDDEN
list_quote_lines = fm.blocks.scan(list_quote)
assert kinds(list_quote) == ["prose", "fence", "fence", "prose"], (
    "a list-contained quote fence escaped its owner"
)
assert list_quote_lines[1].container_ids == list_quote_lines[0].container_ids, (
    "a nested quote cleared its active list frame"
)
assert list_quote_lines[1].quote_depth == 1, "the inner blockquote marker was not consumed"
assert not list_quote_lines[-1].container_ids and list_quote_lines[-1].quote_depth == 1, (
    "the list frame survived a genuine exit into an outer blockquote"
)
assert visible(list_quote), "an inner quote fence hid prose after list exit"

# Under-indented non-lazy content retreats to the deepest matching list ancestor. Its paragraph and
# later fence stay in that outer item; top-level content exits every frame, while lazy prose keeps
# the inner item despite omitting its indentation.
outer_retreat = (
    "- outer\n  - # inner heading\n  outer prose\n  ```\n  code\n" + HIDDEN
)
outer_lines = fm.blocks.scan(outer_retreat)
assert kinds(outer_retreat) == ["prose", "prose", "prose", "fence", "fence", "prose"], (
    "an outer-item fence survived its container exit"
)
assert len(outer_lines[1].container_ids) == 2 and len(outer_lines[2].container_ids) == 1, (
    "under-indented content did not retreat to its matching ancestor"
)
assert outer_lines[2].container_ids == outer_lines[3].container_ids, (
    "outer prose did not update the ancestor paragraph state"
)
assert visible(outer_retreat), "an outer-item fence hid top-level prose"
top_exit = fm.blocks.scan("- outer\n  - # inner heading\noutside\n```\n" + HIDDEN)
assert not top_exit[2].container_ids and [line.kind for line in top_exit[3:]] == ["fence", "fence"], (
    "a genuine top-level exit retained a list ancestor"
)
lazy_inner = fm.blocks.scan("- outer\n  - inner paragraph\n  lazy continuation")
assert lazy_inner[2].container_ids == lazy_inner[1].container_ids, (
    "a lazy continuation retreated from its active inner item"
)

# A BACKSLASH-ESCAPED backtick is a literal backtick, not a delimiter, so what it wraps is prose.
assert visible("Use \\`review-fi<span></span>xer\\` to apply fixes.\n"), "an escaped backtick opened a span"

# ...and an escaped BACKSLASH before a backtick leaves the backtick a real delimiter.
assert not visible("a \\\\`review-fi<span></span>xer` b\n"), "an escaped backslash swallowed the delimiter"

# Type 1 ends at the line carrying a closing tag, not at a blank line, so a blank line inside one
# does not release it; type 7 is a complete tag alone on a line where no paragraph is in progress.
# Both suspend Markdown, so a ``` in either opens no fence.
# The opening tag carries text on the same line, and the fence sits below a BLANK line: `<pre>`
# alone on a line is also a legal type-7 start, and a blank line ends a type 7 -- so without both
# details this case passes with type 1 removed entirely, which is how it was first written.
assert visible("<pre>preformatted\n\n```\n</pre>\n\n" + HIDDEN), "a fence marker inside a type-1 block opened a fence"
assert visible('<span data-x="y">\n```\n\n' + HIDDEN), "a fence marker inside a type-7 block opened a fence"
assert visible("```\nx\n```\n<span>\n```\n\n" + HIDDEN), (
    "type-7 HTML required a blank after a closed fence"
)
assert visible("prose\n\n    code\n<span>\n```\n\n" + HIDDEN), (
    "type-7 HTML required a blank after indented code"
)

# Type-7 attribute names use the CommonMark raw-HTML grammar, not any non-delimiter run.
for invalid in ("<Comp {...props}>", "<span 1abc>"):
    source = invalid + "\n```\n<review-fixer>\n```"
    assert kinds(source) == ["prose", "fence", "fence", "fence"], (
        "invalid type-7 attributes hid a following fence: " + invalid
    )
    assert visible(source), "invalid type-7 attributes hid fenced fixer text: " + invalid
valid = '<span class="x">\n```\n<review-fixer>\n```'
assert kinds(valid) == ["html"] * 4, "a valid type-7 tag failed to hold its raw block"
assert not visible(valid), "a fence opened inside a valid type-7 raw block"

# Leaf blocks close paragraph state before a following indented code block.
PLAIN_CODE = "Use <review-fixer> for Step 4."
assert visible("# Heading\n    " + PLAIN_CODE), "ATX heading kept a paragraph open"
assert visible("Heading\n=======\n    " + PLAIN_CODE), "setext heading kept a paragraph open"
assert visible("***\n    " + PLAIN_CODE), "thematic break kept a paragraph open"
for marker in ("* * *", "- - -", "_ _ _"):
    assert kinds(marker + "\n    " + PLAIN_CODE) == ["prose", "indented"], (
        "spaced thematic break became list containers: " + marker
    )
    assert kinds("- item\n" + marker + "\n    " + PLAIN_CODE) == [
        "prose", "prose", "indented"
    ], "top-level thematic break retained a prior list frame: " + marker

# Leaf-block paragraph state must survive alternating quote/list prefixes.
for source in (
    "- > Heading\n  > =======\n  >     " + PLAIN_CODE,
    "> - Heading\n>   =======\n>       " + PLAIN_CODE,
    "- > # Heading\n  >     " + PLAIN_CODE,
    "- item\n# Heading\n    " + PLAIN_CODE,
):
    expected = ["prose"] * (source.count("\n")) + ["indented"]
    assert kinds(source) == expected, "alternating containers lost leaf-block state: " + source

# Types 3, 4 and 5 end at their own closing TOKEN, like type 1 and unlike types 6 and 7, and each
# suspends Markdown until it. None of the three openers can be read as any other type -- types 6 and
# 7 both need an ASCII letter after the `<`, type 4 needs an uppercase ASCII letter after the `<!`,
# and type 2 needs a `-` there -- so each of these passes only if its own type is tracked.
assert visible("<?php echo 1;\n\n```\n?>\n\n" + HIDDEN), "a fence marker inside a type-3 block opened a fence"
assert visible('<!ENTITY x "open\n```\n">\n\n' + HIDDEN), "a fence marker inside a type-4 block opened a fence"
assert kinds("<!foo review-fixer>") == ["prose"], "a lowercase declaration opened type-4 HTML"
assert visible("<!foo review-fixer>"), "lowercase declaration-like prose hid a visible fixer mention"
assert not visible("<!ENTITY review-fixer>"), "a real type-4 declaration became visible prose"
assert not visible("<div>\n<!foo review-fixer>\n\n"), (
    "lowercase declaration-like text escaped its actual raw HTML block"
)
assert not visible("<!-- review-fixer -->"), "a real comment became visible prose"
assert visible("<![CDATA[\n\n```\n]]>\n\n" + HIDDEN), "a fence marker inside a type-5 block opened a fence"

# A code span may cross a line but not a BLANK one. Both halves, since a rule that only forbids the
# blank line is also satisfied by one that forbids every line break.
assert visible("stray ` tick\n\n" + HIDDEN + "\n\nanother ` tick\n"), "a code span paired across a blank line"
assert not visible("a `x\nreview-fi<span></span>xer` b\n"), "a code span stopped crossing a plain line break"
assert visible("`open\n<!--\n-->\n" + HIDDEN + "`"), "a code span crossed a comment block"
assert visible("<pre>\n`\n</pre>\n" + HIDDEN + "\n`"), "a code span crossed a type-1 block"
assert visible("`open\n```\ncode\n```\n" + HIDDEN + "`"), "a code span crossed a fenced block"
assert visible("`open\n# heading\n" + HIDDEN + "`"), "a code span crossed an ATX heading"
assert visible("`open\n>\n" + HIDDEN + "`"), "a code span crossed a blank blockquote"
assert visible("- `open\n- " + HIDDEN + "`"), "a code span crossed sibling list items"
assert not visible("| ordinary paragraph `open\n" + HIDDEN + "` tail"), (
    "an ordinary pipe-prefixed paragraph was split as a table"
)
assert not visible("ordinary \\| header `open\n---|---\n" + HIDDEN + "` tail"), (
    "an escaped header pipe opened a table"
)
assert not visible("a | b `open\n--- | --- | ---\n" + HIDDEN + "` tail"), (
    "mismatched table column counts opened a table"
)
assert visible("| `open |\n| --- |\n| row |\n" + HIDDEN + "`"), (
    "an actual table failed to end inline parsing"
)

# A CommonMark indented code block keeps its markup, exactly as a fence and a span do: four spaces
# under a blank line renders `<review-fixer>` verbatim on the page, so it must be COUNTED rather
# than stripped as an HTML tag. Probed with the PLAIN form, not the split-word one -- inside code
# the span is preserved, so `review-fi<span></span>xer` stays split there and would prove nothing.
assert visible("prose\n\n    Use <review-fixer> for Step 4\n"), "an indented code block was stripped as prose"
# ...and it may not interrupt a paragraph: the same line without a blank above it is prose, where
# the tag is stripped and nothing is counted.
assert not visible("prose\n    Use <review-fixer> for Step 4\n"), "an indented line interrupted a paragraph as code"
# ...and list-item continuation is not a code block. Reading it as one would preserve the tag and
# count it, but it would also stop counting real split-word mentions in a list body -- the weaker
# contract, and the wrong way to be wrong here.
assert not visible("- a bullet\n\n    Use <review-fixer> for Step 4\n"), "list continuation was read as an indented code block"
for marker in ("-     ", "1.     "):
    source = marker + "Use <review-fixer> for Step 4"
    assert kinds(source) == ["indented"], "list-first indented code was prose: " + marker
    assert visible(source), "literal mention in list-first indented code was stripped: " + marker

# Relative indentation must be resolved before raw openers see the container-stripped content.
assert kinds("    <review-fixer>") == ["indented"], "top-level code became type-7 HTML"
assert visible("    <review-fixer>"), "top-level literal tag was stripped"
assert kinds("-     <!-- review-fixer -->") == ["indented"], (
    "list-first code became an HTML comment"
)
assert visible("-     <!-- review-fixer -->"), "list-first literal comment was stripped"
assert kinds("paragraph\n    <!-- review-fixer -->") == ["prose", "prose"], (
    "an indented inline comment interrupted an active paragraph"
)
assert kinds("- item\n    <!-- review-fixer -->") == ["prose", "comment"], (
    "container-relative raw HTML was mistaken for indented code"
)

# Alternating-container inner siblings rotate identity; continuations keep it.
assert visible("- > - `open\n  > - " + HIDDEN + "`"), "inner sibling items shared inline state"
assert not visible("- > - `open\n  >   continuation " + HIDDEN + "`"), (
    "an inner item continuation lost inline state"
)
reopened = "- > - item\n  # heading\n  >     Use <review-fixer> for Step 4"
assert kinds(reopened) == ["prose", "prose", "indented"], (
    "a reopened quote reused stale inner-list state"
)
assert visible(reopened), "stale inner-list state hid literal code"
nested_retreat = (
    "- > - inner paragraph\n"
    "  > # outer heading\n"
    "  >   ```\n"
    "  > - fenced line 42\n"
    "  >   ```"
)
nested_retreat_lines = fm.blocks.scan(nested_retreat)
assert [line.kind for line in nested_retreat_lines] == [
    "prose", "prose", "fence", "fence", "fence"
], "an outer quote leaf block failed to own its fence after nested-list retreat"
assert len(nested_retreat_lines[0].container_ids) == 2, "the fixture opened no inner list"
assert all(len(line.container_ids) == 1 for line in nested_retreat_lines[1:]), (
    "an interrupting outer quote leaf retained the stale inner-list identity"
)
surviving_ancestor = (
    "- > - inner paragraph\n"
    "  >     - deep paragraph\n"
    "  >     ```\n"
    "  >     " + HIDDEN + "\n"
    "  >     ```"
)
surviving_lines = fm.blocks.scan(surviving_ancestor)
assert [line.kind for line in surviving_lines[2:]] == ["fence", "fence", "fence"], (
    "a leaf block was not re-evaluated after retreating to a nested-list ancestor"
)
assert len(surviving_lines[2].container_ids) == 2, (
    "nested-list retreat did not preserve the matching fence owner"
)
nested_ancestor = (
    "- > - outer\n"
    "  >   - # inner\n"
    "  >   outer paragraph\n"
    "  >   ```\n"
    "  >   fenced line 42\n"
    "  > outside ancestor " + HIDDEN
)
nested_ancestor_lines = fm.blocks.scan(nested_ancestor)
assert [line.kind for line in nested_ancestor_lines] == [
    "prose", "prose", "prose", "fence", "fence", "prose"
], "a nested ancestor-owned fence survived its container exit"
assert all(len(nested_ancestor_lines[index].container_ids) == 2 for index in (2, 3)), (
    "non-lazy nested content did not retreat to its matching ancestor"
)
assert len(nested_ancestor_lines[-1].container_ids) == 1, (
    "leaving the nested ancestor retained its identity"
)
assert visible(nested_ancestor), "nested ancestor fence hid prose after its exit"
deep = "- > - > - `open\n  >   >   continuation " + HIDDEN + "`"
deep_ids = [line.container_ids for line in fm.blocks.scan(deep)]
assert deep_ids[0] == deep_ids[1] and len(deep_ids[0]) == 3, (
    "a deep inner-list continuation lost identity"
)
assert not visible(deep), "a deep inner-list continuation lost inline state"

# A backtick inside a TAG or a COMMENT is content, not a code-span delimiter: CommonMark parses no
# inline anything inside raw HTML. Left as delimiters they pair up and mask the split word between
# them, so the page shows the role name while the count does not move.
assert visible('Use review-fi<span title="`x`"></span>xer to apply accepted fixes.\n'), "a backtick in a tag attribute opened a span"
assert visible("Use review-fi<!-- `x` -->xer to apply accepted fixes.\n"), "a backtick in a comment opened a span"

# An inline span keeps its markup, which is the half this all exists for.
assert visible("Use `<review-fixer>` for Step 4"), "an inline span was stripped"

print("ok")
