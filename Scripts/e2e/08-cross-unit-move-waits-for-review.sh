#!/bin/bash
set -euo pipefail
BIN="${GATEFS_LAB:-$(cd "$(dirname "$0")/../.." && swift build --show-bin-path)/gatefs-lab}"
session="$("$BIN" start --clock manual)"
lab() { "$BIN" --session "$session" "$@"; }
trap 'lab stop' EXIT
root="$(lab root)"
mkdir -p "$root/skills/a" "$root/skills/b"
printf 'data' > "$root/skills/a/x.txt"
: > "$root/skills/b/.keep"
lab add skills --kind skills --mode auto-revert --delay 10
lab wait --state ready --timeout 10
mv "$root/skills/a/x.txt" "$root/skills/b/x.txt"
lab wait --state conflict --timeout 10
lab advance 60
test -f "$root/skills/b/x.txt" && test "$(cat "$root/skills/b/x.txt")" = data
test ! -e "$root/skills/a/x.txt"
lab history --json | python3 -c 'import json,sys; cs=json.load(sys.stdin)["changes"]; assert not any(c["state"]=="reverted" for c in cs), cs'
echo "PASS 08-cross-unit-move-waits-for-review.sh"
