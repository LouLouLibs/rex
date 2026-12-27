# What happened around one job, as JSON; it only reads. Run by init.lua:
#   job.py held DIR SINCE NAME       a job corral holds: what changed in its code since it was submitted, and its earlier runs
#   job.py failed DIR ID LOG         a job that failed: its log, the error in it, how much memory it used
#   job.py stalled HOSTJOB            my running jobs that do nothing any more, except HOSTJOB (Rex runs in it)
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


# A running job counts as stalled when for STILL seconds nothing was written to its log and it did next to nothing. Slurm only
# knows totals, so what was seen last time is kept in SEEN: { job: [when, CPU seconds, bytes, idle since] }.
STILL = 1800
CORES, BYTES = 0.05, 10000                           # less than this a second, over all its steps, is nothing
SEEN = "/tmp/rex-cluster-%s/stalled.json" % (os.environ.get("USER") or os.getuid())      # the folder is private
FIELDS = "JobID", "JobArrayID", "State", "StartTime", "SubmitTime", "BatchFlag", "BatchHost", "AllocNodes", "Name", "StdOut", "StdErr", "WorkDir"
SEP = "\x1f"


def when(s):
    try:
        return time.mktime(time.strptime(s, "%Y-%m-%dT%H:%M:%S"))
    except ValueError:
        return None


def total(text, name):
    """One number of Slurm's cpu=1-02:03:04,...,fs/disk=12.5K: seconds or bytes."""
    m = re.search(r"(?:^|,)%s=([^,]*)" % re.escape(name), text)
    if not m:
        return 0
    if name == "cpu":
        days, _, rest = m.group(1).rpartition("-")
        n = 0
        for x in rest.split(":"):
            n = n * 60 + float(x)
        return n + 86400 * int(days or 0)
    return kb(m.group(1)) * 1024


def used(ids):
    """{ job: (CPU seconds, bytes read and written) }, for the jobs Slurm answers for."""
    # sstat fails as a whole when one job ends meanwhile, but still prints the others
    p = subprocess.run(["sstat", "-a", "-n", "-P", "-j", ",".join(ids), "--format=JobID,TRESUsageInTot%500,TRESUsageOutTot%500"],
                       stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, env=ENV, timeout=40)
    res = {}
    for line in p.stdout.decode(errors="replace").split("\n"):
        f = line.split("|")
        job, _, step = f[0].partition(".")
        if len(f) < 3 or step == "extern":           # not the job's own programs, and its numbers can be nonsense
            continue
        cpu, disk = res.get(job, (0, 0))
        res[job] = cpu + total(f[1], "cpu"), disk + total(f[1], "fs/disk") + total(f[2], "fs/disk")
    return res


def logs_of(j):
    """The files a running job writes to, also when it runs in a container."""
    known = {"j": j["JobID"], "J": j["JobID"], "A": j["JobArrayID"].split("_")[0], "a": j["JobArrayID"].partition("_")[2], "x": j["Name"], "u": os.environ.get("USER", ""), "%": "%"}

    def full(path):
        path = re.sub(r"%(\d*)([jJAaxu%])", lambda m: known[m.group(2)].zfill(int(m.group(1) or 0)), path)
        return path if path.startswith("/") and "%" not in path else None

    res = [full(j["StdOut"]), full(j["StdErr"])]
    if "/slurm/jobs/" in j["WorkDir"]:
        c = Job(j["WorkDir"])
        for name in ("CORRAL_JOB_OUT", "CORRAL_JOB_ERR"):
            own = full(c.var(name)) if c.session else None
            own = own and c.outside(os.path.normpath(own))
            if own and c.reaches(own):
                res.append(own)
    return [p for p in res if p and p != "/dev/null"]


def stalled(host):
    text = out(["squeue", "--me", "-h", "-O", ",".join("%s:%s" % (f, SEP) for f in FIELDS)], timeout=25)
    if text is None:
        raise RuntimeError("squeue failed")
    jobs = [dict(zip(FIELDS, line.split(SEP))) for line in text.split("\n") if line.count(SEP) >= len(FIELDS)]
    look = []
    for j in jobs:
        if j["State"] != "RUNNING" or j["JobID"] == host or j["BatchFlag"] != "1" or j["Name"].startswith("ondemand/"):
            continue                                 # interactive ones and desktops wait for you
        if re.search(r"/apptainer/.*job-(?:%j|\d+)\.log$", j["StdOut"]):
            continue                                 # a corral session: so does its agent
        start, node = when(j["StartTime"]), j["BatchHost"].split(".")[0]
        if any(k is not j and k["AllocNodes"].split(".")[0] == node and (when(k["SubmitTime"]) or 0) >= (start or 0) for k in jobs):
            continue                                 # it waits for jobs that it sent itself, as Snakemake does
        if start:
            look.append((j, start))
    try:
        with open(SEEN) as f:
            seen = json.load(f)
    except (OSError, ValueError):
        seen = {}
    now, use, keep, res = time.time(), used([j["JobID"] for j, _ in look]) if look else {}, {}, {}
    for j, start in look:
        job = j["JobID"]
        u, old = use.get(job) or use.get(j["JobArrayID"]), seen.get(job)
        if not u:                                    # no answer for this one now: nothing is said about it
            if old:
                keep[job] = old
            continue
        past = now - old[0] if old else None
        if past is None or past > 900 or past < 0 or u[0] < old[1] or u[1] < old[2]:
            keep[job] = [now, u[0], u[1], now]       # new, not watched for a while, or a step ended
        elif past < 60:                              # another dashboard just looked
            keep[job] = old
        else:
            idle = (u[0] - old[1]) / past < CORES and (u[1] - old[2]) / past < BYTES
            keep[job] = [now, u[0], u[1], old[3] if idle else now]
        since, wrote = keep[job][3], None
        for p in logs_of(j):
            try:
                wrote = max(wrote or 0, os.stat(p).st_mtime)
            except OSError:
                pass
        since = max(since, wrote or 0, start)
        if now - since >= STILL:
            res[job] = {"since": int(since), "wrote": int(wrote) if wrote else None}
    try:
        with open("%s.%d" % (SEEN, os.getpid()), "w") as f:
            json.dump(keep, f)
        os.rename(f.name, SEEN)
    except OSError as e:
        raise RuntimeError("cannot remember what jobs did: %s" % e)
    return res


try:
    a = sys.argv[1:]
    json.dump(held(a[1], int(a[2]), a[3]) if a[0] == "held" else stalled(a[1]) if a[0] == "stalled" else failed(a[1], a[2], a[3]), sys.stdout)
except subprocess.TimeoutExpired as e:
    sys.exit("%s did not answer" % e.cmd[0])
except (RuntimeError, OSError) as e:
    sys.exit(str(e))
