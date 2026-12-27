#!/bin/bash
# par.sh PROGRAM... : every case of box.py, four at a time
here=$(cd "$(dirname "$0")"; pwd); T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
grep -oE '^run\("[a-z0-9]+"' "$here/box.py" | cut -d'"' -f2 | xargs -P4 -I{} python3 -I "$here/box.py" "$T" {} "$@"
