"""The corral sessions that ended lately and how to start each again, as JSON for the ide block. Runs no Slurm command.

corral keeps a folder per session with the job's log and script. The command is your own last one from atuin's history, with
its options and full paths; without one it is made from the record. Prints { job: { project, session, ended, why, size, cmd,
cwd, from, unfenced, agents = [{ id, cwd }] } }. What a container wrote (agents) is only used when it looks harmless.
"""
import glob
import json
import os
import re
import shlex
import sqlite3
import subprocess
import sys
import time

HOME = os.path.expanduser("~")
CAGES = HOME + "/.local/state/microvm/cages"
DAYS = 3
UUID = re.compile(r"[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}$")
FOLDER = re.compile(r"/[A-Za-z0-9_.+/-]*$")
VALUE = {"--policy", "--session", "--project", "--egress", "--time", "--partition", "--account", "--gpu", "--job-name", "--exclude", "--image", "--bind", "--env"}      # each with a value
FLAG = {"--submit", "--no-exclude-launch-node", "--ignore-image-mismatch"}


def slurp(path, most=200000):
    try:
        with open(path, errors="replace") as f:
            return f.read(most)
    except OSError:
        return ""


def tail(path, most=20000):
    try:
        with open(path, "rb") as f:
            f.seek(max(0, os.fstat(f.fileno()).st_size - most))
            return f.read().decode("utf-8", "replace")
    except OSError:
        return ""


def ending(log, job, mtime):
    """(when, why) if the log of the job says that it ended, else None. when is Slurm's local time."""
    found = re.findall(r"\*\*\* JOB %s ON \S+ (CANCELLED|FAILED) AT (\S+?)(?: (DUE TO .*?))? \*\*\*" % re.escape(job), log)
    if not found:
        return None
    word, at, due = found[-1]
    try:
        when = int(time.mktime(time.strptime(at, "%Y-%m-%dT%H:%M:%S")))
    except ValueError:
        when = int(mtime)
    return when, "time limit" if "TIME LIMIT" in due else "preempted" if "PREEMPT" in due else "node failed" if "NODE" in due else "stopped"


def history():
    """[(time, cwd, command)] of the starts, the newest first."""
    conf = re.search(r'(?m)^\s*db_path\s*=\s*"([^"]+)"', slurp(os.path.join(os.environ.get("XDG_CONFIG_HOME", HOME + "/.config"), "atuin/config.toml")))
    paths = [os.path.expanduser(conf.group(1))] if conf else []
    paths += [d + "/atuin/history.db" for d in (os.environ.get("XDG_DATA_HOME"), HOME + "/.local/share") if d] + sys.argv[1:]
    for p in paths:
        if os.path.exists(p):
            try:
                c = sqlite3.connect("file:%s?mode=ro" % p, uri=True, timeout=3)
                return [(t / 1e9, cwd, cmd) for t, cwd, cmd in c.execute(
                    "select timestamp, cwd, command from history where command like 'corral apptainer%--submit%' and deleted_at is null order by timestamp desc limit 300")]
            except sqlite3.Error:
                pass
    return []


def command(line, cwd):
    """The options of a typed start as { option: [values] }, paths made absolute; None if it is anything but a plain start."""
    if re.search(r"[;|&<>`$\n\\(){}*?]", line):
        return None                                    # the shell would have done something with it
    try:
        words = shlex.split(line)
    except ValueError:
        return None
    if words[:2] != ["corral", "apptainer"]:
        return None
    out, i = [], 2
    while i < len(words):
        w, eq, v = words[i].partition("=")
        if w in VALUE:
            if not eq:
                i += 1
                if i >= len(words):
                    return None
                v = words[i]
            if w in ("--policy", "--project"):
                v = os.path.normpath(os.path.join(cwd, os.path.expanduser(v)))
            out.append((w, v))
        elif w in FLAG and not eq:
            out.append((w, None))
        elif w != "--detach":
            return None
        i += 1
    return out if ("--submit", None) in out else None


def last(opts, name):
    return next((v for k, v in reversed(opts) if k == name), None)


def same(a, b):
    return os.path.realpath(a) == os.path.realpath(b)


def slug(name):
    return re.sub(r"[^a-z0-9]+", "-", (name or "").lower()).strip("-")


