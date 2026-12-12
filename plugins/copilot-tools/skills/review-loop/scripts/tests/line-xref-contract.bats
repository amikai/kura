#!/usr/bin/env bats
# Static contract checks banning positional line cross-references in the review-loop doc set.
#
# Why static rather than behavioural: a hand-run `rg -n 'line [0-9]{2,4}'` misses the prose form,
# because that pattern only looks for digits after the literal word "line". Reading the docs as
# text covers both the numeric and the prose-distance shape.

DETECT="${BATS_TEST_DIRNAME}/lib/no_positional_line_refs.py"
DOC_DIR="${BATS_TEST_DIRNAME}/../.."

@test "SKILL.md and agents/*.md carry no positional line cross-references" {
  tmp="${BATS_TEST_TMPDIR}/docset"
  mkdir -p "${tmp}/agents"
  cp "${DOC_DIR}/SKILL.md" "${tmp}/"
  cp "${BATS_TEST_DIRNAME}/../../../../agents/"*.md "${tmp}/agents/"
  run python3 "${DETECT}" "${tmp}"
  [ "${status}" -eq 0 ] || { echo "${output}"; false; }
}

@test "the detector actually catches the shapes it exists for" {
  # Negative control, so a broken regex can't leave the test above vacuously green.
  tmp="${BATS_TEST_TMPDIR}/offenders"
  mkdir -p "${tmp}"
  cat > "${tmp}/offender.md" <<'EOF'
See line 42 above for the setup, or lines 100-105 for the full listing.
The parser lives in other-doc.md:77, right where it was left.
The check happens two lines up, and the guard clears itself 3 lines below.
Retry logic sits a few lines down from here, and the timeout constant several lines above.
The cutoff moved 12 lines further down, the flag was two lines earlier, and the guard sits
three lines back from the call site.
EOF
  run python3 "${DETECT}" "${tmp}"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"offender.md"* ]]
  [[ "${output}" == *"numeric line ref"* ]]
  [[ "${output}" == *"file.md:line ref"* ]]
  [[ "${output}" == *"line-distance ref"* ]]
}

@test "the detector does not flag self-anchoring directional references" {
  # This doc set uses this shape ~35 times, and a challenger explicitly judged it acceptable:
  # naming a durable anchor and saying which way to look is fine; naming a DISTANCE is not.
  tmp="${BATS_TEST_TMPDIR}/allowed"
  mkdir -p "${tmp}"
  cat > "${tmp}/allowed.md" <<'EOF'
See rule 2 and the bullet below for the exact mechanics.
Per the paragraph above, the field is owned by the monitor.
Handle it the same way the issue_reuse_url branch just below describes.
See the who-writes-what table's rows below for the full field list.
It sits just below the oldest unprocessed review, so `id > baseline` includes it.
Unlike the thread map further down, which outlives a single invocation, this one is transient.
EOF
  run python3 "${DETECT}" "${tmp}"
  [ "${status}" -eq 0 ] || { echo "${output}"; false; }
}

@test "the detector ignores these shapes inside a fenced code block" {
  tmp="${BATS_TEST_TMPDIR}/fenced"
  mkdir -p "${tmp}"
  cat > "${tmp}/fenced.md" <<'EOF'
Some prose here.

```json
{"path": "a.md", "line": 5, "comment": "see line 42 above, two lines up"}
```

More prose, clean.
EOF
  run python3 "${DETECT}" "${tmp}"
  [ "${status}" -eq 0 ] || { echo "${output}"; false; }
}

@test "the detector ignores an inner fence nested inside a longer outer fence" {
  # A four-backtick outer fence wrapping a complete ```json example, a shape agent briefs use. A
  # 3-char prefix match records the four-backtick opener as "```" and lets the inner ``` close it
  # early, flagging content that is still inside the outer block.
  tmp="${BATS_TEST_TMPDIR}/nested-fence"
  mkdir -p "${tmp}"
  cat > "${tmp}/nested.md" <<'EOF'
Some prose here.

````
```json
{"path": "a.md", "line": 42, "comment": "two lines up"}
```
````

More prose, clean.
EOF
  run python3 "${DETECT}" "${tmp}"
  [ "${status}" -eq 0 ] || { echo "${output}"; false; }
}

