#!/bin/bash
set -euo pipefail
BIN="${GATEFS_LAB:-$(cd "$(dirname "$0")/../.." && swift build --show-bin-path)/gatefs-lab}"
session="$("$BIN" start --clock manual)"
lab() { "$BIN" --session "$session" "$@"; }
trap 'chflags -R nouchg "${root:-}" 2>/dev/null || true; lab stop' EXIT
root="$(lab root)"
mkdir -p "$root/cfg"
printf '{"a":1}' > "$root/cfg/settings.json"
printf '{}' > "$root/cfg/other.json"
lab add cfg/settings.json --kind file --mode block
lab wait --state ready --timeout 10
if printf '{"a":2}' > "$root/cfg/.settings.json.tmp" && mv -f "$root/cfg/.settings.json.tmp" "$root/cfg/settings.json"; then
  echo "REPLACE SHOULD HAVE FAILED"
  exit 1
fi
rm -f "$root/cfg/.settings.json.tmp"
test "$(cat "$root/cfg/settings.json")" = '{"a":1}'
printf '{"b":2}' > "$root/cfg/other.json"
test "$(cat "$root/cfg/other.json")" = '{"b":2}'
RULE="$(lab status --json | python3 -c 'import json,sys; print(json.load(sys.stdin)["rules"][0]["ruleID"])')"
lab locks "$RULE" --json | python3 -c 'import json,sys; l=json.load(sys.stdin); assert len(l)==1 and l[0]["phase"]=="applied", l'
lab unlock "$RULE" | grep -q 'released=1'
ls -lO "$root/cfg/settings.json" | grep -vq uchg
printf '{"a":3}' > "$root/cfg/settings.json"
test "$(cat "$root/cfg/settings.json")" = '{"a":3}'
echo "PASS 11-block-single-file.sh"
