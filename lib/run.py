"""kura hook runner: one hook core, every agent.

Each plugin's hooks/hooks.json (or hooks.json for Antigravity) starts this file (copied there as
hooks/_kura_run.py by `mise run build`) with the core script to run:

    python3 -IS "${CLAUDE_PLUGIN_ROOT}/hooks/_kura_run.py" --gate security core.py [args...]
    python3 -IS ./hooks/_kura_run.py --agent agy --gate security core.py [args...]

Cores are written against Claude Code's hook protocol (snake_case payload, `tool_name` /
`tool_input`, exit 2 or `hookSpecificOutput.permissionDecision`). This runner works out which
agent started it, rewrites the payload into that shape, runs the core in this process (no second
interpreter start) and rewrites the core's answer where the agent reads it differently.

Agent detection, first match wins:
- `--agent <name>`: claude | codex | grok | pi | agy
- `KURA_AGENT` (set by the pi bridge extension or runner): claude | codex | grok | pi | agy
- `GROK_PLUGIN_ROOT` set: grok (Grok also sets CLAUDE_PLUGIN_ROOT)
- `PLUGIN_ROOT` and `PLUGIN_DATA` set without `CLAUDE_PLUGIN_ROOT`: agy
- `PLUGIN_ROOT` set: codex (Codex also sets CLAUDE_PLUGIN_ROOT; Claude Code sets neither)
- otherwise: claude, and the core gets stdin/stdout untouched.

`--gate security` makes every branch the runner cannot decide fail closed for PreToolUse (deny);
`--gate advisory` (default) makes them pass. See the gate-authoring skill, section 5.

`--agents grok,codex` runs the core only under those agents (for events one agent reports
differently) and exits 0 silently under the others.

`--pydeps` puts the plugin's third-party Python packages (hooks/pydeps.txt, a hash-locked
requirements file) on sys.path before the core runs. They live outside the plugin, in
`${KURA_PYDEPS_HOME:-${XDG_DATA_HOME:-~/.local/share}/kura/pydeps}/<lock digest>-<python tag>`, and
are installed once with:

    python3 -IS "<plugin>/hooks/_kura_run.py" --setup-pydeps

While they are missing a security gate blocks (exit 2, naming that command) and an advisory hook
passes silently.
"""

from __future__ import annotations

import hashlib
import io
import json
import os
import re
import runpy
import shutil
import subprocess
import sys

VALID_AGENTS = frozenset({"claude", "codex", "grok", "pi", "agy"})

# Grok tool names -> Claude Code tool names (Grok docs, 10-hooks.md "matcher aliases").
GROK_TOOLS = {
    "run_terminal_command": "Bash",
    "search_replace": "Edit",
    "hashline_edit": "Edit",
    "write": "Write",
    "read_file": "Read",
    "grep": "Grep",
    "list_dir": "Glob",
    "web_search": "WebSearch",
    "web_fetch": "WebFetch",
    "spawn_subagent": "Agent",
}
# pi tool names (extensions.md, tool_call event) -> Claude Code tool names.
PI_TOOLS = {
    "bash": "Bash",
    "read": "Read",
    "write": "Write",
    "edit": "Edit",
    "grep": "Grep",
    "find": "Glob",
    "ls": "Glob",
}
# Antigravity tool names -> Claude Code tool names.
AGY_TOOLS = {
    "run_command": "Bash",
    "read_file": "Read",
    "view_file": "Read",
    "write_file": "Write",
    "write_to_file": "Write",
    "edit_file": "Edit",
    "replace_file_content": "Edit",
    "multi_replace_file_content": "MultiEdit",
    "search_web": "WebSearch",
    "invoke_subagent": "Agent",
    "run_workflow": "Workflow",
}
AGY_COMMON_FIELDS = (
    ("conversationId", "session_id"),
    ("transcriptPath", "transcript_path"),
    ("hookEventName", "hook_event_name"),
    ("lastUserInput", "prompt"),
    ("modelName", "model"),
    ("continuationActive", "stop_hook_active"),
)
AGY_SUBAGENT_FIELDS = (
    ("Prompt", "prompt"),
    ("Role", "description"),
    ("TypeName", "subagent_type"),
    ("Model", "model"),
)
AGY_OVERWRITE_MAP = {
    "read_file": (("file_path", "Path"),),
    "run_command": (("command", "CommandLine"),),
    "write_file": (("file_path", "Path"), ("content", "Content")),
    "edit_file": (("file_path", "Path"), ("old_string", "Target"), ("new_string", "Replacement")),
}
AGY_EXIT_CODE = re.compile(r"^Command exited with code (\d+)")
# Input keys other agents use for the file a tool touches. Grok's own file-tool keys are not in
# its docs (only the Cursor preset's `path` is); the list is checked against live payloads.
FILE_KEYS = ("file_path", "path", "target_file", "filePath")
TOOL_EVENTS = {"PreToolUse", "PostToolUse", "PostToolUseFailure", "PermissionRequest"}
PATCH_FILE = re.compile(r"^\*\*\* (Add|Update|Delete) File: (.+)$", re.MULTILINE)
CRASHED = -1  # run_core's code for an uncaught exception in the core