@test "the detector does not stay stuck open past a lone marker documenting how to open a fence" {
  # Load-bearing. A four-backtick outer fence whose body
  # contains a single lone ``` marker (the ordinary way a doc shows how to OPEN a fence) toggles a
  # 3-char prefix match open/close/open, so the parser is still "inside a fence" at the real
  # four-backtick closer and blanks every line after it -- including this file's trailing prose,
  # silently. That is a vacuous green: the contract test passes without having read the document.
  tmp="${BATS_TEST_TMPDIR}/lone-marker"
  mkdir -p "${tmp}"
  cat > "${tmp}/lone-marker.md" <<'EOF'
````
Open a fenced block like this:
```
````

Prose B mentions line 99 and MUST be flagged.
EOF
  run python3 "${DETECT}" "${tmp}"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"lone-marker.md"* ]]
}

@test "a closing fence carrying an info string does not close early and swallow the rest" {
  # Load-bearing: CommonMark 0.31.2 section 4.5's third rule, "closing code fences cannot have
  # info strings". The inner marker must match the
  # outer fence's own length (four backticks here) -- a SHORTER inner marker is already caught by
  # the existing length rule (a 4-backtick outer is not closed by a 3-backtick ```json line), so
  # this fixture uses a four-backtick ````json line: same character, same length, only an info
  # string distinguishes it from a real closer. A closer branch that matches on char/length alone
  # closes the outer fence there, and the real four-backtick closer then re-opens a new fence,
  # blanking every line after it to end of file, including the trailing prose this test asserts on.
  tmp="${BATS_TEST_TMPDIR}/info-string-close"
  mkdir -p "${tmp}"
  cat > "${tmp}/a.md" <<'EOF'
````
````json
a body line
````

Prose after mentions line 99 and MUST be flagged.
EOF
  run python3 "${DETECT}" "${tmp}"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"a.md"* ]]
}

@test "a three-backtick outer fence wrongly closed by a json-labeled inner fence swallows the rest" {
  # Load-bearing. Without the info-string rule the ```json line closes the three-backtick outer
  # fence (same character, same length), and the REAL closer then re-opens a new fence, blanking
  # the trailing prose this test asserts on.
  tmp="${BATS_TEST_TMPDIR}/three-backtick-info-string-close"
  mkdir -p "${tmp}"
  cat > "${tmp}/a.md" <<'EOF'
```
```json
a body line
```

Prose after mentions line 99 and MUST be flagged.
EOF
  run python3 "${DETECT}" "${tmp}"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"a.md"* ]]
}

@test "a top-level four-space fence marker cannot hide trailing prose" {
  tmp="${BATS_TEST_TMPDIR}/top-level-four-space-opener"
  mkdir -p "${tmp}"
  cat > "${tmp}/a.md" <<'EOF'
    ```
Prose after mentions line 99 and MUST be flagged.
EOF
  run python3 "${DETECT}" "${tmp}"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"a.md:2 (numeric line ref: \"line 99\")"* ]]
}