def start_of(rec, dir, starts):
    """(command, cwd, from) for a session."""
    project, session = rec["project"], rec["session"]
    for at, cwd, line in starts:
        o = command(line, cwd)
        if not o or slug(last(o, "--session")) != slug(session):
            continue
        policy, where = last(o, "--policy"), last(o, "--project")
        if not policy or not os.path.isfile(policy):
            continue
        if same(where, project) if where else (os.path.realpath(policy) + "/").startswith(os.path.realpath(project) + "/") or same(cwd, project):
            words = ["corral", "apptainer"]
            for k, v in o:
                words += [k] if v is None else [k, v]
            return " ".join(shlex.quote(w) for w in words), cwd if os.path.isdir(cwd) else project, "history"
    want = slurp(dir + "/etc/microvm-loaded.ncl")
    if want:
        found = glob.glob(project + "/envs/vm/*.ncl") + glob.glob(project + "/*/envs/vm/*.ncl")
        for p in sorted(found, key=lambda p: ("/worktree.main/" not in p, p)):
            if slurp(p) == want:
                words = ["corral", "apptainer", "--policy", p, "--project", project] + (["--session", session] if session else []) + ["--submit"]
                return " ".join(shlex.quote(w) for w in words), project, "record"
    return None, project, None


def shell_of(rec):
    """The command for one more shell in the session."""
    o = command(rec["cmd"] or "", rec["cwd"])
    if not o:
        return None
    words = ["corral", "apptainer"]
    for k, v in o:
        if k in ("--policy", "--project", "--session"):
            words += [k, v]
    return " ".join(shlex.quote(w) for w in words + ["shell"])


def agents_of(dir, session, since):
    """The Claude conversations of the folders in which the session had shells: the newest of each, if it was used in that job."""
    home = re.sub(r"/sessions/[^/]+$", "", dir) + "/home"
    out, seen = [], set()
    for f in sorted(glob.glob("%s/.corral/shells%s/*" % (home, "-" + session if session else "")), key=os.path.getmtime, reverse=True)[:40]:
        if os.path.islink(f) or not os.path.isfile(f):
            continue
        cwd = slurp(f, 4096).strip()
        if cwd in seen or not FOLDER.match(cwd) or "/../" in cwd + "/":
            continue
        seen.add(cwd)
        logs = [p for p in glob.glob("%s/.claude/projects/%s/*.jsonl" % (home, re.sub(r"[^A-Za-z0-9]", "-", cwd))) if UUID.match(os.path.basename(p)[:-6]) and not os.path.islink(p)]
        logs = sorted((p for p in logs if os.path.getmtime(p) > since), key=os.path.getmtime, reverse=True)
        if logs:
            out.append({"id": os.path.basename(logs[0])[:-6], "cwd": cwd})
    return out


def main():
    res, starts = {}, None
    for c in glob.glob(CAGES + "/*"):
        dir = slurp(c, 4096).split("\n")[0]
        job = slurp(dir + "/job.id", 100).strip()
        if not job.isdigit():
            continue
        log = "%s/job-%s.log" % (dir, job)
        try:
            mtime = os.stat(log).st_mtime
            rec = json.loads(slurp(dir + "/session.json"))
            rec = {"project": str(rec["project"]), "session": rec.get("session") if isinstance(rec.get("session"), str) else None}
        except (OSError, ValueError, KeyError, TypeError):
            continue
        end = ending(tail(log), job, mtime)
        if time.time() - (end[0] if end else mtime) > DAYS * 86400:
            continue
        script = slurp(dir + "/job.sh")
        if starts is None:
            starts = history()
        rec["cmd"], rec["cwd"], rec["from"] = start_of(rec, dir, starts)
        rec["shell"], rec["dir"] = shell_of(rec), dir
        home = re.findall(r"broker v\d+: job (\d+),.* home pane (block:[0-9a-f-]+), session (session:[0-9a-f-]+)", tail(dir + "/panes/broker.log"))
        rec["home"] = [home[-1][1], home[-1][2]] if home and home[-1][0] == job else None
        ask = dict(re.findall(r"(?m)^#SBATCH.*--(cpus-per-task|mem|time)=(\S+)", script))
        rec.update(ended=end and end[0], why=end and end[1], touched=int(mtime), size=[ask.get("cpus-per-task"), ask.get("mem"), ask.get("time")],
                   unfenced=bool(rec["cmd"] and "--egress unfenced" in rec["cmd"]))
        try:
            rec["agents"] = agents_of(dir, rec["session"], os.stat(dir + "/job.sh").st_mtime)
        except OSError:
            rec["agents"] = []
        res[job] = rec
    json.dump(res, sys.stdout)


if __name__ == "__main__":
    main()
