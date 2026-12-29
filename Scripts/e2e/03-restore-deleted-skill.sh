#!/bin/bash
set -euo pipefail
BIN="${GATEFS_LAB:-$(cd "$(dirname "$0")/../.." && swift build --show-bin-path)/gatefs-lab}"
session="$("$BIN" start --clock manual)"
lab() { "$BIN" --session "$session" "$@"; }
trap 'lab stop' EXIT
root="$(lab root)"
mkdir -p "$root/skills/a"
printf '%s\n' '# skill' > "$root/skills/a/SKILL.md"
printf '#!/bin/sh\necho hi\n' > "$root/skills/a/run.sh"
chmod 755 "$root/skills/a/run.sh"
lab add skills --kind skills --mode auto-revert --delay 30
lab wait --state ready --timeout 10
rm -rf "$root/skills/a"
lab wait --unit a --state pending --removed 2 --timeout 10
lab advance 30
lab wait --unit a --state reverted --timeout 10
test "$(cat "$root/skills/a/SKILL.md")" = "# skill"
test -x "$root/skills/a/run.sh"
echo "PASS 03-restore-deleted-skill.sh"
