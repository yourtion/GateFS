#!/bin/bash
set -euo pipefail
BIN="${GATEFS_LAB:-$(cd "$(dirname "$0")/../.." && swift build --show-bin-path)/gatefs-lab}"
session="$("$BIN" start --clock manual)"
lab() { "$BIN" --session "$session" "$@"; }
# On failure, show what the daemon saw before the session goes away: a timeout here usually means
# a wait was released too early or an event never arrived, and both are only visible from inside.
diag() {
  echo "=== DIAG 10-pause-after-repeated-reverts.sh ==="
  for c in "status --json" "changes --json" "history --json --limit 20" "events --json --limit 30"; do
    echo "--- lab $c ---"
    lab $c 2>&1 || true
  done
  echo "--- daemon.log (tail) ---"
  tail -40 "$(dirname "${root:-/nonexistent}")/daemon.log" 2>&1 || true
}
trap 'rc=$?; if [ "$rc" -ne 0 ]; then diag; fi; lab stop' EXIT
root="$(lab root)"
mkdir -p "$root/skills"
lab add skills --kind skills --mode auto-revert --delay 10
lab wait --state ready --timeout 10
# `wait` prints the matching change as JSON. Each round waits for its own change to be reverted:
# the unit's reverted record from round N must not satisfy round N+1's wait, or the script would
# write into a revert still in progress (seen on a slow CI runner as "wait timed out for state pending").
change_id() { python3 -c 'import json,sys; print(json.loads(sys.stdin.readline())["id"])'; }
for i in 1 2 3; do
  mkdir -p "$root/skills/demo"
  printf 'v%s\n' "$i" > "$root/skills/demo/SKILL.md"
  CHANGE="$(lab wait --unit demo --state pending --added 1 --timeout 10 | change_id)"
  lab advance 10
  lab wait --change "$CHANGE" --state reverted --timeout 10 >/dev/null
done
mkdir -p "$root/skills/demo"
printf 'v4\n' > "$root/skills/demo/SKILL.md"
CHANGE="$(lab wait --unit demo --state conflict --timeout 10 | change_id)"
lab advance 60
test -f "$root/skills/demo/SKILL.md"
lab recheck "$CHANGE" >/dev/null
lab advance 10
lab wait --change "$CHANGE" --state reverted --timeout 10 >/dev/null
test ! -e "$root/skills/demo"
echo "PASS 10-pause-after-repeated-reverts.sh"
