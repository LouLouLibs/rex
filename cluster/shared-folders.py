#!/usr/bin/python3 -I
"""Find git checkouts that two coding agents are editing at the same time. Run by agents.lua; read-only.

usage: shared-folders.py HOME SECONDS      prints one JSON object per checkout

Claude Code and Codex log each edit in their transcripts, on this machine and in the homes of corral sessions
(whose paths are translated through the session's --bind options). Two agents share a checkout when their edits
to it, over the last SECONDS, overlap in time. One that stopped before the other began does not count, so /clear
or handing work over is fine. Files changed by shell commands are not in the transcripts as edits and are missed.
"""
import calendar, glob, json, os, re, sys, time

HOME, WINDOW = sys.argv[1], int(sys.argv[2])
NOW = time.time()
TAIL = 6 << 20                                   # bytes read from the end of a transcript
PATCH = re.compile(r"\*\*\* (?:Update|Add|Delete) File: (.+?)(?=\\n|\n|\\r|\"|$)")

FAILED = re.compile(r"Script failed|Failed to write file|verification failed|patch rejected")


def when(d):
    try:
        return calendar.timegm(time.strptime(d["timestamp"][:19], "%Y-%m-%dT%H:%M:%S"))
    except (KeyError, TypeError, ValueError):
        return 0


def records(path):
    with open(path, "rb") as f:
        size = os.fstat(f.fileno()).st_size
        f.seek(max(0, size - TAIL))
        if size > TAIL:
            f.readline()                         # probably cut
        for line in f:
            try:
                d = json.loads(line.decode("utf-8", "replace"))
            except ValueError:
                continue
            if isinstance(d, dict):
                yield d


def claude(path):
    """(session id, title, [(time, file)])"""
    sid, title, edits, failed = None, "", {}, set()
    for d in records(path):
        sid = d.get("sessionId") or sid
        if d.get("type") == "ai-title":
            title = d.get("aiTitle") or title
        elif d.get("type") == "custom-title":
            title = d.get("customTitle") or title
        content = (d.get("message") or {}).get("content") if isinstance(d.get("message"), dict) else None
        for b in content if isinstance(content, list) else ():
            if not isinstance(b, dict):
                continue
            if b.get("type") == "tool_use" and b.get("name") in ("Edit", "Write", "MultiEdit", "NotebookEdit"):
                i = b.get("input") or {}
                p = i.get("file_path") or i.get("notebook_path")
                if p:
                    edits[b.get("id")] = (when(d), os.path.join(d.get("cwd") or "/", p))
            elif b.get("type") == "tool_result" and b.get("is_error"):
                failed.add(b.get("tool_use_id"))
    return sid, title, [e for k, e in edits.items() if k not in failed]


def codex(path):
    sid, cwd, edits, failed = None, "/", [], set()
    for d in records(path):
        p = d.get("payload")
        if not isinstance(p, dict):
            continue
        if d.get("type") in ("session_meta", "turn_context"):
            cwd = p.get("cwd") or cwd
            sid = p.get("id") or sid
        elif p.get("type") in ("custom_tool_call", "function_call"):
            text = p.get("input") or p.get("arguments") or ""
            text = text if isinstance(text, str) else json.dumps(text)
            if "*** Begin Patch" in text and (p.get("name") == "apply_patch" or "apply_patch" in text):
                edits += [(p.get("call_id"), when(d), os.path.join(cwd, f.strip())) for f in PATCH.findall(text)]
        elif p.get("type") in ("custom_tool_call_output", "function_call_output"):
            if FAILED.search(json.dumps(p.get("output"))[:4000]):
                failed.add(p.get("call_id"))
    return sid or os.path.basename(path), "codex", [(t, f) for c, t, f in edits if c not in failed]


def binds(base):
    """[(path in the session, path on this machine)], longest first, from the newest job script."""
    jobs = [p for p in glob.glob(base + "/job.sh") + glob.glob(base + "/sessions/*/job.sh")]
    if not jobs:
        return []
    with open(max(jobs, key=os.path.getmtime), errors="replace") as f:
        found = re.findall(r"--bind '([^':]+):([^':]+)(?::r[ow])?'", f.read())
    return sorted(((b.rstrip("/"), a.rstrip("/")) for a, b in found), key=lambda x: -len(x[0]))


def places():
    yield HOME, "", None
    seen = set()
    for c in glob.glob(HOME + "/.local/state/microvm/cages/*"):
        try:
            with open(c) as f:
                m = re.match(r"(.*/([^/]+)/apptainer)(/|$)", f.readline().strip())
        except OSError:
            continue
        if m and m.group(1) not in seen:
            seen.add(m.group(1))
            yield m.group(1) + "/home", m.group(2), binds(m.group(1))


def on_host(path, table):
    if table is None:
        return path
    for inside, outside in table:
        if path == inside or path.startswith(inside + "/"):
            return outside + path[len(inside):]
    return None                                  # exists only inside the session


roots = {}


def checkout(path):
    d = os.path.dirname(path)
    if d not in roots:
        r = d
        while r not in ("/", "") and not os.path.lexists(r + "/.git"):
            r = os.path.dirname(r)
        roots[d] = os.path.realpath(r) if r not in ("/", "") else None
    return roots[d]


work = {}                                        # checkout -> session id -> agent
for home, cage, table in places():
    logs = [(p, claude) for p in glob.glob(home + "/.claude/projects/*/*.jsonl") + glob.glob(home + "/.claude/projects/*/*/subagents/*.jsonl")]
    days = {time.strftime("%Y/%m/%d", time.gmtime(NOW - k * 86400)) for k in range(8)}
    logs += [(p, codex) for c in {os.path.realpath(home + d) for d in ("/.codex/sessions", "/.config/codex/sessions")}
             for day in days for p in glob.glob(c + "/" + day + "/*.jsonl")]
    for path, read in logs:
        try:
            if NOW - os.path.getmtime(path) > WINDOW:
                continue
            sid, title, edits = read(path)
        except OSError:
            continue
        for t, p in edits:
            p = on_host(os.path.normpath(p), table)
            root = NOW - t <= WINDOW and p and checkout(p)
            if not root:
                continue
            a = work.setdefault(root, {}).setdefault(sid, {"id": sid, "name": "", "where": cage, "first": t, "last": t, "edits": 0, "files": set()})
            a["name"] = title or a["name"]
            a["first"], a["last"] = min(a["first"], t), max(a["last"], t)
            a["edits"] += 1
            a["files"].add(os.path.relpath(p, os.path.dirname(p) if not p.startswith(root + "/") else root))

for root, agents in sorted(work.items()):
    agents = list(agents.values())
    group = [a for a in agents if any(b is not a and max(a["first"], b["first"]) <= min(a["last"], b["last"]) for b in agents)]
    if len(group) < 2:
        continue
    count = {}
    for a in group:
        for f in a["files"]:
            count[f] = count.get(f, 0) + 1
    both = sorted(f for f, n in count.items() if n > 1)
    print(json.dumps({"root": root, "both": both[:50], "agents": [
        {"id": a["id"], "name": a["name"] or a["id"][:8], "where": a["where"], "edits": a["edits"], "last": a["last"]}
        for a in sorted(group, key=lambda a: -a["last"])]}))
