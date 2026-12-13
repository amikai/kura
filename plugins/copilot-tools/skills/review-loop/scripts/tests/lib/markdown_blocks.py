#!/usr/bin/env python3
"""Shared, container-aware Markdown block classification for contract-test tools.

This is deliberately a small line scanner, not a Markdown renderer. It owns the block rules needed
by fixer_mentions, no_positional_line_refs, and wrap_prose: containers, fences, indented code,
comments, and raw HTML.
"""

import itertools
import re


FENCE_LINE = re.compile(r"^(?P<indent>[ ]{0,3})(?P<marker>`{3,}|~{3,})(?P<info>.*)$")
COMMENT_OPEN = re.compile(r"^[ ]{0,3}<!--")
HTML_BLOCK_TAGS = frozenset(
    """address article aside base basefont blockquote body caption center col colgroup dd details
    dialog dir div dl dt fieldset figcaption figure footer form frame frameset h1 h2 h3 h4 h5 h6
    head header hr html iframe legend li link main menu menuitem nav noframes ol optgroup option
    p param search section summary table tbody td tfoot th thead title tr track ul""".split()
)
HTML_BLOCK_OPEN = re.compile(
    r"^[ ]{0,3}</?(?P<tag>[A-Za-z][A-Za-z0-9-]*)(?:[\t\n\f\r >]|/>|$)"
)
BLANK_LINE = re.compile(r"^[ \t]*$")
TYPE1_START = re.compile(
    r"^[ ]{0,3}<(?:pre|script|style|textarea)(?:[\t\n\f\r >]|$)", re.IGNORECASE
)
TYPE1_END = re.compile(r"</(?:pre|script|style|textarea)>", re.IGNORECASE)
TYPE7_START = re.compile(
    r"""^[ ]{0,3}(?:<[A-Za-z][A-Za-z0-9-]*"""
    r"""(?:[ \t]+[a-zA-Z_:][a-zA-Z0-9_.:-]*(?:[ \t]*=[ \t]*(?:[^\s"'=<>`]+|'[^']*'|"[^"]*"))?)*[ \t]*/?>"""
    r"""|</[A-Za-z][A-Za-z0-9-]*[ \t]*>)[ \t]*$"""
)
TYPE3_START = re.compile(r"^[ ]{0,3}<\?")
TYPE3_END = re.compile(r"\?>")
TYPE4_START = re.compile(r"^[ ]{0,3}<![A-Z]")
TYPE4_END = re.compile(r">")
TYPE5_START = re.compile(r"^[ ]{0,3}<!\[CDATA\[")
TYPE5_END = re.compile(r"\]\]>")
TOKEN_ENDED_BLOCKS = (
    (TYPE1_START, TYPE1_END),
    (TYPE5_START, TYPE5_END),
    (TYPE3_START, TYPE3_END),
    (TYPE4_START, TYPE4_END),
)
LIST_ITEM = re.compile(r"^(?P<indent> {0,3})(?P<marker>[-*+]|\d{1,9}[.)])(?P<space>[ \t]+|$)")
ORDERED_MARKER = re.compile(r"[0-9]{1,9}[.)]")
ATX = re.compile(r"^[ ]{0,3}#{1,6}(?:[ \t]+|$)")
BLOCKQUOTE = re.compile(r"^[ ]{0,3}>")
TABLE_ROW = re.compile(r"^[ ]{0,3}\|")
THEMATIC = re.compile(
    r"^[ ]{0,3}(?:\*[ \t]*){3,}$|^[ ]{0,3}(?:-[ \t]*){3,}$|^[ ]{0,3}(?:_[ \t]*){3,}$"
)
SETEXT = re.compile(r"^[ ]{0,3}(?:=+|-+)[ \t]*$")
LINK_DEFINITION = re.compile(r"^[ ]{0,3}\[[^\]\n]+\]:[ \t]*\S")


class Line(object):
    def __init__(self, text, offset, kind, content, content_index, container_columns,
                 inline_active, fence_open=False, quote_depth=0, container_ids=()):
        self.text = text
        self.offset = offset
        self.kind = kind
        self.content = content
        self.content_index = content_index
        self.container_columns = tuple(container_columns)
        self.container_ids = tuple(container_ids)
        self.inline_active = inline_active
        self.wrappable = kind == "prose" and quote_depth == 0
        self.fence_open = fence_open
        self.quote_depth = quote_depth


