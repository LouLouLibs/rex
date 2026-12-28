"""Why Slurm does not answer here, as JSON for the ide block: { what, todo }. Runs no Slurm command, since those hang.

Every Slurm command first asks the Slurm service of its own node for a token, through a socket, and only then calls the
controller. So: is that socket there and does it still take calls, and does a controller take calls?
"""
import json
import os
import re
import socket
import subprocess
import sys

CONF, SACK = "/etc/slurm/slurm.conf", "/run/slurm/sack.socket"


def token_queue(text, path=SACK):
    """(waiting, room) of the token socket in the output of ss -xl; None if nothing listens there."""
    for line in text.splitlines():
        f = line.split()
        if len(f) > 4 and f[1] == "LISTEN" and f[4] == path:
            return int(f[2]), int(f[3])
    return None


def takes_calls(host, port):
    try:
        socket.create_connection((host, port), timeout=4).close()
        return True
    except OSError:
        return False


def why(node, conf, sockets, calls=takes_calls):
    """sockets: the output of ss -xl, or None if that could not be read."""
    if re.search(r"(?mi)^\s*AuthType\s*=\s*auth/slurm\b", conf) and sockets is not None:
        q = token_queue(sockets)
        if q is None:
            return {"what": "no Slurm service (slurmd) runs on this node", "todo": "MSI can start slurmd on %s, but save your work first: that may end what still runs on this node" % node}
        if q[0] >= q[1]:
            return {"what": "the node's own Slurm service (slurmd) is stuck: %d requests wait, room for %d" % q,
                    "todo": "MSI can fix slurmd on %s, but save your work first: that may end what still runs on this node" % node}
    hosts = re.findall(r"(?mi)^\s*SlurmctldHost\s*=\s*([^\s(#]+)", conf)
    port = re.search(r"(?mi)^\s*SlurmctldPort\s*=\s*(\d+)", conf)
    if not hosts:
        return {"what": "the cause could not be found", "todo": None}
    up = [h.split(".")[0] for h in hosts if calls(h, int(port.group(1)) if port else 6817)]
    if not up:
        return {"what": "no Slurm controller can be reached (%s)" % ", ".join(h.split(".")[0] for h in hosts),
                "todo": "this node looks fine, so other nodes are likely affected too"}
    return {"what": "the Slurm controller (%s) takes calls but does not answer" % up[0],
            "todo": "this node looks fine; the controller may be busy"}


def main():
    try:
        with open(CONF) as f:
            conf = f.read()
    except OSError:
        conf = ""
    try:
        p = subprocess.run(["ss", "-xl"], stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, universal_newlines=True, timeout=5,
                           env=dict(os.environ, PATH=os.environ.get("PATH", "/usr/bin") + ":/usr/sbin:/sbin"))
        sockets = p.stdout if p.returncode == 0 else None
    except (OSError, subprocess.TimeoutExpired):
        sockets = None
    json.dump(why(socket.gethostname().split(".")[0], conf, sockets), sys.stdout)


if __name__ == "__main__":
    main()
