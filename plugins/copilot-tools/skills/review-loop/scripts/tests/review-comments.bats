#!/usr/bin/env bats
# Security and hydration contracts for review-comments.sh.

bats_require_minimum_version 1.5.0
load 'test_helper'

SCRIPT="${BATS_TEST_DIRNAME}/../review-comments.sh"
SAFE_MAX=9007199254740991

setup() {
  setup_stub_path
  gh_log="${BATS_TEST_TMPDIR}/gh.log"
  scoped_body="${BATS_TEST_TMPDIR}/scoped.pages"
  flat_body="${BATS_TEST_TMPDIR}/flat.pages"
  temp_log="${BATS_TEST_TMPDIR}/temp.log"
  : > "${gh_log}"
  printf '[]' > "${scoped_body}"
  printf '[]' > "${flat_body}"
  export GH_LOG="${gh_log}" SCOPED_BODY="${scoped_body}" FLAT_BODY="${flat_body}"
  export TEMP_LOG="${temp_log}" SCOPED_STATUS=0 FLAT_STATUS=0
  export SCOPED_FAIL_PAGE=0 FLAT_FAIL_PAGE=0 STDERR_BYTES=0 SEND_TERM=0
  unset REVIEW_COMMENTS_SCOPED_MAX_BYTES REVIEW_COMMENTS_SCOPED_MAX_PAGES
  unset REVIEW_COMMENTS_SCOPED_MAX_ROWS REVIEW_COMMENTS_FLAT_MAX_BYTES
  unset REVIEW_COMMENTS_FLAT_MAX_PAGES REVIEW_COMMENTS_FLAT_MAX_ROWS
  stub_bin gh <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "${GH_LOG}"
for d in "${TMPDIR:-/tmp}"/review-comments.*; do
  [ -d "$d" ] || continue
  # GNU stat reads -f as --file-system and prints a report before failing; BSD stat rejects -c
  # without output.
  mode=$(stat -c '%a' "$d" 2>/dev/null || stat -f '%Lp' "$d")
  printf 'dir=%s mode=%s files=' "$d" "$mode" >> "${TEMP_LOG}"
  (cd "$d" && printf '%s,' *) >> "${TEMP_LOG}"
  printf '\n' >> "${TEMP_LOG}"
done
if [ "${STDERR_BYTES:-0}" -gt 0 ]; then
  head -c "${STDERR_BYTES}" /dev/zero | tr '\0' X >&2
fi
if [ "${SEND_TERM:-0}" = 1 ]; then
  kill -TERM "$PPID"
  sleep 1
fi
request="$*"
serve_pages() { # body-file status label fail-page
  local body_file="$1" status="$2" label="$3" fail_page="$4" page pages
  [ "$status" -eq 0 ] || exit "$status"
  if [[ "$request" == *"--paginate"* ]]; then
    pages=$(python3 - "$body_file" <<'PY'
import json, pathlib, sys
text=pathlib.Path(sys.argv[1]).read_text(); decoder=json.JSONDecoder(); at=0; count=0
while True:
    while at < len(text) and text[at].isspace(): at += 1
    if at == len(text): break
    _, at = decoder.raw_decode(text, at); count += 1
print(count)
PY
)
    for page in $(seq 2 "$pages" 2>/dev/null); do
      printf 'AUTO_PAGE %s page=%s\n' "$label" "$page" >> "${GH_LOG}"
    done
    cat "$body_file"
    return
  fi
  page=$(printf '%s' "$request" | sed -nE 's/.*[?&]page=([0-9]+).*/\1/p')
  page=${page:-1}
  if [ "$fail_page" -gt 0 ] && [ "$page" -eq "$fail_page" ]; then exit 1; fi
  python3 - "$body_file" "$page" <<'PY'
import json, pathlib, sys
text=pathlib.Path(sys.argv[1]).read_text(); page=int(sys.argv[2]); decoder=json.JSONDecoder(); at=0; docs=[]
while True:
    while at < len(text) and text[at].isspace(): at += 1
    if at == len(text): break
    value, at = decoder.raw_decode(text, at); docs.append(value)
print("HTTP/1.1 200 OK")
if page < len(docs): print(f'Link: <https://api.github.com/next?page={page + 1}>; rel="next"')
print()
if docs: print(json.dumps(docs[page - 1] if page <= len(docs) else [], separators=(",", ":")), end="")
PY
}
case "$request" in
  *"/reviews/"*"/comments?"*) serve_pages "${SCOPED_BODY}" "${SCOPED_STATUS:-0}" scoped "${SCOPED_FAIL_PAGE:-0}" ;;
  *"/pulls/"*"/comments?"*)   serve_pages "${FLAT_BODY}" "${FLAT_STATUS:-0}" flat "${FLAT_FAIL_PAGE:-0}" ;;
  *) echo unexpected >&2; exit 99 ;;
