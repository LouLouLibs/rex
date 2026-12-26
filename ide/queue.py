"""Your place in the Slurm queue, as JSON, for the ide block. Usage: queue.py USER

The same sums as load_prio in cluster/slurm.lua; keep the two the same. Out here because the queue can hold tens of
thousands of entries, more than a block can go through before Rex stops it.
"""
import json
import subprocess
import sys
from collections import Counter, defaultdict

user = sys.argv[1]
COMMANDS = {
    "pending": ["squeue", "-u", user, "-t", "PD", "--start", "--noheader", "--format=%A|%i|%S|%r|%j"],
    "weights": ["sprio", "-w", "--noheader", "--format=%A|%F|%J|%P|%Q"],
    "queue": ["sprio", "--noheader", "--format=%i|%r|%u|%Y|%A|%F|%J|%P|%Q"],
    "share": ["sshare", "-U", "-u", user, "--noheader", "-P", "--format=Partition,FairShare,EffectvUsage"],
    "used": ["sacct", "-u", user, "-S", "now-30days", "-E", "now", "-X", "--noheader", "-P", "--format=Partition"],
}
PIPE = subprocess.PIPE
running = {k: subprocess.Popen(c, stdout=PIPE, stderr=PIPE, universal_newlines=True, errors="replace") for k, c in COMMANDS.items()}
rows = {}
for name, p in running.items():
    out, err = p.communicate()
    if p.returncode and name in ("pending", "queue"):
        sys.exit((err.strip().splitlines() or [COMMANDS[name][0] + " failed"])[0])
    rows[name] = [[f.strip() for f in line.split("|")] for line in out.splitlines() if line.strip()]


def median(values):
    return sorted(values)[len(values) // 2] if values else 0


pending = {r[0]: r for r in rows["pending"] if len(r) >= 5}
prios, samples, users, jobs = defaultdict(list), defaultdict(lambda: ([], [], [])), {}, []
for r in rows["queue"]:
    try:
        prio, age, fair, size, part, qos = (int(float(v)) for v in r[3:9])
    except ValueError:
        continue
    prios[r[1]].append(prio)
    for column, value in zip(samples[r[1]], (size, part, qos)):
        column.append(value)
    users[r[2]] = max(users.get(r[2], 0), fair)
    if r[2] == user and r[0] in pending:
        m = pending[r[0]]
        jobs.append({"id": r[0], "label": m[1], "name": "|".join(m[4:]), "start": m[2], "part": r[1], "prio": prio, "why": [age, fair, size, part, qos]})


def place(part, prio):
    return {"rank": 1 + sum(v > prio for v in prios.get(part, ())), "n": len(prios.get(part, ()))}


for j in jobs:
    j.update(place(j["part"], j["prio"]))
jobs.sort(key=lambda j: (j["rank"], j["id"], j["part"]))
info = {"jobs": jobs, "proj": []}

try:
    weights = [int(float(v)) for v in rows["weights"][0]]
    info["weights"] = weights if len(weights) == 5 else None
except (IndexError, ValueError):
    weights = info["weights"] = None
share = [r for r in rows["share"] if len(r) >= 3]
share = next((r for r in share if r[0] == ""), share[0] if share else None)      # the line for all partitions together
if share and weights:
    info["share"], info["usage"] = float(share[1]), share[2]
    mine = int(info["share"] * weights[1])
    others = [v for u, v in users.items() if u != user]
    info["rank"], info["users"] = 1 + sum(v > mine for v in others), 1 + len(others)
    use = Counter(p for r in rows["used"] for p in r[0].split(",") if p)
    use.update(j["part"] for j in jobs)
    # A new job has age 0; its other factors are taken as typical for the partition. The partitions you use most come first.
    for part, _ in sorted(use.items(), key=lambda x: (-x[1], x[0])):
        prio = mine + sum(median(c) for c in samples[part]) if part in samples else mine
        info["proj"].append(dict(place(part, prio), part=part, prio=prio))
print(json.dumps(info))
