#!/bin/bash
# scratch-scan.sh DIR OUT: size and age of each entry directly under DIR, one line per entry, for the storage
# screen of slurm.lua (key u, then s). Reads names, sizes and dates only; changes nothing under DIR.
# Columns: bytes, files, files/bytes over 30 days, files/bytes at 23-30 days, name. OUT.part grows while it
# runs and becomes OUT at the end; a scan that fails leaves OUT as it was. OUT.err lists what could not be read.
# Age is the time since a file's inode last changed: a file cannot have been created later than that, so
# "over 30 days" really is past MSI's 30-day limit.
set -u -o pipefail
dir=$1 out=$2 part=$2.part
mkdir -p "${out%/*}" || exit
exec 9>"$out.lock"; flock -n 9 || { echo "another scan is running" >&2; exit 1; }
trap 'rm -f "$part" "$part.err"' EXIT
one() {
  # files that vanish during the scan are normal; anything else find complains about goes to the .err list
  nice -n 19 find "$1" -xdev \( -type f -o -type l \) -printf '%s %C@\n' 2> >(grep -v 'No such file' >> "$2") |
  awk -v now="$(date +%s)" -v name="${1##*/}" '
    { a = (now - $2) / 86400; b += $1; c++; if (a > 30) { o++; ob += $1 } else if (a > 23) { w++; wb += $1 } }
    END { printf "%.0f\t%d\t%d\t%.0f\t%d\t%.0f\t%s\n", b, c, o, ob, w, wb, name }'
  :
}
export -f one
: > "$part"; : > "$part.err"
find "$dir" -mindepth 1 -maxdepth 1 -print0 | timeout 1800 xargs -0 -P 3 -I{} bash -c 'one "$1" "$2"' _ {} "$part.err" >> "$part" || exit
mv "$part.err" "$out.err"; mv "$part" "$out"