@test "a four-space apparent closer stays inside a top-level fence" {
  tmp="${BATS_TEST_TMPDIR}/top-level-four-space-closer"
  mkdir -p "${tmp}"
  cat > "${tmp}/a.md" <<'EOF'
```
    ```
body text
  ```
Prose after mentions line 99 and MUST be flagged.
EOF
  run python3 "${DETECT}" "${tmp}"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"a.md:5 (numeric line ref: \"line 99\")"* ]]
}

@test "a fence may be indented relative to nested ordered and bullet list items" {
  tmp="${BATS_TEST_TMPDIR}/nested-list-fence"
  mkdir -p "${tmp}"
  cat > "${tmp}/a.md" <<'EOF'
1. ordered item
   - bullet item
     ```json
     {"line": 42, "comment": "two lines up"}
        ```
EOF
  run python3 "${DETECT}" "${tmp}"
  [ "${status}" -eq 0 ] || { echo "${output}"; false; }
}

@test "a tilde fence may be nested through repeated blockquotes and list items" {
  tmp="${BATS_TEST_TMPDIR}/blockquote-list-fence"
  mkdir -p "${tmp}"
  cat > "${tmp}/a.md" <<'EOF'
> > 1. ordered item
> >    - bullet item
> >      ~~~text
> >      line 42 and two lines up are fenced
> >        ~~~
EOF
  run python3 "${DETECT}" "${tmp}"
  [ "${status}" -eq 0 ] || { echo "${output}"; false; }
}

@test "leaving a list container ends its unclosed fence and reprocesses outer prose" {
  tmp="${BATS_TEST_TMPDIR}/list-container-exit"
  mkdir -p "${tmp}"
  cat > "${tmp}/a.md" <<'EOF'
- bullet item
  ```
  fenced line 42 must stay ignored
Top-level prose mentions line 99 and MUST be flagged.
EOF
  run python3 "${DETECT}" "${tmp}"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"a.md:4 (numeric line ref: \"line 99\")"* ]]
  [[ "${output}" != *"line 42"* ]]
}

@test "a continued list survives a blank before a nested fence and exits at a sibling" {
  tmp="${BATS_TEST_TMPDIR}/list-continuation-sibling"
  mkdir -p "${tmp}"
  cat > "${tmp}/a.md" <<'EOF'
1. ordered item
lazy continuation

   ```
   fenced line 42 must stay ignored
     ```
2. sibling mentions line 99 and MUST be flagged.
EOF
  run python3 "${DETECT}" "${tmp}"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"a.md:7 (numeric line ref: \"line 99\")"* ]]
  [[ "${output}" != *"line 42"* ]]
}

@test "a lazy blockquote continuation retains paragraph state until a real exit" {
  lazy="${BATS_TEST_TMPDIR}/lazy-blockquote"
  exited="${BATS_TEST_TMPDIR}/exited-blockquote"
  mkdir -p "${lazy}" "${exited}"
  cat > "${lazy}/a.md" <<'EOF'
> paragraph
lazy continuation
> 2. ```
> line 42 must be reported
EOF
  run python3 "${DETECT}" "${lazy}"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *'a.md:4 (numeric line ref: "line 42")'* ]]

  cat > "${lazy}/nested.md" <<'EOF'
> > paragraph
> lazy continuation
> > 2. ```
> >    line 77 must be reported
EOF
  run python3 "${DETECT}" "${lazy}"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *'nested.md:4 (numeric line ref: "line 77")'* ]]

  cat > "${lazy}/list.md" <<'EOF'
- > paragraph
  lazy continuation
  > 2. ```
  >    line 88 must be reported
EOF
  run python3 "${DETECT}" "${lazy}"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *'list.md:4 (numeric line ref: "line 88")'* ]]

  cat > "${lazy}/growing.md" <<'EOF'
> outer
> > paragraph
> lazy continuation
> > 2. ```
> >    line 66 must be reported
EOF
  run python3 "${DETECT}" "${lazy}"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *'growing.md:5 (numeric line ref: "line 66")'* ]]

  cat > "${exited}/heading.md" <<'EOF'
> outer paragraph
> > # inner heading
> 2. ```
>    fenced line 77 stays ignored
EOF
  run python3 "${DETECT}" "${exited}"
  [ "${status}" -eq 0 ] || { echo "${output}"; false; }

  cat > "${exited}/a.md" <<'EOF'
> paragraph

> 2. ```
>    fenced line 42 stays ignored
EOF
  run python3 "${DETECT}" "${exited}"
  [ "${status}" -eq 0 ] || { echo "${output}"; false; }

  nested_list="${BATS_TEST_TMPDIR}/nested-list-boundary"
  too_deep="${BATS_TEST_TMPDIR}/nested-list-too-deep"
  mkdir -p "${nested_list}" "${too_deep}"
  cat > "${nested_list}/a.md" <<'EOF'
