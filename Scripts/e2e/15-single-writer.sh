#!/bin/bash
set -euo pipefail
BIN="${GATEFS_BIN:-$(cd "$(dirname "$0")/../.." && swift build --show-bin-path)}"
WORK="$(mktemp -d /tmp/gatefs-e2e-15.XXXXXX)"
APP_PID=""
cleanup() {
  if [ -n "$APP_PID" ]; then kill "$APP_PID" 2>/dev/null || true; fi
  rm -rf "$WORK"
}
trap cleanup EXIT

"$BIN/GateFSApp" --headless --state-dir "$WORK/state" &
APP_PID=$!

# wait for endpoint
for i in $(seq 1 100); do [ -f "$WORK/state/endpoint.json" ] && break; sleep 0.1; done
test -f "$WORK/state/endpoint.json"

set +e
"$BIN/GateFSApp" --headless --state-dir "$WORK/state" 2>"$WORK/second.err"
rc=$?
set -e
if [ "$rc" != "3" ]; then echo "SECOND INSTANCE EXIT NOT 3: $rc"; exit 1; fi
grep -q 'another GateFS instance' "$WORK/second.err"

kill "$APP_PID"
wait "$APP_PID" 2>/dev/null || true
APP_PID=""
[ ! -f "$WORK/state/endpoint.json" ] || { echo "ENDPOINT NOT REMOVED"; exit 1; }
echo "PASS 15-single-writer.sh"