def _advance_column(column, character):
    return column + (4 - column % 4 if character == "\t" else 1)


def _columns(text, stop=None):
    column = 0
    end = len(text) if stop is None else stop
    for character in text[:end]:
        column = _advance_column(column, character)
    return column


def _leading_indent(line, start=0, column=0):
    position = start
    while position < len(line) and line[position] in " \t":
        column = _advance_column(column, line[position])
        position += 1
    return position, column


def _index_at_column(text, target):
    column = 0
    index = 0
    while index < len(text) and column < target and text[index] in " \t":
        column = _advance_column(column, text[index])
        index += 1
    return index if column >= target else 0


def _opens_html_block(line):
    match = HTML_BLOCK_OPEN.match(line)
    return match is not None and match.group("tag").lower() in HTML_BLOCK_TAGS


def _fence_opener(text):
    match = FENCE_LINE.match(text)
    if match and match.group("marker")[0] == "`" and "`" in match.group("info"):
        return None
    return match


def _is_blank(text):
    return BLANK_LINE.fullmatch(text) is not None


def _unescaped_pipe_positions(text):
    found = []
    for index, character in enumerate(text):
        if character != "|":
            continue
        backslashes = 0
        before = index - 1
        while before >= 0 and text[before] == "\\":
            backslashes += 1
            before -= 1
        if backslashes % 2 == 0:
            found.append(index)
    return found


def _has_unescaped_pipe(text):
    return bool(_unescaped_pipe_positions(text))


def _table_cells(text):
    stripped = text.strip()
    positions = _unescaped_pipe_positions(stripped)
    if not positions:
        return None
    cells = []
    start = 0
    for position in positions:
        cells.append(stripped[start:position])
        start = position + 1
    cells.append(stripped[start:])
    if positions[0] == 0:
        cells.pop(0)
    if positions[-1] == len(stripped) - 1:
        cells.pop()
    return cells or None


def _table_delimiter_cells(text):
    cells = _table_cells(text)
    if not cells or not all(re.fullmatch(r":?-{3,}:?", cell.strip()) for cell in cells):
        return None
    return cells


def _interrupts_lazy_paragraph(text):
    marker = _list_marker(text, 0, 0)
    list_interrupt = marker is not None and (
        marker[1] <= 3 and marker[0] in (None, 1) and not _is_blank(text[marker[3]:])
    )
    return bool(
        _fence_opener(text)
        or ATX.match(text)
        or BLOCKQUOTE.match(text)
        or THEMATIC.match(text)
        or COMMENT_OPEN.match(text)
        or _opens_html_block(text)
        or any(start.match(text) for start, _end in TOKEN_ENDED_BLOCKS)
        or list_interrupt
    )


def _paragraph_state(text, relative_indent=0, was_paragraph=False):
    if _is_blank(text):
        return False
    if relative_indent >= 4:
        return was_paragraph
    if _fence_opener(text) or ATX.match(text) or THEMATIC.match(text):
        return False
    if COMMENT_OPEN.match(text) or _opens_html_block(text):
        return False
    if any(start.match(text) for start, _end in TOKEN_ENDED_BLOCKS):
        return False
    if TYPE7_START.match(text):
        return was_paragraph
    if SETEXT.match(text):
        return not was_paragraph
    return True


def _strip_blockquotes(line, max_depth=None):
    """Return consumed quote depth and content, optionally stopping at an exact outer depth."""
    line = line.expandtabs(4)
    position = 0
    depth = 0
    while max_depth is None or depth < max_depth:
        marker = position
        column = 0
        while marker < len(line) and line[marker] in " \t":
            next_column = _advance_column(column, line[marker])
            if next_column > 3:
                break
            column = next_column
            marker += 1
        if marker >= len(line) or line[marker] != ">":
            break
        position = marker + 1
        if position < len(line) and line[position] in " \t":
            position += 1
        depth += 1

    original_column = 0
    for character in line[:position]:
        original_column = _advance_column(original_column, character)
    content_position, content_column = _leading_indent(line, position, original_column)
    residual_indent = " " * (content_column - original_column)
    return depth, residual_indent + line[content_position:]