esac
EOF
}

run_rc() {
  run --separate-stderr "${SCRIPT}" o r 7 5000
}

json_lines() {
  printf '%s\n' "$output" | jq -c -s '.'
}

@test "hydrates only null lines by exact id and review while preserving scoped set and order" {
  printf '%s' '[{"id":11,"path":"a.sh","line":null,"body":"first"},{"id":12,"path":"b.sh","line":9,"body":"second"}]' > "$scoped_body"
  printf '%s' '[{"id":99,"pull_request_review_id":5000,"line":1},{"id":12,"pull_request_review_id":5000,"line":77},{"id":11,"pull_request_review_id":5000,"line":4}]' > "$flat_body"
  run_rc
  [ "$status" -eq 0 ]
  [ "$(json_lines)" = '[{"id":11,"path":"a.sh","line":4,"body":"first"},{"id":12,"path":"b.sh","line":9,"body":"second"}]' ]
  [ -z "$stderr" ]
}

@test "omitted scoped line is normalized to null and can be hydrated" {
  printf '%s' '[{"id":11,"path":"a","body":"missing line"}]' > "$scoped_body"
  printf '%s' '[{"id":11,"pull_request_review_id":5000,"line":4}]' > "$flat_body"
  run_rc
  [ "$status" -eq 0 ]
  [ "$output" = '{"id":11,"path":"a","line":4,"body":"missing line"}' ]
  [ -z "$stderr" ]
}

@test "missing flat ids and legitimate null lines remain null without warning" {
  printf '%s' '[{"id":11,"path":"a","line":null,"body":"matched"},{"id":13,"path":"b","line":null,"body":"missing"}]' > "$scoped_body"
  printf '%s' '[{"id":11,"pull_request_review_id":5000,"line":null,"subject_type":"file"},{"id":12,"pull_request_review_id":5000,"line":4}]' > "$flat_body"
  run_rc
  [ "$status" -eq 0 ]
  [ "$(printf '%s\n' "$output" | jq -c -s '.')" = '[{"id":11,"path":"a","line":null,"body":"matched"},{"id":13,"path":"b","line":null,"body":"missing"}]' ]
  [ -z "$stderr" ]
}

@test "each candidate-local ownership or line defect disables only that known candidate" {
  local bad
  for bad in \
    '{"id":11,"line":4}' \
    '{"id":11,"pull_request_review_id":"5000","line":4}' \
    '{"id":11,"pull_request_review_id":9007199254740992,"line":4}' \
    '{"id":11,"pull_request_review_id":6000,"line":4}' \
    '{"id":11,"pull_request_review_id":5000,"line":"4"}' \
    '{"id":11,"pull_request_review_id":5000,"line":0}' \
    '{"id":11,"pull_request_review_id":5000,"line":9007199254740992}'
  do
    printf '%s' '[{"id":11,"path":"a","line":null,"body":"bad"},{"id":12,"path":"b","line":null,"body":"good"}]' > "$scoped_body"
    printf '[%s,%s]' "$bad" '{"id":12,"pull_request_review_id":5000,"line":8}' > "$flat_body"
    run_rc
    [ "$status" -eq 0 ]
    [ "$(printf '%s\n' "$output" | jq -c -s 'map(.line)')" = '[null,8]' ]
    [ "$stderr" = 'REVIEW_COMMENTS_WARNING=flat candidate rejected id=11' ]
  done
}

