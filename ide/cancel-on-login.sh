#!/bin/sh
# cancel-on-login.sh "NODE..." ARGS: scancel ARGS on the first login node where Slurm answers, for when it is silent on this
# one. Only run when you ended a job with x. Never asks for a password.
nodes=$1; shift
for a; do case $a in --state=PENDING) ;; "" | *[!0-9_]*) echo "not a job: $a" >&2; exit 2 ;; esac; done
[ $# -gt 0 ] || exit 2
why="no login node could be reached"
for node in $nodes; do
  out=$(ssh -n -x -o BatchMode=yes -o ConnectTimeout=5 -o ControlMaster=no -o ControlPath=none -o LogLevel=ERROR "$node" \
    "timeout 5 squeue --me -h -o %i >/dev/null 2>&1 || exit 9; timeout 12 scancel $* 2>&1 || exit 8")
  case $? in
    0) echo "$node"; exit 0 ;;
    8) echo "$node: ${out:-scancel failed}" >&2; exit 1 ;;
    9) why="Slurm does not answer on login node $node either" ;;
  esac
done
echo "$why" >&2
exit 1