PYDEPS_LOCK = "pydeps.txt"


def pydeps_dir(lock: str, env: dict[str, str]) -> str:
    """Where the packages of this lock file live for the running interpreter."""
    base = env.get("KURA_PYDEPS_HOME")
    if not base:
        data = env.get("XDG_DATA_HOME") or os.path.join(os.path.expanduser("~"), ".local", "share")
        base = os.path.join(data, "kura", "pydeps")
    with open(lock, "rb") as f:
        digest = hashlib.sha256(f.read()).hexdigest()[:16]
    return os.path.join(base, f"{digest}-cp{sys.version_info[0]}{sys.version_info[1]}")


def setup_command(here: str) -> str:
    return f'python3 -IS "{os.path.join(here, "_kura_run.py")}" --setup-pydeps'


def setup_pydeps(here: str) -> int:
    """Install hooks/pydeps.txt into its own directory with uv: hashes required, wheels only."""
    lock = os.path.join(here, PYDEPS_LOCK)
    if not os.path.isfile(lock):
        sys.stderr.write(f"[kura] {lock} does not exist; this plugin needs no Python packages.\n")
        return 1
    target = pydeps_dir(lock, dict(os.environ))
    if os.path.isdir(target):
        print(f"[kura] already installed: {target}")
        return 0
    uv = shutil.which("uv")
    if not uv:
        sys.stderr.write("[kura] uv is not on PATH; install it (for example `mise use -g uv`) and rerun.\n")
        return 1
    os.makedirs(os.path.dirname(target), exist_ok=True)
    tmp = f"{target}.tmp-{os.getpid()}"
    cmd = [
        uv, "pip", "install", "--quiet", "--require-hashes", "--no-deps", "--only-binary", ":all:",
        "--python", sys.executable, "--target", tmp, "-r", lock,
    ]
    try:
        p = subprocess.run(cmd, check=False)
        if p.returncode != 0:
            sys.stderr.write(f"[kura] uv pip install failed with exit {p.returncode}\n")
            return 1
        os.rename(tmp, target)  # the directory appears complete or not at all
    finally:
        shutil.rmtree(tmp, ignore_errors=True)
    print(f"[kura] installed: {target}")
    return 0


def add_pydeps(here: str, gate: str) -> tuple[bool, str]:
    """Put the plugin's packages on sys.path. Returns (ok, message for a missing install)."""
    lock = os.path.join(here, PYDEPS_LOCK)
    try:
        target = pydeps_dir(lock, dict(os.environ))
    except OSError as e:
        return False, f"[kura] cannot read {lock}: {e}\n"
    if not os.path.isdir(target):
        return False, (
            f"[kura] This hook needs Python packages that are not installed yet ({target}).\n"
            f"Ask the user to run, outside the agent:\n  {setup_command(here)}\n"
            "Until then this security gate blocks the call.\n"
        )
    sys.path.append(target)
    return True, ""


def parse_flags(argv: list[str]) -> tuple[dict, list[str]]:
    """Leading runner flags; the first other word is the core."""
    flags: dict = {"agent": None, "gate": "advisory", "agents": None, "pydeps": False}
    while argv:
        if argv[0] == "--agent" and len(argv) >= 2:
            flags["agent"], argv = argv[1], argv[2:]
        elif argv[0] == "--gate" and len(argv) >= 2:
            flags["gate"], argv = argv[1], argv[2:]
        elif argv[0] == "--agents" and len(argv) >= 2:
            flags["agents"], argv = set(argv[1].split(",")), argv[2:]
        elif argv[0] == "--pydeps":
            flags["pydeps"], argv = True, argv[1:]
        else:
            break
    return flags, argv


