#!/usr/bin/env python3
"""Gate leading headers against SKILL.md: header_restatement_check.py [--measure] <ceilings-file>."""

import io
import pathlib
import re
import sys
import tokenize

from doc_restatement_check import WINDOW, repo_root, runs

SKILL = "plugins/copilot-tools/skills/review-loop/SKILL.md"
HEADER_GLOBS = (
    "plugins/copilot-tools/skills/review-loop/scripts/*.sh",
    "plugins/copilot-tools/skills/review-loop/scripts/tests/lib/*.py",
)


def load_header_ceilings(path):
    ceilings = {}
    for number, line in enumerate(path.read_text().splitlines(), 1):
        if not line.strip() or line.lstrip().startswith("#"):
            continue
        fields = line.split("\t")
        if (
            len(fields) != 2
            or not fields[0].strip()
            or not re.fullmatch(r"[0-9]+", fields[1].strip())
        ):
            raise ValueError(f"{path}:{number}: invalid ceiling row; expected path<TAB>nonnegative int")
        name = fields[0].strip()
        if name in ceilings:
            raise ValueError(f"{path}:{number}: duplicate ceiling for {name}")
        ceilings[name] = int(fields[1])
    if not ceilings:
        raise ValueError(f"no ceilings found in {path}")
    return ceilings


def source_runs(root):
    text = (root / SKILL).read_text()
    match = re.fullmatch(r"---\n(.*?)\n---\n(.*)", text, re.DOTALL)
    # Only the current plain name/description frontmatter shape is supported.
    frontmatter = (
        re.fullmatch(r"name: review-loop\ndescription: ([A-Za-z][^\n]*)", match[1]) if match else None
    )
    if (
        not frontmatter
        or re.search(r":(?:[ \t]|$)", re.split(r"[ \t]+#", frontmatter[1], maxsplit=1)[0])
        or not re.search(r"(?m)^# [^\n]+", match[2])
        or not runs(re.sub(r"(?m)^#+[^\n]*", "", match[2]), 1)
    ):
        raise ValueError(f"{SKILL}: malformed or empty source; expected SKILL frontmatter and body")
    source = runs(match[2], WINDOW)
    if not source:
        raise ValueError(f"no {WINDOW}-word runs in {SKILL} body")
    return source


def leading_docstring(text, path):
    # Inspect only a leading string statement and its grouping, not the implementation.
    if not re.match(r"(?:\s|\\\n|#[^\n]*\n|\()*[rRuU]?(\"\"\"|'''|\"|')", text):
        return None
    tokens = tokenize.generate_tokens(io.StringIO(text).readline)
    depth = 0
    try:
        token = next(tokens)
        while token.string == "(" or token.type in (tokenize.NL, tokenize.NEWLINE, tokenize.COMMENT):
            if token.string == "(":
                depth += 1
            token = next(tokens)
        if token.type != tokenize.STRING:
            raise ValueError(f"{path}: malformed leading docstring")
        opening = re.match(r"[rRuU]?(\"\"\"|'''|\"|')", token.string)
        if not opening:
            return None
        content = token.string[opening.end():-len(opening[1])]
        end = token.end
        adjacent = False
        for token in tokens:
            if token.type == tokenize.STRING:
                adjacent = True
                end = token.end
            elif depth and token.type in (tokenize.NL, tokenize.COMMENT):
                continue
            elif depth and token.string == ")":
                depth -= 1
                end = token.end
            elif token.string in (")", "]", "}") or token.type == tokenize.ERRORTOKEN:
                raise ValueError(f"{path}: malformed leading docstring")
            elif not depth and (
                token.type in (tokenize.NEWLINE, tokenize.ENDMARKER, tokenize.COMMENT)
                or token.string == ";"
            ):
                break
            else:
                return None
        if adjacent:
            raise ValueError(f"{path}: adjacent leading string literals are unsupported")
    except tokenize.TokenError as error:
        raise ValueError(f"{path}: malformed leading docstring") from error
    offset = sum(len(line) + 1 for line in text.split("\n")[:end[0] - 1]) + end[1]
    return content, text[offset:]


def header(path):
    text = path.read_text()
    if text.startswith("#!"):
        text = text.partition("\n")[2]
    parts = []
    docstring_seen = False
    while text:
        line, _, rest = text.partition("\n")
        if not line.strip():
            text = rest
        elif line.lstrip().startswith("#"):
            parts.append(line.lstrip()[1:])
            text = rest
        elif path.suffix == ".py" and not docstring_seen:
            extracted = leading_docstring(text, path)
            if extracted is None:
                break
            content, rest = extracted
            parts.append(content)
            docstring_seen = True
            suffix, _, text = rest.partition("\n")
            if suffix.strip() and not suffix.lstrip().startswith("#"):
                break
        else:
            break
    extracted = "\n".join(parts)
    if not runs(extracted, 1):
        raise ValueError(f"{path}: no extracted textual header")
    return extracted


def main(argv):
    args = argv[1:]
    measuring = bool(args and args[0] == "--measure")
    if measuring:
        args = args[1:]
    if len(args) != 1 or args[0].startswith("--"):
        print(__doc__)
        return 2

    ceilings_path = pathlib.Path(args[0]).resolve()
    root = repo_root(ceilings_path)
    ceilings = load_header_ceilings(ceilings_path)
    source = source_runs(root)
    population = {
        path.relative_to(root).as_posix()
        for pattern in HEADER_GLOBS
        for path in root.glob(pattern)
        if path.is_file()
    }
    problems = [
        f"{rel}: on disk in the covered header set but named in no ceilings row"
        for rel in sorted(population - ceilings.keys())
    ]
    for rel in sorted(ceilings.keys() - population):
        reason = "outside the covered header set" if (root / rel).is_file() else "not on disk"
        problems.append(f"{rel}: named in the ceilings file but {reason}")
    if problems:
        print("\n".join(problems))
        return 1

    for rel in sorted(population):
        hits = runs(header(root / rel), WINDOW) & source
        live, ceiling = len(hits), ceilings[rel]
        samples = [" ".join(hit) for hit in sorted(hits)[:3]]
        if measuring:
            print(f"{live:5d}  (ceiling {ceiling:5d})  {rel}  source={SKILL}")
            for sample in samples:
                print(f"           {sample!r}")
        elif live > ceiling:
            problems.append(
                f"{rel}: {live} distinct {WINDOW}-word runs shared with {SKILL}, "
                f"ceiling {ceiling}. Example: {samples[0]!r}"
            )
    if problems:
        print("\n".join(problems))
        return 1
    return 0


if __name__ == "__main__":
    try:
        sys.exit(main(sys.argv))
    except (OSError, UnicodeError, ValueError) as error:
        sys.exit(f"HEADER_RESTATEMENT_ERROR={error}")
