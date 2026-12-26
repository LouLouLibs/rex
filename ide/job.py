# What happened around one job, as JSON; it only reads. Run by init.lua:
#   job.py held DIR SINCE NAME       a job corral holds: what changed in its code since it was submitted, and its earlier runs
#   job.py failed DIR ID LOG         a job that failed: its log, the error in it, how much memory it used
# DIR is corral's folder of the job (.../jobs/N), or for a job of your own the folder it was submitted from.
import hashlib, json, os, re, subprocess, sys, tempfile, time

SHOW = 200                                           # files listed at most
COUNTED = 20                                         # files whose changed lines are counted
ENV = dict(os.environ, GIT_OPTIONAL_LOCKS="0", GIT_TERMINAL_PROMPT="0", GIT_NO_LAZY_FETCH="1", LC_ALL="C")
# An agent can write to these repositories, and git runs programs that a repository's own settings name. So: none of
# those, no network, and never a git command that compares with the files on disk (that runs the repository's filters).
GIT = ["git", "-c", "core.fsmonitor=false", "-c", "core.hooksPath=/dev/null", "-c", "log.showSignature=false", "-c", "protocol.allow=never", "-c", "core.pager=cat"]


def out(argv, cwd=None, timeout=15, raw=False):
    p = subprocess.run(argv, cwd=cwd, stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.PIPE, env=ENV, timeout=timeout)
    return None if p.returncode != 0 else p.stdout if raw else p.stdout.decode(errors="replace")


def slurp(path):
    try:
        with open(path, errors="replace") as f:
            return f.read()
    except OSError:
        return ""


class Job:
    """The folders of a job; for one from a container also what they are called in there."""

    def __init__(self, folder):
        self.dir, self.batch = folder, slurp(folder + "/batch.sh")
        self.script, self.mounts = slurp(folder + "/script"), []
        m = re.match(r"(.*)/slurm/jobs/[^/]+/?$", folder)
        self.session = m.group(1) if m and self.batch else None
        if self.session:
            try:
                project = json.loads(slurp(self.session + "/session.json")).get("project")
            except ValueError:
                project = None
            if project:
                self.mounts.append(("/work", project))
            try:
                self.find_mounts(json.loads(slurp(self.session + "/etc/microvm-loaded.json")))
            except ValueError:
                pass
            self.mounts.sort(key=lambda m: -len(m[0]))
        self.cwd = self.var("CORRAL_JOB_CWD") if self.session else folder

    def find_mounts(self, x):
        if isinstance(x, dict):
            inside = x.get("target") or x.get("guest") or x.get("mountPoint") or x.get("dest")
            host = x.get("source") or x.get("host")
            if isinstance(inside, str) and isinstance(host, str) and inside.startswith("/") and host.startswith("/") and inside != "/work":
                self.mounts.append((inside.rstrip("/"), host.rstrip("/")))
            for v in x.values():
                self.find_mounts(v)
        elif isinstance(x, list):
            for v in x:
                self.find_mounts(v)

    def var(self, name):
        m = re.search(r"^export %s='([^'\n]*)'" % name, self.batch, re.M)
        return m.group(1) if m else ""

    def outside(self, path):
        for inside, host in self.mounts:
            if path == inside or path.startswith(inside + "/"):
                return host + path[len(inside):]
        return path

    def reaches(self, path):
        """Whether the container can see this file itself, also through links."""
        real = os.path.realpath(path)
        return any(real.startswith(os.path.realpath(host) + "/") for _, host in self.mounts)

    def inside(self, path):
        for inside, host in self.mounts:
            if path == host or path.startswith(host + "/"):
                return inside + path[len(host):]
        return path


def checkout(job, path):
    """The git checkout around a folder, as (folder, git command); None when there is none."""
    path = os.path.normpath(path)
    while path != "/":
        dot = path + "/.git"
        if os.path.isdir(dot):
            return path, GIT + ["--git-dir=" + dot, "--work-tree=" + path]
        if os.path.isfile(dot):                      # a worktree; one made in a container names its folder as seen in there
            d = slurp(dot).partition("gitdir:")[2].strip()
            d = os.path.normpath(os.path.join(path, job.outside(d)))
            return (path, GIT + ["--git-dir=" + d, "--work-tree=" + path]) if os.path.isdir(d) else None
        path = os.path.dirname(path)
    return None


def on_disk(path):
    """A file's content as git would store it without filters; None when it cannot be read or is huge."""
    try:
        if os.path.islink(path):
            return os.readlink(path).encode()
        if os.path.getsize(path) > 50e6:
            return None
        with open(path, "rb") as f:
            return f.read()
    except OSError:
        return None