def _list_marker(line, position, column):
    marker_position, marker_column = _leading_indent(line, position, column)
    if marker_position >= len(line):
        return None

    if line[marker_position] in "-+*":
        marker_end = marker_position + 1
        ordered_start = None
    else:
        match = ORDERED_MARKER.match(line, marker_position)
        if not match:
            return None
        marker_end = match.end()
        ordered_start = int(line[marker_position:marker_end - 1])
    if marker_end < len(line) and line[marker_end] not in " \t":
        return None

    marker_end_column = marker_column
    for character in line[marker_position:marker_end]:
        marker_end_column = _advance_column(marker_end_column, character)
    if marker_end == len(line):
        return ordered_start, marker_column, marker_end_column + 1, marker_end

    content_position, content_column = _leading_indent(line, marker_end, marker_end_column)
    padding = content_column - marker_end_column
    if padding < 1:
        return None
    if padding > 4:
        return ordered_start, marker_column, marker_end_column + 1, marker_end + 1
    return ordered_start, marker_column, content_column, content_position


def _start_list_items(line, frames, top_paragraph, next_identity=None):
    position, column = _leading_indent(line)
    if THEMATIC.match(line):
        return frames, position, column, False, top_paragraph
    marker = _list_marker(line, 0, 0)
    if marker is None:
        return frames, position, column, False, top_paragraph

    saw_marker = False
    while marker is not None:
        ordered_start, marker_indent, content_indent, content_position = marker
        sibling = next(
            (
                index
                for index in range(len(frames) - 1, -1, -1)
                if frames[index]["marker_indent"] == marker_indent
            ),
            None,
        )
        interrupts_paragraph = False
        if sibling is not None:
            frames = frames[:sibling]
        elif (
            frames
            and frames[-1]["content_indent"]
            <= marker_indent
            <= frames[-1]["content_indent"] + 3
        ):
            interrupts_paragraph = frames[-1]["paragraph"] and not frames[-1]["blank"]
        elif marker_indent <= 3:
            interrupts_paragraph = top_paragraph
            frames = []
        else:
            break

        empty_first_line = _is_blank(line[content_position:])
        if interrupts_paragraph and (
            empty_first_line or (ordered_start is not None and ordered_start != 1)
        ):
            break

        position = content_position
        column = content_indent
        frames.append(
            {
                "marker_indent": marker_indent,
                "content_indent": content_indent,
                "identity": next_identity() if next_identity is not None else None,
                "paragraph": _paragraph_state(line[position:]),
                "blank": False,
            }
        )
        top_paragraph = False
        saw_marker = True
        marker = _list_marker(line, position, column)
    return frames, position, column, saw_marker, top_paragraph


