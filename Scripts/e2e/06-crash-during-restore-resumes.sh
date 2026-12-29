#!/bin/bash
set -euo pipefail
BIN="${GATEFS_LAB:-$(cd "$(dirname "$0")/../.." && swift build --show-bin-path)/gatefs-lab}"
session="$("$BIN" start --clock manual)"
lab() { "$BIN" --session "$session" "$@"; }
trap 'lab stop' EXIT
root="$(lab root)"
mkdir -p "$root/cfg"
printf 'A1' > "$root/cfg/a.txt"
printf 'B1' > "$root/cfg/b.txt"
lab add cfg --kind directory --mode auto-revert --delay 30
lab wait --state ready --timeout 10
printf 'A2' > "$root/cfg/a.txt"
printf 'B2' > "$root/cfg/b.txt"
lab wait --state pending --modified 2 --timeout 10
lab fault crash-after-step 1
lab advance 30
lab wait-daemon-exit --timeout 10
lab restart
lab wait --state ready --timeout 15
lab wait --state reverted --timeout 10
test "$(cat "$root/cfg/a.txt")" = A1
test "$(cat "$root/cfg/b.txt")" = B1
lab events --json | python3 -c 'import json,sys; evs=json.load(sys.stdin); assert any(e["kind"]=="reverted" for e in evs), evs'
echo "PASS 06-crash-during-restore-resumes.sh"