- > paragraph
    1. ```
       fenced line 42 stays ignored
       ```
EOF
  run python3 "${DETECT}" "${nested_list}"
  [ "${status}" -eq 0 ] || { echo "${output}"; false; }

  cat > "${too_deep}/a.md" <<'EOF'
- > paragraph
      1. lazy continuation mentions line 99 and MUST be flagged
EOF
  run python3 "${DETECT}" "${too_deep}"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *'a.md:2 (numeric line ref: "line 99")'* ]]
}

@test "excess list-marker padding retains item ownership and invalid markers do not" {
  excess="${BATS_TEST_TMPDIR}/excess-list-padding"
  ordinary="${BATS_TEST_TMPDIR}/ordinary-list-padding"
  invalid="${BATS_TEST_TMPDIR}/invalid-list-placement"
  mkdir -p "${excess}" "${ordinary}" "${invalid}"
  cat > "${excess}/a.md" <<'EOF'
-     indented item content
  ```
  fenced line 42 stays ignored
Top-level prose mentions line 99 and MUST be flagged.
EOF
  run python3 "${DETECT}" "${excess}"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *'a.md:4 (numeric line ref: "line 99")'* ]]
  [[ "${output}" != *"line 42"* ]]

  cat > "${ordinary}/a.md" <<'EOF'
- item
  ```
  fenced line 42 stays ignored
  ```
EOF
  run python3 "${DETECT}" "${ordinary}"
  [ "${status}" -eq 0 ] || { echo "${output}"; false; }

  cat > "${invalid}/a.md" <<'EOF'
    - this is indented code, not a list item
```
fenced line 99 stays ignored
EOF
  run python3 "${DETECT}" "${invalid}"
  [ "${status}" -eq 0 ] || { echo "${output}"; false; }
}

@test "type-six HTML blocks suspend Markdown only until their terminating blank" {
  tmp="${BATS_TEST_TMPDIR}/type-six-html"
  mkdir -p "${tmp}"
  cat > "${tmp}/a.md" <<'EOF'
<div>
2. ```
   raw HTML mentions line 42 and MUST be reported.

```
fenced line 99 stays ignored
EOF
  run python3 "${DETECT}" "${tmp}"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *'a.md:3 (numeric line ref: "line 42")'* ]]
  [[ "${output}" != *"line 99"* ]]
}

@test "a continuation blockquote is parsed inside its active list item" {
  tmp="${BATS_TEST_TMPDIR}/list-before-blockquote"
  control="${BATS_TEST_TMPDIR}/list-before-blockquote-control"
  mkdir -p "${tmp}" "${control}"
  cat > "${tmp}/a.md" <<'EOF'
- item
  > ```
  > fenced line 42 stays ignored
> outer quote mentions line 99 and MUST be flagged.
EOF
  run python3 "${DETECT}" "${tmp}"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *'a.md:4 (numeric line ref: "line 99")'* ]]
  [[ "${output}" != *"line 42"* ]]

  cat > "${control}/a.md" <<'EOF'
- item
  > ```
  > fenced line 42 stays ignored
  > ```
EOF
  run python3 "${DETECT}" "${control}"
  [ "${status}" -eq 0 ] || { echo "${output}"; false; }
}

@test "under-indented non-lazy content retreats to a matching list ancestor" {
  outer="${BATS_TEST_TMPDIR}/outer-list-retreat"
  quoted_outer="${BATS_TEST_TMPDIR}/quoted-outer-list-retreat"
  top="${BATS_TEST_TMPDIR}/top-level-list-exit"
  lazy="${BATS_TEST_TMPDIR}/inner-list-lazy"
  mkdir -p "${outer}" "${quoted_outer}" "${top}" "${lazy}"
  cat > "${outer}/a.md" <<'EOF'
- outer
  - # inner heading
  outer paragraph
  ```
  fenced line 42 stays ignored
Top-level prose mentions line 99 and MUST be flagged.
EOF
  run python3 "${DETECT}" "${outer}"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *'a.md:6 (numeric line ref: "line 99")'* ]]
  [[ "${output}" != *"line 42"* ]]

  cat > "${quoted_outer}/a.md" <<'EOF'