def _fence_container_view(candidate, outer_quote_depth, list_base, relative_indent,
                          frame_ids=(), nested_states=None, next_identity=None, list_frame=None):
    containers = []
    nested_ids = []
    active_contexts = set()
    nested_quote_depth = 0
    lazy_quote_depth = list_frame.get("quote_depth", 0) if list_frame is not None else 0
    lazy_quote_paragraph = (
        list_frame is not None and list_frame["paragraph"] and not list_frame["blank"]
    )
    if outer_quote_depth:
        containers.append(("quote", outer_quote_depth))
    if list_base:
        containers.append(("list", list_base))

    candidate = " " * max(0, relative_indent) + candidate
    allow_list = False
    while True:
        if not allow_list:
            quote_depth, quote_content = _strip_blockquotes(candidate, 1)
            if quote_depth:
                containers.append(("quote", quote_depth))
                nested_quote_depth += quote_depth
                candidate = quote_content
                allow_list = True
                continue
            if (
                nested_quote_depth < lazy_quote_depth
                and lazy_quote_paragraph
                and not _is_blank(candidate)
                and not _interrupts_lazy_paragraph(candidate)
            ):
                containers.append(("quote", lazy_quote_depth - nested_quote_depth))
                nested_quote_depth = lazy_quote_depth
                allow_list = True
                continue

        if allow_list:
            context = (tuple(frame_ids) + tuple(nested_ids), tuple(containers))
            active_contexts.add(context)
            existing = nested_states.get(context, []) if nested_states is not None else []
            context_paragraph = (
                lazy_quote_paragraph
                and lazy_quote_depth > 0
                and nested_quote_depth == lazy_quote_depth
            )
            nested_frames, position, indent, saw_marker, _paragraph = _start_list_items(
                candidate, existing, context_paragraph, next_identity
            )
            if saw_marker:
                if nested_states is not None:
                    nested_states[context] = nested_frames
                containers.append(("list", nested_frames[-1]["content_indent"]))
                nested_ids.extend(
                    frame["identity"] for frame in nested_frames
                    if frame["identity"] is not None
                )
                candidate = candidate[position:]
                allow_list = False
                continue
            if existing:
                frame = existing[-1]
                width = frame["content_indent"]
                if _is_blank(candidate):
                    frame["blank"] = True
                    containers.append(("list", width))
                    nested_ids.extend(
                        item["identity"] for item in existing
                        if item["identity"] is not None
                    )
                    candidate = ""
                    allow_list = False
                    continue
                if indent >= width:
                    content_position = _index_at_column(candidate, width)
                    residual = candidate[content_position:]
                    was_paragraph = frame["paragraph"] and not frame["blank"]
                    frame["paragraph"] = _paragraph_state(
                        residual, indent - width, was_paragraph
                    )
                    frame["blank"] = False
                    containers.append(("list", width))
                    nested_ids.extend(
                        item["identity"] for item in existing
                        if item["identity"] is not None
                    )
                    candidate = residual
                    allow_list = False
                    continue
                retreat = list(existing)
                while retreat and indent < retreat[-1]["content_indent"]:
                    retreat.pop()
                retreat_candidate = candidate
                if retreat:
                    retreat_position = _index_at_column(
                        candidate, retreat[-1]["content_indent"]
                    )
                    retreat_candidate = candidate[retreat_position:]
                interrupts = _interrupts_lazy_paragraph(retreat_candidate)
                if not interrupts and frame["paragraph"] and not frame["blank"]:
                    nested_ids.extend(
                        item["identity"] for item in existing
                        if item["identity"] is not None
                    )
                    allow_list = False
                    continue
                existing[:] = retreat
                if existing:
                    frame = existing[-1]
                    width = frame["content_indent"]
                    was_paragraph = frame["paragraph"] and not frame["blank"]
                    frame["paragraph"] = _paragraph_state(
                        retreat_candidate, indent - width, was_paragraph
                    )
                    frame["blank"] = False
                    containers.append(("list", width))
                    nested_ids.extend(
                        item["identity"] for item in existing
                        if item["identity"] is not None
                    )
                    candidate = retreat_candidate
                    allow_list = False
                    continue
                if nested_states is not None:
                    nested_states.pop(context, None)
            allow_list = False
            continue
        break

    position, indent = _leading_indent(candidate)
    return containers, candidate[position:], indent, nested_ids, active_contexts


def _consume_fence_containers(line, containers):
    content = line.expandtabs(4)
    for index, (kind, width) in enumerate(containers):
        if kind == "quote":
            depth, content = _strip_blockquotes(content, width)
            if depth != width:
                return None
            continue

        if _is_blank(content):
            if any(later_kind == "quote" for later_kind, _width in containers[index + 1:]):
                return None
            return "", 0
        _position, indent = _leading_indent(content)
        if indent < width:
            return None
        content = content[width:]

    position, indent = _leading_indent(content)
    return content[position:], indent


