# bashka

Bashka hooks for Claude Code, Codex and Grok Build (ported from the home-manager integration).

The PreToolUse hook denies supported, visible network-to-shell installer calls. It never
downloads, executes an installer, returns an `allow`, or rewrites tool input from the hook. A
denied installer must be explicitly retried through the plugin's fixed runner,
`<plugin>/bin/agent-run` (the deny message names its absolute path), under the agent's existing
permissions and sandbox. Only installer denies name that runner; every other deny (parse failure,
malformed input, resource limits) asks for a simpler rewrite instead, so it cannot be read as a
request to download something.

The runner uses Bashka's normal `--non-interactive` mode with the plugin's own policy
(`bin/agent-policy.toml`): GREEN and NEUTRAL can proceed; RED, StrongGate, Critical, and errors
stop. It does not use `--check` to authorize execution. Bashka 0.12.0 uses exit 1 for both NEUTRAL
checks and errors. The tests use check codes only to verify the categories of harmless fixtures,
never to choose an execution path.

## Install

1. Install the Bashka binary with mise. The runner looks at one fixed path and never at PATH,
   mise or a fallback shell, so a missing binary fails:

   ```sh
   mise use -g github:dmtrKovalenko/bashka
   # -> ${XDG_DATA_HOME:-$HOME/.local/share}/mise/installs/github-dmtr-kovalenko-bashka/latest/bashka
   ```

2. Install the hash-locked Python packages of the PreToolUse parser (tree-sitter 0.27.0 and
   tree-sitter-bash 0.25.1) once, outside the agent:

   ```sh
   python3 -IS <plugin>/hooks/_kura_run.py --setup-pydeps
   ```

   Until they exist the PreToolUse hook blocks every Bash call (exit 2, naming this command).
3. Enable the plugin. `hooks/hooks.json` registers:

| Event | Matcher | Gate | Notes |
|---|---|---|---|
| `PreToolUse` | `Bash` | security, `--pydeps` | timeout 10, `onFailure: block` |
| `PostToolUseFailure` | `Bash` | advisory | timeout 5; steers a failed signing to the user |
| `PostToolUse` | `Bash` | advisory, `--agents grok` | timeout 5; Grok reports a non-zero shell exit as `PostToolUse` with `toolResult.exit_code`, and Claude must not run it after every successful call |

Not part of this plugin, and still in home-manager: the `Stop` hook (`hk agent stop-hook`) and the
`PreCompact` handoff (its own kura plugin, `precompact-handoff`). The `register-hooks`
settings.json merger is replaced by the plugin's hooks.json.

## Supported boundary

- `curl`/`wget` pipelines into Bash, sh, dash, zsh, ksh, source, `.`, eval, or raw Bashka,
  including intermediate stages, newlines, absolute executables, and known `env`, `command`, and
  `sudo` prefixes.
- Download substitutions used as shell arguments, command strings, process substitutions,
  here-strings, or here-document stdin.
- Static shell `-c` strings, static eval strings, and shell here-document code.
- Raw Bashka consumers are denied too: callers must use the fixed runner rather than choose their
  own Bashka options or config.