- > paragraph
  - # inner heading
  outer paragraph
  > 2. ```
  >    fenced line 77 stays ignored
EOF
  run python3 "${DETECT}" "${quoted_outer}"
  [ "${status}" -eq 0 ] || { echo "${output}"; false; }

  cat > "${top}/a.md" <<'EOF'
- outer
  - # inner heading
top-level exit
```
fenced line 99 stays ignored
EOF
  run python3 "${DETECT}" "${top}"
  [ "${status}" -eq 0 ] || { echo "${output}"; false; }

  cat > "${lazy}/a.md" <<'EOF'
- outer
  - inner paragraph
  lazy continuation
  2. ```
  line 42 must be reported
EOF
  run python3 "${DETECT}" "${lazy}"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *'a.md:5 (numeric line ref: "line 42")'* ]]
}

@test "tabs use four-column stops for top-level and container-relative fences" {
  top="${BATS_TEST_TMPDIR}/top-level-tab"
  mkdir -p "${top}"
  printf '\t```\nProse after mentions line 99 and MUST be flagged.\n' > "${top}/a.md"
  run python3 "${DETECT}" "${top}"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"a.md:2 (numeric line ref: \"line 99\")"* ]]

  nested="${BATS_TEST_TMPDIR}/container-relative-tab"
  mkdir -p "${nested}"
  printf '%s\n' '- bullet item' $'  \t```' $'  \tfenced line 42' $'  \t```' > "${nested}/a.md"
  run python3 "${DETECT}" "${nested}"
  [ "${status}" -eq 0 ] || { echo "${output}"; false; }
}

@test "blockquote tabs retain their residual container-relative indentation" {
  tmp="${BATS_TEST_TMPDIR}/blockquote-tab"
  mkdir -p "${tmp}"
  printf '> \t```\n> \tfenced line 42 stays ignored\n> \t```\n' > "${tmp}/a.md"
  run python3 "${DETECT}" "${tmp}"
  [ "${status}" -eq 0 ] || { echo "${output}"; false; }
}

@test "a fence can retreat from a nested list item to its outer item" {
  tmp="${BATS_TEST_TMPDIR}/list-retreat"
  mkdir -p "${tmp}"
  cat > "${tmp}/a.md" <<'EOF'
1. parent
   - child
   ```
   fenced line 42 stays ignored
   ```
EOF
  run python3 "${DETECT}" "${tmp}"
  [ "${status}" -eq 0 ] || { echo "${output}"; false; }
}

@test "a non-one ordered marker cannot interrupt a paragraph" {
  interrupted="${BATS_TEST_TMPDIR}/ordered-interruption"
  mkdir -p "${interrupted}"
  cat > "${interrupted}/a.md" <<'EOF'
paragraph
2. ```
   line 99 must be reported
   ```
EOF
  run python3 "${DETECT}" "${interrupted}"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"a.md:3 (numeric line ref: \"line 99\")"* ]]

  nested="${BATS_TEST_TMPDIR}/nested-ordered-interruption"
  mkdir -p "${nested}"
  cat > "${nested}/a.md" <<'EOF'
- parent paragraph
  2. ```
     line 77 must be reported
     ```
EOF
  run python3 "${DETECT}" "${nested}"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"a.md:3 (numeric line ref: \"line 77\")"* ]]

  allowed="${BATS_TEST_TMPDIR}/ordered-after-boundary"
  mkdir -p "${allowed}"
  cat > "${allowed}/a.md" <<'EOF'
2. ```
   fenced line 42 stays ignored
   ```

paragraph

2. ```
   fenced line 99 stays ignored
   ```
EOF
  run python3 "${DETECT}" "${allowed}"
  [ "${status}" -eq 0 ] || { echo "${output}"; false; }
}

