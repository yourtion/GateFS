#!/bin/bash
set -euo pipefail
BIN="${GATEFS_BIN:-$(cd "$(dirname "$0")/../.." && swift build --show-bin-path)}"
WORK="$(mktemp -d /tmp/gatefs-e2e-14.XXXXXX)"
APP_PID=""
cleanup() {
  if [ -n "$APP_PID" ]; then kill "$APP_PID" 2>/dev/null || true; fi
  rm -rf "$WORK"
}
trap cleanup EXIT

mkdir -p "$WORK/cfg"
printf 'A\n' > "$WORK/cfg/a.txt"
"$BIN/GateFSApp" --headless --state-dir "$WORK/state" --rule "$WORK/cfg:directory:auto-revert:30" &
APP_PID=$!

# wait for endpoint
for i in $(seq 1 100); do [ -f "$WORK/state/endpoint.json" ] && break; sleep 0.1; done
test -f "$WORK/state/endpoint.json"

"$BIN/gatefs" --state-dir "$WORK/state" status --json | python3 -c 'import json,sys; s=json.load(sys.stdin); assert s["schemaVersion"]==1 and len(s["rules"])==1 and s["rules"][0]["mode"]=="auto-revert"'

printf 'B\n' > "$WORK/cfg/a.txt"
N=""
for i in $(seq 1 100); do
  N="$("$BIN/gatefs" --state-dir "$WORK/state" changes --json | python3 -c 'import json,sys; print(len(json.load(sys.stdin)["changes"]))')"
  [ "$N" = "1" ] && break
  sleep 0.1
done
[ "$N" = "1" ] || { echo "CHANGE DID NOT APPEAR"; exit 1; }

ID="$("$BIN/gatefs" --state-dir "$WORK/state" changes --json | python3 -c 'import json,sys; print(json.load(sys.stdin)["changes"][0]["id"])')"
"$BIN/gatefs" --state-dir "$WORK/state" diff "$ID" --json | python3 -c 'import json,sys; d=json.load(sys.stdin); assert d["summary"]["modified"]==1'
"$BIN/gatefs" --state-dir "$WORK/state" text-diff "$ID" --json | python3 -c 'import json,sys; d=json.load(sys.stdin); assert d["files"][0]["diff"]["removed"]==1 and d["files"][0]["diff"]["added"]==1'
"$BIN/gatefs" --state-dir "$WORK/state" status | head -1 | grep -q '^state=running'

# read-only: every write command is exit 2
for cmd in accept revert add remove unlock; do
  set +e
  "$BIN/gatefs" --state-dir "$WORK/state" "$cmd" "$ID" 2>/dev/null
  rc=$?
  set -e
  if [ "$rc" != "2" ]; then echo "WRITE CMD SHOULD FAIL WITH 2: $cmd got $rc"; exit 1; fi
done

# re-signed copy of the CLI is rejected (exit 4)
cp "$BIN/gatefs" "$WORK/gatefs-evil"
codesign --force -s - --identifier com.example.evil "$WORK/gatefs-evil" 2>/dev/null
set +e
"$WORK/gatefs-evil" --state-dir "$WORK/state" status --json 2>/dev/null
rc=$?
set -e
if [ "$rc" != "4" ]; then echo "EVIL CLI EXIT NOT 4: $rc"; exit 1; fi

kill "$APP_PID"
wait "$APP_PID" 2>/dev/null || true
APP_PID=""
[ ! -f "$WORK/state/endpoint.json" ] || { echo "ENDPOINT NOT REMOVED"; exit 1; }
set +e
"$BIN/gatefs" --state-dir "$WORK/state" status --json 2>/dev/null
rc=$?
set -e
if [ "$rc" != "3" ]; then echo "SHOULD BE EXIT 3: $rc"; exit 1; fi
echo "PASS 14-cli-readonly-against-app.sh"
