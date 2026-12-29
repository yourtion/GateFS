#!/bin/bash
set -euo pipefail
BIN="${GATEFS_LAB:-$(cd "$(dirname "$0")/../.." && swift build --show-bin-path)/gatefs-lab}"
session="$("$BIN" start --clock manual)"
lab() { "$BIN" --session "$session" "$@"; }
trap 'chflags -R nouchg "${root:-}" 2>/dev/null || true; lab stop' EXIT
root="$(lab root)"
mkdir -p "$root/cfg"
printf 'A' > "$root/cfg/a.txt"
chflags nodump "$root/cfg/a.txt"
lab add cfg --kind directory --mode block
lab wait --state ready --timeout 10
RULE="$(lab status --json | python3 -c 'import json,sys; print(json.load(sys.stdin)["rules"][0]["ruleID"])')"
ls -lO "$root/cfg/a.txt" | grep -Eq 'uchg.*nodump|nodump.*uchg'
lab unlock "$RULE" | grep -q 'released=2'
ls -lO "$root/cfg/a.txt" | grep -q nodump
if ls -lO "$root/cfg/a.txt" | grep -q uchg; then
  echo "UCHG SHOULD HAVE BEEN RELEASED"
  exit 1
fi
echo "PASS 13-block-preserves-user-flags.sh"