@test "an immediate blockquote tab retains unconsumed tab-stop columns" {
  tmp="${BATS_TEST_TMPDIR}/blockquote-immediate-tab"
  mkdir -p "${tmp}"
  printf '%s\n' '> - item' $'>\t```' '> line 42 must be reported outside the list fence' > "${tmp}/a.md"
  run python3 "${DETECT}" "${tmp}"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"a.md:3 (numeric line ref: \"line 42\")"* ]]
}

@test "non-paragraph headings do not block a non-one ordered list" {
  top="${BATS_TEST_TMPDIR}/ordered-after-heading"
  mkdir -p "${top}"
  cat > "${top}/a.md" <<'EOF'
# heading
2. ```
   fenced line 42 stays ignored
   ```
EOF
  run python3 "${DETECT}" "${top}"
  [ "${status}" -eq 0 ] || { echo "${output}"; false; }

  nested="${BATS_TEST_TMPDIR}/nested-ordered-after-heading"
  mkdir -p "${nested}"
  cat > "${nested}/a.md" <<'EOF'
- # heading
  2. ```
     fenced line 99 stays ignored
     ```
EOF
  run python3 "${DETECT}" "${nested}"
  [ "${status}" -eq 0 ] || { echo "${output}"; false; }
}

@test "an invalid backtick info string stays lazy prose during list retreat" {
  tmp="${BATS_TEST_TMPDIR}/invalid-fence-retreat"
  mkdir -p "${tmp}"
  cat > "${tmp}/a.md" <<'EOF'
1. parent
   - child
   ```bad`info
   line 42 must be reported
EOF
  run python3 "${DETECT}" "${tmp}"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"a.md:4 (numeric line ref: \"line 42\")"* ]]
}

@test "paragraph context survives indented continuations and standalone setext-like text" {
  top="${BATS_TEST_TMPDIR}/indented-paragraph-continuation"
  mkdir -p "${top}"
  cat > "${top}/a.md" <<'EOF'
paragraph
    continued
2. ```
   line 42 must be reported
   ```
EOF
  run python3 "${DETECT}" "${top}"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"a.md:4 (numeric line ref: \"line 42\")"* ]]

  standalone="${BATS_TEST_TMPDIR}/standalone-setext-like"
  mkdir -p "${standalone}"
  cat > "${standalone}/a.md" <<'EOF'
===
2. ```
   line 99 must be reported
   ```
EOF
  run python3 "${DETECT}" "${standalone}"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"a.md:3 (numeric line ref: \"line 99\")"* ]]

  nested="${BATS_TEST_TMPDIR}/nested-indented-continuation"
  mkdir -p "${nested}"
  cat > "${nested}/a.md" <<'EOF'
- paragraph
      continued
  2. ```
     line 77 must be reported
     ```
EOF
  run python3 "${DETECT}" "${nested}"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"a.md:4 (numeric line ref: \"line 77\")"* ]]
}

@test "fence closers accept only space and tab suffixes" {
  for name in vertical-tab form-feed; do
    tmp="${BATS_TEST_TMPDIR}/fence-close-${name}"
    mkdir -p "${tmp}"
    if [ "${name}" = vertical-tab ]; then
      invalid=$'```\v'
    else
      invalid=$'```\f'
    fi
    printf '```\n%s\n```\nprose line 99 must be reported\n' "${invalid}" > "${tmp}/a.md"
    run python3 "${DETECT}" "${tmp}"
    [ "${status}" -eq 1 ]
    [[ "${output}" == *"a.md:4 (numeric line ref: \"line 99\")"* ]]
  done
}

