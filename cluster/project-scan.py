#!/usr/bin/python3 -I
"""What project.lua shows about each project. Prints one JSON object. Reads only, except for its own files in OUT.

usage: project-scan.py KIND PROJECTS [NAME]

  jobs    live Slurm jobs, and those that ended since you last looked, by project
  week    all that ended in the last seven days, looked at or not; under "" those of no project
  repos   git checkouts: branch and number of changed files
  prs     open pull requests, and recently closed ones, of the repositories those checkouts come from (needs gh)
  files   newest figures and tables, one per folder
  seen    NAME has been looked at: start its news from now       unseen   take the last "seen" of NAME back

PROJECTS is JSON: [{"name": ..., "paths": [...], "skip": [folder names]}]. Results are kept in OUT and shared, so
several blocks do not repeat the work; "KIND!" asks for new ones. /usr/bin/python3 is 3.6 on the cluster.
"""
import fcntl, hashlib, json, os, re, stat, subprocess, sys, time
from concurrent.futures import ThreadPoolExecutor

OUT = os.path.expanduser("~/.local/state/rex-cluster")
MAX_AGE = {"jobs": 25, "week": 60, "repos": 55, "prs": 110, "files": 1700}      # seconds a result is shared; just under how often project.lua asks
WEEK = 7 * 86400
DAY = 86400
NOW = int(time.time())
EXT = (".pdf", ".png", ".svg", ".jpg", ".html", ".tex", ".csv", ".xlsx")
SKIP = {"data", "_data", "raw_data", "_store", "input", "node_modules", "literature", "lit", "tests", "test-data", "__pycache__"}
WALK = 120                                                           # seconds for one project's folders


def out(argv, timeout=30, env=None):
    p = subprocess.run(argv, stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.PIPE, timeout=timeout,
                       env=dict(os.environ, **(env or {})))
    if p.returncode:
        raise RuntimeError("%s: %s" % (argv[0], (p.stderr.decode(errors="replace").strip() or "exit %d" % p.returncode).split("\n")[0]))
    return p.stdout.decode(errors="surrogateescape" if argv[0] == "git" else "replace")


def load(path):
    try:
        with open(path) as f:
            return json.load(f)
    except (OSError, ValueError):
        return None


def save(path, value):
    tmp = "%s.%d" % (path, os.getpid())
    with open(tmp, "w") as f:
        json.dump(value, f)
    os.replace(tmp, path)


def since(seen, name):
    """Start of the news: the last "seen", at most a week ago; a day ago when there was none."""
    t = (seen.get(name) or {}).get("at")
    return max(t, NOW - WEEK) if t else NOW - DAY


# ------------------------------------------------------------------ jobs
def owner_of(projects):
    """A function from a job's folder to its project. Jobs sent by a corral session run in the session's own folder."""
    roots = [(os.path.realpath(p), pr["name"]) for pr in projects for p in pr["paths"]]
    roots += [(p, pr["name"]) for pr in projects for p in pr["paths"]]
    roots.sort(key=lambda r: -len(r[0]))
    cache = {}

    def plain(d):
        for root, name in roots:
            if d == root or d.startswith(root + "/"):
                return name

    def owner(d):
        if d not in cache:
            m = re.match(r"(.*/sessions/[^/]+|.*/apptainer)/slurm/jobs/", d + "/")
            info = load(m.group(1) + "/session.json") if m else None
            where = info.get("project") if isinstance(info, dict) else None
            cache[d] = plain(where or d) or plain(os.path.realpath(d))
        return cache[d]
    return owner


def log_path(pattern, folder, jid, raw, user, node, name):
    a, _, t = jid.partition("_")
    pattern = pattern or ("slurm-%A_%a.out" if t else "slurm-%j.out")
    values = {"j": raw, "A": a, "a": t or "4294967294", "x": name, "u": user, "N": node}
    bad = []

    def one(m):
        if m.group(2) == "%":
            return "%"
        if m.group(2) not in values:
            bad.append(1)
            return ""
        v = values[m.group(2)]
        return v.zfill(int(m.group(1) or 0)) if m.group(2) in "jAa" else v
    path = re.sub(r"%(\d*)(.)", one, pattern)
    return "" if bad else os.path.join(folder, path)


def stamp(s):
    try:
        return int(time.mktime(time.strptime(s, "%Y-%m-%dT%H:%M:%S")))
    except ValueError:
        return 0