def _outside_line_view(line, frames, active_quote_depth, top_paragraph, next_identity=None,
                       nested_states=None):
    paragraph_open = (
        frames[-1]["paragraph"] and not frames[-1]["blank"] if frames else top_paragraph
    )
    if frames or active_quote_depth:
        quote_depth, content = _strip_blockquotes(line, active_quote_depth)
        lazy = (
            active_quote_depth > 0
            and quote_depth < active_quote_depth
            and paragraph_open
            and not _is_blank(content)
            and not _interrupts_lazy_paragraph(content)
        )
        if lazy:
            quote_depth = active_quote_depth
        elif quote_depth != active_quote_depth:
            frames = []
            top_paragraph = False
            quote_depth, content = _strip_blockquotes(line)
    else:
        quote_depth, content = _strip_blockquotes(line)
    active_quote_depth = quote_depth
    prior_identity = frames[-1]["identity"] if frames else None
    prior_paragraph = (
        frames[-1]["paragraph"] and not frames[-1]["blank"] if frames else False
    )

    _position, thematic_indent = _leading_indent(content)
    if THEMATIC.match(content):
        while frames and thematic_indent < frames[-1]["content_indent"]:
            frames.pop()
        if not frames:
            top_paragraph = False

    frames, position, indent, saw_marker, top_paragraph = _start_list_items(
        content, frames, top_paragraph, next_identity
    )
    candidate = content[position:]
    if not saw_marker:
        position, indent = _leading_indent(content)
        candidate = content[position:]
        if frames:
            if _is_blank(content):
                frames[-1]["blank"] = True
            elif indent >= frames[-1]["content_indent"]:
                was_paragraph = frames[-1]["paragraph"] and not frames[-1]["blank"]
                frames[-1]["paragraph"] = _paragraph_state(
                    candidate,
                    indent - frames[-1]["content_indent"],
                    was_paragraph,
                )
                frames[-1]["blank"] = False
            elif _interrupts_lazy_paragraph(candidate):
                while frames and indent < frames[-1]["content_indent"]:
                    frames.pop()
                if not frames:
                    top_paragraph = False
            elif not frames[-1]["blank"] and frames[-1]["paragraph"]:
                pass
            else:
                while frames and indent < frames[-1]["content_indent"]:
                    frames.pop()
                if frames:
                    frame = frames[-1]
                    frame["quote_depth"] = 0
                    was_paragraph = frame["paragraph"] and not frame["blank"]
                    frame["paragraph"] = _paragraph_state(
                        candidate, indent - frame["content_indent"], was_paragraph
                    )
                    frame["blank"] = False
                else:
                    top_paragraph = _paragraph_state(candidate, indent, top_paragraph)
        elif _is_blank(content):
            top_paragraph = False
        else:
            top_paragraph = _paragraph_state(candidate, indent, top_paragraph)

    list_base = frames[-1]["content_indent"] if frames else 0
    containers, candidate, relative_indent, nested_ids, active_contexts = _fence_container_view(
        candidate,
        quote_depth,
        list_base,
        indent - list_base,
        [frame["identity"] for frame in frames],
        nested_states,
        next_identity,
        frames[-1] if frames else None,
    )
    if not frames:
        next_quote_depth = _quote_depth(containers)
        if next_quote_depth > quote_depth:
            top_paragraph = _paragraph_state(candidate, relative_indent)
        active_quote_depth = next_quote_depth
    if nested_states is not None:
        for context in list(nested_states):
            if context not in active_contexts:
                nested_states.pop(context)
    if frames:
        if _is_blank(candidate):
            frames[-1]["blank"] = True
            frames[-1]["quote_depth"] = 0
        else:
            same_item = frames[-1]["identity"] == prior_identity
            frames[-1]["paragraph"] = _paragraph_state(
                candidate, relative_indent, prior_paragraph if same_item else False
            )
            frames[-1]["blank"] = False
            frames[-1]["quote_depth"] = (
                max(0, _quote_depth(containers) - quote_depth)
                if frames[-1]["paragraph"] else 0
            )
    result = (
        frames, active_quote_depth, containers, candidate, relative_indent, top_paragraph
    )
    return result if nested_states is None else result + (nested_ids,)


def _quote_depth(containers):
    return sum(width for kind, width in containers if kind == "quote")


def _content_index(raw, content):
    return max(0, len(raw.expandtabs(4)) - len(content))


def _append_line(result, raw, offset, kind, content, frames, containers, fence_open=False,
                 nested_ids=()):
    quote_depth = _quote_depth(containers)
    result.append(
        Line(
            raw,
            offset,
            kind,
            content,
            _content_index(raw, content),
            [frame["content_indent"] for frame in frames],
            kind not in ("fence", "comment", "html", "indented"),
            fence_open,
            quote_depth,
            [frame["identity"] for frame in frames] + list(nested_ids),
        )
    )


