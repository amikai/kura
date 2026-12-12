# kura

Atomic agent-harness plugins (skills, hooks, subagents) for Claude Code, Codex, Grok Build and pi.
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

### Subagents

Claude Code and Grok Build load a plugin's `agents/*.md` with the plugin. Codex plugins cannot
ship agents and pi has no native subagents, so the build also writes per-agent copies that you
install from a checkout of this repo:

```sh
mise run install:codex-agents   # -> ${CODEX_HOME:-~/.codex}/agents/*.toml
mise run install:pi-agents      # -> ${PI_CODING_AGENT_DIR:-~/.pi/agent}/agents/*.md
```

pi needs a subagent extension to use them (for example pi's `examples/extensions/subagent`); kura
does not ship one. Neither copy carries Claude Code's `model`, `effort` or tool restrictions:
Codex agents inherit the parent's model and sandbox, pi agents get the mapped built-in tools.
Agents that preload skills in Claude Code are told to load them instead.

## Layout

```
plugins/<name>/
  plugin.toml               source of truth (edit this)
  skills/<skill>/SKILL.md   Agent Skills
  agents/<agent>.md         subagent definitions (Claude Code format)
  hooks/<core>.py           hook cores, written against Claude Code's hook protocol
  tests/                    fixtures, run by `mise run test`
  .claude-plugin/plugin.json, hooks/hooks.json, hooks/_kura_run.py   generated
lib/run.py                  hook runner copied into every plugin with hooks
tools/build.py              generator
```

Codex and Grok Build both read `.claude-plugin/plugin.json`, `.claude-plugin/marketplace.json` and
`hooks/hooks.json`, and both set `CLAUDE_PLUGIN_ROOT`, so one set of generated files serves all
three. Their hook payloads differ, so every hook runs through `_kura_run.py`, which rewrites the
payload into Claude Code's shape (Grok's camelCase keys and tool names, Codex `apply_patch` split
per file, pi's lowercase tools) and rewrites answers an agent reads differently (Codex has no
`ask`: a security gate denies instead).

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
targets = ["claude", "codex", "grok", "pi"]   # default: all

[[hook]]
event = "PreToolUse"
matcher = "Read|Bash"              # Claude Code tool names; Codex and Grok map them
script = "dotenv_read_gate.py"     # in hooks/
gate = "security"                  # security: undecidable cases deny; advisory: pass
timeout = 10
```

## License

MIT. Plugins adapted from other projects carry their upstream license beside the code
(`plugins/<name>/LICENSE-*`).
