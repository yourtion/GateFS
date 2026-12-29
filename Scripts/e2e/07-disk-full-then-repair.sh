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
lab wait --state pending --modified 1 --timeout 10
lab fault fail-next-revert "injected disk full"
lab advance 30
lab wait --state conflict --timeout 10
test "$(cat "$root/cfg/a.txt")" = B
lab status | grep degraded
lab fault clear
RULE="$(lab status --json | python3 -c 'import json,sys; print(json.load(sys.stdin)["rules"][0]["ruleID"])')"
lab repair "$RULE" >/dev/null
CHANGE="$(lab changes --json | python3 -c 'import json,sys; print(json.load(sys.stdin)["changes"][0]["id"])')"
lab recheck "$CHANGE" >/dev/null
lab advance 30
lab wait --state reverted --timeout 10
test "$(cat "$root/cfg/a.txt")" = A
echo "PASS 07-disk-full-then-repair.sh"