def counted(git, blob, data):
    """Lines added and removed, compared outside the repository."""
    old = out(git + ["cat-file", "blob", blob], raw=True) if blob else b""
    if old is None or data is None or len(old) > 2e6 or len(data) > 2e6:
        return "", ""
    with tempfile.TemporaryDirectory() as d:
        for n, x in (("a", old), ("b", data)):
            with open(d + "/" + n, "wb") as f:
                f.write(x)
        p = subprocess.run(["git", "diff", "--no-index", "--no-ext-diff", "--no-textconv", "--numstat", "a", "b"], cwd=d, stdin=subprocess.DEVNULL,
                           stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, env=dict(ENV, GIT_CEILING_DIRECTORIES=os.path.dirname(d)), timeout=15)
    f = p.stdout.decode(errors="replace").split("\t")
    return (f[0], f[1]) if len(f) > 2 and f[0] != "-" else ("", "")


def changes(top, git, since):
    """What changed in one checkout since a time. Files count by when they were last written."""
    res = {"name": os.path.basename(top), "branch": (out(git + ["rev-parse", "--abbrev-ref", "HEAD"]) or "?").strip(), "commits": [], "files": [], "new": []}
    base, exact = None, False
    for line in (out(git + ["log", "-g", "-300", "--format=%H %gd", "--date=unix", "HEAD"]) or "").split("\n"):
        m = re.match(r"(\w+) .*@\{(\d+)\}", line)
        if m and int(m.group(2)) <= since:
            base, exact = m.group(1), True
            break
    if not base:
        base = (out(git + ["rev-list", "-1", "--before=%d" % int(since), "HEAD"]) or "").strip() or None
    was, tracked = {}, out(git + ["ls-files", "-z", "-c"], timeout=40)
    new = out(git + ["ls-files", "-z", "-o", "--exclude-standard"], timeout=40)
    if tracked is None or new is None:
        raise RuntimeError("git could not list the files of " + res["name"])
    if base:
        res["base"], res["exact"] = base[:9], exact
        for line in (out(git + ["log", "-20", "--format=%h%x09%s", base + "..HEAD"]) or "").split("\n"):
            if "\t" in line:
                res["commits"].append(line.split("\t", 1))
        for rec in (out(git + ["ls-tree", "-r", "-z", "--full-tree", base]) or "").split("\0"):
            meta, _, f = rec.partition("\t")
            m = meta.split(" ")
            if f and m[1] == "blob":
                was[f] = m[2]
    listed = []
    for f in set(tracked.split("\0")) | set(new.split("\0")) | set(was):
        if not f:
            continue
        try:
            t = os.lstat(top + "/" + f).st_mtime
        except OSError:
            if f in was:                             # it was there when the job was submitted
                listed.append((time.time(), f, "gone", None))
            continue
        if t > since and not os.path.isdir(top + "/" + f):
            listed.append((t, f, "files" if f in was or not base else "new", None))
    listed.sort(key=lambda x: (-x[0], x[1]))
    n = 0
    for t, f, kind, _ in listed:
        if kind == "gone":
            res["files"].append({"path": f, "at": 0, "gone": True, "plus": "", "minus": ""})
            continue
        plus = minus = ""
        if kind == "files" and f in was:
            data = on_disk(top + "/" + f)
            # written again but the same as before: a checkout or a formatter does that
            if data is not None and hashlib.new("sha1" if len(was[f]) == 40 else "sha256", b"blob %d\0" % len(data) + data).hexdigest() == was[f]:
                continue
            n += 1
            if n <= COUNTED:
                plus, minus = counted(git, was[f], data)
        res[kind].append({"path": f, "at": int(t), "plus": plus, "minus": minus})
    for k in ("files", "new"):
        res["n_" + k], res[k] = len(res[k]), res[k][:SHOW]
    return res


def kb(s):
    m = re.match(r"([\d.]+)([KMGT]?)", s or "")
    return float(m.group(1)) * {"": 1 / 1024, "K": 1, "M": 1024, "G": 1024 ** 2, "T": 1024 ** 3}[m.group(2)] if m else 0


def runs(args):
    """Runs from Slurm's records, oldest first; the memory used is the largest any step was seen with."""
    text = out(["sacct", "-n", "-P", "--format=JobIDRaw,State,Elapsed,Timelimit,AllocCPUS,ReqMem,MaxRSS,End"] + args, timeout=25)
    if text is None:
        return None
    res = []
    for line in text.split("\n"):
        f = line.split("|")
        if len(f) < 8:
            continue
        if "." not in f[0]:
            res.append({"id": f[0], "state": f[1].split(" ")[0], "ran": f[2], "limit": f[3], "cpus": f[4], "asked": f[5], "peak": 0, "end": f[7]})
        elif res and f[0].startswith(res[-1]["id"] + "."):
            res[-1]["peak"] = max(res[-1]["peak"], int(kb(f[6])))
    return res