def _has_container_indent(line):
    return (
        not line.container_columns
        or _columns(line.text, line.content_index) >= line.container_columns[-1]
    )


def table_line_indexes(lines):
    table_lines = set()
    for index in range(len(lines) - 1):
        header_cells = _table_cells(lines[index].content)
        delimiter_cells = _table_delimiter_cells(lines[index + 1].content)
        signature = (lines[index].quote_depth, lines[index].container_ids)
        if (
            lines[index].kind == "prose"
            and signature == (lines[index + 1].quote_depth, lines[index + 1].container_ids)
            and _has_container_indent(lines[index])
            and _has_container_indent(lines[index + 1])
            and header_cells
            and delimiter_cells
            and len(header_cells) == len(delimiter_cells)
        ):
            table_lines.update((index, index + 1))
            body = index + 2
            while (
                body < len(lines)
                and lines[body].kind == "prose"
                and signature == (lines[body].quote_depth, lines[body].container_ids)
                and _has_container_indent(lines[body])
                and _has_unescaped_pipe(lines[body].content)
            ):
                table_lines.add(body)
                body += 1
    return table_lines


def _close_table_paragraphs(frames, nested_states, container_ids):
    active_ids = set(container_ids)
    for frame in frames:
        if frame["identity"] in active_ids:
            frame["paragraph"] = False
    for nested_frames in nested_states.values():
        for frame in nested_frames:
            if frame["identity"] in active_ids:
                frame["paragraph"] = False


def _scan(text, table_lines=None):
    result = []
    frames = []
    fence = None  # (character, length, ordered outer container prefixes)
    in_comment = False
    html_blank_ended = False
    token_end = None
    raw_owner = None
    indented = False
    active_quote_depth = 0
    top_paragraph = False
    identities = itertools.count(1)
    nested_states = {}
    offset = 0

    for line_index, raw in enumerate(text.split("\n")):
        if fence is not None:
            character, length, owner = fence
            body_view = _consume_fence_containers(raw, owner)
            if body_view is not None:
                content, relative_indent = body_view
                match = FENCE_LINE.match(content)
                if (
                    0 <= relative_indent <= 3
                    and match
                    and match.group("marker")[0] == character
                    and len(match.group("marker")) >= length
                    and not match.group("info").strip(" \t")
                ):
                    fence = None
                _append_line(result, raw, offset, "fence", content, frames, owner)
                offset += len(raw) + 1
                continue
            fence = None

        if raw_owner is not None:
            body_view = _consume_fence_containers(raw, raw_owner)
            if body_view is not None:
                content, _relative_indent = body_view
                blank = _is_blank(content)
                if in_comment:
                    _append_line(result, raw, offset, "comment", content, frames, raw_owner)
                    if "-->" in content:
                        in_comment = False
                        raw_owner = None
                    offset += len(raw) + 1
                    continue
                if token_end is not None:
                    _append_line(result, raw, offset, "html", content, frames, raw_owner)
                    if token_end.search(content):
                        token_end = None
                        raw_owner = None
                    offset += len(raw) + 1
                    continue
                if html_blank_ended and not blank:
                    _append_line(result, raw, offset, "html", content, frames, raw_owner)
                    offset += len(raw) + 1
                    continue
            in_comment = False
            token_end = None
            html_blank_ended = False
            raw_owner = None

        (
            frames,
            active_quote_depth,
            containers,
            content,
            relative_indent,
            top_paragraph,
            nested_ids,
        ) = _outside_line_view(
            raw,
            frames,
            active_quote_depth,
            top_paragraph,
            identities.__next__,
            nested_states,
        )
        blank = _is_blank(content)
        paragraph_open = frames[-1]["paragraph"] if frames else top_paragraph
        kind = "prose"
        fence_open = False

        if indented:
            if blank or relative_indent >= 4:
                kind = "indented"
            else:
                indented = False

        if kind == "prose" and not blank and relative_indent >= 4:
            if not paragraph_open:
                kind = "indented"
                indented = True
        elif kind == "prose" and COMMENT_OPEN.match(content):
            kind = "comment"
            in_comment = "-->" not in content
            raw_owner = tuple(containers) if in_comment else None
        elif kind == "prose":
            opener_end = next(
                (end for start, end in TOKEN_ENDED_BLOCKS if start.match(content)), None
            )
            if opener_end is not None:
                kind = "html"
                token_end = None if opener_end.search(content) else opener_end
                raw_owner = tuple(containers) if token_end is not None else None
            elif _opens_html_block(content):
                kind = "html"
                html_blank_ended = True
                raw_owner = tuple(containers)
            elif not paragraph_open and TYPE7_START.match(content):
                kind = "html"
                html_blank_ended = True
                raw_owner = tuple(containers)
            else:
                match = _fence_opener(content)
                if match and 0 <= relative_indent <= 3:
                    kind = "fence"
                    fence = (
                        match.group("marker")[0], len(match.group("marker")), tuple(containers)
                    )
                    fence_open = True
                elif blank:
                    kind = "blank"

        _append_line(
            result, raw, offset, kind, content, frames, containers, fence_open, nested_ids
        )
        if table_lines is not None and line_index in table_lines:
            result[-1].wrappable = False
            top_paragraph = False
            _close_table_paragraphs(frames, nested_states, result[-1].container_ids)
        offset += len(raw) + 1
    return result