@test "CommonMark blank checks do not consume vertical tab or form feed" {
  for name in vertical-tab form-feed; do
    top="${BATS_TEST_TMPDIR}/blank-top-${name}"
    nested="${BATS_TEST_TMPDIR}/blank-list-${name}"
    mkdir -p "${top}" "${nested}"
    if [ "${name}" = vertical-tab ]; then
      separator=$'\v'
    else
      separator=$'\f'
    fi
    printf 'paragraph\n%s\n2. ```\n   line 42 must be reported\n   ```\n' "${separator}" > "${top}/a.md"
    run python3 "${DETECT}" "${top}"
    [ "${status}" -eq 1 ]
    [[ "${output}" == *"a.md:4 (numeric line ref: \"line 42\")"* ]]

    printf '%s\n' '- paragraph' "  ${separator}" '  2. ```' '     line 77 must be reported' '     ```' > "${nested}/a.md"
    run python3 "${DETECT}" "${nested}"
    [ "${status}" -eq 1 ]
    [[ "${output}" == *"a.md:4 (numeric line ref: \"line 77\")"* ]]
  done
}

@test "setext trailing whitespace accepts only space and tab" {
  for name in vertical-tab form-feed; do
    tmp="${BATS_TEST_TMPDIR}/setext-${name}"
    mkdir -p "${tmp}"
    if [ "${name}" = vertical-tab ]; then
      underline=$'===\v'
    else
      underline=$'===\f'
    fi
    printf 'paragraph\n%s\n2. ```\n   line 42 must be reported\n   ```\n' "${underline}" > "${tmp}/a.md"
    run python3 "${DETECT}" "${tmp}"
    [ "${status}" -eq 1 ]
    [[ "${output}" == *"a.md:4 (numeric line ref: \"line 42\")"* ]]
  done
}

@test "type-one HTML blocks do not block a non-one ordered list" {
  tmp="${BATS_TEST_TMPDIR}/ordered-after-html"
  mkdir -p "${tmp}"
  cat > "${tmp}/a.md" <<'EOF'
<script></script>
2. ```
   fenced line 42 stays ignored
   ```
EOF
  run python3 "${DETECT}" "${tmp}"
  [ "${status}" -eq 0 ] || { echo "${output}"; false; }
}

@test "type-one closing and self-closing tags cannot interrupt a paragraph" {
  for name in closing self-closing; do
    tmp="${BATS_TEST_TMPDIR}/type-one-${name}"
    mkdir -p "${tmp}"
    if [ "${name}" = closing ]; then
      boundary='</script>'
    else
      boundary='<script/>'
    fi
    printf 'paragraph\n%s\n2. ```\n   line 42 must be reported\n   ```\n' "${boundary}" > "${tmp}/a.md"
    run python3 "${DETECT}" "${tmp}"
    [ "${status}" -eq 1 ]
    [[ "${output}" == *"a.md:4 (numeric line ref: \"line 42\")"* ]]
  done
}

@test "form feed delimits a standard HTML block tag" {
  tmp="${BATS_TEST_TMPDIR}/html-form-feed"
  mkdir -p "${tmp}"
  printf $'paragraph\n<script\fdata-x></script>\n2. ```\n   fenced line 42 stays ignored\n   ```\n' > "${tmp}/a.md"
  run python3 "${DETECT}" "${tmp}"
  [ "${status}" -eq 0 ] || { echo "${output}"; false; }
}

@test "alternating quote and list containers preserve fence order" {
  tmp="${BATS_TEST_TMPDIR}/alternating-containers"
  mkdir -p "${tmp}"
  cat > "${tmp}/a.md" <<'EOF'
> - > - ```
>   >   line 42 stays fenced
>   >   ```
EOF
  run python3 "${DETECT}" "${tmp}"
  [ "${status}" -eq 0 ] || { echo "${output}"; false; }
}