@test "every global flat trust failure disables all hydration with one fixed warning" {
  local body status_code
  while IFS='|' read -r body status_code; do
    printf '%s' '[{"id":11,"path":"a","line":null,"body":"x"},{"id":12,"path":"b","line":null,"body":"y"}]' > "$scoped_body"
    printf '%s' "$body" > "$flat_body"
    export FLAT_STATUS="$status_code"
    run_rc
    [ "$status" -eq 0 ]
    [ "$(printf '%s\n' "$output" | jq -c -s 'map(.line)')" = '[null,null]' ]
    [ "$stderr" = 'REVIEW_COMMENTS_WARNING=flat hydration unavailable' ]
  done <<'CASES'
[]|1
|0
{}|0
[1]|0
[{"id":"11","pull_request_review_id":5000,"line":4}]|0
[{"id":11,"pull_request_review_id":5000,"line":4}][{"id":11,"pull_request_review_id":5000,"line":5}]|0
CASES
}

@test "unrelated valid ids are ignored before ownership and line inspection" {
  printf '%s' '[{"id":11,"path":"a","line":null,"body":"x"}]' > "$scoped_body"
  printf '%s' '[{"id":99,"pull_request_review_id":"evil","line":"evil"},{"id":11,"pull_request_review_id":5000,"line":4}]' > "$flat_body"
  run_rc
  [ "$status" -eq 0 ]
  [ "$output" = '{"id":11,"path":"a","line":4,"body":"x"}' ]
  [ -z "$stderr" ]
}

@test "scoped pagination and schema failures hard fail with empty stdout" {
  local body
  for body in '' '{}' '[1]' \
    '[{"path":"a","line":1,"body":"x"}]' \
    '[{"id":"11","path":"a","line":1,"body":"x"}]' \
    '[{"id":11,"path":1,"line":1,"body":"x"}]' \
    '[{"id":11,"path":"a","line":0,"body":"x"}]' \
    '[{"id":11,"path":"a","line":1,"body":1}]' \
    '[{"id":11,"path":"a","line":1,"body":"x"}][{"id":11,"path":"b","line":2,"body":"y"}]'
  do
    printf '%s' "$body" > "$scoped_body"
    run_rc
    [ "$status" -ne 0 ]
    [ -z "$output" ]
    [[ "$stderr" == REVIEW_COMMENTS_ERROR=* ]]
  done
}

@test "scoped page-two fetch failure withholds all stdout" {
  printf '%s' '[{"id":11,"path":"a","line":1,"body":"x"}][{"id":12,"path":"b","line":2,"body":"y"}]' > "$scoped_body"
  export SCOPED_FAIL_PAGE=2
  run_rc
  [ "$status" -ne 0 ]
  [ -z "$output" ]
  [ "$(grep -c 'page=2' "$gh_log")" -eq 1 ]
}

@test "one empty scoped page succeeds and skips the flat endpoint" {
  printf '%s' '[]' > "$scoped_body"
  run_rc
  [ "$status" -eq 0 ]
  [ -z "$output" ]
  [ "$(wc -l < "$gh_log" | tr -d ' ')" -eq 1 ]
  refute grep -q '/pulls/7/comments' "$gh_log"
}

