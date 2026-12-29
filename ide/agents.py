#!/usr/bin/env python3
"""agents.py FILE : what Claude Code recorded about running agents, one JSON object per line.

FILE has a JSON object per agent: { block, pid, title of its pane, path and size from the last time }.
Answers { block, path, size, first, recap, recap_at, prompt, prompt_at, said, said_at, said_id, question }: with "first" all there
is, otherwise only what is new since size; question = false when there is none any more. An agent whose transcript cannot be
told for certain gets { block, none = why }.

Transcripts are only read. An agent on this machine is found by its process. One in a corral session writes to that session's
home, seen from here; it is found by the title of its pane, which Claude Code also writes down, if only one transcript and
only one pane have it. Programs in the container can write anything there: nothing in it may stop this, take long, or lead out
of that home.

When a last message counts as a question: the rules in asks() follow wip/asks.lua and wip/message.lua of rex-wip by Alex Silachev,
MIT licence, see LICENSE.rex-wip. They go by the wording, and in doubt a message asks.
"""
import calendar, glob, json, os, re, signal, stat, sys, time

HOME = os.path.expanduser("~")
CLAUDE = os.environ.get("CLAUDE_CONFIG_DIR") or HOME + "/.claude"
CAGES = os.path.join(os.environ.get("XDG_STATE_HOME") or HOME + "/.local/state", "microvm/cages")
TITLES = "/tmp/rex-cluster-%s/titles.json" % (os.environ.get("USER") or os.getuid())      # the folder is private
CHUNK, MOST = 2000000, 32000000     # bytes read from the end at first, and at most in one go
RECENT = 3 * 86400                  # a transcript of a corral session older than this is not the running one
LONGEST, TAIL = 30000, 4000         # characters of a message, and of its end, where a question would be
PATIENCE = 8                        # seconds for one agent
WANTED = re.compile(rb'"type":"(?:user|assistant|last-prompt)"|"subtype":"away_summary"')


class Slow(Exception):
    pass


def opened(path, home=None):
    """The file, if it is a plain one. Below home, which a container can change at any moment, no link is followed on the way."""
    flags = os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK
    if home:
        at = os.open(home, os.O_RDONLY | os.O_DIRECTORY)
        parts = os.path.relpath(path, home).split("/")
        try:
            for p in parts[:-1]:
                if p == "..":
                    raise OSError("not in that home")
                at, before = os.open(p, flags | os.O_DIRECTORY, dir_fd=at), at
                os.close(before)
            fd = os.open(parts[-1], flags, dir_fd=at)
        finally:
            os.close(at)
    else:
        fd = os.open(path, flags)
    if not stat.S_ISREG(os.fstat(fd).st_mode):
        os.close(fd)
        raise OSError("not a plain file")
    return os.fdopen(fd, "rb")


def parsed(line):
    try:
        o = json.loads(line)
    except (ValueError, RecursionError):
        return None
    return o if isinstance(o, dict) else None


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
        elif os.path.basename(args[0]) == "ssh" if args else False:
            m = re.search(r": corral-state=(/[\w./-]+) ;", " ".join(args))      # through a login node, by on-login.sh
            try:
                with open(m.group(1) + "/job.id") as h:
                    return h.read(40).strip()
            except (OSError, AttributeError):
                pass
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


def title_of(path, home, titles):
    """Its title. What was read of a file before is not read again: titles has { path: [size, title] }."""
    try:
        with opened(path, home) as f:
            end = os.fstat(f.fileno()).st_size
            size, found = titles.get(path) or (None, None)
            if size == end:
                return found
            if size is None or size > end:
                size, found = max(0, end - MOST), None
            f.seek(max(size, end - MOST))
            data = f.read(MOST)
            cut = data.rfind(b"\n") + 1
            # the marker first and then the line around it: a pattern for the whole line takes forever on one with a picture in it
            for m in re.finditer(rb'"type":"(?:ai|custom)-title"', data[:cut]):
                o = parsed(data[data.rfind(b"\n", 0, m.start()) + 1:data.find(b"\n", m.end())])
                if o:
                    found = o.get("customTitle") or o.get("aiTitle") or found
            titles[path] = [f.tell() - len(data) + cut, found if isinstance(found, str) else None]
            return titles[path][1]
    except OSError:
        return None


def bare(title):
    return re.sub(r"^[^\w(\[\"'/]+", "", " ".join(str(title or "").split())).strip()


def transcript(pid, title, known, kids, titles):
    """The path and the home it must stay in, or None and why not."""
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
    home, now, got = os.path.realpath(home), time.time(), []
    for p in glob.glob(glob.escape(home) + "/.claude/projects/*/*.jsonl"):
        try:
            if now - os.lstat(p).st_mtime < RECENT and bare(title_of(p, home, titles)) == title:
                got.append(p)
        except OSError:
            pass
    if len(got) != 1:
        return None, "several of its sessions have this title" if got else "no session in the container has this title"
    return got[0], home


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
    """The question a message ends on: in its last four paragraphs or rows, or right above a list that ends it. Not in code,
    tables and quotes, and not one that the message goes on to answer itself."""
    head, text = text[:-TAIL], text[-TAIL:]
    rows, code = [], head.count("```") % 2 == 1
    for row in text.split("\n"):
        if row.lstrip().startswith("```"):
            code = not code
        elif not code and row.strip() and not re.match(r"\s*([|>]|#{1,6}\s|-{3,}\s*$)", row):
            rows.append(re.sub(r"\[([^\[\]]*)\]\([^()\s]*\)", r"\1", row.strip()))
    first = len(rows) - 1
    while first > 0 and re.match(r"(\d+[.)]|[-*•])\s", rows[first]):
        first -= 1
    found, marked = None, False
    for row in rows[max(0, min(first, len(rows) - 4)):]:
        parts = re.split(r"(?<=[.!?])[*_\"')\]]*\s+(?=\S)", re.sub(r"^(\d+[.)]|[-*•])\s+", "", row))
        for i, s in enumerate(parts):
            mark = bool(re.search(r"\?[*_\"')\]]*$", s))
            if mark and i < len(parts) - 1 and not re.search(r"\b(you|your|i|we|me|should|or)\b", s, re.I):
                continue                             # "What was wrong? The index was off by one."
            if mark or not marked and asks(s):       # a real question wins over a request without a question mark
                found, marked = s, mark
    return re.sub(r"\*\*|`", "", found).strip()[:600] if found else None


