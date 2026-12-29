#!/bin/bash
set -euo pipefail
BIN="${GATEFS_LAB:-$(cd "$(dirname "$0")/../.." && swift build --show-bin-path)/gatefs-lab}"
session="$("$BIN" start --clock manual)"
lab() { "$BIN" --session "$session" "$@"; }
trap 'lab stop' EXIT
root="$(lab root)"
mkdir -p "$root/cfg"
printf 'A' > "$root/cfg/a.txt"
lab add cfg --kind directory --mode auto-revert --delay 30
lab wait --state ready --timeout 10
printf 'B' > "$root/cfg/a.txt"
lab wait --unit "" --state pending --modified 1 --timeout 10
lab advance 10
lab restart
lab wait --state ready --timeout 15
lab changes --json | python3 -c 'import json,sys; cs=json.load(sys.stdin)["changes"]; assert cs[0]["unit"]=="" and cs[0]["generation"]==1, cs'
lab advance 20
lab wait --unit "" --state reverted --timeout 10
test "$(cat "$root/cfg/a.txt")" = A
echo "PASS 05-restart-recovers-pending.sh"
