#!/bin/bash
set -euo pipefail
BIN="${GATEFS_LAB:-$(cd "$(dirname "$0")/../.." && swift build --show-bin-path)/gatefs-lab}"
session="$("$BIN" start --clock manual)"
lab() { "$BIN" --session "$session" "$@"; }
trap 'lab stop' EXIT
root="$(lab root)"
mkdir -p "$root/skills/a" "$root/skills/b"
printf '%s\n' 'a1' > "$root/skills/a/SKILL.md"
printf '%s\n' 'b1' > "$root/skills/b/SKILL.md"
lab add skills --kind skills --mode auto-revert --delay 30
lab wait --state ready --timeout 10
printf '%s\n' 'a2' > "$root/skills/a/SKILL.md"
printf '%s\n' 'b2' > "$root/skills/b/SKILL.md"
lab wait --unit a --state pending --modified 1 --timeout 10
lab wait --unit b --state pending --modified 1 --timeout 10
CHANGE_A="$(lab changes --json | python3 -c 'import json,sys; print([c for c in json.load(sys.stdin)["changes"] if c["unit"]=="a"][0]["id"])')"
lab accept "$CHANGE_A"
lab advance 30
lab wait --unit b --state reverted --timeout 10
test "$(cat "$root/skills/a/SKILL.md")" = a2
test "$(cat "$root/skills/b/SKILL.md")" = b1
echo "PASS 04-independent-skills.sh"
