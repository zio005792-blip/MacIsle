#!/usr/bin/env python3
"""Send an event to the MacIsle without stealing focus.

Usage:
  island-notify.py claude            (Claude Code hook: JSON on stdin)
  island-notify.py codex <json>      (Codex `notify`: JSON as last argument)
  island-notify.py agy               (Antigravity CLI hook: JSON on stdin, prints {})
  island-notify.py shell <event> <title> [status] [duration]
"""
import json, os, subprocess, sys, urllib.parse

def find_tty():
    """The terminal tab this hook belongs to: walk up the process tree to the first process with a tty."""
    pid = os.getppid()
    for _ in range(8):
        try:
            out = subprocess.run(["/bin/ps", "-o", "tty=,ppid=", "-p", str(pid)], capture_output=True, text=True).stdout.split()
        except Exception:
            return ""
        if len(out) < 2:
            return ""
        tty, ppid = out[0], out[1]
        if tty not in ("??", "-", ""):
            return "/dev/" + tty if not tty.startswith("/dev/") else tty
        pid = int(ppid)
        if pid <= 1:
            break
    return ""

def location(thread=""):
    """Where to jump when the task is clicked: a deep link (desktop apps) or a terminal tty."""
    host_session = os.environ.get("CLAUDE_CODE_HOST_SESSION_ID", "")
    if host_session.startswith("local_"):
        return {"jump": f"claude://code/continue?session={host_session}&source=macisle"}
    if thread and not os.environ.get("TERM_PROGRAM"):
        return {"jump": f"codex://threads/{thread}"}
    return {"tty": find_tty()}

def send(thread="", **params):
    params = {k: str(v) for k, v in params.items() if v not in (None, "")}
    params.setdefault("app", os.environ.get("TERM_PROGRAM", "") or ("claude-desktop" if os.environ.get("CLAUDE_CODE_ENTRYPOINT") == "claude-desktop" else ""))
    # Where a click on this task should take you.
    for k, v in location(thread).items():
        if v:
            params.setdefault(k, v)
    url = "macisle://agent?" + urllib.parse.urlencode(params, quote_via=urllib.parse.quote)
    subprocess.run(["/usr/bin/open", "-g", url], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)

STATE_DIR = os.path.expanduser("~/.macisle/state")

def changed(session, event, heartbeat=60):
    """True if this session's last reported event differs, or the last report is older than
    `heartbeat` seconds (so a long-running task keeps proving it's alive)."""
    import time
    try:
        os.makedirs(STATE_DIR, exist_ok=True)
        path = os.path.join(STATE_DIR, "".join(c for c in session if c.isalnum() or c in "-_")[:80] or "default")
        last, ts = "", 0.0
        if os.path.exists(path):
            parts = open(path).read().split("|")
            last = parts[0]
            ts = float(parts[1]) if len(parts) > 1 else 0.0
        now = time.time()
        if last == event and now - ts < heartbeat:
            return False
        open(path, "w").write(f"{event}|{now}")
    except Exception:
        pass
    return True

def short(text, n=40):
    text = " ".join((text or "").split())
    return text if len(text) <= n else text[: n - 1] + "…"

def claude():
    try:
        data = json.load(sys.stdin)
    except Exception:
        return
    event = data.get("hook_event_name", "")
    cwd = data.get("cwd") or os.getcwd()
    title = os.path.basename(cwd.rstrip("/")) or "Claude Code"
    sid = data.get("session_id", title)
    if event == "UserPromptSubmit":
        changed(sid, "start")
        send(tool="claude", event="start", id=sid, title=title, detail=short(data.get("prompt", ""), 30))
    elif event == "Notification":
        msg = data.get("message", "")
        # Idle reminders are noise; permission / input requests are what matter.
        if "waiting for your input" in msg.lower():
            return
        changed(sid, "attention")
        send(tool="claude", event="attention", id=sid, title=title, detail=short(msg, 30))
    elif event in ("PostToolUse", "PreToolUse"):
        # Fires after you approve a permission request: back to "running" (once).
        if changed(sid, "start"):
            send(tool="claude", event="start", id=sid, title=title)
    elif event == "Stop":
        changed(sid, "done")
        send(tool="claude", event="done", id=sid, title=title)

def codex(args):
    if not args:
        return
    try:
        data = json.loads(args[-1])
    except Exception:
        return
    if data.get("type") != "agent-turn-complete":
        return
    cwd = data.get("cwd") or os.getcwd()
    title = os.path.basename(cwd.rstrip("/")) or "Codex"
    thread = data.get("thread-id", "")
    # One session per terminal tab (same id the zsh hook uses); the desktop app keys by thread.
    tty = find_tty()
    sid = f"tty{tty}" if tty else (thread or title)
    send(tool="codex", event="done", id=sid, title=title, detail=short(data.get("last-assistant-message", ""), 30),
         thread=thread)

def agy():
    """Antigravity CLI hooks (~/.gemini/config/hooks.json). Never blocks the agent loop:
    answers {} immediately and reports to the island from a detached child."""
    raw = sys.stdin.read()
    sys.stdout.write("{}\n")
    sys.stdout.flush()
    try:
        data = json.loads(raw)
    except Exception:
        return
    # Subagents run with no user input of their own; they belong to the parent thread.
    if not (data.get("lastUserInput") or "").strip():
        return
    event = data.get("hookEventName", "")
    sid = data.get("conversationId", "")
    if not sid:
        return
    cwd = data.get("cwd") or (data.get("workspacePaths") or [""])[0] or os.getcwd()
    title = os.path.basename(cwd.rstrip("/")) or "Antigravity"
    detail = short(data.get("lastUserInput", ""), 30)
    if event in ("SessionStart",):
        return
    if event in ("PreInvocation", "PostToolUse", "PreToolUse"):
        if not changed(sid, "start"):
            return
        params = dict(tool="agy", event="start", id=sid, title=title, detail=detail)
    elif event == "Stop":
        reason = data.get("terminationReason", "")
        if data.get("fullyIdle") is False and reason != "USER_CANCELED":
            return   # background tasks / subagents still running: the thread is still working
        changed(sid, "done")
        if reason == "USER_CANCELED":
            params = dict(tool="agy", event="end", id=sid, title=title)
        elif reason == "ERROR" or data.get("error"):
            params = dict(tool="agy", event="error", id=sid, title=title, detail=short(data.get("error", ""), 30) or detail)
        else:
            params = dict(tool="agy", event="done", id=sid, title=title, detail=detail)
    else:
        return
    params["tty"] = find_tty()   # before forking: the child loses its parent chain
    try:
        if os.fork() != 0:
            return
        os.setsid()
    except Exception:
        pass
    send(**params)
    os._exit(0)

def shell(args):
    event, title = (args + ["done", "命令"])[:2]
    status = args[2] if len(args) > 2 else "0"
    duration = args[3] if len(args) > 3 else ""
    if title == "codex":
        # One session per terminal tab, so two Codex windows in the same folder stay separate.
        project = os.path.basename(os.getcwd().rstrip("/")) or "Codex"
        tty = find_tty()
        send(tool="codex", event=event, id=f"tty{tty}" if tty else project, title=project)
        return
    send(tool="shell", event=event, id=f"shell.{title}", title=title, status=status, duration=duration)

if __name__ == "__main__":
    kind = sys.argv[1] if len(sys.argv) > 1 else ""
    rest = sys.argv[2:]
    if kind == "claude":
        claude()
    elif kind == "codex":
        codex(rest)
    elif kind == "agy":
        agy()
    elif kind == "shell":
        shell(rest)
