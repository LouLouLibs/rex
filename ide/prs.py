#!/usr/bin/env python3
"""prs.py OWNER/NAME#NUMBER ... : what stands in the way of these open pull requests, as JSON.

{ at, prs: { "OWNER/NAME#NUMBER": { head, conflict, failed: [check], running, threads: [{ who, bot, path, line, text, at, url }] } } }
threads are the unresolved ones where you did not have the last word. Needs gh. Two dashboards share one answer, kept for
MAX_AGE seconds; "!" as the first argument asks GitHub again.
"""
import fcntl, json, os, re, subprocess, sys, time

OUT = os.path.expanduser("~/.local/state/rex-cluster/ide-prototype")
MAX_AGE = 100
FAILED = {"FAILURE", "ERROR", "TIMED_OUT", "STARTUP_FAILURE", "ACTION_REQUIRED"}
PR = """headRefOid mergeable isDraft
 commits(last: 1) { nodes { commit { statusCheckRollup { contexts(first: 100) { nodes { __typename
  ... on CheckRun { name status conclusion } ... on StatusContext { context state } } } } } } }
 reviewThreads(first: 100) { nodes { isResolved path line comments(last: 1) { nodes { author { login __typename } bodyText createdAt url } } } }"""


def ask(names, before):
    repos = {}
    for n in names:
        repo, number = n.split("#")
        repos.setdefault(repo, []).append(number)
    q = "query { viewer { login } " + " ".join(
        'r%d: repository(owner: "%s", name: "%s") { %s }' % ((i,) + tuple(r.split("/")) + (
            " ".join("p%s: pullRequest(number: %s) { %s }" % (x, x, PR) for x in xs),)) for i, (r, xs) in enumerate(repos.items())) + " }"
    p = subprocess.run(["gh", "api", "graphql", "-f", "query=" + q], stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                       timeout=30, env=dict(os.environ, GH_PROMPT_DISABLED="1"))
    try:
        data = json.loads(p.stdout.decode(errors="replace")).get("data") or {}      # one unreadable repository: gh fails but prints the rest
    except ValueError:
        data = {}
    if not data.get("viewer"):
        raise RuntimeError("gh: " + (p.stderr.decode(errors="replace").strip() or "no answer").split("\n")[0])
    me, res = data["viewer"]["login"], {}
    for i, (repo, xs) in enumerate(repos.items()):
        for x in xs:
            d, name = (data.get("r%d" % i) or {}).get("p" + x), "%s#%s" % (repo, x)
            if not d:
                continue
            c = d["commits"]["nodes"]
            roll = c and c[0]["commit"]["statusCheckRollup"]
            failed, running = [], 0
            for k in (roll or {}).get("contexts", {}).get("nodes", []):
                r = k.get("conclusion") or k.get("state") or ""
                if r in FAILED:
                    failed.append(k.get("name") or k.get("context") or "?")
                elif r in ("PENDING", "EXPECTED") or k.get("status", "COMPLETED") != "COMPLETED":
                    running += 1
            conflict, old = d["mergeable"] == "CONFLICTING", before.get(name) or {}
            if d["mergeable"] == "UNKNOWN" and old.get("head") == d["headRefOid"]:      # GitHub is still working it out
                conflict = old.get("conflict", False)
            threads = []
            for t in d["reviewThreads"]["nodes"]:
                last = t["comments"]["nodes"] and t["comments"]["nodes"][0]
                who = last and last["author"] or {}
                if t["isResolved"] or not last or who.get("login") == me:
                    continue
                threads.append({"who": who.get("login") or "?", "bot": who.get("__typename") == "Bot", "path": t["path"], "line": t["line"] or 0,
                                "text": " ".join(last["bodyText"].split())[:300], "at": last["createdAt"], "url": last["url"]})
            res[name] = {"head": d["headRefOid"], "conflict": conflict, "failed": failed, "running": running, "threads": threads}
    return res


def main():
    names = sys.argv[1:]
    force = names[:1] == ["!"]
    names = sorted({n for n in names if re.fullmatch(r"[\w.-]+/[\w.-]+#\d+", n)})
    os.umask(0o077)
    os.makedirs(OUT, exist_ok=True)
    path = OUT + "/pr-alerts.json"
    with open(path + ".lock", "w") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX)
        try:
            with open(path) as f:
                old = json.load(f)
        except (OSError, ValueError):
            old = {}
        if old.get("names") != names or time.time() - old.get("at", 0) >= (5 if force else MAX_AGE):
            old = {"names": names, "at": int(time.time()), "prs": ask(names, old.get("prs") or {}) if names else {}}
            with open(path + ".new", "w") as f:
                json.dump(old, f)
            os.replace(path + ".new", path)
    json.dump({"at": old["at"], "prs": old["prs"]}, sys.stdout)


try:
    main()
except subprocess.TimeoutExpired:
    sys.exit("gh did not answer")
except (RuntimeError, OSError) as e:
    sys.exit(str(e))