def crash_result(gate: str, event: str, err: str) -> tuple[int, str, str]:
    """A crashed core blocks under a security gate (exit 2 shows stderr), passes otherwise."""
    if gate == "security":
        return 2, "", err or "[kura] hook core crashed; security gate fails closed.\n"
    return 0, "", err


def detect_agent(env: dict[str, str], explicit: str | None = None) -> str:
    if explicit:
        named = explicit.strip().lower()
        if named in VALID_AGENTS:
            return named
    named = env.get("KURA_AGENT", "").strip().lower()
    if named in VALID_AGENTS:
        return named
    if env.get("GROK_PLUGIN_ROOT"):
        return "grok"
    if env.get("PLUGIN_ROOT") and env.get("PLUGIN_DATA") and not env.get("CLAUDE_PLUGIN_ROOT"):
        return "agy"
    if env.get("PLUGIN_ROOT"):
        return "codex"
    return "claude"


def _file_input(tool_input: dict) -> dict:
    out = dict(tool_input)
    if "file_path" not in out:
        for key in FILE_KEYS[1:]:
            if isinstance(out.get(key), str):
                out["file_path"] = out[key]
                break
    if "content" not in out and isinstance(out.get("contents"), str):
        out["content"] = out["contents"]
    return out


def _agy_subagent_input(data: dict) -> dict:
    return {dst: data[src] for src, dst in AGY_SUBAGENT_FIELDS if src in data}


def normalize_agy(payload: dict) -> list[dict]:
    """Rewrite an Antigravity hook payload into Claude-shaped payloads."""
    p = dict(payload)
    for src, dst in AGY_COMMON_FIELDS:
        if src in p and dst not in p:
            p[dst] = p[src]
    if not p.get("cwd"):
        ws = payload.get("workspacePaths")
        if isinstance(ws, list) and ws and isinstance(ws[0], str) and ws[0]:
            p["cwd"] = ws[0]

    if payload.get("hookEventName") == "PreInvocation":
        if payload.get("invocationNum", 0) != 0:
            return []
        p["hook_event_name"] = "UserPromptSubmit"

    if p.get("hook_event_name") == "PostToolUse":
        result = payload.get("result")
        error = payload.get("error")
        m = AGY_EXIT_CODE.match(result) if isinstance(result, str) else None
        if m:
            exit_code = int(m.group(1))
        elif isinstance(error, str) and error:
            exit_code = 1
        else:
            exit_code = 0
        p["tool_response"] = {
            "output": result if isinstance(result, str) else "",
            "stderr": error if isinstance(error, str) else "",
            "exit_code": exit_code,
        }
        if isinstance(error, str) and error:
            p["error"] = error

    tc = payload.get("toolCall")
    if isinstance(tc, dict):
        raw_name = tc.get("name") if isinstance(tc.get("name"), str) else ""
        args = tc.get("args") if isinstance(tc.get("args"), dict) else {}
        if tc.get("id") and "tool_use_id" not in p:
            p["tool_use_id"] = tc["id"]
        if raw_name == "call_mcp_tool":
            server = args.get("ServerName") or ""
            tool = args.get("ToolName") or ""
            p["tool_name"] = f"mcp__{server}__{tool}" if server and tool else "call_mcp_tool"
            p["tool_input"] = dict(args["Arguments"]) if isinstance(args.get("Arguments"), dict) else {}
        elif raw_name == "invoke_subagent":
            subs = [s for s in args["Subagents"] if isinstance(s, dict)] if isinstance(args.get("Subagents"), list) else []
            if subs:
                return [{**p, "tool_name": "Agent", "tool_input": _agy_subagent_input(s)} for s in subs]
            p["tool_name"] = "Agent"
            p["tool_input"] = _agy_subagent_input(args)
        elif raw_name in {"edit_file", "replace_file_content", "multi_replace_file_content"}:
            fp = args.get("Path") or args.get("TargetFile") or ""
            if isinstance(args.get("Edits"), list):
                p["tool_name"] = "MultiEdit"
                p["tool_input"] = {
                    "file_path": fp,
                    "edits": [
                        {
                            "old_string": e.get("Target", ""),
                            "new_string": e.get("Replacement", ""),
                            "replace_all": True,
                        }
                        for e in args["Edits"]
                        if isinstance(e, dict)
                    ],
                }
            else:
                p["tool_name"] = "Edit"
                p["tool_input"] = {
                    "file_path": fp,
                    "old_string": args.get("Target", args.get("TargetContent", "")),
                    "new_string": args.get("Replacement", args.get("ReplacementContent", "")),
                    "replace_all": True,
                }
        elif raw_name in {"write_file", "write_to_file"}:
            fp = args.get("Path") or args.get("TargetFile") or ""
            content = args.get("Content") if "Content" in args else args.get("CodeContent", "")
            ti: dict = {"file_path": fp, "content": content}
            if args.get("Append") is True and isinstance(fp, str) and fp:
                cwd = str(p.get("cwd") or os.getcwd())
                expanded = os.path.expanduser(fp)
                full = expanded if os.path.isabs(expanded) else os.path.join(cwd, expanded)
                if os.path.lexists(full):
                    try:
                        with open(full, encoding="utf-8") as f:
                            ti["content"] = f.read() + str(content)
                    except (OSError, UnicodeDecodeError) as e:
                        ti["kura_unapplied"] = str(e)
            p["tool_name"] = "Write"
            p["tool_input"] = ti
        elif raw_name == "run_command":
            p["tool_name"] = "Bash"
            p["tool_input"] = {"command": args.get("CommandLine", "")}
        elif raw_name in {"read_file", "view_file"}:
            fp = args.get("Path") or args.get("AbsolutePath") or ""
            ti = {"file_path": fp}
            for k in ("StartLine", "EndLine"):
                if k in args:
                    ti[k] = args[k]
            p["tool_name"] = "Read"
            p["tool_input"] = ti
        elif raw_name == "run_workflow":
            p["tool_name"] = "Workflow"
            p["tool_input"] = {"script": args.get("Script", ""), "description": args.get("Description", "")}
        else:
            p["tool_name"] = AGY_TOOLS.get(raw_name, raw_name)
            p["tool_input"] = dict(args)
    return [p]


