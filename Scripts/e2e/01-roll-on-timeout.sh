#!/bin/bash
set -euo pipefail
BIN="${GATEFS_LAB:-$(cd "$(dirname "$0")/../.." && swift build --show-bin-path)/gatefs-lab}"
session="$("$BIN" start --clock manual)"
lab() { "$BIN" --session "$session" "$@"; }
trap 'lab stop' EXIT
root="$(lab root)"
mkdir -p "$root/skills"
lab add skills --kind skills --mode auto-revert --delay 30
lab wait --state ready --timeout 10
mkdir -p "$root/skills/demo"
printf '%s\n' 'draft' > "$root/skills/demo/SKILL.md"
test "$(cat "$root/skills/demo/SKILL.md")" = draft
lab wait --unit demo --state pending --added 1 --timeout 10
lab advance 29
test -f "$root/skills/demo/SKILL.md"
lab advance 1
lab wait --unit demo --state reverted --timeout 10
test ! -e "$root/skills/demo"
echo "PASS 01-roll-on-timeout.sh"