def jobs(projects, seen, week=False):
    owner = owner_of(projects)
    res = {p["name"]: {"since": since(seen, p["name"]), "marked": p["name"] in seen, "live": [], "ended": []} for p in projects}
    if week:
        res = {name: {"since": NOW - WEEK, "live": [], "ended": []} for name in list(res) + [""]}
    for line in [] if week else out(["squeue", "--me", "-h", "-o", "%i\t%T\t%M\t%L\t%C\t%m\t%r\t%Z\t%j"]).splitlines():
        jid, state, used, left, cpus, mem, why, folder, name = line.split("\t", 8)
        if owner(folder):
            res[owner(folder)]["live"].append({"id": jid, "state": state, "used": used, "left": left, "cpus": cpus, "mem": mem,
                                              "why": why, "name": name})
    first = min([r["since"] for r in res.values()] or [NOW])
    fields = "JobID,JobIDRaw,State,End,ElapsedRaw,User,NodeList,ExitCode,WorkDir,StdOut,JobName"
    groups = {}
    text = out(["sacct", "-X", "-n", "-P", "--delimiter=\x1f", "-S", time.strftime("%Y-%m-%dT%H:%M:%S", time.localtime(first)), "-o", fields])
    for line in text.splitlines():
        f = line.split("\x1f", 10)
        if len(f) < 11:
            continue
        jid, raw, state, end, secs, user, node, code, folder, pattern, name = f
        state, end, who = state.split(" ")[0], stamp(end), owner(folder) or ("" if week else None)
        if who is None or not end or state in ("RUNNING", "PENDING", "REQUEUED") or end <= res[who]["since"]:
            continue
        # runs with the same name, and the tasks of an array, make one line
        g = groups.setdefault((who, name), {"name": name, "end": 0, "bad": {}, "ok": 0, "cancelled": 0, "bad_end": 0})
        entry = {"id": jid, "state": state, "end": end, "secs": int(secs or 0), "code": code,
                 "log": log_path(pattern, folder, jid, raw, user, node, name)}
        if state == "COMPLETED":
            g["ok"] += 1
        elif state == "CANCELLED":
            g["cancelled"] += 1
        else:
            g["bad"][state] = g["bad"].get(state, 0) + 1
            if end >= g["bad_end"]:
                g["bad_end"], g["failed"] = end, entry
        if end >= g["end"]:
            g["end"], g["last"] = end, entry
    for (who, _), g in groups.items():
        res[who]["ended"].append(g)
    for r in res.values():
        r["ended"].sort(key=lambda g: -g["end"])
    return res


# ------------------------------------------------------------------ git
def checkouts(project):
    """(folder, options for git) of each checkout: the project folder itself, or the folders directly in it."""
    for path in project["paths"]:
        try:
            dirs = [path] if os.path.exists(path + "/.git") else sorted(e.path for e in os.scandir(path) if os.path.exists(e.path + "/.git"))
        except OSError:
            continue
        for d in dirs:
            opts = []
            if os.path.isfile(d + "/.git"):
                # a worktree made inside a corral session names its repository by the path it has in there, /work
                try:
                    with open(d + "/.git") as f:
                        gitdir = f.read().partition("gitdir:")[2].strip()
                except OSError:
                    continue
                if gitdir.startswith("/work/") and not os.path.exists(gitdir):
                    opts = ["--git-dir=" + path + gitdir[5:], "--work-tree=" + d]
            yield path, d, opts


def git(d, opts, *args):
    """An agent can write to these repositories, and git runs programs that a repository's own settings name. So: none of
    those, no network, and never a git command that compares with the files on disk (that runs the repository's filters)."""
    safe = ["fsmonitor=false", "hooksPath=/dev/null", "pager=cat"]
    return out(["git"] + [x for s in safe for x in ("-c", "core." + s)] + ["-c", "protocol.allow=never", "-C", d]
               + (opts or ["--git-dir=" + d + "/.git", "--work-tree=" + d]) + list(args), 25,
               {"GIT_OPTIONAL_LOCKS": "0", "GIT_TERMINAL_PROMPT": "0", "GIT_NO_LAZY_FETCH": "1", "LC_ALL": "C"}).strip("\n")


ENTRY = re.compile(r"(\d{6}) ([0-9a-f]+) (\d)\t([^\0]*)\0\s+ctime: \d+:\d+\s+mtime: (\d+):(\d+)\s+dev: \d+\s+ino: \d+\s+uid: \d+\s+gid: \d+"
                   r"\s+size: (\d+)\s+flags: ([0-9a-f]+)\n")


def differs(path, mode, blob, at, size, written, modes):
    """Whether a file is not what git last saw. Like git, reads it only when its date or size leaves a doubt."""
    try:
        st = os.lstat(path)
    except OSError:
        return True
    if stat.S_ISLNK(st.st_mode) != (mode == "120000") or not (stat.S_ISLNK(st.st_mode) or stat.S_ISREG(st.st_mode)):
        return True
    if modes and mode != "120000" and bool(st.st_mode & 0o100) != (mode == "100755"):
        return True
    if size and st.st_size & 0xffffffff != size:
        return True
    if size and st.st_mtime_ns == at and at < written:
        return False
    h = hashlib.sha1() if len(blob) == 40 else hashlib.sha256()
    h.update(b"blob %d\0" % st.st_size)
    try:
        if mode == "120000":
            h.update(os.fsencode(os.readlink(path)))
        else:
            with open(path, "rb") as f:
                for part in iter(lambda: f.read(1 << 20), b""):
                    h.update(part)
    except OSError:
        return True
    return h.hexdigest() != blob