def normalize(agent: str, payload: dict) -> list[dict]:
    """Return the Claude-shaped payloads to run the core on (more than one for a multi-file patch)."""
    if agent == "agy":
        return normalize_agy(payload)
    p = dict(payload)
    if agent == "grok":
        for src, dst in (
            ("sessionId", "session_id"),
            ("toolUseId", "tool_use_id"),
            ("permissionMode", "permission_mode"),
            ("transcriptPath", "transcript_path"),
            ("toolResponse", "tool_response"),
        ):
            if src in p and dst not in p:
                p[dst] = p[src]
        if "toolName" in p and "tool_name" not in p:
            p["tool_name"] = GROK_TOOLS.get(p["toolName"], p["toolName"])
        if "toolInput" in p and "tool_input" not in p:
            p["tool_input"] = p["toolInput"]
    elif agent == "pi":
        name = p.get("tool_name")
        if isinstance(name, str):
            p["tool_name"] = PI_TOOLS.get(name, name)

    tool_input = p.get("tool_input")
    if isinstance(tool_input, dict) and p.get("tool_name") in {"Read", "Write", "Edit", "MultiEdit"}:
        p["tool_input"] = _file_input(tool_input)

    if agent == "codex" and p.get("tool_name") == "apply_patch" and isinstance(tool_input, dict):
        patch = str(tool_input.get("command") or tool_input.get("patch") or "")
        if PATCH_FILE.search(patch):
            return patch_payloads(p, patch)
    return [p]


class PatchError(ValueError):
    pass


def parse_patch(text: str) -> list[dict]:
    """Split a Codex apply_patch body into file operations: add, update (with hunks), delete."""
    ops: list[dict] = []
    cur: dict | None = None
    for line in text.splitlines():
        m = PATCH_FILE.match(line)
        if m:
            cur = {"kind": m.group(1), "path": m.group(2).strip(), "move_to": None, "lines": []}
            ops.append(cur)
            continue
        if line.startswith("*** Move to: ") and cur is not None:
            cur["move_to"] = line[len("*** Move to: ") :].strip()
            continue
        if line.startswith("*** "):  # Begin/End Patch, End of File
            continue
        if cur is not None:
            cur["lines"].append(line)
    return ops


