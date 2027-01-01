#!/bin/sh
# What the ? page shows: number of commits, last commit, its date, how many files differ from it, and the version of Rex. Changes nothing.
cd "$1" || exit 1
export GIT_OPTIONAL_LOCKS=0
git rev-list --count HEAD
git log -1 --format='%h%n%cd' --date=format:'%-d %b %Y'
git status --porcelain -- ide cluster init.lua | wc -l
"$2" --autostart=false server status 2>/dev/null | sed -n 's/^version: //p'