def changed(d, opts, born):
    """Number of files that differ from the last commit, staged or not. Files stored through a filter (git-lfs, line
    endings) count as changed when rewritten, even with the same content: only the filter could tell."""
    end = time.time() + 25
    index = git(d, opts, "rev-parse", "--git-path", "index")
    try:
        written = os.stat(os.path.join(d, index)).st_mtime_ns
    except OSError:
        written = 0
    text, pos, rows = git(d, opts, "ls-files", "-z", "-s", "--debug"), 0, []
    text += "\n" if text else ""
    while pos < len(text):
        m = ENTRY.match(text, pos)
        if not m:
            raise RuntimeError("cannot read git's list of files")
        pos = m.end()
        rows.append(m.groups())
    names = {r[3] for r in rows}
    if born:
        names = set(git(d, opts, "diff-index", "--cached", "-M", "--name-only", "--ignore-submodules=all", "--no-ext-diff", "-z", "HEAD").split("\0")) - {""}
    try:
        modes = git(d, opts, "config", "--type=bool", "core.fileMode") != "false"
    except RuntimeError:
        modes = True
    for mode, blob, stage, name, sec, ns, size, flags in rows:
        if time.time() > end:
            raise RuntimeError("too many files to compare")
        if name in names or mode == "160000" or int(flags, 16) & 0x40008000:    # a submodule; or git was told not to look
            continue
        if stage != "0" or differs(os.path.join(d, name), mode, blob, int(sec) * 10**9 + int(ns), int(size), written, modes):
            names.add(name)
    return len(names)


def one_repo(job):
    path, d, opts = job
    row = {"dir": d, "name": os.path.basename(path) + d[len(path):], "sync": ""}
    try:
        try:
            at = git(d, opts, "rev-parse", "--short", "--verify", "-q", "HEAD")
        except RuntimeError:
            at = ""                                        # no commits yet
        row["changed"] = changed(d, opts, at)
        try:
            row["branch"] = git(d, opts, "symbolic-ref", "--short", "-q", "HEAD")
            row["sync"] = git(d, opts, "for-each-ref", "--format=%(upstream:track,nobracket)", "refs/heads/" + row["branch"]).split("\n")[0]
        except RuntimeError:
            row["branch"] = row.get("branch") or "at " + at
    except (RuntimeError, subprocess.TimeoutExpired) as e:
        row["err"] = "git did not answer" if isinstance(e, subprocess.TimeoutExpired) else str(e)
    return row


def repos(projects, seen):
    with ThreadPoolExecutor(4) as pool:                  # most of the time is spent waiting for the shared disk
        return {name: list(rows) for name, rows in [(p["name"], pool.map(one_repo, checkouts(p))) for p in projects]}


# ------------------------------------------------------------------ pull requests
PR = """number title url createdAt updatedAt closedAt isDraft state reviewDecision headRefName author { login }
 commits(last: 1) { nodes { commit { statusCheckRollup { state } } } }"""


def utc(s):
    import calendar
    return calendar.timegm(time.strptime(s, "%Y-%m-%dT%H:%M:%SZ")) if s else 0