def _find(lines: list[str], seq: list[str], start: int) -> int:
    """Index of seq in lines at or after start: exact, then ignoring trailing, then all, whitespace."""
    if not seq:
        return start
    for norm in (lambda s: s, str.rstrip, str.strip):
        want = [norm(s) for s in seq]
        for i in range(start, len(lines) - len(seq) + 1):
            if [norm(s) for s in lines[i : i + len(seq)]] == want:
                return i
    raise PatchError("hunk does not match the file")


def apply_update(old: str, body: list[str]) -> str:
    """Apply an Update File body (`@@` anchors, then ' ', '-', '+' lines) to the old text."""
    lines = old.splitlines()
    trailing_nl = old.endswith("\n") or not old
    hunks: list[tuple[str | None, list[str]]] = []
    for line in body:
        if line.startswith("@@"):
            hunks.append((line[2:].strip() or None, []))
            continue
        if not hunks:
            hunks.append((None, []))
        hunks[-1][1].append(line)
    cursor = 0
    for anchor, hunk in hunks:
        if anchor:
            cursor = _find(lines, [anchor], cursor) + 1
        old_seq = [h[1:] if h[:1] in " -" else h for h in hunk if h[:1] != "+"]
        new_seq = [h[1:] if h[:1] in " +" else h for h in hunk if h[:1] != "-"]
        if not old_seq and not new_seq:
            continue
        at = _find(lines, old_seq, cursor)
        lines[at : at + len(old_seq)] = new_seq
        cursor = at + len(new_seq)
    return "\n".join(lines) + ("\n" if trailing_nl and lines else "")


def patch_payloads(p: dict, patch: str) -> list[dict]:
    """One Claude Write per file the patch touches, carrying the file's full new content.

    Cores then judge exactly what the file would become. A file the runner cannot rebuild (hunk
    does not match, file unreadable) is sent as an Edit with `kura_unapplied`; the caller denies
    it under a security gate.
    """
    cwd = str(p.get("cwd") or os.getcwd())
    out = []
    for op in parse_patch(patch):
        path = op["path"] if os.path.isabs(op["path"]) else os.path.join(cwd, op["path"])
        q = dict(p)
        try:
            if op["kind"] == "Add":
                content = "\n".join(l[1:] if l.startswith("+") else l for l in op["lines"])
                content += "\n" if op["lines"] else ""
            elif op["kind"] == "Delete":
                content = ""
            else:
                with open(path, encoding="utf-8") as f:
                    content = apply_update(f.read(), op["lines"])
        except (OSError, UnicodeDecodeError, PatchError) as e:
            q["tool_name"] = "Edit"
            q["tool_input"] = {"file_path": path, "kura_patch": patch, "kura_unapplied": str(e)}
            out.append(q)
            continue
        target = op["move_to"] or op["path"]
        target = target if os.path.isabs(target) else os.path.join(cwd, target)
        q["tool_name"] = "Write"
        q["tool_input"] = {"file_path": target, "content": content, "kura_patch": patch}
        out.append(q)
        if op["move_to"]:
            # A move also empties the old path; judge that as its own write.
            r = dict(p)
            r["tool_name"] = "Write"
            r["tool_input"] = {"file_path": path, "content": "", "kura_patch": patch}
            out.append(r)
    return out


def is_python(core: str) -> bool:
    return core.endswith(".py")


def shell_argv(core: str, args: list[str]) -> list[str]:
    """Non-Python cores are bash scripts (`.sh`), run with the bash on PATH."""
    return ["bash", core, *args]