def scan(text):
    """Return deterministic :class:`Line` classifications for ``text``."""
    provisional = _scan(text)
    table_lines = table_line_indexes(provisional)
    return provisional if not table_lines else _scan(text, table_lines)


def inline_regions(text):
    """Return source ranges whose inline Markdown state may legally continue."""
    found = []
    start = None
    previous_signature = None
    text_length = len(text)
    lines = scan(text)
    table_lines = table_line_indexes(lines)

    for index, line in enumerate(lines):
        line_start = line.offset
        next_line = min(text_length, line.offset + len(line.text) + 1)
        if line.kind != "prose":
            if start is not None and start < line_start:
                found.append((start, line_start))
            start = None
            previous_signature = None
            continue

        signature = (line.quote_depth, line.container_ids)
        leaf = index in table_lines or any(
            pattern.match(line.content) for pattern in (ATX, THEMATIC, LINK_DEFINITION)
        )
        if start is None:
            start = line_start
        elif signature != previous_signature or leaf:
            found.append((start, line_start))
            start = line_start

        if leaf or SETEXT.match(line.content):
            found.append((start, next_line))
            start = None
            previous_signature = None
        else:
            previous_signature = signature

    if start is not None and start < text_length:
        found.append((start, text_length))
    return found


def spans(text, kind):
    """Return source offsets for contiguous lines of ``kind`` (trailing blanks excluded)."""
    lines = scan(text)
    found = []
    start = None
    end = None
    for line in lines:
        if line.kind == kind:
            if start is None:
                start = line.offset
            if line.text.strip():
                end = line.offset + len(line.text)
        elif start is not None:
            found.append((start, end if end is not None else line.offset))
            start = end = None
    if start is not None:
        found.append((start, len(text) if end is None else end))
    return found


def continuation_opener(line, first_document=False, container_column=0):
    """Whether a generated continuation would begin a new block in its container context."""
    index = _index_at_column(line, container_column) if container_column else 0
    candidate = line[index:]
    if candidate.startswith("\t") or candidate.startswith("    "):
        return True
    if FENCE_LINE.match(candidate):
        return True
    if COMMENT_OPEN.match(candidate) or _opens_html_block(candidate):
        return True
    if any(start.match(candidate) for start, _end in TOKEN_ENDED_BLOCKS):
        return True
    if TYPE7_START.match(candidate):
        return True
    if ATX.match(candidate) or BLOCKQUOTE.match(candidate) or TABLE_ROW.match(candidate):
        return True
    if LIST_ITEM.match(candidate) or THEMATIC.match(candidate) or SETEXT.match(candidate):
        return True
    if LINK_DEFINITION.match(candidate):
        return True
    if first_document and candidate.strip() == "---":
        return True
    return False
