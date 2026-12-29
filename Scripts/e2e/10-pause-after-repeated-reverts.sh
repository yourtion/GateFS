#!/bin/bash
set -euo pipefail
BIN="${GATEFS_LAB:-$(cd "$(dirname "$0")/../.." && swift build --show-bin-path)/gatefs-lab}"
session="$("$BIN" start --clock manual)"
lab() { "$BIN" --session "$session" "$@"; }
trap 'lab stop' EXIT
root="$(lab root)"
mkdir -p "$root/skills"
lab add skills --kind skills --mode auto-revert --delay 10
lab wait --state ready --timeout 10
for i in 1 2 3; do
  mkdir -p "$root/skills/demo"
  printf 'v%s\n' "$i" > "$root/skills/demo/SKILL.md"
  lab wait --unit demo --state pending --added 1 --timeout 10 >/dev/null
  lab advance 10
  lab wait --unit demo --state reverted --timeout 10 >/dev/null
done
mkdir -p "$root/skills/demo"
printf 'v4\n' > "$root/skills/demo/SKILL.md"
lab wait --unit demo --state conflict --timeout 10 >/dev/null
lab advance 60
test -f "$root/skills/demo/SKILL.md"
CHANGE="$(lab changes --json | python3 -c 'import json,sys; print([c for c in json.load(sys.stdin)["changes"] if c["unit"]=="demo"][0]["id"])')"
lab recheck "$CHANGE" >/dev/null
lab advance 10
lab wait --unit demo --state reverted --timeout 10 >/dev/null
test ! -e "$root/skills/demo"
echo "PASS 10-pause-after-repeated-reverts.sh"