def run_core(core: str, args: list[str], stdin_text: str, agent: str | None = None) -> tuple[int, str, str]:
    """Run the core with the given stdin; return (exit code, stdout, stderr).

    A Python core runs in this interpreter (no second start); a shell core runs as a child.
    """
    if not is_python(core):
        env = {**os.environ, "KURA_AGENT": agent} if agent else None
        try:
            p = subprocess.run(
                shell_argv(core, args),
                input=stdin_text.encode("utf-8", "surrogateescape"),
                capture_output=True,
                env=env,
                check=False,
            )
        except OSError as e:
            return CRASHED, "", f"[kura] cannot start hook core: {e}\n"
        return p.returncode, p.stdout.decode("utf-8", "replace"), p.stderr.decode("utf-8", "replace")
    out_b, err_b = io.BytesIO(), io.BytesIO()
    saved = sys.stdin, sys.stdout, sys.stderr, sys.argv
    old_agent = os.environ.get("KURA_AGENT")
    if agent:
        os.environ["KURA_AGENT"] = agent
    # surrogateescape round-trips stdin bytes that are not UTF-8, so the core sees what was sent.
    sys.stdin = io.TextIOWrapper(io.BytesIO(stdin_text.encode("utf-8", "surrogateescape")), encoding="utf-8", errors="surrogateescape")
    sys.stdout = io.TextIOWrapper(out_b, encoding="utf-8", write_through=True)
    sys.stderr = io.TextIOWrapper(err_b, encoding="utf-8", write_through=True)
    sys.argv = [core, *args]
    code = 0
    try:
        runpy.run_path(core, run_name="__main__")
    except SystemExit as e:
        code = e.code if isinstance(e.code, int) else (0 if e.code is None else 1)
        if not isinstance(e.code, int) and e.code is not None:
            sys.stderr.write(f"{e.code}\n")
    except Exception as e:  # noqa: BLE001 - the caller decides fail open or closed
        sys.stderr.write(f"[kura] hook core crashed: {type(e).__name__}: {e}\n")
        code = CRASHED
    finally:
        # Detach so dropping the wrappers does not close the buffers read below.
        for stream in (sys.stdin, sys.stdout, sys.stderr):
            try:
                stream.flush()
                stream.detach()
            except (ValueError, OSError, AttributeError):
                pass
        sys.stdin, sys.stdout, sys.stderr, sys.argv = saved
        if agent:
            if old_agent is None:
                os.environ.pop("KURA_AGENT", None)
            else:
                os.environ["KURA_AGENT"] = old_agent
    return code, out_b.getvalue().decode("utf-8", "replace"), err_b.getvalue().decode("utf-8", "replace")


def _decision(stdout: str) -> tuple[dict | None, str | None]:
    try:
        obj = json.loads(stdout)
    except ValueError:
        return None, None
    if not isinstance(obj, dict):
        return None, None
    hso = obj.get("hookSpecificOutput")
    if isinstance(hso, dict) and isinstance(hso.get("permissionDecision"), str):
        return obj, hso["permissionDecision"]
    if obj.get("decision") in {"block", "deny"}:
        return obj, "deny"
    return obj, None


def deny(event: str, reason: str) -> tuple[int, str, str]:
    body = {
        "hookSpecificOutput": {
            "hookEventName": event,
            "permissionDecision": "deny",
            "permissionDecisionReason": reason,
        }
    }
    return 0, json.dumps(body, ensure_ascii=False), ""


