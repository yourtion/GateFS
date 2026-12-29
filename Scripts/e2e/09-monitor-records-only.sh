#!/bin/bash
set -euo pipefail
BIN="${GATEFS_LAB:-$(cd "$(dirname "$0")/../.." && swift build --show-bin-path)/gatefs-lab}"
session="$("$BIN" start --clock manual)"
lab() { "$BIN" --session "$session" "$@"; }
trap 'lab stop' EXIT
root="$(lab root)"
mkdir -p "$root/cfg"
printf 'A' > "$root/cfg/a.txt"
lab add cfg --kind directory --mode monitor
lab wait --state ready --timeout 10
printf 'B' > "$root/cfg/a.txt"
lab wait --events monitor-change --timeout 10 >/dev/null
test "$(cat "$root/cfg/a.txt")" = B
lab changes --json | python3 -c 'import json,sys; assert json.load(sys.stdin)["changes"] == []'
lab advance 120
test "$(cat "$root/cfg/a.txt")" = B
echo "PASS 09-monitor-records-only.sh"
