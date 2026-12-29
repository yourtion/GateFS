#!/bin/bash
set -euo pipefail
BIN="${GATEFS_LAB:-$(cd "$(dirname "$0")/../.." && swift build --show-bin-path)/gatefs-lab}"
session="$("$BIN" start --clock manual)"
lab() { "$BIN" --session "$session" "$@"; }
trap 'chflags -R nouchg "${root:-}" 2>/dev/null || true; lab stop' EXIT
root="$(lab root)"
mkdir -p "$root/cfg/sub"
printf 'A' > "$root/cfg/a.txt"
printf 'B' > "$root/cfg/sub/b.txt"
lab add cfg --kind directory --mode block
lab wait --state ready --timeout 10
RULE="$(lab status --json | python3 -c 'import json,sys; print(json.load(sys.stdin)["rules"][0]["ruleID"])')"
lab locks "$RULE" --json | python3 -c 'import json,sys; l=json.load(sys.stdin); assert len(l)==4 and all(x["phase"]=="applied" for x in l), l'
for cmd in 'printf x > "$root/cfg/new.txt"' 'printf X > "$root/cfg/a.txt"' 'rm "$root/cfg/a.txt"' 'mv "$root/cfg" "$root/cfg-moved"' 'mkdir "$root/cfg/sub/deeper"'; do
  if eval "$cmd" 2>/dev/null; then
    echo "SHOULD FAIL: $cmd"
    exit 1
  fi
done
test "$(cat "$root/cfg/a.txt")" = A
lab restart
lab wait --state ready --timeout 15
lab status | grep -q running
lab unlock "$RULE" | grep -q 'released=4'
mv "$root/cfg" "$root/cfg-moved"
echo "PASS 12-block-directory.sh"