def adapt_agy(gate: str, agy_event: str, result: tuple[int, str, str], raw_payload: dict | None) -> tuple[int, str, str]:
    """Translate a Claude-protocol core result into strict Antigravity protojson.

    Antigravity fails open on any non-zero exit code and rejects unknown JSON fields per event, so
    every answer exits 0 with event-valid JSON and stderr folded into JSON fields.
    """
    code, out, err = result
    try:
        parsed = json.loads(out) if out.strip() else None
    except ValueError:
        parsed = None
    obj = parsed if isinstance(parsed, dict) else {}
    hso = obj.get("hookSpecificOutput") if isinstance(obj.get("hookSpecificOutput"), dict) else {}

    decision = hso.get("permissionDecision") if isinstance(hso.get("permissionDecision"), str) else None
    if decision is None and obj.get("decision") in {"block", "deny"}:
        decision = "deny"
    if decision is None and code == 2:
        decision = "deny"

    reason = str(hso.get("permissionDecisionReason") or obj.get("reason") or (err.strip() if code == 2 else ""))
    ctx = str(hso.get("additionalContext") or "")
    sysmsg = str(obj.get("systemMessage") or "")
    if ctx and (not sysmsg or sysmsg in ctx):
        note = ctx
    else:
        note = "\n".join(s for s in (sysmsg, ctx) if s)
    if not note and code == 2:
        note = err.strip()
    updated_input = hso.get("updatedInput") if isinstance(hso.get("updatedInput"), dict) else None

    if agy_event == "PreToolUse":
        if decision == "deny":
            resp: dict = {"decision": "deny", "reason": reason or "[kura] Blocked by hook."}
        elif decision == "ask":
            resp = {"decision": "ask"}
            if reason:
                resp["reason"] = reason
        else:
            resp = {"decision": "allow"}
            if updated_input:
                tc = raw_payload.get("toolCall") if isinstance(raw_payload, dict) else None
                orig_tool = tc.get("name") if isinstance(tc, dict) and isinstance(tc.get("name"), str) else ""
                orig_args = tc.get("args") if isinstance(tc, dict) and isinstance(tc.get("args"), dict) else {}
                overwrite = {
                    agy_key: updated_input[claude_key]
                    for claude_key, agy_key in AGY_OVERWRITE_MAP.get(orig_tool, ())
                    if claude_key in updated_input and updated_input[claude_key] != orig_args.get(agy_key)
                }
                if overwrite:
                    resp["overwrite"] = overwrite
            if note:
                resp["reason"] = note
        return 0, json.dumps(resp, ensure_ascii=False), ""

    if agy_event == "PostToolUse":
        if note and isinstance(raw_payload, dict) and "result" in raw_payload:
            orig = raw_payload["result"] if isinstance(raw_payload["result"], str) else ""
            combined = f"{orig}\n\n{note}" if orig else note
            return 0, json.dumps({"overwriteResult": combined}, ensure_ascii=False), ""
        return 0, "{}", ""

    if agy_event == "SessionStart":
        if note:
            return 0, json.dumps({"injectSteps": [{"systemMessage": {"systemMessage": note}}]}, ensure_ascii=False), ""
        return 0, "{}", ""

    if agy_event == "PreInvocation":
        if decision == "deny":
            msg = reason or note or "[kura] Blocked by hook."
            body = {"injectSteps": [{"errorMessage": {"userMessage": msg}}], "terminationBehavior": "terminate"}
            return 0, json.dumps(body, ensure_ascii=False), ""
        if note:
            return 0, json.dumps({"injectSteps": [{"systemMessage": {"systemMessage": note}}]}, ensure_ascii=False), ""
        return 0, "{}", ""

    if agy_event == "Stop":
        if decision == "deny":
            resp = {"decision": "continue"}
            if reason:
                resp["reason"] = reason
            return 0, json.dumps(resp, ensure_ascii=False), ""
        return 0, "{}", ""

    if decision == "deny":
        return 0, json.dumps({"decision": "deny", "reason": reason or "[kura] Blocked by hook."}, ensure_ascii=False), ""
    return 0, "{}", ""


def adapt_result(
    agent: str,
    gate: str,
    event: str,
    result: tuple[int, str, str],
    raw_payload: dict | None = None,
) -> tuple[int, str, str]:
    """Rewrite the core's answer for agents that read part of Claude's protocol differently."""
    if agent == "agy":
        return adapt_agy(gate, event, result, raw_payload)
    code, out, err = result
    if agent != "codex":
        return result
    obj, decision = _decision(out)
    if obj is None:
        return result
    # Codex does not support "ask", `continue: false` or `suppressOutput`: it marks the hook run
    # failed and lets the tool call through (fail open). A security gate turns ask into deny.
    if decision == "ask":
        if gate == "security":
            reason = str(obj["hookSpecificOutput"].get("permissionDecisionReason") or "")
            return deny(event, f"{reason}\n[kura] Codex cannot ask for confirmation; denied instead.".strip())
        return 0, "", err
    for key in ("continue", "stopReason", "suppressOutput"):
        obj.pop(key, None)
    return code, json.dumps(obj, ensure_ascii=False), err


def combine(results: list[tuple[int, str, str]]) -> tuple[int, str, str]:
    """A multi-item call is denied when any item is, then asks if any asks; else the first stands."""
    for r in results:
        if r[0] == 2 or _decision(r[1])[1] == "deny":
            return r
    for r in results:
        if _decision(r[1])[1] == "ask":
            return r
    return results[0]


