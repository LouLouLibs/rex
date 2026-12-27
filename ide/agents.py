#!/usr/bin/env python3
"""agents.py FILE : what Claude Code recorded about running agents, one JSON object per line.

FILE has a line per agent: BLOCK, PID, TITLE of its pane, PATH and SIZE from the last time (empty at first), separated by tabs.
Answers { block, path, size, first, recap, recap_at, prompt, prompt_at, said, said_at, question }; only what is new since SIZE, and
question = false when there is none any more. An agent whose transcript cannot be told for certain gets { block, none = why }.

Transcripts are only read. An agent on this machine is found by its process. One in a corral session writes to that session's
home, seen from here; it is found by the title of its pane, which Claude Code also writes down, if only one transcript has it.

When a last message counts as a question: the rules in asks() follow wip/asks.lua and wip/message.lua of rex-wip by Alex Silachev,
MIT licence, see LICENSE.rex-wip. They go by the wording, and in doubt a message asks.
"""
import calendar, glob, json, os, re, stat, sys, time

HOME = os.path.expanduser("~")
CLAUDE = os.environ.get("CLAUDE_CONFIG_DIR") or HOME + "/.claude"
CAGES = os.path.join(os.environ.get("XDG_STATE_HOME") or HOME + "/.local/state", "microvm/cages")
CHUNK, MOST = 2000000, 64000000     # bytes read at a time from the end, and at most, the first time
RECENT = 3 * 86400                  # a transcript of a corral session older than this is not the running one
LONGEST = 30000                     # characters of a message
WANTED = re.compile(rb'"type":"(?:user|assistant|last-prompt)"|"subtype":"away_summary"')


def opened(path):
    """The file, if it is a plain one: a program in a container can put anything in its own home."""
    fd = os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
    if not stat.S_ISREG(os.fstat(fd).st_mode):
        os.close(fd)
        raise OSError("not a plain file")
    return os.fdopen(fd, "rb")


# ---------------------------------------------------------------- which transcript
def children():
    kids = {}
    for p in os.listdir("/proc"):
        if p.isdigit():
            try:
                with open("/proc/%s/stat" % p) as f:
                    kids.setdefault(f.read().rsplit(")", 1)[1].split()[1], []).append(p)
            except OSError:
                pass
    return kids


def slurm_job(pid, kids):
    """The job in which the srun below this process runs a container."""
    todo = [pid]
    while todo:
        p = todo.pop()
        try:
            with open("/proc/%s/cmdline" % p, "rb") as f:
                args = f.read().decode(errors="replace").split("\0")
        except OSError:
            args = []
        if os.path.basename(args[0]) == "srun" if args else False:
            m = re.search(r"--jobid[= ](\d+)", " ".join(args[:12]))
            if m:
                return m.group(1)
        todo += kids.get(p, [])
    return None


def cage_home(job):
    for f in glob.glob(CAGES + "/*"):                # corral's list: a folder per session; those of one project share a home
        try:
            with open(f) as h:
                d = h.read().strip()
            with open(d + "/job.id") as h:
                if h.read().strip() == job:
                    return re.sub(r"/sessions/[^/]+$", "", d) + "/home"
        except OSError:
            pass
    return None


def title_of(path):
    found = None
    try:
        with opened(path) as f:
            f.seek(max(0, os.fstat(f.fileno()).st_size - CHUNK))
            for line in f:
                if b'"type":"ai-title"' in line or b'"type":"custom-title"' in line:
                    try:
                        o = json.loads(line)
                    except ValueError:
                        continue
                    if isinstance(o, dict):
                        found = o.get("customTitle") or o.get("aiTitle") or found
    except OSError:
        pass
    return found


def bare(title):
    return re.sub(r"^[^\w(\[\"'/]+", "", " ".join(str(title or "").split())).strip()


def transcript(pid, title, known, kids):
    """The path, or None and why not."""
    try:
        with open("%s/sessions/%s.json" % (CLAUDE, pid)) as f:
            sid = str(json.load(f)["sessionId"])
    except (OSError, ValueError, KeyError, TypeError):
        sid = None
    if sid:
        if not re.fullmatch(r"[\w-]+", sid):
            return None, "its session has an odd name"
        got = [known] if known.endswith("/%s.jsonl" % sid) and os.path.exists(known) else glob.glob("%s/projects/*/%s.jsonl" % (CLAUDE, sid))
        return (got[0], None) if len(got) == 1 else (None, "nothing written yet")
    job = slurm_job(pid, kids())
    home = job and cage_home(job)
    if not home:
        return None, "its session is not on this machine"
    title = bare(title)
    if not title or title == "Claude Code":
        return None, "it has no title yet"
    root, now, got = os.path.realpath(home) + "/.claude/projects/", time.time(), []
    for p in glob.glob(glob.escape(root) + "*/*.jsonl"):
        try:
            if os.path.realpath(p) == p and now - os.path.getmtime(p) < RECENT and bare(title_of(p)) == title:
                got.append(p)
        except OSError:
            pass
    if len(got) != 1:
        return None, "several of its sessions have this title" if got else "no session in the container has this title"
    return got[0], None