def held(folder, since, name):
    j = Job(folder)
    m = re.match(r"(\d{10})(\d{3})-", os.path.basename(folder))      # corral names the folder after the moment of sbatch, to the millisecond
    if m and abs(int(m.group(1)) - since) < 120:
        since = int(m.group(1)) + int(m.group(2)) / 1000
    paths, tops, missing = [j.cwd], [], []
    if j.session:                                    # code from another checkout than the one it starts in
        paths += re.findall(r"(?:%s)/[^\s'\":;,$()*]+" % "|".join(re.escape(i) for i, _ in j.mounts), j.script) if j.mounts else []
    for p in dict.fromkeys(paths):
        top = checkout(j, j.outside(p)) if p.startswith("/") else None
        if top and top not in tops:
            tops.append(top)
        elif not top and p == j.cwd:
            missing.append(p)
    old = runs(["--name", name, "-S", "now-30days"]) or []
    ended = [r for r in old if r["state"] not in ("PENDING", "RUNNING")]
    good = [r for r in ended if r["state"] == "COMPLETED"]
    return {"since": int(since), "at": int(time.time()), "cwd": j.cwd, "repos": [changes(t, g, since) for t, g in tops[:4]], "more": max(0, len(tops) - 4), "missing": missing,
            "good": good[-1] if good else None, "last": ended[-1] if ended else None}


ANSI = re.compile(r"\x1b\[[0-9;:?]*[A-Za-z]|\x1b\][^\x07\x1b]*(?:\x07|\x1b\\)|[\x00-\x08\x0b-\x1f\x7f]")
ERROR = re.compile(r"^\s*(?:ERROR\b|Error\b|error:|fatal:|FATAL|Traceback |(?:\w+\.)*\w*(?:Error|Exception)(?::| in )|.*\bslurmstepd: error|.*: command not found|.*No such file or directory|.*Out Of Memory|.*OutOfMemory|.*Killed\b)")
WHERE = re.compile(r"@ .*?([^\s@]+\.jl:\d+)|File \"([^\"]+)\", line (\d+)")


def error_in(path):
    """The last error in a log: its line, and the first line of code after it that is not Julia's own."""
    try:
        with open(path, "rb") as f:
            f.seek(0, 2)
            f.seek(max(0, f.tell() - 400000))
            rows = [ANSI.sub("", r.split("\r")[-1]).rstrip() for r in f.read().decode(errors="replace").replace("\r\n", "\n").split("\n")]
    except OSError:
        return None
    hits = [i for i, r in enumerate(rows) if ERROR.match(r)]
    if not hits:
        return {"found": False, "lines": [r[:240] for r in rows if r.strip()][-3:]}
    def said(k):                                     # the line; a bare "Error:" says it in the next ones
        r = rows[k].strip()
        if re.search(r"(?:Error|Exception|error):$", r):
            r = " ".join([r] + [x.strip() for x in rows[k + 1:k + 3] if x.strip()])
        return r[:300]
    # Slurm's and the shell's words come after the program's own error, which says more
    own = [i for i in hits if not re.search(r"slurmstepd|Killed|[Ss]nakemake|Error in rule|Error executing|WorkflowError|CalledProcessError", rows[i])]
    i = (own or [k for k in hits if "CalledProcess" in rows[k]] or hits)[-1]
    if "CalledProcess" in rows[i] and i + 1 < len(rows):
        i += 1
    lines = [said(i)]
    for r in rows[i + 1:i + 60]:
        m = WHERE.search(r)
        if m and "./" not in (m.group(1) or "")[:2] and "/stdlib/" not in r:
            lines.append("at " + (m.group(1) or m.group(2) + ":" + m.group(3)))
            break
    if len(lines) == 1 and re.match(r"Traceback", lines[0]):
        lines += [r.strip()[:240] for r in rows[i + 1:] if r.strip()][-1:]
    if len(lines) == 1 and hits[-1] != i:
        lines.append(said(hits[-1]))
    return {"found": True, "lines": lines}


def failed(folder, job, log):
    j = Job(folder)
    own = j.var("CORRAL_JOB_OUT") if j.session else ""
    if own and not re.search(r"%[^jJA%]", own):
        log = j.outside(os.path.normpath(re.sub(r"%[jJA]", job, own)))
        if os.path.exists(log) and not j.reaches(log):
            sys.exit("the log is outside the folders of its container")      # a link must not show the agent another file
    r = (runs(["-j", job]) or [None])[0]
    return {"log": log, "inside": j.inside(log) if j.session else None, "exists": bool(log) and os.path.isfile(log), "error": error_in(log) if log else None, "run": r,
            "session_job": (re.findall(r"\d+", slurp(j.session + "/job.id")) or [None])[0] if j.session else None}


try:
    a = sys.argv[1:]
    json.dump(held(a[1], int(a[2]), a[3]) if a[0] == "held" else failed(a[1], a[2], a[3]), sys.stdout)
except subprocess.TimeoutExpired as e:
    sys.exit("%s did not answer" % e.cmd[0])
except (RuntimeError, OSError) as e:
    sys.exit(str(e))