def _agy_early_exit(gate: str, reason: str) -> int:
    if gate == "security":
        sys.stdout.write(json.dumps({"decision": "deny", "reason": reason.strip()}, ensure_ascii=False))
    else:
        sys.stdout.write("{}")
    sys.stdout.flush()
    return 0


def main(argv: list[str]) -> int:
    here = os.path.dirname(os.path.abspath(__file__))
    if argv == ["--setup-pydeps"]:
        return setup_pydeps(here)
    flags, argv = parse_flags(argv)
    gate = flags["gate"]
    agent = detect_agent(dict(os.environ), flags["agent"])
    if not argv:
        usage = (
            "usage: _kura_run.py [--agent name] [--gate security|advisory] [--agents a,b] [--pydeps] core.py [args...]\n"
            "       _kura_run.py --setup-pydeps\n"
        )
        if agent == "agy":
            return _agy_early_exit(gate, usage)
        sys.stderr.write(usage)
        return 2 if gate == "security" else 0
    core = argv[0] if os.path.isabs(argv[0]) else os.path.join(here, argv[0])
    args = argv[1:]
    if flags["agents"] is not None and agent not in flags["agents"]:
        if agent == "agy":
            sys.stdout.write("{}")
            sys.stdout.flush()
        return 0
    if flags["pydeps"]:
        ok, message = add_pydeps(here, gate)
        if not ok:
            if agent == "agy":
                return _agy_early_exit(gate, message)
            if gate != "security":
                return 0
            sys.stderr.write(message)
            return 2

    if agent == "claude":
        if not is_python(core):
            try:
                os.execvp("bash", shell_argv(core, args))  # stdin and stdout pass through untouched
            except OSError as e:
                sys.stderr.write(f"[kura] cannot start hook core: {e}\n")
                return 2 if gate == "security" else 0
        sys.argv = [core, *args]
        try:
            runpy.run_path(core, run_name="__main__")
        except SystemExit as e:
            return e.code if isinstance(e.code, int) else (0 if e.code is None else 1)
        except Exception as e:  # noqa: BLE001
            _, _, err = crash_result(gate, "", f"[kura] hook core crashed: {type(e).__name__}: {e}\n")
            sys.stderr.write(err)
            return 2 if gate == "security" else 0
        return 0

    raw = sys.stdin.buffer.read().decode("utf-8", "surrogateescape")
    try:
        payload = json.loads(raw)
    except ValueError:
        payload = None
    if not isinstance(payload, dict):
        # Let the core see the bytes it would have seen; security cores fail closed on bad input.
        r = run_core(core, args, raw, agent=agent)
        r = crash_result(gate, "", r[2]) if r[0] == CRASHED else r
        code, out, err = adapt_result(agent, gate, "", r, None) if agent == "agy" else r
    else:
        event = str(payload.get("hookEventName") or payload.get("hook_event_name") or "") if agent == "agy" else str(payload.get("hook_event_name") or "")
        if (
            gate == "security"
            and event == "PreToolUse"
            and payload.get("toolInputTruncated") is True
        ):
            r = deny(event, "[kura] Tool input was truncated by the agent; a security gate cannot check it.")
            code, out, err = adapt_result(agent, gate, event, r, payload) if agent == "agy" else r
        else:
            payloads = normalize(agent, payload)
            if not payloads:
                code, out, err = (0, "{}", "") if agent == "agy" else (0, "", "")
            else:
                results = []
                for p in payloads:
                    unapplied = (p.get("tool_input") or {}).get("kura_unapplied")
                    if unapplied and gate == "security":
                        path = p["tool_input"].get("file_path")
                        results.append(deny(event, f"[kura] Cannot rebuild {path} from the patch ({unapplied}); a security gate cannot check it."))
                        continue
                    r = run_core(core, args, json.dumps(p, ensure_ascii=False), agent=agent)
                    results.append(crash_result(gate, event, r[2]) if r[0] == CRASHED else r)
                code, out, err = adapt_result(agent, gate, event, combine(results), payload)
    if out:
        sys.stdout.write(out)
    if err:
        sys.stderr.write(err)
    sys.stdout.flush()
    return code


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