# ---------------------------------------------------------------- does it ask
def wants_word(s):
    """Tell me when it is done; say yes and I'll start. Not: tell me if you would rather..., which is an offer."""
    if s.startswith("if ") or " if you tell me" in s or " will tell me" in s:
        return False
    for verb in ("tell me", "let me know", "reply", "say"):
        m = re.search(r"\b" + verb + r" (([a-z]+).*)", s)
        if m and m.group(2) != "if":
            if "and i'll " in m.group(1) or verb in ("tell me", "let me know") and m.group(2) in ("when", "once", "which", "what", "whether", "how", "where", "who"):
                return True
    return False


def asks(sentence):
    s = re.sub(r"[*_`]", "", sentence).lower().replace("’", "'").strip(" •-")
    return bool(re.search(r"\?[\"')\]]*$", s) or wants_word(s) or re.match(r"if you agree|if you're happy with", s)
                or re.search(r"(^|\b(still|is|are)|'s) ?waiting (on|for) your?\b", s) or re.search(r"questions? .*\bstill (open|stands?)\b", s))


def question(text):
    """The question a message ends on: in its last four paragraphs or rows, outside code, tables and quotes."""
    rows, code = [], False
    for row in text.split("\n"):
        if row.lstrip().startswith("```"):
            code = not code
        elif not code and row.strip() and not re.match(r"\s*([|>]|#{1,6}\s|-{3,}\s*$)", row):
            rows.append(re.sub(r"\[([^\]]*)\]\([^)]*\)", r"\1", row.strip()))
    found, marked = None, False
    for row in rows[-4:]:
        for s in re.split(r"(?<=[.!?])[*_\"')\]]*\s+(?=\S)", re.sub(r"^(\d+[.)]|[-*•])\s+", "", row)):
            mark = bool(re.search(r"\?[*_\"')\]]*$", s))
            if mark or not marked and asks(s):       # a real question wins over a request without a question mark
                found, marked = s, mark
    return re.sub(r"\*\*|`", "", found).strip()[:600] if found else None


# ---------------------------------------------------------------- what is in it
def when(o):
    m = re.match(r"(\d+)-(\d+)-(\d+)T(\d+):(\d+):(\d+)", str(o.get("timestamp")))
    if not m:
        return 0
    return calendar.timegm(tuple(int(x) for x in m.groups()))


def text_of(content):
    if isinstance(content, str):
        return content
    return "\n".join(p["text"] for p in content if isinstance(p, dict) and p.get("type") == "text" and isinstance(p.get("text"), str)) if isinstance(content, list) else ""


def read(lines, out):
    """Goes through new lines, oldest first, and puts what they say in out."""
    for line in lines:
        if not WANTED.search(line):
            continue
        try:
            o = json.loads(line)
        except ValueError:
            continue
        if not isinstance(o, dict) or o.get("isSidechain"):
            continue
        kind, message = o.get("type"), o.get("message")
        content = message.get("content") if isinstance(message, dict) else None
        if kind == "system" and o.get("subtype") == "away_summary" and isinstance(o.get("content"), str):
            out["recap"], out["recap_at"] = o["content"][:LONGEST], when(o)
        elif kind == "last-prompt" and isinstance(o.get("lastPrompt"), str):
            out["prompt"] = o["lastPrompt"][:LONGEST]
        elif kind == "user" and not o.get("isMeta"):
            text = text_of(content).strip()
            if text and not re.match(r"<(local-command|command-|bash-|task-notification|system-reminder)", text):
                out["prompt_at"], out["question"] = when(o), False
        elif kind == "assistant" and isinstance(content, list):
            text = text_of(content).strip()
            if text:
                out["said"], out["said_at"], out["question"] = text[:LONGEST], when(o), question(text) or False
            if any(isinstance(p, dict) and p.get("type") == "tool_use" for p in content):
                out["question"] = False              # it went on
    return out


def look(path, size):
    with opened(path) as f:
        end = os.fstat(f.fileno()).st_size
        if size is not None and 0 <= size <= end:
            f.seek(size)
            data = f.read(MOST)
            data = data[:data.rfind(b"\n") + 1]      # a line that is still being written is for the next time
            return read(data.split(b"\n"), {"size": size + len(data)})
        # The first time: back from the end, until everything is found.
        data, start, stop = b"", end, max(0, end - MOST)
        while True:
            step = min(CHUNK, start - stop)
            start -= step
            f.seek(start)
            data = f.read(step) + data
            if start > stop and not (b'"subtype":"away_summary"' in data and b'"type":"last-prompt"' in data):
                continue
            whole = data[data.find(b"\n") + 1 if start else 0:data.rfind(b"\n") + 1]
            out = read(whole.split(b"\n"), {})
            if start <= stop or all(k in out for k in ("recap", "said", "prompt", "prompt_at")):
                out["size"] = start + data.rfind(b"\n") + 1
                return out


def main():
    kids = []

    def once():
        if not kids:
            kids.append(children())
        return kids[0]
    with open(sys.argv[1]) as f:
        agents = [l.rstrip("\n").split("\t") for l in f if l.count("\t") == 4]
    for block, pid, title, known, size in agents:
        try:
            path, why = transcript(pid, title, known, once)
            if path:
                same = path == known and size.isdigit()
                out = look(path, int(size) if same else None)
                out.update(path=path, first=not same)
            else:
                out = {"none": why}
        except OSError as e:
            out = {"none": e.strerror or str(e)}
        out["block"] = block
        print(json.dumps(out), flush=True)


if __name__ == "__main__":
    main()