# ---------------------------------------------------------------- what is in it
def when(o):
    m = re.match(r"(\d{4})-(\d\d)-(\d\d)T(\d\d):(\d\d):(\d\d)", str(o.get("timestamp")))
    try:
        return min(calendar.timegm(tuple(int(x) for x in m.groups())), int(time.time())) if m else 0
    except ValueError:
        return 0


def texts(content):
    if isinstance(content, str):
        return [content]
    return [p["text"] for p in content if isinstance(p, dict) and p.get("type") == "text" and isinstance(p.get("text"), str)] if isinstance(content, list) else []


NOT_YOU = re.compile(r"\s*<(local-command|command-|bash-|task-notification|system-reminder)")


def read(lines, out):
    """Goes through new lines, oldest first, and puts what they say in out."""
    for line in lines:
        o = parsed(line) if WANTED.search(line) else None
        if not o or o.get("isSidechain"):
            continue
        for k, name in (("cwd", "cwd"), ("gitBranch", "branch")):      # where it worked at that moment
            if isinstance(o.get(k), str):
                out[name] = o[k][:300]
        kind, message = o.get("type"), o.get("message")
        content = message.get("content") if isinstance(message, dict) else None
        if kind == "system" and o.get("subtype") == "away_summary" and isinstance(o.get("content"), str):
            out["recap"], out["recap_at"] = o["content"][:LONGEST], when(o)
        elif kind == "user" and not o.get("isMeta"):
            text = "\n".join(t for t in texts(content) if not NOT_YOU.match(t)).strip()
            if text:
                out["prompt"], out["prompt_at"], out["question"] = text[:LONGEST], when(o), False
        elif kind == "assistant" and isinstance(content, list):
            text = "\n".join(texts(content)).strip()
            if text:
                out["said"], out["said_at"], out["said_id"] = text[:LONGEST], when(o), str(o.get("uuid") or "")[:80]
                out["question"] = question(text) or False
            if any(isinstance(p, dict) and p.get("type") == "tool_use" for p in content):
                out["question"] = False              # it went on
    return out


def look(path, home, size):
    with opened(path, home) as f:
        end = os.fstat(f.fileno()).st_size
        if size is not None and 0 <= size <= end:
            f.seek(size)
            data = f.read(MOST)
            if len(data) < MOST or b"\n" in data:
                data = data[:data.rfind(b"\n") + 1]  # a line that is still being written is for the next time
            return read(data.split(b"\n"), {"size": size + len(data), "first": False})
        # The first time, or the file is another one now: back from the end, twice as far each time, until everything is found.
        step = CHUNK
        while True:
            start = max(0, end - step)
            f.seek(start)
            data = f.read(end - start)
            cut = data.rfind(b"\n") + 1
            if step < MOST and start > 0 and b'"subtype":"away_summary"' not in data:
                step *= 2
                continue
            out = read(data[data.find(b"\n") + 1 if start else 0:cut].split(b"\n"), {})
            if start == 0 or step >= MOST or all(k in out for k in ("recap", "said", "prompt")):
                out.update(size=start + cut, first=True)
                return out
            step *= 2


def main():
    kids, titles, before = [], {}, None

    def once():
        if not kids:
            kids.append(children())
        return kids[0]

    def slow(*_):
        raise Slow()
    signal.signal(signal.SIGALRM, slow)
    with open(sys.argv[1]) as f:
        agents = [json.loads(l) for l in f if l.strip()]
    try:
        with open(TITLES) as f:
            titles = {k: v for k, v in json.load(f).items() if isinstance(v, list) and len(v) == 2}
    except (OSError, ValueError, AttributeError):
        pass
    before, found = json.dumps(titles, sort_keys=True), []

    def guarded(work, *args):
        signal.alarm(PATIENCE)
        try:
            return work(*args)
        except Slow:
            return None, "reading them takes too long"
        except Exception as e:                       # whatever one transcript holds, the others are still read
            return None, getattr(e, "strerror", None) or type(e).__name__
        finally:
            signal.alarm(0)
    for a in agents:
        found.append(guarded(transcript, a["pid"], a["title"], a.get("path") or "", once, titles))
    paths = [p for p, _ in found]
    for a, (path, more) in zip(agents, found):
        if path and paths.count(path) > 1:
            path, more = None, "another pane has the same title"
        if path:
            got = guarded(lambda: (look(path, more, int(a["size"]) if path == a.get("path") and a.get("size") is not None else None), None))
            out, more = got
            if out:
                out["path"] = path
        print(json.dumps(dict(out if path and out else {"none": more}, block=a["block"])), flush=True)
    titles = {k: v for k, v in titles.items() if os.path.exists(k)}
    if json.dumps(titles, sort_keys=True) != before:
        try:
            with open("%s.%d" % (TITLES, os.getpid()), "w") as f:
                json.dump(titles, f)
            os.rename(f.name, TITLES)
        except OSError:
            pass


if __name__ == "__main__":
    main()
