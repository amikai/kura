# Shared bats-core helpers for the review-loop scripts test suite.
#
# stub_bin <name> <<'EOF' ... EOF
#   Writes an executable fake for <name> (gh/git/jq) into a per-test bin dir already on PATH via
#   PATH_PREPEND (see setup_stub_path below), whose body is whatever's piped in. The body sees its
#   own argv as "$@" -- match on "$*" with a `case` statement to canned-JSON-return per call shape.
#
# setup_stub_path
#   Creates a fresh per-test bin dir and prepends it to PATH; call once in `setup`.

FIXTURES="${BATS_TEST_DIRNAME}/fixtures"

# shellcheck source=../lib.sh
. "${BATS_TEST_DIRNAME}/../lib.sh"

# assert_matching_files <root> <name-glob> <expected-output> (empty for no matches).
assert_matching_files() {
  local root="$1" pattern="$2" expected="$3" status=1 output=""
  run find "${root}" -type f -name "${pattern}" -print
  [ "${status}" -eq 0 ] || { echo "file query failed (${status}): ${output}" >&2; return 1; }
  [ "${output}" = "${expected}" ] || {
    printf 'expected matching files: %s\nactual matching files: %s\n' "${expected}" "${output}" >&2
    return 1
  }
}

setup_stub_path() {
  STUB_BIN="${BATS_TEST_TMPDIR}/bin"
  mkdir -p "${STUB_BIN}"
  export PATH="${STUB_BIN}:${PATH}"
}

# refute <command> [args...] -- fail the test when <command> SUCCEEDS.
#
# `! cmd` does this correctly on the LAST line of a test and nowhere else: bash does not exit on a
# command whose status is inverted with `!`, and bats judges a test by its last command, so a
# mid-test `! grep -q …` asserts nothing whether the pattern is there or not.
#
# Pipelines cannot be passed as arguments -- write those as `if <pipeline>; then echo …; false; fi`.
refute() {
  if "$@"; then
    echo "refute: expected this to fail, but it succeeded: $*" >&2
    return 1
  fi
}

stub_bin() {
  local name="$1"
  cat > "${STUB_BIN}/${name}"
  chmod +x "${STUB_BIN}/${name}"
}

# setup_strict_object_fixtures <repo> <commit>
setup_strict_object_fixtures() {
  local repo="$1" commit="$2"
  STRICT_BLOB=$(printf 'strict object blob' | git -C "${repo}" hash-object -w --stdin)
  STRICT_TREE=$(git -C "${repo}" rev-parse "${commit}^{tree}")
  git -C "${repo}" tag -a strict-object-tag -m 'tag object' "${commit}"
  STRICT_TAG=$(git -C "${repo}" rev-parse refs/tags/strict-object-tag)
  STRICT_MISSING=0000000000000000000000000000000000000000
  [ -z "$(git -C "${repo}" rev-parse --disambiguate="${STRICT_MISSING}")" ]
  [ -z "$(git -C "${repo}" rev-parse --disambiguate=deadbeef)" ]
  git -C "${repo}" branch deadbeef "${commit}"
}

# strict_collision_blob <repo> <four-character prefix>
# Mine in memory and store only the colliding blob, as in pushable-stack.bats.
strict_collision_blob() {
  python3 - "$1" "$2" <<'PY'
import hashlib
import subprocess
import sys

repo, prefix = sys.argv[1:]
for nonce in range(2000000):
    data = f"strict-sha-collision-{nonce}".encode()
    oid = hashlib.sha1(b"blob " + str(len(data)).encode() + b"\0" + data).hexdigest()
    if oid.startswith(prefix):
        stored = subprocess.check_output(
            ["git", "-C", repo, "hash-object", "-w", "--stdin"], input=data
        ).decode().strip()
        assert stored == oid
        print(oid)
        break
else:
    raise SystemExit("no collision found within fixture bound")
PY
}

# setup_git_redirect <real-remote-path>
#
# push-round.sh's own remote-matching logic parses `git remote -v` and requires a github.com host
# -- a real bare repo living at a local filesystem path can never pass that check on its own URL.
# This writes a GIT_BIN wrapper that passes every git subcommand straight through to the real git
# EXCEPT `fetch`/`push` naming the remote "origin", which it redirects to <real-remote-path>
# instead. Pair with `git remote set-url origin https://github.com/<owner>/<repo>.git` in the test
# checkout so `remote -v` parsing sees a genuine github.com URL, while the actual network
# operation stays local. Use a second remote (e.g. "realorigin") for any test-scaffolding
# push/fetch that needs to touch the real bare repo directly.
setup_git_redirect() {
  local real_remote="$1"
  local real_git
  real_git=$(command -v git)
  cat > "${STUB_BIN}/fake-git" <<EOF
#!/usr/bin/env bash
real_git="${real_git}"
redirect=false
for a in "\$@"; do
  case "\$a" in
    fetch|push) redirect=true ;;
  esac
done
args=()
for a in "\$@"; do
  if [ "\$redirect" = true ] && [ "\$a" = "origin" ]; then
    args+=("${real_remote}")
  else
    args+=("\$a")
  fi
done
exec "\$real_git" "\${args[@]}"
EOF
  chmod +x "${STUB_BIN}/fake-git"
  export GIT_BIN="${STUB_BIN}/fake-git"
}
