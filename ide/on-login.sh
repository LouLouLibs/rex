#!/bin/sh
# on-login.sh STATE-DIR COMMAND...: runs a corral command in this folder on the first login node where Slurm answers, with this
# terminal and this environment. For when Slurm is silent on the node Rex runs on: the job and your home are the same from there.
# If the connection breaks, only this shell ends; the job goes on. STATE-DIR, corral's folder of the session, stays visible in
# the arguments of ssh: the dashboard knows by it which session this pane is in. Never asks for a password.
state=$1; shift
case $state in *[!A-Za-z0-9_./-]* | [!/]* | "") echo "on-login: not a usable folder: $state" >&2; exit 2 ;; esac
quoted() { printf "'%s'" "$(printf '%s' "$1" | sed "s/'/'\\\\''/g")"; }
run="cd $(quoted "$PWD") && exec env PATH=$(quoted "$PATH")"
[ -n "$COLORTERM" ] && run="$run COLORTERM=$(quoted "$COLORTERM")"
for a; do run="$run $(quoted "$a")"; done
options="-x -o BatchMode=yes -o ConnectTimeout=5 -o ControlMaster=no -o ControlPath=none -o LogLevel=ERROR"
for node in ${CORRAL_LOGIN_NODES:-ahl01 ahl02 ahl03 ahl04}; do
  if ssh -n $options "$node" "timeout 12 squeue --me -h -o %i >/dev/null 2>&1"; then
    echo "on login node $node"
    exec ssh -t $options -o ServerAliveInterval=30 "$node" ": corral-state=$state ; $run"
  fi
  echo "login node $node: not reachable, or Slurm does not answer there" >&2
done
exit 1