def prs(projects, seen):
    names = {}
    for p in projects:
        names[p["name"]] = found = []
        for _, d, opts in checkouts(p):
            try:
                url = git(d, opts, "remote", "get-url", "origin")
            except (RuntimeError, subprocess.TimeoutExpired):
                continue
            m = re.search(r"github\.com[:/]([\w.-]+/[\w.-]+?)(?:\.git)?/?$", url)
            if m and m.group(1) not in found:
                found.append(m.group(1))
    every = sorted({r for rs in names.values() for r in rs})
    res = {n: {"repos": rs, "open": [], "closed": []} for n, rs in names.items()}
    if not every:
        return res
    q = "query { viewer { login } " + " ".join(
        'r%d: repository(owner: "%s", name: "%s") { open: pullRequests(states: OPEN, first: 40, orderBy: {field: UPDATED_AT, direction: DESC}) '
        '{ nodes { %s } } closed: pullRequests(states: [MERGED, CLOSED], first: 15, orderBy: {field: UPDATED_AT, direction: DESC}) { nodes { %s } } }'
        % ((i,) + tuple(r.split("/")) + (PR, PR)) for i, r in enumerate(every)) + " }"
    # gh fails when one repository cannot be read, but still prints the others
    p = subprocess.run(["gh", "api", "graphql", "-f", "query=" + q], stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                       timeout=30, env=dict(os.environ, GH_PROMPT_DISABLED="1"))
    try:
        data = json.loads(p.stdout.decode(errors="replace")).get("data") or {}
    except ValueError:
        data = {}
    if not data.get("viewer"):
        raise RuntimeError("gh: " + (p.stderr.decode(errors="replace").strip() or "no answer").split("\n")[0])
    me = data["viewer"]["login"]
    got, missing = {}, []
    for i, r in enumerate(every):
        node = data.get("r%d" % i)
        if not node:
            missing.append(r)
            continue
        got[r] = {}
        for kind in ("open", "closed"):
            got[r][kind] = rows = []
            for n in node[kind]["nodes"]:
                c = n["commits"]["nodes"]
                roll = c and c[0]["commit"]["statusCheckRollup"]
                rows.append({"repo": r, "number": n["number"], "title": n["title"], "url": n["url"], "draft": n["isDraft"], "state": n["state"],
                             "review": n["reviewDecision"] or "", "checks": roll["state"] if roll else "", "branch": n["headRefName"],
                             "mine": bool(n["author"]) and n["author"]["login"] == me, "created": utc(n["createdAt"]),
                             "updated": utc(n["updatedAt"]), "closed": utc(n["closedAt"])})
    for n, rs in names.items():
        for r in rs:
            for kind in ("open", "closed"):
                res[n][kind] += got.get(r, {}).get(kind, [])
        res[n]["open"].sort(key=lambda x: -x["updated"])
        lost = [r for r in rs if r in missing]
        if lost:
            res[n]["err"] = "cannot read " + ", ".join(lost)
    return res


# ------------------------------------------------------------------ files
def files(projects, seen):
    """The newest file of each folder. Only names are read, and the date of files that could be a result."""
    res = {}
    for p in projects:
        skip, end, best, partial = SKIP | set(p.get("skip") or []), time.time() + WALK, [], False
        for root in p["paths"]:
            todo = [root]
            while todo:
                if time.time() > end:
                    partial = True
                    break
                d = todo.pop()
                try:
                    entries = list(os.scandir(d))
                except OSError:
                    continue
                top, n = None, 0
                for e in entries:
                    try:
                        if e.name.startswith("."):
                            continue
                        if e.is_dir(follow_symlinks=False):
                            if e.name not in skip:
                                todo.append(e.path)
                        elif e.name.lower().endswith(EXT):
                            t = int(e.stat(follow_symlinks=False).st_mtime)
                            if NOW - t < 30 * DAY:
                                n += NOW - t < DAY
                                if not top or t > top[0]:
                                    top = (t, e.path)
                    except OSError:
                        continue
                if top:
                    best.append({"at": top[0], "path": top[1], "name": os.path.basename(root) + top[1][len(root):], "today": n})
        best.sort(key=lambda b: -b["at"])
        res[p["name"]] = {"rows": best[:30], "partial": partial}
    return res


# ------------------------------------------------------------------ shared results
def main():
    kind, projects = sys.argv[1], json.loads(sys.argv[2])
    force, kind = kind.endswith("!"), kind.rstrip("!")
    os.umask(0o077)
    os.makedirs(OUT, exist_ok=True)
    marks = OUT + "/project-seen.json"
    if kind in ("seen", "unseen"):
        with open(marks + ".lock", "w") as lock:
            fcntl.flock(lock, fcntl.LOCK_EX)
            seen, name = load(marks) or {}, sys.argv[3]
            old = seen.get(name) or {}
            if kind == "seen":
                seen[name] = {"at": NOW, "before": old.get("at")}
            elif old.get("before"):
                seen[name] = {"at": old["before"]}
            else:
                seen.pop(name, None)
            save(marks, seen)
        return
    path = "%s/project-%s.json" % (OUT, kind)
    seen = load(marks) or {}
    key = [projects, seen if kind == "jobs" else None]
    with open(path + ".lock", "w") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX)               # another block may be asking for the same just now
        old = load(path)
        if not isinstance(old, dict) or old.get("key") != key:
            old = None
        age = time.time() - old["at"] if old else None
        if not old or age >= (5 if force else MAX_AGE[kind]):
            old = {"key": key, "at": time.time(), "projects": {"jobs": jobs, "week": lambda p, s: jobs(p, s, True), "repos": repos, "prs": prs, "files": files}[kind](projects, seen)}
            save(path, old)
    json.dump({"at": old["at"], "projects": old["projects"]}, sys.stdout)


try:
    main()
except (RuntimeError, OSError, subprocess.TimeoutExpired) as e:
    sys.exit(("%s did not answer" % e.cmd[0]) if isinstance(e, subprocess.TimeoutExpired) else str(e))
