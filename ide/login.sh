#!/bin/sh
# login.sh SQUEUE-FORMAT CORRAL NODE...: your jobs and corral sessions as the first login node that answers sees them.
# Only run when you ask for it (L in the ide block). Never asks for a password. Prints @NODE, the jobs, @corral, the table.
format=$1; corral=$2; shift 2
why="no login node is known"
for node; do
  out=$(ssh -n -x -o BatchMode=yes -o ConnectTimeout=5 -o ControlMaster=no -o ControlPath=none -o LogLevel=ERROR "$node" \
    "timeout 12 squeue --me --all -h -o '$format' || exit 9; echo @corral; timeout 12 '$corral' ls --all --plain; echo \"@rc \$?\"" 2>/dev/null)
  case $? in
    0) printf '@%s\n%s\n' "$node" "$out"; exit 0 ;;
    9) why="Slurm does not answer on login node $node either" ;;
    *) why="login node $node could not be reached" ;;
  esac
done
echo "$why" >&2
exit 1