@test "all non-null scoped rows skip the flat endpoint" {
  printf '%s' '[{"id":11,"path":"a","line":4,"body":"x"}]' > "$scoped_body"
  run_rc
  [ "$status" -eq 0 ]
  [ "$output" = '{"id":11,"path":"a","line":4,"body":"x"}' ]
  [ -z "$stderr" ]
  [ "$(wc -l < "$gh_log" | tr -d ' ')" -eq 1 ]
  refute grep -q '/pulls/7/comments' "$gh_log"
}

@test "multiple concatenated array pages are accepted for both endpoints" {
  printf '%s' '[{"id":11,"path":"a","line":null,"body":"x"}][{"id":12,"path":"b","line":null,"body":"y"}]' > "$scoped_body"
  printf '%s' '[{"id":12,"pull_request_review_id":5000,"line":8}][{"id":11,"pull_request_review_id":5000,"line":4}]' > "$flat_body"
  run_rc
  [ "$status" -eq 0 ]
  [ "$(printf '%s\n' "$output" | jq -c -s 'map(.line)')" = '[4,8]' ]
}

@test "safe integer maximum stays exact and adjacent out-of-range ids cannot collide" {
  printf '%s' "[{\"id\":${SAFE_MAX},\"path\":\"a\",\"line\":null,\"body\":\"x\"}]" > "$scoped_body"
  printf '%s' "[{\"id\":${SAFE_MAX},\"pull_request_review_id\":5000,\"line\":4}]" > "$flat_body"
  run_rc
  [ "$status" -eq 0 ]
  [ "$(printf '%s' "$output" | jq -r '.id')" = "$SAFE_MAX" ]
  [ "$(printf '%s' "$output" | jq -r '.line')" = 4 ]
  printf '%s' "[{\"id\":9007199254740992,\"pull_request_review_id\":5000,\"line\":9}]" > "$flat_body"
  run_rc
  [ "$status" -eq 0 ]
  [ "$(printf '%s' "$output" | jq -r '.line')" = null ]
  [ "$stderr" = 'REVIEW_COMMENTS_WARNING=flat hydration unavailable' ]
  printf '%s' '[{"id":9007199254740992,"path":"a","line":1,"body":"x"}]' > "$scoped_body"
  run_rc
  [ "$status" -ne 0 ]
  [ -z "$output" ]
}

@test "invalid route arguments make no network call or temporary directory" {
  local args before after
  while IFS= read -r args; do
    before=$(find "$BATS_TEST_TMPDIR" -maxdepth 1 -type d | wc -l)
    # shellcheck disable=SC2086
    run --separate-stderr "$SCRIPT" $args
    [ "$status" -ne 0 ]
    [ ! -s "$gh_log" ]
    after=$(find "$BATS_TEST_TMPDIR" -maxdepth 1 -type d | wc -l)
    [ "$before" -eq "$after" ]
  done <<'ARGS'
. r 7 5000
.. r 7 5000
o . 7 5000
o .. 7 5000
o/r x 7 5000
o r?x 7 5000
o r#x 7 5000
o r 01 5000
o r 0 5000
o r 9007199254740992 5000
o r 7 01
ARGS
}

@test "API strings containing controls shell and jq syntax remain inert JSON" {
  printf '%s' '[{"id":11,"path":"a\n$(touch /tmp/issue144-pwn)","line":null,"body":"\" | .evil // \""}]' > "$scoped_body"
  printf '%s' '[{"id":11,"pull_request_review_id":5000,"line":4}]' > "$flat_body"
  rm -f /tmp/issue144-pwn
  run_rc
  [ "$status" -eq 0 ]
  [ "$(printf '%s' "$output" | jq -r '.path')" = $'a\n$(touch /tmp/issue144-pwn)' ]
  [ ! -e /tmp/issue144-pwn ]
}

