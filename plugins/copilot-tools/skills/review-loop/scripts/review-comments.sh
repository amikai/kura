#!/usr/bin/env bash
#
# review-comments.sh <owner> <repo> <pr> <review-id>
#
# The review-scoped endpoint is the sole discovery authority. The flat PR-comment endpoint is
# optional metadata used only to hydrate a null line after exact comment/review ownership checks.

set -euo pipefail

readonly SAFE_MAX=9007199254740991
readonly SCOPED_HARD_BYTES=8388608 SCOPED_HARD_PAGES=100 SCOPED_HARD_ROWS=1000
readonly FLAT_HARD_BYTES=33554432 FLAT_HARD_PAGES=100 FLAT_HARD_ROWS=10000

error() { printf 'REVIEW_COMMENTS_ERROR=%s\n' "$1" >&2; }
warning() { printf 'REVIEW_COMMENTS_WARNING=%s\n' "$1" >&2; }

safe_uint() {
  local value="$1"
  [[ "$value" =~ ^[1-9][0-9]*$ ]] || return 1
  (( ${#value} < ${#SAFE_MAX} )) && return 0
  (( ${#value} == ${#SAFE_MAX} )) && (( 10#$value <= SAFE_MAX ))
}

segment_ok() {
  [[ "$1" =~ ^[A-Za-z0-9_.-]+$ ]] && [[ "$1" != "." && "$1" != ".." ]]
}

if [ "$#" -ne 4 ] || ! segment_ok "${1:-}" || ! segment_ok "${2:-}" \
   || ! safe_uint "${3:-}" || ! safe_uint "${4:-}"; then
  error "invalid arguments"
  exit 2
fi
readonly owner="$1" repo="$2" pr="$3" review_id="$4"

bounded_limit() {
  local hard="$2" value="${!1:-$2}"
  safe_uint "$value" || return 1
  if (( 10#$value > hard )); then
    value="$hard"
  fi
  printf '%s' "$value"
}

if ! scoped_max_bytes=$(bounded_limit REVIEW_COMMENTS_SCOPED_MAX_BYTES "$SCOPED_HARD_BYTES") \
   || ! scoped_max_pages=$(bounded_limit REVIEW_COMMENTS_SCOPED_MAX_PAGES "$SCOPED_HARD_PAGES") \
   || ! scoped_max_rows=$(bounded_limit REVIEW_COMMENTS_SCOPED_MAX_ROWS "$SCOPED_HARD_ROWS") \
   || ! flat_max_bytes=$(bounded_limit REVIEW_COMMENTS_FLAT_MAX_BYTES "$FLAT_HARD_BYTES") \
   || ! flat_max_pages=$(bounded_limit REVIEW_COMMENTS_FLAT_MAX_PAGES "$FLAT_HARD_PAGES") \
   || ! flat_max_rows=$(bounded_limit REVIEW_COMMENTS_FLAT_MAX_ROWS "$FLAT_HARD_ROWS"); then
  error "invalid limits"
  exit 2
fi
readonly scoped_max_bytes scoped_max_pages scoped_max_rows
readonly flat_max_bytes flat_max_pages flat_max_rows

umask 077
tmp_dir=""
cleanup() {
  local rc=$?
  trap - EXIT HUP INT TERM
  if [ -n "$tmp_dir" ] && [ -d "$tmp_dir" ]; then
    rm -rf -- "$tmp_dir"
  fi
  exit "$rc"
}
trap cleanup EXIT
trap 'exit 129' HUP
trap 'exit 130' INT
trap 'exit 143' TERM
if ! tmp_dir=$(mktemp -d "${TMPDIR:-/tmp}/review-comments.XXXXXXXX"); then
  error "temp creation failed"
  exit 2
fi
readonly tmp_dir
readonly scoped_file="${tmp_dir}/scoped.pages"
readonly flat_file="${tmp_dir}/flat.pages"
readonly normalized_file="${tmp_dir}/scoped.normalized"
readonly joined_file="${tmp_dir}/joined.output"
readonly warning_file="${tmp_dir}/local.warnings"
: > "$scoped_file"

fetch_bounded='import json,re,subprocess,sys
url,target,max_bytes,max_pages,max_rows,page_size=(
    sys.argv[1],sys.argv[2],int(sys.argv[3]),int(sys.argv[4]),int(sys.argv[5]),int(sys.argv[6]))
page=1; total_bytes=0; total_rows=0
with open(target,"wb") as out:
    while True:
        page_url=url+("&" if "?" in url else "?")+f"page={page}"
        process=subprocess.Popen(
            ["gh","api","--hostname","github.com","--include",page_url],stdout=subprocess.PIPE,stderr=subprocess.DEVNULL)
        chunks=[]; raw_size=0; raw_cap=max_bytes-total_bytes+65536; overflow=False
        while True:
            chunk=process.stdout.read(65536)
            if not chunk: break
            raw_size += len(chunk)
            if raw_size > raw_cap:
                overflow=True; process.kill(); break
            chunks.append(chunk)
        status=process.wait()
        if overflow: sys.exit(20)
        if status != 0: sys.exit(10)
        raw=b"".join(chunks); match=re.search(br"\r?\n\r?\n",raw)
        if raw.startswith(b"HTTP/"):
            if match is None: sys.exit(20)
            headers=raw[:match.start()].decode("iso-8859-1")
            body=raw[match.end():]
        else:
            headers=""; body=raw
        total_bytes += len(body)
        if total_bytes > max_bytes: sys.exit(20)
        try: rows=json.loads(body.decode("utf-8"))
        except (UnicodeError,ValueError): sys.exit(20)
        if type(rows) is not list: sys.exit(20)
        total_rows += len(rows)
        if total_rows > max_rows: sys.exit(20)
        out.write(json.dumps(rows,separators=(",",":"),ensure_ascii=False).encode()+b"\n")
        has_next=bool(re.search(r"<[^>]+>;\s*rel=\"next\"",headers,re.I))
        if not has_next: break
        if page >= max_pages or total_bytes >= max_bytes \
           or max_rows-total_rows < page_size: sys.exit(20)
        page += 1'

scoped_url="repos/${owner}/${repo}/pulls/${pr}/reviews/${review_id}/comments?per_page=100"
if ! python3 -c "$fetch_bounded" "$scoped_url" "$scoped_file" \
    "$scoped_max_bytes" "$scoped_max_pages" "$scoped_max_rows" 100 2>/dev/null; then
  error "scoped fetch failed"
  exit 2
fi

parse_scoped='import json,sys
source,target,max_pages,max_rows=sys.argv[1],sys.argv[2],int(sys.argv[3]),int(sys.argv[4])
SAFE=9007199254740991
def posint(v): return type(v) is int and 1 <= v <= SAFE
def documents(text):
    decoder=json.JSONDecoder(); at=0; docs=[]
    while True:
        while at < len(text) and text[at].isspace(): at += 1
        if at == len(text): return docs
        value,at=decoder.raw_decode(text,at); docs.append(value)
text=open(source,encoding="utf-8").read()
try: pages=documents(text)
except (ValueError,UnicodeError): sys.exit(2)
if not pages or len(pages)>max_pages or any(type(page) is not list for page in pages): sys.exit(2)
rows=[]; seen=set()
for page in pages:
    for row in page:
        if type(row) is not dict: sys.exit(2)
        if set(("id","path","body"))-row.keys(): sys.exit(2)
        ident,path,line,body=row["id"],row["path"],row.get("line"),row["body"]
        if not posint(ident) or type(path) is not str or type(body) is not str: sys.exit(2)
        if line is not None and not posint(line): sys.exit(2)
        if ident in seen: sys.exit(2)
        seen.add(ident); rows.append({"id":ident,"path":path,"line":line,"body":body})
        if len(rows)>max_rows: sys.exit(2)
with open(target,"w",encoding="utf-8",newline="\n") as out:
    for row in rows: out.write(json.dumps(row,separators=(",",":"),ensure_ascii=False)+"\n")'
if ! python3 -c "$parse_scoped" "$scoped_file" "$normalized_file" \
    "$scoped_max_pages" "$scoped_max_rows" 2>/dev/null; then
  error "scoped response invalid"
  exit 2
fi

if [ ! -s "$normalized_file" ]; then
  exit 0
fi
if ! grep -Fq '"line":null' "$normalized_file"; then
  cat "$normalized_file"
  exit 0
fi

: > "$flat_file"
flat_url="repos/${owner}/${repo}/pulls/${pr}/comments?per_page=100"
if ! python3 -c "$fetch_bounded" "$flat_url" "$flat_file" \
    "$flat_max_bytes" "$flat_max_pages" "$flat_max_rows" 100 2>/dev/null; then
  warning "flat hydration unavailable"
  cat "$normalized_file"
  exit 0
fi

join_flat='import json,sys
scoped_path,flat_path,joined_path,warnings_path=sys.argv[1:5]
review,max_pages,max_rows=int(sys.argv[5]),int(sys.argv[6]),int(sys.argv[7])
SAFE=9007199254740991
def posint(v): return type(v) is int and 1 <= v <= SAFE
def documents(text):
    decoder=json.JSONDecoder(); at=0; docs=[]
    while True:
        while at < len(text) and text[at].isspace(): at += 1
        if at == len(text): return docs
        value,at=decoder.raw_decode(text,at); docs.append(value)
scoped=[json.loads(line) for line in open(scoped_path,encoding="utf-8")]
known={row["id"]:row for row in scoped}
try: pages=documents(open(flat_path,encoding="utf-8").read())
except (ValueError,UnicodeError): sys.exit(20)
if not pages or len(pages)>max_pages or any(type(page) is not list for page in pages): sys.exit(20)
index={}; count=0
for page in pages:
    for row in page:
        count += 1
        if count>max_rows or type(row) is not dict or not posint(row.get("id")): sys.exit(20)
        ident=row["id"]
        if ident in index: sys.exit(20)
        index[ident]=row
warnings=[]
for ident,row in known.items():
    if row["line"] is not None or ident not in index: continue
    candidate=index[ident]
    owner=candidate.get("pull_request_review_id"); line=candidate.get("line")
    if not posint(owner) or owner != review:
        warnings.append(ident); continue
    if line is None: continue
    if not posint(line):
        warnings.append(ident); continue
    row["line"]=line
with open(warnings_path,"w",encoding="ascii",newline="\n") as out:
    for ident in warnings: out.write(f"REVIEW_COMMENTS_WARNING=flat candidate rejected id={ident}\n")
with open(joined_path,"w",encoding="utf-8",newline="\n") as out:
    for row in scoped: out.write(json.dumps(row,separators=(",",":"),ensure_ascii=False)+"\n")'
if ! python3 -c "$join_flat" "$normalized_file" "$flat_file" "$joined_file" "$warning_file" \
    "$review_id" "$flat_max_pages" "$flat_max_rows" 2>/dev/null; then
  warning "flat hydration unavailable"
  cat "$normalized_file"
else
  cat "$warning_file" >&2
  cat "$joined_file"
fi