@test "nested list state retreats before an outer quote leaf block" {
  tmp="${BATS_TEST_TMPDIR}/nested-list-quote-retreat"
  mkdir -p "${tmp}"
  cat > "${tmp}/a.md" <<'EOF'
- > - inner paragraph
  > # outer heading
  >   ```
  > - fenced line 42 stays ignored
  >   ```
EOF
  run python3 "${DETECT}" "${tmp}"
  [ "${status}" -eq 0 ] || { echo "${output}"; false; }

  cat > "${tmp}/surviving-ancestor.md" <<'EOF'
- > - inner paragraph
  >     - deep paragraph
  >     ```
  >     fenced line 77 stays ignored
  >     ```
EOF
  run python3 "${DETECT}" "${tmp}"
  [ "${status}" -eq 0 ] || { echo "${output}"; false; }

  cat > "${tmp}/matching-ancestor.md" <<'EOF'
- > - outer
  >   - # inner
  >   outer paragraph
  >   ```
  >   fenced line 88 stays ignored
  > outside ancestor line 99 MUST be flagged
EOF
  run python3 "${DETECT}" "${tmp}"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *'matching-ancestor.md:6 (numeric line ref: "line 99")'* ]]
  [[ "${output}" != *"line 88"* ]]
}

@test "list-contained blockquotes can open and close fenced code" {
  tmp="${BATS_TEST_TMPDIR}/list-blockquote-fence"
  mkdir -p "${tmp}"
  cat > "${tmp}/a.md" <<'EOF'
- > ```
  > fenced line 42 stays ignored
  > ```
EOF
  run python3 "${DETECT}" "${tmp}"
  [ "${status}" -eq 0 ] || { echo "${output}"; false; }
}

@test "extra blockquote markers inside fenced bodies remain literal" {
  top="${BATS_TEST_TMPDIR}/top-fence-quote-body"
  mkdir -p "${top}"
  cat > "${top}/a.md" <<'EOF'
```
> fenced line 42 stays ignored
```
EOF
  run python3 "${DETECT}" "${top}"
  [ "${status}" -eq 0 ] || { echo "${output}"; false; }

  quoted="${BATS_TEST_TMPDIR}/quoted-fence-extra-quote"
  mkdir -p "${quoted}"
  cat > "${quoted}/a.md" <<'EOF'
> ```
> > fenced line 99 stays ignored
> ```
EOF
  run python3 "${DETECT}" "${quoted}"
  [ "${status}" -eq 0 ] || { echo "${output}"; false; }
}

@test "an unmarked blank exits a quoted unclosed fence" {
  tmp="${BATS_TEST_TMPDIR}/quoted-fence-blank-exit"
  mkdir -p "${tmp}"
  cat > "${tmp}/a.md" <<'EOF'
> ```
> code

> prose line 99 must be reported
EOF
  run python3 "${DETECT}" "${tmp}"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"a.md:4 (numeric line ref: \"line 99\")"* ]]
}

@test "an empty list item cannot interrupt a paragraph" {
  interrupted="${BATS_TEST_TMPDIR}/empty-list-interruption"
  mkdir -p "${interrupted}"
  cat > "${interrupted}/a.md" <<'EOF'
paragraph
+
    ```
    line 42 must be reported
    ```
EOF
  run python3 "${DETECT}" "${interrupted}"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"a.md:4 (numeric line ref: \"line 42\")"* ]]

  allowed="${BATS_TEST_TMPDIR}/empty-list-at-boundary"
  mkdir -p "${allowed}"
  cat > "${allowed}/a.md" <<'EOF'
+
    ```
    fenced line 99 stays ignored
    ```
EOF
  run python3 "${DETECT}" "${allowed}"
  [ "${status}" -eq 0 ] || { echo "${output}"; false; }
}

@test "custom tags and lowercase declarations do not end an active paragraph" {
  for name in custom-tag lowercase-declaration; do
    tmp="${BATS_TEST_TMPDIR}/${name}"
    mkdir -p "${tmp}"
    if [ "${name}" = custom-tag ]; then
      boundary='<div-custom>'
    else
      boundary='<![cdata['
    fi
    printf 'paragraph\n%s\n2. ```\n   line 42 must be reported\n   ```\n' "${boundary}" > "${tmp}/a.md"
    run python3 "${DETECT}" "${tmp}"
    [ "${status}" -eq 1 ]
    [[ "${output}" == *"a.md:4 (numeric line ref: \"line 42\")"* ]]
  done
}