@test "endpoint stderr is discarded and diagnostics remain fixed and bounded" {
  printf '%s' '[{"id":11,"path":"a","line":1,"body":"x"}]' > "$scoped_body"
  export STDERR_BYTES=200000 SCOPED_STATUS=1
  run_rc
  [ "$status" -ne 0 ]
  [ "$stderr" = 'REVIEW_COMMENTS_ERROR=scoped fetch failed' ]
  [ ${#stderr} -lt 100 ]
  refute find "$BATS_TEST_TMPDIR" -type f -name '*stderr*' -size +0c | grep -q .
  printf '%s' '[{"id":11,"path":"a","line":null,"body":"x"}]' > "$scoped_body"
  export SCOPED_STATUS=0 FLAT_STATUS=1
  run_rc
  [ "$status" -eq 0 ]
  [ "$output" = '{"id":11,"path":"a","line":null,"body":"x"}' ]
  [ "$stderr" = 'REVIEW_COMMENTS_WARNING=flat hydration unavailable' ]
}

@test "lower test overrides exercise scoped and flat byte page and row budgets" {
  printf '%s' '[{"id":11,"path":"a","line":null,"body":"x"}][{"id":12,"path":"b","line":null,"body":"y"}]' > "$scoped_body"
  printf '%s' '[{"id":11,"pull_request_review_id":5000,"line":4}][{"id":12,"pull_request_review_id":5000,"line":8}]' > "$flat_body"
  export REVIEW_COMMENTS_SCOPED_MAX_BYTES=2
  run_rc; [ "$status" -ne 0 ]; [ -z "$output" ]
  unset REVIEW_COMMENTS_SCOPED_MAX_BYTES
  export REVIEW_COMMENTS_SCOPED_MAX_PAGES=1
  run_rc; [ "$status" -ne 0 ]; [ -z "$output" ]
  unset REVIEW_COMMENTS_SCOPED_MAX_PAGES
  export REVIEW_COMMENTS_SCOPED_MAX_ROWS=1
  run_rc; [ "$status" -ne 0 ]; [ -z "$output" ]
  unset REVIEW_COMMENTS_SCOPED_MAX_ROWS
  export REVIEW_COMMENTS_FLAT_MAX_BYTES=2
  run_rc; [ "$status" -eq 0 ]; [ "$(printf '%s\n' "$output" | jq -c -s 'map(.line)')" = '[null,null]' ]
  unset REVIEW_COMMENTS_FLAT_MAX_BYTES
  export REVIEW_COMMENTS_FLAT_MAX_PAGES=1
  run_rc; [ "$status" -eq 0 ]; [ "$(printf '%s\n' "$output" | jq -c -s 'map(.line)')" = '[null,null]' ]
  unset REVIEW_COMMENTS_FLAT_MAX_PAGES
  export REVIEW_COMMENTS_FLAT_MAX_ROWS=1
  run_rc; [ "$status" -eq 0 ]; [ "$(printf '%s\n' "$output" | jq -c -s 'map(.line)')" = '[null,null]' ]
}

@test "page and row budgets stop before the next scoped or flat request" {
  printf '%s' '[{"id":11,"path":"a","line":null,"body":"x"}][{"id":12,"path":"b","line":null,"body":"y"}]' > "$scoped_body"
  export REVIEW_COMMENTS_SCOPED_MAX_PAGES=1
  run_rc
  [ "$status" -ne 0 ]
  [ "$(grep -Ec 'reviews/.*/comments|AUTO_PAGE scoped' "$gh_log")" -eq 1 ]
  unset REVIEW_COMMENTS_SCOPED_MAX_PAGES

  : > "$gh_log"
  export REVIEW_COMMENTS_SCOPED_MAX_ROWS=1
  run_rc
  [ "$status" -ne 0 ]
  [ "$(grep -Ec 'reviews/.*/comments|AUTO_PAGE scoped' "$gh_log")" -eq 1 ]
  unset REVIEW_COMMENTS_SCOPED_MAX_ROWS

  : > "$gh_log"
  python3 - <<'PY' > "$scoped_body"
import json
for page in range(2):
    start = page * 100 + 1
    rows = [{"id": n, "path": "a", "line": None, "body": "x"} for n in range(start, start + 100)]
    print(json.dumps(rows, separators=(",", ":")), end="")
PY
  export REVIEW_COMMENTS_SCOPED_MAX_ROWS=101
  run_rc
  [ "$status" -ne 0 ]
  [ "$(grep -Ec 'reviews/.*/comments|AUTO_PAGE scoped' "$gh_log")" -eq 1 ]
  unset REVIEW_COMMENTS_SCOPED_MAX_ROWS

  : > "$gh_log"
  printf '%s' '[{"id":11,"path":"a","line":null,"body":"x"}]' > "$scoped_body"
  printf '%s' '[{"id":11,"pull_request_review_id":5000,"line":4}][{"id":12,"pull_request_review_id":5000,"line":8}]' > "$flat_body"
  export REVIEW_COMMENTS_FLAT_MAX_PAGES=1
  run_rc
  [ "$status" -eq 0 ]
  [ "$stderr" = 'REVIEW_COMMENTS_WARNING=flat hydration unavailable' ]
  [ "$(grep -Ec '/pulls/7/comments|AUTO_PAGE flat' "$gh_log")" -eq 1 ]
  unset REVIEW_COMMENTS_FLAT_MAX_PAGES

  : > "$gh_log"
  export REVIEW_COMMENTS_FLAT_MAX_ROWS=1
  run_rc
  [ "$status" -eq 0 ]
  [ "$stderr" = 'REVIEW_COMMENTS_WARNING=flat hydration unavailable' ]
  [ "$(grep -Ec '/pulls/7/comments|AUTO_PAGE flat' "$gh_log")" -eq 1 ]
  unset REVIEW_COMMENTS_FLAT_MAX_ROWS

  : > "$gh_log"
  python3 - <<'PY' > "$flat_body"
import json
for page in range(2):
    start = page * 100 + 1
    rows = [{"id": n, "pull_request_review_id": 5000, "line": 4} for n in range(start, start + 100)]
    print(json.dumps(rows, separators=(",", ":")), end="")
PY
  export REVIEW_COMMENTS_FLAT_MAX_ROWS=101
  run_rc
  [ "$status" -eq 0 ]
  [ "$stderr" = 'REVIEW_COMMENTS_WARNING=flat hydration unavailable' ]
  [ "$(grep -Ec '/pulls/7/comments|AUTO_PAGE flat' "$gh_log")" -eq 1 ]
  unset REVIEW_COMMENTS_FLAT_MAX_ROWS

  : > "$gh_log"
  printf '%s' '[{"id":11,"path":"a","line":1,"body":"x"}][{"id":12,"path":"b","line":1,"body":"y"}]' > "$scoped_body"
  export REVIEW_COMMENTS_SCOPED_MAX_BYTES=42
  run_rc
  [ "$status" -ne 0 ]
  [ "$(grep -Ec 'reviews/.*/comments|AUTO_PAGE scoped' "$gh_log")" -eq 1 ]
  unset REVIEW_COMMENTS_SCOPED_MAX_BYTES

  : > "$gh_log"
  printf '%s' '[{"id":11,"path":"a","line":null,"body":"x"}]' > "$scoped_body"
  printf '%s' '[{"id":11,"pull_request_review_id":5000,"line":4}][{"id":12,"pull_request_review_id":5000,"line":8}]' > "$flat_body"
  export REVIEW_COMMENTS_FLAT_MAX_BYTES=50
  run_rc
  [ "$status" -eq 0 ]
  [ "$stderr" = 'REVIEW_COMMENTS_WARNING=flat hydration unavailable' ]
  [ "$(grep -Ec '/pulls/7/comments|AUTO_PAGE flat' "$gh_log")" -eq 1 ]
  unset REVIEW_COMMENTS_FLAT_MAX_BYTES
}

@test "invalid budget overrides fail closed and larger values cannot raise hard maxima" {
  export REVIEW_COMMENTS_SCOPED_MAX_BYTES=bogus
  run_rc
  [ "$status" -ne 0 ]
  [ ! -s "$gh_log" ]
  export REVIEW_COMMENTS_SCOPED_MAX_BYTES=8388609
  python3 - <<'PY' > "$scoped_body"
import json
print(json.dumps([{"id": 11, "path": "a", "line": 1, "body": "x" * 8388608}], separators=(",", ":")), end="")
PY
  run_rc
  [ "$status" -ne 0 ]
  [ -z "$output" ]
}

@test "private fixed-name temporary files are cleaned on success and failures" {
  printf '%s' '[{"id":11,"path":"a","line":null,"body":"x"}]' > "$scoped_body"
  printf '%s' '[{"id":11,"pull_request_review_id":5000,"line":4}]' > "$flat_body"
  run_rc; [ "$status" -eq 0 ]
  grep -q 'mode=700' "$temp_log"
  grep -q 'scoped.pages' "$temp_log"
  refute grep -q 'stderr' "$temp_log"
  while IFS='|' read -r scoped_status flat_status body; do
    : > "$temp_log"
    export SCOPED_STATUS="$scoped_status" FLAT_STATUS="$flat_status"
    printf '%s' "$body" > "$scoped_body"
    run_rc
    if find "$BATS_TEST_TMPDIR" -maxdepth 1 -type d -name 'review-comments.????????' | grep -q .; then
      find "$BATS_TEST_TMPDIR" -maxdepth 1 -type d -name 'review-comments.????????'
      false
    fi
  done <<'CASES'
1|0|[]
0|1|[{"id":11,"path":"a","line":null,"body":"x"}]
0|0|{}
CASES
}

@test "signal cleanup preserves a nonzero result and removes the private directory" {
  export SEND_TERM=1
  run_rc
  [ "$status" -ne 0 ]
  [ -z "$output" ]
  if find "$BATS_TEST_TMPDIR" -maxdepth 1 -type d -name 'review-comments.????????' | grep -q .; then
    false
  fi
}

@test "mktemp failure is bounded and never invokes gh or unsafe cleanup" {
  stub_bin mktemp <<'EOF'
#!/usr/bin/env bash
case "$*" in
  *review-comments.*) exit 1 ;;
  *) exec /usr/bin/mktemp "$@" ;;
esac
EOF
  run_rc
  [ "$status" -ne 0 ]
  [ "$stderr" = 'REVIEW_COMMENTS_ERROR=temp creation failed' ]
  [ ! -s "$gh_log" ]
}

@test "stdout is exact compact JSONL with stable key order and warnings are stderr-only" {
  printf '%s' '[{"id":11,"path":"a","line":null,"body":"x"}]' > "$scoped_body"
  export FLAT_STATUS=1
  run_rc
  [ "$status" -eq 0 ]
  [ "$output" = '{"id":11,"path":"a","line":null,"body":"x"}' ]
  [ "$stderr" = 'REVIEW_COMMENTS_WARNING=flat hydration unavailable' ]
  [ "$(grep -c '^' <<< "$output")" -eq 1 ]
}

@test "gh calls use explicit bounded pages without pagination or output filters" {
  printf '%s' '[{"id":11,"path":"a","line":null,"body":"x"}]' > "$scoped_body"
  printf '%s' '[{"id":11,"pull_request_review_id":5000,"line":1}]' > "$flat_body"
  run_rc
  [ "$status" -eq 0 ]
  [ "$(wc -l < "$gh_log" | tr -d ' ')" -eq 2 ]
  [ "$(grep -c -- '--include' "$gh_log")" -eq 2 ]
  [ "$(grep -c 'page=1' "$gh_log")" -eq 2 ]
  refute grep -Eq -- '--paginate|--slurp|--jq|--template' "$gh_log"
}
