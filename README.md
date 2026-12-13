# kura

Atomic agent-harness plugins (skills, hooks, subagents) for Claude Code, Codex, Grok Build, pi and Antigravity.
One capability per plugin: what you install together and turn off together ships as one plugin.

## Install

Claude Code:

```sh
claude plugin marketplace add charliie-dev/kura
claude plugin install dotenv-read-gate@kura
```

Codex (reads the same `.claude-plugin/` manifests; plugin hooks run after you trust them in `/hooks`):

```sh
codex plugin marketplace add charliie-dev/kura
codex plugin install dotenv-read-gate@kura
```

Grok Build (reads the same manifests; hooks run after `--trust`):

```sh
grok plugin marketplace add charliie-dev/kura
grok plugin install dotenv-read-gate --trust
```

pi (skills only for now; one package for the whole repo, filter in settings):

```sh
pi install git:github.com/charliie-dev/kura
```

Antigravity (`agy`; reads `.antigravity-plugin/plugin.json` and root `hooks.json`):

```sh
agy plugin install https://github.com/charliie-dev/kura/tree/main/plugins/dotenv-read-gate
# or from a local checkout:
agy plugin install ./plugins/dotenv-read-gate
```

### Python packages for hooks

Hooks start with the `python3` on PATH and use the standard library. A plugin whose hooks import
third-party packages (bashka and agent-guard need tree-sitter) ships a hash-locked
`hooks/pydeps.txt`; install it once per machine and Python version (needs `uv`):

```sh
python3 -IS ~/.claude/plugins/cache/kura/<plugin>/<version>/hooks/_kura_run.py --setup-pydeps
```

The packages go to `${XDG_DATA_HOME:-~/.local/share}/kura/pydeps/<lock digest>-cp<python>`, wheels
only, every hash checked. Plugins with the same lock share one directory. Until it exists a
security gate blocks the call and names the command above with the plugin's real path; after a
`python3` upgrade it is needed again.

### Subagents

Claude Code and Grok Build load a plugin's `agents/*.md` with the plugin. Codex plugins cannot
ship agents, pi has no native subagents, and Antigravity skips Claude-format `agents/*.md` while
still installing the plugin's skills and hooks, so the build writes per-agent copies that you
install from a checkout of this repo:

```sh
mise run install:codex-agents   # -> ${CODEX_HOME:-~/.codex}/agents/*.toml
mise run install:pi-agents      # -> ${PI_CODING_AGENT_DIR:-~/.pi/agent}/agents/*.md
mise run install:agy-agents     # -> ${AGY_CONFIG_DIR:-~/.gemini/config}/agents/*.md
```

pi needs a subagent extension to use them (for example pi's `examples/extensions/subagent`); kura
does not ship one. None of the copies carries Claude Code's `model` or `effort`: Codex agents
inherit the parent's model and sandbox, pi agents get mapped built-in tools, and Antigravity agents
set `model: inherit` with mapped Antigravity tool names. Agents that preload skills in Claude Code
are told to load them instead.

## Layout

```
plugins/<name>/
  plugin.toml               source of truth (edit this)
  skills/<skill>/SKILL.md   Agent Skills
  agents/<agent>.md         subagent definitions (Claude Code format)
  hooks/<core>.py           hook cores, written against Claude Code's hook protocol
  tests/                    fixtures, run by `mise run test`
  .claude-plugin/plugin.json, hooks/hooks.json, hooks/_kura_run.py   generated
  .antigravity-plugin/plugin.json, hooks.json                        generated (Antigravity)
lib/run.py                  hook runner copied into every plugin with hooks
tools/build.py              generator
```

Codex and Grok Build both read `.claude-plugin/plugin.json`, `.claude-plugin/marketplace.json` and
`hooks/hooks.json`, and both set `CLAUDE_PLUGIN_ROOT`, so one set of generated files serves all
three. Antigravity reads `.antigravity-plugin/plugin.json` and root `hooks.json`, which invokes
`./hooks/_kura_run.py --agent agy`. Because each agent's hook payload differs, every hook runs
through `_kura_run.py`, which rewrites the payload into Claude Code's shape (Grok's camelCase keys
and tool names, Codex `apply_patch` split per file, pi's lowercase tools, Antigravity's `toolCall`
shape and `PreInvocation` debouncing) and rewrites answers an agent reads differently (Codex has no
`ask`: a security gate denies instead; Antigravity requires exit `0` and strict per-event JSON).

## Develop

```sh
mise run build   # regenerate after editing plugin.toml, lib/run.py or a skill
mise run ci      # what CI runs: generated files up to date, then all tests
```

`plugin.toml`:

```toml
name = "dotenv-read-gate"          # equals the directory name
version = "0.1.0"
description = "..."
category = "security"
keywords = ["security"]
license = "MIT"
targets = ["claude", "codex", "grok", "pi", "agy"]   # default: all

[[hook]]
event = "PreToolUse"
matcher = "Read|Bash"              # Claude Code tool names; Codex and Grok map them
script = "dotenv_read_gate.py"     # in hooks/
gate = "security"                  # security: undecidable cases deny; advisory: pass
timeout = 10
# agents = ["grok"]                # run only under these agents (default: all)
# pydeps = true                    # import the plugin-level `pydeps = "<lock>"` packages
```

A security gate's `hooks/hooks.json` entry also gets `"onFailure": "block"`: Claude Code (2.1.295
and later) and Codex then block the call when the hook cannot start, crashes or times out. Grok
ignores the field and fails open. Antigravity fails open on any non-zero exit or timeout, so
`_kura_run.py` converts security-gate exit `2`, core crashes and missing pydeps into exit `0` with
`{"decision": "deny"}`.

Plugin-level `pydeps = "tree-sitter"` copies `lib/pydeps/tree-sitter.txt` (generated from
`tree-sitter.in` with `uv pip compile --generate-hashes`) into `hooks/pydeps.txt`.
`mise run setup:pydeps` installs every plugin's lock; `mise run test` runs it first.

## Skill evals

Some plugins carry `evals/<case>/` suites for `claude plugin eval`
(https://code.claude.com/docs/en/plugin-evals): each case is a `prompt.md` (the user's request
plus run limits) and `graders/*.md`. A skill gets two kinds of case:

- should fire: a request phrased the way a user types it, graded by `tool_used: Skill` and, where
  the result is checkable, a `regex` on the answer;
- should not fire: a near miss that belongs to another skill, graded by a `tool_used: Skill` with
  `min: 0`, `max: 0` and `arm: both`.

They run on this machine only, on your own Claude Code login, and cost model usage
(cases × runs agent runs, twice with the baseline). `tests/test_evals.py` checks their shape
offline in `mise run test`; the graders are all free (`tool_used`, `regex`), so no judge model is
called.

```sh
mise run eval compose-lint         # plugin loaded only: trigger and outcome scores
mise run eval:delta compose-lint   # with and without the plugin: the delta the skill adds
```

Both pin `--model claude-opus-5-5` and a cost ceiling (3 and 6 USD). Add
`--judge-model <model>` to the command if a case gains an `llm` grader. Results land in
`plugins/<p>/evals/results/`, which git ignores. Suites so far: compose-lint, gate-authoring,
handoff (trigger only: delivering a handoff needs Rex).

## License

MIT. Plugins adapted from other projects carry their upstream license beside the code
(`plugins/<name>/LICENSE-*`).