Nonmatches produce no output. Malformed JSON, conflicting aliases, truncated input, syntax errors,
and controlled resource failures produce a valid deny. A syntax-error deny also names the valid
Bash that tree-sitter-bash 0.25.1 rejects and its rewrite: a redirect after a heredoc on a
pipeline line (tree-sitter/tree-sitter-bash#350), a bare `==` word, and parentheses inside
`${var:+...}`. ANSI-C quoting in executable names and static shell/eval code is rejected rather
than decoded; ordinary ANSI-C-quoted arguments to commands such as printf pass. Claude snake_case
and Grok camelCase fields are supported together, including `PreToolUse`/`pre_tool_use` and
`Bash`/`run_terminal_command` equivalents (kura's runner normalizes Grok and Codex payloads to
Claude's shape and keeps the original keys).

This is not a shell interpreter or a general sandbox. Classification is conservative for visible
connections and does not prove whether every connected stage actually consumes its input. Files
downloaded and executed later (even in one tool call), aliases, dynamic executable variables,
dynamic eval strings, unknown wrapper options such as `env -S`, other programming languages, and
other execution tools are outside the boundary. Nonexecuting quoted text, comments, ordinary
package commands, and standalone downloads pass unchanged.

Bashka checks and executes the same top-level source through its native Bash runner. This does
not guarantee the provenance of later downloads. Scripts requiring sh/zsh/source-specific
semantics must not be silently changed to Bash. There is no credential isolation, and ordinary
installer environment remains available. The installed Bashka binary and the `bash` the runner
resolves are trusted; this does not defend against a malicious process running as the same user.

## Sandbox compatibility

The hook also denies forms that fail with `Operation not permitted` under the Claude Code
sandbox, with a separate "Policy guard" reason. It applies with or without
`dangerouslyDisableSandbox`, so disabling the sandbox is no way around it: Apple `/usr/bin/diff`
named with `<(...)` operands, any output `>(...)`, and static writes under `/tmp` or
`/private/tmp` outside the sandbox's own `/tmp/claude*` tree (write redirects,
`mktemp`/`mkdir`/`touch`/`tee` operands, and the destination of `cp`/`mv`/`install`/`ln`). Input
`<(...)` to other tools, including plain `diff`, passes: GNU diff on PATH reads `/dev/fd/N` in the
sandbox where Apple diff fails. An installer deny takes precedence. Dynamic paths such as
`$TMPDIR/...` and temp paths chosen inside other languages are out of scope.

Git operations listed in `sandbox.excludedCommands` (`push`, `fetch`, `pull`, `ls-remote`,
`clone`, `worktree add`, `remote set-url`, `branch --set-upstream-to`, tag creation) must be the
whole command: one plain `git ...` call, optionally with leading env assignments and file
redirects. Measured on Claude Code 2.1.288, excludedCommands only honors trailing-`*` prefix
patterns and keeps pipes, lists, heredocs and wrapped calls sandboxed, so a compound or wrapped
form is denied with a request to split it. `git -C <path> ...` never matches; when it is
standalone it passes unchanged.

Commit and tag signing must stay on: `--no-gpg-sign`, `--no-sign`, a false
`-c commit.gpgsign=`/`-c tag.gpgsign=` and `git config` writes or unsets of those keys are
denied. A test, lint, type-check or build whose exit status is hidden by a pager without
`pipefail`, overwritten by a later `echo`, or discarded with `|| true` is denied too. These policy
denials share one "Policy guard" reason.

The `PostToolUseFailure` hook is separate. When the failure text shows an unreachable signing
agent or missing signing key, it adds context telling the agent to stop and ask the user to
restart the ssh-signing-agent service instead of bypassing signing (the context names the macOS
`launchctl` and Linux `systemctl --user` commands of the home-manager setup); other failures,
successes and malformed input produce no output. Claude reports the failure as
`PostToolUseFailure` with an `error` string. Grok fires `PostToolUseFailure` only for dispatch
failures and reports a non-zero `run_terminal_command` exit as `PostToolUse` with
`toolResult.exit_code`; the third hook entry covers that for Grok only.

## The runner and `bin/agent-run`

`bin/agent-run` starts with `#!/usr/bin/env -S python3 -IS`, so the working directory, Python
environment search paths, user site and site customization do not control imports. It clears
inherited Bash startup controls (`BASH_ENV`, `ENV`, `BASHOPTS`, `SHELLOPTS`, `CDPATH`,
`GLOBIGNORE`), exported Bash functions, `BASHFLAGS_*`, and loader injection variables
(`DYLD_*`, `LD_*`), and puts the `bash` directory first on PATH. Installer arguments follow two
literal `--` arguments, yielding native `bash -s -- <installer arguments>`.

Trade-off against the Nix setup: home-manager pinned a store `bash`. Here the directory of the
`bash` that PATH resolves at run time (`realpath`) leads PATH, so a hostile PATH can choose which
bash Bashka drives. The binary path itself cannot be swapped by an environment variable other
than `XDG_DATA_HOME`/`HOME`. The policy is `bin/agent-policy.toml`, found from the real path of
the script, never the working directory.

## Limits and failure behavior

Budgets are shared across nested parses: 1 MiB JSON, 1 MiB cumulative UTF-8 source, 50,000 AST
nodes, depth 32, eight nested parses, two seconds of parser/AST work, and three seconds total
including stdin (counted from when the core starts, after the runner). tree-sitter needs a
callable source and a two-argument `progress_callback(offset, has_error)`; parsing bytes ignores
progress callbacks. Original UTF-8 slices, not `node.text`, supply node content. The python
binding is 0.27.0 (home-manager used 0.25.2); the `Parser.parse(read_callback, progress_callback=)`
call is unchanged, and the grammar stays tree-sitter-bash 0.25.1.

`hooks.json` carries `"onFailure": "block"` for the PreToolUse security gate: Claude Code 2.1.295
and later, and Codex, block the Bash call when the hook cannot start, crashes with an exit code
other than 0 or 2, or reaches the host timeout. Grok ignores the field and fails open. Before
Claude Code 2.1.295 a hook that cannot start (for example when `python3` is not on PATH) also
fails open. A crash of the core and missing packages are blocked by the runner itself. On every
platform, extreme scheduling pauses or other hooks rewriting input afterward can bypass this
guard.

## Other agents

- Codex: the core's deny passes through the runner unchanged; `ask` does not occur here. The
  PostToolUseFailure entry is untested against a live Codex (only a Codex-shaped payload is).
- Grok: PreToolUse matches `Bash` (Grok's `run_terminal_command`); the runner refuses a truncated
  tool input before the core sees it. A payload that is not valid UTF-8 reaches the core byte for
  byte and is denied there, as under Claude Code.
- Claude Code: the core runs in the runner's process with stdin untouched.

## Tests

`mise run test` runs `plugins/bashka/tests/test_*.py` (each also runs alone with
`python3 -IS plugins/bashka/tests/test_<name>.py`). They are synthetic: temporary directories with
their own HOME and XDG variables, never live settings. They start the hook the way hooks.json
does, as Claude by default and with Grok and Codex environments for the agent-shaped cases.
Native fixtures run the pinned Bashka 0.12.0 (`mise.toml` installs it, `mise install`) and fail,
not skip, when the binary is missing or its SHA256 differs from the pinned release asset
(darwin arm64/x86_64, linux aarch64/x86_64 musl). Downloads in severity fixtures sit in
constant-false branches and never run.
