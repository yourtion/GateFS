#!/bin/bash
set -euo pipefail
BIN="${GATEFS_LAB:-$(cd "$(dirname "$0")/../.." && swift build --show-bin-path)/gatefs-lab}"
session="$("$BIN" start --clock manual)"
lab() { "$BIN" --session "$session" "$@"; }
trap 'lab stop' EXIT
root="$(lab root)"
mkdir -p "$root/skills" "$root/skills/demo"
printf '%s\n' 'v1' > "$root/skills/demo/SKILL.md"
lab add skills --kind skills --mode auto-revert --delay 30
lab wait --state ready --timeout 10
printf '%s\n' 'v2' > "$root/skills/demo/SKILL.md"
lab wait --unit demo --state pending --modified 1 --timeout 10
CHANGE="$(lab changes --json | python3 -c 'import json,sys; print(json.load(sys.stdin)["changes"][0]["id"])')"
lab accept "$CHANGE"
lab wait --unit demo --state accepted --timeout 10
printf '%s\n' 'v3' > "$root/skills/demo/SKILL.md"
lab wait --unit demo --state pending --modified 1 --timeout 10
lab advance 30
lab wait --unit demo --state reverted --timeout 10
test "$(cat "$root/skills/demo/SKILL.md")" = v2
echo "PASS 02-accept-then-restore-accepted.sh"
