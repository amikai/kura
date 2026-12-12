"""kura hook runner: one hook core, every agent.

Each plugin's hooks/hooks.json starts this file (copied there as hooks/_kura_run.py by
`mise run build`) with the core script to run:

    python3 -IS "${CLAUDE_PLUGIN_ROOT}/hooks/_kura_run.py" --gate security core.py [args...]

Cores are written against Claude Code's hook protocol (snake_case payload, `tool_name` /
`tool_input`, exit 2 or `hookSpecificOutput.permissionDecision`). This runner works out which
agent started it, rewrites the payload into that shape, runs the core in this process (no second
interpreter start) and rewrites the core's answer where the agent reads it differently.

Agent detection, first match wins:
- `KURA_AGENT` (set by the pi bridge extension): claude | codex | grok | pi
- `GROK_PLUGIN_ROOT` set: grok (Grok also sets CLAUDE_PLUGIN_ROOT)
- `PLUGIN_ROOT` set: codex (Codex also sets CLAUDE_PLUGIN_ROOT; Claude Code sets neither)
- otherwise: claude, and the core gets stdin/stdout untouched.

`--gate security` makes every branch the runner cannot decide fail closed for PreToolUse (deny);
`--gate advisory` (default) makes them pass. See the gate-authoring skill, section 5.
"""

from __future__ import annotations

import io
import json
import os
import re
import runpy
import subprocess
import sys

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
# Input keys other agents use for the file a tool touches. Grok's own file-tool keys are not in
# its docs (only the Cursor preset's `path` is); the list is checked against live payloads.
FILE_KEYS = ("file_path", "path", "target_file", "filePath")
TOOL_EVENTS = {"PreToolUse", "PostToolUse", "PostToolUseFailure", "PermissionRequest"}
PATCH_FILE = re.compile(r"^\*\*\* (Add|Update|Delete) File: (.+)$", re.MULTILINE)
CRASHED = -1  # run_core's code for an uncaught exception in the core


def crash_result(gate: str, event: str, err: str) -> tuple[int, str, str]:
    """A crashed core blocks under a security gate (exit 2 shows stderr), passes otherwise."""
    if gate == "security":
        return 2, "", err or "[kura] hook core crashed; security gate fails closed.\n"
    return 0, "", err


def detect_agent(env: dict[str, str]) -> str:
    named = env.get("KURA_AGENT", "").strip().lower()
    if named in {"claude", "codex", "grok", "pi"}:
        return named
    if env.get("GROK_PLUGIN_ROOT"):
        return "grok"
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


def normalize(agent: str, payload: dict) -> list[dict]:
    """Return the Claude-shaped payloads to run the core on (more than one for a multi-file patch)."""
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


def run_core(core: str, args: list[str], stdin_text: str) -> tuple[int, str, str]:
    """Run the core with the given stdin; return (exit code, stdout, stderr).

    A Python core runs in this interpreter (no second start); a shell core runs as a child.
    """
    if not is_python(core):
        try:
            p = subprocess.run(shell_argv(core, args), input=stdin_text, capture_output=True, text=True, check=False)
        except OSError as e:
            return CRASHED, "", f"[kura] cannot start hook core: {e}\n"
        return p.returncode, p.stdout, p.stderr
    out_b, err_b = io.BytesIO(), io.BytesIO()
    saved = sys.stdin, sys.stdout, sys.stderr, sys.argv
    sys.stdin = io.TextIOWrapper(io.BytesIO(stdin_text.encode()), encoding="utf-8")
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


def adapt_result(agent: str, gate: str, event: str, result: tuple[int, str, str]) -> tuple[int, str, str]:
    """Rewrite the core's answer for agents that read part of Claude's protocol differently."""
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
    """A multi-file patch is denied when any file is; otherwise the first answer stands."""
    for r in results:
        if r[0] == 2 or _decision(r[1])[1] == "deny":
            return r
    return results[0]


def main(argv: list[str]) -> int:
    gate = "advisory"
    if len(argv) >= 2 and argv[0] == "--gate":
        gate, argv = argv[1], argv[2:]
    if not argv:
        sys.stderr.write("usage: _kura_run.py [--gate security|advisory] core.py [args...]\n")
        return 2 if gate == "security" else 0
    here = os.path.dirname(os.path.abspath(__file__))
    core = argv[0] if os.path.isabs(argv[0]) else os.path.join(here, argv[0])
    args = argv[1:]
    agent = detect_agent(dict(os.environ))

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

    raw = sys.stdin.read()
    try:
        payload = json.loads(raw)
    except ValueError:
        payload = None
    if not isinstance(payload, dict):
        # Let the core see the bytes it would have seen; security cores fail closed on bad input.
        code, out, err = run_core(core, args, raw)
        event = ""
    else:
        event = str(payload.get("hook_event_name") or "")
        if (
            gate == "security"
            and event == "PreToolUse"
            and payload.get("toolInputTruncated") is True
        ):
            code, out, err = deny(event, "[kura] Tool input was truncated by the agent; a security gate cannot check it.")
        else:
            results = []
            for p in normalize(agent, payload):
                unapplied = (p.get("tool_input") or {}).get("kura_unapplied")
                if unapplied and gate == "security":
                    path = p["tool_input"].get("file_path")
                    results.append(deny(event, f"[kura] Cannot rebuild {path} from the patch ({unapplied}); a security gate cannot check it."))
                    continue
                r = run_core(core, args, json.dumps(p, ensure_ascii=False))
                results.append(crash_result(gate, event, r[2]) if r[0] == CRASHED else r)
            code, out, err = adapt_result(agent, gate, event, combine(results))
    if out:
        sys.stdout.write(out)
    if err:
        sys.stderr.write(err)
    sys.stdout.flush()
    return code


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
